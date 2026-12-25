//! V2 is the only file protocol: a windowed relay transfer with a durable
//! receiver cursor, an authenticated direct path that shares this cursor, and
//! idempotent commands.
//! The relay parks status and pull requests, so nothing here polls it.
use crate::lan::{self, LanOffer, LanPreference, LanServer};
use crate::transport::Reply;
use crate::{needs_reconnect, Client, Confirmation, Error, FileRoute, ReceivedFile, Result, SentFile, TransferTransport, CHUNK_SIZE, MAX_FILE_SIZE};
use bytes::Bytes;
use futures_util::{future::BoxFuture, stream::FuturesUnordered, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, path::{Path, PathBuf}, sync::{atomic::{AtomicU64, Ordering}, Arc, Mutex, PoisonError, Weak}, time::{Duration, SystemTime}};
use tokio::{
    fs::{self, File, OpenOptions},
    io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt, SeekFrom},
    sync::{watch, OwnedMutexGuard},
    time::{self, Instant},
};
use uuid::Uuid;

/// Longest time the relay parks a request.
const MAX_WAIT: Duration = Duration::from_secs(25);
/// Time allowed for an answer on top of any parking time.
const REPLY_TIMEOUT: Duration = Duration::from_secs(15);
/// One chunk on a very slow uplink.
const CHUNK_TIMEOUT: Duration = Duration::from_secs(40);
/// A LAN stream that stalls this long is broken.
const LAN_READ_TIMEOUT: Duration = Duration::from_secs(15);
/// How often a direct download is synced to disk and confirmed.
const LAN_RECEIPT_INTERVAL: Duration = Duration::from_secs(1);
/// Pause between two direct attempts while there is no other way.
const LAN_PAUSE: Duration = Duration::from_secs(3);
/// The slowest expected speed at which a receiver checks a complete file.
const VERIFY_RATE: u64 = 20 * 1024 * 1024;
/// A host that cancelled does not wait longer than this for the relay.
const CANCEL_TIMEOUT: Duration = Duration::from_secs(15);
/// The most chunks in flight in one direction. The relay sets the real limit.
const MAX_WINDOW: usize = 16;

/// Cancels one transfer from any thread and tells what it waits for.
#[derive(Clone)]
pub struct TransferControl {
    cancel: Arc<watch::Sender<bool>>,
    waiting: Arc<Mutex<Option<String>>>,
}
impl Default for TransferControl {
    fn default() -> Self { Self { cancel: Arc::new(watch::Sender::new(false)), waiting: Arc::default() } }
}
impl TransferControl {
    pub fn cancel(&self) { self.cancel.send_replace(true); }
    pub fn is_cancelled(&self) -> bool { *self.cancel.borrow() }
    async fn cancelled(&self) { let _ = self.cancel.subscribe().wait_for(|cancelled| *cancelled).await; }
    /// A sentence for people while the transfer cannot use the relay and the
    /// devices do not reach each other.
    pub fn waiting_for(&self) -> Option<String> { self.waiting.lock().unwrap_or_else(PoisonError::into_inner).clone() }
    fn set_waiting(&self, reason: Option<String>) { *self.waiting.lock().unwrap_or_else(PoisonError::into_inner) = reason; }
}

/// Decides how long a run may go on without progress.
struct Patience<'a> {
    moved: Instant,
    options: &'a ResumableOptions,
    control: &'a TransferControl,
}
impl<'a> Patience<'a> {
    fn new(options: &'a ResumableOptions, control: &'a TransferControl) -> Self {
        Self { moved: Instant::now(), options, control }
    }

    fn progress(&mut self) {
        self.moved = Instant::now();
        self.control.set_waiting(None);
    }

    fn deadline(&self, state: &ResumableOffer) -> Instant {
        self.moved + if state.blocked.is_some() { self.options.direct_timeout }
            // The receiver reads the whole file again before it confirms.
            else if state.is_complete() { self.options.inactivity_timeout + Duration::from_secs(state.file_size / VERIFY_RATE) }
            else { self.options.inactivity_timeout }
    }

    /// Fails once nothing has moved for too long. Until then it shows what
    /// the transfer waits for.
    fn check(&self, state: &ResumableOffer) -> Result<()> {
        if Instant::now() >= self.deadline(state) { return Err(self.over(state)); }
        if self.moved.elapsed() > LAN_PAUSE { self.control.set_waiting(state.blocked_text.clone()); }
        Ok(())
    }

