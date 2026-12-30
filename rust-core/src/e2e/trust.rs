//! What this device knows about others, and every decision that follows from it: whose content it accepts, whom it
//! sends to, and what has to be stored first. The relay brings the material, but it decides nothing.
use super::codec::{array, broken, decode, encode, join, list, number, Hash};
use super::files::Offer;
use super::keys::{next_counter, Announcement, Card, DeviceKey, DeviceSecret, SessionKeys};
use super::log::{Action, Followed, MemberLog};
use super::meeting::{GroupPoint, Me, Met};
use super::seal::{seal, Body, Delivery, MessageId, Outcome, Route, Unopened};
use crate::{Error, Result};
use std::{collections::{HashMap, HashSet, VecDeque}, time::{Duration, Instant}};
use zeroize::Zeroizing;

const MOST_SAVED: usize = 50;
/// Enough for the receipts that are still on their way.
const MOST_SENT: usize = 1_000;
/// A device that is only behind catches up before this.
const PATIENCE: Duration = Duration::from_secs(30);

/// What a saved device may do.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Rule { Allow, Ask, Deny }

impl Rule {
    fn name(self) -> &'static [u8] { match self { Self::Allow => b"allow", Self::Ask => b"ask", Self::Deny => b"deny" } }

    fn parse(name: &[u8]) -> Result<Self> {
        match name { b"allow" => Ok(Self::Allow), b"ask" => Ok(Self::Ask), b"deny" => Ok(Self::Deny), _ => Err(broken("unknown rule")) }
    }
}

/// Which side of a one-time code this device is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Side { Host, Guest }

struct OneTime { peer: DeviceKey, side: Side, transfer: Option<String> }

/// Content from another device that this one accepts.
#[derive(Debug, PartialEq, Eq)]
pub struct Message {
    pub sender: DeviceKey,
    /// From the card of the sender, not from the relay.
    pub name: Option<String>,
    pub id: MessageId,
    pub body: Body,
    /// The user has to agree first.
    pub ask: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Arrival {
    New(Message),
    /// It came before. Only the last receipt goes out again.
    Repeated { sender: DeviceKey, id: MessageId },
    /// Read the member log from the relay, give it to [`Trust::follow`], and then give this message again.
    ReadLog,
}

/// One copy of a message, for one device.
pub struct Outgoing { pub receiver: DeviceKey, pub id: MessageId, pub bytes: Vec<u8> }

/// Why the group stands still.
#[derive(Debug, PartialEq, Eq)]
pub enum Warning {
    /// This member knows a version of the group that nobody else has shown.
    Member(DeviceKey),
    /// The relay has another version. That can be an attack or a restored database.
    Unclear,
}

enum Permission { Content { ask: bool }, Nothing, ReadLog }

/// The part of the state that the app has written to the disk for sure.
#[derive(Clone, Default)]
struct Stored { counter: u64, members: HashSet<DeviceKey>, saved: HashSet<DeviceKey> }

pub struct Trust {
    seed: Zeroizing<[u8; 32]>,
    secret: DeviceSecret,
    card: Card,
    counter: u64,
    group: Option<MemberLog>,
    saved: Vec<(DeviceKey, Rule)>,
    cards: HashMap<DeviceKey, Card>,
    /// Phones that may send verification codes to this device.
    code_senders: HashSet<DeviceKey>,

    // Only in memory from here on.
    sessions: SessionKeys,
    own: Option<Announcement>,
    announcements: HashMap<DeviceKey, Announcement>,
    one_time: Option<OneTime>,
    sent: VecDeque<(MessageId, DeviceKey)>,
    /// After a start the log of the relay comes first.
    is_current: bool,
    unknown_heads: HashMap<DeviceKey, (Hash, Instant)>,
    diverged: Option<Instant>,
    is_changed: bool,
    generation: u64,
    writing: VecDeque<(u64, Stored)>,
    stored: Stored,
}

impl Trust {
    /// A new device. `seed` comes from the random generator of the system.
    pub fn new(seed: [u8; 32], name: &str, platform: &str, now_ms: u64, now: Instant) -> Result<Self> {
        let secret = DeviceSecret::from_seed(&seed);
        let card = Card::create(&secret, name, platform, 1)?;
        let mut trust = Self::with(Zeroizing::new(seed), secret, card, now);
        trust.announce(now_ms);
        Ok(trust)
    }

    fn with(seed: Zeroizing<[u8; 32]>, secret: DeviceSecret, card: Card, now: Instant) -> Self {
        Self {
            seed, secret, card, counter: 0, group: None, saved: Vec::new(), cards: HashMap::new(), code_senders: HashSet::new(),
            sessions: SessionKeys::new(now), own: None, announcements: HashMap::new(), one_time: None, sent: VecDeque::new(), is_current: false,
            unknown_heads: HashMap::new(), diverged: None, is_changed: true, generation: 0, writing: VecDeque::new(), stored: Stored::default(),
        }
    }

    // ---- State on the disk

    /// The state of an earlier start. An error means that the device has to begin again with a new seed.
    pub fn open(package: &[u8], now_ms: u64, now: Instant) -> Result<Self> {
        let [generation, seed, card, counter, records, saved, cards, code_senders] = decode("state", package)?;
        let seed = Zeroizing::new(array(seed)?);
        let secret = DeviceSecret::from_seed(&seed);
        let card = Card::open(card)?;
        if card.key != secret.public() { return Err(broken("the stored state belongs to another device")); }
        let mut trust = Self::with(seed, secret, card, now);
        (trust.generation, trust.counter) = (number(generation)?, number(counter)?);
        let records: Vec<Vec<u8>> = list(records)?.into_iter().map(<[u8]>::to_vec).collect();
        if !records.is_empty() {
            let log = MemberLog::open(&records)?;
            if !log.has(&trust.secret.public()) { return Err(broken("the stored group does not have this device")); }
            trust.group = Some(log);
        }
        for entry in list(saved)? {
            let [key, rule] = super::codec::split(entry)?;
            trust.saved.push((DeviceKey::parse(key)?, Rule::parse(rule)?));
        }
        for card in list(cards)? { let card = Card::open(card)?; trust.cards.insert(card.key, card); }
        for key in list(code_senders)? { trust.code_senders.insert(DeviceKey::parse(key)?); }
        trust.stored = trust.snapshot();
        trust.announce(now_ms);
        Ok(trust)
    }

