//! C ABI v4. The host owns credential storage and calls the blocking
//! connect/command APIs off the UI thread. Commands on one handle may overlap:
//! a host sends, receives and waits for events on separate threads. Handles are
//! registry IDs rather than exposed Rust addresses.
use crate::{
    available_lan_ipv4, e2e, remove_partial, Client, Content, Error, FileToSend, LanPreference, Result, Rule, Settings,
    TransferControl, TransferOptions,
};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap},
    ffi::{c_char, CString},
    panic::{catch_unwind, AssertUnwindSafe},
    path::Path,
    slice,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, MutexGuard, OnceLock, RwLock,
    },
    time::Duration,
};
use tokio::runtime::{Builder, Runtime};
use zeroize::Zeroizing;

const MAX_INPUT: usize = 1024 * 1024;
const MAX_HANDLES: usize = 32;

/// A running transfer. The numbers are bytes processed on this device, not a
/// confirmation by the other one.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Running {
    direction: &'static str,
    bytes_processed: u64,
    total_bytes: u64,
    #[serde(skip)]
    control: TransferControl,
}

#[derive(Default)]
struct Engine {
    client: RwLock<Option<Client>>,
    connecting: Mutex<()>,
    transfers: Mutex<BTreeMap<String, Running>>,
}

type Registry = Mutex<HashMap<u64, Arc<Engine>>>;
static REGISTRY: OnceLock<Registry> = OnceLock::new();
static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static RUNTIME: OnceLock<std::result::Result<Runtime, String>> = OnceLock::new();

fn registry() -> &'static Registry {
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}
fn get(handle: u64) -> Result<Arc<Engine>> {
    registry().lock().map_err(|_| Error::Transport("handle registry unavailable".into()))?
        .get(&handle).cloned().ok_or_else(|| Error::Invalid("unknown or closed engine handle".into()))
}
fn runtime() -> Result<&'static Runtime> {
    RUNTIME.get_or_init(|| Builder::new_multi_thread().worker_threads(2).enable_all().build()
        .map_err(|e| e.to_string())).as_ref().map_err(|e| Error::Transport(e.clone()))
}

fn error_code(error: &Error) -> &'static str {
    match error {
        Error::Invalid(_) => "invalid_input",
        Error::Protocol(_) => "protocol",
        Error::Transport(_) => "transport",
        Error::Timeout(_) => "timeout",
        Error::Rejected { .. } => "rejected",
        Error::RetryLater { .. } => "retry_later",
        Error::Disconnected => "disconnected",
        Error::Busy => "busy",
        Error::Integrity(_) => "integrity",
        Error::DeliveryUnknown(_) => "delivery_unknown",
        Error::Io(_) => "io",
    }
}

fn result_json(result: Result<Value>) -> Value {
    match result {
        Ok(value) => json!({"ok":true,"value":value}),
        Err(error) => {
            let mut payload = json!({"ok":false,"error":{"code":error_code(&error),"message":error.to_string()}});
            if let Some(reason) = error.reason() { payload["error"]["reason"] = json!(reason); }
            match error {
                Error::DeliveryUnknown(id) => payload["error"]["transferId"] = json!(id),
                Error::RetryLater { after, .. } => payload["error"]["retryAfterMs"] = json!(after.as_millis() as u64),
                _ => {}
            }
            payload
        }
    }
}

fn output(run: impl FnOnce() -> Result<Value>) -> *mut c_char {
    let response = match catch_unwind(AssertUnwindSafe(run)) {
        Ok(result) => result_json(result),
        Err(_) => json!({"ok":false,"error":{"code":"internal_panic","message":"Rust core operation failed"}}),
    };
    // JSON escapes embedded NUL; caller releases with sc_string_free.
    CString::new(response.to_string()).expect("JSON has no embedded NUL").into_raw()
}

/// Safety: input is a readable host-owned buffer of exactly length bytes for
/// this call. Null, oversized and invalid UTF-8/JSON input is rejected.
unsafe fn read_json(input: *const u8, length: usize) -> Result<Value> {
    if input.is_null() || length == 0 || length > MAX_INPUT {
        return Err(Error::Invalid("invalid JSON buffer".into()));
    }
    serde_json::from_slice(slice::from_raw_parts(input, length))
        .map_err(|_| Error::Invalid("malformed JSON request".into()))
}

