//! The group of this device, the devices that it saved, and who of them is connected.
use crate::e2e::{codec::Hash, keys::DeviceKey, log::{Action, Record}, meeting::Met, trust::{Rule, Trust, Warning}};
use crate::{b64, bytes_of, lock, needs_reconnect, transport::Session, Client, Error, Result, COMMAND_TIMEOUT};
use serde_json::{json, Value};
use std::{collections::HashSet, sync::Arc, time::{Duration, Instant}};

/// The relay takes as many. They have to fit into one message.
const RECORDS_AT_ONCE: usize = 1_000;

/// How long to wait before reading a log again that the relay could not give. The pause doubles each time.
const RETRY: Duration = Duration::from_secs(20);
const LONGEST_RETRY: Duration = Duration::from_secs(10 * 60);
/// A new member without a name after this time is shown without one.
const NAME_TIMEOUT: Duration = Duration::from_secs(10);

/// A part of the member log, as the relay has it.
struct Page { records: Vec<Vec<u8>>, length: u64, words: Option<String> }

fn not_changed() -> Error { Error::rejected("not_changed", "The group has changed meanwhile, and the device was not removed. Please look at it and try again.") }

pub(crate) fn member(trust: &Trust, device_id: &str) -> Result<DeviceKey> {
    trust.others().into_iter().find(|key| key.device_id() == device_id).ok_or_else(|| Error::rejected("unknown_device", "This device is not in the group."))
}

impl Client {
    // ---- Peers

    /// Reads who can get content from this device now, with their cards and session keys.
    pub(crate) async fn read_peers(&self, session: &Session) -> Result<()> {
        // The relay names a device without a group only if this one asks for it.
        let known: Vec<String> = self.trust().saved().iter().map(|saved| saved.key.device_id()).collect();
        let answer = session.ask("get-peers", json!({"deviceIds": known})).await?;
        let mut online = HashSet::new();
        {
            let mut trust = self.trust();
            for peer in answer["peers"].as_array().ok_or_else(|| Error::Protocol("missing peers".into()))? {
                // Whatever is wrong here concerns only this one device.
                let _ = bytes_of(peer, "card").and_then(|card| trust.learn_card(&card));
                let Ok(announcement) = bytes_of(peer, "session") else { continue };
                if let Ok(Some(key)) = trust.learn_announcement(&announcement) { online.insert(key); }
            }
        }
        *lock(&self.0.online) = online;
        self.save().await?;
        self.changed();
        self.tell_newcomers();
        Ok(())
    }

    pub(crate) fn is_online(&self, key: &DeviceKey) -> bool { lock(&self.0.online).contains(key) }

    /// Tells the relay which devices may send here. It only stops strangers early.
    pub(crate) async fn tell_senders(&self, session: &Session) -> Result<()> {
        let senders: Vec<String> = self.trust().saved().iter().filter(|saved| saved.rule != Rule::Deny).map(|saved| saved.key.device_id()).collect();
        session.ask("allow-senders", json!({"deviceIds": senders})).await.map(drop)
    }

    // ---- Member log

    async fn read_log(&self, session: &Session, group: &Hash, from: u64) -> Result<Page> {
        let mut page = Page { records: Vec::new(), length: 0, words: None };
        loop {
            let at = from + page.records.len() as u64;
            let answer = session.ask("group-read", json!({"groupId": b64(group), "from": at})).await?;
            let records = answer["records"].as_array().ok_or_else(|| Error::Protocol("missing records".into()))?;
            for record in records { page.records.push(bytes_of(&json!({"record": record}), "record")?); }
            page.length = answer["length"].as_u64().ok_or_else(|| Error::Protocol("missing length".into()))?;
            page.words = answer["pairingCode"].as_str().map(str::to_owned);
            if records.is_empty() || from + page.records.len() as u64 >= page.length { return Ok(page); }
        }
    }

    async fn append(&self, session: &Session, group: &Hash, from: u64, records: &[Vec<u8>]) -> Result<()> {
        for (part, records) in (0u64..).zip(records.chunks(RECORDS_AT_ONCE)) {
            let encoded: Vec<String> = records.iter().map(b64).collect();
            let answer = session.ask("group-append", json!({"groupId": b64(group), "from": from + part * RECORDS_AT_ONCE as u64, "records": encoded})).await?;
            self.set_words(group, answer["pairingCode"].as_str());
        }
        Ok(())
    }

    /// Only if this device is still in the group: the user may have left it while the relay answered.
    fn set_words(&self, group: &Hash, words: Option<&str>) {
        let trust = self.trust();
        if trust.group().is_some_and(|log| log.group() == *group) { *lock(&self.0.words) = words.map(str::to_owned); }
    }

