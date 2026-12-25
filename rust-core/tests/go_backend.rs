use sendcopy_core::{Client, Confirmation, DeviceAction, DeviceInfo, FileRoute, Identity, TransferTransport, LanPreference, available_lan_ipv4, ResumableOptions, TransferControl, CHUNK_SIZE};
use std::{net::TcpStream, path::Path, process::{Child, Command, Stdio}, time::{Duration, Instant}};
use tempfile::TempDir;
use uuid::Uuid;

struct Backend {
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
    async fn start(binary: &str) -> Self { Self::start_with(binary, &[]).await }

    async fn start_with(binary: &str, settings: &[(&str, &str)]) -> Self {
        let root = tempfile::tempdir().unwrap();
        let port = free_port();
        let child = Command::new(binary)
            .current_dir(root.path())
            .env("HOST", "127.0.0.1")
            .env("PORT", port.to_string())
            .env("DB_PATH", root.path().join("sendcopy.db"))
            .envs(settings.iter().copied())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit())
            .spawn().expect("start Go backend");
        let mut backend = Self {
            child,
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
        backend
    }

    async fn restart(&mut self,binary:&str) {
        if self.child.try_wait().unwrap().is_none() {
            self.child.kill().unwrap();
            self.child.wait().unwrap();
        }
        let port=self.address.rsplit(':').next().unwrap().to_owned();
        self.child=Command::new(binary).current_dir(self._root.path()).env("HOST","127.0.0.1")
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

fn identity(platform: &str) -> Identity {
    Identity::from_seed(
        DeviceInfo::new(Uuid::new_v4().to_string(), format!("integration-{platform}"), platform).unwrap(),
        &Identity::generate_seed(),
    ).unwrap()
}

async fn send_and_receive(sender: &Client, receiver: &Client, route: FileRoute, root: &Path, suffix: &str, lan: LanPreference, allow_lan: bool, expected: TransferTransport) {
    // Binary, non-UTF-8 payload crossing a chunk boundary.
    let data: Vec<u8> = (0..CHUNK_SIZE + 37).map(|index| (index % 256) as u8).collect();
    let source = root.join(format!("source-{suffix}.bin"));
    let destination = root.join(format!("received-{suffix}.bin"));
    tokio::fs::write(&source, &data).await.unwrap();

    let options = ResumableOptions {
        reconnect_timeout: Duration::from_secs(15),
        approval_timeout: Duration::from_secs(15),
        inactivity_timeout: Duration::from_secs(15),
        lan_preference: lan,
        allow_lan_download: allow_lan,
        ..Default::default()
    };
    let transfer_id=Uuid::new_v4().to_string();
    let send_control=TransferControl::default();
    let receive_control=TransferControl::default();
    let (sent, received) = tokio::join!(
        sender.send_resumable_file_on_route(&source, "payload.bin", route, &transfer_id, options, &send_control, |_, _| {}),
        async {
            let offer = receiver.next_resumable_offer(Duration::from_secs(15),options).await.unwrap();
            assert_eq!(offer.file_size, data.len() as u64);
            receiver.receive_resumable_file(offer, &destination, options,&receive_control, |_, _| {}).await
        }
    );
    let sent = sent.expect("sender receives receiver completion");
    let received = received.expect("receiver saves a verified file");
    assert_eq!(received.confirmation, Confirmation::Confirmed);
    assert_eq!(sent.transport, expected);
    assert_eq!(received.transport, expected);
    assert_eq!(received.sha256, sent.sha256);
    assert_eq!(received.transfer_id, sent.transfer_id);
    assert_eq!(tokio::fs::read(&destination).await.unwrap(), data);
    eprintln!("verified transfer {suffix}: {expected:?}");
}

/// CI always supplies the actual compiled Go backend. Local cargo test
/// without the binary runs unit tests; set SENDCOPY_TEST_BACKEND to run
/// this integration suite against a fresh temporary server/database.
#[tokio::test]
async fn authenticate_pair_send_clipboard_and_transfer_in_both_directions() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else {
        eprintln!("Go integration skipped: set SENDCOPY_TEST_BACKEND");
        return;
    };
    let backend = Backend::start(&binary).await;
    let a_identity = identity("macos");
    let b_identity = identity("windows");
    let a = Client::connect(&backend.address, &a_identity).await.unwrap();
    let b = Client::connect(&backend.address, &b_identity).await.unwrap();

    let code = a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();
    b.pair(&code).await.unwrap();

    let fingerprint = a.fingerprint();
    b.add_known_device(&a.device(), Some(&fingerprint), DeviceAction::Allow, None).await.unwrap();
    assert!(!b.known_devices().await.unwrap().as_array().unwrap().is_empty());

    a.send_text(&b_identity.info().device_id, "SendCopy ✓", false).await.unwrap();
    loop {
        let event = b.next_event(Duration::from_secs(10)).await.unwrap();
        if event.name == "clipboard-update" {
            assert_eq!(event.data["text"], "SendCopy ✓");
            assert_eq!(event.data["from"]["deviceId"], a_identity.info().device_id);
            break;
        }
    }

    let root = tempfile::tempdir().unwrap();
    send_and_receive(
        &a, &b,
        FileRoute::Paired { target_device_id: b_identity.info().device_id.clone() },
        root.path(), "a-to-b", LanPreference::Disabled, true, TransferTransport::Relay
    ).await;
    send_and_receive(
        &b, &a,
        FileRoute::Paired { target_device_id: a_identity.info().device_id.clone() },
        root.path(), "b-to-a", LanPreference::Disabled, true, TransferTransport::Relay
    ).await;

    // Same cryptographic identity can re-authenticate and rejoin when the
    // socket changes. V2 maintains its durable cursor across reconnects.
    drop(b);
    tokio::time::sleep(Duration::from_millis(250)).await;
    let b = Client::connect(&backend.address, &b_identity).await.unwrap();
    b.pair(&code).await.unwrap();
    send_and_receive(
        &a, &b,
        FileRoute::Known { target_device_id: b_identity.info().device_id.clone() },
        root.path(), "reconnected-known", LanPreference::Disabled, true, TransferTransport::Relay
    ).await;
    if let Some(ip) = available_lan_ipv4().unwrap_or_default().first().copied() {
        let route = FileRoute::Paired { target_device_id: b_identity.info().device_id.clone() };
        send_and_receive(&a, &b, route.clone(), root.path(), "lan", LanPreference::Bind(ip), true, TransferTransport::Lan).await;
        send_and_receive(&a, &b, route, root.path(), "lan-fallback", LanPreference::Bind(ip), false, TransferTransport::Relay).await;
    } else {
        eprintln!("LAN integration skipped: no RFC1918 interface; loopback LAN unit tests still run");
    }

    // Different groups; known-device and single-use authorization do not
    // borrow group membership. The same V2 state machine handles both.
    b.leave_group().await.unwrap();
    let separate=b.generate_pairing_code().await.unwrap();
    b.pair(&separate).await.unwrap();
    send_and_receive(&a,&b,FileRoute::Known{target_device_id:b_identity.info().device_id.clone()},root.path(),"known-independent",LanPreference::Disabled,true,TransferTransport::Relay).await;
    let claim=a.create_one_time_file("payload.bin",(CHUNK_SIZE+37) as u64,Some("application/octet-stream")).await.unwrap();
    let code=claim["code"].as_str().unwrap().to_owned();
    b.claim_one_time_transfer(&code).await.unwrap();
    send_and_receive(&a,&b,FileRoute::OneTime{target_device_id:b_identity.info().device_id.clone(),code},root.path(),"one-time",LanPreference::Disabled,true,TransferTransport::Relay).await;
}

#[tokio::test]
async fn c_abi_connect_pair_and_send_to_rust_client() {
    use sendcopy_core::ffi::*;
    use serde_json::{json, Value};
    use std::ffi::{CStr, c_char};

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
    fn call(handle: u64, request: Value) -> Value {
        let input = request.to_string();
        take(unsafe { sc_engine_call(handle, input.as_ptr(), input.len()) })
    }

    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let backend = Backend::start(&binary).await;
    let receiver = Client::connect(&backend.address, &identity("windows")).await.unwrap();
    let code = receiver.generate_pairing_code().await.unwrap();
    receiver.pair(&code).await.unwrap();
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("abi-source.bin");
    let destination = root.path().join("abi-received.bin");
    let data: Vec<u8> = (0..CHUNK_SIZE + 17).map(|i| (i % 251) as u8).collect();
    tokio::fs::write(&source, &data).await.unwrap();
    let target_id = receiver.device().device_id;
    let server = backend.address.clone();
    let peer = tokio::task::spawn_blocking(move || {
        let handle = Handle(sc_engine_create());
        assert_ne!(handle.0, 0);
        let mut seed = [0u8; 32];
        assert_eq!(unsafe {sc_seed_generate(seed.as_mut_ptr(), seed.len())}, 1);
        let config = json!({"server":server,"deviceId":Uuid::new_v4().to_string(),"deviceName":"ABI-test","platform":"macos"}).to_string();
        take(unsafe {sc_engine_connect(handle.0,config.as_ptr(),config.len(),seed.as_ptr(),seed.len())});
        seed.fill(0);
        call(handle.0,json!({"op":"pair","pairingCode":code}));
        call(handle.0,json!({"op":"send_resumable_file","targetDeviceId":target_id,"path":source,
            "name":"abi-source.bin","transferId":Uuid::new_v4().to_string(),"disableLan":true}))
    });
    let opts=ResumableOptions{lan_preference:LanPreference::Disabled,..Default::default()};
    let offer = receiver.next_resumable_offer(Duration::from_secs(30),opts).await.unwrap();
    let received = receiver.receive_resumable_file(offer,&destination,opts,&TransferControl::default(),|_,_|{}).await.unwrap();
    let sent = peer.await.unwrap();
    assert_eq!(received.confirmation, Confirmation::Confirmed);
    assert_eq!(sent["sha256"],received.sha256);
    assert_eq!(sent["transport"],"relay");
    assert_eq!(tokio::fs::read(destination).await.unwrap(),data);
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn v2_resumes_at_durable_cursor_after_go_restart() {
    let Ok(binary)=std::env::var("SENDCOPY_TEST_BACKEND") else {return};
    let mut backend=Backend::start(&binary).await;
    let aid=identity("macos");
    let bid=identity("windows");
    let a=Client::connect(&backend.address,&aid).await.unwrap();
    let b=Client::connect(&backend.address,&bid).await.unwrap();
    let code=a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();b.pair(&code).await.unwrap();
    let root=tempfile::tempdir().unwrap();
    let source=root.path().join("v2-source.bin");
    let destination=root.path().join("v2-output.bin");
    let data:Vec<u8>=(0..CHUNK_SIZE*40+17).map(|i|(i%251) as u8).collect();
    tokio::fs::write(&source,&data).await.unwrap();
    let transfer_id=Uuid::new_v4().to_string();
    let id=transfer_id.clone();
    let target=bid.info().device_id.clone();
    let options=ResumableOptions{approval_timeout:Duration::from_secs(20),inactivity_timeout:Duration::from_secs(40),reconnect_timeout:Duration::from_secs(30),lan_preference:LanPreference::Disabled,..Default::default()};
    let (notice_tx,notice_rx)=tokio::sync::oneshot::channel();
    let (continue_tx,continue_rx)=std::sync::mpsc::channel();
    let sender=tokio::spawn(async move {
        a.send_resumable_file(&source,"v2-source.bin",&target,&id,options,&TransferControl::default(),|_,_|{}).await
    });
    let dest=destination.clone();
    let receiver=tokio::spawn(async move {
        let offer=b.next_resumable_offer(Duration::from_secs(20),options).await.unwrap();
        let mut notice=Some(notice_tx);
        b.receive_resumable_file(offer,&dest,options,&TransferControl::default(),move |bytes,_|{
            if bytes>0 && notice.is_some() {
                notice.take().unwrap().send(bytes).unwrap();
                tokio::task::block_in_place(||continue_rx.recv_timeout(Duration::from_secs(45))).unwrap();
            }
        }).await
    });
    let confirmed=tokio::time::timeout(Duration::from_secs(30),notice_rx).await.unwrap().unwrap()/CHUNK_SIZE as u64;
    backend.restart(&binary).await;
    let inspector=Client::connect(&backend.address,&bid).await.unwrap();
    let checkpoint=inspector.resumable_status(&transfer_id,options).await.unwrap();
    assert_eq!(checkpoint.next_chunk,confirmed,"durable cursor must survive server restart");
    drop(inspector);
    continue_tx.send(()).unwrap();
    let sent=tokio::time::timeout(Duration::from_secs(90),sender).await.unwrap().unwrap().unwrap();
    let received=tokio::time::timeout(Duration::from_secs(90),receiver).await.unwrap().unwrap().unwrap();
    assert_eq!(sent.transfer_id,transfer_id);
    assert_eq!(received.confirmation,Confirmation::Confirmed);
    assert_eq!(received.sha256,sent.sha256);
    assert_eq!(tokio::fs::read(destination).await.unwrap(),data);
    // Re-authenticate without relying on old socket IDs and query receipt.
    let status=Client::connect(&backend.address,&aid).await.unwrap();
    let snapshot=status.resumable_status(&transfer_id,options).await.unwrap();
    assert_eq!(snapshot.phase,"completed");
    assert_eq!(snapshot.next_chunk,41);
    eprintln!("v2 verified restart after {confirmed} acknowledged chunks; completed 41");
}

#[tokio::test]
async fn v2_host_cancellation_is_confirmed() {
    let Ok(binary)=std::env::var("SENDCOPY_TEST_BACKEND") else {return};
    let backend=Backend::start(&binary).await;
    let a=Client::connect(&backend.address,&identity("macos")).await.unwrap();
    let b=Client::connect(&backend.address,&identity("windows")).await.unwrap();
    let code=a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();b.pair(&code).await.unwrap();
    let root=tempfile::tempdir().unwrap();
    let path=root.path().join("cancel.bin");
    tokio::fs::write(&path,[7u8;128]).await.unwrap();
    let id=Uuid::new_v4().to_string();
    let target=b.device().device_id;
    let control=TransferControl::default();
    let c=control.clone();
    let opts=ResumableOptions::default();
    let (sent,offer)=tokio::join!(
        a.send_resumable_file(&path,"cancel.bin",&target,&id,opts,&control,|_,_|{}),
        async {let offer=b.next_resumable_offer(Duration::from_secs(10),opts).await.unwrap();c.cancel();offer}
    );
    assert_eq!(sent.unwrap_err().reason(),Some("cancelled"));
    let status=b.resumable_status(&offer.transfer_id,opts).await.unwrap();
    assert_eq!(status.phase,"cancelled");
}

#[tokio::test(flavor="multi_thread",worker_threads=4)]
async fn v2_reopens_partial_after_clients_restart() {
    let Ok(binary)=std::env::var("SENDCOPY_TEST_BACKEND") else {return};
    let mut backend=Backend::start(&binary).await;
    let ai=identity("macos");
    let bi=identity("windows");
    let a=Client::connect(&backend.address,&ai).await.unwrap();
    let b=Client::connect(&backend.address,&bi).await.unwrap();
    let code=a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();b.pair(&code).await.unwrap();
    let root=tempfile::tempdir().unwrap();
    let source=root.path().join("reopen-source.bin");
    let dest=root.path().join("reopen-dest.bin");
    let data:Vec<u8>=(0..CHUNK_SIZE*40+11).map(|i|(i%253) as u8).collect();
    tokio::fs::write(&source,&data).await.unwrap();
    let id=Uuid::new_v4().to_string();
    let target=bi.info().device_id.clone();
    let opts=ResumableOptions{approval_timeout:Duration::from_secs(15),inactivity_timeout:Duration::from_secs(20),reconnect_timeout:Duration::from_secs(3),lan_preference:LanPreference::Disabled,..Default::default()};
    let (notice_tx,notice_rx)=tokio::sync::oneshot::channel();
    let (go_tx,go_rx)=std::sync::mpsc::channel();
    let source1=source.clone();let id1=id.clone();let target1=target.clone();
    let sender=tokio::spawn(async move {
        a.send_resumable_file(&source1,"reopen-source.bin",&target1,&id1,opts,&TransferControl::default(),|_,_|{}).await
    });
    let dest1=dest.clone();
    let receiver=tokio::spawn(async move {
        let offer=b.next_resumable_offer(Duration::from_secs(15),opts).await.unwrap();
        let mut notice=Some(notice_tx);
        b.receive_resumable_file(offer,&dest1,opts,&TransferControl::default(),move |bytes,_| {
            if bytes>0 && notice.is_some() {
                notice.take().unwrap().send(bytes).unwrap();
                tokio::task::block_in_place(||go_rx.recv_timeout(Duration::from_secs(15))).unwrap();
            }
        }).await
    });
    let confirmed=tokio::time::timeout(Duration::from_secs(25),notice_rx).await.unwrap().unwrap();
    backend.child.kill().unwrap();
    backend.child.wait().unwrap();
    go_tx.send(()).unwrap();
    let send_result=tokio::time::timeout(Duration::from_secs(15),sender).await.unwrap().unwrap();
    let receive_result=tokio::time::timeout(Duration::from_secs(15),receiver).await.unwrap().unwrap();
    assert!(send_result.is_err());
    assert!(receive_result.is_err());
    assert!(!tokio::fs::try_exists(&dest).await.unwrap());
    let partial=root.path().join(format!(".sendcopy-v2-{id}.partial"));
    assert!(tokio::fs::metadata(&partial).await.unwrap().len()>=confirmed);

    // New process identities are restored using the original IDs and keys.
    // An unacknowledged tail is harmless and must be truncated on resume.
    let mut extra=tokio::fs::OpenOptions::new().append(true).open(&partial).await.unwrap();
    use tokio::io::AsyncWriteExt;
    extra.write_all(b"unacknowledged tail").await.unwrap();drop(extra);
    backend.restart(&binary).await;
    let a=Client::connect(&backend.address,&ai).await.unwrap();
    let b=Client::connect(&backend.address,&bi).await.unwrap();
    a.pair(&code).await.unwrap();b.pair(&code).await.unwrap();
    let offer=b.resumable_status(&id,opts).await.unwrap();
    assert_eq!(offer.next_chunk,confirmed/CHUNK_SIZE as u64);
    let mut sent_first=None;
    let mut recv_first=None;
    let send_control=TransferControl::default();
    let recv_control=TransferControl::default();
    let (sent,received)=tokio::join!(
        a.send_resumable_file(&source,"reopen-source.bin",&target,&id,opts,&send_control,|bytes,_|{sent_first.get_or_insert(bytes);}),
        b.receive_resumable_file(offer,&dest,opts,&recv_control,|bytes,_|{recv_first.get_or_insert(bytes);})
    );
    assert_eq!(sent_first,Some(confirmed));
    assert_eq!(recv_first,Some(confirmed));
    assert_eq!(sent.unwrap().sha256,received.unwrap().sha256);
    assert_eq!(tokio::fs::read(&dest).await.unwrap(),data);
    assert!(!tokio::fs::try_exists(&partial).await.unwrap());
    eprintln!("v2 reopened partial and resumed without repeating acknowledged chunks");
}


#[tokio::test]
async fn remove_device_ack_and_membership_revocation() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else {
        eprintln!("Go integration skipped: set SENDCOPY_TEST_BACKEND");
        return;
    };
    let backend = Backend::start(&binary).await;
    let a_identity = identity("macos");
    let b_identity = identity("windows");
    let a = Client::connect(&backend.address, &a_identity).await.unwrap();
    let b = Client::connect(&backend.address, &b_identity).await.unwrap();
    let observer_identity = identity("linux");
    let observer = Client::connect(&backend.address, &observer_identity).await.unwrap();
    let code = a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();
    b.pair(&code).await.unwrap();
    assert!(observer.open_pairing().await.is_err());
    assert_eq!(b.open_pairing().await.unwrap()["pairingCode"], code);
    observer.pair(&code).await.unwrap();
    a.remove_device(&b_identity.info().device_id).await.unwrap();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        let event = b.next_event(deadline.saturating_duration_since(tokio::time::Instant::now())).await.unwrap();
        if event.name == "device-removed" {
            assert_eq!(event.data["removedBy"]["deviceId"], a_identity.info().device_id);
            break;
        }
    }
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    loop {
        // The requester has the authoritative ACK; other members receive the update.
        let event = observer.next_event(deadline.saturating_duration_since(tokio::time::Instant::now())).await.unwrap();
        if event.name == "device-left" {
            assert_eq!(event.data["leftDevice"]["deviceId"], b_identity.info().device_id);
            break;
        }
    }
    assert!(a.send_text(&b_identity.info().device_id, "revoked", false).await.is_err());
    drop(b);
    let b = Client::connect(&backend.address, &b_identity).await.unwrap();
    // The same group takes the device back when any member accepts it.
    assert_eq!(b.pair(&code).await.unwrap_err().reason(), Some("approval_required"));
    assert_eq!(b.join_state(&code).await.unwrap(), "pending");
    assert_eq!(observer.join_requests().await.unwrap()[0]["deviceId"], b_identity.info().device_id);
    observer.answer_join(&b_identity.info().device_id, true).await.unwrap();
    assert_eq!(b.join_state(&code).await.unwrap(), "approved");
    b.pair(&code).await.unwrap();
    a.send_text(&b_identity.info().device_id, "paired again", false).await.unwrap();
}

