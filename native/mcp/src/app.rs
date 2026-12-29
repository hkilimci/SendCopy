//! Talks to the SendCopy app of the same user. Each question is a connection of
//! its own: one line of JSON goes there, and one comes back.
use serde::{de::DeserializeOwned, Deserialize};
use serde_json::Value;
use std::{env, path::{Path, PathBuf}, time::Duration};
use tokio::{io::{AsyncReadExt, AsyncWriteExt}, net::UnixStream, time::timeout};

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
    pub fn find() -> Result<Self, String> {
        if let Some(socket) = env::var_os("SENDCOPY_AGENT_SOCKET") { return Ok(Self { socket: socket.into() }); }
        let home = env::var_os("HOME").filter(|home| !home.is_empty()).ok_or("HOME is not set.")?;
        Ok(Self { socket: Path::new(&home).join("Library/Application Support/SendCopyNative/agents.sock") })
    }

    pub async fn ask<T: DeserializeOwned>(&self, question: Value) -> Result<T, String> {
        timeout(Duration::from_secs(45), self.exchange(question)).await.map_err(|_| "SendCopy took too long to answer.")?
    }

    async fn exchange<T: DeserializeOwned>(&self, question: Value) -> Result<T, String> {
        let mut app = UnixStream::connect(&self.socket).await.map_err(|_| CLOSED)?;
        let mut line = Vec::new();
        app.write_all(format!("{question}\n").as_bytes()).await.map_err(|_| CLOSED)?;
        app.take(LIMIT).read_to_end(&mut line).await.map_err(|_| CLOSED)?;
        let answer: Answer = serde_json::from_slice(&line).map_err(|_| CLOSED)?;
        if !answer.ok { return Err(answer.message.unwrap_or_else(|| "SendCopy refused this.".into())); }
        serde_json::from_value(answer.value).map_err(|_| "This version of SendCopy does not fit. The user has to update it.".into())
    }
}
