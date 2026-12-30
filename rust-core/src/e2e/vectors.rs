//! Known values that the core and the relay share: `rust-core/testdata/e2e-vectors.json`. The relay is written in Go and
//! has to judge signatures and the member log in exactly the same way. After a wanted change of the protocol, write the
//! file again with `UPDATE_VECTORS=1 cargo test --lib vectors`.
use super::codec::encode;
use super::keys::{Card, DeviceKey, DeviceSecret, SessionKeys};
use super::log::{Action, MemberLog};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use curve25519_dalek::{edwards::{CompressedEdwardsY, EdwardsPoint}, scalar::Scalar, traits::Identity};
use ed25519_dalek::SigningKey;
use serde_json::{json, Value};
use sha2::{Digest, Sha512};

const FILE: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/testdata/e2e-vectors.json");

fn b64(bytes: impl AsRef<[u8]>) -> String { STANDARD.encode(bytes) }
fn device(n: u8) -> DeviceSecret { DeviceSecret::from_seed(&[n; 32]) }

/// Signs with the identity point as R. Lenient checks accept that.
fn sign_with_small_r(secret: &SigningKey, message: &[u8]) -> Vec<u8> {
    let r = EdwardsPoint::identity().compress().to_bytes();
    let k = Scalar::from_bytes_mod_order_wide(&Sha512::new().chain_update(r).chain_update(secret.verifying_key().as_bytes()).chain_update(message).finalize().into());
    [r, (k * secret.to_scalar()).to_bytes()].concat()
}

fn signatures() -> Vec<Value> {
    let (secret, message) = (SigningKey::from_bytes(&[7; 32]), b"SendCopy".as_slice());
    let key = secret.verifying_key().to_bytes();
    let good = ed25519_dalek::Signer::sign(&secret, message).to_bytes().to_vec();
    // The same signature with S + L, which is the same number for a careless check.
    let mut high = good.clone();
    let order = [0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10u8];
    let mut carry = 0u16;
    for (byte, add) in high[32..].iter_mut().zip(order) { carry += u16::from(*byte) + u16::from(add); *byte = carry as u8; carry >>= 8; }
    let small_key = EdwardsPoint::identity().compress().to_bytes();
    let any = [small_key, [0; 32]].concat();
    let torsion = CompressedEdwardsY([0; 32]).decompress().expect("a point of order 4").compress().to_bytes();
    [("valid", key, good.clone(), message), ("another message", key, good, b"SendCopy!"), ("R of small order", key, sign_with_small_r(&secret, message), message),
     ("S too large", key, high, message), ("key of order 1", small_key, any.clone(), message), ("key of order 4", torsion, any, message)]
        .into_iter().map(|(name, key, signature, message)| json!({
            "name": name, "key": b64(key), "message": b64(message), "signature": b64(&signature),
            "valid": DeviceKey::parse(&key).and_then(|key| key.verify(message, &signature)).is_ok(),
        })).collect()
}

/// Bytes that are a usable key and bytes that are none: small and large y, with both signs. Among them are all encodings
/// of the points of small order, and numbers that belong to no point.
fn keys() -> Vec<Value> {
    let small = (0..24u8).map(|y| { let mut key = [0; 32]; key[0] = y; key });
    let large = (0..24u8).map(|y| { let mut key = [0xff; 32]; (key[0], key[31]) = (0xe0 + y, 0x7f); key });
    // Two of order 8.
    let eighth = ["26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05", "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a"]
        .map(|hex| std::array::from_fn(|at| u8::from_str_radix(&hex[2 * at..2 * at + 2], 16).unwrap()));
    small.chain(large).chain(eighth).flat_map(|key: [u8; 32]| { let mut other = key; other[31] ^= 0x80; [key, other] })
        .map(|key| json!({"key": b64(key), "valid": DeviceKey::parse(&key).is_ok()})).collect()
}

