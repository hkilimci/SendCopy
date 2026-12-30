//! Opt-in development harness, not a production client. Each invocation is a new
//! device whose keys are deleted at the end; use only a test server.
use rand_core::{OsRng, RngCore};
use sendcopy_core::{Client, Content, Error, FileToSend, LanPreference, Result, Settings, TransferControl, TransferOptions};
use serde_json::Value;
use std::{io::{self, Write}, path::PathBuf, time::Duration};
use uuid::Uuid;

fn usage() {
    eprintln!("Development/test client (use a test server, not production):");
    eprintln!("  sendcopy-peer receive <server-origin> <destination-path> [--relay-only]");
    eprintln!("  sendcopy-peer send <server-origin> <qr-text> <source-path> [--lan-ip ADDRESS]");
}

fn progress() -> impl FnMut(u64, u64) {
    let mut previous = None;
    move |bytes, total| {
        let percent = (bytes * 100 / total.max(1)) / 5 * 5;
        if previous != Some(percent) {
            eprintln!("Bytes processed: {percent}%");
            previous = Some(percent);
        }
    }
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() == 1 || args.get(1).is_some_and(|arg| arg == "--help" || arg == "-h") {
        usage();
        return;
    }
    if let Err(error) = run(&args).await {
        eprintln!("SendCopy test client: {error}");
        std::process::exit(1);
    }
}

/// Waits until the meeting is over and returns the other device.
async fn met(client: &Client) -> Result<Value> {
    loop {
        let event = client.next_event(Duration::from_secs(150)).await?;
        if event.name != "meeting" { continue; }
        if event.data["stage"] == "done" { return Ok(event.data); }
        if event.data["stage"] == "failed" { return Err(Error::Invalid(event.data["message"].to_string())); }
    }
}

async fn run(args: &[String]) -> Result<()> {
    let receive = args.get(1).is_some_and(|arg| arg == "receive") && (args.len() == 4 || (args.len() == 5 && args[4] == "--relay-only"));
    let send = args.get(1).is_some_and(|arg| arg == "send") && (args.len() == 5 || (args.len() == 7 && args[5] == "--lan-ip"));
    if !receive && !send {
        usage();
        return Err(Error::Invalid("invalid command arguments".into()));
    }
    let platform = std::env::consts::OS;
    let folder = std::env::temp_dir().join(format!("sendcopy-peer-{}", Uuid::new_v4()));
    let settings = Settings { server: args[2].clone(), folder: folder.clone(), name: format!("sendcopy-test-{platform}"), platform: platform.into(), reset: false };
    let mut key = [0; 32];
    OsRng.fill_bytes(&mut key);
    let client = Client::connect(&settings, &key).await?;
    let mut options = TransferOptions::default();
    if receive && args.len() == 5 { options.allow_lan_download = false; }
    if send && args.len() == 7 {
        options.lan_preference = LanPreference::Bind(args[6].parse().map_err(|_| Error::Invalid("invalid LAN IPv4".into()))?);
    }

    let result: Result<()> = async {
        if receive {
            client.create_group().await?;
            println!("QR text: {}", client.show_group_code().await?["qr"].as_str().unwrap_or_default());
            println!("{} joined. Waiting for one file (five minutes)...", met(&client).await?["deviceName"]);
            let offer = client.next_offer(Duration::from_secs(300), options).await?;
            println!("{:?} offers {:?} ({} bytes)", offer.sender_device_name, offer.file_name, offer.file_size);
            print!("Accept this file? [y/N] ");
            io::stdout().flush()?;
            let accepted = tokio::task::spawn_blocking(|| -> io::Result<bool> {
                let mut input = String::new();
                io::stdin().read_line(&mut input)?;
                Ok(input.trim().eq_ignore_ascii_case("y"))
            }).await.map_err(|_| Error::Invalid("confirmation task failed".into()))??;
            if !accepted {
                client.reject_transfer(&offer.transfer_id, options).await?;
                return Err(Error::Invalid("offer declined by tester".into()));
            }
            let output = std::env::current_dir()?.join(PathBuf::from(&args[3]));
            let received = client.receive_file(&offer.transfer_id, &output, options, &TransferControl::default(), progress()).await?;
            println!("Saved {:?} — SHA-256: {}", received.path, received.sha256);
            println!("Receiver confirmation: {:?}; transport: {:?}", received.confirmation, received.transport);
        } else {
            client.enter_code(&args[3]).await?;
            let receiver = met(&client).await?;
            let source = PathBuf::from(&args[4]);
            let (name, id) = (source.file_name().and_then(|value| value.to_str()).unwrap_or("payload.bin"), Uuid::new_v4().to_string());
            let file = FileToSend { transfer_id: &id, device_id: receiver["deviceId"].as_str().unwrap_or_default(), path: &source, name, media_type: "", content: Content::File };
            let sent = client.send_file(file, options, &TransferControl::default(), progress()).await?;
            println!("Receiver confirmed {} bytes — SHA-256: {}; transport: {:?}", sent.file_size, sent.sha256, sent.transport);
        }
        Ok(())
    }.await;
    let _ = client.leave_group().await;
    client.close();
    let _ = std::fs::remove_dir_all(folder);
    result
}
