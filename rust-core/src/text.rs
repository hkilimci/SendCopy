//! Texts and their receipts. The relay passes each sealed message on once and keeps nothing.
use crate::e2e::{keys::DeviceKey, seal::{is_code, Body, MessageId, Outcome}, trust::{offline, Arrival, Message, Outgoing, Way}};
use crate::{b64, bytes_of, events::Event, group::member, lock, needs_reconnect, transport::Session, Client, Error, Result};
use base64::{engine::general_purpose::STANDARD, Engine as _};
use futures_util::future::join_all;
use serde::Serialize;
use serde_json::{json, Value};
use std::{collections::{HashMap, VecDeque}, time::Duration};
use tokio::{sync::oneshot, time::{self, Instant}};

/// Without a receipt after this time the text may not have arrived.
const RECEIPT_TIMEOUT: Duration = Duration::from_secs(15);
/// Texts that wait for the answer of the user, until the app ends. The oldest one gives way.
const MOST_WAITING: usize = 16;
/// Answers that go out again if the same message comes again.
const MOST_ANSWERS: usize = 500;
/// Bytes of the names that come with a verification code. The message is then as long as a receipt, so the relay
/// cannot tell that it has a code.
pub(crate) const LONGEST_NAME: usize = 60;

#[derive(Default)]
pub(crate) struct Texts {
    waiting: VecDeque<(MessageId, DeviceKey, String)>,
    answers: VecDeque<(MessageId, DeviceKey, Outcome)>,
    receipts: HashMap<MessageId, oneshot::Sender<Outcome>>,
}

/// What became of a text for one device.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Delivery {
    Received,
    /// The user of the other device has to agree first. The event `text-answered` follows.
    Waiting,
    Accepted,
    Declined,
    /// No receipt came. It may have arrived or not.
    Unconfirmed,
    Offline,
}

/// The answer to one device of a group or to the only receiver.
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SentText { pub device_id: String, pub state: Delivery, pub message_id: Option<String> }

fn is_offline(error: &Error) -> bool { matches!(error.reason(), Some("offline" | "not_authorized")) }

impl Client {
    /// Sends a text to one device and waits for its receipt. `in_group` refuses a device that is only saved.
    pub async fn send_text(&self, device_id: &str, text: &str, in_group: bool) -> Result<SentText> {
        let key = self.trust().find(device_id).ok_or_else(|| Error::rejected("unknown_device", "This device does not know the other one."))?;
        if self.trust().way_to(&key)? == Way::OneTime { return Err(Error::rejected("only_files", "A one-time code is only for a file.")); }
        self.deliver(key, Body::Text(text.into()), in_group).await
    }

    /// Sends a text to every other device of the group.
    pub async fn send_text_to_group(&self, text: &str) -> Result<Vec<SentText>> {
        let others = {
            let trust = self.trust();
            if trust.group().is_none() { return Err(Error::rejected("no_group", "This device is in no group.")); }
            trust.others()
        };
        join_all(others.into_iter().map(|key| async move {
            match self.deliver(key, Body::Text(text.into()), true).await {
                Err(error) if is_offline(&error) => Ok(SentText { device_id: key.device_id(), state: Delivery::Offline, message_id: None }),
                result => result,
            }
        })).await.into_iter().collect()
    }

    /// Sends a verification code to a member of the group. `source` and `app` say where it comes from. It only arrives if
    /// the user of the other device wants codes from this one; otherwise no receipt comes.
    pub async fn send_code(&self, device_id: &str, code: &str, source: &str, app: &str) -> Result<SentText> {
        if !is_code(code) { return Err(Error::Invalid("this is no verification code".into())); }
        let key = member(&self.trust(), device_id)?;
        let short = |name: &str| {
            let mut name: String = name.chars().filter(|c| !c.is_control()).take(LONGEST_NAME).collect();
            while name.len() > LONGEST_NAME { name.pop(); }
            name.trim().to_owned()
        };
        self.deliver(key, Body::Code { code: code.into(), source: short(source), app: short(app) }, true).await
    }

    /// Whether verification codes from this member of the group reach the host.
    pub async fn allow_codes(&self, device_id: &str, is_allowed: bool) -> Result<()> {
        let key = member(&self.trust(), device_id)?;
        self.trust().allow_codes(&key, is_allowed);
        self.changed();
        self.save().await
    }