#[tokio::test]
async fn known_devices_after_a_one_time_code_and_group_text() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let backend = Backend::start(&binary).await;
    let (a_identity, b_identity) = (identity("macos"), identity("android"));
    let a = Client::connect(&backend.address, &a_identity).await.unwrap();
    let b = Client::connect(&backend.address, &b_identity).await.unwrap();
    let b_id = b_identity.info().device_id.clone();
    let code = a.create_one_time_file("payload.bin", 5, None).await.unwrap()["code"].as_str().unwrap().to_owned();
    b.claim_one_time_transfer(&code).await.unwrap();
    assert_eq!(a.contacts().await.unwrap()[0]["deviceId"], b_id);

    a.add_known_device(&b.device(), Some(&b.fingerprint()), DeviceAction::Ask, Some("work")).await.unwrap();
    assert!(a.contacts().await.unwrap().as_array().unwrap().is_empty());
    let known = a.known_devices().await.unwrap();
    assert_eq!((&known[0]["remoteAction"], &known[0]["tag"], &known[0]["isConnected"]), (&"ask".into(), &"work".into(), &true.into()));
    a.update_known_device(&b_id, Some(DeviceAction::Allow), Some("")).await.unwrap();
    let known = a.known_devices().await.unwrap();
    assert_eq!((&known[0]["action"], &known[0]["tag"]), (&"allow".into(), &serde_json::Value::Null));

    // Text for the whole group.
    let group = a.generate_closed_pairing_code().await.unwrap();
    a.pair(&group).await.unwrap();
    let c = Client::connect(&backend.address, &identity("windows")).await.unwrap();
    assert_eq!(c.pair(&group).await.unwrap_err().reason(), Some("approval_required"));
    a.answer_join(&c.device().device_id, true).await.unwrap();
    c.pair(&group).await.unwrap();
    a.update_device_info("Kitchen".into(), "macos".into()).await.unwrap();
    a.send_text_to_group("for everyone").await.unwrap();
    loop {
        let event = c.next_event(Duration::from_secs(10)).await.unwrap();
        if event.name == "clipboard-update" {
            assert_eq!((&event.data["text"], &event.data["from"]["deviceName"]), (&"for everyone".into(), &"Kitchen".into()));
            break;
        }
    }
}