    /// The state that the app has to write now, if something changed. It holds the seed, so the app encrypts it.
    pub fn package(&mut self) -> Option<(u64, Zeroizing<Vec<u8>>)> {
        if !std::mem::take(&mut self.is_changed) { return None; }
        self.generation += 1;
        self.writing.push_back((self.generation, self.snapshot()));
        let records = join(&self.group.iter().flat_map(MemberLog::records).map(|record| record.bytes()).collect::<Vec<_>>());
        let saved: Vec<Vec<u8>> = self.saved.iter().map(|(key, rule)| join(&[key.bytes(), rule.name()])).collect();
        let cards = join(&self.cards.values().map(Card::bytes).collect::<Vec<_>>());
        let senders = join(&self.code_senders.iter().map(|key| &key.bytes()[..]).collect::<Vec<_>>());
        Some((self.generation, Zeroizing::new(encode("state", &[
            &self.generation.to_be_bytes(), &*self.seed, self.card.bytes(), &self.counter.to_be_bytes(), &records,
            &join(&saved.iter().map(Vec::as_slice).collect::<Vec<_>>()), &cards, &senders,
        ]))))
    }

    /// The app has written this package. Only now additions count.
    pub fn stored(&mut self, generation: u64) {
        while self.writing.front().is_some_and(|(written, _)| *written <= generation) {
            self.stored = self.writing.pop_front().expect("there is a first one").1;
        }
        if self.own.is_none() && self.stored.counter == self.counter { self.own = Some(self.sessions.announce(&self.secret, self.counter)); }
    }

    /// The app could not write. The next [`Trust::package`] has everything again.
    pub fn not_stored(&mut self) { self.is_changed = true; }

    fn snapshot(&self) -> Stored {
        Stored {
            counter: self.counter,
            members: self.group.iter().flat_map(MemberLog::members).map(|member| member.key).collect(),
            saved: self.saved.iter().map(|(key, _)| *key).collect(),
        }
    }

    // ---- This device

    pub fn key(&self) -> DeviceKey { self.secret.public() }

    pub fn card(&self) -> &Card { &self.card }

    pub fn login(&self, origin: &str, challenge: &str) -> [u8; 64] { self.secret.login(origin, challenge) }

    pub fn rename(&mut self, name: &str) -> Result<()> {
        self.card = Card::create(&self.secret, name, &self.card.platform, self.card.version + 1)?;
        self.is_changed = true;
        Ok(())
    }

    /// What the relay hands to the others. None until the app has stored its counter.
    pub fn announcement(&self) -> Option<&Announcement> { self.own.as_ref() }

    /// Changes the session key when it is time. True means that there is a new announcement after the next write.
    pub fn refresh(&mut self, now_ms: u64, now: Instant) -> bool {
        let is_new = self.sessions.refresh(now);
        if is_new { self.announce(now_ms); }
        is_new
    }

    fn announce(&mut self, now_ms: u64) {
        self.counter = next_counter(now_ms, self.counter);
        self.own = None;
        self.is_changed = true;
    }

    /// This device for a meeting.
    pub fn me(&self) -> Result<Me<'_>> { Ok(Me { secret: &self.secret, card: &self.card, session: self.own.as_ref().ok_or(Error::Busy)? }) }

    // ---- Other devices

    /// Takes a card from the relay. Only the newest one of a device that we know counts.
    pub fn learn_card(&mut self, bytes: &[u8]) -> Result<()> {
        let card = Card::open(bytes)?;
        if self.knows(&card.key) { self.keep_card(card); }
        Ok(())
    }

    fn keep_card(&mut self, card: Card) {
        if self.cards.get(&card.key).is_none_or(|known| known.version < card.version) {
            self.cards.insert(card.key, card);
            self.is_changed = true;
        }
    }

    /// Takes a session announcement from the relay. An older one than ours changes nothing.
    pub fn learn_announcement(&mut self, bytes: &[u8]) -> Result<()> {
        let announcement = Announcement::open(bytes)?;
        if self.knows(&announcement.key) { self.keep_announcement(announcement); }
        Ok(())
    }

    fn keep_announcement(&mut self, announcement: Announcement) {
        if self.announcements.get(&announcement.key).is_none_or(|known| known.counter < announcement.counter) {
            self.announcements.insert(announcement.key, announcement);
        }
    }

    fn knows(&self, key: &DeviceKey) -> bool {
        self.is_member(key) || self.rule(key).is_some() || self.one_time.as_ref().is_some_and(|one| one.peer == *key)
    }

    pub fn name(&self, key: &DeviceKey) -> Option<&str> { self.cards.get(key).map(|card| card.name.as_str()) }

    pub fn rule(&self, key: &DeviceKey) -> Option<Rule> { self.saved.iter().find(|(saved, _)| saved == key).map(|(_, rule)| *rule) }

