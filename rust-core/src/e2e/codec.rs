//! The one encoding of everything that is signed, hashed or sealed. Each field has its length in front, and each
//! value starts with its name, so no value can be read as another one.
use crate::{Error, Result};
use sha2::{Digest, Sha256};

const PREFIX: &str = "sendcopy/e2e/1/";

pub type Hash = [u8; 32];

pub(crate) fn broken(what: &str) -> Error { Error::Protocol(format!("encrypted content: {what}")) }

/// The fields one after the other, each with its length in front.
pub fn join(fields: &[&[u8]]) -> Vec<u8> {
    let mut out = Vec::with_capacity(fields.iter().map(|field| field.len() + 4).sum());
    for field in fields {
        out.extend(u32::try_from(field.len()).expect("a field is shorter than 4 GiB").to_be_bytes());
        out.extend(*field);
    }
    out
}

/// Reads exactly `N` fields. Fewer, more, or bytes that are left over are an error.
pub fn split<const N: usize>(bytes: &[u8]) -> Result<[&[u8]; N]> { list(bytes)?.try_into().map_err(|_| broken("wrong number of fields")) }

/// All fields of a list, however many there are.
pub fn list(mut bytes: &[u8]) -> Result<Vec<&[u8]>> {
    let mut fields = Vec::new();
    while !bytes.is_empty() {
        let (length, rest) = bytes.split_first_chunk::<4>().ok_or_else(|| broken("a field is missing"))?;
        let (field, rest) = rest.split_at_checked(u32::from_be_bytes(*length) as usize).ok_or_else(|| broken("a field is too short"))?;
        fields.push(field);
        bytes = rest;
    }
    Ok(fields)
}

/// `T(name, …)` of the protocol.
pub fn encode(name: &str, fields: &[&[u8]]) -> Vec<u8> {
    let name = format!("{PREFIX}{name}");
    let mut all = Vec::with_capacity(fields.len() + 1);
    all.push(name.as_bytes());
    all.extend(fields);
    join(&all)
}

/// The `N` fields of `T(name, …)`.
pub fn decode<'a, const N: usize>(name: &str, bytes: &'a [u8]) -> Result<[&'a [u8]; N]> {
    let (length, rest) = bytes.split_first_chunk::<4>().ok_or_else(|| broken("the name is missing"))?;
    let length = u32::from_be_bytes(*length) as usize;
    let expected = PREFIX.len() + name.len();
    if length != expected || rest.len() < expected || &rest[..PREFIX.len()] != PREFIX.as_bytes()
        || &rest[PREFIX.len()..expected] != name.as_bytes() {
        return Err(broken("unexpected name"));
    }
    split(&rest[expected..])
}

pub fn array<const N: usize>(field: &[u8]) -> Result<[u8; N]> { field.try_into().map_err(|_| broken("wrong length")) }

pub fn number(field: &[u8]) -> Result<u64> { Ok(u64::from_be_bytes(array(field)?)) }

pub fn text(field: &[u8]) -> Result<&str> { std::str::from_utf8(field).map_err(|_| broken("invalid text")) }

pub fn hash(bytes: &[u8]) -> Hash { Sha256::digest(bytes).into() }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn known_bytes() {
        assert_eq!(encode("x", &[b"ab", b""]), b"\0\0\0\x10sendcopy/e2e/1/x\0\0\0\x02ab\0\0\0\0");
    }

    #[test]
    fn fields_come_back() {
        let bytes = encode("sample", &[b"one", b"", &7u64.to_be_bytes()]);
        let [one, empty, seven] = decode::<3>("sample", &bytes).unwrap();
        assert_eq!((one, empty, number(seven).unwrap()), (&b"one"[..], &b""[..], 7));
    }

    #[test]
    fn refuses_everything_else() {
        let bytes = encode("sample", &[b"one", b"two"]);
        assert!(decode::<2>("samples", &bytes).is_err() && decode::<2>("sampl", &bytes).is_err(), "another name");
        assert!(decode::<1>("sample", &bytes).is_err() && decode::<3>("sample", &bytes).is_err(), "another count");
        assert!(decode::<2>("sample", &[&bytes[..], b"\0"].concat()).is_err(), "bytes left over");
        for end in 0..bytes.len() { assert!(decode::<2>("sample", &bytes[..end]).is_err(), "cut at {end}"); }
        assert!(split::<1>(&[0xff, 0xff, 0xff, 0xff, 1]).is_err(), "a length beyond the end");
        assert!(number(b"1234567").is_err() && text(&[0xff]).is_err());
    }

    /// Moving a byte from one field to the next one must change the bytes.
    #[test]
    fn borders_count() { assert_ne!(encode("sample", &[b"ab", b"c"]), encode("sample", &[b"a", b"bc"])); }
}