#[tokio::test]
async fn rich_clipboard_bundle_roundtrip_and_reattach() {
    use sendcopy_core::clipboard_bundle::{pack,unpack,ClipboardPart};
    let Ok(binary)=std::env::var("SENDCOPY_TEST_BACKEND") else {return};
    let backend=Backend::start(&binary).await;
    let aid=identity("macos");let bid=identity("windows");
    let a=Client::connect(&backend.address,&aid).await.unwrap();
    let b=Client::connect(&backend.address,&bid).await.unwrap();
    let code=a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();b.pair(&code).await.unwrap();
    drop(b);
    tokio::time::sleep(Duration::from_millis(200)).await;
    let b=Client::connect(&backend.address,&bid).await.unwrap();
    b.reattach(&code).await.unwrap();
    let tmp=tempfile::tempdir().unwrap();let root=tmp.path();
    let raw=[("text","Hello clipboard ✓"),("rtf","{\\rtf1 Clipboard}"),("html","<b>Clipboard</b>")];
    let parts:Vec<_>=raw.iter().map(|(format,value)|{
        let path=root.join(format);std::fs::write(&path,value).unwrap();ClipboardPart{format:(*format).into(),path}
    }).collect();
    let source=root.join("source.scclip");pack(&parts,&source).unwrap();
    let output=root.join("received.scclip");let id=Uuid::new_v4().to_string();
    let options=ResumableOptions{lan_preference:LanPreference::Disabled,..Default::default()};
    let send_control=TransferControl::default();let receive_control=TransferControl::default();
    let(s,r)=tokio::join!(
        a.send_resumable_file(&source,"sendcopy-clipboard.scclip",&bid.info().device_id,&id,options,&send_control,|_,_|{}),
        async{
            let offer=b.next_resumable_offer(Duration::from_secs(20),options).await.unwrap();
            b.receive_resumable_file(offer,&output,options,&receive_control,|_,_|{}).await
        }
    );
    assert_eq!(r.unwrap().confirmation,Confirmation::Confirmed);s.unwrap();
    let dir=root.join("unpacked");std::fs::create_dir(&dir).unwrap();
    let decoded=unpack(&output,&dir).unwrap();assert_eq!(decoded.len(),3);
    for(format,value) in raw {assert_eq!(std::fs::read(dir.join(format)).unwrap(),value.as_bytes());}
}

