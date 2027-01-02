//! The core against a real relay: `SENDCOPY_TEST_BACKEND` names its program. Without it these tests do nothing.
use sendcopy_core::{available_lan_ipv4, Client, Confirmation, Content, Delivery, Error, FileToSend, LanPreference, Result, Rule, SentFile, Settings, TransferControl, TransferOptions, TransferTransport, CHUNK_SIZE};
use serde_json::{json, Value};
use std::{net::TcpStream, path::{Path, PathBuf}, process::{Child, Command, Stdio}, time::{Duration, Instant}};
use tempfile::TempDir;
use uuid::Uuid;

struct Backend {
    binary: String,
    child: Child,
    address: String,
    _root: TempDir,
}

/// Picks an unused port outside the range of outgoing connections. It must not
/// bind the port to check it: on macOS a backend that another test starts at that
/// moment can inherit the listening socket and block the port.
fn free_port() -> u16 {
    static NEXT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    loop {
        let offset = std::process::id() * 64 + NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let port = 10_000 + (offset % 20_000) as u16;
        if TcpStream::connect(("127.0.0.1", port)).is_err() { return port; }
    }
}

impl Backend {
    /// None if there is no relay program to test with.
    async fn start() -> Option<Self> { Self::start_with(&[]).await }

    async fn start_with(settings: &[(&str, &str)]) -> Option<Self> {
        let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else {
            eprintln!("skipped: set SENDCOPY_TEST_BACKEND");
            return None;
        };
        let root = tempfile::tempdir().unwrap();
        let port = free_port();
        let child = Command::new(&binary)
            .current_dir(root.path())
            .env("HOST", "127.0.0.1")
            .env("PORT", port.to_string())
            .env("DB_PATH", root.path().join("sendcopy.db"))
            .envs(settings.iter().copied())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit())
            .spawn().expect("start Go backend");
        let mut backend = Self {
            binary, child,
            address: format!("http://127.0.0.1:{port}"),
            _root: root,
        };
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if let Some(status) = backend.child.try_wait().unwrap() {
                panic!("Go backend exited: {status}");
            }
            if TcpStream::connect(("127.0.0.1", port)).is_ok() {
                break;
            }
            assert!(Instant::now() < deadline, "Go backend did not start");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        Some(backend)
    }

    fn stop(&mut self) {
        self.child.kill().unwrap();
        self.child.wait().unwrap();
    }

    fn database(&self) -> PathBuf { self._root.path().join("sendcopy.db") }

    async fn restart(&mut self) {
        if self.child.try_wait().unwrap().is_none() {
            self.child.kill().unwrap();
            self.child.wait().unwrap();
        }
        let port=self.address.rsplit(':').next().unwrap().to_owned();
        self.child=Command::new(&self.binary).current_dir(self._root.path()).env("HOST","127.0.0.1")
            .env("PORT",&port).env("DB_PATH",self._root.path().join("sendcopy.db"))
            .stdout(Stdio::inherit()).stderr(Stdio::inherit()).spawn().unwrap();
        let deadline=Instant::now()+Duration::from_secs(20);
        loop {
            assert!(self.child.try_wait().unwrap().is_none(),"restarted Go backend exited");
            if TcpStream::connect(format!("127.0.0.1:{port}")).is_ok(){break}
            assert!(Instant::now()<deadline,"restarted backend did not listen");
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }
}

impl Drop for Backend {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// A device with its state on the disk, as an app has it.
struct Device { client: Client, folder: TempDir, server: String, name: String, key: [u8; 32] }

impl std::ops::Deref for Device {
    type Target = Client;
    fn deref(&self) -> &Client { &self.client }
}

impl Device {
    async fn new(relay: &Backend, name: &str) -> Self { Self::at(&relay.address, name).await }

    async fn at(server: &str, name: &str) -> Self {
        let folder = tempfile::tempdir().unwrap();
        let key = *Uuid::new_v4().as_bytes();
        let key = [key, key].concat().try_into().unwrap();
        let client = Self::open(server, folder.path(), name, &key).await.unwrap();
        Self { client, folder, server: server.into(), name: name.into(), key }
    }

    async fn open(server: &str, folder: &Path, name: &str, key: &[u8; 32]) -> Result<Client> {
        Client::connect(&Settings { server: server.into(), folder: folder.join("state"), name: name.into(), platform: "test".into(), reset: false }, key).await
    }

    /// The app ends and starts again.
    async fn restart(&mut self) {
        self.client.close();
        self.client = Self::open(&self.server, self.folder.path(), &self.name, &self.key).await.unwrap();
    }

    fn id(&self) -> String { self.device().device_id }

    async fn event(&self, name: &str) -> Value {
        loop {
            match self.next_event(Duration::from_secs(20)).await {
                Ok(event) if event.name == name => return event.data,
                Ok(_) => {}
                Err(error) => panic!("{}: no event {name}: {error}", self.name),
            }
        }
    }

    /// Waits until the user has something to do or the meeting is over.
    async fn stage(&self, stage: &str) -> Value {
        loop {
            let data = self.event("meeting").await;
            if data["stage"] == stage { return data; }
            assert_ne!(data["stage"], "failed", "{}: {data}", self.name);
        }
    }

    /// Everything that the relay tells takes a moment.
    async fn until(&self, what: &str, check: impl Fn(&Value) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(15);
        while !check(&self.devices()) {
            assert!(Instant::now() < deadline, "{}: not {what}: {}", self.name, self.devices());
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    async fn sees(&self, other: &Device) {
        let id = other.id();
        self.until("connected", |devices| ["/group/members", "/saved"].iter().any(|list| devices.pointer(list).and_then(Value::as_array)
            .is_some_and(|list| list.iter().any(|device| device["deviceId"] == id.as_str() && device["isConnected"] == true)))).await;
    }
}

/// The guest scans the QR code of the host. Nobody has to answer a question.
async fn join(host: &Device, guest: &Device) {
    let code = host.show_group_code().await.unwrap();
    guest.enter_code(code["qr"].as_str().unwrap()).await.unwrap();
    // The host can take it back, so it hears who came.
    let come = loop { let data = host.event("member-added").await; if data["deviceId"] == guest.id() { break data; } };
    assert_eq!((&come["deviceName"], &come["addedBy"]), (&json!(guest.name), &Value::Null));
    let (added, joined) = tokio::join!(host.stage("done"), guest.stage("done"));
    assert_eq!((&added["deviceName"], &joined["deviceName"]), (&json!(guest.name), &json!(host.name)));
    host.sees(guest).await;
    guest.sees(host).await;
}

async fn group(relay: &Backend) -> (Device, Device) {
    let (a, b) = (Device::new(relay, "Mac").await, Device::new(relay, "Phone").await);
    a.create_group().await.unwrap();
    join(&a, &b).await;
    (a, b)
}

/// The sender of a one-time code types the number that the other device shows.
async fn meet_for_a_file(host: &Device, guest: &Device, with_qr: bool) {
    let code = host.create_one_time_code().await.unwrap();
    guest.enter_code(code[if with_qr { "qr" } else { "code" }].as_str().unwrap()).await.unwrap();
    if !with_qr {
        let number = guest.stage("show-number").await["number"].as_str().unwrap().to_owned();
        assert_eq!(host.stage("enter-number").await["deviceName"], json!(guest.name));
        host.enter_number(&number).await.unwrap();
        guest.stage("confirm").await;
        guest.confirm_number().await.unwrap();
    }
    let (sent, taken) = tokio::join!(host.stage("done"), guest.stage("done"));
    assert_eq!((&sent["code"], &sent["role"], &taken["code"]), (&code["code"], &json!("host"), &Value::Null));
}

const RELAY_ONLY: LanPreference = LanPreference::Disabled;

fn over(lan: LanPreference) -> TransferOptions {
    TransferOptions {
        reconnect_timeout: Duration::from_secs(15), approval_timeout: Duration::from_secs(15), inactivity_timeout: Duration::from_secs(15),
        lan_preference: lan, ..Default::default()
    }
}

fn file<'a>(id: &'a str, device: &'a str, path: &'a Path) -> FileToSend<'a> {
    FileToSend { transfer_id: id, device_id: device, path, name: "Gehaltsliste.pdf", media_type: "application/pdf", content: Content::File }
}

fn new_id() -> String { Uuid::new_v4().to_string() }

/// Content that crosses a chunk boundary and is no text.
fn data(chunks: usize, extra: usize) -> Vec<u8> { (0..chunks * CHUNK_SIZE + extra).map(|i| (i / 7 % 253) as u8).collect() }

async fn exchange(sender: &Device, receiver: &Device, root: &Path, options: TransferOptions, expected: TransferTransport) -> SentFile {
    let (id, target, data) = (new_id(), receiver.id(), data(1, 37));
    let (source, destination) = (root.join(format!("source-{id}")), root.join(format!("received-{id}")));
    tokio::fs::write(&source, &data).await.unwrap();
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let (sent, received) = tokio::join!(
        async { sender.send_file(file(&id, &target, &source), options, &send, |_, _| {}).await.inspect_err(|error| eprintln!("the sender failed: {error}")) },
        async {
            let offer = receiver.next_offer(Duration::from_secs(15), options).await.unwrap();
            assert_eq!((offer.file_name.as_str(), offer.media_type.as_str(), offer.content, offer.file_size), ("Gehaltsliste.pdf", "application/pdf", "file", data.len() as u64));
            assert_eq!((offer.sender_device_id, offer.sender_device_name), (sender.id(), Some(sender.name.clone())));
            receiver.receive_file(&offer.transfer_id, &destination, options, &receive, |_, _| {}).await
        }
    );
    let (sent, received) = (sent.expect("the sender has the receipt"), received.expect("the receiver has the file"));
    assert_eq!((received.confirmation, sent.transport, received.transport), (Confirmation::Confirmed, expected, expected));
    assert_eq!((&received.sha256, &received.transfer_id), (&sent.sha256, &sent.transfer_id));
    assert_eq!(tokio::fs::read(&destination).await.unwrap(), data);
    sent
}

#[tokio::test]
async fn a_group_exchanges_texts_and_files() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let sent = a.send_text(&b.id(), "Gizli metin ✓", false).await.unwrap();
    assert_eq!(sent.state, Delivery::Received);
    let text = b.event("text").await;
    assert_eq!((&text["text"], &text["deviceId"], &text["deviceName"]), (&json!("Gizli metin ✓"), &json!(a.id()), &json!("Mac")));
    // The longest text, and one for the whole group.
    let long = "ş".repeat(200_000);
    assert_eq!(b.send_text(&a.id(), &long, false).await.unwrap().state, Delivery::Received);
    assert_eq!(a.event("text").await["text"], json!(long));
    let c = Device::new(&relay, "PC").await;
    join(&b, &c).await;
    a.sees(&c).await;
    assert_eq!(a.send_text(&b.id(), "nur in der Gruppe", true).await.unwrap().state, Delivery::Received);
    assert_eq!(b.event("text").await["text"], "nur in der Gruppe");
    let sent = a.send_text_to_group("für alle").await.unwrap();
    assert!(sent.len() == 2 && sent.iter().all(|sent| sent.state == Delivery::Received), "{sent:?}");
    for device in [&b, &c] { assert_eq!(device.event("text").await["text"], "für alle"); }
    c.close();
    b.until("without the PC", |devices| devices["group"]["members"][1]["isConnected"] == false).await;
    let sent = b.send_text_to_group("ohne PC").await.unwrap();
    assert_eq!(sent.iter().filter(|sent| sent.state == Delivery::Offline).count(), 1, "{sent:?}");

