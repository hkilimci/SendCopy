//! Transport-independent public file models. All file operations use V2.
use serde::Serialize;
use serde_json::{json, Value};
use std::path::PathBuf;

#[derive(Clone, Debug)]
pub enum FileRoute {
    Paired { target_device_id: String },
    Known { target_device_id: String },
    OneTime { target_device_id: String, code: String },
}

impl FileRoute {
    pub(crate) fn target(&self) -> &str {
        match self {
            Self::Paired { target_device_id } | Self::Known { target_device_id } |
            Self::OneTime { target_device_id, .. } => target_device_id,
        }
    }
    pub(crate) fn name(&self) -> &'static str {
        match self {Self::Paired{..}=>"paired",Self::Known{..}=>"known",Self::OneTime{..}=>"one-time"}
    }
    pub(crate) fn add_fields(&self,payload:&mut Value) {
        payload["targetDeviceId"]=json!(self.target());
        payload["route"]=json!(self.name());
        if let Self::OneTime{code,..}=self {payload["oneTimeCode"]=json!(code);}
    }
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
    pub file_size: u64,
    pub sha256: String,
    pub confirmation: Confirmation,
    pub transport: TransferTransport,
}
