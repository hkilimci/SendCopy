//! How two devices meet and learn each other's identity key without trusting the relay between them.
//!
//! Each step takes the one before by value and gives back the next one. So a step cannot be left out or repeated,
//! and a [`Met`] exists only at the end of a complete meeting.
use super::codec::{array, broken, decode, encode, hash, text, Hash};
use super::keys::{Announcement, Card, DeviceKey, DeviceSecret};
use super::random;
use crate::{Error, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use sha2::Sha256;
use std::{collections::VecDeque, time::{Duration, Instant}};
use zeroize::Zeroizing;

/// A meeting ends after this time. A QR code is shown for as long.
pub const LONGEST: Duration = Duration::from_secs(2 * 60);
const QR_PREFIX: &str = "SENDCOPY1:";

pub type MeetingId = [u8; 16];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Purpose { Join, Transfer }

impl Purpose {
    fn name(self) -> &'static [u8] { match self { Self::Join => b"join", Self::Transfer => b"transfer" } }

    fn parse(name: &[u8]) -> Result<Self> {
        match name { b"join" => Ok(Self::Join), b"transfer" => Ok(Self::Transfer), _ => Err(broken("unknown purpose")) }
    }
}

/// The group of the host and the last record of its member log. Both are zero for a transfer.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct GroupPoint { pub group: Hash, pub head: Hash }

impl GroupPoint {
    fn check(self, purpose: Purpose) -> Result<Self> {
        let is_empty = self.group == [0; 32] && self.head == [0; 32];
        let is_full = self.group != [0; 32] && self.head != [0; 32];
        if match purpose { Purpose::Join => is_full, Purpose::Transfer => is_empty } { Ok(self) } else { Err(broken("the group does not fit the meeting")) }
    }
}

/// This device in a meeting.
#[derive(Clone, Copy)]
pub struct Me<'a> { pub secret: &'a DeviceSecret, pub card: &'a Card, pub session: &'a Announcement }

/// The other device, whose key this one can trust from now on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Met {
    pub card: Card,
    pub session: Announcement,
    /// The record that adds the guest to the group names it.
    pub transcript: Hash,
    pub group: GroupPoint,
    /// The host adds the guest before this time or not at all.
    pub until: Instant,
}

/// The words in lower case with `-` between them, or the digits.
pub fn normal_code(code: &str) -> String {
    let code = code.trim().to_lowercase();
    if code.chars().all(|c| c.is_ascii_digit() || c.is_whitespace()) { return code.split_whitespace().collect(); }
    code.split(|c: char| c == '-' || c.is_whitespace()).filter(|word| !word.is_empty()).collect::<Vec<_>>().join("-")
}

struct Peer { card: Card, session: Announcement }

fn peer(card: &[u8], session: &[u8], me: &DeviceKey) -> Result<Peer> {
    let (card, session) = (Card::open(card)?, Announcement::open(session)?);
    if card.key != session.key { return Err(broken("card and session are from different devices")); }
    if card.key == *me { return Err(broken("this device cannot meet itself")); }
    Ok(Peer { card, session })
}

fn in_time(deadline: Instant, now: Instant) -> Result<()> { if now < deadline { Ok(()) } else { Err(Error::Timeout("the meeting".into())) } }

fn confirmation(role: &str, transcript: &Hash) -> Vec<u8> { encode(&format!("meet-confirm-{role}"), &[transcript]) }

fn security_number(transcript: &Hash) -> String {
    let digest = hash(&encode("number", &[transcript]));
    format!("{:06}", u64::from_be_bytes(array(&digest[..8]).expect("8 bytes")) % 1_000_000)
}

fn commitment(purpose: Purpose, id: &MeetingId, code: &str, card: &[u8], session: &[u8], nonce: &[u8]) -> Hash {
    hash(&encode("commit", &[purpose.name(), id, code.as_bytes(), card, session, nonce]))
}

// ---- With a typed code

/// The guest has asked and waits for a host.
pub struct Guest { purpose: Purpose, id: MeetingId, code: String, nonce: Hash, card: Vec<u8>, session: Vec<u8>, key: DeviceKey, asked: Vec<u8> }