async fn paired(backend: &Backend) -> (Client, Client) {
    let a = Client::connect(&backend.address, &identity("macos")).await.unwrap();
    let b = Client::connect(&backend.address, &identity("windows")).await.unwrap();
    let code = a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();
    b.pair(&code).await.unwrap();
    (a, b)
}

/// The app closed after the download, before it kept the content, and returns
/// when the relay has forgotten the transfer.
#[tokio::test]
async fn a_saved_file_is_still_reported_after_the_relay_closed_its_transfer() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let backend = Backend::start(&binary).await;
    let (sender, receiver) = (identity("macos"), identity("windows"));
    let a = Client::connect(&backend.address, &sender).await.unwrap();
    let b = Client::connect(&backend.address, &receiver).await.unwrap();
    let code = a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();
    b.pair(&code).await.unwrap();
    let root = tempfile::tempdir().unwrap();
    let (source, saved) = (root.path().join("source"), root.path().join("saved"));
    tokio::fs::write(&source, b"complete").await.unwrap();
    let (options, control) = (ResumableOptions::default(), TransferControl::default());
    let id = Uuid::new_v4().to_string();
    let target = receiver.info().device_id.clone();
    let (sent, (offer, first)) = tokio::join!(
        a.send_resumable_file(&source, "file", &target, &id, options, &control, |_, _| {}),
        async {
            let offer = b.next_resumable_offer(Duration::from_secs(10), options).await.unwrap();
            let first = b.receive_resumable_file(offer.clone(), &saved, options, &control, |_, _| {}).await.unwrap();
            (offer, first)
        }
    );
    sent.unwrap();
    assert_eq!(first.confirmation, Confirmation::Confirmed);

    // A relay that never knew the transfer answers like one that deleted its receipt.
    let other = Backend::start(&binary).await;
    let b = Client::connect(&other.address, &receiver).await.unwrap();
    let again = b.receive_resumable_file(offer.clone(), &saved, options, &control, |_, _| {}).await.unwrap();
    assert_eq!(again.confirmation, Confirmation::SavedClosed);
    assert_eq!(tokio::fs::read(&saved).await.unwrap(), b"complete");

    // Another file with that name is not the received one.
    tokio::fs::write(&saved, b"changed!").await.unwrap();
    let error = b.receive_resumable_file(offer, &saved, options, &control, |_, _| {}).await.unwrap_err();
    assert_eq!(error.reason(), Some("unavailable"));
    assert_eq!(tokio::fs::read(&saved).await.unwrap(), b"changed!");
}

