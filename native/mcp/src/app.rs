//! Talks to the SendCopy app of the same user. Each question is a connection of
//! its own: one line of JSON goes there, and one comes back.
use serde::{de::DeserializeOwned, Deserialize};
use serde_json::Value;
use std::{env, path::PathBuf, time::Duration};
use tokio::{io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader}, time::timeout};
#[cfg(unix)]
use tokio::net::UnixStream;
#[cfg(windows)]
use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeClient};

const CLOSED: &str = "SendCopy does not answer. The user has to open the SendCopy app on this computer and turn on \"Let AI agents send to my devices\" in its settings.";
const LIMIT: u64 = 4 << 20;

#[derive(Deserialize)]
struct Answer {
    ok: bool,
    #[serde(default)]
    value: Value,
    message: Option<String>,
}

pub struct App { socket: PathBuf }

impl App {
    /// `SENDCOPY_AGENT_SOCKET` is for tests. The app creates the socket only while the user allows agents.
    #[cfg(unix)]
    pub fn find() -> Result<Self, String> {
        if let Some(socket) = env::var_os("SENDCOPY_AGENT_SOCKET") { return Ok(Self { socket: socket.into() }); }
        let home = env::var_os("HOME").filter(|home| !home.is_empty()).ok_or("HOME is not set.")?;
        Ok(Self { socket: PathBuf::from(home).join("Library/Application Support/SendCopyNative/agents.sock") })
    }

    #[cfg(windows)]
    pub fn find() -> Result<Self, String> {
        let folder = match env::var_os("SENDCOPY_DATA").filter(|path| !path.is_empty()) {
            Some(path) => PathBuf::from(path),
            None => PathBuf::from(env::var_os("LOCALAPPDATA").ok_or("LOCALAPPDATA is not set.")?).join("SendCopy"),
        };
        Ok(Self { socket: folder.join("agents.pipe") })
    }

    #[cfg(unix)]
    async fn connect(&self) -> Result<UnixStream, String> {
        UnixStream::connect(&self.socket).await.map_err(|_| CLOSED.into())
    }

    #[cfg(windows)]
    async fn connect(&self) -> Result<NamedPipeClient, String> {
        // SendCopy publishes a fresh pipe name each time the user allows agents.
        let id = std::fs::read_to_string(&self.socket).map_err(|_| CLOSED)?;
        if id.len() != 32 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(CLOSED.into());
        }
        let name = format!(r"\\.\pipe\SendCopy-{id}");
        for _ in 0..50 {
            match ClientOptions::new().open(&name) {
                Ok(pipe) => return Ok(pipe),
                // ERROR_PIPE_BUSY: another agent has the listening instance.
                Err(error) if error.raw_os_error() == Some(231) => tokio::time::sleep(Duration::from_millis(20)).await,
                Err(_) => break,
            }
        }
        Err(CLOSED.into())
    }

    pub async fn ask<T: DeserializeOwned>(&self, question: Value) -> Result<T, String> {
        timeout(Duration::from_secs(45), self.exchange(question)).await.map_err(|_| "SendCopy took too long to answer.")?
    }

    async fn exchange<T: DeserializeOwned>(&self, question: Value) -> Result<T, String> {
        let mut app = self.connect().await?;
        let mut line = Vec::new();
        app.write_all(format!("{question}\n").as_bytes()).await.map_err(|_| CLOSED)?;
        BufReader::new(app.take(LIMIT)).read_until(b'\n', &mut line).await.map_err(|_| CLOSED)?;
        let answer: Answer = serde_json::from_slice(&line).map_err(|_| CLOSED)?;
        if !answer.ok { return Err(answer.message.unwrap_or_else(|| "SendCopy refused this.".into())); }
        serde_json::from_value(answer.value).map_err(|_| "This version of SendCopy does not fit. The user has to update it.".into())
    }
}