fn string<'a>(request: &'a Value, field: &str) -> Result<&'a str> {
    request[field].as_str().ok_or_else(|| Error::Invalid(format!("missing string {field}")))
}

fn to_json(value: impl Serialize) -> Result<Value> {
    serde_json::to_value(value).map_err(|_| Error::Protocol("cannot encode response".into()))
}

fn options(request: &Value) -> Result<TransferOptions> {
    let mut options = TransferOptions::default();
    if let Some(bind) = request["lanBind"].as_str() {
        options.lan_preference = LanPreference::Bind(bind.parse()
            .map_err(|_| Error::Invalid("invalid LAN IPv4 address".into()))?);
    }
    if request["disableLan"].as_bool() == Some(true) {
        options.lan_preference = LanPreference::Disabled;
        options.allow_lan_download = false;
    }
    options.spare_space = request["spareBytes"].as_u64().unwrap_or(0);
    options.group_only = request["inGroup"].as_bool().unwrap_or(false);
    Ok(options)
}

fn timeout(request: &Value) -> Duration {
    Duration::from_millis(request["timeoutMs"].as_u64().unwrap_or(1000).clamp(1, 300_000))
}

impl Engine {
    fn transfers(&self) -> MutexGuard<'_, BTreeMap<String, Running>> {
        self.transfers.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn client(&self) -> Option<Client> {
        self.client.read().unwrap_or_else(|poisoned| poisoned.into_inner()).clone()
    }

    fn replace_client(&self, client: Option<Client>) {
        let old = std::mem::replace(&mut *self.client.write().unwrap_or_else(|poisoned| poisoned.into_inner()), client);
        if let Some(old) = old { old.close(); }
    }

    /// Registers a transfer for progress and cancellation. The same transfer
    /// cannot run twice at once.
    fn begin(&self, id: &str, direction: &'static str) -> Result<Transfer<'_>> {
        let mut transfers = self.transfers();
        if transfers.contains_key(id) { return Err(Error::Busy); }
        let control = TransferControl::default();
        transfers.insert(id.into(), Running { direction, bytes_processed: 0, total_bytes: 0, control: control.clone() });
        Ok(Transfer { engine: self, id: id.into(), control })
    }
}

struct Transfer<'a> {
    engine: &'a Engine,
    id: String,
    control: TransferControl,
}
impl Transfer<'_> {
    fn progress(&self, bytes: u64, total: u64) {
        if let Some(running) = self.engine.transfers().get_mut(&self.id) {
            (running.bytes_processed, running.total_bytes) = (bytes, total);
        }
    }
}
impl Drop for Transfer<'_> {
    fn drop(&mut self) { self.engine.transfers().remove(&self.id); }
}

/// ABI version, not server protocol version.
#[no_mangle]
pub extern "C" fn sc_abi_version() -> u32 { 4 }

#[no_mangle]
pub extern "C" fn sc_engine_create() -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        let Ok(mut entries) = registry().lock() else { return 0 };
        if entries.len() >= MAX_HANDLES { return 0; }
        let Ok(id) = NEXT_ID.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |n| n.checked_add(1)) else { return 0 };
        entries.insert(id, Arc::default());
        id
    })).unwrap_or(0)
}

/// Writes 32 random bytes into a buffer of the host, which keeps them in the
/// secure storage of the system. They open the state of this device, so the host
/// stores them once, never logs them, and clears its copies.
///
/// # Safety
/// `out` is a writable buffer of `length` bytes.
#[no_mangle]
pub unsafe extern "C" fn sc_seed_generate(out: *mut u8, length: usize) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if out.is_null() || length != 32 { return 0; }
        let key: Zeroizing<[u8; 32]> = Zeroizing::new(e2e::random());
        std::ptr::copy_nonoverlapping(key.as_ptr(), out, 32);
        1
    })).unwrap_or(0)
}