    /// Saves a device after a meeting.
    pub fn save(&mut self, card: &Card, rule: Rule) -> Result<()> {
        if self.rule(&card.key).is_none() {
            if self.saved.len() == MOST_SAVED { return Err(Error::Invalid("too many saved devices".into())); }
            self.saved.push((card.key, rule));
        }
        self.keep_card(card.clone());
        self.set_rule(&card.key, rule);
        Ok(())
    }

    pub fn set_rule(&mut self, key: &DeviceKey, rule: Rule) {
        for (saved, old) in &mut self.saved { if saved == key { *old = rule; } }
        self.is_changed = true;
    }

    pub fn forget(&mut self, key: &DeviceKey) {
        self.saved.retain(|(saved, _)| saved != key);
        self.drop_strangers();
    }

    pub fn allow_codes(&mut self, key: &DeviceKey, is_allowed: bool) {
        if is_allowed && self.is_member(key) { self.code_senders.insert(*key); } else { self.code_senders.remove(key); }
        self.is_changed = true;
    }

    fn drop_strangers(&mut self) {
        let known: HashSet<DeviceKey> = self.cards.keys().chain(self.announcements.keys()).filter(|key| self.knows(key)).copied().collect();
        self.cards.retain(|key, _| known.contains(key));
        self.announcements.retain(|key, _| known.contains(key));
        let members = self.snapshot().members;
        self.code_senders.retain(|key| members.contains(key));
        self.unknown_heads.retain(|key, _| members.contains(key));
        self.is_changed = true;
    }

    // ---- The group

    pub fn group(&self) -> Option<&MemberLog> { self.group.as_ref() }

    fn is_member(&self, key: &DeviceKey) -> bool { self.group.as_ref().is_some_and(|log| log.has(key)) }

    /// A member whose addition is on the disk. A removal counts at once.
    fn is_settled_member(&self, key: &DeviceKey) -> bool { self.is_member(key) && self.stored.members.contains(key) }

    /// The group for M2 and Q2. For a transfer it is the default value.
    pub fn point(&self) -> Option<GroupPoint> { self.group.as_ref().map(|log| GroupPoint { group: log.group(), head: log.head() }) }

    pub fn create_group(&mut self) -> Result<()> {
        if self.group.is_some() { return Err(Error::Invalid("this device is in a group already".into())); }
        self.group = Some(MemberLog::create(&self.secret));
        (self.is_current, self.is_changed) = (true, true);
        Ok(())
    }

    /// The record that adds the guest of a meeting, for the relay. After a `conflict` the device follows the log and calls
    /// this again. None means that the guest has been added.
    pub fn add(&self, guest: &Met, now: Instant) -> Result<Option<Vec<u8>>> {
        let log = self.group.as_ref().filter(|log| log.group() == guest.group.group).ok_or_else(|| broken("the meeting was for another group"))?;
        if log.has_added(&guest.transcript) { return Ok(None); }
        if now >= guest.until { return Err(Error::Timeout("the meeting".into())); }
        log.sign(&self.secret, Action::Add(guest.transcript), &guest.card.key).map(Some)
    }

    /// The record for a removal, for leaving or for undo. After a `conflict` the user decides again.
    pub fn change(&self, action: Action, subject: &DeviceKey) -> Result<Vec<u8>> {
        if matches!(action, Action::Create | Action::Add(_)) { return Err(Error::Invalid("this needs a meeting".into())); }
        self.group.as_ref().ok_or_else(|| Error::Invalid("this device is in no group".into()))?.sign(&self.secret, action, subject)
    }

    /// The guest reads the log of its new group after a meeting. An error means that it does not have its record yet.
    pub fn enter(&mut self, host: &Met, records: &[Vec<u8>]) -> Result<()> {
        if self.group.is_some() { return Err(Error::Invalid("this device is in a group already".into())); }
        let log = MemberLog::open(records)?;
        if !log.welcomes(&self.key(), &host.card.key, &host.transcript, &host.group.group, &host.group.head) { return Err(broken("this is not the group of the other device")); }
        self.group = Some(log);
        (self.is_current, self.is_changed) = (true, true);
        self.meet(host);
        Ok(())
    }

    /// Keeps name and session of a device after a meeting. It has to be a member, saved, or the other side of a code.
    pub fn meet(&mut self, met: &Met) {
        if !self.knows(&met.card.key) { return; }
        self.keep_card(met.card.clone());
        self.keep_announcement(met.session.clone());
    }

    /// Takes the records that the relay has from `start` on. A device that was removed forgets the group.
    pub fn follow(&mut self, start: u64, records: &[Vec<u8>], now: Instant) -> Result<Followed> {
        let me = self.key();
        let log = self.group.as_mut().ok_or_else(|| Error::Invalid("this device is in no group".into()))?;
        let before = log.head();
        let followed = log.follow(start, records);
        let (is_in, has_grown) = (log.has(&me), log.head() != before);
        self.is_changed |= has_grown;
        match &followed {
            Ok(Followed::Diverged) => { self.diverged.get_or_insert(now); }
            Ok(_) => (self.is_current, self.diverged) = (true, None),
            Err(_) => {}
        }
        if !is_in { self.leave_locally(); } else if has_grown {
            let log = self.group.as_ref().expect("checked above");
            self.unknown_heads.retain(|_, (head, _)| log.place(head).is_none());
            self.drop_strangers();
        }
        followed
    }

    /// Forgets the group only on this device: after a conflict, or because it is no member any more.
    pub fn leave_locally(&mut self) {
        (self.group, self.diverged, self.is_current) = (None, None, false);
        self.unknown_heads.clear();
        self.drop_strangers();
    }

    fn is_stopped(&self) -> bool { self.group.is_none() || !self.is_current || self.diverged.is_some() || !self.unknown_heads.is_empty() }

