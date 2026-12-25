//! Transitional, deliberately narrow Engine.IO v4 / Socket.IO v5 adapter.
//! Default namespace, WebSocket transport, JSON events, and commands and ACKs
//! that may carry a single binary "chunk" attachment. Unsupported packet
//! shapes fail closed.
use crate::{events::{Event, EventQueue}, Error, Result, CHUNK_SIZE};
use bytes::Bytes;
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use std::{collections::HashMap, net::IpAddr, sync::{atomic::{AtomicBool, Ordering}, Arc}, time::Duration};
use tokio::{
    net::TcpStream,
    sync::{mpsc, oneshot, watch},
    time::{self, Instant},
};
use tokio_tungstenite::{
    connect_async_with_config,
    tungstenite::{protocol::WebSocketConfig, Message},
    MaybeTlsStream, WebSocketStream,
};
use url::Url;

const IO_TIMEOUT: Duration = Duration::from_secs(10);
// A full chunk on a slow uplink; the heartbeat detects dead connections.
const WRITE_TIMEOUT: Duration = Duration::from_secs(40);
const MAX_MESSAGE: usize = 512 * 1024;
const QUEUE_CAPACITY: usize = 256;
const MAX_PENDING: usize = 256;

type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

/// The successful answer to a command.
#[derive(Debug)]
pub(crate) struct Reply {
    pub data: Value,
    pub chunk: Option<Bytes>,
}

pub(crate) struct Session {
    commands: mpsc::Sender<Command>,
    challenge: watch::Receiver<Option<String>>,
    stop: watch::Sender<bool>,
    /// Whether the host already heard that this connection is gone.
    pub reported: AtomicBool,
}

struct Command {
    name: String,
    data: Value,
    chunk: Option<Bytes>,
    deadline: Instant,
    reply: oneshot::Sender<Result<Reply>>,
}

