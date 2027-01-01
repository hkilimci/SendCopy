//! The tools that an agent can call. The app does the work and decides what is allowed.
use crate::app::App;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::time::Duration;
use tokio::time::{sleep, Instant};

/// Some agents give up on a tool after a minute, so a long transfer goes on in the app.
const WAIT: Duration = Duration::from_secs(40);

#[derive(Clone, Debug, Deserialize, Serialize)]
struct Device {
    id: String,
    name: String,
    platform: String,
    online: bool,
}

#[derive(Deserialize)]
struct Code {
    code: String,
    seconds: u64,
}

/// Who has the text, and a sentence about each device that may not have it.
#[derive(Deserialize)]
struct Sent {
    sent: Vec<String>,
    problems: Vec<String>,
}

#[derive(Deserialize)]
struct Transfer {
    id: String,
    title: String,
    device: String,
    /// `running`, `done`, `stopped`, `failed` or `cancelled`.
    state: String,
    percent: Option<u8>,
    note: Option<String>,
}

pub struct Tools { app: App }

impl Tools {
    pub fn new(app: App) -> Self { Self { app } }

    pub fn list() -> Value {
        let device = json!({"type": "string", "description": "Name or ID of the device, from list_devices"});
        json!([
            {
                "name": "list_devices", "title": "List devices",
                "description": "List the user's other devices in SendCopy, and whether each one is online.",
                "inputSchema": {"type": "object", "properties": {}, "additionalProperties": false},
                "annotations": {"readOnlyHint": true},
            },
            {
                "name": "send_text", "title": "Send text",
                "description": "Send a text to one device of the user, or to every device that is online when no device is given. It appears in SendCopy on that device, ready to paste.",
                "inputSchema": {"type": "object", "properties": {"text": {"type": "string", "minLength": 1}, "device": device}, "required": ["text"], "additionalProperties": false},
                "annotations": {"readOnlyHint": false, "destructiveHint": false},
            },
            {
                "name": "create_one_time_code", "title": "Create a one-time code",
                "description": "Create a six-digit code for a text. Somebody enters it in SendCopy on another device within its validity, also without a group. That device then shows a number, and the user types it in SendCopy on this computer before the text goes. Tell the user the code and this at once.",
                "inputSchema": {"type": "object", "properties": {"text": {"type": "string", "minLength": 1}}, "required": ["text"], "additionalProperties": false},
                "annotations": {"readOnlyHint": false, "destructiveHint": false},
            },
            {
                "name": "send_file", "title": "Send file",
                "description": "Send one file to a device of the user that is online. Works only for files in the folders that the user allows in SendCopy. A long transfer goes on in the background; ask transfer_status for it.",
                "inputSchema": {"type": "object", "properties": {"path": {"type": "string", "description": "Absolute path of the file"}, "device": device}, "required": ["path", "device"], "additionalProperties": false},
                "annotations": {"readOnlyHint": false, "destructiveHint": false},
            },
            {
                "name": "transfer_status", "title": "Transfer status",
                "description": "Tell how far a file of send_file is.",
                "inputSchema": {"type": "object", "properties": {"transfer_id": {"type": "string"}}, "required": ["transfer_id"], "additionalProperties": false},
                "annotations": {"readOnlyHint": true},
            },
        ])
    }

    /// None when there is no such tool.
    pub async fn call(&self, name: &str, arguments: &Value) -> Option<Result<String, String>> {
        Some(match name {
            "list_devices" => self.list_devices().await,
            "send_text" => self.send_text(arguments).await,
            "create_one_time_code" => self.create_one_time_code(arguments).await,
            "send_file" => self.send_file(arguments).await,
            "transfer_status" => self.transfer_status(arguments).await,
            _ => return None,
        })
    }

    async fn devices(&self) -> Result<Vec<Device>, String> { self.app.ask(json!({"op": "devices"})).await }

    async fn list_devices(&self) -> Result<String, String> {
        let devices = self.devices().await?;
        if devices.is_empty() { return Ok("No other device is in the group.".into()); }
        serde_json::to_string_pretty(&devices).map_err(|error| error.to_string())
    }