    /// What to tell the user when the group stands still for longer than a device needs to catch up.
    pub fn warning(&self, now: Instant) -> Option<Warning> {
        let is_long = |since: &Instant| now.duration_since(*since) >= PATIENCE;
        if self.diverged.as_ref().is_some_and(is_long) { return Some(Warning::Unclear); }
        self.unknown_heads.iter().filter(|(_, (_, since))| is_long(since)).min_by_key(|(_, (_, since))| *since).map(|(key, _)| Warning::Member(*key))
    }

    // ---- One-time codes

    /// After a meeting with the purpose `transfer`. It replaces an earlier one.
    pub fn begin_one_time(&mut self, met: &Met, side: Side) {
        self.one_time = Some(OneTime { peer: met.card.key, side, transfer: None });
        self.meet(met);
    }

    /// The transfer is over, or both devices have it in their stored lists.
    pub fn end_one_time(&mut self) {
        self.one_time = None;
        self.drop_strangers();
    }

    // ---- Messages

    /// Seals a message for every other member that has announced a session.
    pub fn seal_for_group(&mut self, body: &Body) -> Result<Vec<Outgoing>> {
        let point = self.point().ok_or_else(|| Error::Invalid("this device is in no group".into()))?;
        if self.is_stopped() { return Err(stopped()); }
        let me = self.key();
        let receivers: Vec<DeviceKey> = self.group.iter().flat_map(MemberLog::members).map(|member| member.key)
            .filter(|key| *key != me && self.stored.members.contains(key) && self.announcements.contains_key(key)).collect();
        receivers.iter().map(|key| self.seal(key, &Route::Group(point), body)).collect()
    }

    /// Seals a message for one device over the first route that both have: group, saved, one-time.
    pub fn seal_for(&mut self, receiver: &DeviceKey, body: &Body) -> Result<Outgoing> {
        let route = if self.is_settled_member(receiver) && !self.is_stopped() { Route::Group(self.point().expect("a member has a group")) }
            else if self.stored.saved.contains(receiver) && self.rule(receiver).is_some() { Route::Known }
            else if self.one_time.as_ref().is_some_and(|one| one.peer == *receiver) { Route::OneTime }
            else if self.is_member(receiver) { return Err(stopped()); }
            else { return Err(Error::Invalid("this device does not know the receiver".into())); };
        self.seal(receiver, &route, body)
    }

    /// Answers a message. That needs no permission, because the other device waits for it.
    pub fn receipt(&self, sender: &DeviceKey, message: MessageId, outcome: Outcome) -> Result<Outgoing> {
        let session = self.announcements.get(sender).ok_or_else(offline)?;
        let route = if self.is_member(sender) { Route::Group(self.point().expect("a member has a group")) }
            else if self.rule(sender).is_some() { Route::Known } else { Route::OneTime };
        let (id, bytes) = seal(&self.secret, session, &route, &Body::Receipt { message, outcome })?;
        Ok(Outgoing { receiver: *sender, id, bytes })
    }

    fn seal(&mut self, receiver: &DeviceKey, route: &Route, body: &Body) -> Result<Outgoing> {
        let session = self.announcements.get(receiver).ok_or_else(offline)?;
        let (id, bytes) = seal(&self.secret, session, route, body)?;
        if self.sent.len() == MOST_SENT { self.sent.pop_front(); }
        self.sent.push_back((id, *receiver));
        Ok(Outgoing { receiver: *receiver, id, bytes })
    }

    /// Opens a message, if its sender may send it. `has_read_log` says that the log was read because of this message.
    pub fn receive(&mut self, bytes: &[u8], has_read_log: bool, now: Instant) -> Result<Arrival> {
        let message = Unopened::read(bytes, &self.key(), &self.sessions, now)?;
        let refused = || Error::Rejected { reason: "not_allowed".into(), message: "A device sent something that it may not send.".into() };
        let ask = match self.permission(&message, has_read_log, now) {
            Permission::ReadLog => return Ok(Arrival::ReadLog),
            Permission::Content { ask } => Some(ask),
            // Then only a receipt can be welcome, and what it is shows inside.
            Permission::Nothing if self.sent.iter().any(|(_, to)| *to == message.sender) => None,
            Permission::Nothing => return Err(refused()),
        };
        let route = message.route;
        let (sender, id, body) = match message.admit().open(&mut self.sessions, now)? {
            Delivery::Repeated { sender, id } => return Ok(Arrival::Repeated { sender, id }),
            Delivery::New { sender, id, body } => (sender, id, body),
        };
        let is_welcome = match &body {
            Body::Receipt { message, .. } => self.sent.contains(&(*message, sender)),
            _ if ask.is_none() => false,
            Body::Text(_) => true,
            Body::Code { .. } => self.code_senders.contains(&sender),
            Body::Offer(offer) => route != Route::OneTime || self.is_the_one_transfer(&Offer::open(offer)?.transfer),
        };
        if !is_welcome { return Err(refused()); }
        Ok(Arrival::New(Message { sender, name: self.name(&sender).map(str::to_owned), id, body, ask: ask.unwrap_or(false) }))
    }

    fn is_the_one_transfer(&mut self, transfer: &str) -> bool {
        let Some(one) = &mut self.one_time else { return false };
        one.transfer.get_or_insert_with(|| transfer.to_owned()) == transfer
    }

