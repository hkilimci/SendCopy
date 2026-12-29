//! Shared SendCopy client: one implementation for authentication, pairing,
//! device operations, clipboard messaging, and verified relay transfers.
mod error;
mod events;
pub mod clipboard_bundle;
mod disk;
mod identity;
mod lan;
pub mod ffi;
mod transfer;
mod transfer_v2;
mod transport;

pub use error::{Error, Result};
pub use identity::{DeviceInfo, Identity};
pub use lan::{available_lan_ipv4, LanPreference};
pub use transfer::{Confirmation, FileRoute, ReceivedFile, SentFile, TransferTransport};
pub use events::{Event, OFFLINE, RESYNC};
pub use transfer_v2::{remove_partial, ResumableOffer, ResumableOptions, TransferControl};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{sync::{Arc, Mutex, RwLock}, time::{Duration, SystemTime, UNIX_EPOCH}};
use tokio::time::{self, Instant};
use uuid::Uuid;
use events::EventQueue;
use transport::Session;

pub const CHUNK_SIZE: usize = 256 * 1024;
/// Only rejects nonsense. The relay itself carries files up to 50 GB, and the
/// limit of a direct transfer is the free space of the receiver.
pub const MAX_FILE_SIZE: u64 = 1 << 40;
const COMMAND_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum DeviceAction { Ask, Allow, Deny, OneTimeCode }

/// One authenticated relay connection that restores itself. Clones share it,
/// and every method may run at the same time as the others: a device can send,
/// receive and listen for events in parallel.
#[derive(Clone)]
pub struct Client(Arc<Inner>);

struct Inner {
    server: String,
    identity: Mutex<Identity>,
    fingerprint: Mutex<String>,
    session: RwLock<Arc<Session>>,
    /// Held while replacing the session, so only one caller reconnects.
    reconnecting: tokio::sync::Mutex<()>,
    pairing_code: Mutex<Option<String>>,
    events: Arc<EventQueue>,
    closed: tokio::sync::watch::Sender<bool>,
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

/// Opens a connection and signs in. A relay under heavy load can miss the first
/// packet of a connection and then closes it, which only a new connection fixes.
async fn authenticate(server: &str, identity: &Identity, events: Arc<EventQueue>) -> Result<(Session, String)> {
    const ATTEMPTS: u32 = 3;
    let mut attempt = 1;
    loop {
        let session = transport::connect(server, events.clone()).await?;
        match sign_in(&session, identity).await {
            Ok(fingerprint) => return Ok((session, fingerprint)),
            Err(Error::Disconnected) if attempt < ATTEMPTS => attempt += 1,
            Err(error) => return Err(error),
        }
    }
}

async fn sign_in(session: &Session, identity: &Identity) -> Result<String> {
    // The relay pushes the challenge; ask for it if that push got lost.
    let challenge = match session.challenge(Duration::from_secs(2)).await {
        Some(challenge) => challenge,
        None => required_string(&session.request("get-auth-challenge", json!({}), None, COMMAND_TIMEOUT).await?.data, "challenge")?,
    };
    let ack = session.request("auth-response", identity.challenge_response(&challenge)?, None, COMMAND_TIMEOUT).await?;
    required_string(&ack.data, "fingerprint")
}

impl Client {
    pub async fn connect(server: &str, identity: &Identity) -> Result<Self> {
        let events = Arc::new(EventQueue::default());
        let identity = identity.for_relay(&transport::origin(server)?);
        let (session, fingerprint) = authenticate(server, &identity, events.clone()).await?;
        Ok(Self(Arc::new(Inner {
            server: server.into(),
            identity: Mutex::new(identity),
            fingerprint: Mutex::new(fingerprint),
            session: RwLock::new(Arc::new(session)),
            reconnecting: tokio::sync::Mutex::new(()),
            pairing_code: Mutex::new(None),
            events,
            closed: tokio::sync::watch::Sender::new(false),
        })))
    }

    pub fn device(&self) -> DeviceInfo { self.0.identity.lock().expect("identity lock").info().clone() }
    pub fn fingerprint(&self) -> String { self.0.fingerprint.lock().expect("fingerprint lock").clone() }

    /// End the connection for good. Running operations return `Disconnected`.
    pub fn close(&self) {
        self.0.closed.send_replace(true);
        self.session().close();
    }

