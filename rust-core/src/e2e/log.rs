//! The member log: who is in a group. Members sign its records, and the relay only stores them.
use super::codec::{array, broken, decode, encode, number, split, Hash};
use super::keys::{object_hash, DeviceKey, DeviceSecret};
use super::random;
use crate::{Error, Result};
use std::collections::HashMap;

pub const MOST_MEMBERS: usize = 5;
/// Only `add` ends here. Members can always be removed.
pub const MOST_RECORDS: u64 = 5_000;
const NONE: Hash = [0; 32];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Create,
    /// The hash is the transcript of the meeting.
    Add(Hash),
    Remove,
    Leave,
    /// Takes back the `add` with this transcript, and everybody that came in through it.
    Undo(Hash),
}

impl Action {
    fn fields(self) -> (&'static [u8], Hash) {
        match self {
            Self::Create => (b"create", NONE), Self::Remove => (b"remove", NONE), Self::Leave => (b"leave", NONE),
            Self::Add(meeting) => (b"add", meeting), Self::Undo(meeting) => (b"undo", meeting),
        }
    }

    fn parse(name: &[u8], meeting: Hash) -> Result<Self> {
        match (name, meeting == NONE) {
            (b"create", true) => Ok(Self::Create), (b"remove", true) => Ok(Self::Remove), (b"leave", true) => Ok(Self::Leave),
            (b"add", false) => Ok(Self::Add(meeting)), (b"undo", false) => Ok(Self::Undo(meeting)),
            _ => Err(broken("unknown action")),
        }
    }
}

/// A record with a valid signature. Whether it fits into a log is another question.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Record {
    pub action: Action,
    pub subject: DeviceKey,
    pub actor: DeviceKey,
    pub index: u64,
    pub hash: Hash,
    group: Hash,
    previous: Hash,
    bytes: Vec<u8>,
}

impl Record {
    pub fn open(bytes: &[u8]) -> Result<Self> {
        let [content, signature] = split(bytes)?;
        let [group, index, previous, action, subject, actor, meeting, nonce] = decode("record", content)?;
        let actor = DeviceKey::parse(actor)?;
        actor.verify(content, signature)?;
        array::<32>(nonce)?;
        Ok(Self {
            action: Action::parse(action, array(meeting)?)?, subject: DeviceKey::parse(subject)?, actor, index: number(index)?,
            hash: object_hash("record-hash", bytes), group: array(group)?, previous: array(previous)?, bytes: bytes.to_vec(),
        })
    }

    pub fn bytes(&self) -> &[u8] { &self.bytes }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Member {
    pub key: DeviceKey,
    /// The meetings that brought it into the group: those of the member that added it, then its own.
    lineage: Vec<Hash>,
}

/// A log that follows all rules, from its first record on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MemberLog { records: Vec<Record>, members: Vec<Member>, adds: HashMap<Hash, DeviceKey>, places: HashMap<Hash, u64> }

/// How the log of the relay compares with ours.
#[derive(Debug, PartialEq, Eq)]
pub enum Followed {
    Same,
    /// That many new records.
    Grew(usize),
    /// The relay lost the records from this index on. Somebody has to bring them back.
    RelayLacks(u64),
    /// Another version of the group. Our log stays as it is.
    Diverged,
}

impl MemberLog {
    pub(super) fn empty() -> Self { Self { records: Vec::new(), members: Vec::new(), adds: HashMap::new(), places: HashMap::new() } }

    pub fn create(secret: &DeviceSecret) -> Self {
        Self::open(&[Self::empty().write(secret, Action::Create, &secret.public(), random())]).expect("the first record follows the rules")
    }

    /// Checks a whole log.
    pub fn open(records: &[Vec<u8>]) -> Result<Self> {
        let mut log = Self::empty();
        for record in records { log.append(record)?; }
        if log.records.is_empty() { Err(broken("the member log is empty")) } else { Ok(log) }
    }

    /// The hash of the first record names the group.
    pub fn group(&self) -> Hash {
        let first = &self.records[0];
        first.hash
    }

    pub fn head(&self) -> Hash { self.records.last().map_or(NONE, |record| record.hash) }

    pub fn records(&self) -> &[Record] { &self.records }

    pub fn members(&self) -> &[Member] { &self.members }

    pub fn has(&self, key: &DeviceKey) -> bool { self.members.iter().any(|member| member.key == *key) }

    /// The meetings that brought a member into the group, as one value.
    pub fn lineage(&self, key: &DeviceKey) -> Option<Vec<u8>> { self.members.iter().find(|member| member.key == *key).map(|member| member.lineage.concat()) }