/// Configuration JSON: server, stateDirectory, deviceName, platform, reset?. The
/// core keeps its state encrypted in the directory, which belongs to it alone
/// and stays out of backups. The key from `sc_seed_generate` is a separate raw
/// buffer, never serialized to JSON.
///
/// # Safety
/// `config` and `key` are readable buffers of the given lengths for this call.
#[no_mangle]
pub unsafe extern "C" fn sc_engine_connect(
    handle: u64, config: *const u8, config_length: usize,
    key: *const u8, key_length: usize,
) -> *mut c_char {
    output(|| {
        let engine = get(handle)?;
        let _connecting = engine.connecting.try_lock().map_err(|_| Error::Busy)?;
        if engine.client().is_some() {
            return Err(Error::Invalid("disconnect before reconnecting".into()));
        }
        if key.is_null() || key_length != 32 { return Err(Error::Invalid("invalid key buffer".into())); }
        let key = Zeroizing::new(<[u8; 32]>::try_from(slice::from_raw_parts(key, key_length))
            .map_err(|_| Error::Invalid("invalid key length".into()))?);
        let config = read_json(config, config_length)?;
        let settings = Settings {
            server: string(&config,"server")?.into(), folder: string(&config,"stateDirectory")?.into(),
            name: string(&config,"deviceName")?.into(), platform: string(&config,"platform")?.into(),
            reset: config["reset"].as_bool().unwrap_or(false),
        };
        let client = runtime()?.block_on(Client::connect(&settings, &key))?;
        let result = json!({"device":client.device()});
        engine.replace_client(Some(client));
        Ok(result)
    })
}

