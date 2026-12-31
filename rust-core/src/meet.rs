//! Meetings of two devices: a new member with a group, or the two sides of a one-time code. The relay only finds the
//! other device and forwards the messages. What the user has to do is told by the event `meeting`.
use crate::e2e::{meeting::{normal_code, Failures, Guest, GuestAsks, GuestShows, GroupPoint, HostAccepts, HostCompares, HostWaits, Met, Purpose, QrGuest, QrHost, Request, LONGEST}, trust::Side};
use crate::{b64, bytes_of, lock, needs_reconnect, required_string, transport::Session, Client, Error, Result};
use serde_json::{json, Value};
use std::{mem, time::{Duration, Instant}};

/// How long the relay keeps a request to join.
const LONGEST_REQUEST: Duration = Duration::from_secs(60 * 60);

/// How long a guest still looks for its record after the host has ended the meeting.
const LAST_LOOK: Duration = Duration::from_secs(3);

enum Stage {
    // The guest
    Asked(Guest),
    Scanned(QrGuest),
    Shows(GuestShows),
    Asks(GuestAsks),
    /// Waits until the host has added it.
    Enters,
    // The host
    Waits(HostWaits),
    Compares(HostCompares),
    Accepts(HostAccepts),
    /// Adds the guest to the group.
    Adds,
    /// Only while the next stage is made.
    Over,
}

struct Active {
    id: String,
    purpose: Purpose,
    is_host: bool,
    code: String,
    stage: Stage,
    until: Instant,
    /// To ask again on a new connection, as long as nobody has answered.
    ask: Option<Value>,
}

/// A code that this device shows now.
struct Shown { purpose: Purpose, code: String, qr: QrHost }

/// A device that wants to join and that the user has not looked at yet.
struct Waiting { id: String, code: String, asked: Vec<u8>, expires_at: Value }

#[derive(Default)]
pub(crate) struct Meetings { active: Option<Active>, shown: Option<Shown>, requests: Vec<Waiting>, failures: Failures }

/// What a message of the other device leads to.
enum Next { Send(Vec<u8>), Wait, Guest(Met, Vec<u8>), Host(Met) }

impl Active {
    /// What every event about this meeting says. The host can have shown another code meanwhile, so it hears which one was used.
    fn names(&self) -> Value {
        let mut names = json!({"purpose": purpose_name(self.purpose), "role": if self.is_host { "host" } else { "guest" }});
        if self.is_host && self.purpose == Purpose::Transfer { names["code"] = json!(self.code); }
        names
    }

    fn view(&self) -> Value {
        let mut view = self.names();
        match &self.stage {
            Stage::Asked(_) | Stage::Scanned(_) | Stage::Waits(_) => view["stage"] = json!("waiting"),
            Stage::Shows(shows) => { view["stage"] = json!("show-number"); view["number"] = json!(shows.number()); }
            Stage::Asks(_) => view["stage"] = json!("confirm"),
            Stage::Compares(compares) => {
                let guest = compares.guest();
                view["stage"] = json!("enter-number");
                (view["deviceName"], view["platform"]) = (json!(guest.name), json!(guest.platform));
            }
            Stage::Accepts(_) | Stage::Enters | Stage::Adds | Stage::Over => view["stage"] = json!("finishing"),
        }
        view
    }

    /// Whether an end without a result can be an attack that somebody tries again.
    fn counts(&self) -> bool { matches!(self.stage, Stage::Shows(_) | Stage::Asks(_) | Stage::Waits(_) | Stage::Compares(_) | Stage::Accepts(_)) }
}

fn purpose_name(purpose: Purpose) -> &'static str { match purpose { Purpose::Join => "join", Purpose::Transfer => "transfer" } }

fn over() -> Error { Error::rejected("unavailable", "This request is over.") }

fn one_time_open() -> Error { Error::rejected("busy", "The content of the last one-time code is still on its way. Please try again in a moment.") }

fn busy() -> Error { Error::rejected("busy", "This device is meeting another one already.") }

impl Meetings {
    /// Takes the meeting away, if it is still this one.
    fn end(&mut self, id: Option<&str>) -> Option<Active> {
        let active = self.active.take_if(|active| id.is_none_or(|id| active.id == id))?;
        if active.counts() { self.failures.add(Instant::now()); }
        Some(active)
    }

