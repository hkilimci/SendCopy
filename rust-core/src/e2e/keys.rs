//! Identity keys, cards, and the session keys that content is sealed to.
use super::codec::{self, array, broken, decode, encode, hash, join, number, split, text, Hash};
use crate::{Error, Result};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use hmac::{Hmac, Mac};
use hpke::{kem::X25519HkdfSha256, Deserializable, Kem, Serializable};
use sha2::Sha256;
use std::{collections::HashSet, fmt, time::{Duration, Instant}};
use uuid::Uuid;
use zeroize::Zeroizing;

pub(crate) type SessionSecret = <X25519HkdfSha256 as Kem>::PrivateKey;

/// The public identity key of a device. Every value of this type is a usable key.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct DeviceKey([u8; 32]);

impl DeviceKey {
    pub fn parse(bytes: &[u8]) -> Result<Self> {
        let key = VerifyingKey::from_bytes(&array(bytes)?).map_err(|_| broken("invalid device key"))?;
        // Anybody can sign for a key of small order.
        if key.is_weak() { return Err(broken("invalid device key")); }
        Ok(Self(key.to_bytes()))
    }

    pub fn bytes(&self) -> &[u8; 32] { &self.0 }

    /// The name of the device for the relay. It gives no trust, only this key does.
    pub fn device_id(&self) -> String {
        let digest = hash(&encode("device-id", &[&self.0]));
        Uuid::from_bytes(array(&digest[..16]).expect("16 bytes")).to_string()
    }

    pub(crate) fn verify(&self, message: &[u8], signature: &[u8]) -> Result<()> {
        let signature = Signature::from_bytes(&array(signature)?);
        VerifyingKey::from_bytes(&self.0).and_then(|key| key.verify_strict(message, &signature))
            .map_err(|_| broken("invalid signature"))
    }
}

impl fmt::Debug for DeviceKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "DeviceKey({})", self.device_id()) }
}

/// The private identity of this device. It has neither Debug nor a way to read the key.
pub struct DeviceSecret(SigningKey);

impl DeviceSecret {
    pub fn from_seed(seed: &[u8; 32]) -> Self {
        let mut mac = Hmac::<Sha256>::new_from_slice(seed).expect("HMAC accepts these keys");
        mac.update(&encode("identity", &[]));
        let key: Zeroizing<[u8; 32]> = Zeroizing::new(mac.finalize().into_bytes().into());
        Self(SigningKey::from_bytes(&key))
    }

    pub fn public(&self) -> DeviceKey { DeviceKey(self.0.verifying_key().to_bytes()) }

    pub(crate) fn sign(&self, message: &[u8]) -> [u8; 64] { self.0.sign(message).to_bytes() }

    /// A signed object of the protocol: the content and its signature.
    pub(crate) fn sign_object(&self, content: &[u8]) -> Vec<u8> { join(&[content, &self.sign(content)]) }

    /// Answers the challenge of the relay with this origin. Another relay cannot use the answer.
    pub fn login(&self, origin: &str, challenge: &str) -> [u8; 64] {
        self.sign(&encode("relay-login", &[origin.as_bytes(), challenge.as_bytes()]))
    }
}

/// Name and platform of a device, signed by itself.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Card {
    pub key: DeviceKey,
    pub name: String,
    pub platform: String,
    /// The card with the highest version counts.
    pub version: u64,
    bytes: Vec<u8>,
}

impl Card {
    pub fn create(secret: &DeviceSecret, name: &str, platform: &str, version: u64) -> Result<Self> {
        let key = secret.public();
        let content = encode("card", &[key.bytes(), name.as_bytes(), platform.as_bytes(), &version.to_be_bytes()]);
        Self::open(&secret.sign_object(&content))
    }

    pub fn open(bytes: &[u8]) -> Result<Self> {
        let [content, signature] = split(bytes)?;
        let [key, name, platform, version] = decode("card", content)?;
        let key = DeviceKey::parse(key)?;
        key.verify(content, signature)?;
        Ok(Self { key, name: label(name, 255)?, platform: label(platform, 64)?, version: number(version)?, bytes: bytes.to_vec() })
    }

    pub fn bytes(&self) -> &[u8] { &self.bytes }
}

