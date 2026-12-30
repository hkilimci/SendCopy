//! Files: what an offer says, the encrypted chunks, the direct connection and the receipt.
use super::codec::{array, broken, decode, encode, hash, join, list, number, split, text, Hash};
use super::keys::{DeviceKey, DeviceSecret};
use super::random;
use crate::{lan::private_address, Error, Result, CHUNK_SIZE, MAX_FILE_SIZE};
use chacha20poly1305::{aead::{Aead, Payload}, Key, KeyInit, XChaCha20Poly1305, XNonce};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use sha2::Sha256;
use std::net::SocketAddrV4;
use uuid::Uuid;
use zeroize::Zeroizing;

const NONCE: usize = 24;
/// What a chunk is longer than its part of the file.
pub const CHUNK_OVERHEAD: usize = NONCE + 16;
pub const MOST_ADDRESSES: usize = 8;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Content { File, Clipboard }

impl Content {
    pub fn name(self) -> &'static str { match self { Self::File => "file", Self::Clipboard => "clipboard" } }

    pub fn parse(name: &str) -> Result<Self> {
        match name { "file" => Ok(Self::File), "clipboard" => Ok(Self::Clipboard), _ => Err(Error::Invalid("unknown content".into())) }
    }
}

/// Everything about a file that the relay does not know, with the key of its chunks. Both devices keep it in their
/// encrypted list of transfers until the transfer is over.
#[derive(Clone, PartialEq, Eq)]
pub struct Offer {
    pub transfer: String,
    /// It comes from the other device. An app must not use it as a path.
    pub name: String,
    pub media_type: String,
    pub content: Content,
    pub size: u64,
    pub sha256: Hash,
    key: Zeroizing<[u8; 32]>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileResult { Received, Failed }

impl FileResult { fn name(self) -> &'static [u8] { match self { Self::Received => b"received", Self::Failed => b"failed" } } }

/// Where the sender waits for a direct connection.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LanOffer { pub lease: [u8; 16], pub addresses: Vec<SocketAddrV4> }

impl Offer {
    pub fn new(name: &str, media_type: &str, content: Content, size: u64, sha256: Hash) -> Result<Self> {
        Self::with_id(&Uuid::new_v4().to_string(), name, media_type, content, size, sha256)
    }

    /// The app chooses the ID, so that it can continue the transfer after an interruption.
    pub fn with_id(id: &str, name: &str, media_type: &str, content: Content, size: u64, sha256: Hash) -> Result<Self> {
        Self { transfer: id.into(), name: name.into(), media_type: media_type.into(), content, size, sha256, key: Zeroizing::new(random()) }.check()
    }

    fn check(self) -> Result<Self> {
        let is_id = Uuid::parse_str(&self.transfer).is_ok_and(|id| id.to_string() == self.transfer);
        if !is_id || self.name.is_empty() || self.name.len() > 255 || self.media_type.len() > 255 || self.size == 0 || self.size > MAX_FILE_SIZE {
            return Err(Error::Invalid("invalid offer".into()));
        }
        Ok(self)
    }

    /// The offer body. It goes only into a sealed message and the encrypted list of transfers.
    pub fn body(&self) -> Vec<u8> {
        encode("offer", &[
            self.transfer.as_bytes(), self.name.as_bytes(), self.media_type.as_bytes(),
            self.content.name().as_bytes(),
            &self.size.to_be_bytes(), &self.sha256, &*self.key,
        ])
    }

    pub fn open(body: &[u8]) -> Result<Self> {
        let [transfer, name, media_type, content, size, sha256, key] = decode("offer", body)?;
        Self {
            transfer: text(transfer)?.into(), name: text(name)?.into(), media_type: text(media_type)?.into(),
            content: Content::parse(text(content)?)?,
            size: number(size)?, sha256: array(sha256)?, key: Zeroizing::new(array(key)?),
        }.check()
    }

    pub fn chunk_count(&self) -> u64 { self.size.div_ceil(CHUNK_SIZE as u64) }