    fn check_free(&mut self) -> Result<()> {
        if self.active.is_some() { return Err(busy()); }
        match self.failures.wait(Instant::now()) {
            Some(after) => Err(Error::RetryLater { reason: "too_many_failures".into(), message: "Too many attempts failed. Please wait some minutes.".into(), after }),
            None => Ok(()),
        }
    }
}

impl Client {
    fn meetings(&self) -> std::sync::MutexGuard<'_, Meetings> { lock(&self.0.meetings) }

    /// What the user has to do now, or null. The event `meeting` has the same content.
    pub fn meeting(&self) -> Value { self.meetings().active.as_ref().map_or(Value::Null, Active::view) }

    fn show_meeting(&self) {
        let view = self.meeting();
        if !view.is_null() { self.emit("meeting", view); }
    }

    // ---- The guest

    /// Enters a code: four words or a QR code of a group, or six digits or a QR code of a file. The host answers sooner
    /// or later, and the event `meeting` tells what the user has to do.
    pub async fn enter_code(&self, code: &str) -> Result<Value> {
        self.save().await?;
        let ask = {
            let mut meetings = self.meetings();
            meetings.check_free()?;
            let trust = self.trust();
            let (now, me) = (Instant::now(), trust.me()?);
            let (id, purpose, code, stage, message, host) = if QrGuest::is_code(code.trim()) {
                let (guest, message) = QrGuest::scan(me, code, now)?;
                (guest.id(), guest.purpose(), guest.code().to_owned(), None, message, Some(guest))
            } else {
                let code = normal_code(code);
                let purpose = if code.bytes().all(|byte| byte.is_ascii_digit()) { Purpose::Transfer } else { Purpose::Join };
                let (guest, message) = Guest::ask(me, purpose, &code);
                (guest.id(), purpose, code, Some(Stage::Asked(guest)), message, None)
            };
            if purpose == Purpose::Transfer && trust.is_one_time_open(now) { return Err(one_time_open()); }
            if purpose == Purpose::Join && trust.group().is_some() { return Err(Error::rejected("in_group", "Leave the group of this device first.")); }
            let is_typed_join = stage.is_some() && purpose == Purpose::Join;
            let host_id = host.as_ref().map(|guest| guest.host().device_id());
            let ask = json!({"meetingId": b64(id), "purpose": purpose_name(purpose), "code": code, "hostId": host_id, "message": b64(message)});
            meetings.active = Some(Active {
                id: b64(id), purpose, is_host: false, code, until: now + if is_typed_join { LONGEST_REQUEST } else { LONGEST },
                stage: stage.or(host.map(Stage::Scanned)).expect("one of the two"), ask: is_typed_join.then(|| ask.clone()),
            });
            ask
        };
        if let Err(error) = self.command("meet-ask", ask).await {
            self.meetings().active = None;
            return Err(error);
        }
        self.show_meeting();
        Ok(self.meeting())
    }

    /// The user says that the other device has accepted the number.
    pub async fn confirm_number(&self) -> Result<()> {
        let (id, result) = {
            let mut meetings = self.meetings();
            let trust = self.trust();
            let me = trust.me()?;
            let active = meetings.active.as_mut().filter(|active| matches!(active.stage, Stage::Asks(_))).ok_or_else(over)?;
            let Stage::Asks(asks) = mem::replace(&mut active.stage, Stage::Enters) else { unreachable!("checked above") };
            (active.id.clone(), asks.confirm(me, Instant::now()))
        };
        match result {
            Ok((met, message)) => { self.finish_guest(id, met, message); Ok(()) }
            Err(error) => { self.fail_meeting(Some(&id), &self.session(), &error); Err(error) }
        }
    }

    /// Asks again after a lost connection, because the relay forgot the request with it. Other meetings are over.
    pub(crate) async fn ask_again(&self, session: &Session) -> Result<()> {
        let ask = self.meetings().active.as_ref().and_then(|active| active.ask.clone().filter(|_| matches!(active.stage, Stage::Asked(_))));
        let Some(ask) = ask else { return Ok(()) };
        match session.ask("meet-ask", ask).await {
            Err(error) if needs_reconnect(&error) => Err(error),
            Err(error) => { self.fail_meeting(None, session, &error); Ok(()) }
            Ok(_) => Ok(()),
        }
    }