    fn session(&self) -> Arc<Session> { self.0.session.read().expect("session lock").clone() }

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
                Ok(()) => return Ok(()),
                Err(Error::RetryLater { after, .. }) => time::sleep(after).await,
                Err(error) if needs_reconnect(&error) => time::sleep(backoff).await,
                Err(error) => return Err(error),
            }
            backoff = (backoff * 2).min(Duration::from_secs(5));
        }
    }

    /// Authenticate again and restore the group membership. Transfers do not
    /// depend on the socket, so running ones continue on the new session.
    async fn restore(&self) -> Result<()> {
        let identity = self.0.identity.lock().expect("identity lock").clone();
        let (session, fingerprint) = authenticate(&self.0.server, &identity, self.0.events.clone()).await?;
        let code = self.pairing_code();
        let mut membership = "none";
        if let Some(code) = &code {
            membership = "active";
            match session.request("transfer-v2-reattach", json!({"pairingCode":code}), None, COMMAND_TIMEOUT).await {
                Ok(_) => {}
                // Removed while offline. Routes without a group still work.
                Err(error) if error.reason() == Some("membership_unavailable") => {
                    self.set_pairing_code(None);
                    membership = "lost";
                }
                Err(error) => return Err(error),
            }
        }
        *self.0.fingerprint.lock().expect("fingerprint lock") = fingerprint;
        *self.0.session.write().expect("session lock") = Arc::new(session);
        self.0.events.push(Event { name: RESYNC.into(), data: json!({"cause":"reconnected","membership":membership}) });
        Ok(())
    }

    fn pairing_code(&self) -> Option<String> { self.0.pairing_code.lock().expect("pairing lock").clone() }
    fn set_pairing_code(&self, code: Option<&str>) {
        *self.0.pairing_code.lock().expect("pairing lock") = code.map(str::to_owned);
    }

    /// Run a control command. It is never repeated after an unclear outcome,
    /// only when the relay certainly did not execute it.
    pub(crate) async fn command(&self, name: &str, payload: Value) -> Result<Value> {
        for retry in [true, false] {
            let session = self.session();
            if !session.is_closed() {
                match session.request(name, payload.clone(), None, COMMAND_TIMEOUT).await {
                    Err(error) if retry && error.reason() == Some("unauthenticated") => {}
                    result => return result.map(|reply| reply.data),
                }
            } else if !retry { break; }
            self.reconnect(&session, Instant::now() + COMMAND_TIMEOUT).await?;
        }
        Err(Error::Disconnected)
    }

    pub async fn generate_pairing_code(&self) -> Result<String> {
        let ack = self.command("generate-pairing-code", json!({})).await?;
        required_string(&ack, "pairingCode")
    }

    /// Creates a group that stays closed: a member has to accept every further
    /// device. `open_pairing` can still open it.
    pub async fn generate_closed_pairing_code(&self) -> Result<String> {
        let ack = self.command("generate-pairing-code", json!({"approval":true})).await?;
        required_string(&ack, "pairingCode")
    }

    /// Lets new devices join this device's group for some minutes. Returns the
    /// pairing code and `validitySeconds`.
    pub async fn open_pairing(&self) -> Result<Value> {
        let ack = self.command("open-pairing", json!({})).await?;
        Ok(json!({
            "pairingCode": required_string(&ack, "pairingCode")?,
            "validitySeconds": ack["validitySeconds"],
        }))
    }

    /// The host persists the last pairing code and calls `reattach` with it
    /// after a new `connect`. Later reconnections restore it automatically.
    ///
    /// The reason `approval_required` means that the members were asked. Call
    /// `pair` again after the event `join-answered`, or when `join_state` says
    /// `approved`.
    pub async fn pair(&self, code: &str) -> Result<Value> {
        let result = self.command("pair-device", json!({
            "pairingCode": code,
            "deviceInfo": self.device(),
        })).await?;
        self.set_pairing_code(Some(code));
        Ok(result)
    }

    /// What became of this device's wish to join: `pending`, `approved` or `none`.
    pub async fn join_state(&self, code: &str) -> Result<String> {
        required_string(&self.command("get-join-state", json!({"pairingCode":code})).await?, "state")
    }

    pub async fn cancel_join(&self) -> Result<()> {
        self.command("cancel-join-request", json!({})).await?;
        Ok(())
    }

    /// Devices that wait for an answer of this group. The event
    /// `join-requests-changed` tells when to read them again.
    pub async fn join_requests(&self) -> Result<Value> {
        self.list("get-join-requests", "requests").await
    }

    pub async fn answer_join(&self, device_id: &str, accept: bool) -> Result<()> {
        self.command("answer-join-request", json!({"deviceId":device_id,"accept":accept})).await?;
        Ok(())
    }

    /// Restore an existing membership; never recreate a removed device.
    pub async fn reattach(&self, code: &str) -> Result<()> {
        self.command("transfer-v2-reattach", json!({"pairingCode":code})).await?;
        self.set_pairing_code(Some(code));
        Ok(())
    }

    pub async fn leave_group(&self) -> Result<()> {
        self.command("leave-group", json!({})).await?;
        self.set_pairing_code(None);
        Ok(())
    }

    pub async fn remove_device(&self, target_device_id: &str) -> Result<()> {
        let group = self.pairing_code();
        match self.command("remove-device", json!({"targetDeviceId":target_device_id})).await {
            Ok(_) => Ok(()),
            Err(err @ Error::Timeout(_)) => {
                // Never replay a removal after an ambiguous timeout: the target
                // may have been explicitly paired again in the meantime.
                if let Some(code) = group {
                    if let Ok(status) = self.command("remove-device-status", json!({
                        "pairingCode": code, "targetDeviceId": target_device_id,
                    })).await {
                        if status.get("removed").and_then(Value::as_bool) == Some(true) {
                            return Ok(());
                        }
                    }
                }
                Err(err)
            }
            Err(err) => Err(err),
        }
    }

    pub async fn add_known_device(&self, device: &DeviceInfo, fingerprint: Option<&str>, action: DeviceAction, tag: Option<&str>) -> Result<Value> {
        self.command("add-known-device", json!({
            "knownDeviceInfo": {
                "deviceId": device.device_id,
                "deviceName": device.device_name,
                "platform": device.platform,
                "fingerprint": fingerprint,
            },
            "settings": {"transferType":"both", "action":action, "tag":tag},
        })).await
    }

    /// Set an explicit incoming transfer policy; knownDeviceId is the
    /// record identifier returned by the backend, not the remote device ID.
    pub async fn set_known_device_action(&self, known_device_id: &str, action: DeviceAction) -> Result<()> {
        self.command("update-known-device-settings", json!({
            "knownDeviceId":known_device_id, "settings":{"action":action}
        })).await?;
        Ok(())
    }

    /// Changes the given fields of a known device. An empty tag removes it.
    pub async fn update_known_device(&self, known_device_id: &str, action: Option<DeviceAction>, tag: Option<&str>) -> Result<()> {
        let mut settings = serde_json::Map::new();
        if let Some(action) = action { settings.insert("action".into(), json!(action)); }
        if let Some(tag) = tag { settings.insert("tag".into(), json!(tag)); }
        self.command("update-known-device-settings", json!({"knownDeviceId":known_device_id, "settings":settings})).await?;
        Ok(())
    }

    /// Devices that exchanged a one-time code with this one and are not saved.
    pub async fn contacts(&self) -> Result<Value> {
        self.list("get-contacts", "contacts").await
    }

    pub async fn delete_known_device(&self, known_device_id: &str) -> Result<()> {
        self.command("delete-known-device", json!({"knownDeviceId":known_device_id})).await?;
        Ok(())
    }

    pub async fn update_device_info(&self, device_name: String, platform: String) -> Result<()> {
        let updated = DeviceInfo::new(self.device().device_id, device_name, platform)?;
        self.command("update-device-info", json!({"deviceInfo":updated})).await?;
        self.0.identity.lock().expect("identity lock").update_info(updated);
        Ok(())
    }

    pub async fn create_one_time_file(&self,name:&str,size:u64,mime_type:Option<&str>)->Result<Value> {
        self.command("create-one-time-file",json!({"fileName":name,"fileSize":size,"mimeType":mime_type})).await
    }

    /// Repeating a claim from the same device is safe. Stored text arrives in
    /// the answer: save it, then call `confirm_one_time_text`. A file arrives
    /// as a `one-time` offer from the creator.
    pub async fn claim_one_time_transfer(&self,code:&str)->Result<Value> {
        self.command("claim-one-time-transfer",json!({"code":code})).await
    }

    pub async fn confirm_one_time_text(&self,code:&str)->Result<()> {
        self.command("one-time-received",json!({"code":code})).await?;
        Ok(())
    }

    /// Current state of a code this device created or claimed.
    pub async fn one_time_status(&self,code:&str)->Result<Value> {
        self.command("one-time-status",json!({"code":code})).await
    }

    pub async fn known_devices(&self) -> Result<Value> {
        self.list("get-known-devices", "knownDevices").await
    }

    /// The file traffic of this month: `groupBytes` of this device's group,
    /// `groupLimit` if the relay limits it, `resetsAt`.
    pub async fn relay_usage(&self) -> Result<Value> {
        let mut usage = self.command("transfer-v2-usage", json!({})).await?;
        if let Some(usage) = usage.as_object_mut() { usage.remove("success"); }
        if usage["groupBytes"].is_u64() { Ok(usage) } else { Err(Error::Protocol("missing groupBytes".into())) }
    }

    async fn list(&self, name: &str, key: &str) -> Result<Value> {
        let ack = self.command(name, json!({})).await?;
        ack.get(key).filter(|value| value.is_array()).cloned()
            .ok_or_else(|| Error::Protocol(format!("missing {key}")))
    }

    pub async fn check_known_device(&self, target_device_id: &str) -> Result<Value> {
        self.command("check-known-device", json!({"targetDeviceId":target_device_id})).await
    }

    /// Text clipboard uses the existing backend clipboard schema. Images and
    /// other binary clipboard formats are handled by a later versioned schema.
    /// A relay ACK is not an end-to-end recipient delivery confirmation.
    pub async fn send_text(&self, target_device_id: &str, text: &str, known_device: bool) -> Result<Value> {
        if target_device_id.trim().is_empty() {
            return Err(Error::Invalid("a target device is required".into()));
        }
        let mut message = text_message(text)?;
        message["targetDeviceId"] = json!(target_device_id);
        message["knownDeviceTransfer"] = json!(known_device);
        self.command("sync-clipboard", message).await
    }

    /// Sends a text to every connected device of the group.
    pub async fn send_text_to_group(&self, text: &str) -> Result<Value> {
        self.command("sync-clipboard", text_message(text)?).await
    }

    pub async fn accept_clipboard(&self, offer_id: &str) -> Result<()> {
        self.command("clipboard-accept", json!({"clipboardTransferId": offer_id})).await?;
        Ok(())
    }

    pub async fn reject_clipboard(&self, offer_id: &str) -> Result<()> {
        self.command("clipboard-reject", json!({"clipboardTransferId": offer_id})).await?;
        Ok(())
    }

    /// Next relay event. This call also notices a lost connection: it reports
    /// `core-offline` once, and later calls reconnect in the background of the
    /// wait. `Timeout` means nothing happened, `Disconnected` still offline.
    pub async fn next_event(&self, timeout: Duration) -> Result<Event> {
        let deadline = Instant::now() + timeout;
        loop {
            if let Some(event) = self.0.events.pop() { return Ok(event); }
            if *self.0.closed.borrow() { return Err(Error::Disconnected); }
            let session = self.session();
            if session.is_closed() {
                if session.report_closed() { return Ok(Event { name: OFFLINE.into(), data: json!({}) }); }
                self.reconnect(&session, deadline).await?;
                continue;
            }
            tokio::select! {
                _ = self.0.events.ready.notified() => {}
                _ = session.closed() => {}
                _ = time::sleep_until(deadline) => return Err(Error::Timeout("event".into())),
            }
        }
    }
}

pub(crate) fn text_message(text: &str) -> Result<Value> {
    let timestamp = SystemTime::now().duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Invalid("system clock is before epoch".into()))?.as_millis();
    Ok(json!({
        "id": Uuid::new_v4().to_string(),
        "text": text,
        "timestamp": u64::try_from(timestamp).map_err(|_| Error::Invalid("timestamp overflow".into()))?,
    }))
}

fn required_string(data: &Value, key: &str) -> Result<String> {
    data[key].as_str().filter(|value| !value.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| Error::Protocol(format!("missing {key}")))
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
        let identity = Identity::from_seed(DeviceInfo::new("test", "Test", "macos").unwrap(), &[7; 32]).unwrap();
        let shared_key = identity.public_key_base64();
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
                assert!(answer.as_str().contains("auth-response"));
                assert!(!answer.as_str().contains(&shared_key), "a relay could sign in to another one as this device");
                peer.send(Message::Text(r#"431[{"success":true,"fingerprint":"ok"}]"#.into())).await.unwrap();
            }
        });
        let client = Client::connect(&format!("http://{address}"), &identity).await.unwrap();
        assert_eq!(client.fingerprint(), "ok");
        relay.await.unwrap();
    }
}