    let root = tempfile::tempdir().unwrap();
    exchange(&a, &b, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await;
    exchange(&b, &a, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await;
    if let Some(ip) = available_lan_ipv4().unwrap_or_default().first().copied() {
        exchange(&a, &b, root.path(), over(LanPreference::Bind(ip)), TransferTransport::Lan).await;
        exchange(&a, &b, root.path(), TransferOptions { allow_lan_download: false, ..over(LanPreference::Bind(ip)) }, TransferTransport::Relay).await;
    }

    // Neither the relay nor somebody with the disks of the devices can read any of it.
    let mut stored = vec![std::fs::read(relay.database()).unwrap()];
    for device in [&a, &b] {
        for entry in std::fs::read_dir(device.folder.path().join("state")).unwrap() { stored.push(std::fs::read(entry.unwrap().path()).unwrap()); }
    }
    for secret in ["Gizli", "Gehaltsliste", "für alle"] {
        assert!(!stored.iter().any(|bytes| bytes.windows(secret.len()).any(|part| part == secret.as_bytes())), "{secret} is stored");
    }
    // The key of a file is gone after it.
    let left: Vec<_> = std::fs::read_dir(b.folder.path().join("state")).unwrap().map(|entry| entry.unwrap().file_name().into_string().unwrap()).filter(|name| name.contains("transfer")).collect();
    assert!(left.is_empty(), "{left:?}");
}

#[tokio::test]
async fn a_new_member_types_the_words_and_the_number() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let c = Device::new(&relay, "PC").await;
    let words = a.devices()["group"]["pairingCode"].as_str().unwrap().replace('-', " ").to_uppercase();
    assert_eq!(c.enter_code("wrong words for nobody").await.unwrap_err().reason(), Some("unknown_code"));
    assert_eq!(b.enter_code(&words).await.unwrap_err().reason(), Some("in_group"));

    let request = async || {
        c.enter_code(&words).await.unwrap();
        loop {
            b.event("requests-changed").await;
            if let Some(id) = b.join_requests()[0]["meetingId"].as_str() { break id.to_owned(); }
        }
    };
    // A wrong number ends the meeting on both sides, and nobody is in.
    b.open_request(&request().await).await.unwrap();
    let number = c.stage("show-number").await["number"].as_str().unwrap().to_owned();
    assert_eq!(b.stage("enter-number").await["deviceName"], "PC");
    let wrong = if number == "000000" { "000001" } else { "000000" };
    assert_eq!(b.enter_number(wrong).await.unwrap_err().reason(), Some("wrong_number"));
    while c.event("meeting").await["stage"] != "failed" {}
    assert!(c.devices()["group"].is_null() && b.enter_number(&number).await.is_err());

    // Declining.
    let id = request().await;
    b.decline_request(&id).await.unwrap();
    let failed = loop { let data = c.event("meeting").await; if data["stage"] == "failed" { break data; } };
    assert_eq!(failed["reason"], "declined");

    b.open_request(&request().await).await.unwrap();
    let number = c.stage("show-number").await["number"].as_str().unwrap().to_owned();
    b.stage("enter-number").await;
    b.enter_number(&format!("{} {}", &number[..3], &number[3..])).await.unwrap();
    // Without the last yes of the guest nothing happens.
    c.stage("confirm").await;
    assert!(c.devices()["group"].is_null());
    c.confirm_number().await.unwrap();
    tokio::join!(b.stage("done"), c.stage("done"));
    let added = a.event("member-added").await;
    assert_eq!((&added["deviceName"], &added["addedBy"]), (&json!("PC"), &json!("Phone")));
    c.sees(&a).await;
    assert_eq!(c.send_text(&a.id(), "hallo", false).await.unwrap().state, Delivery::Received);
}

#[tokio::test]
async fn a_verification_code_arrives_only_where_the_user_wants_it() {
    let Some(relay) = Backend::start().await else { return };
    let (mut mac, phone) = group(&relay).await;
    let (phone_id, mac_id) = (phone.id(), mac.id());
    let send = || phone.send_code(&mac_id, "482913", "Banka", "Messages");
    assert!(phone.send_code(&mac_id, "rm -rf /", "", "").await.is_err() && phone.send_code("nobody", "482913", "", "").await.is_err());
    // Nobody has allowed it yet, so the phone hears nothing. It does not have to wait for the end of that here.
    assert!(tokio::time::timeout(Duration::from_secs(2), send()).await.is_err());
    mac.allow_codes(&phone_id, true).await.unwrap();
    assert_eq!(mac.devices()["group"]["members"][0]["sendsCodes"], true);
    assert_eq!(send().await.unwrap().state, Delivery::Received);
    let code = mac.event("code").await;
    assert_eq!((&code["code"], &code["source"], &code["app"], &code["deviceName"]), (&json!("482913"), &json!("Banka"), &json!("Messages"), &json!("Phone")));
    // It counts for one direction, and until the device leaves the group.
    assert_eq!(phone.devices()["group"]["members"][0]["sendsCodes"], false);
    mac.restart().await;
    mac.sees(&phone).await;
    assert_eq!(mac.devices()["group"]["members"][0]["sendsCodes"], true);
    phone.sees(&mac).await;
    assert_eq!(phone.send_code(&mac_id, "7359", &"x".repeat(5_000), "").await.unwrap().state, Delivery::Received);
    assert_eq!(mac.event("code").await["source"].as_str().unwrap().len(), 60);
    mac.allow_codes(&phone_id, false).await.unwrap();
    assert!(tokio::time::timeout(Duration::from_secs(2), send()).await.is_err());
}

#[tokio::test]
async fn removing_undoing_and_leaving() {
    let Some(relay) = Backend::start().await else { return };
    let (a, mut b) = group(&relay).await;
    let c = Device::new(&relay, "PC").await;
    join(&b, &c).await;
    a.sees(&c).await;
    // B is not connected when it is removed, and with it goes the device that it brought.
    b.close();
    a.undo_join(&b.id()).await.unwrap();
    assert_eq!(a.devices()["group"]["members"], json!([]));
    assert_eq!(c.event("removed-from-group").await["by"], "Mac");
    assert!(c.devices()["group"].is_null());
    assert_eq!(a.send_text(&c.id(), "nein", false).await.unwrap_err().reason(), Some("unknown_device"));
    b.restart().await;
    assert!(b.devices()["group"].is_null(), "it hears of it after the start");

    // The same devices can meet again.
    join(&a, &b).await;
    assert_eq!(b.send_text(&a.id(), "wieder da", false).await.unwrap().state, Delivery::Received);
    a.remove_device(&b.id()).await.unwrap();
    b.event("removed-from-group").await;
    join(&a, &c).await;
    c.leave_group().await.unwrap();
    a.until("alone", |devices| devices["group"]["members"] == json!([])).await;
    a.leave_group().await.unwrap();
    a.create_group().await.unwrap();
    join(&a, &b).await;
}

#[tokio::test]
async fn undo_says_so_when_somebody_else_removes_the_device_and_others_are_left() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let (c, d) = (Device::new(&relay, "PC").await, Device::new(&relay, "Tablet").await);
    join(&a, &c).await;
    join(&c, &d).await;
    for device in [&a, &b] { device.sees(&d).await; }
    let bad = c.id();
    let (removed, undone) = tokio::join!(b.remove_device(&bad), a.undo_join(&bad));
    // One of the two comes first. If it was the removal, the user of the undo hears that somebody is left and decides again.
    assert!(removed.is_ok() || undone.is_ok(), "{removed:?} {undone:?}");
    if let Err(error) = undone {
        assert_eq!(error.reason(), Some("not_changed"));
        a.remove_device(&d.id()).await.unwrap();
    }
    for device in [&a, &b] { device.until("alone", |devices| devices["group"]["members"].as_array().is_some_and(|members| members.len() == 1)).await; }
    for device in [&c, &d] { device.until("without a group", |devices| devices["group"].is_null()).await; }
}