async fn dispatch(engine: &Engine, request: Value) -> Result<Value> {
    let op = string(&request, "op")?;
    if op == "disconnect" {
        engine.replace_client(None);
        return Ok(Value::Null);
    }
    if op == "lan_addresses" {
        return to_json(available_lan_ipv4()?.into_iter().map(|ip|ip.to_string()).collect::<Vec<_>>());
    }
    if op == "find_code" { return Ok(json!({"code":crate::codes::find_code(string(&request,"text")?)})); }
    if op == "pack_clipboard_bundle" {
        let parts: Vec<crate::clipboard_bundle::ClipboardPart> = serde_json::from_value(request["parts"].clone())
            .map_err(|_| Error::Invalid("invalid clipboard parts".into()))?;
        crate::clipboard_bundle::pack(&parts,Path::new(string(&request,"destination")?))?;
        return Ok(Value::Null);
    }
    if op == "unpack_clipboard_bundle" {
        return to_json(crate::clipboard_bundle::unpack(Path::new(string(&request,"path")?),Path::new(string(&request,"directory")?))?);
    }
    if op == "discard_transfer" {
        // The local part also works offline.
        if let Some(destination) = request["destination"].as_str() {
            remove_partial(string(&request,"transferId")?,Path::new(destination)).await?;
        }
        if request["localOnly"].as_bool() == Some(true) { return Ok(Value::Null); }
    }
    let client = engine.client().ok_or(Error::Disconnected)?;
    let done = |()| Value::Null;
    match op {
        "next_event" => {
            let event = client.next_event(timeout(&request)).await?;
            Ok(json!({"name":event.name,"data":event.data}))
        }
        // Devices
        "devices" => Ok(client.devices()),
        "rename" => client.rename(string(&request,"deviceName")?,string(&request,"platform")?).await.map(done),
        "create_group" => client.create_group().await.map(done),
        "leave_group" => client.leave_group().await.map(done),
        "forget_group" => client.forget_group().await.map(done),
        "remove_device" => client.remove_device(string(&request,"deviceId")?).await.map(done),
        "undo_join" => client.undo_join(string(&request,"deviceId")?).await.map(done),
        "save_device" => client.save_device(string(&request,"deviceId")?,Rule::parse(string(&request,"rule")?)?,request["tag"].as_str().unwrap_or("")).await.map(done),
        "update_device" => {
            let rule = request["rule"].as_str().map(Rule::parse).transpose()?;
            client.update_device(string(&request,"deviceId")?,rule,request["tag"].as_str()).await.map(done)
        }
        "forget_device" => client.forget_device(string(&request,"deviceId")?).await.map(done),
        // Meetings
        "meeting" => Ok(client.meeting()),
        "enter_code" => client.enter_code(string(&request,"code")?).await,
        "confirm_number" => client.confirm_number().await.map(done),
        "cancel_meeting" => client.cancel_meeting().await.map(done),
        "show_group_code" => client.show_group_code().await,
        "create_one_time_code" => client.create_one_time_code().await,
        "hide_code" => { client.hide_code(); Ok(Value::Null) }
        "join_requests" => Ok(client.join_requests()),
        "open_request" => client.open_request(string(&request,"meetingId")?).await.map(done),
        "decline_request" => client.decline_request(string(&request,"meetingId")?).await.map(done),
        "enter_number" => client.enter_number(string(&request,"number")?).await.map(done),
        // Texts
        "send_text" => to_json(client.send_text(string(&request,"deviceId")?,string(&request,"text")?,request["inGroup"].as_bool().unwrap_or(false)).await?),
        "send_text_to_group" => to_json(client.send_text_to_group(string(&request,"text")?).await?),
        // Verification codes
        "send_code" => to_json(client.send_code(string(&request,"deviceId")?,string(&request,"code")?,request["source"].as_str().unwrap_or(""),request["app"].as_str().unwrap_or("")).await?),
        "allow_codes" => {
            let allow = request["allow"].as_bool().ok_or_else(|| Error::Invalid("missing allow".into()))?;
            client.allow_codes(string(&request,"deviceId")?,allow).await.map(done)
        }
        "answer_text" => {
            let accept = request["accept"].as_bool().ok_or_else(|| Error::Invalid("missing accept".into()))?;
            Ok(json!({"text":client.answer_text(string(&request,"messageId")?,accept).await?}))
        }
        // Files
        "relay_usage" => client.relay_usage().await,
        "pending_offers" => to_json(client.pending_offers(TransferOptions::default()).await?),
        "transfer_status" => to_json(client.transfer_status(string(&request,"transferId")?,TransferOptions::default()).await?),
        "reject_transfer" => client.reject_transfer(string(&request,"transferId")?,TransferOptions::default()).await.map(done),
        "cancel_transfer" => client.cancel_transfer(string(&request,"transferId")?,TransferOptions::default()).await.map(done),
        "discard_transfer" => client.discard_transfer(string(&request,"transferId")?,None,TransferOptions::default()).await.map(done),
        "send_file" => {
            let id = string(&request,"transferId")?;
            let transfer = engine.begin(id,"send")?;
            let file = FileToSend {
                transfer_id: id, device_id: string(&request,"deviceId")?, path: Path::new(string(&request,"path")?), name: string(&request,"name")?,
                media_type: request["mediaType"].as_str().unwrap_or(""), content: Content::parse(request["content"].as_str().unwrap_or("file"))?,
            };
            to_json(Box::pin(client.send_file(file,options(&request)?,&transfer.control,|bytes,total|transfer.progress(bytes,total))).await?)
        }
        "receive_file" => {
            let id = string(&request,"transferId")?;
            let transfer = engine.begin(id,"receive")?;
            to_json(Box::pin(client.receive_file(id,Path::new(string(&request,"destination")?),
                options(&request)?,&transfer.control,|bytes,total|transfer.progress(bytes,total))).await?)
        }
        _ => Err(Error::Invalid("unknown command".into())),
    }
}

/// Blocking command. Commands on the same handle may run at the same time.
///
/// # Safety
/// `input` is a readable buffer of `length` bytes for this call.
#[no_mangle]
pub unsafe extern "C" fn sc_engine_call(handle: u64, input: *const u8, length: usize) -> *mut c_char {
    output(|| {
        let engine = get(handle)?;
        let request = read_json(input,length)?;
        runtime()?.block_on(Box::pin(dispatch(&engine,request)))
    })
}

/// Running transfers by ID, available while their commands are blocked.
/// `waitingFor` is a sentence for people if one waits for the same network.
#[no_mangle]
pub extern "C" fn sc_engine_progress(handle: u64) -> *mut c_char {
    output(|| {
        let engine = get(handle)?;
        let transfers = engine.transfers();
        let mut progress = to_json(&*transfers)?;
        for (id, running) in &*transfers {
            if let Some(reason) = running.control.waiting_for() { progress[id]["waitingFor"] = json!(reason); }
        }
        Ok(progress)
    })
}