    /// The device that brought a member into the group and the meeting for it. The first member has none. A second
    /// meeting of a member has changed nothing, so it does not count here.
    pub fn added_by(&self, key: &DeviceKey) -> Option<(DeviceKey, Hash)> {
        let meeting = self.members.iter().find(|member| member.key == *key)?.lineage.last()?;
        self.records.iter().find(|record| record.action == Action::Add(*meeting)).map(|record| (record.actor, *meeting))
    }

    /// Whether this meeting has added its guest already.
    pub fn has_added(&self, meeting: &Hash) -> bool { self.adds.contains_key(meeting) }

    /// Whether somebody is in the group because of this meeting.
    pub fn has_brought(&self, meeting: &Hash) -> bool { self.members.iter().any(|member| member.lineage.contains(meeting)) }

    /// Where the record with this hash stands.
    pub fn place(&self, hash: &Hash) -> Option<u64> { self.places.get(hash).copied() }

    /// The next record. It is no part of the log yet: the relay has to store it first.
    pub fn sign(&self, secret: &DeviceSecret, action: Action, subject: &DeviceKey) -> Result<Vec<u8>> {
        let bytes = self.write(secret, action, subject, random());
        self.after(&Record::open(&bytes)?)?;
        Ok(bytes)
    }

    /// Signs without a look at the rules.
    pub(super) fn write(&self, secret: &DeviceSecret, action: Action, subject: &DeviceKey, nonce: Hash) -> Vec<u8> {
        let group = if self.records.is_empty() { NONE } else { self.group() };
        let (name, meeting) = action.fields();
        secret.sign_object(&encode("record", &[
            &group, &(self.records.len() as u64).to_be_bytes(), &self.head(), name, subject.bytes(), secret.public().bytes(), &meeting, &nonce,
        ]))
    }

    pub fn append(&mut self, bytes: &[u8]) -> Result<()> {
        let record = Record::open(bytes)?;
        self.members = self.after(&record)?;
        if let Action::Add(meeting) = record.action { self.adds.insert(meeting, record.subject); }
        self.places.insert(record.hash, record.index);
        self.records.push(record);
        Ok(())
    }

    /// The members after this record, if it may be the next one.
    fn after(&self, record: &Record) -> Result<Vec<Member>> {
        let refused = |why: &str| Err(Error::Rejected { reason: "log_rule".into(), message: format!("The change of the group is not allowed: {why}.") });
        if record.index != self.records.len() as u64 || record.previous != self.head() { return refused("it does not continue the log"); }
        let Record { action, subject, actor, .. } = record;
        if *action == Action::Create {
            if record.index != 0 || record.group != NONE || subject != actor { return refused("a group is created once"); }
            return Ok(vec![Member { key: *actor, lineage: Vec::new() }]);
        }
        if self.records.is_empty() || record.group != self.group() { return refused("it belongs to another group"); }
        let Some(member) = self.members.iter().find(|member| member.key == *actor) else { return refused("its author is not a member") };
        let mut members = self.members.clone();
        match action {
            Action::Create => unreachable!("handled above"),
            Action::Add(meeting) => {
                if record.index >= MOST_RECORDS { return refused("the log is full"); }
                if self.adds.contains_key(meeting) { return refused("the meeting was used before"); }
                if !self.has(subject) {
                    if members.len() == MOST_MEMBERS { return refused("the group is full"); }
                    members.push(Member { key: *subject, lineage: [&member.lineage[..], &[*meeting]].concat() });
                }
            }
            Action::Remove => {
                if subject == actor || !self.has(subject) { return refused("the device is not another member"); }
                members.retain(|member| member.key != *subject);
            }
            Action::Leave => {
                if subject != actor { return refused("a device leaves only by itself"); }
                members.retain(|member| member.key != *actor);
            }
            Action::Undo(meeting) => {
                if self.adds.get(meeting) != Some(subject) { return refused("the device was not added like this"); }
                if member.lineage.contains(meeting) { return refused("its author would remove itself"); }
                members.retain(|member| !member.lineage.contains(meeting));
                if members.len() == self.members.len() { return refused("nobody is left to remove"); }
            }
        }
        Ok(members)
    }

    /// Compares with the records that the relay has from `start` on and takes over the new ones. An invalid record is an
    /// error; the valid ones before it stay.
    pub fn follow(&mut self, start: u64, offered: &[Vec<u8>]) -> Result<Followed> {
        let ours = self.records.len() as u64;
        if start > ours { return Err(broken("records are missing")); }
        for (index, bytes) in (start..).zip(offered) {
            match self.records.get(index as usize) {
                Some(record) if record.bytes != *bytes => return Ok(Followed::Diverged),
                Some(_) => {}
                None => {
                    // A valid record that continues something else shows another version, not a mistake.
                    let record = Record::open(bytes)?;
                    if record.previous != self.head() { return Ok(Followed::Diverged); }
                    self.append(bytes)?;
                }
            }
        }
        let theirs = start + offered.len() as u64;
        Ok(if theirs < ours { Followed::RelayLacks(theirs) } else if theirs == ours { Followed::Same } else { Followed::Grew((theirs - ours) as usize) })
    }