fn label(field: &[u8], longest: usize) -> Result<String> {
    let label = text(field)?;
    if label.trim().is_empty() || label.len() > longest || label.chars().any(char::is_control) {
        return Err(Error::Invalid("invalid device name or platform".into()));
    }
    Ok(label.to_owned())
}

/// The key that a device wants content for it to be sealed to now.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Announcement {
    pub key: DeviceKey,
    pub session: [u8; 32],
    /// The announcement with the highest counter counts.
    pub counter: u64,
    bytes: Vec<u8>,
}

impl Announcement {
    pub fn open(bytes: &[u8]) -> Result<Self> {
        let [content, signature] = split(bytes)?;
        let [key, session, counter] = decode("session", content)?;
        let key = DeviceKey::parse(key)?;
        key.verify(content, signature)?;
        Ok(Self { key, session: array(session)?, counter: number(counter)?, bytes: bytes.to_vec() })
    }

    pub fn bytes(&self) -> &[u8] { &self.bytes }
}

struct Session {
    secret: SessionSecret,
    public: [u8; 32],
    since: Instant,
    /// When another key took its place.
    replaced: Option<Instant>,
    seen: HashSet<[u8; 16]>,
}

/// The session keys of this device. They live only in memory, so nobody can open old content later.
pub struct SessionKeys(Vec<Session>);

impl SessionKeys {
    pub const LONGEST: Duration = Duration::from_secs(24 * 60 * 60);
    /// Messages on their way still use the key before.
    pub const GRACE: Duration = Duration::from_secs(10 * 60);
    pub const MOST_MESSAGES: usize = 100_000;

    pub fn new(now: Instant) -> Self { Self(vec![Session::new(now)]) }

    /// Changes the key when it is time. True means that the device has to announce the new one.
    pub fn refresh(&mut self, now: Instant) -> bool {
        self.0.retain(|session| session.replaced.is_none_or(|at| now.duration_since(at) < Self::GRACE));
        let current = self.0.last_mut().expect("there is always a key");
        if now.duration_since(current.since) < Self::LONGEST && current.seen.len() < Self::MOST_MESSAGES { return false; }
        current.replaced = Some(now);
        self.0.push(Session::new(now));
        true
    }

    /// `counter` is larger than every counter before, also of earlier starts, so the app has stored it already.
    pub fn announce(&self, secret: &DeviceSecret, counter: u64) -> Announcement {
        Self::announce_as(secret, self.0.last().expect("there is always a key").public, counter)
    }

    pub(super) fn announce_as(secret: &DeviceSecret, session: [u8; 32], counter: u64) -> Announcement {
        let key = secret.public();
        let bytes = secret.sign_object(&encode("session", &[key.bytes(), &session, &counter.to_be_bytes()]));
        Announcement { key, session, counter, bytes }
    }

    pub(crate) fn secret(&self, public: &[u8; 32], now: Instant) -> Option<&SessionSecret> { self.find(public, now).map(|at| &self.0[at].secret) }

    /// False if this message arrived before.
    pub(crate) fn remember(&mut self, public: &[u8; 32], id: [u8; 16], now: Instant) -> bool {
        self.find(public, now).is_some_and(|at| self.0[at].seen.insert(id))
    }

    fn find(&self, public: &[u8; 32], now: Instant) -> Option<usize> {
        self.0.iter().position(|session| session.public == *public
            && session.replaced.is_none_or(|at| now.duration_since(at) < Self::GRACE))
    }
}

impl Session {
    fn new(now: Instant) -> Self {
        let (secret, public) = X25519HkdfSha256::gen_keypair();
        Self { secret, public: public.to_bytes().into(), since: now, replaced: None, seen: HashSet::new() }
    }
}

/// The next counter of a session announcement. A clock that goes back does not make it smaller.
pub fn next_counter(now_ms: u64, stored: u64) -> u64 { now_ms.max(stored.saturating_add(1)) }

pub(crate) fn session_key(bytes: &[u8; 32]) -> Result<<X25519HkdfSha256 as Kem>::PublicKey> {
    <X25519HkdfSha256 as Kem>::PublicKey::from_bytes(bytes).map_err(|_| broken("invalid session key"))
}

/// The hash that names a signed object, for example a record of the member log.
pub fn object_hash(name: &str, object: &[u8]) -> Hash { codec::hash(&encode(name, &[object])) }