struct Pending {
    deadline: Instant,
    reply: oneshot::Sender<Result<Reply>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OpenPacket {
    ping_interval: u64,
    ping_timeout: u64,
}

enum Packet {
    Connected,
    Disconnected,
    Ping(String),
    Event(Event),
    /// An ACK whose chunk follows in the next binary message.
    ChunkAck(u64, Value),
    Ack(u64, Value),
}

/// Names the relay behind an address, always in the same way. All addresses of
/// this device are one relay: only a program on the device itself can answer there.
pub(crate) fn origin(server: &str) -> Result<String> {
    let url = endpoint(server)?;
    Ok(if is_loopback(&url) { "loopback".into() } else { url.origin().ascii_serialization() })
}

fn is_loopback(url: &Url) -> bool {
    url.host_str().is_some_and(|host| host == "localhost"
        || host.trim_matches(|c| c == '[' || c == ']').parse::<IpAddr>().is_ok_and(|ip| ip.is_loopback()))
}

fn endpoint(server: &str) -> Result<Url> {
    let mut url = Url::parse(server).map_err(|_| Error::Invalid("invalid server URL".into()))?;
    if !url.username().is_empty() || url.password().is_some()
        || url.query().is_some() || url.fragment().is_some()
        || !matches!(url.path(), "" | "/")
    {
        return Err(Error::Invalid("expected a server origin without credentials, path or query".into()));
    }
    if url.host_str().is_none() { return Err(Error::Invalid("missing server host".into())); }
    let scheme = match url.scheme() {
        "https" | "wss" => "wss",
        "http" | "ws" if is_loopback(&url) => "ws",
        _ => return Err(Error::Invalid("TLS is required outside loopback".into())),
    };
    url.set_scheme(scheme).map_err(|_| Error::Invalid("invalid server scheme".into()))?;
    url.set_path("/socket.io/");
    url.set_query(Some("EIO=4&transport=websocket"));
    Ok(url)
}

fn protocol(message: &str) -> Error {
    Error::Protocol(message.into())
}

fn parse_event(body: &str) -> Result<Event> {
    // This backend never requests client-side Socket.IO event ACKs, and it
    // always sends a single object argument in the default namespace.
    let mut parts: Vec<Value> = serde_json::from_str(body)
        .map_err(|_| protocol("malformed event payload"))?;
    if !(1..=2).contains(&parts.len()) {
        return Err(protocol("unsupported event arguments"));
    }
    let data = if parts.len() == 2 { parts.pop().unwrap() } else { json!({}) };
    let name = parts.pop().unwrap().as_str()
        .filter(|s| !s.is_empty() && s.len() <= 128)
        .ok_or_else(|| protocol("invalid event name"))?.to_owned();
    Ok(Event { name, data })
}

fn parse_ack(rest: &str) -> Result<(u64, Value)> {
    let end = rest.find('[').ok_or_else(|| protocol("invalid ACK packet"))?;
    let id = rest[..end].parse::<u64>().map_err(|_| protocol("invalid ACK id"))?;
    let mut parts: Vec<Value> = serde_json::from_str(&rest[end..])
        .map_err(|_| protocol("malformed ACK payload"))?;
    if parts.len() != 1 || !parts[0].is_object() {
        return Err(protocol("expected one ACK object"));
    }
    Ok((id, parts.remove(0)))
}

fn parse_text(text: &str) -> Result<Packet> {
    if let Some(ping) = text.strip_prefix('2') {
        return Ok(Packet::Ping(ping.to_owned()));
    }
    if text == "1" || text == "41" {
        return Ok(Packet::Disconnected);
    }
    if text.starts_with("40") {
        return Ok(Packet::Connected);
    }
    if let Some(body) = text.strip_prefix("42") {
        return Ok(Packet::Event(parse_event(body)?));
    }
    if let Some(rest) = text.strip_prefix("43") {
        let (id, data) = parse_ack(rest)?;
        return Ok(Packet::Ack(id, data));
    }
    if let Some(rest) = text.strip_prefix("461-") {
        let (id, mut data) = parse_ack(rest)?;
        let chunk = data.as_object_mut().and_then(|object| object.remove("chunk"));
        if chunk != Some(json!({"_placeholder": true, "num": 0})) {
            return Err(protocol("invalid binary placeholder"));
        }
        return Ok(Packet::ChunkAck(id, data));
    }
    if text.starts_with("44") {
        return Err(protocol("namespace connection refused"));
    }
    Err(protocol("unsupported Engine.IO/Socket.IO packet"))
}

fn encode_command(id: u64, name: &str, mut data: Value, binary: bool) -> Result<String> {
    if binary {
        let object = data.as_object_mut().ok_or_else(|| protocol("chunk metadata is not an object"))?;
        object.insert("chunk".into(), json!({"_placeholder": true, "num": 0}));
    }
    let body = serde_json::to_string(&json!([name, data]))
        .map_err(|_| protocol("cannot encode command"))?;
    Ok(format!("{}{id}{body}", if binary { "451-" } else { "42" }))
}

async fn write(socket: &mut Socket, message: Message) -> Result<()> {
    time::timeout(WRITE_TIMEOUT, socket.send(message)).await
        .map_err(|_| Error::Timeout("socket write".into()))?
        .map_err(|e| Error::Transport(e.to_string()))
}

pub(crate) async fn connect(server: &str, events: Arc<EventQueue>) -> Result<Session> {
    let url = endpoint(server)?;
    let config = WebSocketConfig::default()
        .max_message_size(Some(MAX_MESSAGE))
        .max_frame_size(Some(MAX_MESSAGE));
    let (mut socket, _) = time::timeout(
        IO_TIMEOUT,
        connect_async_with_config(url.as_str(), Some(config), true),
    ).await.map_err(|_| Error::Timeout("connect".into()))?
        .map_err(|e| Error::Transport(e.to_string()))?;

    let opening = time::timeout(IO_TIMEOUT, socket.next()).await
        .map_err(|_| Error::Timeout("Engine.IO handshake".into()))?
        .ok_or(Error::Disconnected)?
        .map_err(|e| Error::Transport(e.to_string()))?;
    let Message::Text(opening) = opening else {
        return Err(protocol("expected text open packet"));
    };
    let body = opening.as_str().strip_prefix('0')
        .ok_or_else(|| protocol("expected Engine.IO open packet"))?;
    let packet: OpenPacket = serde_json::from_str(body)
        .map_err(|_| protocol("invalid Engine.IO open packet"))?;
    let heartbeat_ms = packet.ping_interval.checked_add(packet.ping_timeout)
        .filter(|x| (1_000..=600_000).contains(x))
        .ok_or_else(|| protocol("invalid heartbeat duration"))?;
    let heartbeat = Duration::from_millis(heartbeat_ms);
    write(&mut socket, Message::Text("40".into())).await?;

    let (commands, command_rx) = mpsc::channel(QUEUE_CAPACITY);
    let (challenge_tx, challenge) = watch::channel(None);
    let (stop, stopped) = watch::channel(false);
    tokio::spawn(actor(socket, command_rx, events, challenge_tx, stopped, heartbeat));
    Ok(Session { commands, challenge, stop, reported: AtomicBool::new(false) })
}

impl Session {
    pub async fn request(&self, name: &str, data: Value, chunk: Option<Bytes>, timeout: Duration) -> Result<Reply> {
        let (reply, result) = oneshot::channel();
        let deadline = Instant::now().checked_add(timeout)
            .ok_or_else(|| Error::Invalid("timeout out of range".into()))?;
        self.commands.send(Command { name: name.into(), data, chunk, deadline, reply }).await
            .map_err(|_| Error::Disconnected)?;
        // The actor owns the actual timeout and never reuses an ACK ID.
        result.await.map_err(|_| Error::Disconnected)?
    }