    fn permission(&mut self, message: &Unopened, has_read_log: bool, now: Instant) -> Permission {
        let sender = message.sender;
        match message.route {
            Route::Group(point) => {
                let Some(log) = self.group.as_ref().filter(|log| log.group() == point.group) else { return Permission::Nothing };
                let is_unknown = log.place(&point.head).is_none();
                if (is_unknown || !self.is_current) && !has_read_log { return Permission::ReadLog; }
                if is_unknown && log.has(&sender) { self.unknown_heads.entry(sender).or_insert((point.head, now)).0 = point.head; }
                if self.is_settled_member(&sender) && !self.is_stopped() { Permission::Content { ask: false } } else { Permission::Nothing }
            }
            Route::Known => match self.rule(&sender) {
                Some(rule @ (Rule::Allow | Rule::Ask)) if self.stored.saved.contains(&sender) => Permission::Content { ask: rule == Rule::Ask },
                _ => Permission::Nothing,
            },
            // The user of the guest has entered the code, so nobody has to ask again.
            Route::OneTime if self.one_time.as_ref().is_some_and(|one| one.peer == sender && one.side == Side::Guest) => Permission::Content { ask: false },
            Route::OneTime => Permission::Nothing,
        }
    }
}

fn stopped() -> Error { Error::Rejected { reason: "group_stopped".into(), message: "The group cannot be used until all devices know the same members.".into() } }

fn offline() -> Error { Error::Rejected { reason: "offline".into(), message: "The other device is not connected.".into() } }

#[cfg(test)]
mod tests {
    use super::*;
    use crate::e2e::{files::Content, meeting::{Purpose, QrGuest, QrHost}};

    struct Device { trust: Trust, now: Instant }

    impl Device {
        fn new(n: u8, name: &str) -> Self {
            let now = Instant::now();
            let mut device = Self { trust: Trust::new([n; 32], name, "test", 1_000, now).unwrap(), now };
            device.write();
            device
        }
        /// The app writes the state and reports it.
        fn write(&mut self) -> Vec<u8> {
            self.trust.is_changed = true;
            let (generation, package) = self.trust.package().unwrap();
            self.trust.stored(generation);
            package.to_vec()
        }
        fn restart(&mut self) {
            let package = self.write();
            self.trust = Trust::open(&package, 1_000, self.now).unwrap();
            self.write();
        }
        fn key(&self) -> DeviceKey { self.trust.key() }
        fn hears(&mut self, other: &Device) { self.trust.learn_announcement(other.trust.announcement().unwrap().bytes()).unwrap(); }
        fn receive(&mut self, bytes: &[u8]) -> Result<Arrival> { self.trust.receive(bytes, false, self.now) }
        fn follow(&mut self, relay: &Relay) -> Result<Followed> { let now = self.now; let result = self.trust.follow(0, &relay.0, now); self.write(); result }
        fn sends(&mut self, to: &DeviceKey, body: &Body) -> Vec<u8> { self.trust.seal_for(to, body).unwrap().bytes }
    }

    /// An honest relay: it appends only what continues the log.
    #[derive(Clone)]
    struct Relay(Vec<Vec<u8>>);

    impl Relay {
        fn append(&mut self, record: Vec<u8>) -> bool {
            self.0.push(record);
            let is_valid = MemberLog::open(&self.0).is_ok();
            if !is_valid { self.0.pop(); }
            is_valid
        }
    }

    fn records(device: &Device) -> Vec<Vec<u8>> { device.trust.group().unwrap().records().iter().map(|record| record.bytes().to_vec()).collect() }

    /// Both sides of a complete meeting: first what the host knows about the guest, then the other way.
    fn meeting(host: &Device, guest: &Device, purpose: Purpose) -> (Met, Met) {
        let point = if purpose == Purpose::Join { host.trust.point().unwrap() } else { GroupPoint::default() };
        let mut shown = QrHost::show(host.trust.me().unwrap(), purpose, "482913", point, host.now).unwrap();
        let (scans, q1) = QrGuest::scan(guest.trust.me().unwrap(), &shown.text(), host.now).unwrap();
        let (accepts, q2) = shown.answer(host.trust.me().unwrap(), &q1, host.now).unwrap();
        let (met_host, q3) = scans.finish(guest.trust.me().unwrap(), &q2, host.now).unwrap();
        (accepts.finish(&q3, host.now).unwrap(), met_host)
    }

    fn join(host: &mut Device, guest: &mut Device, relay: &mut Relay) {
        let (met_guest, met_host) = meeting(host, guest, Purpose::Join);
        assert!(relay.append(host.trust.add(&met_guest, host.now).unwrap().unwrap()));
        host.follow(relay).unwrap();
        host.trust.meet(&met_guest);
        guest.trust.enter(&met_host, &relay.0).unwrap();
        guest.write();
    }

    /// The first device made the group and added the others. Everybody knows everybody.
    fn group(names: &[&str]) -> (Vec<Device>, Relay) {
        let mut devices: Vec<Device> = (1..).zip(names).map(|(n, name)| Device::new(n, name)).collect();
        let (first, others) = devices.split_first_mut().unwrap();
        first.trust.create_group().unwrap();
        first.write();
        let mut relay = Relay(records(first));
        for guest in others.iter_mut() { join(first, guest, &mut relay); }
        for device in &mut devices { device.follow(&relay).unwrap(); }
        for a in 0..devices.len() { for b in 0..devices.len() {
            let (announcement, card) = (devices[b].trust.announcement().unwrap().bytes().to_vec(), devices[b].trust.card().bytes().to_vec());
            devices[a].trust.learn_announcement(&announcement).unwrap();
            devices[a].trust.learn_card(&card).unwrap();
        } }
        (devices, relay)
    }

    fn hello() -> Body { Body::Text("Merhaba".into()) }
    fn code() -> Body { Body::Code { code: "482913".into(), source: "Banka".into(), app: "Messages".into() } }
    fn is_new(arrival: Result<Arrival>) -> bool { matches!(arrival, Ok(Arrival::New(_))) }