/// The app closes its connection during a direct download and opens a new one.
/// The old receiver used to truncate the file that the new one was writing.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_closed_receiver_cannot_damage_the_next_run() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let Some(ip) = available_lan_ipv4().unwrap_or_default().first().copied() else { return };
    let backend = Backend::start(&binary).await;
    let (sending, receiving) = (identity("macos"), identity("windows"));
    let a = Client::connect(&backend.address, &sending).await.unwrap();
    let old = Client::connect(&backend.address, &receiving).await.unwrap();
    let code = a.generate_pairing_code().await.unwrap();
    a.pair(&code).await.unwrap();
    old.pair(&code).await.unwrap();
    let root = tempfile::tempdir().unwrap();
    let (source, destination) = (root.path().join("source.bin"), root.path().join("received.bin"));
    let data: Vec<u8> = (0..CHUNK_SIZE * 40 + 5).map(|i| (i % 251) as u8 + 1).collect();
    tokio::fs::write(&source, &data).await.unwrap();
    let options = ResumableOptions { lan_preference: LanPreference::Bind(ip), ..Default::default() };
    let target = receiving.info().device_id.clone();
    let sender = tokio::spawn(async move {
        a.send_resumable_file(&source, "source.bin", &target, &Uuid::new_v4().to_string(), options, &TransferControl::default(), |_, _| {}).await
    });

    let offer = old.next_resumable_offer(Duration::from_secs(15), options).await.unwrap();
    let (started, has_started) = tokio::sync::oneshot::channel();
    let (go_on, wait) = std::sync::mpsc::channel::<()>();
    let first = tokio::spawn({
        let (old, offer, destination) = (old.clone(), offer.clone(), destination.clone());
        async move {
            let mut started = Some(started);
            old.receive_resumable_file(offer, &destination, options, &TransferControl::default(), move |bytes, _| {
                let Some(started) = started.take_if(|_| bytes > 0) else { return };
                started.send(()).unwrap();
                tokio::task::block_in_place(|| wait.recv_timeout(Duration::from_secs(15))).unwrap();
            }).await
        }
    });
    tokio::time::timeout(Duration::from_secs(15), has_started).await.unwrap().unwrap();
    old.close();
    let new = Client::connect(&backend.address, &receiving).await.unwrap();
    new.pair(&code).await.unwrap();
    let second = tokio::spawn({
        let destination = destination.clone();
        async move { new.receive_resumable_file(offer, &destination, options, &TransferControl::default(), |_, _| {}).await }
    });
    tokio::time::sleep(Duration::from_secs(1)).await;
    go_on.send(()).unwrap();
    assert!(first.await.unwrap().is_err());
    let received = tokio::time::timeout(Duration::from_secs(30), second).await.unwrap().unwrap().unwrap();
    assert_eq!(received.confirmation, Confirmation::Confirmed);
    assert_eq!(sender.await.unwrap().unwrap().sha256, received.sha256);
    assert!(tokio::fs::read(&destination).await.unwrap() == data);
}