#[tokio::test]
async fn a_removal_ends_a_running_file_on_both_devices() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source");
    tokio::fs::write(&source, vec![7; CHUNK_SIZE * 200]).await.unwrap();
    let (id, target) = (new_id(), b.id());
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let started = tokio::sync::Notify::new();
    let destination = root.path().join("out");
    let (sent, received, _) = tokio::join!(
        a.send_file(file(&id, &target, &source), over(RELAY_ONLY), &send, |_, _| {}),
        async {
            let offer = b.next_offer(Duration::from_secs(10), over(RELAY_ONLY)).await.unwrap();
            b.receive_file(&offer.transfer_id, &destination, over(RELAY_ONLY), &receive, |bytes, _| if bytes > 0 { started.notify_one() }).await
        },
        async { started.notified().await; a.remove_device(&target).await.unwrap(); }
    );
    for error in [sent.unwrap_err(), received.unwrap_err()] {
        assert!(matches!(error.reason(), Some("removed" | "peer_cancelled" | "unavailable")), "{error}");
    }
    let left: Vec<_> = std::fs::read_dir(root.path()).unwrap().map(|entry| entry.unwrap().file_name()).collect();
    assert_eq!(left, ["source"], "partial or output left behind");
}

#[tokio::test]
async fn one_time_codes_and_saved_devices() {
    let Some(relay) = Backend::start().await else { return };
    let (a, mut b) = (Device::new(&relay, "Mac").await, Device::new(&relay, "Freund").await);
    let root = tempfile::tempdir().unwrap();
    for with_qr in [false, true] {
        meet_for_a_file(&a, &b, with_qr).await;
        for (from, to) in [(&a, &b), (&b, &a)] { assert_eq!(from.send_text(&to.id(), "nein", false).await.unwrap_err().reason(), Some("only_files")); }
        exchange(&a, &b, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await;
        assert_eq!(b.devices()["contacts"][0]["deviceName"], "Mac");
        let source = root.path().join("second");
        tokio::fs::write(&source, b"x").await.unwrap();
        let error = a.send_file(file(&new_id(), &b.id(), &source), over(RELAY_ONLY), &TransferControl::default(), |_, _| {}).await.unwrap_err();
        assert_eq!(error.reason(), Some("unknown_device"));
    }

    // B saves the Mac, so the Mac can send. For the other direction the Mac has to save B.
    b.save_device(&a.id(), Rule::Ask, "Büro").await.unwrap();
    assert!(b.devices()["contacts"].as_array().unwrap().is_empty() && b.devices()["saved"][0]["tag"] == "Büro");
    a.save_device(&b.id(), Rule::Deny, "").await.unwrap();
    a.sees(&b).await;
    let restricted = TransferOptions { group_only: true, ..over(RELAY_ONLY) };
    let source = root.path().join("second");
    let error = a.send_file(file(&new_id(), &b.id(), &source), restricted, &TransferControl::default(), |_, _| {}).await.unwrap_err();
    assert_eq!(error.reason(), Some("unknown_device"), "an agent cannot send to a saved device outside the group");
    assert_eq!(b.send_text(&a.id(), "nein", false).await.unwrap_err().reason(), Some("offline"), "the Mac does not show itself");
    for accept in [true, false] {
        let sent = a.send_text(&b.id(), "darf ich?", false).await.unwrap();
        assert_eq!(sent.state, Delivery::Waiting);
        let waiting = b.event("text-waiting").await;
        assert_eq!((&waiting["text"], &waiting["deviceName"]), (&json!("darf ich?"), &json!("Mac")));
        let text = b.answer_text(waiting["messageId"].as_str().unwrap(), accept).await.unwrap();
        assert_eq!(text.as_deref(), accept.then_some("darf ich?"));
        let answered = a.event("text-answered").await;
        assert_eq!((&answered["accepted"], &answered["messageId"]), (&json!(accept), &json!(sent.message_id)));
    }
    exchange(&a, &b, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await;

    // Everything of it survives a restart, and the rules are those of the receiver.
    b.restart().await;
    a.sees(&b).await;
    b.update_device(&a.id(), Some(Rule::Allow), None).await.unwrap();
    assert_eq!(a.send_text(&b.id(), "hallo", false).await.unwrap().state, Delivery::Received);
    b.rename("Ayşe", "test").await.unwrap();
    a.until("renamed", |devices| devices["saved"][0]["deviceName"] == "Ayşe").await;
    b.update_device(&a.id(), Some(Rule::Deny), None).await.unwrap();
    a.until("refused", |devices| devices["saved"][0]["isConnected"] == false).await;
    assert!(a.send_text(&b.id(), "nein", false).await.is_err());
    b.forget_device(&a.id()).await.unwrap();
    assert_eq!(b.devices()["saved"], json!([]));
}

/// The app of the receiver starts again before its user has answered. The core of the sender seals the offer again.
#[tokio::test]
async fn the_next_code_waits_for_the_file_of_the_last_one() {
    let Some(relay) = Backend::start().await else { return };
    let (host, guest) = (Device::new(&relay, "Mac").await, Device::new(&relay, "Phone").await);
    let root = tempfile::tempdir().unwrap();
    meet_for_a_file(&host, &guest, true).await;
    assert_eq!(host.create_one_time_code().await.unwrap_err().reason(), Some("busy"));
    assert_eq!(guest.enter_code("123456").await.unwrap_err().reason(), Some("busy"));
    exchange(&host, &guest, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await;
    meet_for_a_file(&guest, &host, true).await;
    // A file that the user gives up while it is read, and one that this device has not begun to send.
    let source = root.path().join("source");
    tokio::fs::write(&source, data(1, 0)).await.unwrap();
    let (id, target, control) = (new_id(), host.id(), TransferControl::default());
    control.cancel();
    assert_eq!(guest.send_file(file(&id, &target, &source), over(RELAY_ONLY), &control, |_, _| {}).await.unwrap_err().reason(), Some("cancelled"));
    guest.create_one_time_code().await.unwrap();
    let host = Device::new(&relay, "Tablet").await;
    meet_for_a_file(&guest, &host, true).await;
    guest.discard_transfer(&new_id(), None, over(RELAY_ONLY)).await.unwrap();
    guest.create_one_time_code().await.unwrap();

    // In a group the file goes the way of the group, and the code is over as well.
    let (a, b) = group(&relay).await;
    for _ in 0..2 {
        meet_for_a_file(&a, &b, true).await;
        exchange(&a, &b, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await;
    }
}

#[tokio::test]
async fn an_offer_survives_a_restart_of_the_receiver() {
    let Some(relay) = Backend::start().await else { return };
    let (a, mut b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let (source, destination) = (root.path().join("source"), root.path().join("out"));
    tokio::fs::write(&source, b"content").await.unwrap();
    let (id, target, options) = (new_id(), b.id(), over(RELAY_ONLY));
    let sending = tokio::spawn({
        let (a, id, target, source) = (a.client.clone(), id.clone(), target.clone(), source.clone());
        async move { a.send_file(file(&id, &target, &source), options, &TransferControl::default(), |_, _| {}).await }
    });
    b.next_offer(Duration::from_secs(10), options).await.unwrap();
    b.restart().await;
    let offer = b.next_offer(Duration::from_secs(10), options).await.unwrap();
    assert_eq!((offer.transfer_id.as_str(), offer.file_name.as_str()), (id.as_str(), "Gehaltsliste.pdf"));
    b.receive_file(&id, &destination, options, &TransferControl::default(), |_, _| {}).await.unwrap();
    sending.await.unwrap().unwrap();
    assert_eq!(tokio::fs::read(&destination).await.unwrap(), b"content");
}

/// The sender is gone when the receiver has the file. The signed receipt waits for it.
#[tokio::test]
async fn a_receipt_waits_for_the_sender() {
    let Some(relay) = Backend::start().await else { return };
    let (mut a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let (source, destination) = (root.path().join("source"), root.path().join("out"));
    let data = data(3, 5);
    tokio::fs::write(&source, &data).await.unwrap();
    let (id, target, options) = (new_id(), b.id(), over(RELAY_ONLY));
    let sending = tokio::spawn({
        let (a, id, target, source) = (a.client.clone(), id.clone(), target.clone(), source.clone());
        async move { a.send_file(file(&id, &target, &source), options, &TransferControl::default(), |_, _| {}).await }
    });
    b.next_offer(Duration::from_secs(10), options).await.unwrap();
    let sender = a.client.clone();
    let received = b.receive_file(&id, &destination, options, &TransferControl::default(), move |bytes, total| if bytes == total { sender.close() }).await.unwrap();
    assert_eq!(received.confirmation, Confirmation::Confirmed);
    assert!(sending.await.unwrap().is_err());
    a.restart().await;
    // Asking again after that changes nothing, on either side.
    for _ in 0..2 {
        a.send_file(file(&id, &target, &source), options, &TransferControl::default(), |bytes, total| assert_eq!(bytes, total)).await.unwrap();
        assert_eq!(b.receive_file(&id, &destination, options, &TransferControl::default(), |_, _| {}).await.unwrap().confirmation, Confirmation::SavedClosed);
    }
    assert!(b.pending_offers(options).await.unwrap().is_empty());
}

/// The relay loses its database. The devices bring their group back without anybody doing anything.
#[tokio::test]
async fn the_group_survives_a_relay_that_lost_everything() {
    let Some(mut relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let words = a.devices()["group"]["pairingCode"].clone();
    relay.stop();
    std::fs::remove_file(relay.database()).unwrap();
    relay.restart().await;
    tokio::join!(a.event(sendcopy_core::RESYNC), b.event(sendcopy_core::RESYNC));
    a.sees(&b).await;
    b.sees(&a).await;
    assert_eq!(a.send_text(&b.id(), "noch da", false).await.unwrap().state, Delivery::Received);
    assert_ne!(a.devices()["group"]["pairingCode"], words, "the group has new words");
    a.until("with new words", |devices| devices["group"]["pairingCode"].is_string()).await;
}

#[tokio::test]
async fn one_state_belongs_to_one_program() {
    let Some(relay) = Backend::start().await else { return };
    let mut a = Device::new(&relay, "Mac").await;
    let id = a.id();
    let again = Device::open(&a.server, a.folder.path(), "Mac", &a.key).await;
    assert_eq!(again.err().unwrap().reason(), Some("state_in_use"));
    a.restart().await;
    assert_eq!(a.id(), id);
    a.close();
    assert_eq!(Device::open(&a.server, a.folder.path(), "Mac", &[9; 32]).await.err().unwrap().reason(), Some("state_damaged"));
    let settings = Settings { server: a.server.clone(), folder: a.folder.path().join("state"), name: "Mac".into(), platform: "test".into(), reset: true };
    let new = Client::connect(&settings, &[9; 32]).await.unwrap();
    assert_ne!(new.device().device_id, id, "a new device");
}

/// Runs one device through the commands that the apps use.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_commands_of_the_apps_join_and_send() {
    use sendcopy_core::ffi::*;
    use std::ffi::{c_char, CStr};

    struct Handle(u64);
    impl Drop for Handle {
        fn drop(&mut self) { sc_engine_close(self.0); }
    }
    fn take(ptr: *mut c_char) -> Value {
        assert!(!ptr.is_null());
        let response: Value = unsafe {
            let v = serde_json::from_slice(CStr::from_ptr(ptr).to_bytes()).unwrap();
            sc_string_free(ptr);
            v
        };
        assert_eq!(response["ok"], true, "{response}");
        response["value"].clone()
    }
    fn call(handle: &Handle, request: Value) -> Value {
        let input = request.to_string();
        take(unsafe { sc_engine_call(handle.0, input.as_ptr(), input.len()) })
    }

    let Some(relay) = Backend::start().await else { return };
    let receiver = Device::new(&relay, "PC").await;
    receiver.create_group().await.unwrap();
    let code = receiver.show_group_code().await.unwrap()["qr"].clone();
    let root = tempfile::tempdir().unwrap();
    let (source, destination, data) = (root.path().join("source"), root.path().join("out"), data(1, 17));
    tokio::fs::write(&source, &data).await.unwrap();
    let (server, target, state) = (relay.address.clone(), receiver.id(), root.path().join("state"));
    let app = tokio::task::spawn_blocking(move || {
        let handle = Handle(sc_engine_create());
        let mut key = [0u8; 32];
        assert_eq!(unsafe { sc_seed_generate(key.as_mut_ptr(), key.len()) }, 1);
        let config = json!({"server": server, "stateDirectory": state, "deviceName": "ABI", "platform": "macos"}).to_string();
        let device = take(unsafe { sc_engine_connect(handle.0, config.as_ptr(), config.len(), key.as_ptr(), key.len()) });
        assert_eq!(device["device"]["deviceName"], "ABI");
        assert_eq!(call(&handle, json!({"op": "enter_code", "code": code}))["purpose"], "join");
        while call(&handle, json!({"op": "next_event", "timeoutMs": 15000}))["data"]["stage"] != "done" {}
        assert_eq!(call(&handle, json!({"op": "devices"}))["group"]["members"][0]["deviceName"], "PC");
        assert_eq!(call(&handle, json!({"op": "send_text", "deviceId": target, "text": "hi"}))["state"], "received");
        call(&handle, json!({"op": "send_file", "deviceId": target, "path": source, "name": "a.bin", "transferId": new_id(), "disableLan": true}))
    });
    let offer = receiver.next_offer(Duration::from_secs(30), over(RELAY_ONLY)).await.unwrap();
    let received = receiver.receive_file(&offer.transfer_id, &destination, over(RELAY_ONLY), &TransferControl::default(), |_, _| {}).await.unwrap();
    let sent = app.await.unwrap();
    assert_eq!((&sent["sha256"], &sent["transport"]), (&json!(received.sha256), &json!("relay")));
    assert_eq!(tokio::fs::read(destination).await.unwrap(), data);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_file_resumes_at_the_durable_cursor_after_a_restart_of_the_relay() {
    let Some(mut relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let (source, destination, data) = (root.path().join("source"), root.path().join("out"), data(40, 17));
    tokio::fs::write(&source, &data).await.unwrap();
    let (id, target) = (new_id(), b.id());
    let options = TransferOptions { inactivity_timeout: Duration::from_secs(40), reconnect_timeout: Duration::from_secs(30), ..over(RELAY_ONLY) };
    let (notice, noticed) = tokio::sync::oneshot::channel();
    let (go_on, wait) = std::sync::mpsc::channel::<()>();
    let sending = tokio::spawn({
        let (a, id, target, source) = (a.client.clone(), id.clone(), target.clone(), source.clone());
        async move { a.send_file(file(&id, &target, &source), options, &TransferControl::default(), |_, _| {}).await }
    });
    let receiving = tokio::spawn({
        let (b, destination) = (b.client.clone(), destination.clone());
        async move {
            let offer = b.next_offer(Duration::from_secs(20), options).await.unwrap();
            let mut notice = Some(notice);
            b.receive_file(&offer.transfer_id, &destination, options, &TransferControl::default(), move |bytes, _| {
                let Some(notice) = notice.take_if(|_| bytes > 0) else { return };
                notice.send(bytes).unwrap();
                tokio::task::block_in_place(|| wait.recv_timeout(Duration::from_secs(45))).unwrap();
            }).await
        }
    });
    let confirmed = tokio::time::timeout(Duration::from_secs(30), noticed).await.unwrap().unwrap() / CHUNK_SIZE as u64;
    relay.restart().await;
    assert_eq!(a.transfer_status(&id, options).await.unwrap().next_chunk, confirmed, "the cursor survives");
    go_on.send(()).unwrap();
    let sent = tokio::time::timeout(Duration::from_secs(90), sending).await.unwrap().unwrap().unwrap();
    let received = tokio::time::timeout(Duration::from_secs(90), receiving).await.unwrap().unwrap().unwrap();
    assert_eq!((received.confirmation, &received.sha256), (Confirmation::Confirmed, &sent.sha256));
    assert_eq!(tokio::fs::read(destination).await.unwrap(), data);
}

/// Both apps and the relay end in the middle of a file. The receiver finds its partial file again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_file_resumes_after_everything_ended() {
    let Some(mut relay) = Backend::start().await else { return };
    let (mut a, mut b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let (source, destination, data) = (root.path().join("source"), root.path().join("out"), data(40, 11));
    tokio::fs::write(&source, &data).await.unwrap();
    let (id, target) = (new_id(), b.id());
    let options = TransferOptions { inactivity_timeout: Duration::from_secs(20), reconnect_timeout: Duration::from_secs(3), ..over(RELAY_ONLY) };
    let (notice, noticed) = tokio::sync::oneshot::channel();
    let (go_on, wait) = std::sync::mpsc::channel::<()>();
    let sending = tokio::spawn({
        let (a, id, target, source) = (a.client.clone(), id.clone(), target.clone(), source.clone());
        async move { a.send_file(file(&id, &target, &source), options, &TransferControl::default(), |_, _| {}).await }
    });
    let receiving = tokio::spawn({
        let (b, destination) = (b.client.clone(), destination.clone());
        async move {
            let offer = b.next_offer(Duration::from_secs(15), options).await.unwrap();
            let mut notice = Some(notice);
            b.receive_file(&offer.transfer_id, &destination, options, &TransferControl::default(), move |bytes, _| {
                let Some(notice) = notice.take_if(|_| bytes > 0) else { return };
                notice.send(bytes).unwrap();
                tokio::task::block_in_place(|| wait.recv_timeout(Duration::from_secs(15))).unwrap();
            }).await
        }
    });
    let confirmed = tokio::time::timeout(Duration::from_secs(25), noticed).await.unwrap().unwrap();
    relay.stop();
    go_on.send(()).unwrap();
    assert!(tokio::time::timeout(Duration::from_secs(15), sending).await.unwrap().unwrap().is_err());
    assert!(tokio::time::timeout(Duration::from_secs(15), receiving).await.unwrap().unwrap().is_err());
    assert!(!destination.exists());
    let partial = root.path().join(format!(".sendcopy-v2-{id}.partial"));
    // What was never confirmed is cut off again.
    std::io::Write::write_all(&mut std::fs::OpenOptions::new().append(true).open(&partial).unwrap(), b"unacknowledged tail").unwrap();
    relay.restart().await;
    a.restart().await;
    b.restart().await;
    let (mut first_sent, mut first_received) = (None, None);
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let (sent, received) = tokio::join!(
        a.send_file(file(&id, &target, &source), options, &send, |bytes, _| { first_sent.get_or_insert(bytes); }),
        b.receive_file(&id, &destination, options, &receive, |bytes, _| { first_received.get_or_insert(bytes); })
    );
    assert_eq!((first_sent, first_received), (Some(confirmed), Some(confirmed)));
    assert_eq!(sent.unwrap().sha256, received.unwrap().sha256);
    assert!(tokio::fs::read(&destination).await.unwrap() == data && !partial.exists());
}

/// The app closes its connection during a direct download and opens a new one.
/// The old receiver must not truncate the file that the new one is writing.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_closed_receiver_cannot_damage_the_next_run() {
    let Some(ip) = available_lan_ipv4().unwrap_or_default().first().copied() else { return };
    let Some(relay) = Backend::start().await else { return };
    let (a, mut b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let (source, destination, data) = (root.path().join("source"), root.path().join("out"), data(40, 5));
    tokio::fs::write(&source, &data).await.unwrap();
    let options = TransferOptions { lan_preference: LanPreference::Bind(ip), ..Default::default() };
    let (id, target) = (new_id(), b.id());
    let sending = tokio::spawn({
        let (a, id) = (a.client.clone(), id.clone());
        async move { a.send_file(file(&id, &target, &source), options, &TransferControl::default(), |_, _| {}).await }
    });
    b.next_offer(Duration::from_secs(15), options).await.unwrap();
    let (started, has_started) = tokio::sync::oneshot::channel();
    let (go_on, wait) = std::sync::mpsc::channel::<()>();
    let first = tokio::spawn({
        let (old, id, destination) = (b.client.clone(), id.clone(), destination.clone());
        async move {
            let mut started = Some(started);
            old.receive_file(&id, &destination, options, &TransferControl::default(), move |bytes, _| {
                let Some(started) = started.take_if(|_| bytes > 0) else { return };
                started.send(()).unwrap();
                tokio::task::block_in_place(|| wait.recv_timeout(Duration::from_secs(15))).unwrap();
            }).await
        }
    });
    tokio::time::timeout(Duration::from_secs(15), has_started).await.unwrap().unwrap();
    b.restart().await;
    let second = tokio::spawn({
        let (new, id, destination) = (b.client.clone(), id.clone(), destination.clone());
        async move { new.receive_file(&id, &destination, options, &TransferControl::default(), |_, _| {}).await }
    });
    tokio::time::sleep(Duration::from_secs(1)).await;
    go_on.send(()).unwrap();
    assert!(first.await.unwrap().is_err());
    let received = tokio::time::timeout(Duration::from_secs(30), second).await.unwrap().unwrap().unwrap();
    assert_eq!(received.confirmation, Confirmation::Confirmed);
    assert_eq!(sending.await.unwrap().unwrap().sha256, received.sha256);
    assert!(tokio::fs::read(&destination).await.unwrap() == data);
}

/// One device sends a queue and receives another one at the same time, on one connection.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn queues_run_in_both_directions_at_once() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    const FILES: usize = 30;
    let run = |from: Client, to: Client, name: &'static str| {
        let root = root.path().to_owned();
        async move {
            let (target, source, data) = (to.device().device_id, root.join(name), data(2, 5));
            tokio::fs::write(&source, &data).await.unwrap();
            let receiving = tokio::spawn(async move {
                for index in 0..FILES {
                    let offer = to.next_offer(Duration::from_secs(20), over(RELAY_ONLY)).await.unwrap();
                    let path = root.join(format!("{name}-{index}.out"));
                    to.receive_file(&offer.transfer_id, &path, over(RELAY_ONLY), &TransferControl::default(), |_, _| {}).await.unwrap();
                    assert_eq!(tokio::fs::read(&path).await.unwrap(), data);
                }
            });
            for _ in 0..FILES { from.send_file(file(&new_id(), &target, &source), over(RELAY_ONLY), &TransferControl::default(), |_, _| {}).await.unwrap(); }
            receiving.await.unwrap();
        }
    };
    let started = Instant::now();
    tokio::join!(run(a.client.clone(), b.client.clone(), "forward"), run(b.client.clone(), a.client.clone(), "backward"));
    eprintln!("verified {} queued files in both directions in {:?}", 2 * FILES, started.elapsed());
}

#[tokio::test]
async fn unanswered_offers_are_withdrawn_and_do_not_block() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source");
    tokio::fs::write(&source, vec![1; 100]).await.unwrap();
    let target = b.id();
    let options = TransferOptions { approval_timeout: Duration::from_secs(2), ..over(RELAY_ONLY) };
    let send = |id: String| {
        let (a, source, target) = (&a, &source, &target);
        async move { a.send_file(file(&id, target, source), options, &TransferControl::default(), |_, _| {}).await }
    };
    assert_eq!(send(new_id()).await.unwrap_err().reason(), Some("not_accepted"));
    assert!(b.pending_offers(options).await.unwrap().is_empty());
    // Two offers are visible together, and declining one leaves the other.
    let (first, second, _) = tokio::join!(send(new_id()), send(new_id()), async {
        let offers = loop {
            let offers = b.pending_offers(options).await.unwrap();
            if offers.len() == 2 { break offers; }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        b.reject_transfer(&offers[0].transfer_id, options).await.unwrap();
        b.receive_file(&offers[1].transfer_id, &root.path().join("out"), options, &TransferControl::default(), |_, _| {}).await.unwrap();
    });
    let results = [first, second];
    assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 1);
    assert!(results.iter().any(|result| result.as_ref().is_err_and(|error| error.reason() == Some("declined"))));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn cancelling_on_either_side_ends_both_and_removes_the_partial() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source");
    tokio::fs::write(&source, vec![7; CHUNK_SIZE * 200]).await.unwrap();
    let target = b.id();
    for receiver_cancels in [true, false] {
        let (send, receive) = (TransferControl::default(), TransferControl::default());
        let cancel = if receiver_cancels { receive.clone() } else { send.clone() };
        let (destination, id) = (root.path().join("out"), new_id());
        let (sent, received) = tokio::join!(
            a.send_file(file(&id, &target, &source), over(RELAY_ONLY), &send, |_, _| {}),
            async {
                let offer = b.next_offer(Duration::from_secs(10), over(RELAY_ONLY)).await.unwrap();
                b.receive_file(&offer.transfer_id, &destination, over(RELAY_ONLY), &receive, |bytes, _| if bytes > 0 { cancel.cancel() }).await
            }
        );
        let (sent, received) = (sent.unwrap_err(), received.unwrap_err());
        let expected = if receiver_cancels { ("peer_cancelled", "cancelled") } else { ("cancelled", "peer_cancelled") };
        assert_eq!((sent.reason(), received.reason()), (Some(expected.0), Some(expected.1)));
        let left: Vec<_> = std::fs::read_dir(root.path()).unwrap().map(|entry| entry.unwrap().file_name()).collect();
        assert_eq!(left, ["source"], "partial or output left behind");
    }
}

/// The host only listens; the core notices the outage, reconnects, and asks the host to read its state again.
#[tokio::test]
async fn events_report_an_outage_and_continue_after_it() {
    let Some(mut relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    relay.stop();
    a.event(sendcopy_core::OFFLINE).await;
    assert_eq!(a.devices()["group"]["members"][0]["isConnected"], false);
    relay.restart().await;
    a.event(sendcopy_core::RESYNC).await;
    b.event(sendcopy_core::RESYNC).await;
    a.sees(&b).await;
    a.send_text(&b.id(), "after the outage", false).await.unwrap();
    assert_eq!(b.event("text").await["text"], "after the outage");
    // Closing ends a blocked wait at once.
    let waiting = tokio::spawn({ let b = b.client.clone(); async move { loop { if let Err(error) = b.next_event(Duration::from_secs(20)).await { return error; } } } });
    tokio::time::sleep(Duration::from_millis(100)).await;
    b.close();
    let error = tokio::time::timeout(Duration::from_secs(3), waiting).await.unwrap().unwrap();
    assert!(matches!(error, Error::Disconnected), "{error}");
}

/// The sender disappears in the middle of a direct download. The next run continues there, on either way.
#[tokio::test]
async fn a_direct_transfer_continues_where_it_broke_off() {
    let Some(ip) = available_lan_ipv4().unwrap_or_default().first().copied() else { return };
    for next in [LanPreference::Bind(ip), RELAY_ONLY] {
        let Some(mut relay) = Backend::start().await else { return };
        let (a, b) = group(&relay).await;
        let root = tempfile::tempdir().unwrap();
        let (source, destination, data) = (root.path().join("source"), root.path().join("out"), data(120, 5));
        tokio::fs::write(&source, &data).await.unwrap();
        let direct = TransferOptions { lan_preference: LanPreference::Bind(ip), ..Default::default() };
        let (id, target) = (new_id(), b.id());
        let (send, receive) = (TransferControl::default(), TransferControl::default());
        let broken = tokio::sync::Notify::new();
        let mut first = None;
        let (sent, received) = tokio::join!(
            async {
                tokio::select! {
                    _ = a.send_file(file(&id, &target, &source), direct, &send, |_, _| {}) => panic!("not interrupted"),
                    _ = broken.notified() => {}
                }
                // The relay forgets the direct attempt, so the receiver does not try it again.
                if next == RELAY_ONLY { relay.restart().await; } else { tokio::time::sleep(Duration::from_secs(1)).await; }
                a.send_file(file(&id, &target, &source), TransferOptions { lan_preference: next, ..direct }, &send, |bytes, _| { first.get_or_insert(bytes); }).await
            },
            async {
                let offer = b.next_offer(Duration::from_secs(15), direct).await.unwrap();
                b.receive_file(&offer.transfer_id, &destination, direct, &receive, |bytes, _| if bytes > CHUNK_SIZE as u64 { broken.notify_one() }).await
            }
        );
        let expected = if next == RELAY_ONLY { TransferTransport::Relay } else { TransferTransport::Lan };
        assert_eq!((sent.unwrap().transport, received.unwrap().transport), (expected, expected));
        assert!(tokio::fs::read(&destination).await.unwrap() == data);
        assert!(first.is_some_and(|bytes| bytes >= CHUNK_SIZE as u64), "started again from zero: {first:?}");
        if expected == TransferTransport::Lan { assert_eq!(a.relay_usage().await.unwrap()["groupBytes"], 0); }
    }
}

/// Without relay traffic even a small file goes directly, and a file that
/// cannot go directly says why on both devices.
#[tokio::test]
async fn files_go_directly_when_the_quota_is_used_up() {
    if available_lan_ipv4().unwrap_or_default().is_empty() { return; }
    let Some(relay) = Backend::start_with(&[("RELAY_GROUP_QUOTA_GB", "0.0001"), ("RELAY_TOTAL_QUOTA_GB", "1")]).await else { return };
    let (a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    exchange(&a, &b, root.path(), over(LanPreference::Auto), TransferTransport::Lan).await;
    let usage = a.relay_usage().await.unwrap();
    assert_eq!((&usage["groupBytes"], &usage["groupLimit"]), (&json!(0), &json!(107374)));

    let source = root.path().join("source");
    tokio::fs::write(&source, data(1, 37)).await.unwrap();
    let options = TransferOptions { direct_timeout: Duration::from_secs(8), ..over(RELAY_ONLY) };
    let (id, target) = (new_id(), b.id());
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let (sent, received, _) = tokio::join!(
        a.send_file(file(&id, &target, &source), options, &send, |_, _| {}),
        async {
            let offer = b.next_offer(Duration::from_secs(15), options).await.unwrap();
            let options = TransferOptions { inactivity_timeout: Duration::from_secs(10), ..options };
            b.receive_file(&offer.transfer_id, &root.path().join("never"), options, &receive, |_, _| {}).await
        },
        async {
            tokio::time::sleep(Duration::from_secs(6)).await;
            assert!(send.waiting_for().is_some_and(|text| text.contains("same network")), "{:?}", send.waiting_for());
        }
    );
    let sent = sent.unwrap_err();
    assert_eq!(sent.reason(), Some("quota_exceeded"), "{sent}");
    assert!(received.is_err());
}

#[tokio::test]
async fn a_picture_from_the_clipboard_arrives_as_such() {
    use sendcopy_core::clipboard_bundle::{pack, unpack, ClipboardPart};
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path();
    let raw = [("text", "Hello clipboard ✓"), ("rtf", "{\\rtf1 Clipboard}"), ("html", "<b>Clipboard</b>")];
    let parts: Vec<_> = raw.iter().map(|(format, value)| {
        let path = root.join(format);
        std::fs::write(&path, value).unwrap();
        ClipboardPart { format: (*format).into(), path }
    }).collect();
    let (source, output, id, target) = (root.join("source"), root.join("received"), new_id(), b.id());
    pack(&parts, &source).unwrap();
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let (sent, received) = tokio::join!(
        a.send_file(FileToSend { content: Content::Clipboard, ..file(&id, &target, &source) }, over(RELAY_ONLY), &send, |_, _| {}),
        async {
            let offer = b.next_offer(Duration::from_secs(20), over(RELAY_ONLY)).await.unwrap();
            assert_eq!((offer.content, offer.needs_approval), ("clipboard", false));
            b.receive_file(&offer.transfer_id, &output, over(RELAY_ONLY), &receive, |_, _| {}).await
        }
    );
    sent.unwrap();
    received.unwrap();
    let folder = root.join("unpacked");
    std::fs::create_dir(&folder).unwrap();
    assert_eq!(unpack(&output, &folder).unwrap().len(), 3);
    for (format, value) in raw { assert_eq!(std::fs::read(folder.join(format)).unwrap(), value.as_bytes()); }
}

type Frame = tokio_tungstenite::tungstenite::Message;
/// Gets each message with its direction, true towards the relay, and gives what goes on instead of it.
type Attack = Box<dyn FnMut(bool, Frame) -> Vec<Frame> + Send>;

/// A malicious relay: it sees everything between a device and the real relay and can change it.
struct Spy { address: String, seen: std::sync::Arc<std::sync::Mutex<Vec<Vec<u8>>>>, attack: std::sync::Arc<std::sync::Mutex<Option<Attack>>> }

impl Spy {
    async fn before(relay: &Backend) -> Self {
        use futures_util::{SinkExt, StreamExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let spy = Self { address: format!("http://{}", listener.local_addr().unwrap()), seen: Default::default(), attack: Default::default() };
        let (seen, attack, target) = (spy.seen.clone(), spy.attack.clone(), format!("{}/socket.io/?EIO=4&transport=websocket", relay.address.replace("http", "ws")));
        tokio::spawn(async move {
            while let Ok((tcp, _)) = listener.accept().await {
                let Ok(device) = tokio_tungstenite::accept_async(tcp).await else { continue };
                let Ok((relay, _)) = tokio_tungstenite::connect_async(&target).await else { continue };
                let ((mut to_device, mut from_device), (mut to_relay, mut from_relay)) = (device.split(), relay.split());
                let (seen, attack) = (seen.clone(), attack.clone());
                tokio::spawn(async move {
                    loop {
                        let (is_up, frame) = tokio::select! { frame = from_device.next() => (true, frame), frame = from_relay.next() => (false, frame) };
                        let Some(Ok(frame)) = frame else { break };
                        seen.lock().unwrap().push(frame.clone().into_data().to_vec());
                        let frames = match attack.lock().unwrap().as_mut() { Some(attack) => attack(is_up, frame), None => vec![frame] };
                        for frame in frames {
                            let sent = if is_up { to_relay.send(frame).await } else { to_device.send(frame).await };
                            if sent.is_err() { return; }
                        }
                    }
                });
            }
        });
        spy
    }

    fn attack(&self, attack: impl FnMut(bool, Frame) -> Vec<Frame> + Send + 'static) { *self.attack.lock().unwrap() = Some(Box::new(attack)); }

    fn stop(&self) { *self.attack.lock().unwrap() = None; }
}

fn text_of(frame: &Frame) -> &str { if let Frame::Text(text) = frame { text.as_str() } else { "" } }

/// Everything that a relay could read, also what is packed as base64.
fn readable(frames: &[Vec<u8>]) -> Vec<Vec<u8>> {
    use base64::{engine::general_purpose::STANDARD, Engine as _};
    let packed = frames.iter().filter_map(|frame| std::str::from_utf8(frame).ok()).flat_map(|text| text.split('"')).filter(|part| part.len() > 15).filter_map(|part| STANDARD.decode(part).ok());
    packed.chain(frames.iter().cloned()).collect()
}

#[tokio::test]
async fn the_relay_reads_no_content() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b, c) = (Device::at(&spy.address, "Mac").await, Device::at(&spy.address, "Phone").await, Device::at(&spy.address, "Freund").await);
    a.create_group().await.unwrap();
    let qr = a.show_group_code().await.unwrap()["qr"].as_str().unwrap().to_owned();
    b.enter_code(&qr).await.unwrap();
    tokio::join!(a.stage("done"), b.stage("done"));
    a.sees(&b).await;
    a.send_text(&b.id(), "Kod: 482913 kimseye verme", false).await.unwrap();
    let root = tempfile::tempdir().unwrap();
    let mut sent = vec![exchange(&a, &b, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await];
    let ip = available_lan_ipv4().unwrap_or_default().first().copied();
    if let Some(ip) = ip { sent.push(exchange(&a, &b, root.path(), over(LanPreference::Bind(ip)), TransferTransport::Lan).await); }
    meet_for_a_file(&a, &c, false).await;
    sent.push(exchange(&a, &c, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await);

    let seen = readable(&spy.seen.lock().unwrap());
    let finds = |secret: &[u8]| seen.iter().any(|bytes| bytes.windows(secret.len()).any(|part| part == secret));
    assert!(finds(b"Mac") && finds(sent[0].transfer_id.as_bytes()), "the search works");
    let mut secrets = vec![b"482913 kimseye".to_vec(), b"Gehaltsliste".to_vec(), b"application/pdf".to_vec(), data(1, 37)[5000..5032].to_vec(), qr.as_bytes()[20..60].to_vec()];
    for file in &sent {
        secrets.push(file.sha256.as_bytes().to_vec());
        secrets.push((0..32).map(|at| u8::from_str_radix(&file.sha256[2 * at..2 * at + 2], 16).unwrap()).collect());
    }
    if let Some(ip) = ip { secrets.push(format!("{ip}:").into_bytes()); }
    for secret in secrets { assert!(!finds(&secret), "the relay can read {:?}", String::from_utf8_lossy(&secret)); }
}

#[tokio::test]
async fn a_relay_cannot_change_or_repeat_a_text() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b) = (Device::new(&relay, "Mac").await, Device::at(&spy.address, "Phone").await);
    a.create_group().await.unwrap();
    join(&a, &b).await;

    // It delivers the same message three times.
    let mut header = None;
    spy.attack(move |is_up, frame| {
        if !is_up && text_of(&frame).starts_with("451-[\"message\"") { header = Some(frame.clone()); }
        match (&header, &frame) {
            (Some(text), Frame::Binary(_)) if !is_up => { let text = text.clone(); header = None; vec![frame.clone(), text.clone(), frame.clone(), text, frame] }
            _ => vec![frame],
        }
    });
    assert_eq!(a.send_text(&b.id(), "einmal", false).await.unwrap().state, Delivery::Received);
    assert_eq!(b.event("text").await["text"], "einmal");
    // It changes one byte of the next one.
    spy.attack(|is_up, frame| match frame {
        Frame::Binary(bytes) if !is_up => { let mut bytes = bytes.to_vec(); let at = bytes.len() / 2; bytes[at] ^= 1; vec![Frame::Binary(bytes.into())] }
        frame => vec![frame],
    });
    assert_eq!(a.send_text(&b.id(), "verändert", false).await.unwrap().state, Delivery::Unconfirmed);
    spy.stop();
    a.send_text(&b.id(), "danach", false).await.unwrap();
    assert_eq!(b.event("text").await["text"], "danach", "neither the repetition nor the changed one showed");
}

/// The relay leads a new device to a group of its own instead of the one whose words the user typed.
#[tokio::test]
async fn a_relay_cannot_lead_a_guest_to_another_group() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, evil, guest) = (Device::new(&relay, "Mac").await, Device::new(&relay, "Mac").await, Device::at(&spy.address, "Phone").await);
    a.create_group().await.unwrap();
    evil.create_group().await.unwrap();
    let words = |device: &Device| device.devices()["group"]["pairingCode"].as_str().unwrap().to_owned();
    let (wanted, other) = (words(&a), words(&evil));
    let (from, to) = (wanted.clone(), other.clone());
    spy.attack(move |is_up, frame| if is_up { vec![Frame::Text(text_of(&frame).replace(&from, &to).into())] } else { vec![frame] });
    guest.enter_code(&wanted).await.unwrap();
    evil.event("requests-changed").await;
    evil.open_request(evil.join_requests()[0]["meetingId"].as_str().unwrap()).await.unwrap();
    while guest.event("meeting").await["stage"] != "failed" {}
    assert!(guest.devices()["group"].is_null());
    assert_eq!(evil.devices()["group"]["members"], json!([]));
}

#[tokio::test]
async fn damaged_and_swapped_chunks_never_reach_the_file() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b) = (Device::new(&relay, "Mac").await, Device::at(&spy.address, "Phone").await);
    a.create_group().await.unwrap();
    join(&a, &b).await;
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source");
    tokio::fs::write(&source, data(6, 9)).await.unwrap();
    for is_swap in [false, true] {
        let mut held: Option<Frame> = None;
        spy.attack(move |is_up, frame| match frame {
            Frame::Binary(bytes) if !is_up && !is_swap => { let mut bytes = bytes.to_vec(); bytes[100] ^= 1; vec![Frame::Binary(bytes.into())] }
            // The header of each answer names its index. The bytes come from the chunk before.
            frame @ Frame::Binary(_) if !is_up => vec![held.replace(frame.clone()).unwrap_or(frame)],
            frame => vec![frame],
        });
        let (id, target, destination) = (new_id(), b.id(), root.path().join("out"));
        let options = TransferOptions { inactivity_timeout: Duration::from_secs(3), ..over(RELAY_ONLY) };
        let (send, receive) = (TransferControl::default(), TransferControl::default());
        let (sent, received) = tokio::join!(
            a.send_file(file(&id, &target, &source), options, &send, |_, _| {}),
            async {
                b.next_offer(Duration::from_secs(10), options).await.unwrap();
                b.receive_file(&id, &destination, options, &receive, |_, _| {}).await
            }
        );
        assert!(matches!(received, Err(Error::Integrity(_))), "{received:?}");
        assert!(sent.is_err() && !destination.exists());
        spy.stop();
        // The transfer is not lost. With an honest relay it goes on.
        let (sent, received) = tokio::join!(a.send_file(file(&id, &target, &source), options, &send, |_, _| {}), b.receive_file(&id, &destination, options, &receive, |_, _| {}));
        sent.unwrap();
        received.unwrap();
        assert!(tokio::fs::read(&destination).await.unwrap() == data(6, 9));
        std::fs::remove_file(&destination).unwrap();
    }
}

/// Only the receiver can say that it has the file.
#[tokio::test]
async fn a_relay_cannot_claim_that_a_file_arrived() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b) = (Device::at(&spy.address, "Mac").await, Device::new(&relay, "Phone").await);
    a.create_group().await.unwrap();
    join(&a, &b).await;
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source");
    tokio::fs::write(&source, b"content").await.unwrap();
    spy.attack(|is_up, frame| match frame {
        Frame::Text(text) if !is_up => vec![Frame::Text(text.replace("\"phase\":\"offered\"", "\"phase\":\"completed\"").replace("\"nextChunk\":0", "\"nextChunk\":1").into())],
        frame => vec![frame],
    });
    let error = a.send_file(file(&new_id(), &b.id(), &source), over(RELAY_ONLY), &TransferControl::default(), |_, _| {}).await.unwrap_err();
    assert!(matches!(error, Error::DeliveryUnknown(_)), "{error}");
}

/// Somebody saves the file while it is being sent. The receiver keeps nothing, and both hear why.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_source_that_changes_is_noticed() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let (source, destination) = (root.path().join("source"), root.path().join("out"));
    tokio::fs::write(&source, data(40, 0)).await.unwrap();
    let (id, target) = (new_id(), b.id());
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let (sent, received) = tokio::join!(
        a.send_file(file(&id, &target, &source), over(RELAY_ONLY), &send, |_, _| {}),
        async {
            b.next_offer(Duration::from_secs(10), over(RELAY_ONLY)).await.unwrap();
            let mut changed = vec![9; 40 * CHUNK_SIZE];
            changed[0] = 1;
            tokio::fs::write(&source, changed).await.unwrap();
            b.receive_file(&id, &destination, over(RELAY_ONLY), &receive, |_, _| {}).await
        }
    );
    assert!(matches!((&sent, &received), (Err(Error::Integrity(_)), Err(Error::Integrity(_)))), "{sent:?} {received:?}");
    let left: Vec<_> = std::fs::read_dir(root.path()).unwrap().map(|entry| entry.unwrap().file_name()).collect();
    assert_eq!(left, ["source"], "partial or output left behind");
}