    #[test]
    fn a_text_reaches_the_whole_group_and_is_answered() {
        let (mut devices, _) = group(&["Mac", "Phone", "PC"]);
        let copies = devices[0].trust.seal_for_group(&hello()).unwrap();
        assert_eq!(copies.len(), 2);
        for copy in copies {
            let receiver = devices.iter().position(|device| device.key() == copy.receiver).unwrap();
            let Arrival::New(message) = devices[receiver].receive(&copy.bytes).unwrap() else { panic!("not new") };
            assert_eq!((message.name.as_deref(), &message.body, message.ask), (Some("Mac"), &hello(), false));
            let receipt = devices[receiver].trust.receipt(&message.sender, message.id, Outcome::Received).unwrap();
            assert!(is_new(devices[0].receive(&receipt.bytes)));
            assert!(matches!(devices[receiver].receive(&copy.bytes).unwrap(), Arrival::Repeated { .. }));
        }
    }

    #[test]
    fn a_removal_counts_at_once_and_an_addition_after_the_write() {
        let (mut devices, mut relay) = group(&["Mac", "Phone"]);
        let mut third = Device::new(9, "PC");
        let (met_guest, met_host) = meeting(&devices[0], &third, Purpose::Join);
        assert!(relay.append(devices[0].trust.add(&met_guest, devices[0].now).unwrap().unwrap()));
        third.trust.enter(&met_host, &relay.0).unwrap();
        third.write();
        let mac = &mut devices[0];
        mac.trust.follow(0, &relay.0, mac.now).unwrap();
        mac.trust.meet(&met_guest);
        assert!(mac.trust.seal_for(&third.key(), &hello()).is_err(), "the new log is not on the disk yet");
        mac.write();
        assert!(mac.trust.seal_for(&third.key(), &hello()).is_ok());
        let late = third.sends(&mac.key(), &hello());
        assert!(relay.append(mac.trust.change(Action::Remove, &third.key()).unwrap()));
        mac.trust.follow(0, &relay.0, mac.now).unwrap();
        assert!(mac.trust.seal_for(&third.key(), &hello()).is_err(), "no write was needed");
        assert!(mac.receive(&late).is_err());
        assert_eq!(mac.trust.name(&third.key()), None);
        third.follow(&relay).unwrap();
        assert!(third.trust.group().is_none(), "the removed device forgets the group");
    }

    #[test]
    fn a_device_that_is_behind_reads_the_log_first() {
        let (mut devices, mut relay) = group(&["Mac", "Phone"]);
        let mut third = Device::new(9, "PC");
        { let (mac, _) = devices.split_first_mut().unwrap(); join(mac, &mut third, &mut relay); }
        let phone = &mut devices[1];
        third.hears(phone);
        let bytes = third.sends(&phone.key(), &hello());
        assert_eq!(phone.receive(&bytes).unwrap(), Arrival::ReadLog);
        phone.follow(&relay).unwrap();
        assert!(is_new(phone.trust.receive(&bytes, true, phone.now)));
    }

    /// The first finding of the discussion: a message of the old group arrives in the new one.
    #[test]
    fn a_late_message_of_an_old_group_changes_nothing() {
        let (mut devices, _) = group(&["Mac", "Phone"]);
        let (mac, phone) = devices.split_at_mut(1);
        let (mac, phone) = (&mut mac[0], &mut phone[0]);
        let late = mac.sends(&phone.key(), &hello());
        for device in [&mut *mac, &mut *phone] { device.trust.leave_locally(); device.write(); }
        mac.trust.create_group().unwrap();
        mac.write();
        let mut relay = Relay(records(mac));
        join(mac, phone, &mut relay);
        assert!(phone.receive(&late).is_err());
        assert!(!phone.trust.is_stopped());
        let bytes = mac.sends(&phone.key(), &hello());
        assert!(is_new(phone.receive(&bytes)));
    }

    #[test]
    fn an_invented_head_stops_the_group_until_its_author_is_removed() {
        let (mut devices, mut relay) = group(&["Mac", "Phone", "Liar"]);
        let liar = devices.pop().unwrap();
        let mac = &mut devices[0];
        let point = GroupPoint { group: liar.trust.point().unwrap().group, head: [66; 32] };
        let (_, bytes) = seal(&liar.trust.secret, mac.trust.announcement().unwrap(), &Route::Group(point), &hello()).unwrap();
        assert_eq!(mac.receive(&bytes).unwrap(), Arrival::ReadLog);
        mac.follow(&relay).unwrap();
        assert!(mac.trust.receive(&bytes, true, mac.now).is_err());
        assert!(mac.trust.seal_for_group(&hello()).is_err());
        assert_eq!((mac.trust.warning(mac.now), mac.trust.warning(mac.now + PATIENCE)), (None, Some(Warning::Member(liar.key()))));
        assert!(relay.append(mac.trust.change(Action::Remove, &liar.key()).unwrap()), "removing works while the group stands still");
        mac.follow(&relay).unwrap();
        assert!(mac.trust.seal_for_group(&hello()).is_ok() && mac.trust.warning(mac.now + PATIENCE).is_none());
    }

    #[test]
    fn a_stranger_cannot_stop_the_group() {
        let (mut devices, _) = group(&["Mac", "Phone"]);
        let (stranger, mac) = (Device::new(9, "Stranger"), &mut devices[0]);
        let point = GroupPoint { group: mac.trust.point().unwrap().group, head: [66; 32] };
        let (_, bytes) = seal(&stranger.trust.secret, mac.trust.announcement().unwrap(), &Route::Group(point), &hello()).unwrap();
        assert!(mac.trust.receive(&bytes, true, mac.now).is_err() && !mac.trust.is_stopped());
    }

