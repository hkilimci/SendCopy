//! Shared SendCopy client: one implementation of the encryption, of groups and
//! saved devices, and of texts and files over the relay and directly. The relay
//! sees no content. `docs/encryption-protocol.md` describes the protocol.
mod error;
mod events;
pub mod clipboard_bundle;
pub mod codes;
pub mod e2e;
mod disk;
pub mod ffi;
mod group;
mod lan;
mod meet;
mod store;
mod text;
mod transfer_v2;
mod transport;

pub use e2e::{files::Content, trust::Rule};
pub use error::{Error, Result};
pub use events::{Event, OFFLINE, RESYNC};
pub use lan::{available_lan_ipv4, LanPreference};
pub use text::{Delivery, SentText};
pub use transfer_v2::{remove_partial, Confirmation, FileToSend, IncomingFile, ReceivedFile, SentFile, TransferControl, TransferOptions, TransferState, TransferTransport};

use base64::{engine::general_purpose::STANDARD, Engine as _};
use e2e::{keys::DeviceKey, trust::Trust};
use events::EventQueue;
use serde::Serialize;
use serde_json::{json, Value};
use std::{collections::HashSet, path::PathBuf, sync::{atomic::{AtomicBool, Ordering}, Arc, Mutex, MutexGuard, PoisonError, RwLock, Weak}, time::{Duration, SystemTime, UNIX_EPOCH}};
use store::Store;
use tokio::{sync::watch, time::{self, Instant}};
use transport::Session;
use zeroize::Zeroizing;

pub const CHUNK_SIZE: usize = 256 * 1024;
/// Only rejects nonsense. The relay itself carries files up to 50 GB, and the
/// limit of a direct transfer is the free space of the receiver.
pub const MAX_FILE_SIZE: u64 = 1 << 40;
const COMMAND_TIMEOUT: Duration = Duration::from_secs(20);

/// Something about groups, saved devices or connections has changed. The host reads [`Client::devices`] again.
pub const DEVICES: &str = "devices-changed";

pub struct Settings {
    pub server: String,
    /// Only the core writes here. The app leaves the folder out of backups.
    pub folder: PathBuf,
    pub name: String,
    pub platform: String,
    /// Begins as a new device if the stored state is damaged. The old one is lost.
    pub reset: bool,
}

/// This device as others see it.
#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo { pub device_id: String, pub device_name: String, pub platform: String }

/// One device with one relay connection that restores itself. Clones share it,
/// and every method may run at the same time as the others: a device can send,
/// receive and listen for events in parallel.
#[derive(Clone)]
pub struct Client(Arc<Inner>);

struct Inner {
    server: String,
    origin: String,
    store: Store,
    /// Locked only for a moment and never while something is sent. Whoever needs both locks takes `meetings` first.
    trust: Mutex<Trust>,
    meetings: Mutex<meet::Meetings>,
    texts: Mutex<text::Texts>,
    offers: tokio::sync::Mutex<transfer_v2::Offers>,
    /// Counts the changes of `trust`, for transfers that end with a removal.
    trusted: watch::Sender<u64>,
    /// The devices that a message reaches now.
    online: Mutex<HashSet<DeviceKey>>,
    /// Members that the host has not heard of yet. Their name comes a moment later.
    newcomers: Mutex<Vec<(DeviceKey, std::time::Instant)>>,
    /// When to read the member log again although nothing has changed, and how long the pause before was.
    group_retry: Mutex<(Option<std::time::Instant>, Duration)>,
    /// The four words of the group.
    words: Mutex<Option<String>>,
    /// The code of the last one-time meeting. It lets this device send one file.
    one_time_code: Mutex<Option<String>>,
    saving: tokio::sync::Mutex<()>,
    /// Held while the member log is read or changed.
    grouping: tokio::sync::Mutex<()>,
    session: RwLock<Arc<Session>>,
    /// Held while replacing the session, so only one caller reconnects.
    reconnecting: tokio::sync::Mutex<()>,
    /// Versions of the card and the session key that the relay has.
    announced: Mutex<(u64, u64)>,
    /// From the relay, for the core.
    signals: Arc<EventQueue>,
    /// From the core, for the host.
    events: EventQueue,
    offers_changed: tokio::sync::Notify,
    /// Whether the host has heard that the group stands still.
    warns: AtomicBool,
    closed: watch::Sender<bool>,
}