/// Each case is a log and a record that comes next. The members are those afterwards, or null if the record is refused.
fn logs() -> Vec<Value> {
    let nonce = |n: usize| [n as u8; 32];
    let mut log = MemberLog::open(&[MemberLog::empty().write(&device(1), Action::Create, &device(1).public(), nonce(0))]).unwrap();
    let mut cases = Vec::new();
    let mut step = |log: &mut MemberLog, name: &str, actor: u8, action: Action, subject: u8, expected: bool| {
        let record = log.write(&device(actor), action, &device(subject).public(), nonce(log.records().len()));
        let before: Vec<String> = log.records().iter().map(|record| b64(record.bytes())).collect();
        let is_valid = log.append(&record).is_ok();
        assert_eq!(is_valid, expected, "{name}");
        let members: Vec<String> = log.members().iter().map(|member| member.key.device_id()).collect();
        cases.push(json!({"name": name, "log": before, "record": b64(&record), "members": is_valid.then_some(members), "head": is_valid.then(|| b64(log.head()))}));
    };
    let add = |n: u8| Action::Add([n; 32]);
    step(&mut log, "a member adds", 1, add(12), 2, true);
    step(&mut log, "a stranger adds", 9, add(93), 3, false);
    step(&mut log, "a meeting is used again", 1, add(12), 3, false);
    step(&mut log, "a new member adds", 2, add(23), 3, true);
    step(&mut log, "a member meets again", 1, add(13), 3, true);
    step(&mut log, "undo of an add without effect", 1, Action::Undo([13; 32]), 3, false);
    step(&mut log, "a third generation", 3, add(34), 4, true);
    step(&mut log, "the group is full after this", 1, add(15), 5, true);
    step(&mut log, "a sixth member", 1, add(16), 6, false);
    step(&mut log, "a member removes itself", 1, Action::Remove, 1, false);
    step(&mut log, "somebody else leaves", 1, Action::Leave, 2, false);
    step(&mut log, "a member leaves", 3, Action::Leave, 3, true);
    step(&mut log, "undo by a device that would go too", 4, Action::Undo([12; 32]), 2, false);
    step(&mut log, "undo with the wrong device", 1, Action::Undo([12; 32]), 4, false);
    step(&mut log, "undo removes also those behind a device that left", 1, Action::Undo([12; 32]), 2, true);
    step(&mut log, "undo without anybody left", 1, Action::Undo([12; 32]), 2, false);
    step(&mut log, "a removed device adds", 2, add(26), 6, false);
    step(&mut log, "a member removes", 5, Action::Remove, 1, true);
    step(&mut log, "a second beginning", 5, Action::Create, 5, false);
    step(&mut log, "the last member leaves", 5, Action::Leave, 5, true);
    step(&mut log, "nobody is left", 5, add(51), 1, false);
    cases
}

fn vectors() -> Value {
    let secret = device(1);
    let card = Card::create(&secret, "MacBook Pro", "macos", 1).unwrap();
    json!({
        "encoding": {"name": "sample", "fields": [b64("ab"), b64(""), b64("c")], "bytes": b64(encode("sample", &[b"ab", b"", b"c"]))},
        "device": {"seed": b64([1; 32]), "publicKey": b64(secret.public().bytes()), "deviceId": secret.public().device_id(), "card": b64(card.bytes())},
        "login": {"origin": "wss://relay.example", "challenge": "challenge", "publicKey": b64(secret.public().bytes()), "signature": b64(secret.login("wss://relay.example", "challenge"))},
        "session": b64(SessionKeys::announce_as(&secret, [9; 32], 7).bytes()),
        "keys": keys(),
        "signatures": signatures(),
        "logs": logs(),
    })
}

#[test]
fn the_shared_values_are_unchanged() {
    let now = serde_json::to_string_pretty(&vectors()).unwrap() + "\n";
    if std::env::var_os("UPDATE_VECTORS").is_some() {
        std::fs::create_dir_all(std::path::Path::new(FILE).parent().unwrap()).unwrap();
        std::fs::write(FILE, &now).unwrap();
    }
    assert!(std::fs::read_to_string(FILE).unwrap() == now, "the protocol changed; see the comment at the top of this file");
}

#[test]
fn only_one_of_the_signatures_is_valid() {
    let valid: Vec<Value> = signatures().into_iter().filter(|case| case["valid"] == true).map(|case| case["name"].clone()).collect();
    assert_eq!(valid, ["valid"]);
}