/// One device sends a queue, receives another one and answers a third party's
/// offers at the same time, on one connection. Used to stall at file 16.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn queues_run_in_both_directions_at_once() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let backend = Backend::start(&binary).await;
    let (a, b) = paired(&backend).await;
    let root = tempfile::tempdir().unwrap();
    let options = ResumableOptions { lan_preference: LanPreference::Disabled, ..Default::default() };
    const FILES: usize = 30;
    let run = |from: Client, to: Client, name: &'static str| {
        let root = root.path().to_owned();
        async move {
            let target = to.device().device_id;
            let source = root.join(format!("{name}.bin"));
            let data: Vec<u8> = (0..CHUNK_SIZE * 2 + 5).map(|i| (i % 241) as u8).collect();
            tokio::fs::write(&source, &data).await.unwrap();
            let receiving = tokio::spawn(async move {
                for index in 0..FILES {
                    let offer = to.next_resumable_offer(Duration::from_secs(20), options).await.unwrap();
                    let path = root.join(format!("{name}-{index}.out"));
                    to.receive_resumable_file(offer, &path, options, &TransferControl::default(), |_, _| {}).await.unwrap();
                    assert_eq!(tokio::fs::read(&path).await.unwrap(), data);
                }
            });
            for _ in 0..FILES {
                from.send_resumable_file(&source, "file.bin", &target, &Uuid::new_v4().to_string(), options, &TransferControl::default(), |_, _| {}).await.unwrap();
            }
            receiving.await.unwrap();
        }
    };
    let started = Instant::now();
    tokio::join!(run(a.clone(), b.clone(), "forward"), run(b, a, "backward"));
    eprintln!("verified {} queued files in both directions in {:?}", 2 * FILES, started.elapsed());
}