    fn over(&self, state: &ResumableOffer) -> Error {
        match (&state.blocked, &state.blocked_text) {
            (Some(reason), Some(text)) => Error::rejected(reason, format!("{text} Retry on both devices continues where it stopped.")),
            _ => Error::DeliveryUnknown(state.transfer_id.clone()),
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct ResumableOptions {
    /// How long a sender waits for the receiver's answer. Afterwards the offer
    /// is withdrawn. The relay itself drops unanswered offers after 2 minutes.
    pub approval_timeout: Duration,
    /// How long an accepted transfer may make no progress.
    pub inactivity_timeout: Duration,
    /// How long it may wait for a direct connection when the relay does not
    /// carry the file.
    pub direct_timeout: Duration,
    /// How long one outage may last.
    pub reconnect_timeout: Duration,
    pub lan_preference: LanPreference,
    pub allow_lan_download: bool,
    /// Free space that a receiver needs on top of the file, for example for
    /// the copy in its final place.
    pub spare_space: u64,
}
impl Default for ResumableOptions {
    fn default() -> Self {
        Self {
            approval_timeout: Duration::from_secs(115),
            inactivity_timeout: Duration::from_secs(90),
            direct_timeout: Duration::from_secs(600),
            reconnect_timeout: Duration::from_secs(60),
            lan_preference: LanPreference::Auto,
            allow_lan_download: true,
            spare_space: 0,
        }
    }
}

fn needs_approval() -> bool { true }

/// The sender's direct offer. It holds a secret, so it is never printed.
#[derive(Clone, Deserialize)]
#[serde(transparent)]
struct Announcement(Value);
impl std::fmt::Debug for Announcement {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("Announcement") }
}

/// A snapshot of one transfer. Only the identity fields stay constant.
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ResumableOffer {
    pub transfer_id: String,
    pub phase: String,
    pub sender_device_id: String,
    pub sender_device_name: String,
    pub receiver_device_id: String,
    pub file_name: String,
    pub file_size: u64,
    pub sha256: String,
    pub next_chunk: u64,
    pub route: String,
    pub transport: String,
    #[serde(default)]
    pub window: u64,
    /// Unix milliseconds.
    #[serde(default)]
    pub expires_at: i64,
    #[serde(default)]
    pub lan_active: bool,
    /// False when the user already allowed this sender: a device of the same
    /// group, or a known device that is always allowed. Only `pending_offers`
    /// reports it; without the answer of the relay the user has to be asked.
    #[serde(default = "needs_approval")]
    pub needs_approval: bool,
    /// Why the relay does not carry this file, as a code and as a sentence for
    /// people. It then waits for a direct connection.
    #[serde(default)]
    pub blocked: Option<String>,
    #[serde(default)]
    pub blocked_text: Option<String>,
    #[serde(default, skip_serializing)]
    lan: Option<Announcement>,
    #[serde(default, skip_serializing)]
    epoch: String,
    #[serde(default, skip_serializing)]
    version: String,
}

impl ResumableOffer {
    fn parse(value: &Value) -> Result<Self> {
        let state = Self::deserialize(value).map_err(|_| Error::Protocol("invalid transfer snapshot".into()))?;
        validate_id(&state.transfer_id)?;
        if state.file_size == 0 || state.file_size > MAX_FILE_SIZE || !valid_hash(&state.sha256)
            || state.next_chunk > count(state.file_size)
            || !matches!(state.phase.as_str(), "offered" | "accepted" | "completed" | "cancelled" | "rejected" | "expired")
            || !matches!(state.route.as_str(), "paired" | "known" | "one-time")
            || !matches!(state.transport.as_str(), "relay" | "lan")
        {
            return Err(Error::Protocol("invalid transfer state".into()));
        }
        Ok(state)
    }

    /// Checks that `next` is the same immutable transfer and still running.
    fn follow(&self, next: &Self) -> Result<()> {
        if self.transfer_id != next.transfer_id || self.file_size != next.file_size
            || self.sha256 != next.sha256 || self.sender_device_id != next.sender_device_id
            || self.receiver_device_id != next.receiver_device_id || self.file_name != next.file_name
            || self.route != next.route
        {
            return Err(Error::Integrity("transfer metadata changed".into()));
        }
        match next.phase.as_str() {
            "cancelled" => Err(Error::rejected("peer_cancelled", "The other device cancelled the transfer.")),
            "rejected" => Err(Error::rejected("declined", "The other device declined the transfer.")),
            "expired" => Err(Error::rejected("expired", "The transfer expired.")),
            _ => Ok(()),
        }
    }

    /// Whether the receiver has every byte of the file.
    fn is_complete(&self) -> bool { self.next_chunk == count(self.file_size) }

    fn lease(&self) -> Option<&str> { self.lan.as_ref()?.0["lease"].as_str() }

    fn transport(&self) -> TransferTransport {
        if self.transport == "lan" { TransferTransport::Lan } else { TransferTransport::Relay }
    }

    fn received(&self, path: &Path, confirmation: Confirmation, transport: TransferTransport) -> ReceivedFile {
        ReceivedFile {
            transfer_id: self.transfer_id.clone(), path: path.into(), file_size: self.file_size,
            sha256: self.sha256.clone(), confirmation, transport,
        }
    }
}

fn validate_id(id: &str) -> Result<()> {
    if Uuid::parse_str(id).is_ok_and(|uuid| uuid.to_string() == id) { Ok(()) }
    else { Err(Error::Invalid("canonical UUID transferId required".into())) }
}
fn valid_hash(hash: &str) -> bool {
    hash.len() == 64 && hash.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}
fn count(size: u64) -> u64 { size.div_ceil(CHUNK_SIZE as u64) }
fn offset(size: u64, index: u64) -> u64 { size.min(index.saturating_mul(CHUNK_SIZE as u64)) }
fn chunk_len(size: u64, index: u64) -> usize { (offset(size, index + 1) - offset(size, index)) as usize }
fn cancelled() -> Error { Error::rejected("cancelled", "Transfer cancelled.") }
/// The transfer can never continue, so its partial file is useless.
fn is_over(error: &Error) -> bool {
    matches!(error.reason(), Some("cancelled" | "peer_cancelled" | "declined" | "expired" | "unavailable"))
}

/// The partial file of a transfer. It is next to the destination, so that
/// publishing it is a rename on the same volume.
fn partial_path(id: &str, destination: &Path) -> Result<PathBuf> {
    let parent = destination.parent().filter(|parent| !parent.as_os_str().is_empty())
        .ok_or_else(|| Error::Invalid("destination needs a parent folder".into()))?;
    if destination.file_name().is_none() { return Err(Error::Invalid("invalid destination".into())); }
    let partial = parent.join(format!(".sendcopy-v2-{id}.partial"));
    if partial == destination { return Err(Error::Invalid("destination cannot be the partial file".into())); }
    Ok(partial)
}

/// Only one receiver at a time may change a partial file. A receiver whose
/// connection was closed needs a moment to stop. Until then it could truncate
/// the file under a new run.
async fn lock_partial(partial: &Path) -> OwnedMutexGuard<()> {
    static LOCKS: Mutex<BTreeMap<PathBuf, Weak<tokio::sync::Mutex<()>>>> = Mutex::new(BTreeMap::new());
    let lock = {
        let mut locks = LOCKS.lock().unwrap_or_else(PoisonError::into_inner);
        locks.retain(|_, lock| lock.strong_count() > 0);
        let known = locks.get(partial).and_then(Weak::upgrade);
        known.unwrap_or_else(|| {
            let lock = Arc::default();
            locks.insert(partial.into(), Arc::downgrade(&lock));
            lock
        })
    };
    lock.lock_owned().await
}

/// Deletes what an interrupted transfer left behind. Needs no connection.
pub async fn remove_partial(id: &str, destination: &Path) -> Result<()> {
    validate_id(id)?;
    match fs::remove_file(partial_path(id, destination)?).await {
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error.into()),
        _ => Ok(()),
    }
}

async fn file_hash(file: &mut File, size: u64) -> Result<String> {
    let changed = || Error::Integrity("file length changed".into());
    if file.metadata().await?.len() != size { return Err(changed()); }
    file.seek(SeekFrom::Start(0)).await?;
    let mut hash = Sha256::new();
    let mut left = size;
    let mut buffer = vec![0u8; 4 * CHUNK_SIZE];
    while left > 0 {
        let n = left.min(buffer.len() as u64) as usize;
        file.read_exact(&mut buffer[..n]).await?;
        hash.update(&buffer[..n]);
        left -= n as u64;
    }
    if file.metadata().await?.len() != size { return Err(changed()); }
    Ok(format!("{:x}", hash.finalize()))
}

/// Hashes a file that this device sends. Repeating a transfer after an
/// interruption does not read an unchanged file again.
async fn source_hash(path: &Path, file: &mut File, size: u64) -> Result<String> {
    type Known = BTreeMap<PathBuf, (u64, SystemTime, String)>;
    static KNOWN: Mutex<Known> = Mutex::new(BTreeMap::new());
    let known = || KNOWN.lock().unwrap_or_else(PoisonError::into_inner);
    let modified = file.metadata().await?.modified()?;
    if let Some((_, _, hash)) = known().get(path).filter(|known| known.0 == size && known.1 == modified) { return Ok(hash.clone()); }
    let hash = file_hash(file, size).await?;
    if size >= lan::LAN_THRESHOLD && file.metadata().await?.modified()? == modified {
        let mut known = known();
        if known.len() >= 64 { known.pop_first(); }
        known.insert(path.into(), (size, modified, hash.clone()));
    }
    Ok(hash)
}

/// Refuses a file that does not fit on the disk before any byte is sent.
fn check_space(folder: &Path, needed: u64) -> Result<()> {
    let Some(free) = crate::disk::free_space(folder).filter(|free| *free < needed) else { return Ok(()) };
    let gb = |bytes: u64| bytes as f64 / (1u64 << 30) as f64;
    Err(Error::rejected("no_space", format!("Not enough free space: {:.1} GB is needed and {:.1} GB is free.", gb(needed), gb(free))))
}

/// Whether the destination holds the complete file of this offer.
async fn is_saved(offer: &ResumableOffer, destination: &Path) -> bool {
    if !fs::symlink_metadata(destination).await.is_ok_and(|found| found.is_file()) { return false; }
    let Ok(mut file) = File::open(destination).await else { return false };
    file_hash(&mut file, offer.file_size).await.is_ok_and(|hash| hash == offer.sha256)
}

async fn read_chunk(file: &mut File, size: u64, index: u64) -> Result<Bytes> {
    file.seek(SeekFrom::Start(offset(size, index))).await?;
    let mut bytes = vec![0; chunk_len(size, index)];
    file.read_exact(&mut bytes).await.map_err(|error| match error.kind() {
        std::io::ErrorKind::UnexpectedEof => Error::Integrity("source file changed during the transfer".into()),
        _ => error.into(),
    })?;
    Ok(bytes.into())
}

/// Moves the verified partial to its final name without replacing any other
/// file. Creating the name first reserves it, which also works on volumes
/// without hard links such as exFAT.
async fn publish(partial: &Path, destination: &Path, reserved: bool) -> Result<()> {
    if !reserved { OpenOptions::new().write(true).create_new(true).open(destination).await?; }
    if let Err(error) = fs::rename(partial, destination).await {
        let _ = fs::remove_file(destination).await;
        return Err(error.into());
    }
    Ok(())
}

impl Client {
    /// Runs a transfer command until it has an answer. Every V2 command is
    /// idempotent, so repeating it after a lost answer is safe.
    async fn v2_request(&self, op: &str, payload: Value, chunk: Option<Bytes>, timeout: Duration, options: &ResumableOptions) -> Result<Reply> {
        let name = format!("transfer-v2-{op}");
        let mut outage: Option<Instant> = None;
        let mut refused: Option<Instant> = None;
        loop {
            let session = self.session();
            let result = if session.is_closed() { Err(Error::Disconnected) }
                else { session.request(&name, payload.clone(), chunk.clone(), timeout).await };
            match result {
                Ok(reply) => return Ok(reply),
                Err(Error::RetryLater { reason, message, after }) => {
                    let deadline = *refused.get_or_insert(Instant::now() + options.inactivity_timeout);
                    if Instant::now() + after > deadline { return Err(Error::RetryLater { reason, message, after }); }
                    time::sleep(after).await;
                }
                Err(Error::Busy) => time::sleep(Duration::from_millis(50)).await,
                Err(error) if needs_reconnect(&error) => {
                    let deadline = *outage.get_or_insert(Instant::now() + options.reconnect_timeout);
                    if Instant::now() >= deadline { return Err(error); }
                    self.reconnect(&session, deadline).await?;
                }
                Err(error) => return Err(error),
            }
        }
    }