    /// The relay pushes the authentication challenge right after connecting.
    pub async fn challenge(&self, timeout: Duration) -> Option<String> {
        let mut challenge = self.challenge.clone();
        time::timeout(timeout, async {
            challenge.wait_for(Option::is_some).await.ok()?.clone()
        }).await.ok()?
    }

    pub fn close(&self) { let _ = self.stop.send(true); }
    pub fn is_closed(&self) -> bool { self.commands.is_closed() || *self.stop.borrow() }
    /// Resolves when the connection has ended for any reason.
    pub async fn closed(&self) { self.commands.closed().await }
    /// True the first time only.
    pub fn report_closed(&self) -> bool { !self.reported.swap(true, Ordering::AcqRel) }
}

fn outcome(data: Value, chunk: Option<Bytes>) -> Result<Reply> {
    if data["success"] == true { return Ok(Reply { data, chunk }); }
    let reason = data["code"].as_str().unwrap_or("rejected").to_owned();
    let message = data["error"].as_str().unwrap_or("The relay refused the request.").to_owned();
    Err(match data["retryAfterMs"].as_u64() {
        Some(ms) => Error::RetryLater { reason, message, after: Duration::from_millis(ms.min(600_000)) },
        None => Error::Rejected { reason, message },
    })
}

async fn actor(
    mut socket: Socket,
    mut commands: mpsc::Receiver<Command>,
    events: Arc<EventQueue>,
    challenge: watch::Sender<Option<String>>,
    mut stopped: watch::Receiver<bool>,
    heartbeat: Duration,
) {
    let mut pending = HashMap::<u64, Pending>::new();
    let mut next_id = 1u64;
    let mut chunk_header: Option<(u64, Value)> = None;
    let mut heartbeat_deadline = Instant::now() + heartbeat;
    let mut tick = time::interval(Duration::from_millis(100));

    let _reason: Result<()> = async {
        loop {
            tokio::select! {
                _ = async { let _ = stopped.wait_for(|stop| *stop).await; } => break,
                command = commands.recv() => {
                    let Some(command) = command else { break };
                    if Instant::now() >= command.deadline {
                        let _ = command.reply.send(Err(Error::Timeout(command.name)));
                        continue;
                    }
                    if pending.len() >= MAX_PENDING {
                        let _ = command.reply.send(Err(Error::Busy));
                        continue;
                    }
                    if command.chunk.as_ref().is_some_and(|bytes| bytes.is_empty() || bytes.len() > CHUNK_SIZE) {
                        let _ = command.reply.send(Err(Error::Invalid("invalid chunk length".into())));
                        continue;
                    }
                    let id = next_id;
                    next_id = next_id.checked_add(1).ok_or_else(|| protocol("ACK id exhausted"))?;
                    let text = encode_command(id, &command.name, command.data, command.chunk.is_some())?;
                    if text.len() > MAX_MESSAGE {
                        let _ = command.reply.send(Err(Error::Invalid("command too large".into())));
                        continue;
                    }
                    pending.insert(id, Pending { deadline: command.deadline, reply: command.reply });
                    write(&mut socket, Message::Text(text.into())).await?;
                    if let Some(bytes) = command.chunk {
                        write(&mut socket, Message::Binary(bytes)).await?;
                    }
                },
                message = socket.next() => {
                    let message = message.ok_or(Error::Disconnected)?
                        .map_err(|e| Error::Transport(e.to_string()))?;
                    match message {
                        Message::Text(text) => {
                            match parse_text(text.as_str())? {
                                Packet::Ping(payload) => {
                                    heartbeat_deadline = Instant::now() + heartbeat;
                                    write(&mut socket, Message::Text(format!("3{payload}").into())).await?;
                                },
                                Packet::Disconnected => return Err(Error::Disconnected),
                                packet => {
                                    // No interleaved event/ACK may split a binary header and its attachment.
                                    if chunk_header.is_some() {
                                        return Err(protocol("missing binary attachment"));
                                    }
                                    match packet {
                                        // Late ACKs are ignored, never assigned to a new command.
                                        Packet::Ack(id, data) => if let Some(waiter) = pending.remove(&id) {
                                            let _ = waiter.reply.send(outcome(data, None));
                                        },
                                        Packet::ChunkAck(id, data) => chunk_header = Some((id, data)),
                                        Packet::Event(event) => match event.name.as_str() {
                                            "auth-challenge" => {
                                                let _ = challenge.send(event.data["challenge"].as_str().map(str::to_owned));
                                            },
                                            "auth-success" | "pong" => (),
                                            "clipboard-update" if event.data["requestReceipt"] == true => {
                                                let receipt = json!(["mcp-clipboard-received", {"id": event.data["id"]}]);
                                                events.push(event);
                                                write(&mut socket, Message::Text(format!("42{receipt}").into())).await?;
                                            },
                                            _ => events.push(event),
                                        },
                                        _ => (),
                                    }
                                }
                            }
                        },
                        Message::Binary(bytes) => {
                            let (id, data) = chunk_header.take().ok_or_else(|| protocol("unexpected binary attachment"))?;
                            if bytes.is_empty() || bytes.len() > CHUNK_SIZE {
                                return Err(protocol("invalid binary chunk size"));
                            }
                            if let Some(waiter) = pending.remove(&id) {
                                let _ = waiter.reply.send(outcome(data, Some(bytes)));
                            }
                        },
                        Message::Ping(bytes) => write(&mut socket, Message::Pong(bytes)).await?,
                        Message::Close(_) => return Err(Error::Disconnected),
                        // Tungstenite handles WebSocket control frames.
                        _ => (),
                    }
                },
                _ = tick.tick() => {
                    let now = Instant::now();
                    if now >= heartbeat_deadline {
                        return Err(Error::Timeout("heartbeat".into()));
                    }
                    let expired: Vec<u64> = pending.iter().filter(|(_, p)| now >= p.deadline)
                        .map(|(id, _)| *id).collect();
                    for id in expired {
                        if let Some(waiter) = pending.remove(&id) {
                            let _ = waiter.reply.send(Err(Error::Timeout("ACK".into())));
                        }
                    }
                }
            }
        }
        Ok(())
    }.await;

    // All pending and queued commands are resolved on shutdown (oneshot
    // receiver maps dropped replies to Disconnected).
    for (_, waiter) in pending {
        let _ = waiter.reply.send(Err(Error::Disconnected));
    }
    drop(commands);
    let _ = time::timeout(Duration::from_secs(1), socket.close(None)).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requires_tls_except_loopback_and_rejects_credentials() {
        assert_eq!(endpoint("https://example.com").unwrap().as_str(),
            "wss://example.com/socket.io/?EIO=4&transport=websocket");
        assert!(endpoint("http://127.0.0.1:3000").is_ok());
        assert!(endpoint("http://[::1]:3000").is_ok());
        assert!(endpoint("http://example.com").is_err());
        assert!(endpoint("https://user:secret@example.com").is_err());
    }

    #[test]
    fn each_relay_has_one_name() {
        for same in ["https://Relay.example", "wss://relay.example:443/", "https://relay.example:443"] {
            assert_eq!(origin(same).unwrap(), "wss://relay.example", "{same}");
        }
        assert_eq!(origin("https://relay.example:8443").unwrap(), "wss://relay.example:8443");
        for same in ["http://localhost:3000", "ws://127.0.0.1:4000", "http://[::1]:3000", "https://127.0.0.2"] {
            assert_eq!(origin(same).unwrap(), "loopback", "{same}");
        }
        assert!(origin("http://relay.example").is_err());
    }

    #[tokio::test]
    async fn https_sends_a_tls_client_hello() {
        use tokio::io::AsyncReadExt;

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = async {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut header = [0; 6];
            socket.read_exact(&mut header).await.unwrap();
            assert_eq!(header[0], 22); // TLS handshake record
            assert_eq!(header[5], 1); // ClientHello
        };
        let url = format!("https://{address}");
        let client = connect(&url, Arc::default());
        let (_, result) = time::timeout(Duration::from_secs(5), async {
            tokio::join!(server, client)
        }).await.unwrap();
        // The test server closes after receiving the hello.
        assert!(result.is_err());
    }

    #[test]
    fn parses_ack_and_binary_attachment_metadata() {
        assert!(matches!(parse_text("437[{\"success\":true}]").unwrap(), Packet::Ack(7, _)));
        let Packet::ChunkAck(9, data) = parse_text(
            "461-9[{\"success\":true,\"chunk\":{\"_placeholder\":true,\"num\":0},\"chunkIndex\":0}]"
        ).unwrap() else { panic!("expected header") };
        assert_eq!(data["chunkIndex"], 0);
        assert!(data.get("chunk").is_none());
        assert!(parse_text("461-9[{\"success\":true}]").is_err());
        assert!(parse_text("462-9[{\"success\":true}]").is_err());
        assert!(parse_text("451-[\"binary-event\",{}]").is_err());
        assert!(parse_text("431[]").is_err());
        let encoded = encode_command(9, "transfer-v2-put", json!({"chunkIndex":0}), true).unwrap();
        assert!(encoded.starts_with("451-9["));
        assert!(encoded.contains("\"_placeholder\":true"));
    }
    #[tokio::test]
    async fn mcp_clipboard_receipt_confirms_queued_event() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let fake = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut peer = tokio_tungstenite::accept_async(tcp).await.unwrap();
            peer.send(Message::Text(
                "0{\"sid\":\"test\",\"pingInterval\":5000,\"pingTimeout\":5000}".into()
            )).await.unwrap();
            let start = peer.next().await.unwrap().unwrap();
            assert_eq!(start.into_text().unwrap().as_str(), "40");
            peer.send(Message::Text("40{}".into())).await.unwrap();

            peer.send(Message::Text(r#"42["clipboard-update",{"id":"c1","requestReceipt":true}]"#.into())).await.unwrap();
            let reply = peer.next().await.unwrap().unwrap().into_text().unwrap();
            assert_eq!(reply.as_str(), r#"42["mcp-clipboard-received",{"id":"c1"}]"#);
        });
        let events = Arc::new(EventQueue::default());
        let _session = connect(&format!("http://{address}"), events.clone()).await.unwrap();
        tokio::time::timeout(Duration::from_secs(3), fake).await.unwrap().unwrap();
        assert_eq!(events.pop().unwrap().data["id"], "c1");
    }

    #[tokio::test]
    async fn lost_ack_cannot_resolve_a_later_request() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let fake = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut peer = tokio_tungstenite::accept_async(tcp).await.unwrap();
            peer.send(Message::Text(
                "0{\"sid\":\"test\",\"pingInterval\":5000,\"pingTimeout\":5000}".into()
            )).await.unwrap();
            let start = peer.next().await.unwrap().unwrap();
            assert_eq!(start.into_text().unwrap().as_str(), "40");
            peer.send(Message::Text("40{}".into())).await.unwrap();

            let first = peer.next().await.unwrap().unwrap().into_text().unwrap();
            assert!(first.as_str().starts_with("421["));
            // Deliberately never ACK until the next request is emitted.
            let second = peer.next().await.unwrap().unwrap().into_text().unwrap();
            assert!(second.as_str().starts_with("422["));
            peer.send(Message::Text("431[{\"success\":true,\"value\":\"old\"}]".into())).await.unwrap();
            peer.send(Message::Text("432[{\"success\":true,\"value\":\"new\"}]".into())).await.unwrap();
        });
        let session = connect(&format!("http://{address}"), Arc::default()).await.unwrap();
        assert!(matches!(
            session.request("request-first", json!({}), None, Duration::from_millis(150)).await,
            Err(Error::Timeout(_))
        ));
        let reply = session.request("request-second", json!({}), None, Duration::from_secs(3)).await.unwrap();
        assert_eq!(reply.data["value"], "new");
        fake.await.unwrap();
    }

    #[tokio::test]
    async fn chunk_ack_survives_an_interleaved_ping() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let fake = tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut peer = tokio_tungstenite::accept_async(tcp).await.unwrap();
            peer.send(Message::Text(
                "0{\"sid\":\"test\",\"pingInterval\":5000,\"pingTimeout\":5000}".into()
            )).await.unwrap();
            assert_eq!(peer.next().await.unwrap().unwrap().into_text().unwrap().as_str(), "40");
            peer.send(Message::Text("40{}".into())).await.unwrap();
            assert!(peer.next().await.unwrap().unwrap().into_text().unwrap().as_str().starts_with("421["));
            peer.send(Message::Text(
                "461-1[{\"success\":true,\"chunk\":{\"_placeholder\":true,\"num\":0}}]".into()
            )).await.unwrap();
            peer.send(Message::Text("2".into())).await.unwrap();
            peer.send(Message::Binary(vec![0, 255, 7].into())).await.unwrap();
            assert_eq!(peer.next().await.unwrap().unwrap().into_text().unwrap().as_str(), "3");
        });
        let session = connect(&format!("http://{address}"), Arc::default()).await.unwrap();
        let reply = session.request("pull", json!({}), None, Duration::from_secs(3)).await.unwrap();
        assert_eq!(reply.chunk.unwrap().as_ref(), [0, 255, 7]);
        fake.await.unwrap();
        // The closed connection is visible to waiting callers and new commands.
        session.closed().await;
        assert!(matches!(session.request("late", json!({}), None, Duration::from_secs(1)).await, Err(Error::Disconnected)));
        assert!(session.report_closed() && !session.report_closed());
    }

    #[test]
    fn refusals_keep_their_code_and_retry_hint() {
        let refused = outcome(json!({"success":false,"code":"unavailable","error":"gone"}), None).unwrap_err();
        assert_eq!(refused.reason(), Some("unavailable"));
        let later = outcome(json!({"success":false,"code":"rate_limited","error":"wait","retryAfterMs":1500}), None).unwrap_err();
        assert!(matches!(later, Error::RetryLater { after, .. } if after == Duration::from_millis(1500)));
    }
}