impl Drop for Inner {
    fn drop(&mut self) {
        if let Ok(session) = self.session.get_mut() { session.close(); }
    }
}

/// Failures that a fresh connection can fix.
fn needs_reconnect(error: &Error) -> bool {
    matches!(error, Error::Timeout(_) | Error::Disconnected | Error::Transport(_))
        || error.reason() == Some("unauthenticated")
}

fn now_ms() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |since| since.as_millis() as u64) }

fn b64(bytes: impl AsRef<[u8]>) -> String { STANDARD.encode(bytes) }

/// A base64 field of an answer of the relay.
fn bytes_of(data: &Value, key: &str) -> Result<Vec<u8>> {
    data[key].as_str().and_then(|text| STANDARD.decode(text).ok()).ok_or_else(|| Error::Protocol(format!("missing {key}")))
}

fn required_string(data: &Value, key: &str) -> Result<String> {
    data[key].as_str().filter(|value| !value.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| Error::Protocol(format!("missing {key}")))
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> { mutex.lock().unwrap_or_else(PoisonError::into_inner) }

fn load(store: &Store, settings: &Settings) -> Result<Trust> {
    let now = std::time::Instant::now();
    let stored = store.read(store::STATE).and_then(|package| package.map(|package| Trust::open(&package, now_ms(), now)).transpose());
    match stored {
        Ok(Some(trust)) => Ok(trust),
        Err(Error::Io(error)) => Err(error.into()),
        Err(_) if !settings.reset => Err(Error::rejected("state_damaged", "The keys of this device cannot be read. It has to begin again as a new device.")),
        Ok(None) | Err(_) => Trust::new(e2e::random(), &settings.name, &settings.platform, now_ms(), now),
    }
}

impl Client {
    /// Opens the state of this device and connects it. `key` is 32 random bytes that the host keeps in the secure storage
    /// of the system. Without an earlier state the device is a new one.
    pub async fn connect(settings: &Settings, key: &[u8; 32]) -> Result<Self> {
        let origin = transport::origin(&settings.server)?;
        let store = Store::open(&settings.folder, key)?;
        let mut trust = load(&store, settings)?;
        trust.rename(&settings.name, &settings.platform)?;
        let client = Self(Arc::new(Inner {
            server: settings.server.clone(), origin, store,
            trust: Mutex::new(trust), meetings: Mutex::default(), texts: Mutex::default(), offers: tokio::sync::Mutex::default(),
            trusted: watch::Sender::new(0), online: Mutex::default(), newcomers: Mutex::default(), group_retry: Mutex::default(), words: Mutex::default(), one_time_code: Mutex::default(),
            saving: tokio::sync::Mutex::default(), grouping: tokio::sync::Mutex::default(),
            session: RwLock::new(Arc::new(Session::none())), reconnecting: tokio::sync::Mutex::default(), announced: Mutex::default(),
            signals: Arc::default(), events: EventQueue::default(), offers_changed: tokio::sync::Notify::new(),
            warns: AtomicBool::new(false), closed: watch::Sender::new(false),
        }));
        client.save().await?;
        client.restore().await?;
        tokio::spawn(run(Arc::downgrade(&client.0), client.0.signals.clone(), client.0.closed.subscribe()));
        Ok(client)
    }

    pub fn device(&self) -> DeviceInfo {
        let trust = self.trust();
        DeviceInfo { device_id: trust.key().device_id(), device_name: trust.card().name.clone(), platform: trust.card().platform.clone() }
    }

    /// Ends the connection for good and lets go of the state. Running operations return `Disconnected`.
    pub fn close(&self) {
        self.0.closed.send_replace(true);
        self.session().close();
        self.0.store.close();
    }

    fn trust(&self) -> MutexGuard<'_, Trust> { lock(&self.0.trust) }

    fn is_closed(&self) -> bool { *self.0.closed.borrow() }

    fn session(&self) -> Arc<Session> { self.0.session.read().unwrap_or_else(PoisonError::into_inner).clone() }

    fn emit(&self, name: &str, data: Value) { self.0.events.push(Event::new(name, data)); }

    /// Who is trusted or connected has changed.
    fn changed(&self) {
        self.0.trusted.send_modify(|count| *count += 1);
        self.emit(DEVICES, json!({}));
    }

    // ---- State on the disk

    /// Writes what changed. After an error it stays marked as changed, and the next call or the next second tries again.
    async fn save(&self) -> Result<()> {
        let client = self.clone();
        // On its own, because the caller can be cancelled while the disk is busy.
        tokio::spawn(async move { client.save_now().await }).await.map_err(|_| Error::Transport("the disk task failed".into()))?
    }

    async fn save_now(&self) -> Result<()> {
        let _one = self.0.saving.lock().await;
        let Some((generation, package)) = self.trust().package() else { return Ok(()) };
        let written = self.write(store::STATE, package).await;
        let mut trust = self.trust();
        if written.is_ok() { trust.stored(generation); } else { trust.not_stored(); }
        written
    }

    async fn write(&self, name: &str, content: Zeroizing<Vec<u8>>) -> Result<()> {
        let (inner, name) = (self.0.clone(), name.to_owned());
        tokio::task::spawn_blocking(move || inner.store.write(&name, &content)).await
            .map_err(|_| Error::Transport("the disk task failed".into()))?
    }

    // ---- Connection

    /// Replace a dead session. Retries until the deadline, then reports
    /// `Disconnected`. Callers that arrive meanwhile share the result.
    async fn reconnect(&self, dead: &Arc<Session>, deadline: Instant) -> Result<()> {
        dead.close();
        let mut closed = self.0.closed.subscribe();
        tokio::select! {
            _ = async { let _ = closed.wait_for(|closed| *closed).await; } => Err(Error::Disconnected),
            result = time::timeout_at(deadline, self.replace(dead)) => result.unwrap_or(Err(Error::Disconnected)),
        }
    }

    async fn replace(&self, dead: &Arc<Session>) -> Result<()> {
        let _guard = self.0.reconnecting.lock().await;
        let mut backoff = Duration::from_millis(200);
        loop {
            if !Arc::ptr_eq(&self.session(), dead) { return Ok(()); }
            match self.restore().await {
                Ok(()) => {
                    self.emit(RESYNC, json!({"cause":"reconnected"}));
                    return Ok(());
                }
                Err(Error::RetryLater { after, .. }) => time::sleep(after).await,
                Err(error) if needs_reconnect(&error) => time::sleep(backoff).await,
                Err(error) => return Err(error),
            }
            backoff = (backoff * 2).min(Duration::from_secs(5));
        }
    }

    /// Signs in and catches up with everything that changed meanwhile. Only then others can use the new session.
    /// Transfers do not depend on the connection, so running ones continue.
    async fn restore(&self) -> Result<()> {
        let session = Arc::new(self.authenticate().await?);
        if let Err(error) = self.settle(&session).await {
            session.close();
            return Err(error);
        }
        *self.0.session.write().unwrap_or_else(PoisonError::into_inner) = session;
        Ok(())
    }

    /// Opens a connection and signs in. A relay under heavy load can miss the first
    /// packet of a connection and then closes it, which only a new connection fixes.
    async fn authenticate(&self) -> Result<Session> {
        const ATTEMPTS: u32 = 3;
        let mut attempt = 1;
        loop {
            let session = transport::connect(&self.0.server, self.0.signals.clone()).await?;
            match self.sign_in(&session).await {
                Ok(()) => return Ok(session),
                Err(Error::Disconnected) if attempt < ATTEMPTS => attempt += 1,
                Err(error) => return Err(error),
            }
        }
    }

    async fn sign_in(&self, session: &Session) -> Result<()> {
        // The relay pushes the challenge; ask for it if that push got lost.
        let challenge = match session.challenge(Duration::from_secs(2)).await {
            Some(challenge) => challenge,
            None => required_string(&session.ask("get-auth-challenge", json!({})).await?, "challenge")?,
        };
        let (mut answer, versions) = self.announcement()?;
        answer["origin"] = json!(self.0.origin);
        answer["signature"] = json!(b64(self.trust().login(&self.0.origin, &challenge)));
        session.ask("auth-response", answer).await?;
        *lock(&self.0.announced) = versions;
        Ok(())
    }

    /// Card and session key of this device with their versions.
    fn announcement(&self) -> Result<(Value, (u64, u64))> {
        let trust = self.trust();
        let me = trust.me()?;
        Ok((json!({"card": b64(me.card.bytes()), "session": b64(me.session.bytes())}), (me.card.version, me.session.counter)))
    }

    async fn settle(&self, session: &Session) -> Result<()> {
        self.tell_senders(session).await?;
        // Whatever else is wrong with the group, the saved devices still work.
        if let Err(error) = self.follow_group(session).await { if needs_reconnect(&error) { return Err(error); } }
        self.read_peers(session).await?;
        self.ask_again(session).await?;
        self.read_requests(session).await
    }

    /// Run a control command. It is never repeated after an unclear outcome,
    /// only when the relay certainly did not execute it.
    async fn command(&self, name: &str, payload: Value) -> Result<Value> {
        for retry in [true, false] {
            let session = self.session();
            if !session.is_closed() {
                match session.ask(name, payload.clone()).await {
                    Err(error) if retry && error.reason() == Some("unauthenticated") => {}
                    result => return result,
                }
            } else if !retry { break; }
            self.reconnect(&session, Instant::now() + COMMAND_TIMEOUT).await?;
        }
        Err(Error::Disconnected)
    }

    // ---- Work in the background

    /// A signal of the relay. Only these mean something, and nothing of the relay reaches the host as it is: it could
    /// look like a text or a result of the core.
    async fn handle(&self, session: &Session, signal: Event) {
        // A failure shows as a lost connection, and the next one reads everything again.
        match signal.name.as_str() {
            "message" => self.receive_message(session, signal).await,
            "group-changed" => { let _ = self.follow_group(session).await; }
            "peers-changed" => { let _ = self.read_peers(session).await; }
            "meet-requests-changed" => { let _ = self.read_requests(session).await; }
            "meet-message" => self.meeting_message(session, &signal.data).await,
            "meet-ended" => self.meeting_ended(&signal.data),
            "transfer-v2-offers" => {
                self.0.offers_changed.notify_waiters();
                self.emit("offers-changed", json!({}));
            }
            RESYNC => {
                let _ = self.settle(session).await;
                self.0.offers_changed.notify_waiters();
                self.emit(RESYNC, json!({"cause":"overflow"}));
            }
            "relay-usage-warning" => {
                let number = |name: &str| signal.data[name].as_u64();
                self.emit("relay-usage-warning", json!({"groupBytes": number("groupBytes"), "groupLimit": number("groupLimit"), "resetsAt": number("resetsAt")}));
            }
            _ => {}
        }
    }

    /// Once a second.
    async fn maintain(&self, session: &Session) {
        let (is_unsaved, warning) = {
            let mut trust = self.trust();
            trust.refresh(now_ms(), std::time::Instant::now());
            trust.expire_one_time(std::time::Instant::now());
            (trust.is_changed(), trust.warning(std::time::Instant::now()).is_some())
        };
        if is_unsaved && self.save().await.is_err() { return; }
        if let Ok((payload, versions)) = self.announcement() {
            if *lock(&self.0.announced) != versions && session.ask("announce", payload).await.is_ok() { *lock(&self.0.announced) = versions; }
        }
        self.end_late_meeting(session);
        self.tell_newcomers();
        // The relay could not give or take the member log. Without it the group stands still.
        let is_due = lock(&self.0.group_retry).0.take_if(|at| *at <= std::time::Instant::now()).is_some();
        if is_due { let _ = self.follow_group(session).await; }
        if self.0.warns.swap(warning, Ordering::Relaxed) != warning { self.emit(DEVICES, json!({})); }
    }

    /// Next event for the host. The core reconnects on its own: it reports `core-offline` once and `core-resync` when it
    /// is back. `Timeout` means nothing happened.
    pub async fn next_event(&self, timeout: Duration) -> Result<Event> {
        let deadline = Instant::now() + timeout;
        let mut closed = self.0.closed.subscribe();
        loop {
            if let Some(event) = self.0.events.pop() { return Ok(event); }
            if self.is_closed() { return Err(Error::Disconnected); }
            tokio::select! {
                _ = self.0.events.ready.notified() => {}
                _ = async { let _ = closed.wait_for(|closed| *closed).await; } => {}
                _ = time::sleep_until(deadline) => return Err(Error::Timeout("event".into())),
            }
        }
    }

    /// The file traffic of this month: `groupBytes` of this device's group,
    /// `groupLimit` if the relay limits it, `resetsAt`.
    pub async fn relay_usage(&self) -> Result<Value> {
        let mut usage = self.command("transfer-v2-usage", json!({})).await?;
        if let Some(usage) = usage.as_object_mut() { usage.remove("success"); }
        if usage["groupBytes"].is_u64() { Ok(usage) } else { Err(Error::Protocol("missing groupBytes".into())) }
    }
}

/// Answers other devices and keeps the connection. It holds no client while it waits, so it ends with the last one.
async fn run(inner: Weak<Inner>, signals: Arc<EventQueue>, mut closed: watch::Receiver<bool>) {
    let mut tick = time::interval(Duration::from_secs(1));
    tick.set_missed_tick_behavior(time::MissedTickBehavior::Delay);
    loop {
        let Some(client) = inner.upgrade().map(Client) else { return };
        if client.is_closed() { return; }
        let session = client.session();
        if session.is_closed() {
            if session.report_closed() {
                client.connection_lost();
                client.emit(OFFLINE, json!({}));
            }
            if let Err(error) = client.reconnect(&session, Instant::now() + Duration::from_secs(10)).await {
                if !needs_reconnect(&error) { time::sleep(Duration::from_secs(5)).await; }
            }
            continue;
        }
        // Somebody else can replace the session meanwhile, and then the signals are those of the new one.
        while !client.session().is_closed() {
            let Some(signal) = signals.pop() else { break };
            client.handle(&client.session(), signal).await;
        }
        drop(client);
        let is_due = tokio::select! {
            _ = signals.ready.notified() => false,
            _ = session.closed() => false,
            _ = closed.changed() => false,
            _ = tick.tick() => true,
        };
        if is_due { if let Some(client) = inner.upgrade().map(Client) { client.maintain(&session).await; } }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message;

    #[tokio::test]
    async fn connect_survives_a_relay_that_missed_the_first_packet() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let relay = tokio::spawn(async move {
            for attempt in 1..=2 {
                let (tcp, _) = listener.accept().await.unwrap();
                let mut peer = tokio_tungstenite::accept_async(tcp).await.unwrap();
                let open = r#"0{"sid":"test","pingInterval":5000,"pingTimeout":5000}"#;
                peer.send(Message::Text(open.into())).await.unwrap();
                assert_eq!(peer.next().await.unwrap().unwrap().into_text().unwrap().as_str(), "40");
                // The first time nothing answers until the next packet ends the connection.
                if attempt == 1 { let _ = peer.next().await; continue; }
                peer.send(Message::Text("40{}".into())).await.unwrap();
                peer.send(Message::Text(r#"42["auth-challenge",{"challenge":"YWJj"}]"#.into())).await.unwrap();
                let answer = peer.next().await.unwrap().unwrap().into_text().unwrap();
                assert!(answer.contains("auth-response") && answer.contains(r#""origin":"loopback""#));
                let empty = json!([{"success":true, "peers":[], "requests":[]}]);
                peer.send(Message::Text(format!("431{empty}").into())).await.unwrap();
                for id in 2..=4 {
                    peer.next().await.unwrap().unwrap();
                    peer.send(Message::Text(format!("43{id}{empty}").into())).await.unwrap();
                }
            }
        });
        let folder = tempfile::tempdir().unwrap();
        let settings = Settings { server: format!("http://{address}"), folder: folder.path().into(), name: "Test".into(), platform: "macos".into(), reset: false };
        let client = Client::connect(&settings, &[7; 32]).await.unwrap();
        assert_eq!(client.device().device_name, "Test");
        relay.await.unwrap();
    }
}
