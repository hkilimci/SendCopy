import Domain
import Foundation
import Session
import SessionTesting
import Testing
@testable import Presentation

/// What the screens and notifications show, and what the user's actions do. The core is a fake one.
@MainActor
final class PresentationTests {
    private final class FakeClipboard: Clipboard {
        var content: ClipEntry?
        var isBlocked = false
        func write(_ entry: ClipEntry) throws {
            if isBlocked { throw SessionError("The clipboard is not available.") }
            content = entry
        }
        /// What another app copied.
        var shared: SharedContent?
        var privateText: String?
        func writePrivate(_ text: String) { privateText = text }
        var hasNew: Bool { shared != nil }
        func readNew() async -> SharedContent? {
            defer { skipNew() }
            return shared
        }
        func skipNew() { shared = nil }
    }

    private let folder = TemporaryFolder()
    private let clock = TestClock()
    private let core = FakeCore()
    private let clipboard = FakeClipboard()

    private func open() async throws -> AppModel {
        let session = try await RelaySession.open(
            folder: folder["data"], deviceName: "iPhone", secrets: MemorySecrets(), files: TestFiles(folder["Documents"]), core: core, clock: clock
        ) { Data(count: 32) }
        let model = AppModel(session: session, clipboard: clipboard, clock: clock)
        model.setVisible(true)
        model.becameActive()
        return model
    }

    private func connect() async throws -> AppModel {
        let model = try await open()
        model.devices.usesOwnRelay = true
        model.devices.serverInput = "https://Relay.example/"
        model.devices.connect()
        try await until("connection") { model.devices.connection.isOnline && model.activity.current == nil }
        return model
    }

    /// A phone in a group with a Mac that is online and a PC that is offline.
    private func pair() async throws -> AppModel {
        core.show(group: group)
        let model = try await connect()
        #expect(peers(model).count == 2)
        return model
    }

    private let group = FakeCore.group(FakeCore.device("mac", "Mac", "macos"), FakeCore.device("pc", "PC", "windows", false))

    /// The event of the core, and its answer to `meeting`.
    private func meet(_ stage: String, _ purpose: String = "join", _ role: String = "guest", _ more: String = "") {
        let data = #"{"stage":"\#(stage)","purpose":"\#(purpose)","role":"\#(role)"\#(more)}"#
        core.answer("meeting", ["done", "failed"].contains(stage) ? "null" : data)
        core.emit("meeting", data)
    }

    private func type(_ code: String, _ model: AppModel) { _ = model.meetings.typeWord(code, in: 0) }
    private func peers(_ model: AppModel) -> [PeerRow] { if case .member(let peers) = model.devices.group { peers } else { [] } }

    private func uuid(_ id: Int) -> String { "00000000-0000-0000-0000-00000000000\(id)" }
    private func offer(_ id: Int, _ name: String = "a.txt", content: String = "file") -> String {
        #"{"transferId":"\#(uuid(id))","fileName":"\#(name)","fileSize":1536,"senderDeviceId":"mac","senderDeviceName":"Mac","content":"\#(content)","needsApproval":true}"#
    }

    private func listOffers(_ offers: String...) {
        core.answer("pending_offers", "[\(offers.joined(separator: ","))]")
        core.emit("offers-changed")
    }