#[tokio::test]
async fn unanswered_offers_are_withdrawn_and_do_not_block() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let backend = Backend::start(&binary).await;
    let (a, b) = paired(&backend).await;
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source");
    tokio::fs::write(&source, vec![1; 100]).await.unwrap();
    let target = b.device().device_id;
    let options = ResumableOptions { approval_timeout: Duration::from_secs(2), lan_preference: LanPreference::Disabled, ..Default::default() };
    let send = |id: String| {
        let (a, source, target) = (&a, &source, &target);
        async move { a.send_resumable_file(source, "f", target, &id, options, &TransferControl::default(), |_, _| {}).await }
    };
    // Nobody answers: the sender gets a clear reason and the receiver's list
    // is empty again.
    assert_eq!(send(Uuid::new_v4().to_string()).await.unwrap_err().reason(), Some("not_accepted"));
    assert!(b.pending_offers(options).await.unwrap().is_empty());
    // Two offers are visible together, and declining one leaves the other.
    let (first, second, _) = tokio::join!(send(Uuid::new_v4().to_string()), send(Uuid::new_v4().to_string()), async {
        let offers = loop {
            let offers = b.pending_offers(options).await.unwrap();
            if offers.len() == 2 { break offers; }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        b.reject_resumable(&offers[0].transfer_id, options).await.unwrap();
        let destination = root.path().join("out");
        b.receive_resumable_file(offers[1].clone(), &destination, options, &TransferControl::default(), |_, _| {}).await.unwrap();
    });
    let results = [first, second];
    assert_eq!(results.iter().filter(|result| result.is_ok()).count(), 1);
    assert!(results.iter().any(|result| result.as_ref().is_err_and(|error| error.reason() == Some("declined"))));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn cancelling_on_either_side_ends_both_and_removes_the_partial() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let backend = Backend::start(&binary).await;
    let (a, b) = paired(&backend).await;
    let root = tempfile::tempdir().unwrap();
    let source = root.path().join("source");
    tokio::fs::write(&source, vec![7; CHUNK_SIZE * 200]).await.unwrap();
    let target = b.device().device_id;
    let options = ResumableOptions { lan_preference: LanPreference::Disabled, ..Default::default() };
    for receiver_cancels in [true, false] {
        let (send_control, receive_control) = (TransferControl::default(), TransferControl::default());
        let cancel = if receiver_cancels { receive_control.clone() } else { send_control.clone() };
        let destination = root.path().join("out");
        let id = Uuid::new_v4().to_string();
        let (sent, received) = tokio::join!(
            a.send_resumable_file(&source, "f", &target, &id, options, &send_control, |_, _| {}),
            async {
                let offer = b.next_resumable_offer(Duration::from_secs(10), options).await.unwrap();
                b.receive_resumable_file(offer, &destination, options, &receive_control, |bytes, _| if bytes > 0 { cancel.cancel() }).await
            }
        );
        let (sent, received) = (sent.unwrap_err(), received.unwrap_err());
        let expected = if receiver_cancels { ("peer_cancelled", "cancelled") } else { ("cancelled", "peer_cancelled") };
        assert_eq!((sent.reason(), received.reason()), (Some(expected.0), Some(expected.1)));
        let left: Vec<_> = std::fs::read_dir(root.path()).unwrap().map(|entry| entry.unwrap().file_name()).collect();
        assert_eq!(left, ["source"], "partial or output left behind");
    }
}

/// The host only listens; the core notices the outage, reconnects, restores
/// the group and asks the host to read its state again.
#[tokio::test]
async fn events_report_an_outage_and_continue_after_it() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let mut backend = Backend::start(&binary).await;
    let (a, b) = paired(&backend).await;
    let next = |client: Client, name: &'static str| async move {
        loop {
            match client.next_event(Duration::from_secs(20)).await {
                Ok(event) if event.name == name => return event,
                Ok(_) => {}
                Err(error) => panic!("no {name}: {error}"),
            }
        }
    };
    backend.child.kill().unwrap();
    next(a.clone(), sendcopy_core::OFFLINE).await;
    backend.restart(&binary).await;
    let event = next(a.clone(), sendcopy_core::RESYNC).await;
    assert_eq!(event.data["membership"], "active");
    next(b.clone(), sendcopy_core::RESYNC).await;
    // Group commands work without pairing again.
    a.send_text(&b.device().device_id, "after the outage", false).await.unwrap();
    assert_eq!(next(b.clone(), "clipboard-update").await.data["text"], "after the outage");
    // Closing ends a blocked wait at once.
    let waiting = tokio::spawn({ let b = b.clone(); async move { loop { if let Err(error) = b.next_event(Duration::from_secs(20)).await { return error; } } } });
    tokio::time::sleep(Duration::from_millis(100)).await;
    b.close();
    let error = tokio::time::timeout(Duration::from_secs(3), waiting).await.unwrap().unwrap();
    assert!(matches!(error, sendcopy_core::Error::Disconnected), "{error}");
}