#[cfg(test)]
mod tests {
    use super::*;

    fn device(n: u8) -> DeviceSecret { DeviceSecret::from_seed(&[n; 32]) }

    #[test]
    fn the_id_follows_from_the_key() {
        assert_eq!(device(1).public().device_id(), device(1).public().device_id());
        assert_ne!(device(1).public().device_id(), device(2).public().device_id());
        assert!(Uuid::parse_str(&device(1).public().device_id()).is_ok());
    }

    /// Everybody can sign for these keys, so one message would have many "senders".
    #[test]
    fn refuses_keys_of_small_order() {
        let mut identity = [0; 32];
        identity[0] = 1;
        assert!(DeviceKey::parse(&identity).is_err() && DeviceKey::parse(&[0; 32]).is_err());
        assert!(DeviceKey::parse(&[1; 31]).is_err());
    }

    /// Go and the lenient check accept this signature, so relay and devices would disagree about a record.
    #[test]
    fn refuses_a_signature_with_small_r() {
        use curve25519_dalek::{edwards::EdwardsPoint, scalar::Scalar, traits::Identity};
        use sha2::{Digest, Sha512};
        let secret = SigningKey::from_bytes(&[7; 32]);
        let (r, message) = (EdwardsPoint::identity().compress().to_bytes(), b"record");
        let k = Scalar::from_bytes_mod_order_wide(&Sha512::new().chain_update(r).chain_update(secret.verifying_key().as_bytes()).chain_update(message).finalize().into());
        let signature = [r, (k * secret.to_scalar()).to_bytes()].concat();
        assert!(ed25519_dalek::Verifier::verify(&secret.verifying_key(), message, &Signature::from_slice(&signature).unwrap()).is_ok());
        assert!(DeviceKey(secret.verifying_key().to_bytes()).verify(message, &signature).is_err());
    }

    #[test]
    fn a_card_is_only_valid_unchanged() {
        let card = Card::create(&device(1), "Pixel 5", "android", 3).unwrap();
        assert_eq!(Card::open(card.bytes()).unwrap(), card);
        for at in 0..card.bytes().len() {
            let mut bytes = card.bytes().to_vec();
            bytes[at] ^= 1;
            assert!(Card::open(&bytes).is_err(), "byte {at}");
        }
        assert!(Card::open(&[card.bytes(), b"x"].concat()).is_err(), "bytes left over");
        assert!(Card::create(&device(1), " ", "android", 1).is_err() && Card::create(&device(1), "a\nb", "android", 1).is_err());
    }

    /// A card, an announcement and a login must never stand in for each other.
    #[test]
    fn a_signature_has_one_purpose() {
        let secret = device(1);
        let card = Card::create(&secret, "Mac", "macos", 1).unwrap();
        assert!(Announcement::open(card.bytes()).is_err());
        let login = secret.login("wss://a.example", "challenge");
        assert!(secret.public().verify(&encode("relay-login", &[b"wss://b.example", b"challenge"]), &login).is_err());
        assert!(secret.public().verify(&encode("relay-login", &[b"wss://a.example", b"challenge"]), &login).is_ok());
    }

    #[test]
    fn a_session_key_changes_and_the_old_one_stays_for_a_while() {
        let start = Instant::now();
        let mut keys = SessionKeys::new(start);
        let first = keys.announce(&device(1), 1);
        assert_eq!(Announcement::open(first.bytes()).unwrap(), first);
        assert!(!keys.refresh(start + SessionKeys::LONGEST - Duration::from_secs(1)));
        let later = start + SessionKeys::LONGEST;
        assert!(keys.refresh(later));
        assert_ne!(keys.announce(&device(1), 2).session, first.session);
        assert!(keys.secret(&first.session, later + SessionKeys::GRACE - Duration::from_secs(1)).is_some());
        assert!(keys.secret(&first.session, later + SessionKeys::GRACE).is_none());
        keys.refresh(later + SessionKeys::GRACE);
        assert_eq!(keys.0.len(), 1, "the old key is gone from memory");
    }

    #[test]
    fn the_counter_survives_a_wrong_clock() {
        assert_eq!(next_counter(1_000, 5), 1_000);
        assert_eq!(next_counter(1_000, 2_051_222_400_000), 2_051_222_400_001);
    }
}