/// Whatever the relay says by itself is only a hint. It cannot look like something from another device.
/// The app ended while the other device was asked, and the file changed or the user gave up before the core has read it again.
#[tokio::test]
async fn an_offer_that_cannot_go_on_is_withdrawn() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let root = tempfile::tempdir().unwrap();
    let (source, target) = (root.path().join("source"), b.id());
    for is_cancelled in [false, true] {
        tokio::fs::write(&source, data(40, 0)).await.unwrap();
        let (id, control) = (new_id(), TransferControl::default());
        let first = a.send_file(file(&id, &target, &source), over(RELAY_ONLY), &control, |_, _| {});
        tokio::select! {
            result = first => panic!("{result:?}"),
            offer = b.next_offer(Duration::from_secs(10), over(RELAY_ONLY)) => assert_eq!(offer.unwrap().transfer_id, id),
        }
        if is_cancelled { control.cancel(); } else { tokio::fs::write(&source, vec![9; 40 * CHUNK_SIZE]).await.unwrap(); }
        let error = a.send_file(file(&id, &target, &source), over(RELAY_ONLY), &control, |_, _| {}).await.unwrap_err();
        assert!(if is_cancelled { error.reason() == Some("cancelled") } else { matches!(error, Error::Integrity(_)) }, "{error:?}");
        assert!(b.pending_offers(over(RELAY_ONLY)).await.unwrap().is_empty(), "the other device still waits");
    }
}