impl Guest {
    /// `code` is in its normal form. The second value is M1.
    pub fn ask(me: Me<'_>, purpose: Purpose, code: &str) -> (Self, Vec<u8>) {
        let (id, nonce) = (random(), random());
        let (card, session) = (me.card.bytes().to_vec(), me.session.bytes().to_vec());
        let asked = encode("meet-commit", &[purpose.name(), &id, &commitment(purpose, &id, code, &card, &session, &nonce)]);
        (Self { purpose, id, code: code.to_owned(), nonce, card, session, key: me.secret.public(), asked: asked.clone() }, asked)
    }

    pub fn id(&self) -> MeetingId { self.id }

    /// Takes the first M2 and gives M3.
    pub fn reveal(self, answer: &[u8], now: Instant) -> Result<(GuestShows, Vec<u8>)> {
        let [purpose, id, code, card, session, nonce, group, head] = decode("meet-host", answer)?;
        if Purpose::parse(purpose)? != self.purpose || id != self.id || code != self.code.as_bytes() { return Err(broken("an answer to another meeting")); }
        array::<32>(nonce)?;
        let peer = peer(card, session, &self.key)?;
        let group = GroupPoint { group: array(group)?, head: array(head)? }.check(self.purpose)?;
        let transcript = hash(&encode("transcript", &[&self.asked, answer, &self.nonce]));
        let revealed = encode("meet-guest", &[&self.id, &self.card, &self.session, &self.nonce]);
        Ok((GuestShows { peer, transcript, group, deadline: now + LONGEST }, revealed))
    }
}

/// The guest shows the number and waits until the user of the host has typed it.
pub struct GuestShows { peer: Peer, transcript: Hash, group: GroupPoint, deadline: Instant }

impl GuestShows {
    pub fn number(&self) -> String { security_number(&self.transcript) }

    /// Takes M4. Now the app asks its user whether the other device accepted the number.
    pub fn accepted(self, confirmed: &[u8], now: Instant) -> Result<GuestAsks> {
        in_time(self.deadline, now)?;
        self.peer.card.key.verify(&confirmation("host", &self.transcript), confirmed)?;
        Ok(GuestAsks(self))
    }
}

/// The relay alone can come this far. Only the user of the guest sees whether the other device takes part.
pub struct GuestAsks(GuestShows);

impl GuestAsks {
    /// The user said yes. The second value is M5.
    pub fn confirm(self, me: Me<'_>, now: Instant) -> Result<(Met, Vec<u8>)> {
        let GuestShows { peer, transcript, group, deadline } = self.0;
        in_time(deadline, now)?;
        let confirmed = me.secret.sign(&confirmation("guest", &transcript)).to_vec();
        Ok((Met { card: peer.card, session: peer.session, transcript, group, until: deadline }, confirmed))
    }
}

/// A request that waits for the user of a host.
pub struct Request { purpose: Purpose, id: MeetingId, commitment: Hash, asked: Vec<u8> }

impl Request {
    /// Takes M1. It says nothing yet about who asks.
    pub fn read(asked: &[u8]) -> Result<Self> {
        let [purpose, id, commitment] = decode("meet-commit", asked)?;
        Ok(Self { purpose: Purpose::parse(purpose)?, id: array(id)?, commitment: array(commitment)?, asked: asked.to_vec() })
    }

    pub fn id(&self) -> MeetingId { self.id }

    pub fn purpose(&self) -> Purpose { self.purpose }

    /// Only after the user opened the request, or when a one-time code was claimed. The second value is M2.
    pub fn answer(self, me: Me<'_>, code: &str, group: GroupPoint, now: Instant) -> Result<(HostWaits, Vec<u8>)> {
        group.check(self.purpose)?;
        let nonce: Hash = random();
        let answer = encode("meet-host", &[
            self.purpose.name(), &self.id, code.as_bytes(), me.card.bytes(), me.session.bytes(), &nonce, &group.group, &group.head,
        ]);
        Ok((HostWaits { request: self, code: code.to_owned(), key: me.secret.public(), group, answer: answer.clone(), deadline: now + LONGEST }, answer))
    }
}

pub struct HostWaits { request: Request, code: String, key: DeviceKey, group: GroupPoint, answer: Vec<u8>, deadline: Instant }

