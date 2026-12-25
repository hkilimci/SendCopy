use std::time::Duration;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum Error {
    #[error("invalid input: {0}")]
    Invalid(String),
    #[error("protocol error: {0}")]
    Protocol(String),
    #[error("transport error: {0}")]
    Transport(String),
    #[error("request or event timed out: {0}")]
    Timeout(String),
    /// The relay or the other device refused. `reason` is a stable code for
    /// programs, `message` is for people.
    #[error("{message}")]
    Rejected { reason: String, message: String },
    /// The same request will succeed after the given time.
    #[error("{message}")]
    RetryLater { reason: String, message: String, after: Duration },
    #[error("connection closed")]
    Disconnected,
    #[error("another operation is using this resource")]
    Busy,
    #[error("file integrity check failed: {0}")]
    Integrity(String),
    #[error("delivery could not be confirmed for transfer {0}")]
    DeliveryUnknown(String),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

impl Error {
    pub(crate) fn rejected(reason: &str, message: impl Into<String>) -> Self {
        Self::Rejected { reason: reason.into(), message: message.into() }
    }
    /// The stable refusal code, if the relay or the other device refused.
    pub fn reason(&self) -> Option<&str> {
        match self {
            Self::Rejected { reason, .. } | Self::RetryLater { reason, .. } => Some(reason),
            _ => None,
        }
    }
}

pub type Result<T> = std::result::Result<T, Error>;