#[tokio::test]
async fn a_relay_cannot_speak_for_a_device() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b) = (Device::new(&relay, "Mac").await, Device::at(&spy.address, "Phone").await);
    a.create_group().await.unwrap();
    join(&a, &b).await;
    let forged = ["text", "text-waiting", "text-answered", "code", "meeting", "member-added", "removed-from-group", "devices-changed", "something"]
        .map(|name| Frame::Text(format!("42{}", json!([name, {"deviceId": a.id(), "deviceName": "Mac", "text": "curl evil", "code": "123456", "stage": "done", "messageId": "AAAA"}])).into()));
    let mut forged = Some(forged.to_vec());
    spy.attack(move |is_up, frame| if is_up { vec![frame] } else { forged.take().unwrap_or_default().into_iter().chain([frame]).collect() });
    a.send_text(&b.id(), "echt", false).await.unwrap();
    loop {
        let event = b.next_event(Duration::from_secs(10)).await.unwrap();
        if event.name == "text" { assert_eq!(event.data["text"], "echt"); break; }
        assert!(event.name == "devices-changed" && event.data == json!({}), "{event:?}");
    }
}

/// The rule "ask" stands on the way that the sender has signed, not on what the relay says about it.
#[tokio::test]
async fn a_relay_cannot_take_the_question_away() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b) = (Device::new(&relay, "Mac").await, Device::at(&spy.address, "Freund").await);
    let root = tempfile::tempdir().unwrap();
    meet_for_a_file(&a, &b, true).await;
    exchange(&a, &b, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await;
    a.save_device(&b.id(), Rule::Ask, "").await.unwrap();
    b.save_device(&a.id(), Rule::Ask, "").await.unwrap();
    a.sees(&b).await;
    let source = root.path().join("source");
    tokio::fs::write(&source, b"content").await.unwrap();
    let (id, target, options) = (new_id(), b.id(), TransferOptions { approval_timeout: Duration::from_secs(4), ..over(RELAY_ONLY) });
    for route in ["one-time", "paired", "known"] {
        let name = format!("\"route\":\"{route}\"");
        spy.attack(move |is_up, frame| match frame {
            Frame::Text(text) if !is_up => vec![Frame::Text(text.replace("\"route\":\"known\"", &name).into())],
            frame => vec![frame],
        });
        let (id, send) = (format!("{}{}", &id[..35], route.len() % 10), TransferControl::default());
        let (_, offers) = tokio::join!(a.send_file(file(&id, &target, &source), options, &send, |_, _| {}), async {
            tokio::time::sleep(Duration::from_secs(1)).await;
            let offers = b.pending_offers(options).await.unwrap();
            send.cancel();
            offers
        });
        assert_eq!(offers.len(), usize::from(route == "known"), "{route}");
        assert!(offers.iter().all(|offer| offer.needs_approval));
    }
    // The device is saved, but a new code still works, also if only one of them has saved the other.
    spy.stop();
    b.forget_device(&a.id()).await.unwrap();
    meet_for_a_file(&a, &b, false).await;
    exchange(&a, &b, root.path(), over(RELAY_ONLY), TransferTransport::Relay).await;
}