impl HostWaits {
    /// Takes M3 and compares it with what the guest committed to.
    pub fn check(self, revealed: &[u8], now: Instant) -> Result<HostCompares> {
        in_time(self.deadline, now)?;
        let [id, card, session, nonce] = decode("meet-guest", revealed)?;
        array::<32>(nonce)?;
        let request = &self.request;
        if id != request.id || commitment(request.purpose, &request.id, &self.code, card, session, nonce) != request.commitment {
            return Err(broken("the guest changed its request"));
        }
        let peer = peer(card, session, &self.key)?;
        let transcript = hash(&encode("transcript", &[&request.asked, &self.answer, nonce]));
        Ok(HostCompares { peer, transcript, group: self.group, deadline: self.deadline })
    }
}

/// The user types the number that the guest shows. The app must not show the right one.
pub struct HostCompares { peer: Peer, transcript: Hash, group: GroupPoint, deadline: Instant }

impl HostCompares {
    /// Name and platform that the guest gives itself, for the question to the user.
    pub fn guest(&self) -> &Card { &self.peer.card }

    /// The second value is M4. A wrong number ends the meeting.
    pub fn compare(self, me: Me<'_>, typed: &str, now: Instant) -> Result<(HostAccepts, Vec<u8>)> {
        in_time(self.deadline, now)?;
        let typed: String = typed.chars().filter(|c| !c.is_whitespace()).collect();
        if typed != security_number(&self.transcript) {
            return Err(Error::Rejected { reason: "wrong_number".into(), message: "The numbers are not the same. Someone may be between the two devices.".into() });
        }
        let confirmed = me.secret.sign(&confirmation("host", &self.transcript)).to_vec();
        Ok((HostAccepts { peer: self.peer, transcript: self.transcript, group: self.group, deadline: self.deadline }, confirmed))
    }
}

/// The host waits for the last word of the guest.
pub struct HostAccepts { peer: Peer, transcript: Hash, group: GroupPoint, deadline: Instant }

impl HostAccepts {
    /// Takes M5 or Q3.
    pub fn finish(self, confirmed: &[u8], now: Instant) -> Result<Met> {
        in_time(self.deadline, now)?;
        self.peer.card.key.verify(&confirmation("guest", &self.transcript), confirmed)?;
        Ok(Met { card: self.peer.card, session: self.peer.session, transcript: self.transcript, group: self.group, until: self.deadline })
    }
}

// ---- With a QR code

fn qr_key(secret: &[u8; 32], role: &str, purpose: Purpose, code: &str, host: &DeviceKey) -> Hmac<Sha256> {
    let mut key = Zeroizing::new([0; 32]);
    Hkdf::<Sha256>::new(None, secret).expand(&encode("meet-key", &[role.as_bytes(), purpose.name(), code.as_bytes(), host.bytes()]), &mut *key)
        .expect("32 bytes are a valid length");
    Hmac::new_from_slice(&*key).expect("HMAC accepts these keys")
}

/// The host shows a QR code. Its secret works for one guest.
pub struct QrHost { purpose: Purpose, code: String, secret: Zeroizing<[u8; 32]>, key: DeviceKey, group: GroupPoint, deadline: Instant }

impl QrHost {
    pub fn show(me: Me<'_>, purpose: Purpose, code: &str, group: GroupPoint, now: Instant) -> Result<Self> {
        Ok(Self { purpose, code: code.to_owned(), secret: Zeroizing::new(random()), key: me.secret.public(), group: group.check(purpose)?, deadline: now + LONGEST })
    }

    pub fn text(&self) -> String {
        QR_PREFIX.to_owned() + &URL_SAFE_NO_PAD.encode(encode("qr", &[self.purpose.name(), self.code.as_bytes(), &*self.secret, self.key.bytes()]))
    }

    pub fn is_over(&self, now: Instant) -> bool { now >= self.deadline }