    pub(crate) fn connection_lost(&self) {
        let is_lost = {
            let mut meetings = self.meetings();
            meetings.requests.clear();
            // Both go on by reading the member log.
            meetings.active.as_ref().is_some_and(|active| active.ask.is_none() || !matches!(active.stage, Stage::Asked(_)))
                && !meetings.active.as_ref().is_some_and(|active| matches!(active.stage, Stage::Enters | Stage::Adds))
        };
        lock(&self.0.online).clear();
        if is_lost { self.fail_meeting(None, &self.session(), &Error::rejected("offline", "The connection was lost.")); }
    }

    // ---- The host

    /// Shows a QR code that lets one device join the group without a question.
    pub async fn show_group_code(&self) -> Result<Value> {
        self.save().await?;
        let words = lock(&self.0.words).clone();
        let mut meetings = self.meetings();
        let trust = self.trust();
        let point = trust.point().filter(|_| !trust.is_stopped());
        let (Some(code), Some(point)) = (words, point) else { return Err(Error::rejected("group_stopped", "This device has no group that it can add others to now.")) };
        let qr = QrHost::show(trust.me()?, Purpose::Join, &code, point, Instant::now())?;
        let shown = json!({"qr": qr.text(), "code": code, "validitySeconds": LONGEST.as_secs()});
        meetings.shown = Some(Shown { purpose: Purpose::Join, code, qr });
        Ok(shown)
    }

    /// Makes a code for one file to a device that is no friend yet. After the meeting this device sends the file to it.
    pub async fn create_one_time_code(&self) -> Result<Value> {
        self.save().await?;
        self.meetings().check_free()?;
        if self.trust().is_one_time_open(Instant::now()) { return Err(one_time_open()); }
        let answer = self.command("create-one-time-code", json!({})).await?;
        let code = required_string(&answer, "code")?;
        let mut meetings = self.meetings();
        let trust = self.trust();
        let qr = QrHost::show(trust.me()?, Purpose::Transfer, &code, GroupPoint::default(), Instant::now())?;
        let shown = json!({"qr": qr.text(), "code": code, "expiresAt": answer["expiresAt"], "validitySeconds": answer["validitySeconds"]});
        meetings.shown = Some(Shown { purpose: Purpose::Transfer, code, qr });
        Ok(shown)
    }

    /// The window with the code is closed, so nobody can use its secret any more.
    pub fn hide_code(&self) { self.meetings().shown = None; }

    /// Devices that typed the words of the group and wait for a member. Nothing is known about them yet.
    pub fn join_requests(&self) -> Value {
        self.meetings().requests.iter().map(|request| json!({"meetingId": request.id, "expiresAt": request.expires_at})).collect()
    }

    pub(crate) async fn read_requests(&self, session: &Session) -> Result<()> {
        let answer = session.ask("get-meet-requests", json!({})).await?;
        let (mut waiting, mut answers) = (Vec::new(), Vec::new());
        for request in answer["requests"].as_array().ok_or_else(|| Error::Protocol("missing requests".into()))? {
            let (Ok(id), Ok(code), Ok(asked)) = (required_string(request, "meetingId"), required_string(request, "code"), bytes_of(request, "message")) else { continue };
            let is_join = request["purpose"] == "join";
            let is_typed = Request::read(&asked).is_ok();
            if is_join && is_typed { waiting.push(Waiting { id, code, asked, expires_at: request["expiresAt"].clone() }); } else { answers.push((id, code, asked, is_typed)); }
        }
        let is_changed = {
            let mut meetings = self.meetings();
            let is_changed = !meetings.requests.iter().map(|request| &request.id).eq(waiting.iter().map(|request| &request.id));
            meetings.requests = waiting;
            is_changed
        };
        if is_changed { self.emit("requests-changed", json!({})); }
        // The user shows this code right now, so that is the yes.
        for (id, code, asked, is_typed) in answers { self.answer_shown_code(session, id, &code, &asked, is_typed).await; }
        Ok(())
    }