    async fn deliver(&self, receiver: DeviceKey, body: Body, in_group: bool) -> Result<SentText> {
        let deadline = Instant::now() + RECEIPT_TIMEOUT;
        for is_last in [false, true] {
            if !self.is_online(&receiver) { return Err(offline()); }
            let message = { let mut trust = self.trust(); if in_group { trust.seal_in_group(&receiver, &body) } else { trust.seal_for(&receiver, &body) } }?;
            let (sender, receipt) = oneshot::channel();
            lock(&self.0.texts).receipts.insert(message.id, sender);
            let sent = self.post(&message, deadline).await;
            let state = match sent {
                Ok(()) => time::timeout_at(deadline, receipt).await.ok().and_then(|outcome| outcome.ok()).map_or(Delivery::Unconfirmed, |outcome| match outcome {
                    Outcome::Received => Delivery::Received, Outcome::Waiting => Delivery::Waiting,
                    Outcome::Accepted => Delivery::Accepted, Outcome::Declined => Delivery::Declined,
                }),
                Err(ref error) if needs_reconnect(error) => Delivery::Unconfirmed,
                Err(error) => {
                    lock(&self.0.texts).receipts.remove(&message.id);
                    // The other device has started again. It got nothing, so sealing again cannot show the text twice.
                    if error.reason() == Some("stale_session") && !is_last {
                        self.read_peers(&*self.live().await?).await?;
                        continue;
                    }
                    return Err(error);
                }
            };
            lock(&self.0.texts).receipts.remove(&message.id);
            return Ok(SentText { device_id: receiver.device_id(), state, message_id: Some(b64(message.id)) });
        }
        Err(offline())
    }

    /// Hands a message to the relay. Repeating it after a lost answer is safe, because the receiver knows its ID.
    async fn post(&self, message: &Outgoing, deadline: Instant) -> Result<()> {
        let mut may_have_arrived = false;
        loop {
            let session = self.session();
            let result = if session.is_closed() { Err(Error::Disconnected) } else {
                let result = post_on(&session, message, false).await;
                may_have_arrived |= result.as_ref().is_err_and(needs_reconnect);
                result
            };
            match result {
                // The receiver has started again, but it may have shown the text before. With a new ID it would come twice.
                Err(error) if may_have_arrived && error.reason() == Some("stale_session") => return Err(Error::Disconnected),
                Err(Error::RetryLater { after, .. }) if Instant::now() + after < deadline => time::sleep(after).await,
                Err(error) if needs_reconnect(&error) && Instant::now() < deadline => self.reconnect(&session, deadline).await?,
                result => return result,
            }
        }
    }

    /// A sealed message from another device.
    pub(crate) async fn receive_message(&self, session: &Session, signal: Event) {
        let Some(bytes) = signal.chunk else { return };
        {
            // Only hints: both are signed by their device, and only those of known devices are kept.
            let mut trust = self.trust();
            let _ = bytes_of(&signal.data, "card").and_then(|card| trust.learn_card(&card));
            let _ = bytes_of(&signal.data, "session").and_then(|session| trust.learn_announcement(&session));
        }
        // A message that this device does not accept gets no answer. Its sender hears that no receipt came.
        let Ok(arrival) = self.open_message(session, &bytes).await else { return };
        let (sender, id, outcome) = match arrival {
            Arrival::New(message) => {
                let (sender, id) = (message.sender, message.id);
                let Some(outcome) = self.take_message(message) else { return };
                self.remember_answer(id, sender, outcome);
                (sender, id, outcome)
            }
            Arrival::Repeated { sender, id } => {
                let answer = lock(&self.0.texts).answers.iter().find(|(known, from, _)| *known == id && *from == sender).map(|(_, _, outcome)| *outcome);
                let Some(outcome) = answer else { return };
                (sender, id, outcome)
            }
            Arrival::ReadLog => return,
        };
        self.answer(session, &sender, id, outcome).await;
    }