    /// Takes Q1 and gives Q2. After a guest with the right secret nobody else can use the code. A wrong Q1 changes
    /// nothing, because the relay could otherwise end every meeting.
    pub fn answer(&mut self, me: Me<'_>, asked: &[u8], now: Instant) -> Result<(HostAccepts, Vec<u8>)> {
        in_time(self.deadline, now)?;
        let [content, mac] = super::codec::split(asked)?;
        qr_key(&self.secret, "guest", self.purpose, &self.code, &self.key).chain_update(content).verify_slice(mac)
            .map_err(|_| broken("this guest did not scan the code"))?;
        let [purpose, id, card, session, nonce] = decode("qr-guest", content)?;
        if Purpose::parse(purpose)? != self.purpose { return Err(broken("another purpose")); }
        array::<16>(id)?;
        array::<32>(nonce)?;
        let peer = peer(card, session, &self.key)?;
        let answer = encode("qr-host", &[
            purpose, id, &hash(content), me.card.bytes(), me.session.bytes(), &random::<32>(), &self.group.group, &self.group.head,
        ]);
        let transcript = hash(&encode("transcript-qr", &[content, &answer]));
        let mac = qr_key(&self.secret, "host", self.purpose, &self.code, &self.key).chain_update(&answer).finalize().into_bytes();
        let signature = me.secret.sign(&confirmation("host", &transcript));
        let (end, group) = (self.deadline, self.group);
        self.deadline = now;
        Ok((HostAccepts { peer, transcript, group, deadline: end }, super::codec::join(&[&answer, &mac, &signature])))
    }
}

/// The guest scanned the code and waits for the host.
pub struct QrGuest { purpose: Purpose, id: MeetingId, code: String, secret: Zeroizing<[u8; 32]>, host: DeviceKey, key: DeviceKey, asked: Vec<u8>, deadline: Instant }

impl QrGuest {
    pub fn is_code(scanned: &str) -> bool { scanned.starts_with(QR_PREFIX) }

    /// The second value is Q1.
    pub fn scan(me: Me<'_>, scanned: &str, now: Instant) -> Result<(Self, Vec<u8>)> {
        let unknown = || Error::Invalid("this is not a QR code of SendCopy".into());
        let bytes = Zeroizing::new(URL_SAFE_NO_PAD.decode(scanned.trim().strip_prefix(QR_PREFIX).ok_or_else(unknown)?).map_err(|_| unknown())?);
        let [purpose, code, secret, host] = decode("qr", &bytes).map_err(|_| unknown())?;
        let (purpose, code, secret, host) = (Purpose::parse(purpose)?, text(code)?.to_owned(), Zeroizing::new(array(secret)?), DeviceKey::parse(host)?);
        if host == me.secret.public() { return Err(broken("this device cannot meet itself")); }
        let id: MeetingId = random();
        let asked = encode("qr-guest", &[purpose.name(), &id, me.card.bytes(), me.session.bytes(), &random::<32>()]);
        let mac = qr_key(&secret, "guest", purpose, &code, &host).chain_update(&asked).finalize().into_bytes();
        let message = super::codec::join(&[&asked, &mac]);
        Ok((Self { purpose, id, code, secret, host, key: me.secret.public(), asked, deadline: now + LONGEST }, message))
    }

    /// Where the relay finds the host.
    pub fn code(&self) -> &str { &self.code }

    pub fn purpose(&self) -> Purpose { self.purpose }

    pub fn id(&self) -> MeetingId { self.id }

    /// The device that showed the code.
    pub fn host(&self) -> &DeviceKey { &self.host }

    /// Takes Q2 and gives Q3.
    pub fn finish(self, me: Me<'_>, answer: &[u8], now: Instant) -> Result<(Met, Vec<u8>)> {
        in_time(self.deadline, now)?;
        let [content, mac, signature] = super::codec::split(answer)?;
        qr_key(&self.secret, "host", self.purpose, &self.code, &self.host).chain_update(content).verify_slice(mac)
            .map_err(|_| broken("this host did not show the code"))?;
        let [purpose, id, asked, card, session, nonce, group, head] = decode("qr-host", content)?;
        if Purpose::parse(purpose)? != self.purpose || id != self.id || asked != hash(&self.asked) { return Err(broken("an answer to another meeting")); }
        array::<32>(nonce)?;
        let peer = peer(card, session, &self.key)?;
        if peer.card.key != self.host { return Err(broken("another device answered")); }
        let group = GroupPoint { group: array(group)?, head: array(head)? }.check(self.purpose)?;
        let transcript = hash(&encode("transcript-qr", &[&self.asked, content]));
        self.host.verify(&confirmation("host", &transcript), signature)?;
        let confirmed = me.secret.sign(&confirmation("guest", &transcript)).to_vec();
        Ok((Met { card: peer.card, session: peer.session, transcript, group, until: self.deadline }, confirmed))
    }
}