    async fn answer_shown_code(&self, session: &Session, id: String, code: &str, asked: &[u8], is_typed: bool) {
        let answer = {
            let mut meetings = self.meetings();
            let is_free = meetings.check_free().is_ok();
            let trust = self.trust();
            let now = Instant::now();
            let Some(shown) = meetings.shown.as_mut().filter(|shown| is_free && shown.code == code) else { return };
            // This device has entered another code meanwhile, and the file for that comes first.
            if shown.purpose == Purpose::Transfer && trust.is_one_time_open(now) { return; }
            let Ok(me) = trust.me() else { return };
            // A wrong first message changes nothing. Otherwise the relay could use up every code.
            // The words of a group are no yes to somebody who types them.
            let made = if is_typed && shown.purpose == Purpose::Join { return } else if is_typed {
                Request::read(asked).and_then(|request| request.answer(me, code, GroupPoint::default(), now)).map(|(waits, answer)| (Stage::Waits(waits), answer))
            } else {
                shown.qr.answer(me, asked, now).map(|(accepts, answer)| (Stage::Accepts(accepts), answer))
            };
            let Ok((stage, answer)) = made else { return };
            let purpose = shown.purpose;
            meetings.shown = None;
            meetings.active = Some(Active { id: id.clone(), purpose, is_host: true, code: code.to_owned(), stage, until: now + LONGEST, ask: None });
            answer
        };
        self.show_meeting();
        self.send_step(session, &id, "meet-answer", &answer).await;
    }

    /// The user opens a request to join. Now the other device shows a number, and the user types it here.
    pub async fn open_request(&self, meeting_id: &str) -> Result<()> {
        self.save().await?;
        let (id, answer) = {
            let mut meetings = self.meetings();
            meetings.check_free()?;
            let at = meetings.requests.iter().position(|request| request.id == meeting_id).ok_or_else(over)?;
            let trust = self.trust();
            let point = trust.point().filter(|_| !trust.is_stopped()).ok_or_else(|| Error::rejected("group_stopped", "This device has no group that it can add others to now."))?;
            let request = &meetings.requests[at];
            let (waits, answer) = Request::read(&request.asked)?.answer(trust.me()?, &request.code, point, Instant::now())?;
            let Waiting { id, code, .. } = meetings.requests.remove(at);
            meetings.active = Some(Active { id: id.clone(), purpose: Purpose::Join, is_host: true, code, stage: Stage::Waits(waits), until: Instant::now() + LONGEST, ask: None });
            (id, answer)
        };
        self.show_meeting();
        self.emit("requests-changed", json!({}));
        let session = self.live().await?;
        self.send_step(&session, &id, "meet-answer", &answer).await;
        Ok(())
    }

    pub async fn decline_request(&self, meeting_id: &str) -> Result<()> {
        self.meetings().requests.retain(|request| request.id != meeting_id);
        self.command("meet-end", json!({"meetingId": meeting_id})).await.map(drop)
    }

    /// The user types the number that the other device shows. A wrong one ends the meeting.
    pub async fn enter_number(&self, number: &str) -> Result<()> {
        let session = self.live().await?;
        let result = {
            let mut meetings = self.meetings();
            let trust = self.trust();
            let active = meetings.active.as_mut().filter(|active| matches!(active.stage, Stage::Compares(_))).ok_or_else(over)?;
            let me = trust.me()?;
            let Stage::Compares(compares) = mem::replace(&mut active.stage, Stage::Over) else { unreachable!("checked above") };
            compares.compare(me, number, Instant::now()).map(|(accepts, message)| {
                active.stage = Stage::Accepts(accepts);
                (active.id.clone(), message)
            })
        };
        match result {
            Ok((id, message)) => {
                self.show_meeting();
                self.send_step(&session, &id, "meet-message", &message).await;
                Ok(())
            }
            Err(error) => {
                self.meetings().failures.add(Instant::now());
                self.fail_meeting(None, &session, &error);
                Err(error)
            }
        }
    }

    // ---- Both