    async fn v2_state(&self, op: &str, payload: Value, options: &ResumableOptions) -> Result<ResumableOffer> {
        let id = payload["transferId"].clone();
        let state = ResumableOffer::parse(&self.v2_request(op, payload, None, REPLY_TIMEOUT, options).await?.data)?;
        if id != state.transfer_id.as_str() { return Err(Error::Protocol("wrong transfer ID".into())); }
        Ok(state)
    }

    /// Returns as soon as the transfer differs from `version`, or its current
    /// state after `wait`.
    async fn v2_changed(&self, id: String, version: String, wait: Duration, options: ResumableOptions) -> Result<ResumableOffer> {
        let wait = wait.min(MAX_WAIT);
        let payload = json!({"transferId":id,"version":version,"waitMs":wait.as_millis() as u64});
        ResumableOffer::parse(&self.v2_request("status", payload, None, wait + REPLY_TIMEOUT, &options).await?.data)
    }

    pub async fn resumable_status(&self, id: &str, options: ResumableOptions) -> Result<ResumableOffer> {
        validate_id(id)?;
        self.v2_state("status", json!({"transferId":id}), &options).await
    }

    /// Every offer that waits for this device's answer, oldest first. The host
    /// calls it after connecting and after each `transfer-v2-offers` or
    /// `core-resync` event, and replaces its list with the result.
    pub async fn pending_offers(&self, options: ResumableOptions) -> Result<Vec<ResumableOffer>> {
        let reply = self.v2_request("list", json!({}), None, REPLY_TIMEOUT, &options).await?.data;
        let me = self.device().device_id;
        reply["offers"].as_array().ok_or_else(|| Error::Protocol("missing offers".into()))?.iter().map(|value| {
            let offer = ResumableOffer::parse(value)?;
            if offer.receiver_device_id != me || offer.phase != "offered" { return Err(Error::Protocol("wrong recipient".into())); }
            Ok(offer)
        }).collect()
    }

