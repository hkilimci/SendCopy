use crate::{Error, Result};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use ed25519_dalek::{Signer, SigningKey};
use hmac::{Hmac, Mac};
use rand_core::OsRng;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::Sha256;
use zeroize::Zeroizing;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo {
    pub device_id: String,
    pub device_name: String,
    pub platform: String,
}

impl DeviceInfo {
    pub fn new(id: impl Into<String>, name: impl Into<String>, platform: impl Into<String>) -> Result<Self> {
        let info = Self {
            device_id: id.into(),
            device_name: name.into(),
            platform: platform.into(),
        };
        info.validate()?;
        Ok(info)
    }

    fn validate(&self) -> Result<()> {
        if self.device_id.trim().is_empty() || self.device_id.len() > 128
            || self.device_name.trim().is_empty() || self.device_name.len() > 255
            || self.platform.trim().is_empty() || self.platform.len() > 64
        {
            return Err(Error::Invalid("invalid device identity fields".into()));
        }
        Ok(())
    }
}

/// The relay of SendCopy. Its devices signed in with the seed itself before each
/// relay got a key of its own, and the relay binds a device to its first key for
/// good. If this relay gets another address, add that one here.
const FIRST_RELAYS: [&str; 2] = ["wss://sendcopy-production.up.railway.app", "wss://relay.sendcopy.cc"];

/// The embedding app owns the seed and must store it in OS secure storage.
/// This type intentionally provides neither Debug nor serialization.
#[derive(Clone)]
pub struct Identity {
    info: DeviceInfo,
    key: SigningKey,
}

impl Identity {
    pub fn from_seed(info: DeviceInfo, seed: &[u8; 32]) -> Result<Self> {
        info.validate()?;
        Ok(Self { info, key: SigningKey::from_bytes(seed) })
    }

    /// Returns a fresh private seed for the host to persist securely.
    /// Do not regenerate this seed on every launch for an existing device ID.
    pub fn generate_seed() -> [u8; 32] {
        SigningKey::generate(&mut OsRng).to_bytes()
    }

    pub fn info(&self) -> &DeviceInfo {
        &self.info
    }

    pub(crate) fn update_info(&mut self, info: DeviceInfo) { self.info = info; }

    /// The same device with the key that it uses only on this relay. The signature
    /// of a sign-in does not name its relay. With one key for all of them, a relay
    /// could forward the challenge of another one and sign in there as this device.
    pub(crate) fn for_relay(&self, origin: &str) -> Self {
        if FIRST_RELAYS.contains(&origin) { return self.clone(); }
        let seed = Zeroizing::new(self.key.to_bytes());
        let mut mac = Hmac::<Sha256>::new_from_slice(&*seed).expect("HMAC accepts these keys");
        mac.update(b"SendCopy device key v1\n");
        mac.update(origin.as_bytes());
        let seed: Zeroizing<[u8; 32]> = Zeroizing::new(mac.finalize().into_bytes().into());
        Self { info: self.info.clone(), key: SigningKey::from_bytes(&seed) }
    }

    pub fn public_key_base64(&self) -> String {
        STANDARD.encode(self.key.verifying_key().as_bytes())
    }

    pub(crate) fn challenge_response(&self, challenge: &str) -> Result<Value> {
        if challenge.is_empty() || challenge.len() > 4096 {
            return Err(Error::Protocol("invalid authentication challenge".into()));
        }
        let signature = self.key.sign(challenge.as_bytes());
        Ok(json!({
            "deviceId": self.info.device_id,
            "deviceInfo": self.info,
            "publicKey": self.public_key_base64(),
            "signature": STANDARD.encode(signature.to_bytes()),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::{Signature, Verifier, VerifyingKey};

    #[test]
    fn signs_exact_utf8_challenge_with_existing_identity() {
        let info = DeviceInfo::new("test-id", "Test", "windows").unwrap();
        let identity = Identity::from_seed(info, &[7; 32]).unwrap();
        let response = identity.challenge_response("challenge-✓").unwrap();
        let pk: [u8; 32] = STANDARD.decode(response["publicKey"].as_str().unwrap())
            .unwrap().try_into().unwrap();
        let sig: [u8; 64] = STANDARD.decode(response["signature"].as_str().unwrap())
            .unwrap().try_into().unwrap();
        VerifyingKey::from_bytes(&pk).unwrap()
            .verify("challenge-✓".as_bytes(), &Signature::from_bytes(&sig)).unwrap();
        assert_eq!(response["deviceId"], "test-id");
        assert_eq!(response["deviceInfo"]["platform"], "windows");
    }

    #[test]
    fn each_relay_gets_its_own_key() {
        let identity = Identity::from_seed(DeviceInfo::new("id", "Test", "macos").unwrap(), &[7; 32]).unwrap();
        let key = |origin| identity.for_relay(origin).public_key_base64();
        // These must never change, because each relay remembers the key of a device.
        assert_eq!(key("wss://sendcopy-production.up.railway.app"), identity.public_key_base64());
        assert_eq!(key("wss://relay.sendcopy.cc"), identity.public_key_base64());
        assert_eq!(key("wss://relay.example"), "4kdI4YO6GvfuEOweXGUgwzegyMMlMiRwSsyna7OQmDg=");
        let mut keys = vec![identity.public_key_base64(), key("wss://relay.example"), key("wss://relay.example:8443"), key("wss://other.example"), key("loopback")];
        keys.sort();
        keys.dedup();
        assert_eq!(keys.len(), 5);
        assert_eq!(identity.for_relay("wss://relay.example").info(), identity.info());
    }
}