    /// Catches up with the relay, or brings back what the relay has lost.
    pub(crate) async fn follow_group(&self, session: &Session) -> Result<()> {
        let _guard = self.0.grouping.lock().await;
        let result = self.catch_up(session).await;
        let is_open = result.is_err() || { let trust = self.trust(); trust.group().is_some() && trust.is_stopped() };
        let mut retry = lock(&self.0.group_retry);
        let pause = if is_open { (retry.1 * 2).clamp(RETRY, LONGEST_RETRY) } else { Duration::ZERO };
        *retry = (is_open.then(|| Instant::now() + pause), pause);
        result
    }

    async fn catch_up(&self, session: &Session) -> Result<()> {
        for round in 0..3 {
            let Some((group, ours)) = self.trust().group().map(|log| (log.group(), log.records().len() as u64)) else { return Ok(()) };
            // With our last record, so that another version of the group shows.
            let mut from = ours - 1;
            let mut page = match self.read_log(session, &group, from).await {
                Err(error) if error.reason() == Some("unknown_group") => Page { records: Vec::new(), length: 0, words: None },
                page => page?,
            };
            if page.length > 0 && page.length < ours {
                from = page.length - 1;
                page = self.read_log(session, &group, from).await?;
            }
            let theirs = if page.length == 0 { 0 } else {
                self.follow(&group, from, &page.records).await?;
                self.set_words(&group, page.words.as_deref());
                from + page.records.len() as u64
            };
            // Another version cannot be continued, and a removed device has nothing to bring.
            let missing: Vec<Vec<u8>> = {
                let trust = self.trust();
                let is_part_of = |ours: &[Record]| (theirs as usize).checked_sub(1).is_none_or(|last| ours.get(last).is_some_and(|record| Some(record.bytes()) == page.records.last().map(Vec::as_slice)));
                match trust.group() {
                    Some(log) if is_part_of(log.records()) => log.records().iter().skip(theirs as usize).map(|record| record.bytes().to_vec()).collect(),
                    _ => return Ok(()),
                }
            };
            if missing.is_empty() { return Ok(()); }
            match self.append(session, &group, theirs, &missing).await {
                // Another member was faster. If the relay still does not show its version, it has one that this device
                // cannot see.
                Err(error) if error.reason() == Some("conflict") => {
                    if round == 2 && !self.trust().is_diverged() {
                        self.trust().diverge(Instant::now());
                        self.changed();
                    }
                }
                Err(error) => return Err(error),
                Ok(()) if theirs > 0 && !self.trust().is_diverged() => return Ok(()),
                // Only reading shows that the relay really has the group now.
                Ok(()) => {}
            }
        }
        Ok(())
    }

    /// Takes over records and tells the host who came and whether this device was removed.
    async fn follow(&self, group: &Hash, from: u64, records: &[Vec<u8>]) -> Result<()> {
        let (before, actor, result) = {
            let mut trust = self.trust();
            // The user has left it while the relay answered.
            if trust.group().is_none_or(|log| log.group() != *group) { return Ok(()); }
            let before: HashSet<DeviceKey> = trust.others().into_iter().collect();
            let actor = records.last().and_then(|record| Record::open(record).ok()).and_then(|record| trust.name(&record.actor).map(str::to_owned));
            let result = trust.follow(from, records, Instant::now());
            (before, actor, result)
        };
        // First of all, because a removal counts at once, also if the disk is full.
        self.changed();
        if self.trust().group().is_none() {
            *lock(&self.0.words) = None;
            self.emit("removed-from-group", json!({"by": actor}));
        } else {
            let added: Vec<DeviceKey> = self.trust().others().into_iter().filter(|key| !before.contains(key)).collect();
            lock(&self.0.newcomers).extend(added.into_iter().map(|key| (key, Instant::now())));
        }
        self.save().await?;
        self.changed();
        result.map(drop)
    }

    /// Tells the host about new members as soon as their name is known.
    pub(crate) fn tell_newcomers(&self) {
        let trust = self.trust();
        lock(&self.0.newcomers).retain(|(key, since)| {
            if !trust.others().contains(key) { return false; }
            if trust.name(key).is_none() && since.elapsed() < NAME_TIMEOUT { return true; }
            let by = trust.group().and_then(|log| log.added_by(key)).filter(|(actor, _)| *actor != trust.key()).and_then(|(actor, _)| trust.name(&actor));
            self.emit("member-added", json!({"deviceId": key.device_id(), "deviceName": trust.name(key), "addedBy": by}));
            false
        });
    }