    async fn send_text(&self, arguments: &Value) -> Result<String, String> {
        let text = required(arguments, "text")?;
        let wanted = optional(arguments, "device")?;
        let devices = self.devices().await?;
        let id = match wanted {
            Some(wanted) => Some(&online(&devices, wanted)?.id),
            None if devices.iter().any(|device| device.online) => None,
            None => return Err("No device is online. The user has to open SendCopy on one.".into()),
        };
        let Sent { sent, problems } = self.app.ask(json!({"op": "send_text", "text": text, "device": id})).await?;
        let problems = problems.join(" ");
        if sent.is_empty() { return Err(if problems.is_empty() { "No device has the text.".into() } else { problems }); }
        Ok(format!("Sent to {}. {problems}", sent.join(", ")).trim_end().to_owned())
    }

    async fn create_one_time_code(&self, arguments: &Value) -> Result<String, String> {
        let code: Code = self.app.ask(json!({"op": "create_code", "text": required(arguments, "text")?})).await?;
        Ok(format!("The code is {}. It is valid for {} seconds and works once. The other device shows a number after the code; the user types it under Transfers in SendCopy on this computer.", code.code, code.seconds))
    }

    async fn send_file(&self, arguments: &Value) -> Result<String, String> {
        let path = required(arguments, "path")?;
        let devices = self.devices().await?;
        let device = online(&devices, required(arguments, "device")?)?;
        let mut transfer: Transfer = self.app.ask(json!({"op": "send_file", "path": path, "device": device.id})).await?;
        let end = Instant::now() + WAIT;
        while transfer.state == "running" && Instant::now() < end {
            sleep(Duration::from_millis(500)).await;
            transfer = self.transfer(&transfer.id).await?;
        }
        describe(transfer)
    }

    async fn transfer(&self, id: &str) -> Result<Transfer, String> { self.app.ask(json!({"op": "transfer", "id": id})).await }

    async fn transfer_status(&self, arguments: &Value) -> Result<String, String> { describe(self.transfer(required(arguments, "transfer_id")?).await?) }
}

fn describe(transfer: Transfer) -> Result<String, String> {
    let Transfer { id, title, device, state, percent, note } = transfer;
    let note = note.map(|note| format!(" {note}")).unwrap_or_default();
    match state.as_str() {
        "done" => Ok(format!("{device} received {title}.{note}")),
        "running" => Ok(format!("{title} is on its way to {device}: {} percent.{note} Its transfer_id is {id}.", percent.unwrap_or(0))),
        "stopped" => Err(format!("{title} did not reach {device}.{note} The user can try again under Transfers in SendCopy.")),
        "cancelled" => Err(format!("The transfer of {title} to {device} was cancelled.{note}")),
        _ => Err(format!("{title} did not reach {device}.{note}")),
    }
}

fn optional<'a>(arguments: &'a Value, key: &str) -> Result<Option<&'a str>, String> {
    match &arguments[key] {
        Value::Null => Ok(None),
        Value::String(value) if !value.trim().is_empty() => Ok(Some(value)),
        _ => Err(format!("`{key}` must be a text that is not empty.")),
    }
}

fn required<'a>(arguments: &'a Value, key: &str) -> Result<&'a str, String> {
    optional(arguments, key)?.ok_or_else(|| format!("`{key}` is missing."))
}

/// An ID, or a name that only one device has. A wrong guess would send something private to the wrong device.
fn online<'a>(devices: &'a [Device], wanted: &str) -> Result<&'a Device, String> {
    let wanted = wanted.trim();
    let named = devices.iter().filter(|device| device.name.to_lowercase() == wanted.to_lowercase()).collect::<Vec<_>>();
    let device = match (devices.iter().find(|device| device.id == wanted), named.as_slice()) {
        (Some(device), _) => device,
        (None, [device]) => *device,
        (None, []) => return Err(format!("No device has the name or ID \"{wanted}\". Use list_devices.")),
        _ => return Err(format!("More than one device has the name \"{wanted}\". Use its ID from list_devices.")),
    };
    if device.online { Ok(device) } else { Err(format!("{} is offline. The user has to open SendCopy on it.", device.name)) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_device_is_never_guessed() {
        let device = |id: &str, name: &str, online| Device { id: id.into(), name: name.into(), platform: "ios".into(), online };
        let devices = [device("1", "Phone", true), device("2", "Pad", true), device("3", "pad", true), device("4", "Mac", false)];
        assert_eq!(online(&devices, " phone ").unwrap().id, "1");
        assert_eq!(online(&devices, "3").unwrap().id, "3");
        for wrong in ["Pad", "Pho", "Mac", ""] { assert!(online(&devices, wrong).is_err(), "{wrong}"); }
    }
}