    /// The length of this part of the file. Zero after the end.
    pub fn chunk_len(&self, index: u64) -> usize {
        let start = index.saturating_mul(CHUNK_SIZE as u64);
        self.size.saturating_sub(start).min(CHUNK_SIZE as u64) as usize
    }

    /// The keys for all chunks of this file. Making it once is faster than for each chunk.
    pub fn chunks(&self) -> Chunks<'_> { Chunks { offer: self, cipher: cipher(&self.derive("chunk-key")) } }

    fn derive(&self, use_for: &str) -> Zeroizing<[u8; 32]> {
        let mut key = Zeroizing::new([0; 32]);
        Hkdf::<Sha256>::new(None, &*self.key).expand(&encode(use_for, &[]), &mut *key).expect("32 bytes are a valid length");
        key
    }

    pub fn seal_lan(&self, lan: &LanOffer) -> Result<Vec<u8>> {
        if lan.addresses.is_empty() || lan.addresses.len() > MOST_ADDRESSES { return Err(Error::Invalid("invalid direct addresses".into())); }
        let addresses: Vec<String> = lan.addresses.iter().map(ToString::to_string).collect();
        let addresses = join(&addresses.iter().map(String::as_bytes).collect::<Vec<_>>());
        lock(&cipher(&self.derive("lan-offer-key")), &encode("lan-offer", &[&lan.lease, &addresses]), self.transfer.as_bytes())
    }

    pub fn open_lan(&self, bytes: &[u8]) -> Result<LanOffer> {
        let content = unlock(&cipher(&self.derive("lan-offer-key")), bytes, self.transfer.as_bytes())?;
        let [lease, addresses] = decode("lan-offer", &content)?;
        // Only private ones. Otherwise the sender could make this device call any computer of the internet.
        let addresses = list(addresses)?.into_iter().map(|address| private_address(text(address)?)).collect::<Result<Vec<_>>>()?;
        if addresses.is_empty() || addresses.len() > MOST_ADDRESSES { return Err(broken("invalid number of addresses")); }
        Ok(LanOffer { lease: array(lease)?, addresses })
    }

    /// Proves on the direct connection that the receiver has the offer. The sender takes each nonce once.
    pub fn lan_request(&self, lease: &[u8; 16], index: u64, nonce: &[u8; 32]) -> [u8; 32] { self.lan_mac(lease, index, nonce).finalize().into_bytes().into() }

    pub fn check_lan_request(&self, lease: &[u8; 16], index: u64, nonce: &[u8; 32], mac: &[u8]) -> Result<()> {
        self.lan_mac(lease, index, nonce).verify_slice(mac).map_err(|_| broken("invalid direct request"))
    }

    fn lan_mac(&self, lease: &[u8; 16], index: u64, nonce: &[u8; 32]) -> Hmac<Sha256> {
        Hmac::<Sha256>::new_from_slice(&*self.derive("lan-key")).expect("HMAC accepts these keys")
            .chain_update(encode("lan-request", &[self.transfer.as_bytes(), lease, &index.to_be_bytes(), nonce]))
    }

    /// The last word of the receiver. Its hash covers the key, so it tells the relay nothing about the file.
    pub fn receipt(&self, receiver: &DeviceSecret, result: FileResult) -> Vec<u8> {
        receiver.sign_object(&encode("file-receipt", &[self.transfer.as_bytes(), &hash(&self.body()), result.name()]))
    }

    pub fn check_receipt(&self, receiver: &DeviceKey, receipt: &[u8]) -> Result<FileResult> {
        let [content, signature] = split(receipt)?;
        receiver.verify(content, signature)?;
        let [transfer, body, result] = decode("file-receipt", content)?;
        if transfer != self.transfer.as_bytes() || body != hash(&self.body()) { return Err(broken("a receipt for another file")); }
        [FileResult::Received, FileResult::Failed].into_iter().find(|known| known.name() == result).ok_or_else(|| broken("unknown result"))
    }
}

/// Encrypts and opens the chunks of one file.
pub struct Chunks<'a> { offer: &'a Offer, cipher: XChaCha20Poly1305 }

impl Chunks<'_> {
    pub fn seal(&self, index: u64, part: &[u8]) -> Result<Vec<u8>> {
        // The file changed on the disk while it was sent.
        if part.is_empty() || part.len() != self.offer.chunk_len(index) { return Err(Error::Integrity("the file has another size now".into())); }
        lock(&self.cipher, part, &self.place(index))
    }