    /// For the guest of a meeting: this log has the last record that the host named, and after it the record of the host
    /// that adds this device because of this meeting.
    pub fn welcomes(&self, me: &DeviceKey, host: &DeviceKey, transcript: &Hash, group: &Hash, head: &Hash) -> bool {
        let Some(known) = self.place(head) else { return false };
        self.group() == *group && self.has(me) && self.records[known as usize + 1..].iter()
            .any(|record| record.action == Action::Add(*transcript) && record.subject == *me && record.actor == *host)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn device(n: u8) -> DeviceSecret { DeviceSecret::from_seed(&[n; 32]) }

    fn change(log: &mut MemberLog, actor: u8, action: Action, subject: u8) -> Result<()> {
        let bytes = log.sign(&device(actor), action, &device(subject).public())?;
        log.append(&bytes)
    }

    fn add(log: &mut MemberLog, actor: u8, subject: u8, meeting: u8) -> Result<()> { change(log, actor, Action::Add([meeting; 32]), subject) }

    #[test]
    fn a_second_meeting_does_not_hide_the_first() {
        let mut log = MemberLog::create(&device(1));
        add(&mut log, 1, 2, 12).unwrap();
        add(&mut log, 2, 3, 23).unwrap();
        add(&mut log, 1, 3, 13).unwrap();
        let key = device(3).public();
        assert_eq!((log.added_by(&key), log.added_by(&device(1).public())), (Some((device(2).public(), [23; 32])), None));
        change(&mut log, 1, Action::Undo([23; 32]), 3).unwrap();
        assert_eq!((members(&log), log.added_by(&key)), (vec![1, 2], None));
    }

    fn members(log: &MemberLog) -> Vec<u8> {
        log.members().iter().map(|member| (1..100).find(|n| device(*n).public() == member.key).unwrap()).collect()
    }

    fn bytes(log: &MemberLog) -> Vec<Vec<u8>> { log.records().iter().map(|record| record.bytes().to_vec()).collect() }

    /// 1 created the group and added 2 and 3.
    fn three() -> MemberLog {
        let mut log = MemberLog::create(&device(1));
        add(&mut log, 1, 2, 12).unwrap();
        add(&mut log, 1, 3, 13).unwrap();
        log
    }

    #[test]
    fn members_come_and_go() {
        let mut log = three();
        assert_eq!(members(&log), [1, 2, 3]);
        change(&mut log, 2, Action::Remove, 3).unwrap();
        change(&mut log, 1, Action::Leave, 1).unwrap();
        assert_eq!(members(&log), [2]);
        add(&mut log, 2, 3, 23).unwrap();
        assert_eq!((members(&log), MemberLog::open(&bytes(&log)).unwrap()), (vec![2, 3], log));
    }

    #[test]
    fn only_members_change_the_group() {
        let mut log = three();
        assert!(add(&mut log, 9, 4, 94).is_err(), "a stranger adds");
        change(&mut log, 1, Action::Remove, 3).unwrap();
        assert!(add(&mut log, 3, 4, 34).is_err() && change(&mut log, 3, Action::Remove, 1).is_err(), "a removed member goes on");
        assert!(change(&mut log, 1, Action::Leave, 2).is_err(), "somebody else leaves");
        assert!(change(&mut log, 1, Action::Remove, 1).is_err() && change(&mut log, 1, Action::Remove, 3).is_err());
        assert!(change(&mut log, 1, Action::Create, 1).is_err(), "a second beginning");
        assert_eq!(members(&log), [1, 2]);
    }

    #[test]
    fn five_members_and_no_more() {
        let mut log = three();
        add(&mut log, 1, 4, 14).unwrap();
        add(&mut log, 1, 5, 15).unwrap();
        assert!(add(&mut log, 1, 6, 16).is_err());
        add(&mut log, 1, 5, 25).unwrap();
        assert_eq!(members(&log), [1, 2, 3, 4, 5], "a member that meets again changes nothing");
    }

    /// The answer to an `add` got lost, the device was removed meanwhile, and the same `add` comes again.
    #[test]
    fn a_meeting_adds_once() {
        let mut log = three();
        change(&mut log, 2, Action::Remove, 3).unwrap();
        assert!(add(&mut log, 1, 3, 13).is_err());
    }

    #[test]
    fn undo_takes_back_all_that_came_with_it() {
        let mut log = three();
        add(&mut log, 3, 4, 34).unwrap();
        add(&mut log, 4, 5, 45).unwrap();
        change(&mut log, 4, Action::Leave, 4).unwrap();
        assert!(change(&mut log, 5, Action::Undo([13; 32]), 3).is_err(), "5 came in through 3 and would remove itself");
        assert!(change(&mut log, 1, Action::Undo([13; 32]), 2).is_err(), "another device");
        assert!(change(&mut log, 1, Action::Undo([99; 32]), 3).is_err(), "no such meeting");
        change(&mut log, 1, Action::Undo([13; 32]), 3).unwrap();
        assert_eq!(members(&log), [1, 2], "also 5, although 4 between them had left");
        assert!(change(&mut log, 1, Action::Undo([13; 32]), 3).is_err(), "nobody is left");
    }

    #[test]
    fn undo_works_after_the_device_left_and_spares_a_new_membership() {
        let mut log = three();
        add(&mut log, 3, 4, 34).unwrap();
        add(&mut log, 3, 5, 35).unwrap();
        change(&mut log, 3, Action::Leave, 3).unwrap();
        change(&mut log, 1, Action::Remove, 4).unwrap();
        add(&mut log, 1, 4, 14).unwrap();
        change(&mut log, 1, Action::Undo([13; 32]), 3).unwrap();
        assert_eq!(members(&log), [1, 2, 4], "1 added 4 again itself");
    }

    #[test]
    fn every_changed_byte_is_noticed() {
        let log = three();
        let mut records = bytes(&log);
        for at in 0..records[1].len() {
            records[1][at] ^= 1;
            assert!(MemberLog::open(&records).is_err(), "byte {at}");
            records[1][at] ^= 1;
        }
        assert!(MemberLog::open(&records).is_ok() && MemberLog::open(&records[1..]).is_err() && MemberLog::open(&[]).is_err());
        records.swap(1, 2);
        assert!(MemberLog::open(&records).is_err(), "another order");
    }

    #[test]
    fn follows_only_its_own_continuation() {
        let (old, mut new) = (three(), three());
        // Two logs from three() differ in their random part, so take one from the other.
        new.clone_from(&old);
        change(&mut new, 1, Action::Remove, 3).unwrap();
        let mut device = old.clone();
        assert_eq!(device.follow(2, &bytes(&new)[2..]).unwrap(), Followed::Grew(1));
        assert_eq!(device, new);
        assert_eq!(device.follow(0, &bytes(&new)).unwrap(), Followed::Same);
        assert_eq!(device.follow(0, &bytes(&old)).unwrap(), Followed::RelayLacks(3), "an older log takes nothing away");
        assert_eq!(device, new);
        assert!(device.follow(9, &[]).is_err());
    }

    /// 3 was removed. With the relay it continues the log from before, even longer than the real one.
    #[test]
    fn a_removed_member_cannot_replace_the_log() {
        let before = three();
        let (mut real, mut forked) = (before.clone(), before.clone());
        change(&mut real, 1, Action::Remove, 3).unwrap();
        for n in 1..=3 { add(&mut forked, 3, 4, 40 + n).unwrap(); }
        change(&mut forked, 3, Action::Remove, 1).unwrap();
        assert_eq!(real.follow(0, &bytes(&forked)).unwrap(), Followed::Diverged);
        assert_eq!(real.follow(4, &bytes(&forked)[4..]).unwrap(), Followed::Diverged, "also when the relay hides where it splits");
        assert_eq!(members(&real), [1, 2]);
    }

    #[test]
    fn a_new_member_gets_the_log_of_its_host() {
        let mut log = three();
        let point = (log.group(), log.head());
        let old = bytes(&log);
        add(&mut log, 1, 4, 14).unwrap();
        let (me, host) = (device(4).public(), device(1).public());
        assert!(log.welcomes(&me, &host, &[14; 32], &point.0, &point.1));
        assert!(!log.welcomes(&me, &device(2).public(), &[14; 32], &point.0, &point.1), "added by another member");
        assert!(!log.welcomes(&me, &host, &[15; 32], &point.0, &point.1), "because of another meeting");
        assert!(!log.welcomes(&me, &host, &[14; 32], &point.0, &log.head()), "added before the head that the host named");
        assert!(!MemberLog::open(&old).unwrap().welcomes(&me, &host, &[14; 32], &point.0, &point.1), "the log from before");
        let mut own = MemberLog::create(&device(9));
        add(&mut own, 9, 4, 14).unwrap();
        assert!(!own.welcomes(&me, &host, &[14; 32], &point.0, &point.1), "a group that the relay made up");
    }

    #[test]
    fn a_full_log_still_removes() {
        let mut log = three();
        while (log.records().len() as u64) < MOST_RECORDS {
            let mut meeting = [7; 32];
            meeting[..8].copy_from_slice(&(log.records().len() as u64).to_be_bytes());
            change(&mut log, 3, Action::Add(meeting), 2).unwrap();
        }
        assert!(add(&mut log, 3, 4, 34).is_err());
        change(&mut log, 1, Action::Remove, 3).unwrap();
        assert_eq!(members(&log), [1, 2]);
    }
}