/// Stops guessing: after three failures within ten minutes the device waits.
#[derive(Default)]
pub struct Failures(VecDeque<Instant>);

impl Failures {
    const MOST: usize = 3;
    const WINDOW: Duration = Duration::from_secs(10 * 60);

    /// Every end without a result counts for a host that sent M2 and a guest that sent M3.
    pub fn add(&mut self, now: Instant) { self.0.push_back(now); }

    /// How long the next meeting has to wait.
    pub fn wait(&mut self, now: Instant) -> Option<Duration> {
        while self.0.front().is_some_and(|at| now.duration_since(*at) >= Self::WINDOW) { self.0.pop_front(); }
        let first = self.0.len().checked_sub(Self::MOST).map(|at| self.0[at])?;
        Some(Self::WINDOW - now.duration_since(first))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::e2e::keys::SessionKeys;

    struct Device { secret: DeviceSecret, card: Card, session: Announcement }

    impl Device {
        fn new(n: u8, name: &str) -> Self {
            let secret = DeviceSecret::from_seed(&[n; 32]);
            let session = SessionKeys::new(Instant::now()).announce(&secret, 1);
            Self { card: Card::create(&secret, name, "test", 1).unwrap(), session, secret }
        }
        fn me(&self) -> Me<'_> { Me { secret: &self.secret, card: &self.card, session: &self.session } }
        fn key(&self) -> DeviceKey { self.secret.public() }
    }

    const GROUP: GroupPoint = GroupPoint { group: [3; 32], head: [4; 32] };
    const CODE: &str = "apple-river-cloud-music";

    #[test]
    fn typed_code() {
        let (host, guest, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Instant::now());
        let (asks, m1) = Guest::ask(guest.me(), Purpose::Join, CODE);
        let (waits, m2) = Request::read(&m1).unwrap().answer(host.me(), CODE, GROUP, now).unwrap();
        let (shows, m3) = asks.reveal(&m2, now).unwrap();
        let compares = waits.check(&m3, now).unwrap();
        assert_eq!((compares.guest().name.as_str(), shows.number().len()), ("Phone", 6));
        let (accepts, m4) = compares.compare(host.me(), &shows.number(), now).unwrap();
        let (met_host, m5) = shows.accepted(&m4, now).unwrap().confirm(guest.me(), now).unwrap();
        let met_guest = accepts.finish(&m5, now).unwrap();
        assert_eq!((met_host.card.key, met_guest.card.key), (host.key(), guest.key()));
        assert_eq!((met_host.transcript, met_host.group), (met_guest.transcript, GROUP));
    }

    #[test]
    fn a_wrong_number_ends_the_meeting() {
        let (host, guest, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Instant::now());
        let (asks, m1) = Guest::ask(guest.me(), Purpose::Join, CODE);
        let (waits, m2) = Request::read(&m1).unwrap().answer(host.me(), CODE, GROUP, now).unwrap();
        let (shows, m3) = asks.reveal(&m2, now).unwrap();
        let wrong = format!("{:06}", (shows.number().parse::<u32>().unwrap() + 1) % 1_000_000);
        assert!(matches!(waits.check(&m3, now).unwrap().compare(host.me(), &wrong, now), Err(Error::Rejected { .. })));
    }

    /// The relay plays host towards the guest and guest towards the host. Both sides then show another number.
    #[test]
    fn a_relay_in_the_middle_changes_the_number() {
        let (host, guest, relay, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Device::new(3, "Phone"), Instant::now());
        let (asks, m1) = Guest::ask(guest.me(), Purpose::Join, CODE);
        let (false_host, false_m2) = Request::read(&m1).unwrap().answer(relay.me(), CODE, GROUP, now).unwrap();
        let (shows, m3) = asks.reveal(&false_m2, now).unwrap();
        assert!(false_host.check(&m3, now).is_ok(), "the relay knows the number of the guest now");
        let (false_guest, false_m1) = Guest::ask(relay.me(), Purpose::Join, CODE);
        let (waits, m2) = Request::read(&false_m1).unwrap().answer(host.me(), CODE, GROUP, now).unwrap();
        let (_, false_m3) = false_guest.reveal(&m2, now).unwrap();
        assert!(waits.check(&false_m3, now).unwrap().compare(host.me(), &shows.number(), now).is_err());
    }

    /// The relay has seen the answer of the host and looks for a guest that gives the number it wants.
    #[test]
    fn a_guest_cannot_change_after_the_answer() {
        let (host, relay, other, now) = (Device::new(1, "Mac"), Device::new(3, "Phone"), Device::new(4, "Phone"), Instant::now());
        let (asks, m1) = Guest::ask(relay.me(), Purpose::Join, CODE);
        let answer = || Request::read(&m1).unwrap().answer(host.me(), CODE, GROUP, now).unwrap();
        let id = asks.id;
        let (_, m3) = asks.reveal(&answer().1, now).unwrap();
        let [_, card, session, nonce] = decode::<4>("meet-guest", &m3).unwrap();
        assert!(answer().0.check(&m3, now).is_ok());
        assert!(answer().0.check(&[&m3[..], b"\0"].concat(), now).is_err(), "bytes left over");
        assert!(answer().0.check(&encode("meet-guest", &[&id, card, session, &[1; 32]]), now).is_err(), "another nonce");
        let new_card = Card::create(&relay.secret, "Phone", "test", 2).unwrap();
        assert!(answer().0.check(&encode("meet-guest", &[&id, new_card.bytes(), session, nonce]), now).is_err(), "a new signature");
        assert!(answer().0.check(&encode("meet-guest", &[&id, other.card.bytes(), other.session.bytes(), nonce]), now).is_err(), "another key");
    }

    /// Without any host the relay alone gets the guest as far as the question to its user, and no further.
    #[test]
    fn a_guest_trusts_nobody_without_its_user() {
        let (guest, relay, now) = (Device::new(2, "Phone"), Device::new(3, "Mac"), Instant::now());
        let (asks, m1) = Guest::ask(guest.me(), Purpose::Join, CODE);
        let (waits, m2) = Request::read(&m1).unwrap().answer(relay.me(), CODE, GROUP, now).unwrap();
        let (shows, m3) = asks.reveal(&m2, now).unwrap();
        let number = shows.number();
        let (_, m4) = waits.check(&m3, now).unwrap().compare(relay.me(), &number, now).unwrap();
        let _question: GuestAsks = shows.accepted(&m4, now).unwrap();
    }

    #[test]
    fn a_meeting_belongs_to_its_code_purpose_and_devices() {
        let (host, guest, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Instant::now());
        let ask = || Guest::ask(guest.me(), Purpose::Join, CODE);
        let (asks, m1) = ask();
        let (_, m2) = Request::read(&m1).unwrap().answer(host.me(), "other-river-cloud-music", GROUP, now).unwrap();
        assert!(asks.reveal(&m2, now).is_err(), "another code");
        let (_, other_m1) = ask();
        let (_, other_m2) = Request::read(&other_m1).unwrap().answer(host.me(), CODE, GROUP, now).unwrap();
        assert!(ask().0.reveal(&other_m2, now).is_err(), "an answer to another meeting");
        assert!(Request::read(&m1).unwrap().answer(host.me(), CODE, GroupPoint::default(), now).is_err(), "joining without a group");
        let (asks, m1) = ask();
        let (_, m2) = Request::read(&m1).unwrap().answer(guest.me(), CODE, GROUP, now).unwrap();
        assert!(asks.reveal(&m2, now).is_err(), "its own request came back");
    }

    #[test]
    fn confirmations_are_not_reflected() {
        let (host, guest, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Instant::now());
        let (asks, m1) = Guest::ask(guest.me(), Purpose::Transfer, "482913");
        let (waits, m2) = Request::read(&m1).unwrap().answer(host.me(), "482913", GroupPoint::default(), now).unwrap();
        let (shows, m3) = asks.reveal(&m2, now).unwrap();
        let (accepts, m4) = waits.check(&m3, now).unwrap().compare(host.me(), &shows.number(), now).unwrap();
        assert!(accepts.finish(&m4, now).is_err(), "the host got its own confirmation");
    }

    #[test]
    fn qr_code() {
        let (host, guest, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Instant::now());
        let mut shown = QrHost::show(host.me(), Purpose::Join, CODE, GROUP, now).unwrap();
        let (scans, q1) = QrGuest::scan(guest.me(), &shown.text(), now).unwrap();
        assert_eq!((scans.code(), scans.purpose()), (CODE, Purpose::Join));
        let (accepts, q2) = shown.answer(host.me(), &q1, now).unwrap();
        let (met_host, q3) = scans.finish(guest.me(), &q2, now).unwrap();
        let met_guest = accepts.finish(&q3, now).unwrap();
        assert_eq!((met_host.card.key, met_guest.card.key), (host.key(), guest.key()));
        assert_eq!((met_host.transcript, met_host.group), (met_guest.transcript, GROUP));
        assert!(shown.text().len() < 300, "it still fits a code that a phone reads easily: {}", shown.text().len());
    }

    #[test]
    fn a_qr_code_works_once_and_not_for_long() {
        let (host, guest, second, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Device::new(3, "Thief"), Instant::now());
        let mut shown = QrHost::show(host.me(), Purpose::Join, CODE, GROUP, now).unwrap();
        let text = shown.text();
        let (_, late) = QrGuest::scan(guest.me(), &text, now).unwrap();
        assert!(shown.answer(host.me(), &late, now + LONGEST).is_err(), "too late");
        let (_, q1) = QrGuest::scan(guest.me(), &text, now).unwrap();
        assert!(shown.answer(host.me(), &q1, now).is_ok());
        let (_, again) = QrGuest::scan(second.me(), &text, now).unwrap();
        assert!(shown.answer(host.me(), &again, now).is_err(), "a photo of a used code");
    }

    #[test]
    fn a_relay_without_the_qr_secret_gets_nowhere() {
        let (host, guest, relay, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Device::new(3, "Mac"), Instant::now());
        let accomplice = Device::new(4, "Phone");
        let mut shown = QrHost::show(host.me(), Purpose::Join, CODE, GROUP, now).unwrap();
        let (scans, q1) = QrGuest::scan(guest.me(), &shown.text(), now).unwrap();
        // It knows the code but not the secret, so it makes up a QR code of its own.
        let mut false_host = QrHost::show(relay.me(), Purpose::Join, CODE, GROUP, now).unwrap();
        assert!(false_host.answer(relay.me(), &q1, now).is_err());
        let (_, false_q1) = QrGuest::scan(accomplice.me(), &false_host.text(), now).unwrap();
        assert!(shown.answer(host.me(), &false_q1, now).is_err());
        assert!(shown.answer(host.me(), &q1, now).is_ok(), "the attempts did not use up the code");
        assert!(scans.finish(guest.me(), &q1, now).is_err(), "its own message came back");
    }

    /// Somebody with a photo of the code can join, but cannot act as the host.
    #[test]
    fn a_photo_does_not_make_a_host() {
        let (host, guest, thief, now) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Device::new(3, "Mac"), Instant::now());
        let shown = QrHost::show(host.me(), Purpose::Join, CODE, GROUP, now).unwrap();
        let (scans, q1) = QrGuest::scan(guest.me(), &shown.text(), now).unwrap();
        let mut copy = QrHost { purpose: Purpose::Join, code: CODE.into(), secret: shown.secret.clone(), key: host.key(), group: GROUP, deadline: now + LONGEST };
        let (_, q2) = copy.answer(thief.me(), &q1, now).unwrap();
        assert!(scans.finish(guest.me(), &q2, now).is_err());
    }

    #[test]
    fn codes_have_one_form() {
        assert_eq!(normal_code("  Apple River-cloud  MUSIC "), CODE);
        assert_eq!(normal_code("482 913"), "482913");
        assert!(QrGuest::is_code("SENDCOPY1:abc") && !QrGuest::is_code(CODE));
        assert!(QrGuest::scan(Device::new(1, "Mac").me(), "SENDCOPY1:abc", Instant::now()).is_err());
    }

    #[test]
    fn three_failures_need_a_break() {
        let (mut failures, start, minute) = (Failures::default(), Instant::now(), Duration::from_secs(60));
        for n in 0..3 { assert_eq!(failures.wait(start + n * minute), None); failures.add(start + n * minute); }
        assert_eq!(failures.wait(start + 4 * minute), Some(6 * minute));
        assert_eq!(failures.wait(start + 10 * minute), None);
    }
}