    /// The relay and the removed "Thief" continue the log from before the removal.
    #[test]
    fn another_version_of_the_group_stops_it() {
        let (mut devices, mut relay) = group(&["Mac", "Phone", "Thief"]);
        let mut forked = relay.clone();
        assert!(forked.append(devices[2].trust.change(Action::Remove, &devices[1].key()).unwrap()));
        let mac = &mut devices[0];
        assert!(relay.append(mac.trust.change(Action::Remove, &DeviceSecret::from_seed(&[3; 32]).public()).unwrap()));
        mac.follow(&relay).unwrap();
        assert_eq!(mac.follow(&forked).unwrap(), Followed::Diverged);
        assert!(mac.trust.seal_for_group(&hello()).is_err());
        assert_eq!(mac.trust.warning(mac.now + PATIENCE), Some(Warning::Unclear));
        mac.follow(&relay).unwrap();
        assert!(mac.trust.seal_for_group(&hello()).is_ok(), "the relay has the right log again");
    }

    #[test]
    fn codes_come_only_from_phones_that_the_user_chose() {
        let (mut devices, _) = group(&["Mac", "Phone"]);
        let (mac, phone) = devices.split_at_mut(1);
        let (mac, phone) = (&mut mac[0], &mut phone[0]);
        let first = phone.sends(&mac.key(), &code());
        assert!(mac.receive(&first).is_err());
        mac.trust.allow_codes(&phone.key(), true);
        let second = phone.sends(&mac.key(), &code());
        assert!(is_new(mac.receive(&second)));
        mac.restart();
        phone.hears(mac);
        let third = phone.sends(&mac.key(), &code());
        assert!(mac.trust.code_senders.contains(&phone.key()) && !is_new(mac.receive(&third)), "after a start the log comes first");
    }

    #[test]
    fn the_rule_of_a_saved_device_is_the_one_of_the_receiver() {
        let (mut mac, mut friend) = (Device::new(1, "Mac"), Device::new(2, "Friend"));
        let (met_friend, met_mac) = meeting(&mac, &friend, Purpose::Transfer);
        friend.trust.save(&met_mac.card, Rule::Allow).unwrap();
        friend.write();
        friend.hears(&mac);
        let bytes = friend.sends(&mac.key(), &hello());
        assert!(mac.receive(&bytes).is_err(), "the Mac has not saved the friend");
        mac.trust.save(&met_friend.card, Rule::Ask).unwrap();
        assert!(mac.receive(&bytes).is_err(), "and not written it");
        mac.write();
        mac.hears(&friend);
        let mut send = |mac: &mut Device| { let bytes = friend.sends(&mac.key(), &hello()); mac.receive(&bytes) };
        assert!(matches!(send(&mut mac), Ok(Arrival::New(Message { ask: true, .. }))));
        mac.trust.set_rule(&met_friend.card.key, Rule::Allow);
        assert!(matches!(send(&mut mac), Ok(Arrival::New(Message { ask: false, .. }))));
        mac.trust.set_rule(&met_friend.card.key, Rule::Deny);
        assert!(send(&mut mac).is_err());
        mac.trust.forget(&met_friend.card.key);
        assert!(send(&mut mac).is_err());
    }

    /// Only the Mac saved the other one, so the other one does not know the Mac when the receipt comes.
    #[test]
    fn a_receipt_needs_a_message_and_nothing_else() {
        let (mut mac, mut friend) = (Device::new(1, "Mac"), Device::new(2, "Friend"));
        let (met_friend, met_mac) = meeting(&mac, &friend, Purpose::Transfer);
        mac.trust.save(&met_friend.card, Rule::Allow).unwrap();
        friend.trust.save(&met_mac.card, Rule::Allow).unwrap();
        mac.write();
        friend.write();
        mac.hears(&friend);
        friend.hears(&mac);
        let bytes = friend.sends(&mac.key(), &hello());
        let Arrival::New(message) = mac.receive(&bytes).unwrap() else { panic!("not new") };
        friend.trust.forget(&mac.key());
        let receipt = mac.trust.receipt(&friend.key(), message.id, Outcome::Accepted).unwrap();
        assert!(is_new(friend.receive(&receipt.bytes)));
        let invented = mac.trust.receipt(&friend.key(), [7; 16], Outcome::Accepted).unwrap();
        assert!(friend.receive(&invented.bytes).is_err());
        let text = mac.sends(&friend.key(), &hello());
        assert!(friend.receive(&text).is_err(), "nothing else comes in on the way of a receipt");
    }

    #[test]
    fn a_one_time_code_brings_one_file_and_nothing_else() {
        let (mut mac, mut guest) = (Device::new(1, "Mac"), Device::new(2, "Guest"));
        let (met_guest, met_mac) = meeting(&mac, &guest, Purpose::Transfer);
        mac.trust.begin_one_time(&met_guest, Side::Host);
        guest.trust.begin_one_time(&met_mac, Side::Guest);
        let offer = || Offer::new("a.pdf", "", Content::File, 5, [1; 32]).unwrap().body();
        let first = Body::Offer(offer());
        let mut send = |guest: &mut Device, body: &Body| { let bytes = mac.sends(&guest.key(), body); guest.receive(&bytes) };
        assert!(send(&mut guest, &hello()).is_err());
        assert!(is_new(send(&mut guest, &first)) && is_new(send(&mut guest, &first)), "sealed again for the same transfer");
        assert!(send(&mut guest, &Body::Offer(offer())).is_err(), "a second file");
        guest.trust.end_one_time();
        assert!(send(&mut guest, &first).is_err());
        assert!(guest.trust.seal_for(&met_mac.card.key, &hello()).is_err());
    }