    /// Opens a sealed message. If it comes from a newer version of the group, the member log comes first.
    pub(crate) async fn open_message(&self, session: &Session, bytes: &[u8]) -> Result<Arrival> {
        let arrival = self.trust().receive(bytes, false, std::time::Instant::now())?;
        if arrival != Arrival::ReadLog { return Ok(arrival); }
        self.follow_group(session).await?;
        let arrival = self.trust().receive(bytes, true, std::time::Instant::now());
        // The sender can know a version of the group that nobody else knows. Then the group stops.
        if self.trust().is_stopped() { self.changed(); }
        arrival
    }

    /// Gives content to the host. None means that there is no receipt.
    fn take_message(&self, message: Message) -> Option<Outcome> {
        let Message { sender, name, id, body, ask, .. } = message;
        let from = json!({"messageId": b64(id), "deviceId": sender.device_id(), "deviceName": name});
        let event = |kind: &str, fields: Value| {
            let mut data = from.clone();
            data.as_object_mut().expect("an object").extend(fields.as_object().expect("an object").clone());
            Event::new(kind, data)
        };
        match body {
            Body::Text(text) if ask => {
                if !self.0.events.push_text(event("text-waiting", json!({"text": text}))) { return None; }
                let pushed_out = {
                    let mut texts = lock(&self.0.texts);
                    let is_full = texts.waiting.len() == MOST_WAITING;
                    let oldest = if is_full { texts.waiting.pop_front() } else { None };
                    texts.waiting.push_back((id, sender, text));
                    oldest
                };
                // Its sender must not wait for ever.
                if let Some((id, sender, _)) = pushed_out {
                    self.remember_answer(id, sender, Outcome::Declined);
                    let client = self.clone();
                    tokio::spawn(async move { client.answer(&client.session(), &sender, id, Outcome::Declined).await });
                }
                Some(Outcome::Waiting)
            }
            Body::Text(text) => self.0.events.push_text(event("text", json!({"text": text}))).then_some(Outcome::Received),
            Body::Code { code, source, app } => self.0.events.push_text(event("code", json!({"code": code, "source": source, "app": app}))).then_some(Outcome::Received),
            Body::Receipt { message, outcome } => {
                let waiter = lock(&self.0.texts).receipts.remove(&message);
                let is_late = waiter.is_none_or(|waiter| waiter.send(outcome).is_err());
                if is_late && matches!(outcome, Outcome::Accepted | Outcome::Declined) {
                    self.emit("text-answered", json!({"messageId": b64(message), "deviceId": sender.device_id(), "deviceName": name, "accepted": outcome == Outcome::Accepted}));
                }
                None
            }
            // Files come with their transfer.
            Body::Offer(_) => None,
        }
    }

    fn remember_answer(&self, id: MessageId, sender: DeviceKey, outcome: Outcome) {
        let mut texts = lock(&self.0.texts);
        texts.answers.retain(|(known, from, _)| *known != id || *from != sender);
        if texts.answers.len() == MOST_ANSWERS { texts.answers.pop_front(); }
        texts.answers.push_back((id, sender, outcome));
    }

    async fn answer(&self, session: &Session, sender: &DeviceKey, id: MessageId, outcome: Outcome) {
        let Ok(receipt) = self.trust().receipt(sender, id, outcome) else { return };
        // Without it the sender only says that the text may not have arrived.
        let _ = post_on(session, &receipt, true).await;
    }

    /// The user agrees to a text of the event `text-waiting`, or not. Returns the text if the user agrees.
    pub async fn answer_text(&self, message_id: &str, accept: bool) -> Result<Option<String>> {
        let id = STANDARD.decode(message_id).unwrap_or_default();
        let (id, sender, text) = {
            let mut texts = lock(&self.0.texts);
            let at = texts.waiting.iter().position(|(waiting, _, _)| waiting[..] == id[..]).ok_or_else(|| Error::rejected("unavailable", "This text does not wait any more."))?;
            texts.waiting.remove(at).expect("found above")
        };
        let outcome = if accept { Outcome::Accepted } else { Outcome::Declined };
        self.remember_answer(id, sender, outcome);
        self.answer(&self.session(), &sender, id, outcome).await;
        Ok(accept.then_some(text))
    }
}

async fn post_on(session: &Session, message: &Outgoing, is_answer: bool) -> Result<()> {
    let payload = json!({"to": message.receiver.device_id(), "session": b64(message.session), "answer": is_answer});
    session.request("message", payload, Some(message.bytes.clone().into()), crate::COMMAND_TIMEOUT).await.map(drop)
}