    /// Stores one own record. True if the relay has it, false if the group has changed meanwhile. After a lost answer
    /// this device reads the log, so it knows in either case what the group is now.
    async fn store_record(&self, record: Vec<u8>, until: Option<Instant>) -> Result<bool> {
        let session = self.live().await?;
        let result = {
            let _guard = self.0.grouping.lock().await;
            let Some((group, at)) = self.trust().group().map(|log| (log.group(), log.records().len() as u64)) else { return Ok(false) };
            // The new device has given up by then.
            if until.is_some_and(|until| Instant::now() >= until) { return Err(Error::Timeout("the meeting".into())); }
            let result = self.append(&session, &group, at, std::slice::from_ref(&record)).await;
            if result.is_ok() {
                {
                    let mut trust = self.trust();
                    if trust.group().is_none_or(|log| log.group() != group) { return Ok(false); }
                    trust.follow(at, &[record], Instant::now())?;
                }
                self.changed();
                self.save().await?;
                self.changed();
            }
            result
        };
        match result {
            Ok(()) => Ok(true),
            Err(error) if error.reason() == Some("conflict") => self.follow_group(&session).await.map(|()| false),
            // The new connection reads the log.
            Err(error) if needs_reconnect(&error) => self.reconnect(&session, tokio::time::Instant::now() + COMMAND_TIMEOUT).await.map(|()| false),
            Err(error) => Err(error),
        }
    }

    /// A session that works now.
    pub(crate) async fn live(&self) -> Result<Arc<Session>> {
        let session = self.session();
        if session.is_closed() { self.reconnect(&session, tokio::time::Instant::now() + COMMAND_TIMEOUT).await?; }
        Ok(self.session())
    }

    /// Adds the guest of a meeting. Trying again is safe, because the record names the meeting.
    pub(crate) async fn add_guest(&self, met: &Met) -> Result<()> {
        loop {
            let record = {
                let trust = self.trust();
                if trust.is_diverged() { return Err(Error::rejected("group_stopped", "The group cannot be changed until all devices know the same members.")); }
                trust.add(met, Instant::now())?
            };
            let Some(record) = record else { break };
            if self.store_record(record, Some(met.until)).await? { break; }
        }
        self.trust().meet(met);
        self.save().await?;
        self.changed();
        lock(&self.0.newcomers).push((met.card.key, Instant::now()));
        self.tell_newcomers();
        Ok(())
    }

    /// Waits until the host has added this device, and takes over the group.
    pub(crate) async fn enter_group(&self, met: &Met, is_over: impl Fn() -> bool) -> Result<()> {
        loop {
            let session = self.live().await?;
            match self.read_log(&session, &met.group.group, 0).await {
                Ok(page) => if self.trust().enter(met, &page.records).is_ok() {
                    self.set_words(&met.group.group, page.words.as_deref());
                    break;
                },
                Err(error) if needs_reconnect(&error) || error.reason() == Some("unknown_group") => {}
                Err(error) => return Err(error),
            }
            if Instant::now() >= met.until || is_over() { return Err(Error::Timeout("the other device".into())); }
            tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        }
        self.save().await?;
        self.changed();
        self.read_peers(&*self.live().await?).await
    }

    /// Makes a group with only this device in it.
    pub async fn create_group(&self) -> Result<()> {
        self.trust().create_group()?;
        self.save().await?;
        self.changed();
        let session = self.live().await?;
        self.follow_group(&session).await
    }

    /// Forgets the group only on this device. For a user who cannot leave it, because the relay does not answer or has
    /// another version. The others still see this device until one of them removes it.
    pub async fn forget_group(&self) -> Result<()> {
        self.trust().leave_locally();
        *lock(&self.0.words) = None;
        self.changed();
        self.save().await
    }

    /// Leaves the group. After a conflict the other devices cannot hear of it, so this device only forgets the group.
    pub async fn leave_group(&self) -> Result<()> {
        let record = {
            let mut trust = self.trust();
            if trust.group().is_none() { return Ok(()); }
            if trust.is_diverged() { trust.leave_locally(); None } else { let me = trust.key(); Some(trust.change(Action::Leave, &me)?) }
        };
        let has_left = match record { Some(record) => self.store_record(record, None).await?, None => true };
        if !has_left && self.trust().group().is_some() { return Err(not_changed()); }
        *lock(&self.0.words) = None;
        self.save().await?;
        self.changed();
        Ok(())
    }

    pub async fn remove_device(&self, device_id: &str) -> Result<()> {
        let (key, record) = {
            let trust = self.trust();
            let key = member(&trust, device_id)?;
            (key, trust.change(Action::Remove, &key)?)
        };
        if self.store_record(record, None).await? { return Ok(()); }
        // The record can be there although its answer got lost, or somebody else removed the device.
        if self.trust().others().contains(&key) { Err(not_changed()) } else { Ok(()) }
    }

