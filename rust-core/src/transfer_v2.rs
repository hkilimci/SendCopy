//! Files over the relay and directly: a windowed transfer with a durable
//! receiver cursor, a direct path that shares this cursor, and idempotent
//! commands. The relay carries encrypted chunks and sealed offers. It parks
//! status and pull requests, so nothing here polls it.
use crate::e2e::{codec::{array, decode, encode, text, Hash}, files::{Content, FileResult, LanOffer, Offer}, keys::DeviceKey, seal::Body, trust::{Arrival, Way}};
use crate::lan::{self, LanPreference, LanServer};
use crate::transport::Reply;
use crate::{b64, bytes_of, lock, needs_reconnect, Client, Error, Result, CHUNK_SIZE, MAX_FILE_SIZE};
use bytes::Bytes;
use futures_util::{future::BoxFuture, stream::FuturesUnordered, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{collections::{BTreeMap, HashMap}, path::{Path, PathBuf}, sync::{atomic::{AtomicU64, Ordering}, Arc, Mutex, PoisonError, Weak}, time::{Duration, SystemTime}};
use tokio::{
    fs::{self, File, OpenOptions},
    io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt, SeekFrom},
    sync::{watch, OwnedMutexGuard},
    time::{self, Instant},
};
use uuid::Uuid;
use zeroize::Zeroizing;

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
/// How long a file waits while the group cannot be used. Then it stops, and the user can go on with it later.
const STOPPED_PATIENCE: Duration = Duration::from_secs(5);
/// The slowest expected speed at which a receiver checks a complete file.
const VERIFY_RATE: u64 = 20 * 1024 * 1024;
/// A host that cancelled does not wait longer than this for the relay.
const CANCEL_TIMEOUT: Duration = Duration::from_secs(15);
/// Opened offers that the core remembers. The relay lists 16 at once.
const MOST_OPENED: usize = 200;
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
    options: &'a TransferOptions,
    control: &'a TransferControl,
}
impl<'a> Patience<'a> {
    fn new(options: &'a TransferOptions, control: &'a TransferControl) -> Self {
        Self { moved: Instant::now(), options, control }
    }

    fn progress(&mut self) {
        self.moved = Instant::now();
        self.control.set_waiting(None);
    }

    fn deadline(&self, state: &TransferState) -> Instant {
        self.moved + if state.blocked.is_some() { self.options.direct_timeout }
            // The receiver reads the whole file again before it confirms.
            else if state.is_complete() { self.options.inactivity_timeout + Duration::from_secs(state.file_size / VERIFY_RATE) }
            else { self.options.inactivity_timeout }
    }

    /// Fails once nothing has moved for too long. Until then it shows what
    /// the transfer waits for.
    fn check(&self, state: &TransferState) -> Result<()> {
        if Instant::now() >= self.deadline(state) { return Err(self.over(state)); }
        if self.moved.elapsed() > LAN_PAUSE { self.control.set_waiting(state.blocked_text.clone()); }
        Ok(())
    }