/// Request cancellation of a running transfer. Returns 1 if it was running.
/// The transfer command itself then returns whether the relay confirmed it.
///
/// # Safety
/// `id` is a readable buffer of `length` bytes for this call.
#[no_mangle]
pub unsafe extern "C" fn sc_engine_cancel(handle: u64, id: *const u8, length: usize) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if id.is_null() || length == 0 || length > 64 { return 0; }
        let Ok(id) = std::str::from_utf8(slice::from_raw_parts(id, length)) else { return 0 };
        let Ok(engine) = get(handle) else { return 0 };
        let transfers = engine.transfers();
        transfers.get(id).map(|running| running.control.cancel()).is_some() as i32
    })).unwrap_or(0)
}

/// Remove the handle and close its connection. Blocked commands return
/// `disconnected` soon; interrupted transfers can be resumed later.
#[no_mangle]
pub extern "C" fn sc_engine_close(handle: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let engine = registry().lock().ok().and_then(|mut entries| entries.remove(&handle));
        engine.map(|engine| engine.replace_client(None)).is_some() as i32
    })).unwrap_or(0)
}

/// # Safety
/// `pointer` must be a non-null string returned by this ABI, exactly once. Null is accepted as a no-op. Never free it via the host allocator.
#[no_mangle]
pub unsafe extern "C" fn sc_string_free(pointer: *mut c_char) {
    if !pointer.is_null() { drop(CString::from_raw(pointer)); }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CStr;
    fn take(pointer: *mut c_char) -> Value {
        assert!(!pointer.is_null());
        unsafe {
            let data = CStr::from_ptr(pointer).to_bytes();
            let value = serde_json::from_slice(data).unwrap();
            sc_string_free(pointer);
            value
        }
    }

    #[test]
    fn abi_lifecycle_and_errors_are_explicit() {
        assert_eq!(sc_abi_version(), 4);
        let handle = sc_engine_create();
        assert_ne!(handle,0);
        let mut key = [0;32];
        assert_eq!(unsafe {sc_seed_generate(key.as_mut_ptr(), key.len())},1);
        assert_ne!(key,[0;32]);
        assert_eq!(take(sc_engine_progress(handle))["value"],json!({}));
        let bad = take(unsafe {sc_engine_call(handle,b"{".as_ptr(),1)});
        assert_eq!(bad["error"]["code"],"invalid_input");
        let input = br#"{"op":"devices"}"#;
        assert_eq!(take(unsafe {sc_engine_call(handle,input.as_ptr(),input.len())})["error"]["code"],"disconnected");
        assert_eq!(sc_engine_close(handle),1);
        assert_eq!(sc_engine_close(handle),0);
        assert_eq!(take(sc_engine_progress(handle))["error"]["code"],"invalid_input");
    }

    #[test]
    fn transfers_are_tracked_and_cancelled_by_id() {
        let handle = sc_engine_create();
        let engine = get(handle).unwrap();
        let cancel = |id: &str| unsafe { sc_engine_cancel(handle, id.as_ptr(), id.len()) };
        let first = engine.begin("first", "send").unwrap();
        let second = engine.begin("second", "receive").unwrap();
        assert!(matches!(engine.begin("first", "send"), Err(Error::Busy)));
        second.progress(3, 10);
        assert_eq!(take(sc_engine_progress(handle))["value"]["second"], json!({"direction":"receive","bytesProcessed":3,"totalBytes":10}));
        assert_eq!(cancel("second"), 1);
        assert!(second.control.is_cancelled() && !first.control.is_cancelled());
        drop(second);
        assert_eq!(cancel("second"), 0);
        assert_eq!(cancel(""), 0);
        assert_eq!(sc_engine_close(handle), 1);
    }

    #[test]
    fn refusals_carry_reason_and_retry_time() {
        let error = Error::RetryLater { reason: "rate_limited".into(), message: "Too many requests".into(), after: Duration::from_millis(1500) };
        assert_eq!(result_json(Err(error))["error"], json!({"code":"retry_later","reason":"rate_limited","message":"Too many requests","retryAfterMs":1500}));
    }
}
