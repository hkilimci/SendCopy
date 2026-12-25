//! C ABI v3. The host owns credential storage and calls the blocking
//! connect/command APIs off the UI thread. Commands on one handle may overlap:
//! a host sends, receives and waits for events on separate threads. Handles are
//! registry IDs rather than exposed Rust addresses.
use crate::{
    available_lan_ipv4, remove_partial, Client, DeviceAction, DeviceInfo, Error, FileRoute,
    Identity, LanPreference, Result, ResumableOffer, ResumableOptions, TransferControl,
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

fn options(request: &Value) -> Result<ResumableOptions> {
    let mut options = ResumableOptions::default();
    if let Some(bind) = request["lanBind"].as_str() {
        options.lan_preference = LanPreference::Bind(bind.parse()
            .map_err(|_| Error::Invalid("invalid LAN IPv4 address".into()))?);
    }
    if request["disableLan"].as_bool() == Some(true) {
        options.lan_preference = LanPreference::Disabled;
        options.allow_lan_download = false;
    }
    options.spare_space = request["spareBytes"].as_u64().unwrap_or(0);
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
pub extern "C" fn sc_abi_version() -> u32 { 3 }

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

/// Write a new 32-byte private seed into host-owned secure-storage input.
/// The host must persist it once, never log it, and clear transient copies.
#[no_mangle]
pub unsafe extern "C" fn sc_seed_generate(out: *mut u8, length: usize) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if out.is_null() || length != 32 { return 0; }
        let seed = Zeroizing::new(Identity::generate_seed());
        std::ptr::copy_nonoverlapping(seed.as_ptr(), out, 32);
        1
    })).unwrap_or(0)
}