    fn over(&self, state: &TransferState) -> Error {
        match (&state.blocked, &state.blocked_text) {
            (Some(reason), Some(text)) => Error::rejected(reason, format!("{text} Retry on both devices continues where it stopped.")),
            _ => Error::DeliveryUnknown(state.transfer_id.clone()),
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct TransferOptions {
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
    /// An agent may send only to a member, even if the user also saved the device.
    pub group_only: bool,
}
impl Default for TransferOptions {
    fn default() -> Self {
        Self {
            approval_timeout: Duration::from_secs(115),
            inactivity_timeout: Duration::from_secs(90),
            direct_timeout: Duration::from_secs(600),
            reconnect_timeout: Duration::from_secs(60),
            lan_preference: LanPreference::Auto,
            allow_lan_download: true,
            spare_space: 0,
            group_only: false,
        }
    }
}

/// A direct offer that only the receiver can read.
#[derive(Clone, Debug, Deserialize)]
struct Announcement { lease: String, sealed: String }

/// How the relay sees a transfer. It knows neither the name nor the content.
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TransferState {
    pub transfer_id: String,
    pub phase: String,
    pub sender_device_id: String,
    pub receiver_device_id: String,
    pub file_size: u64,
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
    /// Why the relay does not carry this file, as a code and as a sentence for
    /// people. It then waits for a direct connection.
    #[serde(default)]
    pub blocked: Option<String>,
    #[serde(default)]
    pub blocked_text: Option<String>,
    /// The receiver has a new key and cannot open the offer.
    #[serde(default, skip_serializing)]
    stale: bool,
    /// The signed word of the receiver, only for the sender.
    #[serde(default, skip_serializing)]
    receipt: Option<String>,
    #[serde(default, skip_serializing)]
    lan: Option<Announcement>,
    #[serde(default, skip_serializing)]
    epoch: String,
    #[serde(default, skip_serializing)]
    version: String,
}

impl TransferState {
    fn parse(value: &Value) -> Result<Self> {
        let state = Self::deserialize(value).map_err(|_| Error::Protocol("invalid transfer snapshot".into()))?;
        validate_id(&state.transfer_id)?;
        if state.file_size == 0 || state.file_size > MAX_FILE_SIZE || state.next_chunk > count(state.file_size)
            || !matches!(state.phase.as_str(), "offered" | "accepted" | "completed" | "cancelled" | "rejected" | "expired")
            || way_of(&state.route).is_none()
            || !matches!(state.transport.as_str(), "relay" | "lan")
        {
            return Err(Error::Protocol("invalid transfer state".into()));
        }
        Ok(state)
    }

    /// Whether the receiver has every byte of the file.
    fn is_complete(&self) -> bool { self.next_chunk == count(self.file_size) }

    fn lease(&self) -> Option<&str> { Some(&self.lan.as_ref()?.lease) }

    fn transport(&self) -> TransferTransport {
        if self.transport == "lan" { TransferTransport::Lan } else { TransferTransport::Relay }
    }
}

/// The relay calls the way through the group "paired".
fn way_name(way: Way) -> &'static str { match way { Way::Group => "paired", Way::Known => "known", Way::OneTime => "one-time" } }

fn way_of(name: &str) -> Option<Way> { [Way::Group, Way::Known, Way::OneTime].into_iter().find(|way| way_name(*way) == name) }

/// Everything that a device needs to go on with a transfer after a restart. It
/// holds the key of the file, so it is only in the encrypted storage.
#[derive(Clone)]
struct Ticket {
    is_sender: bool,
    way: Way,
    peer: DeviceKey,
    /// See [`crate::e2e::trust::Trust::standing`].
    standing: Hash,
    /// The one-time code, for the relay.
    code: String,
    offer: Offer,
}

impl Ticket {
    fn name(id: &str) -> Result<String> { validate_id(id).map(|()| format!("transfer-{id}")) }

    fn encode(&self) -> Zeroizing<Vec<u8>> {
        let side: &[u8] = if self.is_sender { b"sender" } else { b"receiver" };
        Zeroizing::new(encode("ticket", &[side, way_name(self.way).as_bytes(), self.peer.bytes(), &self.standing, self.code.as_bytes(), &self.offer.body()]))
    }

    fn decode(bytes: &[u8]) -> Result<Self> {
        let [side, way, peer, standing, code, body] = decode("ticket", bytes)?;
        Ok(Self {
            is_sender: side == b"sender", way: way_of(text(way)?).ok_or_else(|| Error::Protocol("unknown route".into()))?,
            peer: DeviceKey::parse(peer)?, standing: array(standing)?, code: text(code)?.into(), offer: Offer::open(body)?,
        })
    }

    fn id(&self) -> &str { &self.offer.transfer }

    /// Checks that `next` is this transfer and still running. The relay cannot
    /// give it another size, another way or other devices.
    fn follow(&self, me: &DeviceKey, next: &TransferState) -> Result<()> {
        let (sender, receiver) = if self.is_sender { (me, &self.peer) } else { (&self.peer, me) };
        if self.id() != next.transfer_id || self.offer.size != next.file_size || way_name(self.way) != next.route
            || sender.device_id() != next.sender_device_id || receiver.device_id() != next.receiver_device_id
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

    fn received(&self, path: &Path, confirmation: Confirmation, transport: TransferTransport) -> ReceivedFile {
        ReceivedFile {
            transfer_id: self.id().into(), path: path.into(), file_name: self.offer.name.clone(), file_size: self.offer.size,
            sha256: hex(&self.offer.sha256), confirmation, transport,
        }
    }
}

/// Offers that this device has opened. The first body of a transfer counts, so
/// nobody can change it between the question to the user and the answer.
#[derive(Default)]
pub(crate) struct Offers(HashMap<String, Ticket>);

/// A file that another device wants to send. Everything in it comes from the
/// sender and is verified; the relay sees none of it.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IncomingFile {
    pub transfer_id: String,
    pub sender_device_id: String,
    pub sender_device_name: Option<String>,
    /// A name for people. The host must not use it as a path.
    pub file_name: String,
    pub media_type: String,
    /// `file` or `clipboard`.
    pub content: &'static str,
    pub file_size: u64,
    pub route: &'static str,
    /// False if the user already allowed this sender: a device of the group, or a saved one with the rule `allow`.
    pub needs_approval: bool,
    /// Unix milliseconds.
    pub expires_at: i64,
}

/// A file to send. The host keeps the ID and repeats the call with the same
/// values after an interruption.
#[derive(Clone, Copy, Debug)]
pub struct FileToSend<'a> {
    pub transfer_id: &'a str,
    pub device_id: &'a str,
    pub path: &'a Path,
    pub name: &'a str,
    pub media_type: &'a str,
    pub content: Content,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TransferTransport { Relay, Lan }

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SentFile {
    pub transfer_id: String,
    pub file_size: u64,
    pub sha256: String,
    pub transport: TransferTransport,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Confirmation {
    Confirmed,
    /// The sender does not know yet. Repeat the call later.
    SavedUnconfirmed,
    /// The relay has closed the transfer, so nobody can confirm it any more.
    SavedClosed,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReceivedFile {
    pub transfer_id: String,
    pub path: PathBuf,
    pub file_name: String,
    pub file_size: u64,
    pub sha256: String,
    pub confirmation: Confirmation,
    pub transport: TransferTransport,
}

fn hex(hash: &Hash) -> String { hash.iter().map(|byte| format!("{byte:02x}")).collect() }

fn validate_id(id: &str) -> Result<()> {
    if Uuid::parse_str(id).is_ok_and(|uuid| uuid.to_string() == id) { Ok(()) }
    else { Err(Error::Invalid("canonical UUID transferId required".into())) }
}
fn count(size: u64) -> u64 { size.div_ceil(CHUNK_SIZE as u64) }
fn offset(size: u64, index: u64) -> u64 { size.min(index.saturating_mul(CHUNK_SIZE as u64)) }
fn chunk_len(size: u64, index: u64) -> usize { (offset(size, index + 1) - offset(size, index)) as usize }
fn hex_id(lease: &[u8; 16]) -> String { lease.iter().map(|byte| format!("{byte:02x}")).collect() }
fn cancelled() -> Error { Error::rejected("cancelled", "Transfer cancelled.") }
/// The transfer can never continue, so its partial file is useless.
fn is_over(error: &Error) -> bool {
    matches!(error.reason(), Some("cancelled" | "peer_cancelled" | "declined" | "expired" | "unavailable" | "not_accepted" | "removed"))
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

async fn file_hash(file: &mut File, size: u64) -> Result<Hash> {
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
    Ok(hash.finalize().into())
}

/// Hashes a file that this device sends. Repeating a transfer after an
/// interruption does not read an unchanged file again.
async fn source_hash(path: &Path, file: &mut File, size: u64) -> Result<Hash> {
    type Known = BTreeMap<PathBuf, (u64, SystemTime, Hash)>;
    static KNOWN: Mutex<Known> = Mutex::new(BTreeMap::new());
    let known = || KNOWN.lock().unwrap_or_else(PoisonError::into_inner);
    let modified = file.metadata().await?.modified()?;
    if let Some((_, _, hash)) = known().get(path).filter(|known| known.0 == size && known.1 == modified) { return Ok(*hash); }
    let hash = file_hash(file, size).await?;
    if size >= lan::LAN_THRESHOLD && file.metadata().await?.modified()? == modified {
        let mut known = known();
        if known.len() >= 64 { known.pop_first(); }
        known.insert(path.into(), (size, modified, hash));
    }
    Ok(hash)
}

fn group_stopped() -> Error { Error::rejected("group_stopped", "The devices do not agree on the members of the group. Retry when that is solved.") }

/// Refuses a file that does not fit on the disk before any byte is sent.
fn check_space(folder: &Path, needed: u64) -> Result<()> {
    let Some(free) = crate::disk::free_space(folder).filter(|free| *free < needed) else { return Ok(()) };
    let gb = |bytes: u64| bytes as f64 / (1u64 << 30) as f64;
    Err(Error::rejected("no_space", format!("Not enough free space: {:.1} GB is needed and {:.1} GB is free.", gb(needed), gb(free))))
}

/// Whether the destination holds the complete file of this offer.
async fn is_saved(offer: &Offer, destination: &Path) -> bool {
    if !fs::symlink_metadata(destination).await.is_ok_and(|found| found.is_file()) { return false; }
    let Ok(mut file) = File::open(destination).await else { return false };
    file_hash(&mut file, offer.size).await.is_ok_and(|hash| hash == offer.sha256)
}

async fn read_chunk(file: &Arc<std::fs::File>, size: u64, index: u64) -> Result<Vec<u8>> {
    crate::disk::read_at(file, offset(size, index), chunk_len(size, index)).await.map_err(|error| match error.kind() {
        std::io::ErrorKind::UnexpectedEof => Error::Integrity("source file changed during the transfer".into()),
        _ => error.into(),
    })
}

/// Moves the verified partial to its final name without replacing any other
/// file. Creating the name first reserves it, which also works on volumes
/// without hard links such as exFAT.
async fn publish(partial: &Path, destination: &Path) -> Result<()> {
    OpenOptions::new().write(true).create_new(true).open(destination).await?;
    if let Err(error) = fs::rename(partial, destination).await {
        let _ = fs::remove_file(destination).await;
        return Err(error.into());
    }
    Ok(())
}

/// Only the signature of the receiver says that it has the file.
fn check_receipt(ticket: &Ticket, state: &TransferState) -> Result<FileResult> {
    let receipt = state.receipt.as_ref().ok_or_else(|| Error::DeliveryUnknown(ticket.id().into()))?;
    ticket.offer.check_receipt(&ticket.peer, &bytes_of(&json!({"receipt": receipt}), "receipt")?)
}

impl Client {
    /// Runs a transfer command until it has an answer. Every V2 command is
    /// idempotent, so repeating it after a lost answer is safe.
    async fn v2_request(&self, op: &str, payload: Value, chunk: Option<Bytes>, timeout: Duration, options: &TransferOptions) -> Result<Reply> {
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

    async fn v2_state(&self, op: &str, payload: Value, options: &TransferOptions) -> Result<TransferState> {
        let id = payload["transferId"].clone();
        let state = TransferState::parse(&self.v2_request(op, payload, None, REPLY_TIMEOUT, options).await?.data)?;
        if id != state.transfer_id.as_str() { return Err(Error::Protocol("wrong transfer ID".into())); }
        Ok(state)
    }

    /// Returns as soon as the transfer differs from `version`, or its current
    /// state after `wait`.
    async fn v2_changed(&self, id: String, version: String, wait: Duration, options: TransferOptions) -> Result<TransferState> {
        let wait = wait.min(MAX_WAIT);
        let payload = json!({"transferId":id,"version":version,"waitMs":wait.as_millis() as u64});
        TransferState::parse(&self.v2_request("status", payload, None, wait + REPLY_TIMEOUT, &options).await?.data)
    }

    pub async fn transfer_status(&self, id: &str, options: TransferOptions) -> Result<TransferState> {
        validate_id(id)?;
        self.v2_state("status", json!({"transferId":id}), &options).await
    }

    fn follow_state(&self, ticket: &Ticket, next: &TransferState) -> Result<()> { let me = self.trust().key(); ticket.follow(&me, next) }

    // ---- Tickets

    async fn ticket(&self, id: &str) -> Result<Option<Ticket>> {
        self.0.store.read(&Ticket::name(id)?)?.map(|bytes| Ticket::decode(&bytes)).transpose()
    }

    async fn keep_ticket(&self, ticket: &Ticket) -> Result<()> { self.write(&Ticket::name(ticket.id())?, ticket.encode()).await }

    /// The key of the file is deleted with it.
    async fn drop_ticket(&self, id: &str) -> Result<()> {
        self.0.offers.lock().await.0.remove(id);
        self.0.store.remove(&Ticket::name(id)?)
    }

    /// Nothing starts while nobody knows who is in the group. After a new
    /// connection it takes a moment until this device has read that.
    async fn usable(&self, ticket: &Ticket) -> Result<()> {
        let mut changes = self.0.trusted.subscribe();
        let until = Instant::now() + STOPPED_PATIENCE;
        while ticket.way == Way::Group && self.trust().is_stopped() {
            // Without a group the transfer is over, which is a matter for `removed`.
            if self.trust().group().is_none() { return Ok(()); }
            if time::timeout_at(until, changes.changed()).await.is_err() { return Err(group_stopped()); }
        }
        Ok(())
    }

    /// Ends when the two devices may no longer exchange this file: one was
    /// removed from the group, or the receiver has deleted the sender. Also
    /// when nobody knows who is in the group; then the file can go on later.
    async fn removed(&self, ticket: &Ticket) -> Error {
        let mut changes = self.0.trusted.subscribe();
        let mut stopped: Option<Instant> = None;
        loop {
            if self.trust().standing(&ticket.peer, ticket.way, ticket.is_sender) != Some(ticket.standing) {
                return Error::rejected("removed", "The transfer ended because the devices are no longer connected to each other.");
            }
            // Reading the log again takes a moment and mostly ends it.
            stopped = (ticket.way == Way::Group && self.trust().is_stopped()).then(|| stopped.unwrap_or_else(Instant::now));
            // The sender lives in the client, so it is still there.
            tokio::select! {
                _ = changes.changed() => {}
                _ = async { match stopped { Some(since) => time::sleep_until(since + STOPPED_PATIENCE).await, None => std::future::pending().await } } => return group_stopped(),
            }
        }
    }

    // ---- Offers

    /// Every offer that waits for this device's answer, oldest first. The host
    /// calls it after connecting and after each `offers-changed` or
    /// `core-resync` event, and replaces its list with the result.
    pub async fn pending_offers(&self, options: TransferOptions) -> Result<Vec<IncomingFile>> {
        let reply = self.v2_request("list", json!({}), None, REPLY_TIMEOUT, &options).await?.data;
        let me = self.trust().key();
        let mut offers = self.0.offers.lock().await;
        let mut files = Vec::new();
        let listed = reply["offers"].as_array().ok_or_else(|| Error::Protocol("missing offers".into()))?;
        // An offer that vanishes for a moment comes back as it was, so its sender cannot change it in between.
        if offers.0.len() > MOST_OPENED { offers.0.retain(|id, _| listed.iter().any(|offer| offer["transferId"] == id.as_str())); }
        for value in listed {
            let Ok(state) = TransferState::parse(value) else { continue };
            let id = &state.transfer_id;
            // A file that has arrived already. Somebody shows its offer again.
            if self.trust().is_finished(id) { continue; }
            if !offers.0.contains_key(id) {
                // Not for this device, or from somebody who may not send. The user hears nothing of it.
                let Ok(Some(ticket)) = self.open_offer(value, &state).await else { continue };
                offers.0.insert(id.clone(), ticket);
            }
            let ticket = &offers.0[id];
            if ticket.follow(&me, &state).is_err() || state.phase != "offered" { continue; }
            let trust = self.trust();
            if trust.standing(&ticket.peer, ticket.way, ticket.is_sender) != Some(ticket.standing) { continue; }
            files.push(IncomingFile {
                transfer_id: id.clone(), sender_device_id: state.sender_device_id.clone(), sender_device_name: trust.name(&ticket.peer).map(str::to_owned),
                file_name: ticket.offer.name.clone(), media_type: ticket.offer.media_type.clone(), content: ticket.offer.content.name(),
                file_size: ticket.offer.size, route: way_name(ticket.way), needs_approval: trust.asks(&ticket.peer, ticket.way), expires_at: state.expires_at,
            });
        }
        Ok(files)
    }

    /// Opens a sealed offer. The core decides whether its sender may send.
    async fn open_offer(&self, value: &Value, state: &TransferState) -> Result<Option<Ticket>> {
        // An earlier start of the app has opened this offer, and the user agreed.
        if let Some(ticket) = self.ticket(&state.transfer_id).await?.filter(|ticket| !ticket.is_sender) { return Ok(Some(ticket)); }
        let _ = bytes_of(value, "card").and_then(|card| self.trust().learn_card(&card));
        let Arrival::New(message) = self.open_message(&self.session(), &bytes_of(value, "sealed")?).await? else { return Ok(None) };
        let Body::Offer(body) = message.body else { return Ok(None) };
        let (offer, way) = (Offer::open(&body)?, message.way);
        // The way decides whether the user is asked, so only the one that the sender has signed counts.
        if offer.transfer != state.transfer_id || way_name(way) != state.route { return Ok(None); }
        let standing = self.trust().standing(&message.sender, way, false);
        Ok(standing.map(|standing| Ticket { is_sender: false, way, peer: message.sender, standing, code: String::new(), offer }))
    }

    /// Waits for one offer. For hosts without an event loop.
    pub async fn next_offer(&self, wait: Duration, options: TransferOptions) -> Result<IncomingFile> {
        let deadline = Instant::now() + wait;
        let search = async {
            loop {
                let changed = self.0.offers_changed.notified();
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

    pub async fn reject_transfer(&self, id: &str, options: TransferOptions) -> Result<()> {
        validate_id(id)?;
        self.v2_state("reject", json!({"transferId":id}), &options).await?;
        self.trust().end_one_time(id);
        self.drop_ticket(id).await
    }

    /// Ends the transfer for both devices.
    pub async fn cancel_transfer(&self, id: &str, options: TransferOptions) -> Result<()> {
        validate_id(id)?;
        self.v2_state("cancel", json!({"transferId":id}), &options).await?;
        self.drop_ticket(id).await
    }

    /// Gives up an interrupted transfer: ends it for both devices and deletes
    /// the partial file. `destination` is the one given to `receive_file`; a
    /// sender passes `None`.
    pub async fn discard_transfer(&self, id: &str, destination: Option<&Path>, options: TransferOptions) -> Result<()> {
        if let Some(destination) = destination { remove_partial(id, destination).await?; }
        // Otherwise the next code would wait for a file that never comes.
        if self.ticket(id).await?.is_none() { self.trust().end_unused_one_time(); }
        self.trust().end_one_time(id);
        match self.cancel_transfer(id, options).await {
            // Nothing is left to cancel.
            Err(error) if matches!(error.reason(), Some("unavailable" | "state")) => self.drop_ticket(id).await,
            result => result,
        }
    }

    /// The host cancelled. Returns the state only if the transfer had already
    /// completed.
    async fn stop(&self, id: &str, options: TransferOptions) -> Result<TransferState> {
        let options = TransferOptions { reconnect_timeout: CANCEL_TIMEOUT, inactivity_timeout: CANCEL_TIMEOUT, ..options };
        match self.cancel_transfer(id, options).await {
            Ok(()) => Err(cancelled()),
            Err(error) if error.reason() == Some("unavailable") => Err(cancelled()),
            Err(error) if error.reason() == Some("state") => self.transfer_status(id, options).await,
            Err(_) => Err(Error::DeliveryUnknown(id.into())),
        }
    }

    // ---- Sending

    /// Sends a file to a device of the group, to a saved device, or to the
    /// other side of a one-time code. After an interruption repeat the call with
    /// the same ID, file and device. A lost answer is never a reason for a new ID.
    pub async fn send_file(&self, file: FileToSend<'_>, options: TransferOptions, control: &TransferControl, mut progress: impl FnMut(u64, u64)) -> Result<SentFile> {
        let id = file.transfer_id;
        validate_id(id)?;
        let mut source = File::open(file.path).await?;
        let meta = source.metadata().await?;
        let size = meta.len();
        if !meta.is_file() || size == 0 || size > MAX_FILE_SIZE { return Err(Error::Invalid("unsupported source size or type".into())); }
        // An earlier run may have offered it already.
        let earlier = self.ticket(id).await?.filter(|ticket| ticket.is_sender);
        if earlier.is_none() {
            // The code is for this file from now on. Reading a large one takes time.
            let mut trust = self.trust();
            if let Some(peer) = trust.find(file.device_id) { let _ = trust.way_for_file(&peer, id); }
        }
        let sha = tokio::select! {
            biased;
            _ = control.cancelled() => return match earlier {
                None => { self.trust().end_one_time(id); Err(cancelled()) }
                Some(ticket) => { let result = self.stop(id, options).await; self.conclude(&ticket, result, &options).await }
            },
            result = source_hash(file.path, &mut source, size) => result?,
        };
        // From here on only this file counts, also if another one gets its name.
        let source = Arc::new(source.into_std().await);
        // The app ended before it heard of the receipt.
        if self.trust().is_finished(id) {
            // The relay deletes the only proof after the next step, so the end has to be on the disk.
            self.save().await?;
            if self.0.store.read(&Ticket::name(id)?).is_ok_and(|ticket| ticket.is_some()) {
                self.confirm_receipt(id, &options).await;
                self.drop_ticket(id).await?;
            }
            return Ok(SentFile { transfer_id: id.into(), file_size: size, sha256: hex(&sha), transport: TransferTransport::Relay });
        }
        let ticket = match self.ticket_to_send(&file, size, sha, options.group_only).await {
            // Another file now. This ID is of no more use, and the other device must not wait for it.
            Err(error @ Error::Integrity(_)) => return match (self.stop(id, options).await, earlier) {
                // It had arrived before the file changed.
                (Ok(state), Some(ticket)) => self.conclude(&ticket, Ok(state), &options).await,
                (Err(stopped), _) if is_over(&stopped) => { self.drop_ticket(id).await?; Err(error) }
                _ => Err(error),
            },
            ticket => ticket?,
        };
        self.usable(&ticket).await?;
        let result = tokio::select! {
            biased;
            _ = control.cancelled() => self.stop(id, options).await,
            error = self.removed(&ticket) => {
                if is_over(&error) { let _ = self.stop(id, options).await; }
                Err(error)
            }
            result = self.send(&source, &ticket, &options, control, &mut progress) => match result {
                // The receiver may have ended it because the file is damaged. Its receipt says so.
                Err(error) if error.reason() == Some("peer_cancelled") => match self.transfer_status(id, options).await {
                    Ok(state) if state.receipt.is_some() => Ok(state),
                    _ => Err(error),
                },
                result => result,
            },
        };
        self.conclude(&ticket, result, &options).await
    }

    /// Takes the end of a transfer of this device, and forgets it if nothing can follow.
    async fn conclude(&self, ticket: &Ticket, result: Result<TransferState>, options: &TransferOptions) -> Result<SentFile> {
        let id = ticket.id();
        let result = result.and_then(|state| check_receipt(ticket, &state).map(|result| (state, result)));
        match result {
            Ok((_, FileResult::Failed)) => {
                self.confirm_receipt(id, options).await;
                self.end_one_time_with(ticket);
                self.drop_ticket(id).await?;
                Err(Error::Integrity("the other device received a damaged file".into()))
            }
            Ok((state, FileResult::Received)) => {
                self.trust().finish(id);
                self.save().await?;
                // Only now, because the relay deletes the only proof.
                self.confirm_receipt(id, options).await;
                self.drop_ticket(id).await?;
                Ok(SentFile { transfer_id: id.into(), file_size: ticket.offer.size, sha256: hex(&ticket.offer.sha256), transport: state.transport() })
            }
            Err(error) => {
                if is_over(&error) || matches!(error, Error::Integrity(_)) {
                    self.end_one_time_with(ticket);
                    self.drop_ticket(id).await?;
                }
                Err(error)
            }
        }
    }

    /// The ticket of an earlier run, or a new one. It is on the disk before the
    /// other device hears of the file.
    async fn ticket_to_send(&self, file: &FileToSend<'_>, size: u64, sha: Hash, group_only: bool) -> Result<Ticket> {
        let peer = self.trust().find(file.device_id);
        let outside_group = || Error::rejected("unknown_device", "This device is not in the group.");
        if let Some(ticket) = self.ticket(file.transfer_id).await? {
            if group_only && ticket.way != Way::Group { return Err(outside_group()); }
            let is_same = ticket.is_sender && ticket.peer.device_id() == file.device_id && ticket.offer.size == size && ticket.offer.sha256 == sha;
            return if is_same { Ok(ticket) } else { Err(Error::Integrity("the file is no longer the one that was offered".into())) };
        }
        let peer = peer.ok_or_else(|| Error::rejected("unknown_device", "This device does not know the other one."))?;
        let ticket = {
            let mut trust = self.trust();
            if group_only && trust.way_to(&peer)? != Way::Group { return Err(outside_group()); }
            let way = trust.way_for_file(&peer, file.transfer_id)?;
            let standing = trust.standing(&peer, way, true).ok_or_else(|| Error::rejected("not_authorized", "This device cannot send files to the other one."))?;
            let code = if way == Way::OneTime { lock(&self.0.one_time_code).clone().unwrap_or_default() } else { String::new() };
            Ticket { is_sender: true, way, peer, standing, code, offer: Offer::with_id(file.transfer_id, file.name, file.media_type, file.content, size, sha)? }
        };
        self.keep_ticket(&ticket).await?;
        Ok(ticket)
    }

    /// Seals the offer for the key that the receiver has now.
    async fn offer(&self, ticket: &Ticket, options: &TransferOptions) -> Result<TransferState> {
        for is_last in [false, true] {
            let message = self.trust().seal_on(&ticket.peer, ticket.way, &Body::Offer(ticket.offer.body()))?;
            let payload = json!({
                "transferId": ticket.id(), "targetDeviceId": ticket.peer.device_id(), "route": way_name(ticket.way), "oneTimeCode": ticket.code,
                "fileSize": ticket.offer.size, "session": b64(message.session), "sealed": b64(&message.bytes),
            });
            match self.v2_state("offer", payload, options).await {
                Err(error) if error.reason() == Some("stale_session") && !is_last => self.read_peers(&self.session()).await?,
                result => return result,
            }
        }
        unreachable!("the last attempt returns")
    }

    /// The relay deletes the receipt. If this gets lost, it deletes it later.
    async fn confirm_receipt(&self, id: &str, options: &TransferOptions) { let _ = self.v2_state("receipt-ack", json!({"transferId": id}), options).await; }

    /// The one-time relationship ends with its only transfer.
    fn end_one_time_with(&self, ticket: &Ticket) {
        if ticket.way != Way::OneTime { return; }
        self.trust().end_one_time(ticket.id());
        self.changed();
    }

    async fn send(&self, file: &Arc<std::fs::File>, offer: &Ticket, options: &TransferOptions, control: &TransferControl, progress: &mut impl FnMut(u64, u64)) -> Result<TransferState> {
        let id = offer.id();
        // An earlier run may have come further than the offer. Then no key of the receiver is needed.
        let mut state = match self.transfer_status(id, *options).await {
            Err(error) if error.reason() == Some("unavailable") => self.offer(offer, options).await?,
            state => state?,
        };
        if state.phase == "cancelled" && state.receipt.is_some() { return Ok(state); }
        self.follow_state(offer, &state)?;
        let approval = Instant::now() + options.approval_timeout;
        while state.phase == "offered" {
            let left = approval.saturating_duration_since(Instant::now());
            if left.is_zero() {
                // Withdraw the offer, or the receiver could accept it later.
                self.v2_state("cancel", json!({"transferId":id}), options).await?;
                return Err(Error::rejected("not_accepted", "The other device did not answer in time."));
            }
            state = if state.stale {
                // The receiver has started again and lost the key of the offer.
                self.read_peers(&self.session()).await?;
                self.offer(offer, options).await?
            } else { self.v2_changed(id.into(), state.version, left, *options).await? };
            self.follow_state(offer, &state)?;
        }
        // Both devices have the file in their lists now.
        self.end_one_time_with(offer);
        let mut patience = Patience::new(options, control);
        while state.phase == "accepted" && !state.is_complete() {
            let before = state.next_chunk;
            state = self.send_over_lan(file, offer, state, options, &mut patience, progress).await?;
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
            state = self.transfer_status(id, *options).await?;
            self.follow_state(offer, &state)?;
            patience.check(&state)?;
            time::sleep(LAN_PAUSE).await;
        }
        self.follow_state(offer, &state)?;
        self.send_over_relay(file, offer, state, options, &mut patience, progress).await
    }

    /// Offers a direct download from the receiver's cursor on, and waits until
    /// the file is complete or the attempt ends. If the relay does not carry
    /// the file, the offer stands until the devices reach each other.
    async fn send_over_lan(&self, file: &Arc<std::fs::File>, offer: &Ticket, mut state: TransferState, options: &TransferOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<TransferState> {
        let (id, size) = (offer.id(), offer.offer.size);
        let blocked = state.blocked.is_some();
        let addresses = lan::select_binds(options.lan_preference, size, blocked);
        if addresses.is_empty() { return Ok(state); }
        let Ok(server) = LanServer::start(&addresses, file, &offer.offer).await else { return Ok(state) };
        let announcement = server.offer();
        let payload = json!({"transferId":id, "lease":hex_id(&announcement.lease), "sealed":b64(offer.offer.seal_lan(announcement)?)});
        state = match self.v2_state("lan-start", payload, options).await {
            Ok(state) => state,
            Err(Error::Rejected { .. }) => return self.transfer_status(id, *options).await,
            Err(error) => return Err(error),
        };
        progress(offset(size, state.next_chunk), size);
        while state.lan_active {
            self.follow_state(offer, &state)?;
            patience.check(&state)?;
            let cursor = state.next_chunk;
            state = self.v2_changed(id.to_owned(), state.version, LAN_PAUSE, *options).await?;
            if state.next_chunk > cursor {
                patience.progress();
                progress(offset(size, state.next_chunk), size);
            } else if lan::select_binds(options.lan_preference, size, blocked) != addresses {
                // This device is in another network now.
                break;
            }
        }
        self.follow_state(offer, &state)?;
        Ok(state)
    }

    async fn put_chunk(&self, id: &str, index: u64, chunk: Bytes, options: &TransferOptions) -> (Instant, Result<Reply>) {
        let started = Instant::now();
        (started, self.v2_request("put", json!({"transferId":id,"chunkIndex":index}), Some(chunk), CHUNK_TIMEOUT, options).await)
    }

    /// Keeps a window of chunks staged at the relay until the receiver has all
    /// of them and confirmed the file.
    async fn send_over_relay(&self, file: &Arc<std::fs::File>, offer: &Ticket, mut state: TransferState, options: &TransferOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<TransferState> {
        let (id, size) = (offer.id(), offer.offer.size);
        let total = count(size);
        let mut next = state.next_chunk;
        // Starts small and grows with short answer times: a slow uplink must
        // not queue so much that heartbeats and cancellation get stuck.
        let mut window = 2;
        let mut puts = FuturesUnordered::new();
        let chunks = offer.offer.chunks();
        let mut change = Box::pin(self.v2_changed(id.to_owned(), state.version.clone(), MAX_WAIT, *options));
        patience.progress();
        progress(offset(size, state.next_chunk), size);
        while state.phase != "completed" {
            while puts.len() < window && next < total.min(state.next_chunk + state.window) {
                let chunk = chunks.seal(next, &read_chunk(file, size, next).await?)?.into();
                puts.push(self.put_chunk(id, next, chunk, options));
                next += 1;
            }
            let update = tokio::select! {
                Some((started, result)) = puts.next() => {
                    let update = TransferState::parse(&result?.data)?;
                    let latency = started.elapsed();
                    if latency < Duration::from_millis(1500) { window = (window + 1).min(MAX_WINDOW); }
                    if latency > Duration::from_secs(3) { window = (window - 1).max(1); }
                    update
                }
                result = &mut change => {
                    let update = result?;
                    change = Box::pin(self.v2_changed(id.to_owned(), update.version.clone(), MAX_WAIT, *options));
                    update
                }
                _ = time::sleep_until(patience.deadline(&state)) => return Err(patience.over(&state)),
            };
            self.follow_state(offer, &update)?;
            let cursor = update.next_chunk.max(state.next_chunk);
            // The relay lost staged chunks: send everything after the cursor again.
            next = if update.epoch == state.epoch { next.max(cursor) } else { cursor };
            if cursor > state.next_chunk {
                patience.progress();
                progress(offset(size, cursor), size);
            }
            state = TransferState { next_chunk: cursor, ..update };
        }
        if state.next_chunk != total { return Err(Error::Integrity("premature completion".into())); }
        Ok(state)
    }

    // ---- Receiving

    /// Takes a file of `pending_offers`. The user selects the destination, never
    /// the remote name. To resume, repeat the call with the same ID and
    /// destination.
    pub async fn receive_file(&self, id: &str, destination: &Path, options: TransferOptions, control: &TransferControl, mut progress: impl FnMut(u64, u64)) -> Result<ReceivedFile> {
        let partial = partial_path(id, destination)?;
        let ticket = match self.ticket(id).await?.filter(|ticket| !ticket.is_sender) {
            Some(ticket) => ticket,
            None => {
                let offered = self.0.offers.lock().await.0.get(id).cloned();
                let Some(ticket) = offered else { return self.received_before(id, destination).await };
                // Before the sender hears the yes. From then on no session key is needed.
                self.keep_ticket(&ticket).await?;
                ticket
            }
        };
        self.usable(&ticket).await?;
        // Kept until this run no longer needs the file.
        let mut running = None;
        let result = tokio::select! {
            biased;
            _ = control.cancelled() => match self.stop(id, options).await {
                Ok(_) => Err(cancelled()),
                Err(error) => Err(error),
            },
            error = self.removed(&ticket) => {
                if is_over(&error) { let _ = self.stop(id, options).await; }
                Err(error)
            }
            result = async {
                running = Some(lock_partial(&partial).await);
                self.fetch(&ticket, destination, &partial, &options, control, &mut progress).await
            } => result,
        };
        let (state, is_new) = match result {
            Ok(fetched) => fetched,
            Err(error) => {
                if !is_over(&error) { return Err(error); }
                let _ = fs::remove_file(&partial).await;
                self.drop_ticket(id).await?;
                // An earlier run can have saved the file before the relay closed the
                // transfer. The host still has to hear that the file is complete.
                if error.reason() == Some("cancelled") || !is_saved(&ticket.offer, destination).await { return Err(error); }
                progress(ticket.offer.size, ticket.offer.size);
                return Ok(ticket.received(destination, Confirmation::SavedClosed, TransferTransport::Relay));
            }
        };
        // From here on the file is complete, so cancelling has no effect.
        if is_new { publish(&partial, destination).await?; }
        self.trust().finish(id);
        self.save().await?;
        // The file is safe even if this receipt gets lost. Repeating the whole
        // call then only repeats the receipt.
        let confirmation = match self.finish(&ticket, FileResult::Received, &options).await {
            Ok(done) if done.phase == "completed" => Confirmation::Confirmed,
            Err(error) if matches!(error.reason(), Some("unavailable" | "state")) => Confirmation::SavedClosed,
            _ => Confirmation::SavedUnconfirmed,
        };
        if confirmation != Confirmation::SavedUnconfirmed { self.drop_ticket(id).await?; }
        Ok(ticket.received(destination, confirmation, state.transport()))
    }

    /// The transfer is over, but the host did not hear it because the app ended
    /// in that moment.
    async fn received_before(&self, id: &str, destination: &Path) -> Result<ReceivedFile> {
        let unavailable = || Error::rejected("unavailable", "This transfer is over.");
        if !self.trust().is_finished(id) { return Err(unavailable()); }
        let Ok(mut file) = File::open(destination).await else { return Err(unavailable()) };
        let size = file.metadata().await?.len();
        let sha256 = hex(&file_hash(&mut file, size).await?);
        let file_name = destination.file_name().unwrap_or_default().to_string_lossy().into_owned();
        Ok(ReceivedFile { transfer_id: id.into(), path: destination.into(), file_name, file_size: size, sha256, confirmation: Confirmation::SavedClosed, transport: TransferTransport::Relay })
    }

    /// Signs what became of the file. The relay keeps it for the sender.
    async fn finish(&self, ticket: &Ticket, result: FileResult, options: &TransferOptions) -> Result<TransferState> {
        let receipt = self.trust().sign_receipt(&ticket.offer, result);
        self.v2_state("finish", json!({"transferId": ticket.id(), "receipt": b64(receipt), "failed": result == FileResult::Failed}), options).await
    }

    /// Downloads and verifies the partial file. The second value is false if an
    /// earlier run already published it.
    #[allow(clippy::too_many_arguments)]
    async fn fetch(&self, offer: &Ticket, destination: &Path, partial: &Path, options: &TransferOptions, control: &TransferControl, progress: &mut impl FnMut(u64, u64)) -> Result<(TransferState, bool)> {
        let id = offer.id();
        let mut state = self.transfer_status(id, *options).await?;
        self.follow_state(offer, &state)?;
        let size = state.file_size;
        let total = count(size);
        match fs::symlink_metadata(destination).await {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
            Ok(found) => {
                // Only a crash after the last chunk explains an existing file, and then it is this one. An empty file can
                // be the reserved name of an earlier run or belong to somebody else, so it stays.
                let is_ours = state.next_chunk == total && found.is_file() && found.len() == size
                    && file_hash(&mut File::open(destination).await?, size).await? == offer.offer.sha256;
                if !is_ours { return Err(Error::rejected("destination_exists", "A file with this name already exists.")); }
                progress(size, size);
                return Ok((state, false));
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
            return Err(self.abandon(offer, partial, options, "the partial file lost data").await);
        }
        // Everything after the cursor was never confirmed as durable.
        file.set_len(acknowledged).await?;
        if let Err(error) = check_space(partial.parent().unwrap_or(partial), (size - acknowledged).saturating_add(options.spare_space)) {
            if acknowledged == 0 { let _ = fs::remove_file(partial).await; }
            return Err(error);
        }
        if state.phase == "offered" {
            state = self.v2_state("accept", json!({"transferId":id}), options).await?;
            self.follow_state(offer, &state)?;
        }
        // Both devices have the file in their lists now.
        self.end_one_time_with(offer);
        progress(acknowledged, size);
        let mut patience = Patience::new(options, control);
        while !state.is_complete() {
            state = if state.lan.is_some() { self.receive_over_lan(&mut file, offer, state, options, &mut patience, progress).await? }
                else { self.receive_chunks(&mut file, offer, state, options, &mut patience, progress).await? };
        }
        if file_hash(&mut file, size).await? != offer.offer.sha256 {
            return Err(self.abandon(offer, partial, options, "the received file differs from the original").await);
        }
        file.sync_all().await?;
        drop(file);
        // The sender may have cancelled while the file was being verified.
        state = self.transfer_status(id, *options).await?;
        self.follow_state(offer, &state)?;
        Ok((state, true))
    }

    /// Repeating this transfer cannot succeed: tell the sender and clean up.
    async fn abandon(&self, ticket: &Ticket, partial: &Path, options: &TransferOptions, reason: &str) -> Error {
        let options = TransferOptions { reconnect_timeout: CANCEL_TIMEOUT, ..*options };
        if self.finish(ticket, FileResult::Failed, &options).await.is_err() {
            let _ = self.v2_state("cancel", json!({"transferId": ticket.id()}), &options).await;
        }
        let _ = fs::remove_file(partial).await;
        let _ = self.drop_ticket(ticket.id()).await;
        Error::Integrity(reason.into())
    }

    async fn pull_chunk(&self, id: &str, index: u64, options: &TransferOptions) -> (u64, Result<Reply>) {
        let payload = json!({"transferId":id,"chunkIndex":index,"waitMs":MAX_WAIT.as_millis() as u64});
        (index, self.v2_request("pull", payload, None, MAX_WAIT + CHUNK_TIMEOUT, options).await)
    }

    /// Syncs the file and then confirms its first `cursor` chunks: a crash in
    /// between only repeats them.
    async fn confirm(&self, op: &str, file: &File, cursor: u64, offer: &Ticket, options: &TransferOptions) -> Result<TransferState> {
        file.sync_data().await?;
        let state = self.v2_state(op, json!({"transferId":offer.id(),"nextChunk":cursor}), options).await?;
        self.follow_state(offer, &state)?;
        if state.next_chunk < cursor { return Err(Error::Protocol("receipt was not recorded".into())); }
        Ok(state)
    }

    /// Writes chunks in order and confirms them in batches: while one batch is
    /// being synced to disk, the next one arrives. Returns when the file is
    /// complete or the sender offers a direct connection.
    async fn receive_chunks(&self, file: &mut File, offer: &Ticket, mut state: TransferState, options: &TransferOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<TransferState> {
        let (id, size) = (offer.id(), offer.offer.size);
        let total = count(size);
        // A direct download that broke off leaves a part of a chunk behind.
        let start = offset(size, state.next_chunk);
        file.set_len(start).await?;
        file.seek(SeekFrom::Start(start)).await?;
        let mut written = state.next_chunk;
        let mut requested = written;
        let mut early = BTreeMap::new();
        let chunks = offer.offer.chunks();
        let mut pulls = FuturesUnordered::new();
        let mut receipt: Option<BoxFuture<'_, Result<TransferState>>> = None;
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
                    let update = TransferState::parse(&reply.data)?;
                    self.follow_state(offer, &update)?;
                    if update.next_chunk > written || update.phase == "completed" {
                        return Err(Error::Integrity("another receiver is running this transfer".into()));
                    }
                    if let Some(chunk) = reply.chunk {
                        if reply.data["chunkIndex"].as_u64() != Some(index) { return Err(Error::Protocol("wrong chunk".into())); }
                        // Nothing that the sender did not encrypt reaches the disk.
                        early.insert(index, chunks.open(index, &chunk)?);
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
                        return Ok(TransferState { next_chunk: written, ..update });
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
    async fn receive_over_lan(&self, file: &mut File, offer: &Ticket, mut state: TransferState, options: &TransferOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<TransferState> {
        let id = offer.id();
        while let Some(announcement) = state.lan.clone() {
            let before = state.next_chunk;
            let sealed = json!({"sealed": announcement.sealed});
            let lan = bytes_of(&sealed, "sealed").and_then(|sealed| offer.offer.open_lan(&sealed)).ok()
                .filter(|lan| options.allow_lan_download && hex_id(&lan.lease) == announcement.lease);
            if let Some(lan) = &lan {
                state = self.download_directly(lan, file, offer, state, options, patience, progress).await?;
                if state.is_complete() { return Ok(state); }
                if state.next_chunk > before { continue; }
            }
            if lan.is_none() || state.blocked.is_none() {
                let payload = json!({"transferId":id,"lease":announcement.lease});
                state = self.v2_state("lan-fallback", payload, options).await?;
                self.follow_state(offer, &state)?;
                return Ok(state);
            }
            patience.check(&state)?;
            time::sleep(LAN_PAUSE).await;
            state = self.transfer_status(id, *options).await?;
            self.follow_state(offer, &state)?;
        }
        Ok(state)
    }

    /// One direct connection. An interruption is not an error: the returned
    /// state tells how far it came.
    #[allow(clippy::too_many_arguments)]
    async fn download_directly(&self, lan: &LanOffer, file: &mut File, offer: &Ticket, mut state: TransferState, options: &TransferOptions, patience: &mut Patience<'_>, progress: &mut impl FnMut(u64, u64)) -> Result<TransferState> {
        let (size, first) = (offer.offer.size, state.next_chunk);
        let start = offset(size, first);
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
                result = lan::download(lan, &offer.offer, file, first, LAN_READ_TIMEOUT, &mut report) => match result {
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
    async fn watch_lan(&self, offer: &Ticket, lease: Option<String>, options: &TransferOptions) -> Result<()> {
        let mut version = String::new();
        loop {
            let state = self.v2_changed(offer.id().to_owned(), version, MAX_WAIT, *options).await?;
            self.follow_state(offer, &state)?;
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
        assert!(publish(&partial, &destination).await.is_err());
        assert_eq!(fs::read(&destination).await.unwrap(), b"old");
        assert_eq!(fs::read(&partial).await.unwrap(), b"new");
        fs::remove_file(&destination).await.unwrap();
        publish(&partial, &destination).await.unwrap();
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