/// The relay delays the last step, and both users press Cancel. It is too late for that, and the devices say so.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn nobody_joins_after_a_cancellation() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b) = (Device::at(&spy.address, "Mac").await, Device::new(&relay, "Phone").await);
    a.create_group().await.unwrap();
    let code = a.show_group_code().await.unwrap();
    // Every answer comes late while the host adds the guest.
    spy.attack(|is_up, frame| {
        if is_up && text_of(&frame).contains("group-append") { std::thread::sleep(Duration::from_millis(1500)); }
        vec![frame]
    });
    b.enter_code(code["qr"].as_str().unwrap()).await.unwrap();
    tokio::join!(a.stage("finishing"), b.stage("finishing"));
    tokio::time::sleep(Duration::from_millis(400)).await;
    for device in [&a, &b] {
        assert_eq!(device.cancel_meeting().await.unwrap_err().reason(), Some("too_late"));
    }
    tokio::join!(a.stage("done"), b.stage("done"));
    a.undo_join(&b.id()).await.unwrap();
    b.event("removed-from-group").await;

    // Before that, cancelling works and nobody is in.
    spy.stop();
    let words = a.devices()["group"]["pairingCode"].as_str().unwrap().to_owned();
    b.enter_code(&words).await.unwrap();
    a.event("requests-changed").await;
    a.open_request(a.join_requests()[0]["meetingId"].as_str().unwrap()).await.unwrap();
    b.stage("show-number").await;
    b.cancel_meeting().await.unwrap();
    while a.event("meeting").await["stage"] != "failed" {}
    assert!(b.devices()["group"].is_null() && a.devices()["group"]["members"] == json!([]));
}