    pub fn open(&self, index: u64, chunk: &[u8]) -> Result<Vec<u8>> {
        let damaged = || Error::Integrity(format!("chunk {index} is damaged"));
        let length = self.offer.chunk_len(index);
        if length == 0 || chunk.len() != length + CHUNK_OVERHEAD { return Err(damaged()); }
        unlock(&self.cipher, chunk, &self.place(index)).map_err(|_| damaged())
    }

    fn place(&self, index: u64) -> Vec<u8> {
        encode("chunk", &[self.offer.transfer.as_bytes(), &index.to_be_bytes(), &self.offer.chunk_count().to_be_bytes()])
    }
}

pub(crate) fn cipher(key: &[u8; 32]) -> XChaCha20Poly1305 { XChaCha20Poly1305::new(&Key::from(*key)) }

/// The nonce is random each time, because the same place can hold other bytes after the file changed.
pub(crate) fn lock(cipher: &XChaCha20Poly1305, content: &[u8], about: &[u8]) -> Result<Vec<u8>> {
    let nonce: [u8; NONCE] = random();
    let sealed = cipher.encrypt(&XNonce::from(nonce), Payload { msg: content, aad: about }).map_err(|_| broken("cannot encrypt"))?;
    Ok([&nonce[..], &sealed].concat())
}

pub(crate) fn unlock(cipher: &XChaCha20Poly1305, bytes: &[u8], about: &[u8]) -> Result<Vec<u8>> {
    let (nonce, sealed) = bytes.split_first_chunk::<NONCE>().ok_or_else(|| broken("too short"))?;
    cipher.decrypt(&XNonce::from(*nonce), Payload { msg: sealed, aad: about }).map_err(|_| broken("cannot decrypt"))
}

#[cfg(test)]
mod tests {
    use super::*;

    const SIZE: usize = 2 * CHUNK_SIZE + 100;

    fn file() -> Vec<u8> { (0..SIZE).map(|n| (n % 251) as u8).collect() }
    fn offer() -> Offer { Offer::new("Rapor.pdf", "application/pdf", Content::File, SIZE as u64, hash(&file())).unwrap() }
    fn part(index: usize) -> Vec<u8> { file()[index * CHUNK_SIZE..SIZE.min((index + 1) * CHUNK_SIZE)].to_vec() }

    #[test]
    fn an_offer_comes_back() {
        let offer = offer();
        assert!(Offer::open(&offer.body()).unwrap() == offer);
        assert_eq!((offer.chunk_count(), offer.chunk_len(0), offer.chunk_len(2), offer.chunk_len(3), offer.chunk_len(u64::MAX)), (3, CHUNK_SIZE, 100, 0, 0));
        assert!(Offer::new("", "", Content::File, 1, [0; 32]).is_err() && Offer::new("a", "", Content::File, 0, [0; 32]).is_err());
        assert!(Offer::new("a", "", Content::File, MAX_FILE_SIZE + 1, [0; 32]).is_err());
    }

    #[test]
    fn chunks_come_back() {
        let offer = offer();
        // The receiver has only the body.
        let received = Offer::open(&offer.body()).unwrap();
        let opened: Vec<u8> = (0..3).flat_map(|n| received.chunks().open(n, &offer.chunks().seal(n, &part(n as usize)).unwrap()).unwrap()).collect();
        assert_eq!(hash(&opened), offer.sha256);
    }