    private func shared(_ name: String, _ text: String = "abc") -> SharedFile { SharedFile(url: folder.write("in/\(name)", Data(text.utf8)), name: name, isImage: false) }
    private func settle() async throws { try await Task.sleep(for: .milliseconds(40)) }
    private func titles(_ model: AppModel) -> [String] { model.history.rows.map(\.title) }
    private func id(_ title: String, _ model: AppModel) throws -> UUID { try #require(model.history.rows.first { $0.title == title }).id }

    private func add(_ texts: String..., to model: AppModel) async throws {
        for text in texts {
            let before = model.activity.message
            model.history.add(SharedContent(text: text))
            try await until("item \(text)") { self.titles(model).contains(text) && model.activity.message != before }
        }
    }

    // Start and connection

    @Test func firstStartAsksOnlyForTheRelayAndLeadsToTheGroup() async throws {
        let model = try await open()
        #expect(model.isNew && model.section == .history && !model.devices.usesOwnRelay)
        model.devices.usesOwnRelay = true
        model.devices.serverInput = "relay.example"
        model.devices.connect()
        try await until("refused address") { model.activity.message?.text.contains("https://") == true && model.activity.current == nil }
        #expect(model.isNew && !model.devices.connection.isWanted)
        model.devices.serverInput = "https://Relay.example/"
        model.devices.connect()
        try await until("connection") { model.devices.connection.isOnline && !model.isNew }
        #expect(model.section == .devices && model.devices.serverInput == "https://relay.example" && model.devices.relayName == "relay.example")
        // A later connection leaves the user where they are.
        model.section = .history
        try await until("idle") { model.activity.current == nil }
        #expect(model.activity.message?.text == "Connected.")
        model.devices.connect()
        try await settle()
        #expect(model.section == .history)
    }

    @Test func welcomeEndsWhenALaterAttemptConnects() async throws {
        core.fail("connect", "timeout")
        let model = try await open()
        model.devices.connect()
        try await until("failure") { model.activity.message?.text == "why" && model.activity.current == nil }
        #expect(model.isNew)
        core.answer("connect")
        clock.advance(10)
        model.tick()
        try await until("connection") { model.devices.connection.isOnline }
        model.tick()
        #expect(!model.isNew && model.section == .devices)
    }

    @Test func relayOfSendCopyIsTheStandard() async throws {
        let model = try await open()
        model.devices.connect()
        try await until("connection") { model.devices.connection.isOnline && model.activity.current == nil }
        #expect(model.devices.relayName == "SendCopy" && model.devices.serverInput.isEmpty)
    }

    @Test func longProgressNeverGoesBackAndLastsBetweenTwoFiles() {
        func row(_ id: String, _ phase: TransferPhase) -> TransferRow { TransferRow(id: id, title: id, detail: "", isSending: true, phase: phase, percent: nil, discardText: "") }
        var progress = LongProgress()
        func follow(_ rows: [TransferRow], _ shares: [String: Double] = [:]) -> Bool { progress.follow(rows, shares: shares, now: clock.now) }
        // Nobody has accepted yet.
        #expect(!follow([row("a", .running), row("b", .waiting)], ["a": 0]))
        #expect(follow([row("a", .running), row("b", .waiting)], ["a": 0.0042]))
        #expect(progress.completed == 42 && progress.total == 10_000 && progress.title == "Sending" && progress.text == "a")
        // The second file has not started yet.
        clock.advance(19)
        #expect(follow([row("b", .running)]))
        #expect(progress.completed == 10_000)
        #expect(follow([row("b", .running)], ["b": 0.5]))
        #expect(progress.completed == 15_000 && progress.total == 20_000)
        clock.advance(20)
        #expect(!follow([row("b", .running)]))
        #expect(progress == LongProgress())
        #expect(follow([row("b", .running)], ["b": 0.6]))
        #expect(!follow([]))
    }

    @Test func welcomeCanBeSkipped() async throws {
        let model = try await open()
        model.skipWelcome()
        #expect(!model.isNew && model.section == .history)
    }

    @Test func connectionButtonStopsAConnectionThatIsTriedAgain() async throws {
        let model = try await pair()
        model.devices.disconnect()
        try await until("disconnected") { model.devices.connection == ConnectionUi(text: "Not connected", isOnline: false, isWanted: false) && model.activity.current == nil }
        core.fail("connect", "timeout")
        model.devices.connect()
        try await until("next attempts") { model.activity.message?.text == "why" && model.activity.current == nil }
        #expect(model.devices.connection == ConnectionUi(text: "Offline. SendCopy tries again.", isOnline: false, isWanted: true))
        model.devices.disconnect()
        try await until("no more attempts") { !model.devices.connection.isWanted && model.activity.current == nil }
    }

    @Test func groupAndDevicesFollowTheSession() async throws {
        let model = try await connect()
        #expect(model.devices.group == .none && model.devices.groupProblem == nil)
        core.answer("create_group") { [core] _ in
            core.show(group: FakeCore.group(isStopped: true))
            return .null
        }
        model.devices.createGroup()
        try await until("group") { model.devices.group == .member(peers: []) && model.activity.current == nil }
        // The core still reads it.
        #expect(model.devices.isCheckingGroup && model.devices.groupProblem == nil && !model.devices.canAddDevice && !model.meetings.isShowingGroup)
        core.show(group: FakeCore.group(warning: #"{"deviceName":"Mac"}"#))
        try await until("conflict") { model.devices.groupProblem?.hasPrefix("Mac knows a different version of this group") == true }
        core.show(group: FakeCore.group(isStopped: true, warning: "{}"))
        try await until("other conflict") { model.devices.groupProblem?.hasPrefix("The devices of this group do not agree") == true }
        #expect(!model.devices.isCheckingGroup && !model.devices.canAddDevice)
        core.show(group: group)
        try await until("members") { self.peers(model).map(\.detail) == ["macOS", "Windows · offline"] && model.devices.groupProblem == nil && model.devices.canAddDevice }
        core.answer("leave_group") { [core] _ in
            core.show()
            return .null
        }
        model.devices.leaveGroup()
        try await until("left") { model.devices.group == .none && model.activity.message?.text == "This device left the group." }
        core.emit("core-offline")
        try await until("unknown") { model.devices.group == .unknown }
    }

    @Test func groupCanBeForgottenWhenTheRelayDoesNotAnswer() async throws {
        core.fail("leave_group", "timeout")
        let model = try await pair()
        model.devices.leaveGroup()
        try await until("question") { model.devices.decision?.title == "The relay did not answer" && model.activity.current == nil }
        model.devices.decide(false)
        #expect(model.devices.decision == nil && core.callsTo("forget_group").isEmpty)
        core.fail("leave_group", "rejected", "not_changed")
        model.devices.leaveGroup()
        try await until("other question") { model.devices.decision?.title == "This device could not leave the group" && model.activity.current == nil }
        core.answer("forget_group") { [core] _ in
            core.show()
            return .null
        }
        model.devices.decide(true)
        try await until("forgotten") { model.devices.group == .none && model.devices.decision == nil && model.activity.current == nil }
    }

    @Test func groupCanBeForgottenWhileTheRelayIsAway() async throws {
        let model = try await pair()
        #expect(!model.devices.canForgetGroup)
        core.emit("core-offline")
        try await until("outage") { model.devices.canForgetGroup }
        #expect(model.devices.group == .unknown && model.devices.decision == nil)
        model.devices.forgetGroup()
        #expect(model.devices.decision?.title == "This works without the relay")
        core.answer("forget_group") { [core] _ in
            core.show()
            return .null
        }
        model.devices.decide(true)
        try await until("forgotten") { !model.devices.canForgetGroup && model.activity.message?.text == "This device has forgotten the group." }
        #expect(core.callsTo("leave_group").isEmpty)
    }

    @Test func damagedKeysLeadToAQuestion() async throws {
        core.fail("connect", "rejected", "state_damaged")
        let model = try await open()
        model.devices.connect()
        try await until("question") { model.devices.decision?.button == "Start Again" && model.activity.current == nil }
        #expect(model.devices.decision?.title == "SendCopy cannot open the keys of this device" && model.activity.message == nil && !model.devices.connection.isWanted)
        model.devices.decide(false)
        try await until("no") { model.devices.decision == nil && !model.devices.connection.isWanted && model.activity.current == nil }
        model.devices.connect()
        try await until("question again") { model.devices.decision != nil && model.activity.current == nil }
        core.answer("connect")
        model.devices.decide(true)
        try await until("new device") { model.devices.connection.isOnline && model.activity.message?.text == "Connected as a new device." }
        #expect(model.devices.decision == nil && core.resets == [false, false, true])
    }

    @Test func groupCodeIsShownOnlyOnRequest() async throws {
        core.answer("show_group_code", #"{"qr":"SENDCOPY1:x","code":"river-stone-cloud-lamp","validitySeconds":120}"#)
        let model = try await pair()
        #expect(!model.meetings.isShowingGroup && !model.needsScreen)
        model.meetings.showGroup()
        try await until("code") { model.meetings.groupCode?.words == "river-stone-cloud-lamp" }
        #expect(model.meetings.isShowingGroup && model.needsScreen)
        model.history.copyCode("river-stone-cloud-lamp")
        #expect(clipboard.privateText == "river-stone-cloud-lamp" && clipboard.content == nil && titles(model).isEmpty)
        // The user may have gone away.
        clock.advance(5 * 60)
        #expect(!model.needsScreen)
        model.meetings.hideGroup()
        #expect(!model.meetings.isShowingGroup && model.meetings.groupCode == nil)
    }

    private func current(_ model: AppModel, _ purpose: Meeting.Purpose = .join) -> MeetingUi? { model.meetings.current(purpose) }

    @Test func phoneJoinsStepByStep() async throws {
        let model = try await connect()
        model.section = .history
        #expect(!model.meetings.canJoin)
        type("one two three four", model)
        #expect(model.meetings.canJoin)
        core.answer("meeting", #"{"stage":"waiting","purpose":"join","role":"guest"}"#)
        model.meetings.join()
        try await until("waiting") { self.current(model)?.title == "Waiting for the other device…" && model.activity.current == nil }
        #expect(core.callsTo("enter_code").map { $0["code"].text } == ["one-two-three-four"])
        // The page with the next step opens by itself, and a second request is not possible.
        #expect(model.section == .devices && !model.meetings.canJoin && current(model, .transfer) == nil && model.needsScreen)
        meet("show-number", "join", "guest", #","number":"012345""#)
        try await until("number") { self.current(model)?.task == .read("012 345") }
        meet("confirm")
        try await until("question") { self.current(model)?.task == .confirm && self.current(model)?.title == "Did the other device accept the number?" }
        model.meetings.confirmNumber()
        meet("finishing")
        try await until("end") { self.current(model)?.title == "Connecting the devices…" && self.current(model)?.canCancel == false }
        #expect(model.meetings.words.isComplete)
        core.show(group: group)
        meet("done", "join", "guest", #","deviceId":"mac","deviceName":"Mac","platform":"macos""#)
        try await until("group") { self.peers(model).count == 2 && self.current(model) == nil && model.activity.message?.text == "This device is now in a group with Mac." }
        #expect(model.meetings.words == PairingWords() && core.callsTo("confirm_number").count == 1)
    }

    @Test func memberTypesTheNumberOfTheNewDevice() async throws {
        let model = try await pair()
        core.answer("join_requests", #"[{"meetingId":"m1"},{"meetingId":"m2"}]"#)
        core.emit("requests-changed")
        try await until("requests") { model.meetings.requests.count == 2 }
        core.answer("join_requests", #"[{"meetingId":"m2"}]"#)
        model.meetings.decline("m1")
        try await until("declined") { model.activity.message?.text == "Request declined." && model.meetings.requests.map(\.id) == ["m2"] }
        model.meetings.open("m1")
        #expect(model.activity.message?.text == "This request is no longer waiting.")
        model.meetings.open("m2")
        try await until("request opened") { !self.core.callsTo("open_request").isEmpty }
        meet("enter-number", "join", "host", #","deviceName":"Tablet""#)
        try await until("question") { self.current(model)?.title == "Type the number that Tablet shows" && self.current(model)?.task == .type }
        // One meeting at a time.
        #expect(model.meetings.requests.isEmpty && core.callsTo("open_request").map { $0["meetingId"].text } == ["m2"])
        model.meetings.numberInput = "123 45"
        #expect(!model.meetings.canContinue)
        model.meetings.numberInput = "123 456"
        #expect(model.meetings.canContinue)
        model.meetings.enterNumber()
        meet("finishing", "join", "host")
        try await until("right number") { self.current(model)?.title == "The number is right. Confirm it on the other device now." && model.meetings.numberInput.isEmpty }
        #expect(core.callsTo("enter_number").map { $0["number"].text } == ["123456"] && current(model)?.canCancel == true)
        model.meetings.cancel()
        try await until("cancelled") { self.core.callsTo("cancel_meeting").count == 1 }
        // The other device gives up while the user types. The next meeting has another number.
        meet("enter-number", "join", "host")
        try await until("question") { self.current(model)?.task == .type }
        model.meetings.numberInput = "123"
        meet("failed", "join", "host", #","reason":"peer_cancelled","message":"Gone.""#)
        try await until("empty field") { model.meetings.numberInput.isEmpty }
        // Without a number, for example after a QR code, there is nothing to confirm.
        meet("failed", "join", "host", #","reason":"cancelled","message":"Cancelled.""#)
        meet("finishing", "join", "host")
        try await until("other meeting") { self.current(model)?.title == "Connecting the devices…" }
    }

    @Test func newDeviceCanBeTakenBack() async throws {
        let model = try await pair()
        core.emit("member-added", #"{"deviceId":"mac","deviceName":"Mac","addedBy":null}"#)
        core.emit("member-added", #"{"deviceId":"pc","deviceName":"PC","addedBy":"Mac"}"#)
        try await until("new devices") { model.devices.newcomers.map(\.title) == ["Mac joined your group.", "PC joined your group."] }
        #expect(model.devices.newcomers.map(\.detail) == [nil, "Mac added it."] && model.devices.newcomers.map(\.canUndo) == [true, false])
        model.devices.dismiss("pc")
        #expect(model.devices.newcomers.count == 1)
        core.answer("undo_join") { [core] _ in
            core.show(group: FakeCore.group())
            return .null
        }
        model.devices.undoJoin("mac")
        try await until("undone") { self.peers(model).isEmpty && model.devices.newcomers.isEmpty && model.activity.message?.text == "Mac was removed." }
    }

    @Test func userReadsThatTheRequestEndedWithThePause() async throws {
        let model = try await connect()
        type("one two three four", model)
        meet("waiting")
        try await until("waiting") { self.current(model) != nil }
        model.setVisible(false)
        #expect(model.needsBackgroundTime)
        await model.pause()
        let ended = "Your request to join ended, because iOS paused SendCopy. Ask again, and keep SendCopy open."
        #expect(model.alerts.current.map(\.text) == [ended])
        core.answer("meeting")
        model.setVisible(true)
        #expect(model.activity.message?.text == ended && model.alerts.current.isEmpty)
        try await until("return") { model.devices.connection.isOnline }
        // The words are still there.
        #expect(current(model) == nil && model.meetings.canJoin)
    }

    @Test func backgroundTimeLastsUntilTheCoreHasClosedItsFolder() async throws {
        let model = try await connect()
        let answer = Later()
        core.answer("disconnect") { _ in try await answer.wait() }
        model.setVisible(false)
        clock.advance(10)
        model.tick()
        try await until("rest") { !model.devices.connection.isOnline }
        try await settle()
        #expect(model.needsBackgroundTime)
        answer.give()
        try await until("end") { !model.needsBackgroundTime }
    }

    @Test func notificationsAboutDevicesLeadToTheirPage() async throws {
        let model = try await pair()
        model.setVisible(false)
        core.answer("join_requests", #"[{"meetingId":"m1"}]"#)
        core.emit("requests-changed")
        core.emit("member-added", #"{"deviceId":"mac","deviceName":"Mac","addedBy":"PC"}"#)
        try await until("alerts") { model.alerts.current.map(\.text) == ["A new device wants to join your group.", "Mac joined your group. PC added it."] }
        for alert in model.alerts.current {
            model.section = .history
            model.open(alert: alert.id)
            #expect(model.section == .devices)
        }
        model.open(alert: "news")
        #expect(model.section == .transfers)
        // The number is not on the lock screen.
        meet("show-number", "transfer", "guest", #","number":"012345""#)
        try await until("meeting") { model.alerts.current.last?.text == "Open SendCopy to continue." }
        model.open(alert: model.alerts.current.last!.id)
        #expect(model.section == .transfers)
    }

    @Test func knownDeviceIsSavedTaggedAndChosen() async throws {
        let model = try await pair()
        func show(_ rule: String, _ tag: String = "", isOnline: Bool = true, others: [String] = []) {
            // The Mac is in the group, so it is not in this list.
            let mac = FakeCore.device("mac", "Mac", "macos", true, #","rule":"ask","tag":"""#)
            core.show(group: group, saved: [mac, FakeCore.device("pc2", "Office", "windows", isOnline, #","rule":"\#(rule)","tag":"\#(tag)""#)], contacts: others)
        }
        core.show(group: group, contacts: [FakeCore.device("pc2", "Office", "windows"), FakeCore.device("x", "Other", "linux")])
        try await until("suggestions") { model.known.suggestions.map(\.name) == ["Office", "Other"] }
        model.known.dismiss("x")
        try await until("dismissed") { model.known.suggestions.count == 1 }

        core.answer("save_device") { _ in
            show("ask", isOnline: false)
            return .null
        }
        model.known.save("pc2")
        try await until("saved") { model.known.rows.count == 1 && model.activity.current == nil }
        let row = model.known.rows[0]
        #expect(row.peer.detail == "Windows · offline, or it has not saved this device" && !row.peer.isOnline && model.known.suggestions.isEmpty)

        model.known.open("pc2")
        #expect(model.known.opened == row)
        core.answer("update_device") { _ in
            show("deny", "Studio")
            return .null
        }
        model.known.saveTag("Studio")
        try await until("tag") { model.known.opened?.tag == "Studio" && model.activity.current == nil }
        #expect(model.known.tags == ["Studio", "Family", "Work", "Friends"] && model.known.tagInput == "Studio")
        #expect(model.known.opened?.rule == .deny && model.known.opened?.peer.detail == "Windows" && KnownModel.label(.deny) == "One-Time Code Only")
        model.known.tagInput = String(repeating: "x", count: 50)
        #expect(model.known.tagInput.count == 40)

        // The own rule is not about sending.
        model.send.begin(SharedContent(text: "look"))
        #expect(model.send.state?.peers.map(\.name) == ["Mac", "PC", "Office"])
        // This phone cannot send to it now, and does not know why.
        show("deny", "Studio", isOnline: false)
        try await until("offline") { model.send.state?.peers.map(\.name) == ["Mac", "PC"] }
        core.answer("forget_device") { [core, group] _ in
            core.show(group: group)
            return .null
        }
        model.known.forget()
        try await until("forgotten") { model.known.rows.isEmpty && model.known.opened == nil && model.activity.message?.text == "Office was deleted." }
    }

    @Test func knownDeviceCanBeChosenWithoutAGroup() async throws {
        core.show(saved: [FakeCore.device("pc2", "Office", "windows", true, #","rule":"ask","tag":"""#)])
        let model = try await connect()
        #expect(model.known.rows.count == 1)
        model.send.begin(SharedContent(files: [shared("a.txt")]))
        #expect(model.send.state?.peers.map(\.id) == ["pc2"] && model.send.state?.hint == nil)
        model.send.send(to: "pc2")
        try await until("sent") { self.core.callsTo("send_file").map { $0["deviceId"].text } == ["pc2"] }
    }

    @Test func settingsChangeTheLookAndTheClipboard() async throws {
        let model = try await pair()
        model.settings.appearance = .dark
        try await until("dark") { model.settings.appearance == .dark }
        core.emit("text", #"{"messageId":"1","deviceName":"Mac","text":"from Mac"}"#)
        try await until("copied") { self.clipboard.content?.title == "from Mac" }

        clipboard.shared = SharedContent(text: "private")
        model.becameActive()
        try await until("ignored") { self.clipboard.shared == nil }
        model.settings.sharesCopies = true
        try await until("setting") { model.settings.sharesCopies }
        clipboard.shared = SharedContent(text: "password", isSensitive: true)
        model.becameActive()
        try await until("also ignored") { self.clipboard.shared == nil }
        clipboard.shared = SharedContent(text: "for all")
        model.becameActive()
        try await until("sent") { self.core.callsTo("send_text_to_group").count == 1 }
        #expect(titles(model) == ["for all", "from Mac"])
    }

    @Test func receivedContentWaitsForTheVisibleAppAndKeepsANewerCopy() async throws {
        let model = try await pair()
        model.settings.sharesCopies = true
        try await until("setting") { model.settings.sharesCopies }
        func receiveWhileHidden(_ text: String) async throws {
            model.setVisible(false)
            core.emit("text", #"{"messageId":"1","deviceName":"Mac","text":"\#(text)"}"#)
            try await until("received") { model.alerts.current.map(\.text) == ["Received text from Mac. Open SendCopy, and it is ready to paste."] }
            model.setVisible(true)
        }
        try await receiveWhileHidden("one")
        #expect(clipboard.content == nil)
        model.becameActive()
        try await until("copied") { self.clipboard.content?.title == "one" }

        try await receiveWhileHidden("two")
        clipboard.shared = SharedContent(text: "my own")
        model.becameActive()
        try await until("sent") { self.core.callsTo("send_text_to_group").map { $0["text"].text } == ["my own"] }
        #expect(clipboard.content?.title == "one")
    }

    @Test func failedRequestShowsItsMessageAndKeepsTheWords() async throws {
        let model = try await connect()
        core.fail("enter_code", "rejected", "unknown_code")
        type("wrong code of nobody", model)
        model.meetings.join()
        try await until("message") { model.activity.message?.text == "why" && model.activity.current == nil }
        #expect(model.meetings.words.words == ["wrong", "code", "of", "nobody"] && model.meetings.canJoin)
    }

    @Test func codeIsTypedIntoFourBoxesOrScanned() async throws {
        let model = try await connect()
        #expect(model.meetings.typeWord("River ", in: 0) == 1)
        #expect(model.meetings.typeWord("stone", in: 1) == nil)
        #expect(!model.meetings.canJoin)
        model.meetings.join()
        for other in ["https://example.com", "cloud-lamp-river-stone"] {
            model.activity.note("")
            model.meetings.isScanning = true
            model.meetings.scanned(other)
            #expect(model.activity.message?.text == "This is not a QR code of SendCopy." && !model.meetings.isScanning)
        }
        #expect(core.callsTo("enter_code").isEmpty)
        // The camera found it just after the user had closed the scanner.
        model.meetings.scanned("SENDCOPY1:late")
        #expect(model.activity.current == nil)
        // It can be for a group or for a file, and the core knows which.
        model.meetings.isScanning = true
        model.meetings.scanned("SENDCOPY1:abc")
        try await until("request") { self.core.callsTo("enter_code").map { $0["code"].text } == ["SENDCOPY1:abc"] }
        meet("finishing", "transfer", "guest")
        try await until("page") { model.section == .transfers && self.current(model, .transfer)?.title == "Connecting the devices…" }
    }

    @Test func nameCanBeChangedButNotEmptied() async throws {
        let model = try await pair()
        model.settings.nameInput = " Old iPhone "
        model.settings.rename()
        try await until("name") { model.settings.nameInput == "Old iPhone" }
        model.settings.nameInput = " "
        model.settings.rename()
        try await until("old name") { model.settings.nameInput == "Old iPhone" }
        #expect(core.callsTo("rename").count == 1)
    }

    @Test func equalMessagesAreShownTwiceAndANewOneIsNotLost() async throws {
        let activity = try await open().activity
        activity.note("a")
        let first = try #require(activity.message)
        activity.note("a")
        #expect(activity.message != first)
        activity.shown(first)
        #expect(activity.message?.text == "a")
        activity.shown(try #require(activity.message))
        #expect(activity.message == nil)
    }

    // History

    @Test func pasteAddsTextButNoFiles() async throws {
        let model = try await open()
        #expect(!model.history.canClear)
        try await add("one", "two", to: model)
        #expect(titles(model) == ["two", "one"] && model.history.rows[0].detail == "iPhone · now")
        for wrong in [nil, SharedContent(), SharedContent(files: [shared("a.pdf")])] {
            model.activity.note("")
            model.history.add(wrong)
            try await until("refusal") { model.activity.message?.text.hasPrefix("Only text and images") == true }
        }
        model.history.add(SharedContent(text: "password", isSensitive: true))
        try await until("private") { model.activity.message?.text == "This is private, so SendCopy does not keep it." }
        #expect(titles(model).count == 2)
        clock.advance(61 * 60)
        model.tick()
        #expect(model.history.rows[0].detail == "iPhone · 1 hr")
    }

    @Test func searchAndFilterShareOneList() async throws {
        let model = try await open()
        try await add("İzmir", "Ankara", "izin", to: model)
        model.history.search = " iz "
        #expect(titles(model) == ["izin", "İzmir"])
        model.history.filter = .image
        #expect(titles(model).isEmpty && model.history.canClear)
    }

    @Test func pinnedItemStaysOnTopAndSurvivesClearing() async throws {
        let model = try await open()
        try await add("a", "b", to: model)
        try model.history.togglePin(id("a", model))
        #expect(titles(model) == ["a", "b"] && model.history.rows[0].isPinned)
        model.history.clear()
        #expect(titles(model) == ["a"] && model.activity.message?.text == "History cleared. Pinned items stay.")
        for i in 0..<9 { try await add("\(i)", to: model) }
        for i in 0..<9 { try model.history.togglePin(id("\(i)", model)) }
        #expect(model.activity.message?.text == "Pinned items are limited to 9 and 32 MB. Unpin one first.")
        #expect(model.history.rows.count(where: \.isPinned) == 9)
    }

    @Test func copyPutsTheItemOnTheClipboard() async throws {
        let model = try await open()
        model.history.add(SharedContent(text: "plain", html: "<b>plain</b>"))
        try await until("item") { model.activity.message?.text == "Added to the history." }
        let id = try id("plain", model)
        #expect(model.history.detail(id)?.hasFormatting == true)
        model.history.copy(id)
        try await until("message") { model.activity.message?.text == "Copied." }
        #expect(clipboard.content?.kind == .richText)
        model.history.copy(id, asPlainText: true)
        try await until("plain copy") { self.clipboard.content?.parts == [.text("plain")] }
        clipboard.isBlocked = true
        model.history.copy(id)
        try await until("problem") { model.activity.message?.text == "The clipboard is not available." }
    }

    @Test func openItemShowsASafePreview() async throws {
        let model = try await open()
        model.history.add(SharedContent(text: String(repeating: "€", count: 50_000)))
        try await until("item") { self.titles(model).count == 1 }
        let id = model.history.rows[0].id
        guard case .text(let text, isCut: true)? = model.history.detail(id)?.preview else { throw DidNotHappen("preview") }
        #expect(text.allSatisfy { $0 == "€" })
        model.history.delete(id)
        #expect(model.history.detail(id) == nil && model.history.entry(id) == nil)
    }

    @Test func damagedImageFromAnotherDeviceIsNotDecoded() async throws {
        core.answer("receive_file", #"{"confirmation":"confirmed"}"#)
        core.answer("unpack_clipboard_bundle", #"[{"format":"png","path":"\#(folder.write("image", Data(count: 24)).path)"}]"#)
        let model = try await connect()
        listOffers(offer(1, content: "clipboard"))
        try await until("offer") { model.transfers.offers.count == 1 }
        model.transfers.accept(uuid(1))
        try await until("item") { self.titles(model) == ["Clipboard image"] }
        #expect(model.history.detail(model.history.rows[0].id)?.preview == .nothing("This image cannot be shown."))
    }

    // Sending

    @Test func sharedContentWaitsForADevice() async throws {
        let model = try await pair()
        model.send.begin(SharedContent(text: "look", files: [shared("a.txt")]))
        let question = try #require(model.send.state)
        #expect(question.title == "a.txt" && question.hint == nil && !question.canUseCode)
        #expect(question.peers.map(\.detail) == ["macOS", "Windows · offline"])
        model.send.send(to: "pc")
        #expect(model.send.state != nil)
        model.send.send(to: "mac")
        #expect(model.send.state == nil)
        try await until("sent") { self.core.callsTo("send_file").count == 2 }
        try await until("text in the history") { self.titles(model) == ["look"] }
    }

    @Test func failedSendAsksAgainAndCancelDeletesThePrivateCopies() async throws {
        let model = try await pair()
        model.send.begin(SharedContent(files: [shared("empty", "")], folder: folder["in"]))
        model.send.send(to: "mac")
        try await until("message") { model.activity.message?.text == "empty cannot be sent. The file is empty." }
        #expect(model.send.state?.title == "empty" && folder.list("in") == ["empty"])
        model.send.cancel()
        #expect(model.send.state == nil)
        try await until("deleted") { !FileManager.default.fileExists(atPath: self.folder["in"].path) }
        #expect(core.callsTo("send_file").isEmpty)
    }

    @Test func slowPickerDoesNotDeleteTheQuestionBeforeIt() async throws {
        let model = try await pair()
        model.send.begin(SharedContent(files: [shared("a.txt")], folder: folder["in"]))
        model.send.begin(SharedContent(text: "late"))
        #expect(model.send.state?.title == "a.txt" && folder.list("in") == ["a.txt"])
        // Nothing came from the picker for this device, and the open question is about something else.
        model.send.send(SharedContent(), to: "mac")
        #expect(model.send.state?.title == "a.txt" && model.activity.message?.text == "There is nothing to send.")
        model.send.cancel()
        #expect(model.send.state?.title == "late")
        model.send.send(to: "mac")
        try await until("sent") { self.core.callsTo("send_file").count == 1 }
        #expect(model.send.state == nil)
    }

    @Test func nextQuestionWaitsForTheCode() async throws {
        core.answer("create_one_time_code", #"{"code":"123456","qr":"SENDCOPY1:c","validitySeconds":60}"#)
        let model = try await pair()
        for text in ["by code", "next"] { model.send.begin(SharedContent(text: text)) }
        model.send.sendByCode()
        #expect(model.send.state == nil)
        try await until("code") { model.meetings.share != nil }
        #expect(model.send.state == nil)
        model.meetings.cancelShare()
        try await until("next question") { model.send.state?.title == "next" }
    }

    @Test func questionExplainsWhyThereIsNoDevice() async throws {
        let model = try await open()
        model.send.begin(SharedContent(text: "a"))
        #expect(model.send.state?.hint == "Connect to a relay in Settings first." && model.send.state?.canUseCode == false)
        model.devices.connect()
        try await until("no group") { model.send.state?.hint?.hasPrefix("This device is not in a group.") == true }
        #expect(model.send.state?.canUseCode == true)
        model.send.begin(SharedContent())
        #expect(model.send.state?.title == "a" && model.activity.message?.text == "There is nothing to send.")
    }

    // Codes and transfers

    private let code = #"{"code":"123456","qr":"SENDCOPY1:x","validitySeconds":60}"#

    @Test func oneTimeCodeShowsTheTimeThatIsLeft() async throws {
        core.answer("create_one_time_code", code)
        let model = try await connect()
        try await add("hello", to: model)
        model.send.begin(try #require(model.history.entry(id("hello", model))))
        model.send.sendByCode()
        try await until("code") { model.meetings.share == ShareUi(code: "123 456", qr: "SENDCOPY1:x", title: "hello", countdown: "Expires in 60 s") }
        #expect(model.needsScreen)
        clock.advance(18.5)
        model.tick()
        #expect(model.meetings.share?.countdown == "Expires in 42 s")
        // The meeting takes its place.
        model.section = .history
        meet("enter-number", "transfer", "host", #","code":"123456","deviceName":"Laptop""#)
        try await until("meeting") { self.current(model, .transfer)?.title == "Type the number that Laptop shows" && model.meetings.share == nil }
        #expect(model.section == .transfers && current(model) == nil)
        meet("failed", "transfer", "host", #","code":"123456","reason":"cancelled","message":"Cancelled.""#)
        try await until("end") { self.current(model, .transfer) == nil && model.meetings.share == nil }
    }

    @Test func enteredCodeNeedsSixDigits() async throws {
        let model = try await connect()
        model.meetings.codeInput = "123 45"
        #expect(!model.meetings.canReceive)
        model.meetings.codeInput = "123 456"
        #expect(model.meetings.canReceive)
        core.answer("meeting", #"{"stage":"waiting","purpose":"transfer","role":"guest"}"#)
        model.meetings.receive()
        try await until("code") { model.meetings.codeInput.isEmpty && self.current(model, .transfer)?.title == "Connecting to the other device…" }
        #expect(core.callsTo("enter_code").map { $0["code"].text } == ["123456"])
        meet("done", "transfer", "guest", #","deviceId":"mac","deviceName":"Mac","platform":"macos""#)
        try await until("end") { model.activity.message?.text == "Connected to Mac. The content arrives now." && self.current(model, .transfer) == nil }
    }

    @Test func offerBecomesATransferThatCanBeDiscarded() async throws {
        let receiving = Later()
        core.answer("receive_file") { _ in try await receiving.wait() }
        let model = try await connect()
        // The name is made to look like a PDF.
        listOffers(offer(1, "invoice\\u202Efdp.app"), offer(2, content: "clipboard"), offer(3))
        try await until("offers") { model.transfers.incomingCount == 3 }
        #expect(model.transfers.offers.map(\.title) == ["invoicefdp.app", "Incoming clipboard", "a.txt"])
        #expect(model.transfers.offers.map(\.canReceiveAll) == [true, false, true] && model.transfers.offers[0].detail == "Mac · 1.5 KB")

        model.transfers.accept(uuid(1))
        try await until("running") { model.transfers.rows.first?.phase == .running }
        #expect(model.transfers.rows[0].detail == "From Mac · Starting" && model.transfers.incomingCount == 2)
        receiving.fail("io")
        try await until("stopped") { model.transfers.stopped.count == 1 }
        #expect(model.transfers.rows[0].detail == "From Mac · why")
        model.transfers.discard(model.transfers.stopped)
        #expect(model.transfers.rows.isEmpty && model.activity.message?.text == "1 transfer discarded.")
        let time = clock.now.formatted(date: .omitted, time: .shortened)
        let recent = model.transfers.recent
        #expect(recent.map(\.title) == ["invoicefdp.app"] && recent[0].detail == "From Mac · \(time) · Failed" && recent[0].note == "why")
        #expect(recent[0].isFailed && !recent[0].isSending)
        model.transfers.clearRecent()
        #expect(model.transfers.recent.isEmpty)
        model.transfers.accept(uuid(1))
        #expect(model.activity.message?.text == "This offer is no longer available.")
    }

    // Notifications

    @Test func notificationsAskOnlyWhileTheAppIsHidden() async throws {
        let model = try await connect()
        listOffers(offer(1), offer(2, content: "clipboard"))
        core.emit("text-waiting", #"{"messageId":"7","deviceId":"mac","deviceName":"Mac","text":"my secret"}"#)
        try await until("incoming") { model.transfers.incomingCount == 3 }
        #expect(model.alerts.current.isEmpty)
        model.setVisible(false)
        #expect(model.alerts.current.map(\.text) == ["Mac wants to send a.txt.", "Mac wants to send clipboard content.", "Mac wants to send text."])
        // The connection ends, but the relay still has the offers.
        let alerts = model.alerts.current
        await model.pause()
        #expect(model.transfers.offers.isEmpty && model.alerts.current == alerts && !model.needsBackgroundTime)
        model.setVisible(true)
        #expect(model.alerts.current.isEmpty)
        try await until("offers again") { model.transfers.incomingCount == 3 }
        model.transfers.answerText("7", accept: true)
        try await until("text") { self.titles(model) == ["my secret"] && model.transfers.incomingCount == 2 }
    }

    @Test func userReadsWhatThePauseInterrupted() async throws {
        let sending = Later()
        core.answer("send_file") { _ in try await sending.wait() }
        core.answer("create_one_time_code", code)
        let model = try await pair()
        model.send.begin(ClipEntry(text: "a", origin: "", now: clock.now))
        model.send.sendByCode()
        try await until("code") { model.meetings.share != nil }
        model.setVisible(false)
        #expect(model.needsBackgroundTime)
        await model.pause()
        #expect(model.alerts.current.map(\.text) == ["The one-time code ended. Keep SendCopy open until the other device has used it."])
        model.setVisible(true)
        try await until("return") { model.devices.connection.isOnline }

        model.send.begin(SharedContent(files: [shared("a.txt")]))
        model.send.send(to: "mac")
        try await until("transfer") { !self.core.callsTo("send_file").isEmpty }
        model.setVisible(false)
        sending.fail("disconnected")
        await model.pause()
        #expect(model.alerts.current.map(\.text) == ["The transfer is paused. Open SendCopy to continue."])
    }

    @Test func newsWaitsUntilTheUserReturns() async throws {
        let sending = Later()
        core.answer("send_file") { _ in try await sending.wait() }
        let model = try await pair()
        model.send.begin(SharedContent(files: [shared("a.txt")]))
        model.send.send(to: "mac")
        try await until("transfer") { model.transfers.rows.first?.phase == .running }
        #expect(model.transfers.rows[0].detail == "To Mac · Waiting for the device")
        model.setVisible(false)
        sending.give()
        try await until("news") { model.alerts.current.map(\.text) == ["Mac received a.txt."] }
        model.setVisible(true)
        #expect(model.alerts.current.isEmpty)
    }

    @Test func relayTrafficAndAFileThatWaitsForTheNetworkAreExplained() async throws {
        let sending = Later()
        core.answer("send_file") { _ in try await sending.wait() }
        core.answer("relay_usage", #"{"groupBytes":1288490189,"groupLimit":5368709120,"resetsAt":1800144000000}"#)
        let model = try await pair()
        model.settings.refreshTraffic()
        try await until("traffic") { model.settings.traffic != nil }
        let traffic = try #require(model.settings.traffic)
        #expect(traffic.group == "1.2 GB of 5 GB" && traffic.help.hasPrefix("Resets on January 17."))
        model.send.begin(SharedContent(files: [shared("a.txt")]))
        model.send.send(to: "mac")
        try await until("transfer") { !self.core.callsTo("send_file").isEmpty }
        let id = try #require(core.callsTo("send_file")[0]["transferId"].text)
        core.move([id: RunProgress(share: 0.4, waitingFor: "Both devices must be on the same network.")])
        model.tick()
        #expect(model.transfers.rows[0].detail == "To Mac · Both devices must be on the same network." && model.transfers.rows[0].percent == nil)
        core.move([id: RunProgress(share: 0.4)])
        model.tick()
        #expect(model.transfers.rows[0].detail == "To Mac · 40%" && model.transfers.rows[0].percent == 40)
        sending.give()
        try await until("sent") { model.transfers.rows.isEmpty }
    }

    @Test func valuesHaveShortTexts() {
        #expect(([1, 1023, 1024, 1536 * 1024, 1 << 30] as [Int64]).map(Texts.size) == ["1 byte", "1023 bytes", "1 KB", "1.5 MB", "1 GB"])
        #expect(([-5, 59, 3599, 86_399, 172_799, 172_800] as [TimeInterval]).map(Texts.age) == ["now", "now", "59 min", "23 hr", "1 day", "2 days"])
        let now = Date(), yesterday = now - 24 * 60 * 60
        #expect(Texts.moment(now, now: now) == now.formatted(date: .omitted, time: .shortened))
        #expect(Texts.moment(yesterday, now: now) == yesterday.formatted(date: .abbreviated, time: .shortened))
        #expect([0, 1, 30].map(Texts.keepDays) == ["No time limit", "1 day", "30 days"])
        #expect(["macos", "", "BeOS"].map(Texts.platform) == ["macOS", "Device", "BeOS"])
    }
}