    /// The user gives up. When both devices have agreed already, it is too late: the other device may be a member before
    /// the cancellation arrives. Then the result comes in a moment, and the user can take it back.
    pub async fn cancel_meeting(&self) -> Result<()> {
        let active = {
            let mut meetings = self.meetings();
            if meetings.active.as_ref().is_some_and(|active| matches!(active.stage, Stage::Enters | Stage::Adds)) {
                return Err(Error::rejected("too_late", "The devices are being connected right now. You can remove the other one afterwards."));
            }
            meetings.end(None)
        };
        self.report_failure(active, &self.session(), &Error::rejected("cancelled", "Cancelled."));
        Ok(())
    }

    async fn send_step(&self, session: &Session, id: &str, command: &str, message: &[u8]) {
        if let Err(error) = session.ask(command, json!({"meetingId": id, "message": b64(message)})).await { self.fail_meeting(Some(id), session, &error); }
    }

    /// The next message of the other device.
    pub(crate) async fn meeting_message(&self, session: &Session, data: &Value) {
        let (Some(id), Ok(message)) = (data["meetingId"].as_str(), bytes_of(data, "message")) else { return };
        let result = {
            let mut meetings = self.meetings();
            let trust = self.trust();
            let Some(active) = meetings.active.as_mut().filter(|active| active.id == id) else { return };
            // Only these wait for the other device. Everything else is too much or too early.
            if !matches!(active.stage, Stage::Asked(_) | Stage::Scanned(_) | Stage::Shows(_) | Stage::Waits(_) | Stage::Accepts(_)) { return; }
            let (now, counts) = (Instant::now(), active.counts());
            let stage = mem::replace(&mut active.stage, Stage::Over);
            trust.me().and_then(|me| match stage {
                Stage::Asked(guest) => guest.reveal(&message, now).map(|(shows, answer)| (Stage::Shows(shows), Next::Send(answer))),
                Stage::Shows(shows) => shows.accepted(&message, now).map(|asks| (Stage::Asks(asks), Next::Wait)),
                Stage::Scanned(guest) => guest.finish(me, &message, now).map(|(met, answer)| (Stage::Enters, Next::Guest(met, answer))),
                Stage::Waits(waits) => waits.check(&message, now).map(|compares| (Stage::Compares(compares), Next::Wait)),
                Stage::Accepts(accepts) => accepts.finish(&message, now).map(|met| (Stage::Adds, Next::Host(met))),
                _ => unreachable!("checked above"),
            }).map(|(stage, next)| {
                if matches!(stage, Stage::Shows(_) | Stage::Enters) { active.until = now + LONGEST; }
                active.stage = stage;
                next
            }).inspect_err(|_| if counts { meetings.failures.add(now) })
        };
        match result {
            Ok(next) => {
                self.show_meeting();
                match next {
                    Next::Send(answer) => self.send_step(session, id, "meet-message", &answer).await,
                    Next::Wait => {}
                    Next::Guest(met, answer) => self.finish_guest(id.to_owned(), met, answer),
                    Next::Host(met) => self.finish_host(id.to_owned(), met),
                }
            }
            Err(error) => self.fail_meeting(Some(id), session, &error),
        }
    }

    /// The guest trusts the host now. It sends its last word and waits for the group.
    fn finish_guest(&self, id: String, met: Met, message: Vec<u8>) {
        let client = self.clone();
        self.show_meeting();
        tokio::spawn(async move {
            let result = async {
                let session = client.live().await?;
                match session.ask("meet-message", json!({"meetingId": id, "message": b64(&message)})).await {
                    // It may have arrived. Then the member log shows it.
                    Err(error) if needs_reconnect(&error) && met.group != GroupPoint::default() => {}
                    result => { result?; }
                }
                client.met(&id, &met, Side::Guest).await
            }.await;
            client.end_meeting(&id, &met, Side::Guest, result);
        });
    }

    /// The host trusts the guest now.
    fn finish_host(&self, id: String, met: Met) {
        let client = self.clone();
        tokio::spawn(async move {
            let result = client.met(&id, &met, Side::Host).await;
            client.end_meeting(&id, &met, Side::Host, result);
        });
    }