/// Configuration JSON: server, deviceId, deviceName, platform. Seed is a
/// separate raw 32-byte buffer, never serialized to JSON.
#[no_mangle]
pub unsafe extern "C" fn sc_engine_connect(
    handle: u64, config: *const u8, config_length: usize,
    seed: *const u8, seed_length: usize,
) -> *mut c_char {
    output(|| {
        let engine = get(handle)?;
        let _connecting = engine.connecting.try_lock().map_err(|_| Error::Busy)?;
        if engine.client().is_some() {
            return Err(Error::Invalid("disconnect before reconnecting".into()));
        }
        if seed.is_null() || seed_length != 32 { return Err(Error::Invalid("invalid seed buffer".into())); }
        let local = Zeroizing::new(<[u8; 32]>::try_from(slice::from_raw_parts(seed, seed_length))
            .map_err(|_| Error::Invalid("invalid seed length".into()))?);
        let config = read_json(config, config_length)?;
        let identity = Identity::from_seed(DeviceInfo::new(
            string(&config,"deviceId")?, string(&config,"deviceName")?, string(&config,"platform")?,
        )?, &local)?;
        let server = string(&config,"server")?;
        let client = runtime()?.block_on(Client::connect(server, &identity))?;
        let result = json!({"device":client.device(),"fingerprint":client.fingerprint()});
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
    if op == "pack_clipboard_bundle" {
        let parts: Vec<crate::clipboard_bundle::ClipboardPart> = serde_json::from_value(request["parts"].clone())
            .map_err(|_| Error::Invalid("invalid clipboard parts".into()))?;
        crate::clipboard_bundle::pack(&parts,Path::new(string(&request,"destination")?))?;
        return Ok(Value::Null);
    }
    if op == "unpack_clipboard_bundle" {
        return to_json(crate::clipboard_bundle::unpack(Path::new(string(&request,"path")?),Path::new(string(&request,"directory")?))?);
    }
    if op == "discard_resumable" {
        // The local part also works offline.
        if let Some(destination) = request["destination"].as_str() {
            remove_partial(string(&request,"transferId")?,Path::new(destination)).await?;
        }
    }
    let client = engine.client().ok_or(Error::Disconnected)?;
    match op {
        "generate_pairing_code" => Ok(json!({"pairingCode":
            if request["approval"].as_bool().unwrap_or(false) { client.generate_closed_pairing_code().await? }
            else { client.generate_pairing_code().await? }})),
        "join_state" => Ok(json!({"state":client.join_state(string(&request,"pairingCode")?).await?})),
        "cancel_join" => { client.cancel_join().await?; Ok(Value::Null) }
        "join_requests" => client.join_requests().await,
        "answer_join" => {
            let accept = request["accept"].as_bool().ok_or_else(|| Error::Invalid("missing accept".into()))?;
            client.answer_join(string(&request,"deviceId")?,accept).await?;
            Ok(Value::Null)
        }
        "open_pairing" => client.open_pairing().await,
        "pair" => client.pair(string(&request,"pairingCode")?).await,
        "reattach" => { client.reattach(string(&request,"pairingCode")?).await?; Ok(Value::Null) }
        "leave_group" => { client.leave_group().await?; Ok(Value::Null) }
        "remove_device" => { client.remove_device(string(&request,"deviceId")?).await?; Ok(Value::Null) }
        "update_device_info" => {
            client.update_device_info(string(&request,"deviceName")?.into(),string(&request,"platform")?.into()).await?;
            Ok(Value::Null)
        }
        "known_devices" => client.known_devices().await,
        "relay_usage" => client.relay_usage().await,
        "check_known_device" => client.check_known_device(string(&request,"deviceId")?).await,
        "add_known_device" => {
            let device: DeviceInfo = serde_json::from_value(request["device"].clone())
                .map_err(|_| Error::Invalid("invalid device".into()))?;
            let action: DeviceAction = serde_json::from_value(request["action"].clone())
                .map_err(|_| Error::Invalid("invalid device action".into()))?;
            client.add_known_device(&device,request["fingerprint"].as_str(),action,request["tag"].as_str()).await
        }
        "set_known_device_action" => {
            let action: DeviceAction = serde_json::from_value(request["action"].clone())
                .map_err(|_| Error::Invalid("invalid device action".into()))?;
            client.set_known_device_action(string(&request,"knownDeviceId")?,action).await?;
            Ok(Value::Null)
        }
        "update_known_device" => {
            let action: Option<DeviceAction> = serde_json::from_value(request["action"].clone())
                .map_err(|_| Error::Invalid("invalid device action".into()))?;
            client.update_known_device(string(&request,"knownDeviceId")?,action,request["tag"].as_str()).await?;
            Ok(Value::Null)
        }
        "contacts" => client.contacts().await,
        "delete_known_device" => { client.delete_known_device(string(&request,"knownDeviceId")?).await?; Ok(Value::Null) }
        "send_text" => client.send_text(string(&request,"targetDeviceId")?,string(&request,"text")?,
            request["knownDevice"].as_bool().unwrap_or(false)).await,
        "send_text_to_group" => client.send_text_to_group(string(&request,"text")?).await,
        "clipboard_accept" => { client.accept_clipboard(string(&request,"offerId")?).await?; Ok(Value::Null) }
        "clipboard_reject" => { client.reject_clipboard(string(&request,"offerId")?).await?; Ok(Value::Null) }
        "next_event" => {
            let event = client.next_event(timeout(&request)).await?;
            Ok(json!({"name":event.name,"data":event.data}))
        }
        "create_one_time_file" => client.create_one_time_file(string(&request,"name")?,request["fileSize"].as_u64().ok_or_else(||Error::Invalid("missing fileSize".into()))?,request["mimeType"].as_str()).await,
        "claim_one_time_transfer" => client.claim_one_time_transfer(string(&request,"code")?).await,
        "confirm_one_time_text" => { client.confirm_one_time_text(string(&request,"code")?).await?; Ok(Value::Null) }
        "one_time_status" => client.one_time_status(string(&request,"code")?).await,
        "pending_offers" => to_json(client.pending_offers(ResumableOptions::default()).await?),
        "resumable_status" => to_json(client.resumable_status(string(&request,"transferId")?,ResumableOptions::default()).await?),
        "reject_resumable" => {
            client.reject_resumable(string(&request,"transferId")?,ResumableOptions::default()).await?;
            Ok(Value::Null)
        }
        "cancel_resumable" => {
            client.cancel_resumable(string(&request,"transferId")?,ResumableOptions::default()).await?;
            Ok(Value::Null)
        }
        "discard_resumable" => {
            client.discard_resumable(string(&request,"transferId")?,None,ResumableOptions::default()).await?;
            Ok(Value::Null)
        }
        "send_resumable_file" => {
            let id=string(&request,"transferId")?;
            let transfer=engine.begin(id,"send")?;
            let target_device_id=string(&request,"targetDeviceId")?.to_owned();
            let route=match request["route"].as_str().unwrap_or("paired") {
                "paired"=>FileRoute::Paired{target_device_id},
                "known"=>FileRoute::Known{target_device_id},
                "one-time"=>FileRoute::OneTime{target_device_id,code:string(&request,"oneTimeCode")?.into()},
                _=>return Err(Error::Invalid("unknown file route".into())),
            };
            let file=Box::pin(client.send_resumable_file_on_route(Path::new(string(&request,"path")?),string(&request,"name")?,
                route,id,options(&request)?,&transfer.control,|bytes,total|transfer.progress(bytes,total))).await?;
            to_json(file)
        }
        "receive_resumable_file" => {
            let offer:ResumableOffer=serde_json::from_value(request["offer"].clone())
                .map_err(|_|Error::Invalid("invalid resumable offer".into()))?;
            let id=offer.transfer_id.clone();
            let transfer=engine.begin(&id,"receive")?;
            let file=Box::pin(client.receive_resumable_file(offer,Path::new(string(&request,"destination")?),
                options(&request)?,&transfer.control,|bytes,total|transfer.progress(bytes,total))).await?;
            to_json(file)
        }
        _ => Err(Error::Invalid("unknown command".into())),
    }
}

/// Blocking command. Commands on the same handle may run at the same time.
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

/// Safety: pointer must be a non-null string returned by this ABI, exactly
/// once. Null is accepted as a no-op. Never free it via the host allocator.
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
        assert_eq!(sc_abi_version(), 3);
        let handle = sc_engine_create();
        assert_ne!(handle,0);
        let mut seed = [0;32];
        assert_eq!(unsafe {sc_seed_generate(seed.as_mut_ptr(), seed.len())},1);
        assert_ne!(seed,[0;32]);
        assert_eq!(take(sc_engine_progress(handle))["value"],json!({}));
        let bad = take(unsafe {sc_engine_call(handle,b"{".as_ptr(),1)});
        assert_eq!(bad["error"]["code"],"invalid_input");
        let input = br#"{"op":"known_devices"}"#;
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