/// The sender disappears in the middle of a direct download. The next run
/// continues there, and nothing of it uses the relay.
#[tokio::test]
async fn a_direct_transfer_continues_where_it_broke_off() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let Some(ip) = available_lan_ipv4().unwrap_or_default().first().copied() else { return };
    let backend = Backend::start(&binary).await;
    let (a, b) = paired(&backend).await;
    let root = tempfile::tempdir().unwrap();
    let data: Vec<u8> = (0..60 * CHUNK_SIZE + 5).map(|i| (i / 7 % 253) as u8).collect();
    let (source, destination) = (root.path().join("source"), root.path().join("received"));
    tokio::fs::write(&source, &data).await.unwrap();
    let options = ResumableOptions { lan_preference: LanPreference::Bind(ip), ..Default::default() };
    let route = FileRoute::Paired { target_device_id: b.device().device_id.clone() };
    let id = Uuid::new_v4().to_string();
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let seen = std::sync::Mutex::new(Vec::new());
    let broken = tokio::sync::Notify::new();
    let (sent, received) = tokio::join!(
        async {
            tokio::select! {
                _ = a.send_resumable_file_on_route(&source, "payload.bin", route.clone(), &id, options, &send, |_, _| {}) => panic!("not interrupted"),
                _ = broken.notified() => {}
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
            seen.lock().unwrap().push(0);
            a.send_resumable_file_on_route(&source, "payload.bin", route.clone(), &id, options, &send, |_, _| {}).await
        },
        async {
            let offer = b.next_resumable_offer(Duration::from_secs(15), options).await.unwrap();
            b.receive_resumable_file(offer, &destination, options, &receive, |bytes, _| {
                let mut seen = seen.lock().unwrap();
                seen.push(bytes);
                if bytes > 0 && !seen.contains(&0) || seen.len() == 3 { broken.notify_one(); }
            }).await
        }
    );
    assert_eq!(received.unwrap().transport, TransferTransport::Lan);
    assert_eq!(sent.unwrap().transport, TransferTransport::Lan);
    assert_eq!(tokio::fs::read(&destination).await.unwrap(), data);
    let seen = seen.into_inner().unwrap();
    let restart = seen.iter().rposition(|bytes| *bytes == 0).unwrap();
    assert!(seen[restart + 1] >= CHUNK_SIZE as u64, "started again from zero: {seen:?}");
    assert_eq!(a.relay_usage().await.unwrap()["groupBytes"], 0);
}

/// A direct connection can end inside a chunk. The relay continues at the last
/// whole one, so the part behind it must not stay in the file.
#[tokio::test]
async fn the_relay_continues_after_a_broken_direct_transfer() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    let Some(ip) = available_lan_ipv4().unwrap_or_default().first().copied() else { return };
    let mut backend = Backend::start(&binary).await;
    let (a, b) = paired(&backend).await;
    let root = tempfile::tempdir().unwrap();
    let data: Vec<u8> = (0..120 * CHUNK_SIZE + 5).map(|i| (i / 7 % 253) as u8).collect();
    let (source, destination) = (root.path().join("source"), root.path().join("received"));
    tokio::fs::write(&source, &data).await.unwrap();
    let direct = ResumableOptions { lan_preference: LanPreference::Bind(ip), ..Default::default() };
    let relay = ResumableOptions { lan_preference: LanPreference::Disabled, ..Default::default() };
    let route = FileRoute::Paired { target_device_id: b.device().device_id.clone() };
    let id = Uuid::new_v4().to_string();
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let broken = tokio::sync::Notify::new();
    let (sent, received) = tokio::join!(
        async {
            tokio::select! {
                _ = a.send_resumable_file_on_route(&source, "payload.bin", route.clone(), &id, direct, &send, |_, _| {}) => panic!("not interrupted"),
                _ = broken.notified() => {}
            }
            // The relay forgets the direct attempt, so the receiver does not try it again.
            backend.restart(&binary).await;
            a.send_resumable_file_on_route(&source, "payload.bin", route.clone(), &id, relay, &send, |_, _| {}).await
        },
        async {
            let offer = b.next_resumable_offer(Duration::from_secs(15), direct).await.unwrap();
            b.receive_resumable_file(offer, &destination, direct, &receive, |bytes, _| {
                if bytes > CHUNK_SIZE as u64 && bytes % CHUNK_SIZE as u64 != 0 { broken.notify_one(); }
            }).await
        }
    );
    assert_eq!(received.unwrap().transport, TransferTransport::Relay);
    assert_eq!(sent.unwrap().transport, TransferTransport::Relay);
    assert_eq!(tokio::fs::read(&destination).await.unwrap(), data);
}

/// Without relay traffic even a small file goes directly, and a file that
/// cannot go directly says why on both devices.
#[tokio::test]
async fn files_go_directly_when_the_quota_is_used_up() {
    let Ok(binary) = std::env::var("SENDCOPY_TEST_BACKEND") else { return };
    if available_lan_ipv4().unwrap_or_default().is_empty() { return; }
    let backend = Backend::start_with(&binary, &[("RELAY_GROUP_QUOTA_GB", "0.0001"), ("RELAY_TOTAL_QUOTA_GB", "1")]).await;
    let (a, b) = paired(&backend).await;
    let root = tempfile::tempdir().unwrap();
    let route = FileRoute::Paired { target_device_id: b.device().device_id.clone() };
    send_and_receive(&a, &b, route.clone(), root.path(), "no-quota", LanPreference::Auto, true, TransferTransport::Lan).await;
    let usage = a.relay_usage().await.unwrap();
    assert_eq!((&usage["groupBytes"], &usage["groupLimit"]), (&serde_json::json!(0), &serde_json::json!(107374)));

    let source = root.path().join("source-no-quota.bin");
    let options = ResumableOptions { direct_timeout: Duration::from_secs(8), lan_preference: LanPreference::Disabled, ..Default::default() };
    let id = Uuid::new_v4().to_string();
    let (send, receive) = (TransferControl::default(), TransferControl::default());
    let (sent, received, _) = tokio::join!(
        a.send_resumable_file_on_route(&source, "payload.bin", route, &id, options, &send, |_, _| {}),
        async {
            let offer = b.next_resumable_offer(Duration::from_secs(15), options).await.unwrap();
            let options = ResumableOptions { inactivity_timeout: Duration::from_secs(10), ..options };
            b.receive_resumable_file(offer, &root.path().join("never"), options, &receive, |_, _| {}).await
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