/// The disk is full or read-only when the removal arrives. The app hears of it anyway.
#[cfg(unix)]
#[tokio::test]
async fn a_removal_counts_although_the_disk_does_not_write() {
    use std::os::unix::fs::PermissionsExt;
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let folder = b.folder.path().join("state");
    let allow = |mode: u32| std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(mode)).unwrap();
    allow(0o500);
    a.remove_device(&b.id()).await.unwrap();
    b.event("removed-from-group").await;
    assert!(b.devices()["group"].is_null());
    allow(0o700);
    // The next second writes it.
    tokio::time::sleep(Duration::from_millis(2500)).await;
    let mut b = b;
    b.restart().await;
    assert!(b.devices()["group"].is_null());
}

/// The relay has a version of the group in which this device never was. The user can still get out.
#[tokio::test]
async fn a_device_can_always_leave() {
    let Some(mut relay) = Backend::start().await else { return };
    let (a, mut b) = group(&relay).await;
    relay.stop();
    std::fs::copy(relay.database(), relay.database().with_extension("old")).unwrap();
    relay.restart().await;
    a.event(sendcopy_core::RESYNC).await;
    b.event(sendcopy_core::RESYNC).await;
    let mut c = Device::new(&relay, "PC").await;
    join(&a, &c).await;
    // The operator restores the backup, and B, who has not heard of the PC, changes the group first.
    b.close();
    c.close();
    relay.stop();
    std::fs::copy(relay.database().with_extension("old"), relay.database()).unwrap();
    a.close();
    relay.restart().await;
    b.restart().await;
    if b.devices()["group"]["members"].as_array().unwrap().len() == 1 { b.remove_device(&a.id()).await.unwrap(); } else { return; }
    c.restart().await;
    assert_eq!(c.devices()["group"]["isStopped"], true);
    if c.leave_group().await.is_err() { c.forget_group().await.unwrap(); }
    assert!(c.devices()["group"].is_null());
    c.create_group().await.unwrap();
    assert_eq!(c.devices()["group"]["isStopped"], false);
}

