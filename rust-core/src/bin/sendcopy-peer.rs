//! Opt-in development harness, not a production client. A fresh ephemeral
//! identity is created on each invocation; use only a test server.
use sendcopy_core::{Client, DeviceInfo, Error, FileRoute, Identity, Result, ResumableOptions, TransferControl, LanPreference};
use std::{io::{self, Write}, path::PathBuf, time::Duration};
use uuid::Uuid;

fn usage() {
    eprintln!("Development/test client (use a test server, not production):");
    eprintln!("  sendcopy-peer receive <server-origin> <destination-path> [--relay-only]");
    eprintln!("  sendcopy-peer send <server-origin> <pairing-code> <receiver-id> <source-path> [--lan-ip ADDRESS]");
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

async fn run(args: &[String]) -> Result<()> {
    let receive = args.get(1).is_some_and(|arg| arg == "receive") && (args.len() == 4 || (args.len() == 5 && args[4] == "--relay-only"));
    let send = args.get(1).is_some_and(|arg| arg == "send") && (args.len() == 6 || (args.len() == 8 && args[6] == "--lan-ip"));
    if !receive && !send {
        usage();
        return Err(Error::Invalid("invalid command arguments".into()));
    }
    let platform = std::env::consts::OS;
    let identity = Identity::from_seed(
        DeviceInfo::new(Uuid::new_v4().to_string(), format!("sendcopy-test-{platform}"), platform)?,
        &Identity::generate_seed(),
    )?;
    let client = Client::connect(&args[2], &identity).await?;
    let mut options = ResumableOptions::default();
    if receive && args.len() == 5 { options.allow_lan_download = false; }
    if send && args.len() == 8 {
        options.lan_preference = LanPreference::Bind(args[7].parse().map_err(|_| Error::Invalid("invalid LAN IPv4".into()))?);
    }

    let result: Result<()> = async {
        if receive {
            let code = client.generate_pairing_code().await?;
            client.pair(&code).await?;
            // Do not log private seed, token, or auth challenge.
            println!("Pairing code: {code}");
            println!("Receiver device ID: {}", client.device().device_id);
            println!("Waiting for one file offer (five minutes)...");
            let offer = client.next_resumable_offer(Duration::from_secs(300),options).await?;
            println!("{:?} offers {:?} ({} bytes)", offer.sender_device_name, offer.file_name, offer.file_size);
            print!("Accept this file? [y/N] ");
            io::stdout().flush()?;
            let accepted = tokio::task::spawn_blocking(|| -> io::Result<bool> {
                let mut input = String::new();
                io::stdin().read_line(&mut input)?;
                Ok(input.trim().eq_ignore_ascii_case("y"))
            }).await.map_err(|_| Error::Invalid("confirmation task failed".into()))??;
            if !accepted {
                client.reject_resumable(&offer.transfer_id,options).await?;
                return Err(Error::Invalid("offer declined by tester".into()));
            }
            let output = std::env::current_dir()?.join(PathBuf::from(&args[3]));
            let received = client.receive_resumable_file(offer, &output, options,&TransferControl::default(), progress()).await?;
            println!("Saved {:?} — SHA-256: {}", received.path, received.sha256);
            println!("Receiver confirmation: {:?}; transport: {:?}", received.confirmation, received.transport);
        } else {
            client.pair(&args[3]).await?;
            let route = FileRoute::Paired { target_device_id: args[4].clone() };
            let source = PathBuf::from(&args[5]);
            let name = source.file_name().and_then(|value| value.to_str()).unwrap_or("payload.bin");
            let sent = client.send_resumable_file_on_route(&source, name, route,&Uuid::new_v4().to_string(), options,&TransferControl::default(), progress()).await?;
            println!("Receiver confirmed {} bytes — SHA-256: {}; transport: {:?}", sent.file_size, sent.sha256, sent.transport);
        }
        Ok(())
    }.await;
    let _ = client.leave_group().await;
    result
}