    #[test]
    fn a_chunk_has_one_place() {
        let (offer, other) = (offer(), offer());
        let first = offer.chunks().seal(0, &part(0)).unwrap();
        assert_eq!(first.len(), CHUNK_SIZE + CHUNK_OVERHEAD);
        assert!(offer.chunks().open(1, &first).is_err(), "another index");
        assert!(other.chunks().open(0, &first).is_err(), "another transfer");
        assert!(offer.chunks().open(0, &first[..first.len() - 1]).is_err() && offer.chunks().open(3, &[]).is_err());
        let mut longer = offer.clone();
        longer.size += CHUNK_SIZE as u64;
        assert!(longer.chunks().open(0, &first).is_err(), "a file with another number of chunks: nobody can cut the end off");
        for at in [0, NONCE, NONCE + 1, first.len() - 1] {
            let mut changed = first.clone();
            changed[at] ^= 1;
            assert!(matches!(offer.chunks().open(0, &changed), Err(Error::Integrity(_))), "byte {at}");
        }
    }

    /// The same key encrypts the same place twice after a restart. Without a new nonce that would reveal both contents.
    #[test]
    fn the_same_chunk_never_looks_the_same() {
        let offer = offer();
        let (a, b) = (offer.chunks().seal(2, &part(2)).unwrap(), offer.chunks().seal(2, &part(2)).unwrap());
        assert_ne!(a[..NONCE], b[..NONCE]);
        assert_ne!(a[NONCE..], b[NONCE..]);
        assert!(offer.chunks().seal(2, &part(2)[..99]).is_err() && offer.chunks().seal(3, &[1]).is_err(), "the file changed its size");
    }

    #[test]
    fn a_receipt_counts_for_one_file_and_one_receiver() {
        let (offer, receiver, relay) = (offer(), DeviceSecret::from_seed(&[2; 32]), DeviceSecret::from_seed(&[3; 32]));
        let receipt = offer.receipt(&receiver, FileResult::Received);
        assert_eq!(offer.check_receipt(&receiver.public(), &receipt).unwrap(), FileResult::Received);
        assert_eq!(offer.check_receipt(&receiver.public(), &offer.receipt(&receiver, FileResult::Failed)).unwrap(), FileResult::Failed);
        assert!(offer.check_receipt(&receiver.public(), &offer.receipt(&relay, FileResult::Received)).is_err(), "signed by the relay");
        let mut same_id = self::offer();
        same_id.transfer.clone_from(&offer.transfer);
        assert!(offer.check_receipt(&receiver.public(), &same_id.receipt(&receiver, FileResult::Received)).is_err(), "for another content");
    }

    #[test]
    fn direct_connection() {
        let (offer, other) = (offer(), offer());
        let lan = LanOffer { lease: [5; 16], addresses: vec!["192.168.1.5:50123".parse().unwrap(), "10.0.0.7:50123".parse().unwrap()] };
        let sealed = offer.seal_lan(&lan).unwrap();
        assert_eq!(offer.open_lan(&sealed).unwrap(), lan);
        assert!(other.open_lan(&sealed).is_err() && offer.open_lan(&sealed[..20]).is_err());
        assert!(!sealed.windows(11).any(|part| part == b"192.168.1.5"), "the relay does not see the address");
        let public = LanOffer { lease: [5; 16], addresses: vec!["8.8.8.8:80".parse().unwrap()] };
        assert!(offer.open_lan(&offer.seal_lan(&public).unwrap()).is_err());
        assert!(offer.seal_lan(&LanOffer { lease: [5; 16], addresses: vec![] }).is_err());
        let mac = offer.lan_request(&[5; 16], 1, &[6; 32]);
        assert!(offer.check_lan_request(&[5; 16], 1, &[6; 32], &mac).is_ok());
        assert!(offer.check_lan_request(&[5; 16], 2, &[6; 32], &mac).is_err() && offer.check_lan_request(&[4; 16], 1, &[6; 32], &mac).is_err());
        assert!(other.check_lan_request(&[5; 16], 1, &[6; 32], &mac).is_err() && offer.check_lan_request(&[5; 16], 1, &[7; 32], &mac).is_err());
    }

    /// cargo test --release --lib speed_of_chunks -- --ignored --nocapture
    #[test]
    #[ignore]
    fn speed_of_chunks() {
        let (offer, part) = (offer(), part(0));
        let start = std::time::Instant::now();
        for _ in 0..4096 { offer.chunks().open(0, &offer.chunks().seal(0, &part).unwrap()).unwrap(); }
        println!("1 GiB sealed and opened in {:?}", start.elapsed());
    }
}