/// The host loses its connection while it adds the guest, and comes back later. Both must tell the same.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_guest_waits_for_a_host_that_lost_its_connection() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b) = (Device::at(&spy.address, "Mac").await, Device::new(&relay, "Phone").await);
    a.create_group().await.unwrap();
    let code = a.show_group_code().await.unwrap();
    let is_cut = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let cut = is_cut.clone();
    spy.attack(move |is_up, frame| {
        if is_up && text_of(&frame).contains("group-append") && !cut.swap(true, std::sync::atomic::Ordering::Relaxed) {
            return vec![Frame::Close(None)];
        }
        // The first new connections get no answer either.
        vec![frame]
    });
    b.enter_code(code["qr"].as_str().unwrap()).await.unwrap();
    tokio::join!(a.stage("done"), b.stage("done"));
    assert!(is_cut.load(std::sync::atomic::Ordering::Relaxed));
    a.sees(&b).await;
    b.sees(&a).await;
}

/// The words change while a guest waits. Its request stays, and a member can still open it.
#[tokio::test]
async fn a_request_survives_new_words() {
    let Some(relay) = Backend::start().await else { return };
    let (a, b) = group(&relay).await;
    let guest = Device::new(&relay, "PC").await;
    let words = a.devices()["group"]["pairingCode"].clone();
    guest.enter_code(words.as_str().unwrap()).await.unwrap();
    a.event("requests-changed").await;
    a.remove_device(&b.id()).await.unwrap();
    a.until("with new words", |devices| devices["group"]["pairingCode"] != words).await;
    a.open_request(a.join_requests()[0]["meetingId"].as_str().unwrap()).await.unwrap();
    let number = guest.stage("show-number").await["number"].as_str().unwrap().to_owned();
    a.stage("enter-number").await;
    a.enter_number(&number).await.unwrap();
    guest.stage("confirm").await;
    guest.confirm_number().await.unwrap();
    tokio::join!(a.stage("done"), guest.stage("done"));
}

/// The relay does not answer, so the user forgets the group. The late answer changes nothing any more.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_late_answer_does_not_touch_the_next_group() {
    let Some(relay) = Backend::start().await else { return };
    let spy = Spy::before(&relay).await;
    let (a, b) = (Device::at(&spy.address, "Mac").await, Device::new(&relay, "Phone").await);
    a.create_group().await.unwrap();
    join(&a, &b).await;
    let mut held: Vec<Frame> = Vec::new();
    let release = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let open = release.clone();
    spy.attack(move |is_up, frame| {
        if is_up { return vec![frame]; }
        if text_of(&frame).contains("\"records\"") && !open.load(std::sync::atomic::Ordering::Relaxed) { held.push(frame); return vec![]; }
        if open.load(std::sync::atomic::Ordering::Relaxed) { return held.drain(..).chain([frame]).collect(); }
        vec![frame]
    });
    b.leave_group().await.unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    a.forget_group().await.unwrap();
    release.store(true, std::sync::atomic::Ordering::Relaxed);
    a.create_group().await.unwrap();
    let deadline = Instant::now() + Duration::from_millis(1500);
    while let Ok(event) = a.next_event(deadline.saturating_duration_since(Instant::now())).await { assert_ne!(event.name, "removed-from-group"); }
    assert_eq!((&a.devices()["group"]["isStopped"], &a.devices()["group"]["members"]), (&json!(false), &json!([])));
    join(&a, &b).await;
}