    /// Takes back the last addition of a device, with everybody that came into the group through it.
    pub async fn undo_join(&self, device_id: &str) -> Result<()> {
        let (key, meeting) = {
            let trust = self.trust();
            let key = member(&trust, device_id)?;
            (key, trust.group().and_then(|log| log.added_by(&key)).map(|(_, meeting)| meeting).ok_or_else(|| Error::Invalid("nobody added this device".into()))?)
        };
        let record = self.trust().change(Action::Undo(meeting), &key)?;
        if self.store_record(record, None).await? { return Ok(()); }
        // Somebody else can have removed the device meanwhile, but not those that it brought. The user decides again.
        if self.trust().group().is_some_and(|log| !log.has_brought(&meeting)) { Ok(()) } else { Err(not_changed()) }
    }

    // ---- Saved devices

    fn known(&self, device_id: &str) -> Result<DeviceKey> {
        self.trust().find(device_id).ok_or_else(|| Error::rejected("unknown_device", "This device does not know the other one."))
    }

    /// Saves a device after a one-time code, or a member of the group for the time after it.
    pub async fn save_device(&self, device_id: &str, rule: Rule, tag: &str) -> Result<()> {
        let key = self.known(device_id)?;
        {
            let mut trust = self.trust();
            let card = trust.contacts().find(|card| card.key == key).or_else(|| trust.card_of(&key)).cloned()
                .ok_or_else(|| Error::rejected("unknown_device", "This device does not know the other one."))?;
            trust.save(&card, rule)?;
            trust.set_tag(&key, tag)?;
        }
        self.saved_changed().await
    }

    pub async fn update_device(&self, device_id: &str, rule: Option<Rule>, tag: Option<&str>) -> Result<()> {
        let key = self.known(device_id)?;
        {
            let mut trust = self.trust();
            if trust.rule(&key).is_none() { return Err(Error::rejected("unknown_device", "This device is not saved.")); }
            if let Some(tag) = tag { trust.set_tag(&key, tag)?; }
            if let Some(rule) = rule { trust.set_rule(&key, rule); }
        }
        self.saved_changed().await
    }

    pub async fn forget_device(&self, device_id: &str) -> Result<()> {
        let key = self.known(device_id)?;
        self.trust().forget(&key);
        self.saved_changed().await
    }

    async fn saved_changed(&self) -> Result<()> {
        // Less trust counts at once, also if the disk is full.
        self.changed();
        let saved = self.save().await;
        let session = self.live().await?;
        self.tell_senders(&session).await?;
        self.read_peers(&session).await?;
        saved
    }

    /// A new name for this device.
    pub async fn rename(&self, name: &str, platform: &str) -> Result<()> {
        self.trust().rename(name, platform)?;
        self.save().await?;
        self.changed();
        let session = self.live().await?;
        self.maintain(&session).await;
        Ok(())
    }

    // ---- For the host

    /// Everything that the host shows about devices. Names come from the devices themselves and are verified.
    pub fn devices(&self) -> Value {
        let trust = self.trust();
        let online = lock(&self.0.online);
        let describe = |key: &DeviceKey| json!({
            "deviceId": key.device_id(), "deviceName": trust.name(key), "platform": trust.card_of(key).map(|card| &card.platform),
            // A new member can get content only after its addition is on the disk, which takes a moment.
            "isConnected": online.contains(key) && trust.can_have_content(key),
        });
        let with = |mut device: Value, fields: Value| {
            device.as_object_mut().expect("an object").extend(fields.as_object().expect("an object").clone());
            device
        };
        let group = trust.group().map(|log| json!({
            "pairingCode": *lock(&self.0.words),
            // Nothing can be sent until the core has read the log or the conflict is over.
            "isStopped": trust.is_stopped(),
            "warning": trust.warning(Instant::now()).map(|warning| match warning {
                Warning::Member(key) => json!({"deviceId": key.device_id(), "deviceName": trust.name(&key)}),
                Warning::Unclear => json!({}),
            }),
            "members": trust.others().iter().map(|key| with(describe(key), json!({
                "addedBy": log.added_by(key).map(|(actor, _)| actor.device_id()),
                "sendsCodes": trust.allows_codes(key),
            }))).collect::<Vec<_>>(),
        }));
        let me = trust.card();
        json!({
            "device": {"deviceId": trust.key().device_id(), "deviceName": me.name, "platform": me.platform},
            "group": group,
            "saved": trust.saved().iter().map(|saved| with(describe(&saved.key), json!({"rule": saved.rule.name(), "tag": saved.tag}))).collect::<Vec<_>>(),
            "contacts": trust.contacts().map(|card| json!({"deviceId": card.key.device_id(), "deviceName": card.name, "platform": card.platform})).collect::<Vec<_>>(),
        })
    }
}
