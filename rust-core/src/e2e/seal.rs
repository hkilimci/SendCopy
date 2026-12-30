//! Sealed messages: content for exactly one receiver, signed by the sender.
use super::codec::{array, broken, decode, encode, join, split, text};
use super::keys::{session_key, Announcement, DeviceKey, DeviceSecret, SessionKeys};
use super::{meeting::GroupPoint, random};
use crate::{Error, Result};
use hpke::{aead::ChaCha20Poly1305, kdf::HkdfSha256, kem::X25519HkdfSha256, Deserializable, Kem, OpModeR, OpModeS, Serializable};
use std::time::Instant;

/// The relay takes messages of up to 512 KiB.
pub const MAX_TEXT: usize = 400_000;
const SHORTEST: usize = 256;

pub type MessageId = [u8; 16];

/// Why the sender may send to the receiver.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Route {
    /// Both are members. `head` is the last record of the member log that the sender knows.
    Group(GroupPoint),
    /// The receiver saved the sender.
    Known,
    /// They met through a one-time code.
    OneTime,
}

impl Route {
    fn fields(&self) -> (&'static [u8], GroupPoint) {
        match self { Self::Group(point) => (b"group", *point), Self::Known => (b"known", GroupPoint::default()), Self::OneTime => (b"one-time", GroupPoint::default()) }
    }