    /// Waits for one offer. For hosts without an event loop.
    pub async fn next_resumable_offer(&self, wait: Duration, options: ResumableOptions) -> Result<ResumableOffer> {
        let deadline = Instant::now() + wait;
        let search = async {
            loop {
                let changed = self.0.events.offers.notified();
                tokio::pin!(changed);
                changed.as_mut().enable();
                if let Some(offer) = self.pending_offers(options).await?.into_iter().next() { return Ok(offer); }
                let session = self.session();
                tokio::select! {
                    _ = changed => {}
                    _ = session.closed() => {}
                    _ = time::sleep(MAX_WAIT) => {}
                }
            }
        };
        time::timeout_at(deadline, search).await.unwrap_or_else(|_| Err(Error::Timeout("offer".into())))
    }

    pub async fn reject_resumable(&self, id: &str, options: ResumableOptions) -> Result<()> {
        validate_id(id)?;
        self.v2_state("reject", json!({"transferId":id}), &options).await?;
        Ok(())
    }

    /// Ends the transfer for both devices.
    pub async fn cancel_resumable(&self, id: &str, options: ResumableOptions) -> Result<()> {
        validate_id(id)?;
        self.v2_state("cancel", json!({"transferId":id}), &options).await?;
        Ok(())
    }

    /// Gives up an interrupted transfer: ends it for both devices and deletes
    /// the partial file. `destination` is the one given to
    /// `receive_resumable_file`; a sender passes `None`.
    pub async fn discard_resumable(&self, id: &str, destination: Option<&Path>, options: ResumableOptions) -> Result<()> {
        if let Some(destination) = destination { remove_partial(id, destination).await?; }
        match self.cancel_resumable(id, options).await {
            // Nothing is left to cancel.
            Err(error) if matches!(error.reason(), Some("unavailable" | "state")) => Ok(()),
            result => result,
        }
    }