    async fn met(&self, id: &str, met: &Met, side: Side) -> Result<()> {
        let purpose = self.meetings().active.as_ref().filter(|active| active.id == id).map(|active| (active.purpose, active.code.clone()));
        let Some((purpose, code)) = purpose else { return Err(over()) };
        match (purpose, side) {
            (Purpose::Join, Side::Host) => self.add_guest(met).await,
            (Purpose::Join, Side::Guest) => self.enter_group(met, || self.meetings().active.as_ref().is_none_or(|active| Instant::now() >= active.until)).await,
            (Purpose::Transfer, _) => {
                self.trust().begin_one_time(met, side, Instant::now());
                *lock(&self.0.one_time_code) = (side == Side::Host).then_some(code);
                if let Err(error) = self.save().await {
                    self.trust().forget_one_time(&met.card.key);
                    return Err(error);
                }
                self.changed();
                // The keys of the other device are from a moment ago, so this can also happen later.
                if let Ok(session) = self.live().await { let _ = self.read_peers(&session).await; }
                Ok(())
            }
        }
    }

    fn end_meeting(&self, id: &str, met: &Met, side: Side, result: Result<()>) {
        let session = self.session();
        if let Err(error) = result { return self.fail_meeting(Some(id), &session, &error); }
        let Some(active) = self.meetings().active.take_if(|active| active.id == id) else { return };
        let mut done = active.names();
        done["stage"] = json!("done");
        (done["deviceId"], done["deviceName"], done["platform"]) = (json!(met.card.key.device_id()), json!(met.card.name), json!(met.card.platform));
        self.emit("meeting", done);
        if side == Side::Host { self.tell_end(&session, active.id); }
    }

    /// Ends the meeting without a result, if it is still this one, and tells everybody.
    fn fail_meeting(&self, id: Option<&str>, session: &Session, error: &Error) {
        let active = self.meetings().end(id);
        self.report_failure(active, session, error);
    }

    fn report_failure(&self, active: Option<Active>, session: &Session, error: &Error) {
        let Some(active) = active else { return };
        let mut failed = active.names();
        (failed["stage"], failed["reason"], failed["message"]) = (json!("failed"), json!(error.reason().unwrap_or("failed")), json!(error.to_string()));
        self.emit("meeting", failed);
        self.tell_end(session, active.id);
    }

    fn tell_end(&self, session: &Session, id: String) {
        if session.is_closed() { return; }
        let client = self.clone();
        // The relay also ends it by itself, only later.
        tokio::spawn(async move { let _ = client.session().ask("meet-end", json!({"meetingId": id})).await; });
    }

    /// The relay says that the other device is gone.
    pub(crate) fn meeting_ended(&self, data: &Value) {
        {
            let mut meetings = self.meetings();
            let Some(active) = meetings.active.as_mut().filter(|active| data["meetingId"] == active.id.as_str()) else { return };
            match active.stage {
                // The host has added this device, or it never will. The member log tells which of the two. A host that
                // only lost its connection goes on.
                Stage::Enters => {
                    if data["reason"] == "cancelled" { active.until = active.until.min(Instant::now() + LAST_LOOK); }
                    return;
                }
                Stage::Adds => return,
                _ => {}
            }
        }
        let (reason, message) = match data["reason"].as_str() {
            Some("declined") => ("declined", "The other device declined."),
            Some("timeout") => ("timeout", "It took too long. Please try again."),
            Some("offline") => ("offline", "The other device lost its connection."),
            _ => ("peer_cancelled", "The other device cancelled."),
        };
        self.fail_meeting(None, &self.session(), &Error::rejected(reason, message));
    }

    pub(crate) fn end_late_meeting(&self, session: &Session) {
        let now = Instant::now();
        let is_late = {
            let mut meetings = self.meetings();
            // Entering a group and adding a guest end by themselves.
            meetings.shown.take_if(|shown| shown.qr.is_over(now));
            meetings.active.as_ref().is_some_and(|active| now >= active.until && !matches!(active.stage, Stage::Enters | Stage::Adds))
        };
        if is_late { self.fail_meeting(None, session, &Error::rejected("timeout", "It took too long. Please try again.")); }
    }
}