    fn parse(route: &[u8], group: &[u8], head: &[u8]) -> Result<Self> {
        let point = GroupPoint { group: array(group)?, head: array(head)? };
        match route {
            b"group" => Ok(Self::Group(point)),
            b"known" if point == GroupPoint::default() => Ok(Self::Known),
            b"one-time" if point == GroupPoint::default() => Ok(Self::OneTime),
            _ => Err(broken("unknown route")),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome { Received, Waiting, Accepted, Declined }

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Body {
    Text(String),
    /// A verification code, with the sender of its message and the app that showed it.
    Code { code: String, source: String, app: String },
    /// A file. The content is that of the offer body.
    Offer(Vec<u8>),
    Receipt { message: MessageId, outcome: Outcome },
}

impl Body {
    fn encode(&self) -> Result<Vec<u8>> {
        Ok(match self {
            Self::Text(text) if text.is_empty() || text.len() > MAX_TEXT => return Err(Error::Invalid("the text is empty or too long".into())),
            Self::Text(text) => encode("text", &[text.as_bytes()]),
            Self::Code { code, source, app } => encode("code", &[code.as_bytes(), source.as_bytes(), app.as_bytes()]),
            Self::Offer(offer) => offer.clone(),
            Self::Receipt { message, outcome } => encode("receipt", &[message, match outcome {
                Outcome::Received => b"received", Outcome::Waiting => b"waiting", Outcome::Accepted => b"accepted", Outcome::Declined => b"declined",
            }]),
        })
    }

    fn decode(bytes: &[u8], route: &Route) -> Result<Self> {
        let is_group = matches!(route, Route::Group(_));
        if let Ok([content]) = decode("text", bytes) {
            let content = text(content)?;
            if *route == Route::OneTime || content.is_empty() || content.len() > MAX_TEXT { return Err(broken("text is not allowed here")); }
            return Ok(Self::Text(content.to_owned()));
        }
        if let Ok([code, source, app]) = decode("code", bytes) {
            let code = text(code)?;
            if !is_group || !is_code(code) { return Err(broken("a code is not allowed here")); }
            return Ok(Self::Code { code: code.to_owned(), source: text(source)?.to_owned(), app: text(app)?.to_owned() });
        }
        if let Ok([message, outcome]) = decode("receipt", bytes) {
            let outcome = match outcome {
                b"received" => Outcome::Received, b"waiting" => Outcome::Waiting, b"accepted" => Outcome::Accepted, b"declined" => Outcome::Declined,
                _ => return Err(broken("unknown result")),
            };
            return Ok(Self::Receipt { message: array(message)?, outcome });
        }
        // The fields belong to the files, which check them.
        decode::<7>("offer", bytes)?;
        Ok(Self::Offer(bytes.to_vec()))
    }
}

/// The only content that may reach the clipboard without a trace in the history, so nothing else fits in.
pub fn is_code(code: &str) -> bool {
    (4..=8).contains(&code.len()) && code.bytes().all(|b| b.is_ascii_alphanumeric()) && code.bytes().any(|b| b.is_ascii_digit())
}

/// The length that hides the real one, with at most 12 % more: https://lbarman.ch/blog/padme/
fn padded(length: usize) -> usize {
    let length = length.max(SHORTEST);
    let exponent = length.ilog2();
    let mask = (1usize << (exponent - (exponent.ilog2() + 1))) - 1;
    (length + mask) & !mask
}

fn pad(mut body: Vec<u8>) -> Vec<u8> {
    let length = padded(body.len() + 1);
    body.push(0x80);
    body.resize(length, 0);
    body
}

fn unpad(body: &[u8]) -> Result<&[u8]> {
    let end = body.iter().rposition(|&byte| byte != 0).filter(|&at| body[at] == 0x80).ok_or_else(|| broken("invalid padding"))?;
    if body.len() == padded(end + 1) { Ok(&body[..end]) } else { Err(broken("invalid padding")) }
}

/// Seals a message for the device of this announcement.
pub fn seal(sender: &DeviceSecret, receiver: &Announcement, route: &Route, body: &Body) -> Result<(MessageId, Vec<u8>)> {
    let id: MessageId = random();
    let (route, point) = route.fields();
    let header = encode("message", &[&id, sender.public().bytes(), receiver.key.bytes(), &receiver.session, route, &point.group, &point.head]);
    let (enc, content) = hpke::single_shot_seal::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(
        &OpModeS::Base, &session_key(&receiver.session)?, &encode("hpke", &[]), &pad(body.encode()?), &header,
    ).map_err(|_| broken("cannot seal the content"))?;
    let enc = enc.to_bytes();
    let signature = sender.sign(&encode("message-signature", &[&header, &enc, &content]));
    Ok((id, join(&[&header, &enc, &content, &signature])))
}

/// A message for this device with a valid signature. It says nothing yet about whether the sender may send:
/// the member log or the saved devices decide that, and only they turn it into an [`Admitted`].
pub struct Unopened {
    pub sender: DeviceKey,
    pub route: Route,
    pub id: MessageId,
    session: [u8; 32],
    header: Vec<u8>,
    enc: Vec<u8>,
    content: Vec<u8>,
}

/// A message whose sender may use its route.
pub struct Admitted(Unopened);

impl Unopened {
    pub fn read(bytes: &[u8], me: &DeviceKey, sessions: &SessionKeys, now: Instant) -> Result<Self> {
        let [header, enc, content, signature] = split(bytes)?;
        let [id, sender, receiver, session, route, group, head] = decode("message", header)?;
        let session = array(session)?;
        if receiver != me.bytes() || sessions.secret(&session, now).is_none() { return Err(broken("this message is for another device or session")); }
        let sender = DeviceKey::parse(sender)?;
        sender.verify(&encode("message-signature", &[header, enc, content]), signature)?;
        Ok(Self {
            sender, route: Route::parse(route, group, head)?, id: array(id)?, session,
            header: header.to_vec(), enc: enc.to_vec(), content: content.to_vec(),
        })
    }

    /// Only for code that has checked the sender and the route.
    pub(super) fn admit(self) -> Admitted { Admitted(self) }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Delivery {
    New { sender: DeviceKey, id: MessageId, body: Body },
    /// It arrived before. The sender only gets the last receipt again.
    Repeated { sender: DeviceKey, id: MessageId },
}

impl Admitted {
    pub(super) fn open(self, sessions: &mut SessionKeys, now: Instant) -> Result<Delivery> {
        let Unopened { sender, route, id, session, header, enc, content } = self.0;
        // Before anything else, so that nothing can happen twice.
        if !sessions.remember(&session, id, now) { return Ok(Delivery::Repeated { sender, id }); }
        let secret = sessions.secret(&session, now).ok_or_else(|| broken("the session is over"))?;
        let enc = <X25519HkdfSha256 as Kem>::EncappedKey::from_bytes(&enc).map_err(|_| broken("invalid key"))?;
        let body = hpke::single_shot_open::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(
            &OpModeR::Base, secret, &enc, &encode("hpke", &[]), &content, &header,
        ).map_err(|_| broken("cannot open the content"))?;
        Ok(Delivery::New { sender, id, body: Body::decode(unpad(&body)?, &route)? })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Device { secret: DeviceSecret, sessions: SessionKeys, now: Instant }

    impl Device {
        fn new(n: u8) -> Self { let now = Instant::now(); Self { secret: DeviceSecret::from_seed(&[n; 32]), sessions: SessionKeys::new(now), now } }
        fn announcement(&self) -> Announcement { self.sessions.announce(&self.secret, 1) }
        fn read(&self, bytes: &[u8]) -> Result<Unopened> { Unopened::read(bytes, &self.secret.public(), &self.sessions, self.now) }
        fn open(&mut self, bytes: &[u8]) -> Result<Delivery> { let now = self.now; self.read(bytes)?.admit().open(&mut self.sessions, now) }
    }

    const GROUP: Route = Route::Group(GroupPoint { group: [8; 32], head: [9; 32] });

    fn hello() -> Body { Body::Text("Merhaba".into()) }

    #[test]
    fn content_arrives_once() {
        let (a, mut b) = (Device::new(1), Device::new(2));
        let (id, bytes) = seal(&a.secret, &b.announcement(), &GROUP, &hello()).unwrap();
        assert_eq!(b.open(&bytes).unwrap(), Delivery::New { sender: a.secret.public(), id, body: hello() });
        assert_eq!(b.open(&bytes).unwrap(), Delivery::Repeated { sender: a.secret.public(), id });
        assert!(!bytes.windows(7).any(|part| part == b"Merhaba"));
    }

    #[test]
    fn every_changed_byte_is_noticed() {
        let (a, mut b) = (Device::new(1), Device::new(2));
        let (_, bytes) = seal(&a.secret, &b.announcement(), &Route::Known, &hello()).unwrap();
        for at in 0..bytes.len() {
            let mut changed = bytes.clone();
            changed[at] ^= 1;
            assert!(b.open(&changed).is_err(), "byte {at}");
        }
        assert!(b.open(&bytes).is_ok(), "the attempts did not use up the message");
    }

    #[test]
    fn only_the_named_device_and_session_can_open_it() {
        let (a, b, mut c) = (Device::new(1), Device::new(2), Device::new(3));
        let (_, bytes) = seal(&a.secret, &b.announcement(), &Route::Known, &hello()).unwrap();
        assert!(c.open(&bytes).is_err(), "another device");
        let mut restarted = Device::new(2);
        assert!(restarted.open(&bytes).is_err(), "the same device after a new start: a replay cannot work");
    }

    /// B got a message from A and passes its content on to C as if A had sent it there.
    #[test]
    fn a_receiver_cannot_speak_for_the_sender() {
        let (a, b, mut c) = (Device::new(1), Device::new(2), Device::new(3));
        let (_, bytes) = seal(&a.secret, &b.announcement(), &Route::Known, &hello()).unwrap();
        let [_, enc, content, signature] = split::<4>(&bytes).unwrap();
        let header = encode("message", &[&[5; 16], a.secret.public().bytes(), c.secret.public().bytes(), &c.announcement().session, b"known", &[0; 32], &[0; 32]]);
        assert!(c.open(&join(&[&header, enc, content, signature])).is_err(), "with the signature of A");
        let forged = b.secret.sign(&encode("message-signature", &[&header, enc, content]));
        assert!(c.open(&join(&[&header, enc, content, &forged])).is_err(), "with the signature of B");
    }

    /// B signs the ciphertext of A again, to look like its author.
    #[test]
    fn a_stolen_ciphertext_does_not_open_under_another_name() {
        let (a, mut b, thief) = (Device::new(1), Device::new(2), Device::new(3));
        let (_, bytes) = seal(&a.secret, &b.announcement(), &Route::Known, &hello()).unwrap();
        let [header, enc, content, _] = split::<4>(&bytes).unwrap();
        let [id, _, receiver, session, route, group, head] = decode::<7>("message", header).unwrap();
        let header = encode("message", &[id, thief.secret.public().bytes(), receiver, session, route, group, head]);
        let signature = thief.secret.sign(&encode("message-signature", &[&header, enc, content]));
        assert!(b.open(&join(&[&header, enc, content, &signature])).is_err());
    }

    #[test]
    fn each_route_allows_its_kinds_only() {
        let (a, mut b) = (Device::new(1), Device::new(2));
        let code = Body::Code { code: "482913".into(), source: "Banka".into(), app: "Messages".into() };
        let receipt = Body::Receipt { message: [1; 16], outcome: Outcome::Accepted };
        let to = b.announcement();
        let mut works = |route: Route, body: &Body| { let (_, bytes) = seal(&a.secret, &to, &route, body).unwrap(); b.open(&bytes).is_ok() };
        assert!(works(GROUP, &code) && !works(Route::Known, &code) && !works(Route::OneTime, &code));
        assert!(works(Route::Known, &hello()) && !works(Route::OneTime, &hello()));
        for route in [GROUP, Route::Known, Route::OneTime] { assert!(works(route, &receipt)); }
        assert!(!works(GROUP, &Body::Offer(b"anything".to_vec())), "an unknown body");
    }

    #[test]
    fn a_code_is_nothing_but_a_code() {
        assert!(is_code("482913") && is_code("7359") && is_code("G638152"));
        for text in ["123", "123456789", "abcdef", "rm -rf 1", "12 34", "١٢٣٤٥", ""] { assert!(!is_code(text), "{text}"); }
    }

    /// The relay must not see from the length that a message is a verification code.
    #[test]
    fn short_messages_have_one_length() {
        let (a, b) = (Device::new(1), Device::new(2));
        let length = |body: &Body| seal(&a.secret, &b.announcement(), &GROUP, body).unwrap().1.len();
        let code = Body::Code { code: "482913".into(), source: "Banka".into(), app: "Messages".into() };
        assert_eq!(length(&code), length(&hello()));
        assert_eq!(length(&code), length(&Body::Receipt { message: [1; 16], outcome: Outcome::Received }));
        let name = "x".repeat(crate::text::LONGEST_NAME);
        assert_eq!(length(&code), length(&Body::Code { code: "48291357".into(), source: name.clone(), app: name }), "the longest names");
    }

    #[test]
    fn padding_is_small_and_exact() {
        for length in (1..5_000).chain([65_535, 65_536, 399_999, MAX_TEXT]) {
            let padded = pad(vec![0; length]);
            assert_eq!(unpad(&padded).unwrap().len(), length);
            assert!(padded.len() == SHORTEST || padded.len() * 100 <= (length + 1) * 112, "{length} became {}", padded.len());
        }
        assert!(unpad(&[0; 256]).is_err() && unpad(&[]).is_err() && unpad(&[0x80]).is_err() && unpad(&[1; 256]).is_err());
    }

    #[test]
    fn the_longest_text_fits_the_relay() {
        let (a, mut b) = (Device::new(1), Device::new(2));
        let text = Body::Text("x".repeat(MAX_TEXT));
        let (_, bytes) = seal(&a.secret, &b.announcement(), &Route::Known, &text).unwrap();
        assert!(bytes.len() < 512 * 1024 - 1024, "{}", bytes.len());
        assert!(matches!(b.open(&bytes).unwrap(), Delivery::New { body, .. } if body == text));
        assert!(seal(&a.secret, &b.announcement(), &Route::Known, &Body::Text("x".repeat(MAX_TEXT + 1))).is_err());
    }

    /// RFC 9180, A.2.1, the base mode of our suite.
    #[test]
    fn known_values_of_the_standard() {
        let hex = |text: &str| -> Vec<u8> { (0..text.len()).step_by(2).map(|at| u8::from_str_radix(&text[at..at + 2], 16).unwrap()).collect() };
        let secret = <X25519HkdfSha256 as Kem>::PrivateKey::from_bytes(&hex("8057991eef8f1f1af18f4a9491d16a1ce333f695d4db8e38da75975c4478e0fb")).unwrap();
        let enc = <X25519HkdfSha256 as Kem>::EncappedKey::from_bytes(&hex("1afa08d3dec047a643885163f1180476fa7ddb54c6a8029ea33f95796bf2ac4a")).unwrap();
        let opened = hpke::single_shot_open::<ChaCha20Poly1305, HkdfSha256, X25519HkdfSha256>(
            &OpModeR::Base, &secret, &enc, &hex("4f6465206f6e2061204772656369616e2055726e"),
            &hex("1c5250d8034ec2b784ba2cfd69dbdb8af406cfe3ff938e131f0def8c8b60b4db21993c62ce81883d2dd1b51a28"), &hex("436f756e742d30"),
        ).unwrap();
        assert_eq!(opened, b"Beauty is truth, truth beauty");
    }
}