    /// The caller generates and keeps the UUID. After an interruption repeat
    /// the call with the same UUID, source and target. A lost answer is never a
    /// reason for a new UUID.
    #[allow(clippy::too_many_arguments)]
    pub async fn send_resumable_file(&self, path: &Path, name: &str, target: &str, id: &str, options: ResumableOptions, control: &TransferControl, progress: impl FnMut(u64, u64)) -> Result<SentFile> {
        self.send_resumable_file_on_route(path, name, FileRoute::Paired { target_device_id: target.into() }, id, options, control, progress).await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn send_resumable_file_on_route(&self, path: &Path, name: &str, route: FileRoute, id: &str, options: ResumableOptions, control: &TransferControl, mut progress: impl FnMut(u64, u64)) -> Result<SentFile> {
        validate_id(id)?;
        if name.is_empty() || name.len() > 255 || route.target().is_empty() { return Err(Error::Invalid("invalid offer".into())); }
        let mut file = File::open(path).await?;
        let meta = file.metadata().await?;
        let size = meta.len();
        if !meta.is_file() || size == 0 || size > MAX_FILE_SIZE { return Err(Error::Invalid("unsupported source size or type".into())); }
        let sha = tokio::select! {
            biased;
            _ = control.cancelled() => return Err(cancelled()),
            result = source_hash(path, &mut file, size) => result?,
        };
        let state = tokio::select! {
            biased;
            _ = control.cancelled() => None,
            result = self.send(path, &mut file, name, size, &sha, &route, id, &options, control, &mut progress) => Some(result?),
        };
        let state = match state {
            Some(state) => state,
            None => self.stop(id, options).await?,
        };
        Ok(SentFile { transfer_id: id.into(), file_size: size, sha256: sha, transport: state.transport() })
    }

    /// The host cancelled. Returns the state only if the transfer had already
    /// completed.
    async fn stop(&self, id: &str, options: ResumableOptions) -> Result<ResumableOffer> {
        let options = ResumableOptions { reconnect_timeout: CANCEL_TIMEOUT, inactivity_timeout: CANCEL_TIMEOUT, ..options };
        match self.cancel_resumable(id, options).await {
            Ok(()) => Err(cancelled()),
            Err(error) if error.reason() == Some("unavailable") => Err(cancelled()),
            Err(error) if error.reason() == Some("state") => self.resumable_status(id, options).await,
            Err(_) => Err(Error::DeliveryUnknown(id.into())),
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn send(&self, path: &Path, file: &mut File, name: &str, size: u64, sha: &str, route: &FileRoute, id: &str, options: &ResumableOptions, control: &TransferControl, progress: &mut impl FnMut(u64, u64)) -> Result<ResumableOffer> {
        let mut payload = json!({"transferId":id,"fileName":name,"fileSize":size,"sha256":sha});
        route.add_fields(&mut payload);
        let offer = self.v2_state("offer", payload, options).await?;
        if offer.sender_device_id != self.device().device_id || offer.receiver_device_id != route.target()
            || offer.file_size != size || offer.sha256 != sha || offer.file_name != name || offer.route != route.name()
        {
            return Err(Error::Integrity("offer response mismatch".into()));
        }
        let mut state = offer.clone();
        offer.follow(&state)?;
        let approval = Instant::now() + options.approval_timeout;
        while state.phase == "offered" {
            let left = approval.saturating_duration_since(Instant::now());
            if left.is_zero() {
                // Withdraw the offer, or the receiver could accept it later.
                self.cancel_resumable(id, *options).await?;
                return Err(Error::rejected("not_accepted", "The other device did not answer in time."));
            }
            state = self.v2_changed(id.into(), state.version, left, *options).await?;
            offer.follow(&state)?;
        }
        let mut patience = Patience::new(options, control);
        while state.phase == "accepted" && !state.is_complete() {
            let before = state.next_chunk;
            state = self.send_over_lan(path, &offer, state, options, &mut patience, progress).await?;
            // It broke off, but the devices do reach each other.
            if state.next_chunk > before { continue; }
            match self.v2_state("relay-start", json!({"transferId":id}), options).await {
                Ok(admitted) => {
                    state = admitted;
                    break;
                }
                // Blocked, or the transfer changed meanwhile.
                Err(Error::Rejected { reason, .. }) if matches!(reason.as_str(), "state" | "too_large" | "quota_exceeded" | "relay_full") => {}
                Err(error) => return Err(error),
            }
            state = self.resumable_status(id, *options).await?;
            offer.follow(&state)?;
            patience.check(&state)?;
            time::sleep(LAN_PAUSE).await;
        }
        offer.follow(&state)?;
        self.send_over_relay(file, &offer, state, options, &mut patience, progress).await
    }

    /// Offers a direct download from the receiver's cursor on, and waits until
    /// the file is complete or the attempt ends. If the relay does not carry
    /// the file, the offer stands until the devices reach each other.
    async fn send_over_lan(&self, path: &Path, offer: &ResumableOffer, mut state: ResumableOffer, options: &ResumableOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<ResumableOffer> {
        let (id, size) = (&offer.transfer_id, offer.file_size);
        let blocked = state.blocked.is_some();
        let addresses = lan::select_binds(options.lan_preference, size, blocked);
        if addresses.is_empty() { return Ok(state); }
        let Ok(server) = LanServer::start(&addresses, id, path, size, &offer.sha256).await else { return Ok(state) };
        let mut announcement = server.announcement(id);
        announcement["lease"] = json!(Uuid::new_v4().to_string());
        state = match self.v2_state("lan-start", announcement, options).await {
            Ok(state) => state,
            Err(Error::Rejected { .. }) => return self.resumable_status(id, *options).await,
            Err(error) => return Err(error),
        };
        progress(offset(size, state.next_chunk), size);
        while state.lan_active {
            offer.follow(&state)?;
            patience.check(&state)?;
            let cursor = state.next_chunk;
            state = self.v2_changed(id.clone(), state.version, LAN_PAUSE, *options).await?;
            if state.next_chunk > cursor {
                patience.progress();
                progress(offset(size, state.next_chunk), size);
            } else if lan::select_binds(options.lan_preference, size, blocked) != addresses {
                // This device is in another network now.
                break;
            }
        }
        offer.follow(&state)?;
        Ok(state)
    }

    async fn put_chunk(&self, id: &str, index: u64, chunk: Bytes, options: &ResumableOptions) -> (Instant, Result<Reply>) {
        let started = Instant::now();
        (started, self.v2_request("put", json!({"transferId":id,"chunkIndex":index}), Some(chunk), CHUNK_TIMEOUT, options).await)
    }

    /// Keeps a window of chunks staged at the relay until the receiver has all
    /// of them and confirmed the file.
    async fn send_over_relay(&self, file: &mut File, offer: &ResumableOffer, mut state: ResumableOffer, options: &ResumableOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<ResumableOffer> {
        let (id, size) = (&offer.transfer_id, offer.file_size);
        let total = count(size);
        let mut next = state.next_chunk;
        // Starts small and grows with short answer times: a slow uplink must
        // not queue so much that heartbeats and cancellation get stuck.
        let mut window = 2;
        let mut puts = FuturesUnordered::new();
        let mut change = Box::pin(self.v2_changed(id.clone(), state.version.clone(), MAX_WAIT, *options));
        patience.progress();
        progress(offset(size, state.next_chunk), size);
        while state.phase != "completed" {
            while puts.len() < window && next < total.min(state.next_chunk + state.window) {
                let chunk = read_chunk(file, size, next).await?;
                puts.push(self.put_chunk(id, next, chunk, options));
                next += 1;
            }
            let update = tokio::select! {
                Some((started, result)) = puts.next() => {
                    let update = ResumableOffer::parse(&result?.data)?;
                    let latency = started.elapsed();
                    if latency < Duration::from_millis(1500) { window = (window + 1).min(MAX_WINDOW); }
                    if latency > Duration::from_secs(3) { window = (window - 1).max(1); }
                    update
                }
                result = &mut change => {
                    let update = result?;
                    change = Box::pin(self.v2_changed(id.clone(), update.version.clone(), MAX_WAIT, *options));
                    update
                }
                _ = time::sleep_until(patience.deadline(&state)) => return Err(patience.over(&state)),
            };
            offer.follow(&update)?;
            let cursor = update.next_chunk.max(state.next_chunk);
            // The relay lost staged chunks: send everything after the cursor again.
            next = if update.epoch == state.epoch { next.max(cursor) } else { cursor };
            if cursor > state.next_chunk {
                patience.progress();
                progress(offset(size, cursor), size);
            }
            state = ResumableOffer { next_chunk: cursor, ..update };
        }
        if state.next_chunk != total { return Err(Error::Integrity("premature completion".into())); }
        Ok(state)
    }

    /// The user selects the destination, never the remote name. To resume,
    /// repeat the call with the same offer and destination.
    pub async fn receive_resumable_file(&self, offer: ResumableOffer, destination: &Path, options: ResumableOptions, control: &TransferControl, mut progress: impl FnMut(u64, u64)) -> Result<ReceivedFile> {
        let id = &offer.transfer_id;
        validate_id(id)?;
        let partial = partial_path(id, destination)?;
        // Kept until this run no longer needs the file.
        let mut running = None;
        let result = tokio::select! {
            biased;
            _ = control.cancelled() => match self.stop(id, options).await {
                Ok(_) => Err(cancelled()),
                Err(error) => Err(error),
            },
            result = async {
                running = Some(lock_partial(&partial).await);
                self.fetch(&offer, destination, &partial, &options, control, &mut progress).await
            } => result,
        };
        let (state, reserved) = match result {
            Ok(fetched) => fetched,
            Err(error) => {
                if !is_over(&error) { return Err(error); }
                let _ = fs::remove_file(&partial).await;
                // An earlier run can have saved the file before the relay closed the
                // transfer. The host still has to hear that the file is complete.
                if error.reason() == Some("cancelled") || !is_saved(&offer, destination).await { return Err(error); }
                progress(offer.file_size, offer.file_size);
                return Ok(offer.received(destination, Confirmation::SavedClosed, offer.transport()));
            }
        };
        // From here on the file is complete, so cancelling has no effect.
        if let Some(reserved) = reserved { publish(&partial, destination, reserved).await?; }
        // The file is safe even if this confirmation gets lost. Repeating the
        // whole call then only repeats the confirmation.
        let confirmation = match self.v2_state("finish", json!({"transferId":id,"sha256":offer.sha256}), &options).await {
            Ok(done) if done.phase == "completed" => Confirmation::Confirmed,
            Err(error) if matches!(error.reason(), Some("unavailable" | "state")) => Confirmation::SavedClosed,
            _ => Confirmation::SavedUnconfirmed,
        };
        Ok(offer.received(destination, confirmation, state.transport()))
    }

    /// Downloads and verifies the partial file. The second value is `None` if
    /// an earlier run already published it, or tells whether an earlier run
    /// already reserved the destination name.
    #[allow(clippy::too_many_arguments)]
    async fn fetch(&self, offer: &ResumableOffer, destination: &Path, partial: &Path, options: &ResumableOptions, control: &TransferControl, progress: &mut impl FnMut(u64, u64)) -> Result<(ResumableOffer, Option<bool>)> {
        let id = &offer.transfer_id;
        let mut state = self.resumable_status(id, *options).await?;
        offer.follow(&state)?;
        if state.receiver_device_id != self.device().device_id { return Err(Error::Invalid("wrong receiver".into())); }
        let size = state.file_size;
        let total = count(size);
        let mut reserved = false;
        match fs::symlink_metadata(destination).await {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
            Ok(found) => {
                // Only a crash after the last chunk explains an existing file.
                let taken = || Error::rejected("destination_exists", "A file with this name already exists.");
                if state.next_chunk != total || !found.is_file() { return Err(taken()); }
                if found.len() > 0 {
                    if found.len() != size || file_hash(&mut File::open(destination).await?, size).await? != state.sha256 { return Err(taken()); }
                    progress(size, size);
                    return Ok((state, None));
                }
                if !fs::symlink_metadata(partial).await.is_ok_and(|meta| meta.is_file() && meta.len() == size) { return Err(taken()); }
                reserved = true;
            }
        }
        if state.phase == "completed" { return Err(Error::Integrity("the received file is missing".into())); }
        let mut file = match OpenOptions::new().create_new(true).read(true).write(true).open(partial).await {
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                if !fs::symlink_metadata(partial).await?.is_file() { return Err(Error::Invalid("partial file is not regular".into())); }
                OpenOptions::new().read(true).write(true).open(partial).await?
            }
            result => result?,
        };
        let acknowledged = offset(size, state.next_chunk);
        if file.metadata().await?.len() < acknowledged {
            return Err(self.abandon(id, partial, options, "the partial file lost data").await);
        }
        // Everything after the cursor was never confirmed as durable.
        file.set_len(acknowledged).await?;
        if let Err(error) = check_space(partial.parent().unwrap_or(partial), (size - acknowledged).saturating_add(options.spare_space)) {
            if acknowledged == 0 { let _ = fs::remove_file(partial).await; }
            return Err(error);
        }
        if state.phase == "offered" {
            state = self.v2_state("accept", json!({"transferId":id}), options).await?;
            offer.follow(&state)?;
        }
        progress(acknowledged, size);
        let mut patience = Patience::new(options, control);
        while !state.is_complete() {
            state = if state.lan.is_some() { self.receive_over_lan(&mut file, offer, state, options, &mut patience, progress).await? }
                else { self.receive_chunks(&mut file, offer, state, options, &mut patience, progress).await? };
        }
        if file_hash(&mut file, size).await? != offer.sha256 {
            return Err(self.abandon(id, partial, options, "the received file differs from the original").await);
        }
        file.sync_all().await?;
        drop(file);
        // The sender may have cancelled while the file was being verified.
        state = self.resumable_status(id, *options).await?;
        offer.follow(&state)?;
        Ok((state, Some(reserved)))
    }

    /// Repeating this transfer cannot succeed: tell the sender and clean up.
    async fn abandon(&self, id: &str, partial: &Path, options: &ResumableOptions, reason: &str) -> Error {
        let _ = self.cancel_resumable(id, ResumableOptions { reconnect_timeout: CANCEL_TIMEOUT, ..*options }).await;
        let _ = fs::remove_file(partial).await;
        Error::Integrity(reason.into())
    }

    async fn pull_chunk(&self, id: &str, index: u64, options: &ResumableOptions) -> (u64, Result<Reply>) {
        let payload = json!({"transferId":id,"chunkIndex":index,"waitMs":MAX_WAIT.as_millis() as u64});
        (index, self.v2_request("pull", payload, None, MAX_WAIT + CHUNK_TIMEOUT, options).await)
    }

    /// Syncs the file and then confirms its first `cursor` chunks: a crash in
    /// between only repeats them.
    async fn confirm(&self, op: &str, file: &File, cursor: u64, offer: &ResumableOffer, options: &ResumableOptions) -> Result<ResumableOffer> {
        file.sync_data().await?;
        let state = self.v2_state(op, json!({"transferId":offer.transfer_id,"nextChunk":cursor}), options).await?;
        offer.follow(&state)?;
        if state.next_chunk < cursor { return Err(Error::Protocol("receipt was not recorded".into())); }
        Ok(state)
    }

    /// Writes chunks in order and confirms them in batches: while one batch is
    /// being synced to disk, the next one arrives. Returns when the file is
    /// complete or the sender offers a direct connection.
    async fn receive_chunks(&self, file: &mut File, offer: &ResumableOffer, mut state: ResumableOffer, options: &ResumableOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<ResumableOffer> {
        let (id, size) = (&offer.transfer_id, offer.file_size);
        let total = count(size);
        // A direct download that broke off leaves a part of a chunk behind.
        let start = offset(size, state.next_chunk);
        file.set_len(start).await?;
        file.seek(SeekFrom::Start(start)).await?;
        let mut written = state.next_chunk;
        let mut requested = written;
        let mut early = BTreeMap::new();
        let mut pulls = FuturesUnordered::new();
        let mut receipt: Option<BoxFuture<'_, Result<ResumableOffer>>> = None;
        // Seconds per chunk. Requests cover about three seconds of data, so a
        // slow downlink does not delay heartbeats and other answers.
        let mut pace = 0.75_f64;
        while state.next_chunk < total {
            let window = ((3.0 / pace) as usize).clamp(1, MAX_WINDOW);
            while pulls.len() < window && requested < total.min(state.next_chunk + state.window) {
                pulls.push(self.pull_chunk(id, requested, options));
                requested += 1;
            }
            if receipt.is_none() && written > state.next_chunk {
                file.flush().await?;
                let handle = file.try_clone().await?;
                receipt = Some(Box::pin(async move { self.confirm("ack", &handle, written, offer, options).await }));
            }
            tokio::select! {
                Some((index, result)) = pulls.next() => {
                    let reply = result?;
                    let update = ResumableOffer::parse(&reply.data)?;
                    offer.follow(&update)?;
                    if update.next_chunk > written || update.phase == "completed" {
                        return Err(Error::Integrity("another receiver is running this transfer".into()));
                    }
                    if let Some(chunk) = reply.chunk {
                        if reply.data["chunkIndex"].as_u64() != Some(index) || chunk.len() != chunk_len(size, index) {
                            return Err(Error::Protocol("wrong chunk".into()));
                        }
                        early.insert(index, chunk);
                        while let Some(chunk) = early.remove(&written) {
                            file.write_all(&chunk).await?;
                            written += 1;
                        }
                        pace = 0.8 * pace + 0.2 * patience.moved.elapsed().as_secs_f64();
                        patience.progress();
                        continue;
                    }
                    if update.lan.is_some() {
                        // The direct way continues after what is written here.
                        if let Some(receipt) = receipt.take() { state = receipt.await?; }
                        if written > state.next_chunk {
                            file.flush().await?;
                            self.confirm("ack", file, written, offer, options).await?;
                        }
                        return Ok(ResumableOffer { next_chunk: written, ..update });
                    }
                    (state.blocked, state.blocked_text) = (update.blocked, update.blocked_text);
                    patience.check(&state)?;
                    // Nothing arrived while the request was parked.
                    pulls.push(self.pull_chunk(id, index, options));
                }
                Some(result) = async { match receipt.as_mut() { Some(receipt) => Some(receipt.await), None => None } } => {
                    receipt = None;
                    state = result?;
                    progress(offset(size, state.next_chunk), size);
                }
                _ = time::sleep_until(patience.deadline(&state)) => return Err(patience.over(&state)),
            }
        }
        Ok(state)
    }

    /// Downloads directly from the cursor on, as often as it takes while the
    /// devices reach each other. Returns when the file is complete, when the
    /// sender ended its offer, or to continue over the relay.
    async fn receive_over_lan(&self, file: &mut File, offer: &ResumableOffer, mut state: ResumableOffer, options: &ResumableOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<ResumableOffer> {
        let id = &offer.transfer_id;
        while let Some(announcement) = state.lan.clone() {
            let before = state.next_chunk;
            let lan = LanOffer::parse(&announcement.0, id, &offer.sha256).ok().filter(|_| options.allow_lan_download);
            if let Some(lan) = &lan {
                state = self.download_directly(lan, file, offer, state, options, patience, progress).await?;
                if state.is_complete() { return Ok(state); }
                if state.next_chunk > before { continue; }
            }
            if lan.is_none() || state.blocked.is_none() {
                let payload = json!({"transferId":id,"lease":announcement.0["lease"]});
                state = self.v2_state("lan-fallback", payload, options).await?;
                offer.follow(&state)?;
                return Ok(state);
            }
            patience.check(&state)?;
            time::sleep(LAN_PAUSE).await;
            state = self.resumable_status(id, *options).await?;
            offer.follow(&state)?;
        }
        Ok(state)
    }

    /// One direct connection. An interruption is not an error: the returned
    /// state tells how far it came.
    #[allow(clippy::too_many_arguments)]
    async fn download_directly(&self, lan: &LanOffer, file: &mut File, offer: &ResumableOffer, mut state: ResumableOffer, options: &ResumableOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<ResumableOffer> {
        let size = offer.file_size;
        let start = offset(size, state.next_chunk);
        file.set_len(start).await?;
        file.seek(SeekFrom::Start(start)).await?;
        progress(start, size);
        let handle = file.try_clone().await?;
        let saved = AtomicU64::new(start);
        // Only whole chunks count, except at the end of the file.
        let cursor = || match saved.load(Ordering::Relaxed) {
            bytes if bytes == size => count(size),
            bytes => bytes / CHUNK_SIZE as u64,
        };
        let lease = state.lease().map(str::to_owned);
        let ended = {
            let confirm = async {
                loop {
                    time::sleep(LAN_RECEIPT_INTERVAL).await;
                    let cursor = cursor();
                    if cursor <= state.next_chunk { continue; }
                    match self.confirm("lan-ack", &handle, cursor, offer, options).await {
                        Ok(confirmed) => state = confirmed,
                        Err(error) => return error,
                    }
                    patience.progress();
                }
            };
            let mut report = |bytes| {
                saved.store(bytes, Ordering::Relaxed);
                progress(bytes, size);
            };
            tokio::select! {
                // First, because a fast download is always ready to continue.
                biased;
                ended = self.watch_lan(offer, lease, options) => ended,
                error = confirm => Err(error),
                result = lan.download(file, start, size, LAN_READ_TIMEOUT, &mut report) => match result {
                    // This device cannot write the file.
                    Err(error @ Error::Io(_)) => Err(error),
                    _ => Ok(()),
                },
            }
        };
        ended?;
        if cursor() > state.next_chunk {
            state = self.confirm("lan-ack", &handle, cursor(), offer, options).await?;
            patience.progress();
        }
        Ok(state)
    }

    /// Returns when the sender ended this direct offer, and fails when the
    /// transfer is over.
    async fn watch_lan(&self, offer: &ResumableOffer, lease: Option<String>, options: &ResumableOptions) -> Result<()> {
        let mut version = String::new();
        loop {
            let state = self.v2_changed(offer.transfer_id.clone(), version, MAX_WAIT, *options).await?;
            offer.follow(&state)?;
            if state.lease() != lease.as_deref() { return Ok(()); }
            version = state.version;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn one_run_at_a_time_changes_a_partial_file() {
        let short = Duration::from_millis(50);
        let first = lock_partial(Path::new("/a/one")).await;
        time::timeout(short, lock_partial(Path::new("/a/two"))).await.expect("another file is free");
        assert!(time::timeout(short, lock_partial(Path::new("/a/one"))).await.is_err());
        drop(first);
        time::timeout(short, lock_partial(Path::new("/a/one"))).await.expect("the file is free again");
    }

    #[test]
    fn chunk_bounds_and_uuid_validation() {
        assert!(validate_id("../../../file").is_err());
        assert!(validate_id(&Uuid::new_v4().to_string()).is_ok());
        let size = (CHUNK_SIZE + 3) as u64;
        assert_eq!(count(size), 2);
        assert_eq!(chunk_len(size, 1), 3);
        assert_eq!(offset(size, 2), size);
    }

    #[test]
    fn a_file_needs_enough_space() {
        let folder = std::env::temp_dir();
        assert!(check_space(&folder, 1).is_ok());
        assert_eq!(check_space(&folder, u64::MAX).unwrap_err().reason(), Some("no_space"));
    }

    #[test]
    fn partial_file_stays_next_to_the_destination() {
        assert!(partial_path("id", Path::new("file")).is_err());
        assert!(partial_path("id", Path::new("/")).is_err());
        assert_eq!(partial_path("id", Path::new("/a/file")).unwrap(), Path::new("/a/.sendcopy-v2-id.partial"));
    }

    #[tokio::test]
    async fn publishing_never_replaces_another_file() {
        let root = tempfile::tempdir().unwrap();
        let (partial, destination) = (root.path().join("partial"), root.path().join("file"));
        fs::write(&partial, b"new").await.unwrap();
        fs::write(&destination, b"old").await.unwrap();
        assert!(publish(&partial, &destination, false).await.is_err());
        assert_eq!(fs::read(&destination).await.unwrap(), b"old");
        assert_eq!(fs::read(&partial).await.unwrap(), b"new");
        fs::remove_file(&destination).await.unwrap();
        publish(&partial, &destination, false).await.unwrap();
        assert_eq!(fs::read(&destination).await.unwrap(), b"new");
        assert!(!partial.exists());
    }

    #[tokio::test]
    async fn cancellation_wakes_a_waiting_transfer() {
        let control = TransferControl::default();
        let other = control.clone();
        let waiting = tokio::spawn(async move { other.cancelled().await });
        control.cancel();
        waiting.await.unwrap();
        assert!(control.is_cancelled());
    }
}