    #[test]
    fn the_guest_of_a_code_cannot_send() {
        let (mut mac, mut guest) = (Device::new(1, "Mac"), Device::new(2, "Guest"));
        let (met_guest, met_mac) = meeting(&mac, &guest, Purpose::Transfer);
        mac.trust.begin_one_time(&met_guest, Side::Host);
        guest.trust.begin_one_time(&met_mac, Side::Guest);
        let bytes = guest.sends(&mac.key(), &Body::Offer(Offer::new("a", "", Content::File, 5, [1; 32]).unwrap().body()));
        assert!(mac.receive(&bytes).is_err());
    }

    #[test]
    fn a_lost_answer_does_not_add_twice() {
        let (mut mac, guest) = (Device::new(1, "Mac"), Device::new(2, "Phone"));
        mac.trust.create_group().unwrap();
        mac.write();
        let mut relay = Relay(records(&mac));
        let (met, _) = meeting(&mac, &guest, Purpose::Join);
        assert!(relay.append(mac.trust.add(&met, mac.now).unwrap().unwrap()));
        mac.follow(&relay).unwrap();
        assert!(mac.trust.add(&met, mac.now).unwrap().is_none());
        let (late, _) = meeting(&mac, &guest, Purpose::Join);
        assert!(mac.trust.add(&late, late.until).is_err(), "the guest does not wait any more");
        assert!(mac.trust.change(Action::Add([1; 32]), &guest.key()).is_err(), "nobody joins without a meeting");
    }

    #[test]
    fn a_guest_enters_only_the_group_of_its_host() {
        let (mut mac, mut guest, mut relay_device) = (Device::new(1, "Mac"), Device::new(2, "Phone"), Device::new(3, "Mac"));
        for device in [&mut mac, &mut relay_device] { device.trust.create_group().unwrap(); device.write(); }
        let (_, met_mac) = meeting(&mac, &guest, Purpose::Join);
        let mut false_group = Relay(records(&relay_device));
        let (met_guest, _) = meeting(&relay_device, &guest, Purpose::Join);
        assert!(false_group.append(relay_device.trust.add(&met_guest, relay_device.now).unwrap().unwrap()));
        assert!(guest.trust.enter(&met_mac, &false_group.0).is_err());
        assert!(guest.trust.enter(&met_mac, &records(&mac)).is_err(), "before the host added it");
        assert!(guest.trust.group().is_none());
    }

    #[test]
    fn the_state_comes_back() {
        let (mut devices, relay) = group(&["Mac", "Phone"]);
        let (mac, phone) = devices.split_at_mut(1);
        let (mac, phone) = (&mut mac[0], &mut phone[0]);
        let old_session = mac.trust.announcement().unwrap().clone();
        let to_old = phone.sends(&mac.key(), &hello());
        mac.restart();
        assert_eq!((mac.trust.name(&phone.key()), mac.trust.group().unwrap().members().len()), (Some("Phone"), 2));
        assert!(mac.trust.announcement().unwrap().counter > old_session.counter, "although the clock stood still");
        assert!(mac.receive(&to_old).is_err(), "a message from before the start does not come again");
        phone.hears(mac);
        phone.trust.learn_announcement(old_session.bytes()).unwrap();
        let bytes = phone.sends(&mac.key(), &hello());
        assert_eq!(mac.receive(&bytes).unwrap(), Arrival::ReadLog, "the old announcement did not win");
        assert!(mac.trust.seal_for_group(&hello()).is_err());
        mac.follow(&relay).unwrap();
        assert!(is_new(mac.trust.receive(&bytes, true, mac.now)));
    }

    /// The app wrote the state, the group went on, and then the power failed before the next write.
    #[test]
    fn an_older_state_catches_up() {
        let (mut devices, mut relay) = group(&["Mac", "Phone", "PC"]);
        let old = devices[0].write();
        let pc = devices[2].key();
        assert!(relay.append(devices[0].trust.change(Action::Remove, &pc).unwrap()));
        let mac = &mut devices[0];
        mac.trust.follow(0, &relay.0, mac.now).unwrap();
        mac.trust = Trust::open(&old, 2_000, mac.now).unwrap();
        mac.write();
        assert!(mac.trust.seal_for(&pc, &hello()).is_err(), "it does not send before it has read the log");
        assert_eq!(mac.follow(&relay).unwrap(), Followed::Grew(1));
        assert!(!mac.trust.is_member(&pc));
    }

    /// The encryption of the app protects every byte. This is the second line, for the seed, the cards and the log.
    #[test]
    fn a_damaged_state_is_not_used() {
        let (mut devices, _) = group(&["Mac", "Phone"]);
        let package = devices[0].write();
        assert!(Trust::open(&package, 1, Instant::now()).is_ok());
        let seed = package.windows(32).position(|part| part == [1; 32]).unwrap();
        for at in [0, seed, seed + 31, seed + 100, package.len() / 2, package.len() - 1] {
            let mut changed = package.clone();
            changed[at] ^= 1;
            assert!(Trust::open(&changed, 1, Instant::now()).is_err(), "byte {at}");
        }
        assert!(Trust::open(&package[..package.len() - 1], 1, Instant::now()).is_err());
    }

    #[test]
    fn nothing_is_announced_before_it_is_stored() {
        let mut trust = Trust::new([1; 32], "Mac", "macos", 1_000, Instant::now()).unwrap();
        assert!(trust.announcement().is_none() && trust.me().is_err());
        let (first, _) = trust.package().unwrap();
        assert!(trust.package().is_none(), "nothing changed since");
        trust.not_stored();
        let (second, _) = trust.package().unwrap();
        trust.stored(second);
        assert!(second > first && trust.announcement().is_some());
    }
}
