import Domain
import Foundation
import SessionTesting
import Testing
@testable import Session

/// Behaviour of the session with a core whose answers and failures the test decides.
@MainActor
final class SessionTests {
    private let server = "https://relay.example"
    private let mac = Peer(id: "mac", name: "Mac", platform: "macos", isOnline: true)
    private let folder = TemporaryFolder()
    private let files: TestFiles
    private let secrets = MemorySecrets()
    private let clock = TestClock()
    private var core = FakeCore()
    private var notices: [String] = []

    init() { files = TestFiles(folder["Documents"]) }

    private func open(isVisible: Bool = true) async throws -> RelaySession {
        let session = try await RelaySession.open(folder: folder["data"], deviceName: "iPhone", secrets: secrets, files: files, core: core, clock: clock) { Data(count: 32) }
        session.onNotice { [weak self] in self?.notices.append($0) }
        if isVisible { session.setAppVisible(true) }
        return session
    }

    private func connect() async throws -> RelaySession {
        let session = try await open()
        try await session.connect(server)
        return session
    }

    /// Lets wrong work happen, if there is any.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(40)) }

    private func file(_ name: String, _ text: String = "abc") -> Outgoing { .file(SharedFile(url: folder.write(name, Data(text.utf8)), name: name, isImage: false)) }
    private func uuid(_ id: Int) -> String { "00000000-0000-0000-0000-00000000000\(id)" }
    private func offer(_ id: Int, _ name: String = "a.txt", sender: String = "mac", content: String = "file", needsApproval: Bool = true) -> String {
        #"{"transferId":"\#(uuid(id))","fileName":"\#(name)","fileSize":3,"senderDeviceId":"\#(sender)","senderDeviceName":"Mac","content":"\#(content)","needsApproval":\#(needsApproval)}"#
    }

    private let macInGroup = FakeCore.group(FakeCore.device("mac", "Mac", "macos"))

    /// The phone is in a group with a Mac.
    private func connectToGroup() async throws -> RelaySession {
        core.show(group: macInGroup)
        return try await connect()
    }

    /// Lets a receive command save the file, as the core does.
    private func receiveFiles(_ confirmation: String = "confirmed") {
        core.answer("receive_file") {
            try Data("abc".utf8).write(to: URL(fileURLWithPath: $0["destination"].text!))
            return .object(["confirmation": .string(confirmation)])
        }
    }

    private func listOffers(_ offers: String...) {
        core.answer("pending_offers", "[\(offers.joined(separator: ","))]")
        core.emit("offers-changed")
    }

    private func receive(_ session: RelaySession, _ offer: String, all: Bool = false) async throws {
        listOffers(offer)
        try await until("offer") { session.transfers.offers.count == 1 }
        try await session.transfers.accept(session.transfers.offers[0], all: all)
    }

    private var workFolders: [String] { folder.list("data/staging") }
    private func titles(_ session: RelaySession) -> [String] { session.history.current.entries.map(\.title) }

    // Connection and group

    @Test func shortcutsSendOnlyTheCodeToChosenComputers() async throws {
        core.show(group: FakeCore.group(
            FakeCore.device("mac", "Mac", "macos"), FakeCore.device("pc", "PC", "windows"),
            FakeCore.device("other", "Other", "macos"), FakeCore.device("phone", "Phone", "ios")
        ))
        let session = try await connect()
        let body = "Doğrulama kodunuz: 571946. Kimseyle paylaşmayın."
        await #expect(throws: SessionError.self) { try await session.sendVerificationCode(in: body) }
        #expect(core.callsTo("find_code").isEmpty)
        try await session.changeSettings { $0.codeReceivers = ["mac", "pc", "phone"] }
        try await session.sendVerificationCode(in: "Unrelated message")
        #expect(core.callsTo("send_code").isEmpty)
        core.answer("find_code", #"{"code":"571946"}"#)
        core.answer("send_code", #"{"state":"received"}"#)
        try await session.sendVerificationCode(in: body)
        let sent = core.callsTo("send_code")
        #expect(sent.compactMap { $0["deviceId"].text }.sorted() == ["mac", "pc"])
        #expect(sent.allSatisfy { $0["code"].text == "571946" && !$0.encoded.contains(body) })
        #expect(core.callsTo("send_text").isEmpty && core.callsTo("send_text_to_group").isEmpty && titles(session).isEmpty)
        #expect(!session.need.work.contains(.verificationCode))
        core.answer("send_code", #"{"state":"unconfirmed"}"#)
        await #expect(throws: SessionError.self) { try await session.sendVerificationCode(in: body) }
        core.show(group: FakeCore.group(FakeCore.device("other", "Other", "macos")))
        core.emit("devices-changed")
        try await until("removed computers no longer selected") { session.settings.codeReceivers.isEmpty }
        await session.close()
    }

    @Test func shortcutsCanWakeAHiddenSessionButRespectDisconnect() async throws {
        let first = try await connectToGroup()
        try await first.changeSettings { $0.codeReceivers = ["mac"] }
        await first.close()
        core = FakeCore()
        core.show(group: macInGroup)
        core.answer("find_code", #"{"code":"482913"}"#)
        core.answer("send_code", #"{"state":"received"}"#)
        let session = try await open(isVisible: false)
        await session.pause()
        try await session.sendVerificationCode(in: "Your verification code is 482913.")
        #expect(core.connections == 1 && core.callsTo("send_code").count == 1)
        #expect(!session.need.isConnectionNeeded)
        try await session.disconnect()
        await #expect(throws: SessionError.self) { try await session.sendVerificationCode(in: "Your verification code is 482913.") }
        #expect(core.connections == 1 && core.callsTo("send_code").count == 1)
        await session.close()
    }

    @Test func shortcutWakeDoesNotResumeAnOldTransfer() async throws {
        let session = try await connectToGroup()
        try await session.changeSettings { $0.codeReceivers = ["mac"] }
        core.fail("send_file", "disconnected")
        try await session.transfers.send([file("old.txt")], to: mac)
        try await until("file interrupted") { self.core.callsTo("send_file").count == 1 && session.transfers.running.isEmpty }
        session.setAppVisible(false)
        await session.pause()
        clock.advance(3600)
        core.answer("send_file")
        core.answer("find_code", #"{"code":"571946"}"#)
        core.answer("send_code", #"{"state":"received"}"#)
        try await session.sendVerificationCode(in: "Doğrulama kodunuz: 571946.")
        #expect(session.transfers.jobs.first?.problem != nil)
        #expect(core.callsTo("send_file").count == 1)
        #expect(core.callsTo("send_code").count == 1)
        await session.close()
    }

    @Test func eachComputerReceivesCodesInOrderWithoutWaitingForTheOther() async throws {
        core.show(group: FakeCore.group(FakeCore.device("mac", "Mac", "macos"), FakeCore.device("pc", "PC", "windows")))
        let session = try await connect()
        try await session.changeSettings { $0.codeReceivers = ["mac", "pc"] }
        let firstMac = Later()
        let received = JSON.object(["state": "received"])
        core.answer("find_code") { .object(["code": $0["text"]]) }
        core.answer("send_code") { request in
            if request["deviceId"].text == "mac", request["code"].text == "111111" { return try await firstMac.wait() }
            return received
        }
        func sent(_ id: String) -> [String] {
            core.callsTo("send_code").filter { $0["deviceId"].text == id }.compactMap { $0["code"].text }
        }
        let first = Task { try await session.sendVerificationCode(in: "111111") }
        defer { firstMac.give(received) }
        try await until("first Mac code") { sent("mac") == ["111111"] }
        let second = Task { try await session.sendVerificationCode(in: "222222") }
        try await until("the PC gets both") { sent("pc") == ["111111", "222222"] }
        #expect(sent("mac") == ["111111"])
        firstMac.give(received)
        try await first.value
        try await second.value
        #expect(sent("mac") == ["111111", "222222"])
        #expect(!session.need.work.contains(.verificationCode))
        await session.close()
    }

    @Test func aWaitingCodeRespectsRevocation() async throws {
        let session = try await connectToGroup()
        try await session.changeSettings { $0.codeReceivers = ["mac"] }
        let firstMac = Later()
        core.answer("find_code", #"{"code":"123456"}"#)
        core.answer("send_code") { _ in try await firstMac.wait() }
        let first = Task { try await session.sendVerificationCode(in: "First") }
        defer { firstMac.give() }
        try await until("first send") { self.core.callsTo("send_code").count == 1 }
        let second = Task { try await session.sendVerificationCode(in: "Second") }
        try await until("second code") { self.core.callsTo("find_code").count == 2 }
        try await session.changeSettings { $0.codeReceivers.removeAll() }
        try await session.changeSettings { $0.codeReceivers = ["mac"] }
        firstMac.give(.object(["state": "received"]))
        try await first.value
        await #expect(throws: SessionError.self) { try await second.value }
        #expect(core.callsTo("send_code").count == 1)
        await session.close()
    }

    @Test func codeDeliveryReportsEachComputerAndNeverIncludesTheCode() async throws {
        core.show(group: FakeCore.group(
            FakeCore.device("mac", "Mac", "macos"), FakeCore.device("pc", "PC", "windows"),
            FakeCore.device("home", "Home", "windows", false), FakeCore.device("work", "Work", "macos")
        ))
        let session = try await connect()
        try await session.changeSettings { $0.codeReceivers = ["mac", "pc", "home", "work"] }
        core.answer("send_code") { request in
            if request["deviceId"].text == "work" { throw FakeCore.failure("transport") }
            return .object(["state": request["deviceId"].text == "mac" ? "received" : "unconfirmed"])
        }
        let report = try await session.sendTestCode()
        #expect(report.map(\.name) == ["Home", "Mac", "PC", "Work"])
        #expect(report.map(\.status) == [.offline, .received, .unconfirmed, .failed])
        #expect(core.callsTo("send_code").count == 3 && core.callsTo("send_code").allSatisfy { $0["source"].text == "Test code" })
        core.answer("find_code", #"{"code":"571946"}"#)
        await #expect { try await session.sendVerificationCode(in: "Doğrulama kodunuz: 571946.") } throws: {
            let report = $0.localizedDescription
            return report.contains("Mac — Received") && report.contains("PC — No confirmation") &&
                report.contains("Home — Offline") && report.contains("Work — Could not send") && !report.contains("571946")
        }
        await session.close()
    }

    @Test func coreGetsTheSameKeyAndItsOwnFolder() async throws {
        var session = try await connect()
        #expect(core.servers == [server] && core.folders.map(\.path) == [folder["data/core"].path] && core.resets == [false])
        #expect(secrets.values["device-seed"]?.count == 32)
        await session.close()
        core = FakeCore()
        core.show(group: macInGroup)
        session = try await open()
        try await until("automatic connection") { session.state == .online }
        #expect(session.group?.words == "river-stone-cloud-lamp" && session.peers == [mac] && core.connections == 1)
        #expect(secrets.values.keys.sorted() == ["device-seed", "vault-key"])
    }

    /// A command that waits for the relay must not hold up the others.
    @Test func quickCommandsDoNotWaitForTheRelay() async throws {
        core.answer("show_group_code", #"{"qr":"SENDCOPY1:a","code":"a-b-c-d","validitySeconds":120}"#)
        let session = try await connectToGroup()
        try session.meetings.showGroup()
        try await until("code") { session.meetings.groupCode != nil }
        session.meetings.hideGroup()
        try await session.meetings.cancel()
        try await session.changeSettings { $0.sharesCopies = true }
        try await session.remember(SharedContent(text: "hello"))
        try await until("text") { self.core.lanes["send_text_to_group"] != nil && self.core.lanes["hide_code"] != nil }
        for op in ["devices", "meeting", "join_requests", "show_group_code", "hide_code", "cancel_meeting", "disconnect"] { #expect(core.lanes[op] == [.local], "\(op)") }
        #expect(core.lanes["send_text_to_group"] == [.own] && core.lanes["next_event"]?.contains(.events) == true && core.lanes["pending_offers"] == [.command])
    }

    @Test func devicesAreReadAgainWithEachChangeAndAfterAnOutage() async throws {
        let session = try await connect()
        #expect(session.group == nil && session.peers.isEmpty)
        core.show(group: macInGroup)
        try await until("group") { session.peers == [self.mac] }
        core.show(group: FakeCore.group(FakeCore.device("mac", "Mac", "macos", false), isStopped: true, warning: "{}"))
        try await until("conflict") { session.group?.conflict == .unclear && session.group?.isStopped == true && !session.peers[0].isOnline }
        core.show(group: FakeCore.group(warning: #"{"deviceId":"mac","deviceName":"Mac"}"#))
        try await until("name of the device") { session.group?.conflict == .with(name: "Mac") }

        core.emit("core-offline")
        try await until("offline") { session.state == .reconnecting }
        // No event tells what changed meanwhile.
        core.answer("devices", #"{"group":\#(macInGroup)}"#)
        core.answer("join_requests", #"[{"meetingId":"m"}]"#)
        core.answer("relay_usage", #"{"groupBytes":1,"groupLimit":2,"resetsAt":1800144000000}"#)
        listOffers(offer(1))
        core.emit("core-resync", #"{"cause":"reconnected"}"#)
        try await until("everything") {
            session.state == .online && session.peers == [self.mac] && session.meetings.requests.count == 1 && session.transfers.offers.count == 1 && session.traffic.usage != nil
        }
    }

    @Test func removedDeviceForgetsItsGroup() async throws {
        let session = try await connectToGroup()
        try session.meetings.showGroup()
        core.show()
        core.emit("removed-from-group", #"{"by":"Mac"}"#)
        try await until("notice") { self.notices.contains("Mac removed this device from the group.") }
        #expect(session.group == nil && !session.meetings.isShowingGroup)
        core.emit("removed-from-group")
        try await until("notice without a name") { self.notices.contains("This device is no longer in the group.") }
    }

    @Test func groupIsMadeLeftAndForgotten() async throws {
        let session = try await connect()
        await #expect(throws: SessionError("This device is not in a group.")) { try await session.leaveGroup() }
        core.answer("create_group") { [core] _ in
            core.show(group: FakeCore.group())
            return .null
        }
        try await session.createGroup()
        #expect(session.group?.words == "river-stone-cloud-lamp" && session.peers.isEmpty)
        await #expect(throws: SessionError("Leave the current group first.")) { try await session.createGroup() }
        core.fail("leave_group", "timeout")
        await #expect(throws: CoreFailure.self) { try await session.leaveGroup() }
        #expect(session.group != nil)
        core.answer("forget_group") { [core] _ in
            core.show()
            return .null
        }
        try await session.forgetGroup()
        #expect(session.group == nil)
    }

    @Test func newDeviceIsShownUntilTheUserHasSeenIt() async throws {
        core.show(group: FakeCore.group())
        let session = try await connect()
        // The core can announce a device before the list has it.
        core.emit("member-added", #"{"deviceId":"mac","deviceName":"Mac","addedBy":null}"#)
        core.emit("member-added", #"{"deviceId":"pc","deviceName":null,"addedBy":"Mac"}"#)
        try await settle()
        #expect(session.newcomers.isEmpty)
        core.show(group: FakeCore.group(FakeCore.device("mac", "Mac", "macos"), FakeCore.device("pc", "PC", "windows")))
        try await until("new devices") { session.newcomers == [Newcomer(id: "mac", name: "Mac", addedBy: nil), Newcomer(id: "pc", name: "A new device", addedBy: "Mac")] }
        session.dismiss(session.newcomers[1])
        core.answer("undo_join") { [core] _ in
            core.show(group: FakeCore.group())
            return .null
        }
        try await session.undoJoin(session.newcomers[0])
        #expect(core.callsTo("undo_join").map { $0["deviceId"].text } == ["mac"] && session.newcomers.isEmpty && session.peers.isEmpty)
    }

    @Test func damagedKeysWaitForTheUser() async throws {
        core.fail("connect", "rejected", "state_damaged")
        let session = try await open()
        try await session.history.keep(ClipEntry(text: "old", origin: "", now: clock.now))
        await #expect(throws: CoreFailure.self) { try await session.connect(self.server) }
        #expect(session.isStateDamaged && session.relay == server && session.state == .disconnected)
        // Another attempt would end in the same way.
        clock.advance(60)
        session.tick()
        try await settle()
        #expect(core.connections == 1)
        core.answer("connect")
        try await session.startAgain()
        #expect(session.state == .online && !session.isStateDamaged && core.resets == [false, true] && titles(session) == ["old"])
        try await session.connect(server)
        #expect(core.resets == [false, true, false])
    }

    @Test func userCanKeepDamagedKeys() async throws {
        core.fail("connect", "rejected", "state_damaged")
        var session = try await open()
        await #expect(throws: CoreFailure.self) { try await session.connect(self.server) }
        try await session.disconnect()
        #expect(!session.isStateDamaged && session.relay == nil)
        clock.advance(60)
        session.tick()
        try await settle()
        #expect(core.connections == 1)
        await session.close()

        // An automatic attempt asks, and it does not also report a problem.
        core = FakeCore()
        session = try await open()
        try await session.connect(server)
        await session.close()
        core = FakeCore()
        core.fail("connect", "rejected", "state_damaged")
        session = try await open()
        try await until("question") { session.isStateDamaged }
        try await settle()
        #expect(core.connections == 1 && notices.isEmpty)
    }

    @Test func failedConnectionIsTriedAgain() async throws {
        core.fail("connect", "timeout")
        let session = try await open()
        await #expect(throws: CoreFailure.self) { try await session.connect(self.server) }
        #expect(session.state == .disconnected)
        session.tick()
        try await settle()
        #expect(core.connections == 1)
        for attempt in 2...4 {
            clock.advance(10)
            session.tick()
            try await until("attempt \(attempt)") { self.core.connections == attempt && session.state == .disconnected }
            try await settle()
        }
        #expect(notices.count == 1)
        core.answer("connect")
        core.show(group: macInGroup)
        clock.advance(10)
        session.tick()
        try await until("connected with group") { session.state == .online && session.peers == [self.mac] }
    }

    @Test func disconnectingStopsAutomaticConnections() async throws {
        let session = try await connect()
        try await session.disconnect()
        clock.advance(60)
        session.tick()
        try await open().tick()
        try await settle()
        #expect(core.connections == 1 && session.state == .disconnected)
        await #expect(throws: SessionError.self) { try await session.transfers.send([self.file("a.txt")], to: self.mac) }
        #expect(workFolders.isEmpty)
    }

    @Test func actionFinishesWhenItsScreenGoesAway() async throws {
        let answer = Later()
        core.answer("create_group") { [core] _ in
            _ = try await answer.wait()
            core.show(group: FakeCore.group())
            return .null
        }
        let session = try await connect()
        let screen = Task { try await session.createGroup() }
        try await until("request") { !self.core.callsTo("create_group").isEmpty }
        screen.cancel()
        answer.give()
        try await until("group") { session.group != nil }
    }

    @Test func settingsSurviveWhenTheAppClosesAtOnce() async throws {
        await (try await connect()).close()
        let settings = try await open(isVisible: false).settings
        #expect(settings.server == server && settings.autoConnect && settings.deviceName == "iPhone")
    }

    @Test func newNameReachesTheCoreAndTheNextConnection() async throws {
        let session = try await connect()
        try await session.rename("  ")
        #expect(session.settings.deviceName == "iPhone" && core.callsTo("rename").isEmpty)
        try await session.rename(" Old iPhone ")
        #expect(core.callsTo("rename").map { [$0["deviceName"].text, $0["platform"].text] } == [["Old iPhone", "ios"]])
        try await session.disconnect()
        try await session.connect(server)
        #expect(core.names == ["iPhone", "Old iPhone"])
        // The core keeps the name also without a connection.
        core.fail("rename", "disconnected")
        try await session.rename("Newest iPhone")
        #expect(session.settings.deviceName == "Newest iPhone")
        core.fail("rename", "invalid_input")
        await #expect(throws: CoreFailure.self) { try await session.rename("Bad") }
    }

    @Test func nameThatChangesDuringTheAttemptFollows() async throws {
        let attempt = Later()
        core.answer("connect") { _ in try await attempt.wait() }
        let session = try await open()
        let connecting = Task { try await session.connect(server) }
        try await until("attempt") { self.core.connections == 1 }
        try await session.rename("Old iPhone")
        #expect(core.callsTo("rename").isEmpty)
        attempt.give()
        try await connecting.value
        try await until("name") { self.core.callsTo("rename").map { $0["deviceName"].text } == ["Old iPhone"] }
    }

    @Test func longNameFitsTheLimitOfTheCore() async throws {
        let session = try await open()
        try await session.rename(String(repeating: "👨‍👩‍👧‍👦", count: 60))
        #expect(session.settings.deviceName == String(repeating: "👨‍👩‍👧‍👦", count: 10))
    }

    @Test func disconnectingEndsAnAutomaticAttempt() async throws {
        let attempt = Later()
        core.answer("connect") { _ in try await attempt.wait() }
        let session = try await open()
        let connecting = Task { try await session.connect(server) }
        try await until("attempt") { session.state == .connecting }
        try await session.disconnect()
        #expect(session.state == .disconnected && session.relay == nil)
        let before = core.callsTo("disconnect").count
        attempt.give()
        await #expect(throws: SessionError.self) { try await connecting.value }
        // The core is connected now, so it must be told again.
        #expect(core.callsTo("disconnect").count == before + 1 && core.callsTo("devices").isEmpty && session.state == .disconnected)
    }

    // Meetings

    private func meet(_ stage: String, _ purpose: String = "join", _ role: String = "guest", _ more: String = "") {
        let data = #"{"stage":"\#(stage)","purpose":"\#(purpose)","role":"\#(role)"\#(more)}"#
        core.answer("meeting", ["done", "failed"].contains(stage) ? "null" : data)
        core.emit("meeting", data)
    }

    private func stage(_ session: RelaySession) -> Meeting.Stage? { session.meetings.current?.stage }

    @Test func phoneJoinsWithTheNumberOfTheMeeting() async throws {
        let session = try await connect(), meetings = session.meetings
        core.answer("meeting", #"{"stage":"waiting","purpose":"join","role":"guest"}"#)
        try await meetings.enter("one-two-three-four")
        #expect(core.callsTo("enter_code").map { $0["code"].text } == ["one-two-three-four"])
        // Without the event, the phone reads what happens.
        #expect(meetings.current == Meeting(purpose: .join, role: .guest, stage: .waiting))
        meet("show-number", "join", "guest", #","number":"012345""#)
        try await until("number") { self.stage(session) == .showNumber("012345") }
        meet("confirm")
        try await until("question") { self.stage(session) == .confirm }
        try await meetings.confirmNumber()
        meet("finishing")
        try await until("patience") { self.stage(session) == .finishing(afterNumber: false) }
        core.show(group: macInGroup)
        meet("done", "join", "guest", #","deviceId":"mac","deviceName":"Mac","platform":"macos""#)
        try await until("group") { meetings.current == nil && session.peers == [self.mac] && self.notices == ["This device is now in a group with Mac."] }
        #expect(core.callsTo("confirm_number").count == 1)
    }

    @Test func memberOpensARequestAndTypesTheNumber() async throws {
        let session = try await connectToGroup(), meetings = session.meetings
        core.answer("join_requests", #"[{"meetingId":"m1","expiresAt":1},{"meetingId":"m2","expiresAt":1}]"#)
        core.emit("requests-changed")
        try await until("requests") { meetings.requests.map(\.id) == ["m1", "m2"] }
        core.answer("join_requests", #"[{"meetingId":"m2","expiresAt":1}]"#)
        try await meetings.decline(meetings.requests[0])
        // No event follows the own answer.
        try await until("one request") { meetings.requests.map(\.id) == ["m2"] }
        core.answer("join_requests", "[]")
        try await meetings.open(meetings.requests[0])
        #expect(core.callsTo("decline_request").map { $0["meetingId"].text } == ["m1"] && core.callsTo("open_request").map { $0["meetingId"].text } == ["m2"])
        meet("waiting", "join", "host")
        meet("enter-number", "join", "host", #","deviceName":"PC","platform":"windows""#)
        try await until("question") { self.stage(session) == .enterNumber(deviceName: "PC") }
        try await meetings.enterNumber("012345")
        meet("finishing", "join", "host")
        // Only the number leads to the hint that the other device has to confirm it.
        try await until("right number") { self.stage(session) == .finishing(afterNumber: true) }
        clock.advance(3)
        session.tick()
        try await settle()
        #expect(stage(session) == .finishing(afterNumber: true) && core.callsTo("enter_number").map { $0["number"].text } == ["012345"])
        meet("done", "join", "host", #","deviceId":"pc","deviceName":"PC","platform":"windows""#)
        try await until("end") { meetings.current == nil }
        #expect(notices.isEmpty)
    }

    @Test func failureIsReportedButNotACancellation() async throws {
        let session = try await connect(), meetings = session.meetings
        meet("waiting")
        try await until("meeting") { meetings.current != nil }
        try await meetings.cancel()
        meet("failed", "join", "guest", #","reason":"cancelled","message":"Cancelled.""#)
        try await until("end") { meetings.current == nil }
        #expect(notices.isEmpty)
        meet("waiting")
        meet("failed", "join", "guest", #","reason":"declined","message":"The other device declined.""#)
        try await until("reason") { self.notices == ["The other device declined."] && meetings.current == nil }
    }

    @Test func lostEndOfAMeetingIsFound() async throws {
        let session = try await connect(), meetings = session.meetings
        meet("waiting")
        try await until("meeting") { meetings.current != nil }
        core.answer("meeting")
        for isOver in [false, true] {
            clock.advance(3)
            session.tick()
            try await settle()
            // The first time, the event can still be on its way.
            #expect((meetings.current == nil) == isOver)
        }
    }

    @Test func hiddenPhoneMeetsAsLongAsIosAllows() async throws {
        let session = try await connect()
        meet("waiting")
        try await until("meeting") { session.meetings.current != nil }
        session.setAppVisible(false)
        clock.advance(20)
        session.tick()
        try await settle()
        #expect(session.need.work == [.meeting] && session.state == .online)
        await session.pause()
        #expect(session.state == .disconnected && session.meetings.current == nil && !session.need.isConnectionNeeded)
        core.answer("meeting")
        session.setAppVisible(true)
        try await until("connection") { session.state == .online }
        try await settle()
        #expect(session.meetings.current == nil && core.connections == 2 && core.callsTo("enter_code").isEmpty)
    }

    /// A code of the core with a new QR text each time.
    private func showCodes() {
        let number = Locked(0)
        core.answer("show_group_code") { _ in
            number.value += 1
            return .object(["qr": .string("SENDCOPY1:\(number.value)"), "code": "river-stone-cloud-lamp", "validitySeconds": 120])
        }
    }

    @Test func openWindowAlwaysHasAFreshCode() async throws {
        showCodes()
        let session = try await connectToGroup(), meetings = session.meetings
        func has(_ number: Int) async throws { try await until("code \(number)") { meetings.groupCode?.qr == "SENDCOPY1:\(number)" } }
        try meetings.showGroup()
        try await has(1)
        #expect(meetings.groupCode == GroupCode(qr: "SENDCOPY1:1", words: "river-stone-cloud-lamp", expires: clock.now + 120))
        clock.advance(119)
        session.tick()
        try await settle()
        #expect(meetings.groupCode?.qr == "SENDCOPY1:1")
        clock.advance(1)
        session.tick()
        try await has(2)
        // It works for one device, also when nothing came of it.
        meet("finishing", "join", "host")
        try await until("meeting") { self.stage(session) == .finishing(afterNumber: false) }
        meet("failed", "join", "host", #","reason":"offline","message":"The other device lost its connection.""#)
        try await has(3)
        // The words change when a device is removed.
        core.show(group: FakeCore.group(words: "a-b-c-d"))
        try await has(4)
        core.show(group: macInGroup)
        try await until("old words") { session.group?.words == "river-stone-cloud-lamp" }

        // iOS pauses the app, and the window is still open when the user returns.
        session.setAppVisible(false)
        await session.pause()
        #expect(meetings.isShowingGroup && meetings.groupCode == nil)
        session.setAppVisible(true)
        try await until("return") { session.state == .online && meetings.groupCode != nil }

        meet("finishing", "join", "host")
        meet("done", "join", "host", #","deviceId":"pc","deviceName":"PC","platform":"windows""#)
        try await until("closed") { !meetings.isShowingGroup && meetings.groupCode == nil }
        try await until("hidden") { !self.core.callsTo("hide_code").isEmpty }
    }

    @Test func lateCodeDoesNotStayAfterTheWindowIsClosed() async throws {
        let answer = Later()
        core.answer("show_group_code") { _ in try await answer.wait() }
        let session = try await connectToGroup(), meetings = session.meetings
        try meetings.showGroup()
        try await until("request") { self.core.callsTo("show_group_code").count == 1 }
        meetings.hideGroup()
        try await until("first") { self.core.callsTo("hide_code").count == 1 }
        answer.give(.object(["qr": "SENDCOPY1:1", "code": "river-stone-cloud-lamp", "validitySeconds": 120]))
        try await until("hidden again") { self.core.callsTo("hide_code").count == 2 }
        #expect(meetings.groupCode == nil && !meetings.isShowingGroup)
    }

    @Test func windowClosesWhenTheGroupStandsStill() async throws {
        showCodes()
        let session = try await connectToGroup(), meetings = session.meetings
        for problem in [FakeCore.group(isStopped: true), FakeCore.group(warning: "{}")] {
            core.show(group: macInGroup)
            try await until("group") { session.group?.isUsable == true }
            try meetings.showGroup()
            try await until("code") { meetings.groupCode != nil }
            core.show(group: problem)
            try await until("closed") { !meetings.isShowingGroup && meetings.groupCode == nil }
        }
    }

    @Test func windowClosesWhenThereIsNoCode() async throws {
        core.fail("show_group_code", "rejected", "group_stopped")
        let session = try await connectToGroup()
        try session.meetings.showGroup()
        try await until("closed") { !session.meetings.isShowingGroup && self.notices == ["why"] }
    }

    // Known devices and the clipboard

    @Test func coreDecidesWhichFilesArriveWithoutAQuestion() async throws {
        receiveFiles()
        let session = try await connect()
        listOffers(offer(1, needsApproval: false), offer(2, "b.txt"))
        try await until("file without a question") { self.titles(session) == ["a.txt"] }
        #expect(session.transfers.offers.map(\.fileName) == ["b.txt"])
    }

    @Test func knownDeviceIsSavedChangedAndUsed() async throws {
        core.show(contacts: [FakeCore.device("pc", "PC", "windows")])
        let session = try await connect(), known = session.known
        #expect(known.contacts == [Contact(id: "pc", name: "PC", platform: "windows")])
        core.answer("save_device") { [core] _ in
            core.show(saved: [FakeCore.device("pc", "PC", "windows", true, #","rule":"ask","tag":"Work""#)])
            return .null
        }
        try await known.save(known.contacts[0])
        #expect(core.callsTo("save_device").map { [$0["deviceId"].text, $0["rule"].text] } == [["pc", "ask"]])
        let pc = try #require(known.devices.first)
        #expect(pc == KnownDevice(id: "pc", name: "PC", platform: "windows", isOnline: true, rule: .ask, tag: "Work") && known.contacts.isEmpty)

        try await known.setRule(.deny, of: pc)
        try await known.setTag(" Family ", of: pc)
        #expect(core.callsTo("update_device").map { [$0["deviceId"].text, $0["rule"].text, $0["tag"].text] } == [["pc", "deny", nil], ["pc", nil, "Family"]])
        try await session.transfers.send([file("a.txt")], to: pc.peer)
        try await until("sent") { !self.core.callsTo("send_file").isEmpty }
        #expect(core.callsTo("send_file").map { [$0["deviceId"].text, $0["name"].text, $0["content"].text] } == [["pc", "a.txt", "file"]])

        // The core may have changed the list although the command failed.
        core.answer("forget_device") { [core] _ in
            core.show()
            throw FakeCore.failure("timeout")
        }
        await #expect(throws: CoreFailure.self) { try await known.forget(pc) }
        #expect(known.devices.isEmpty && core.callsTo("forget_device").map { $0["deviceId"].text } == ["pc"])
    }

    @Test func newCodeBringsBackADismissedSuggestion() async throws {
        let session = try await connect()
        try await session.changeSettings { $0.dismissedContacts = ["pc", "mac"] }
        meet("done", "transfer", "guest", #","deviceId":"pc","deviceName":"PC","platform":"windows""#)
        try await until("suggestion") { session.settings.dismissedContacts == ["mac"] }
        #expect(notices == ["Connected to PC. The content arrives now."])
    }

    @Test func copiedTextReachesTheGroupOnlyWhenTheUserWantsThat() async throws {
        let session = try await connectToGroup()
        try await session.remember(SharedContent(text: "off"))
        try await session.changeSettings { $0.sharesCopies = true }
        try await session.remember(SharedContent(text: "secret", isSensitive: true))
        try await session.remember(SharedContent(text: "hello"))
        try await session.remember(SharedContent(text: "hello"))
        core.emit("text", #"{"messageId":"1","deviceId":"mac","deviceName":"Mac","text":"from Mac"}"#)
        try await until("received") { self.titles(session).contains("from Mac") }
        // The text of the group does not go back to it.
        try await session.remember(SharedContent(text: "from Mac"))
        try await settle()
        #expect(core.callsTo("send_text_to_group").map { $0["text"].text } == ["hello"])
        #expect(notices.contains("Copied text sent to your group."))
    }

    @Test func userHearsWhenACopiedTextMayNotHaveArrived() async throws {
        core.show(group: FakeCore.group(FakeCore.device("mac", "Mac", "macos"), FakeCore.device("pc", "PC", "windows"), FakeCore.device("tab", "Tablet", "android", false)))
        let session = try await connect()
        try await session.changeSettings { $0.sharesCopies = true }
        // A device that is offline is no problem.
        core.answer("send_text_to_group", #"[{"deviceId":"mac","state":"received"},{"deviceId":"tab","state":"offline"}]"#)
        try await session.remember(SharedContent(text: "one"))
        try await until("sent") { self.notices == ["Copied text sent to your group."] }
        core.answer("send_text_to_group", #"[{"deviceId":"mac","state":"received"},{"deviceId":"pc","state":"unconfirmed"},{"deviceId":"tab","state":"offline"}]"#)
        try await session.remember(SharedContent(text: "two"))
        try await until("doubt") { self.notices.last == "PC may not have received the text." }
        // Nobody was there, so the same text can be copied again.
        core.answer("send_text_to_group", #"[{"deviceId":"mac","state":"offline"}]"#)
        for count in 3...4 {
            try await session.remember(SharedContent(text: "three"))
            try await until("attempt") { self.core.callsTo("send_text_to_group").count == count }
            try await settle()
        }
        #expect(notices.count == 2)
    }

    @Test func copiedTextWaitsAMomentForTheConnection() async throws {
        let session = try await open()
        try await session.changeSettings { $0.sharesCopies = true }
        try await session.remember(SharedContent(text: "hello"))
        core.show(group: FakeCore.group(FakeCore.device("mac", "Mac", "macos"), isStopped: true))
        try await session.connect(server)
        try await settle()
        // The core has not read the group yet.
        #expect(core.callsTo("send_text_to_group").isEmpty)
        core.show(group: macInGroup)
        try await until("sent") { self.core.callsTo("send_text_to_group").count == 1 }

        core.show(group: FakeCore.group())
        try await until("alone") { session.peers.isEmpty }
        try await session.remember(SharedContent(text: "too old"))
        clock.advance(60)
        core.show(group: macInGroup)
        try await until("back") { session.peers.count == 1 }
        try await settle()
        #expect(core.callsTo("send_text_to_group").count == 1)
        // It never arrived, so the user can copy it again. The same holds after a failure.
        core.fail("send_text_to_group", "timeout")
        try await session.remember(SharedContent(text: "too old"))
        try await until("failure") { self.notices.contains("why") }
        core.answer("send_text_to_group", #"[{"deviceId":"mac","state":"received"}]"#)
        try await session.remember(SharedContent(text: "too old"))
        try await until("sent again") { self.core.callsTo("send_text_to_group").count == 3 }
    }

    @Test func copiedTextIsNotForTheNextGroup() async throws {
        core.show(group: FakeCore.group())
        let session = try await connect()
        try await session.changeSettings { $0.sharesCopies = true }
        try await until("group") { session.group != nil }
        try await session.remember(SharedContent(text: "for the first group"))
        core.show()
        try await until("no group") { session.group == nil }
        core.show(group: macInGroup)
        try await until("another group") { session.peers.count == 1 }
        try await settle()
        #expect(core.callsTo("send_text_to_group").isEmpty)
    }

    @Test func receivedTextIsCopiedUnlessTheUserTurnedThatOff() async throws {
        let session = try await connect()
        var copied: [String] = []
        session.onCopy { copied.append($0.title) }
        core.emit("text", #"{"messageId":"1","deviceName":"Mac","text":"one"}"#)
        try await until("copied") { copied == ["one"] }
        #expect(notices.last == "Received text from Mac. It is ready to paste.")
        try await session.changeSettings { $0.copiesReceived = false }
        core.emit("text", #"{"messageId":"2","deviceName":"Mac","text":"two"}"#)
        try await until("received") { self.notices.last == "Received text from Mac. Select it to copy." }
        #expect(copied == ["one"] && titles(session) == ["two", "one"])
    }

    @Test func settingsShowWhatIsOnTheDisk() async throws {
        let session = try await open()
        let blocked = folder["data/settings.enc.tmp"]
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        session.history.add(ClipEntry(text: "old", origin: "", now: clock.now - 3 * 24 * 3600))
        await #expect(throws: (any Error).self) { try await session.changeSettings { $0.keepDays = 1 } }
        // Nothing is deleted under a rule that is not saved.
        #expect(session.settings.keepDays == 30 && titles(session) == ["old"])
        try FileManager.default.removeItem(at: blocked)
        try await session.changeSettings { $0.keepDays = 1 }
        #expect(session.settings.keepDays == 1 && titles(session).isEmpty)
    }

    @Test func settingsOfAnOlderVersionStillLoad() async throws {
        struct Old: Codable { var server = "https://relay.example", autoConnect = false, keepDays = 7, deviceName = "Old iPhone" }
        try Vault.open(folder["data"], secrets).save("settings", value: Old())
        let settings = try await open(isVisible: false).settings
        var expected = SessionSettings(deviceName: "Old iPhone")
        expected.server = "https://relay.example"
        expected.keepDays = 7
        #expect(settings == expected && settings.copiesReceived && !settings.sharesCopies && settings.appearance == .system)
    }

    // Text in pictures

    private func picture(_ number: UInt8) -> ClipEntry { ClipEntry(created: clock.now, origin: "Mac", parts: [ClipPart(.png, Data([number]))], files: [])! }
    private func texts(_ session: RelaySession) -> [String?] { session.history.current.entries.map(\.pictureText) }

    @Test func pictureIsReadOnceAndKeepsItsTextAfterARestart() async throws {
        files.pictureText.value = "Fatura"
        var session = try await open()
        session.history.add(picture(1))
        try await until("text") { self.texts(session) == ["Fatura"] }
        // The same picture again.
        try await session.history.keep(picture(1))
        try await settle()
        #expect(texts(session) == ["Fatura"] && files.picturesRead.value == 1)
        await session.close()
        session = try await open()
        #expect(session.history.current.view(search: "FATURA").count == 1)
        try await settle()
        #expect(files.picturesRead.value == 1)
    }

    @Test func pictureThatCannotBeReadIsTriedAgainWhenTheUserReturns() async throws {
        files.pictureText.value = nil
        let session = try await open()
        session.history.add(picture(1))
        session.history.add(picture(2))
        try await until("attempts") { self.files.picturesRead.value == 2 }
        session.history.add(ClipEntry(text: "a", origin: "", now: clock.now))
        try await settle()
        #expect(files.picturesRead.value == 2 && texts(session) == [nil, nil, nil])
        files.pictureText.value = "later"
        session.setAppVisible(false)
        session.setAppVisible(true)
        try await until("texts") { self.texts(session) == [nil, "later", "later"] }
        #expect(files.picturesRead.value == 4)
    }

    @Test func picturesAreNotReadWhileTheAppIsHidden() async throws {
        files.pictureText.value = "text"
        let session = try await open(isVisible: false)
        session.history.add(picture(1))
        try await settle()
        #expect(files.picturesRead.value == 0 && texts(session) == [nil])
        session.setAppVisible(true)
        try await until("text") { self.texts(session) == ["text"] }
    }

    // Background time

    @Test func transferOfAnotherRelayDoesNotHoldTheConnection() async throws {
        core.fail("send_file", "disconnected")
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: Peer(id: "mac", name: "Mac", platform: "macos", isOnline: true))
        try await until("interruption") { session.transfers.running.isEmpty && session.transfers.jobs.count == 1 }
        try await session.connect("https://other.example")
        session.setAppVisible(false)
        #expect(session.need.work.isEmpty && session.transfers.jobs.count == 1)
    }

    @Test func phoneRestsWhileNobodyNeedsItAndReturnsWithTheUser() async throws {
        let session = try await connectToGroup()
        session.setAppVisible(false)
        clock.advance(9)
        session.tick()
        try await settle()
        #expect(session.state == .online)
        clock.advance(1)
        session.tick()
        try await until("rest") { session.state == .disconnected }
        clock.advance(3600)
        session.tick()
        try await settle()
        #expect(core.connections == 1)

        session.setAppVisible(true)
        try await until("return") { session.state == .online && session.peers == [self.mac] }
        #expect(session.settings.autoConnect)
    }

    @Test func runningTransferUsesTheBackgroundTimeAndContinuesAfterThePause() async throws {
        let answer = Later()
        core.answer("send_file") { _ in try await answer.wait() }
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        let id = session.transfers.jobs[0].id
        session.setAppVisible(false)
        clock.advance(20)
        session.tick()
        try await settle()
        #expect(session.state == .online && session.need.isConnectionNeeded)

        // iOS ends the time. The core then reports the end of the connection.
        let pause = Task { await session.pause() }
        try await until("end of the connection") { !self.core.callsTo("disconnect").isEmpty }
        answer.fail("disconnected")
        await pause.value
        #expect(session.state == .disconnected)
        try await until("interruption") { session.transfers.running.isEmpty }
        clock.advance(60)
        session.tick()
        try await settle()
        #expect(core.connections == 1 && session.transfers.jobs.count == 1)

        core.answer("send_file")
        session.setAppVisible(true)
        try await until("sent") { session.transfers.jobs.isEmpty }
        #expect(core.callsTo("send_file").map { $0["transferId"].text } == [id, id])
    }

    /// Its sender has heard already that it arrived.
    @Test func textOfTheLastMomentIsKept() async throws {
        let session = try await connect()
        session.setAppVisible(false)
        let pause = Task { await session.pause() }
        for text in ["first", "second"] { core.emit("text", #"{"messageId":"\#(text)","deviceId":"mac","deviceName":"Mac","text":"\#(text)"}"#) }
        await pause.value
        try await until("both texts") { self.titles(session).sorted() == ["first", "second"] && !session.isClosing }
    }

    @Test func unfinishedAttemptIsStillClosing() async throws {
        let answer = Later()
        core.answer("connect") { _ in try await answer.wait() }
        let session = try await open()
        let attempt = Task { try await session.connect(self.server) }
        try await until("attempt") { self.core.connections == 1 }
        session.setAppVisible(false)
        await session.pause()
        // The core still locks its folder, so iOS must not stop the app now.
        #expect(session.isClosing)
        answer.give()
        await #expect(throws: SessionError.self) { try await attempt.value }
        try await until("end") { !session.isClosing }
    }

    @Test func oldTransferAsksWhenTheUserReturnsAfterALongPause() async throws {
        core.fail("send_file", "disconnected")
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        session.setAppVisible(false)
        await session.pause()
        clock.advance(3600)
        session.setAppVisible(true)
        #expect(session.transfers.jobs[0].problem != nil)
        try await until("return") { session.state == .online }
        try await settle()
        #expect(core.callsTo("send_file").count == 1)
    }

    @Test func pauseDuringAConnectionAttemptLeavesNothingOpen() async throws {
        let answer = Later()
        core.answer("connect") { _ in try await answer.wait() }
        let session = try await open()
        let attempt = Task { try await session.connect(self.server) }
        try await until("attempt") { self.core.connections == 1 }
        session.setAppVisible(false)
        await session.pause()
        answer.give()
        await #expect(throws: SessionError.self) { try await attempt.value }
        #expect(session.state == .disconnected)
        // A visible app is never paused.
        core.answer("connect")
        session.setAppVisible(true)
        try await until("return") { session.state == .online }
        await session.pause()
        #expect(session.state == .online)
    }

    // Transfers

    @Test func stoppedTransferDoesNotBlockTheOthers() async throws {
        let session = try await connect()
        core.answer("send_file") { if $0["name"].text == "a.txt" { throw FakeCore.failure("rejected", "declined") } else { .null } }
        try await session.transfers.send([file("a.txt"), file("b.txt")], to: mac)
        try await until("second file") { self.notices.contains("Mac received b.txt.") }
        let stopped = session.transfers.jobs[0]
        #expect(session.transfers.jobs.count == 1 && stopped.name == "a.txt" && stopped.problem == "why")
        #expect(core.callsTo("send_file")[0]["transferId"].text != stopped.id)

        core.answer("send_file")
        session.transfers.retry()
        try await until("retry") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        #expect(core.callsTo("send_file").last?["transferId"].text == stopped.id)
    }

    @Test func fileIsSentFromAPrivateCopy() async throws {
        let answer = Later()
        core.answer("send_file") { _ in try await answer.wait() }
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try FileManager.default.removeItem(at: folder["a.txt"])
        try await until("start") { !self.core.callsTo("send_file").isEmpty }
        let path = try #require(core.callsTo("send_file")[0]["path"].text)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "abc")
        answer.give()
        try await until("cleaned up") { self.workFolders.isEmpty }
    }

    @Test func nothingIsSentWhenOneFileCannotBeSent() async throws {
        let session = try await connect()
        try FileManager.default.createDirectory(at: folder["folder"], withIntermediateDirectories: true)
        func outgoing(_ path: String) -> Outgoing { .file(SharedFile(url: folder[path], name: path, isImage: false)) }
        // The last one is our own secret.
        for bad in [file("empty", ""), outgoing("missing"), outgoing("folder"), outgoing("data/settings.enc"), .stored(StoredFile(path: "gone"))] {
            await #expect(throws: SessionError.self) { try await session.transfers.send([self.file("a.txt"), bad], to: self.mac) }
        }
        try await until("cleaned up") { self.workFolders.isEmpty }
        #expect(session.transfers.jobs.isEmpty && !session.transfers.isPreparing && core.callsTo("send_file").isEmpty)
    }

    @Test func unsavedTransferNeverReachesTheRelay() async throws {
        let session = try await connect()
        // A folder in place of the temporary file makes the list impossible to save.
        try FileManager.default.createDirectory(at: folder["data/open-transfers.enc.tmp"], withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await session.transfers.send([self.file("a.txt")], to: self.mac) }
        try await until("cleaned up") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        session.tick()
        try await settle()
        #expect(core.callsTo("send_file").isEmpty)
    }

    @Test func recentTransferContinuesByItselfAfterARestartAndAnOldOneAsks() async throws {
        core.fail("send_file", "disconnected")
        var session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try await until("interruption") { session.transfers.running.isEmpty && !self.core.callsTo("send_file").isEmpty }
        let id = session.transfers.jobs[0].id
        await session.close()

        core = FakeCore()
        core.fail("send_file", "disconnected")
        session = try await open()
        try await until("same ID") { self.core.callsTo("send_file").map { $0["transferId"].text } == [id] }
        try await until("interruption") { session.transfers.running.isEmpty }
        await session.close()

        clock.advance(3600)
        core = FakeCore()
        session = try await open()
        try await until("connection") { session.state == .online }
        try await settle()
        #expect(session.transfers.jobs[0].problem != nil && core.callsTo("send_file").isEmpty)
        session.transfers.retry([id])
        try await until("retry") { session.transfers.jobs.isEmpty }
        #expect(core.callsTo("send_file").map { $0["transferId"].text } == [id])
    }

    @Test func transferContinuesAfterIosMovedTheFolderOfTheApp() async throws {
        core.fail("send_file", "disconnected")
        let old = try await connect()
        try await old.transfers.send([file("a.txt")], to: mac)
        try await until("interruption") { old.transfers.running.isEmpty && !self.core.callsTo("send_file").isEmpty }
        await old.close()
        try FileManager.default.moveItem(at: folder["data"], to: folder["moved"])

        core = FakeCore()
        let session = try await RelaySession.open(folder: folder["moved"], deviceName: "iPhone", secrets: secrets, files: files, core: core, clock: clock) { Data(count: 32) }
        session.setAppVisible(true)
        try await until("sent") { session.transfers.jobs.isEmpty }
        #expect(core.callsTo("send_file")[0]["path"].text?.hasPrefix(folder["moved"].path) == true)
    }

    @Test func outagePausesNewAttemptsForAMoment() async throws {
        core.fail("send_file", "transport")
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try await until("failure") { !self.core.callsTo("send_file").isEmpty && session.transfers.running.isEmpty }
        core.answer("send_file")
        session.tick()
        try await settle()
        #expect(session.transfers.jobs.count == 1)
        clock.advance(5)
        session.tick()
        try await until("next attempt") { session.transfers.jobs.isEmpty }
    }

    @Test func withdrawnOfferDisappearsAndAnUnknownOneDoesNotHideTheOthers() async throws {
        let session = try await connect()
        listOffers(offer(1), offer(2, content: "new-kind"), offer(3))
        try await until("offers") { session.transfers.offers.map(\.id) == [self.uuid(1), self.uuid(3)] }
        listOffers()
        try await until("withdrawn offers") { session.transfers.offers.isEmpty }
    }

    @Test func receivedFileMovesToTheFolderOfTheUserAndEntersTheHistory() async throws {
        receiveFiles()
        let session = try await connect()
        try await receive(session, offer(1, "../.hidden"))
        try await until("received") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        #expect(folder.list("Documents") == ["_.hidden"])
        #expect(session.history.current.entries.flatMap(\.files) == [StoredFile(path: "_.hidden")])
        #expect(core.callsTo("receive_file").map { $0["transferId"].text } == [uuid(1)])
    }

    @Test func secondTapDoesNotAcceptTwice() async throws {
        receiveFiles()
        let session = try await connect()
        listOffers(offer(1))
        try await until("offer") { session.transfers.offers.count == 1 }
        let offer = session.transfers.offers[0]
        async let first: Void = session.transfers.accept(offer)
        async let second: Void = session.transfers.accept(offer)
        _ = try await (first, second)
        try await until("received") { session.transfers.jobs.isEmpty }
        #expect(core.callsTo("receive_file").count == 1)
    }

    @Test func unconfirmedFileIsStoredOnlyOnceAndKeptUntilTheSenderKnows() async throws {
        receiveFiles("saved_unconfirmed")
        let session = try await connect()
        try await receive(session, offer(1))
        try await until("saved without confirmation") { session.transfers.jobs.first.map { $0.isSaved && $0.problem != nil } ?? false }
        // The core looks for the file when it repeats the confirmation.
        #expect(workFolders.count == 1)
        receiveFiles()
        session.history.clear()
        session.transfers.retry()
        try await until("confirmation") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        #expect(titles(session).isEmpty && folder.list("Documents").count == 1)
    }

    @Test func savedFileOfAClosedTransferIsKept() async throws {
        receiveFiles("saved_closed")
        let session = try await connect()
        try await receive(session, offer(1))
        try await until("the end") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        #expect(folder.list("Documents").count == 1 && titles(session).count == 1)
    }

    @Test func fileThatCannotBeStoredWaitsForAnotherAttempt() async throws {
        receiveFiles()
        files.publishProblem.value = SessionError("No space left")
        let session = try await connect()
        try await receive(session, offer(1))
        try await until("failure") { session.transfers.jobs.first?.problem == "No space left" }
        files.publishProblem.value = nil
        // The file reaches the folder of the user, but the history cannot be written.
        _ = folder.write("data/entries")
        session.transfers.retry()
        try await until("second failure") { session.transfers.jobs.first.map { $0.stored != nil && $0.problem != nil } ?? false }
        try FileManager.default.removeItem(at: folder["data/entries"])
        session.transfers.retry()
        try await until("stored") { session.transfers.jobs.isEmpty }
        #expect(folder.list("Documents").count == 1 && titles(session).count == 1)
    }

    @Test func acceptAllCoversFilesButNotClipboardContent() async throws {
        receiveFiles()
        let session = try await connect()
        try await receive(session, offer(1), all: true)
        try await until("first file") { session.transfers.jobs.isEmpty }
        listOffers(offer(2, "b.txt"), offer(3, content: "clipboard"), offer(4, "c.txt", sender: "laptop"))
        try await until("second file") { self.titles(session).count == 2 }
        #expect(session.transfers.offers.map(\.id) == [uuid(3), uuid(4)])
    }

    @Test func acceptAllEndsWhenItsFileStopsDuringALongPause() async throws {
        core.fail("receive_file", "disconnected")
        let session = try await connect()
        try await receive(session, offer(1), all: true)
        try await until("interruption") { session.transfers.running.isEmpty && session.transfers.jobs.count == 1 }
        session.setAppVisible(false)
        await session.pause()
        clock.advance(3600)
        session.setAppVisible(true)
        #expect(session.transfers.jobs[0].problem != nil)
        clock.advance(121)
        listOffers(offer(2, "b.txt"))
        try await until("question") { session.transfers.offers.map(\.id) == [self.uuid(2)] }
        #expect(session.transfers.jobs.map(\.id) == [uuid(1)])
    }

    /// The core has heard of it, but the relay has not.
    @Test func cancelledTransferDoesNotWaitForRetry() async throws {
        let answer = Later()
        core.answer("send_file") { _ in try await answer.wait() }
        core.isRunning.value = true
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        let id = session.transfers.jobs[0].id
        try await until("start") { self.core.callsTo("send_file").count == 1 }
        session.transfers.cancel(id)
        answer.fail("delivery_unknown")
        try await until("end") { session.transfers.jobs.isEmpty }
        try await until("relay informed") { self.core.callsTo("discard_transfer").map { $0["transferId"].text } == [id] }
        #expect(recent(session) == ["send|a.txt|Mac|cancelled"])
    }

    @Test func acceptAllEndsWhenItsFileCannotBeAccepted() async throws {
        receiveFiles()
        let session = try await connect()
        try await receive(session, offer(1), all: true)
        try await until("first file") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        let blocked = folder["data/open-transfers.enc.tmp"]
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        listOffers(offer(2, "b.txt"))
        try await until("failure") { session.transfers.offers.count == 1 && self.notices.count > 1 }
        try FileManager.default.removeItem(at: blocked)
        clock.advance(3600)
        listOffers(offer(3, "c.txt"))
        try await until("question for the next file") { session.transfers.offers.map(\.id) == [self.uuid(3)] }
        #expect(session.transfers.jobs.isEmpty)
    }

    @Test func discardingEndsTheTransferForBothDevices() async throws {
        core.fail("receive_file", "io")
        let session = try await connect()
        try await receive(session, offer(1))
        try await until("failure") { session.transfers.jobs.first?.problem != nil }
        session.transfers.cancel(uuid(1))
        try await until("relay informed") { self.core.callsTo("discard_transfer").map { $0["transferId"].text } == [self.uuid(1)] }
        try await until("cleaned up") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
    }

    @Test func runningTransferIsCancelledThroughTheCore() async throws {
        let answer = Later()
        core.answer("send_file") { _ in try await answer.wait() }
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        let id = session.transfers.jobs[0].id
        session.transfers.discard([id])
        session.transfers.cancel(id)
        #expect(core.cancelled == [id] && session.transfers.jobs.count == 1)
        answer.fail("rejected", "cancelled")
        try await until("cancelled") { session.transfers.jobs.isEmpty }
    }

    @Test func fileThatIsCancelledBeforeTheCoreHasItNeverStarts() async throws {
        core.isRunning.value = false
        core.fail("send_file", "disconnected")
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try await until("interruption") { session.transfers.running.isEmpty && core.callsTo("send_file").count == 1 }
        let id = session.transfers.jobs[0].id
        // It begins again, and the user cancels in the same moment.
        session.transfers.online(server)
        #expect(session.transfers.running == [id])
        session.transfers.cancel(id)
        try await until("end") { session.transfers.jobs.isEmpty && session.transfers.running.isEmpty }
        try await until("relay informed") { self.core.callsTo("discard_transfer").map { $0["transferId"].text } == [id] }
        #expect(core.callsTo("send_file").count == 1)
        #expect(recent(session) == ["send|a.txt|Mac|cancelled"])

        // The core gets this one in the moment of the tap, so the app asks again.
        let answer = Later()
        core.answer("send_file") { _ in try await answer.wait() }
        try await session.transfers.send([file("b.txt")], to: mac)
        try await until("start") { core.callsTo("send_file").count == 2 }
        session.transfers.cancel(session.transfers.jobs[0].id)
        core.isRunning.value = true
        let before = core.cancelled.count
        session.tick()
        session.tick()
        #expect(core.cancelled.count > before)
        // The connection ends before the core has stopped it.
        core.isRunning.value = false
        session.transfers.cancel(session.transfers.jobs[0].id)
        answer.fail("disconnected")
        try await until("end of the second") { session.transfers.jobs.isEmpty && session.transfers.running.isEmpty }
        #expect(recent(session).first == "send|b.txt|Mac|cancelled")
    }

    @Test func otherDeviceHearsOfADiscardedTransferLater() async throws {
        core.fail("receive_file", "io")
        core.fail("discard_transfer", "disconnected")
        var session = try await connect()
        try await receive(session, offer(1))
        try await until("failure") { session.transfers.jobs.first?.problem != nil }
        session.transfers.discard([uuid(1)])
        try await until("attempt") { self.core.callsTo("discard_transfer").count == 1 && self.workFolders.isEmpty }
        // The relay still has the offer, and the user does not want it.
        listOffers(offer(1), offer(2))
        try await until("other offer") { session.transfers.offers.map(\.id) == [self.uuid(2)] }
        core.emit("core-resync", #"{"cause":"reconnected"}"#)
        try await until("second attempt") { self.core.callsTo("discard_transfer").count == 2 }
        await session.close()

        core = FakeCore()
        // The relay knows nothing of it any more.
        core.fail("discard_transfer", "rejected", "unavailable")
        session = try await open()
        try await until("after a restart") { self.core.callsTo("discard_transfer").map { $0["transferId"].text } == [self.uuid(1)] }
        try await settle()
        core.emit("core-resync", #"{"cause":"reconnected"}"#)
        try await settle()
        #expect(core.callsTo("discard_transfer").count == 1 && core.lanes["discard_transfer"] == [.own])

        // Only its own relay knows a transfer.
        core.fail("send_file", "disconnected")
        try await session.transfers.send([file("a.txt")], to: mac)
        try await until("interruption") { session.transfers.running.isEmpty && session.transfers.jobs.count == 1 }
        try await session.connect("https://other.example")
        let id = session.transfers.jobs[0].id
        session.transfers.discard([id])
        try await settle()
        #expect(core.callsTo("discard_transfer").count == 1)
        try await session.connect(server)
        try await until("the right relay") { self.core.callsTo("discard_transfer").last?["transferId"].text == id }
        await session.close()
        core = FakeCore()
        session = try await open()
        try await until("connection") { session.state == .online }
        try await settle()
        #expect(core.callsTo("discard_transfer").isEmpty)
    }

    /// The file of the core is the only copy until its content is saved.
    @Test func downloadedContentIsKeptAlsoWhenTheRelayHasEndedTheTransfer() async throws {
        receiveFiles()
        core.answer("unpack_clipboard_bundle") { _ in throw FakeCore.failure("io") }
        var session = try await connect()
        try await receive(session, offer(1, content: "clipboard"))
        try await until("failure") { session.transfers.jobs.first?.problem == "why" }
        #expect(!session.transfers.jobs[0].isSaved && workFolders.count == 1)
        await session.close()

        core = FakeCore()
        core.fail("receive_file", "rejected", "expired")
        core.answer("unpack_clipboard_bundle", #"[{"format":"text","path":"\#(folder.write("part", Data("kept".utf8)).path)"}]"#)
        session = try await open()
        try await until("connection") { session.state == .online }
        session.transfers.retry()
        try await until("content") { self.titles(session) == ["kept"] && session.transfers.jobs.isEmpty }
        #expect(recent(session) == ["receive|Clipboard|Mac|done|Mac may not know that it arrived."])
        #expect(core.callsTo("discard_transfer").isEmpty)
    }

    @Test func downloadedContentIsKeptWhenTheUserGivesUpTheTransfer() async throws {
        receiveFiles("saved_unconfirmed")
        core.answer("unpack_clipboard_bundle") { _ in throw FakeCore.failure("io") }
        let session = try await connect()
        for id in 1...2 {
            try await receive(session, offer(id, content: "clipboard"))
            try await until("failure") { session.transfers.jobs.first?.problem == "why" }
            // The first one cannot be read at all.
            if id == 2 { core.answer("unpack_clipboard_bundle", #"[{"format":"text","path":"\#(folder.write("part", Data("kept".utf8)).path)"}]"#) }
            session.transfers.discard([uuid(id)])
            try await until("cleaned up") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
            #expect(titles(session) == (id == 1 ? [] : ["kept"]) && recent(session)[0].contains(id == 1 ? "|failed" : "|done"))
        }
    }

    @Test func fileWaitsWhileTheGroupStandsStill() async throws {
        core.fail("send_file", "rejected", "group_stopped")
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        let id = session.transfers.jobs[0].id
        try await until("stop") { session.transfers.jobs.first?.problem == "why" }
        core.answer("send_file")
        session.transfers.retry()
        try await until("sent") { session.transfers.jobs.isEmpty }
        #expect(core.callsTo("send_file").map { $0["transferId"].text } == [id, id])
    }

    // Recent transfers

    /// Direction, title, result and note of each one.
    private func recent(_ session: RelaySession) -> [String] {
        session.transfers.recent.map { [$0.direction.rawValue, $0.title, $0.peerName, $0.result.rawValue, $0.note].compactMap(\.self).joined(separator: "|") }
    }

    @Test func finishedTransfersAreRememberedAlsoAfterARestartAndWithoutAGroup() async throws {
        receiveFiles()
        var session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try await until("sent") { session.transfers.recent.count == 1 }
        #expect(session.transfers.recent[0].ended == clock.now)
        clock.advance(60)
        // The title is the name that the sender gave, also when the file has another one on this phone.
        _ = folder.write("Documents/b.txt")
        try await receive(session, offer(1, "b.txt"))
        try await until("received") { session.transfers.recent.count == 2 }
        receiveFiles("saved_closed")
        try await receive(session, offer(2, "c.txt"))
        try await until("saved only") { session.transfers.recent.count == 3 && self.workFolders.isEmpty }
        let expected = ["receive|c.txt|Mac|done|Mac may not know that it arrived.", "receive|b.txt|Mac|done", "send|a.txt|Mac|done"]
        #expect(recent(session) == expected)

        core.show(group: macInGroup)
        try await until("group") { session.group != nil }
        core.show()
        try await until("no group") { session.group == nil }
        #expect(recent(session) == expected)
        await session.close()
        core = FakeCore()
        session = try await open()
        #expect(recent(session) == expected && session.transfers.jobs.isEmpty)
        session.transfers.clearRecent()
        #expect(session.transfers.recent.isEmpty)
        await session.close()
        session = try await open()
        #expect(session.transfers.recent.isEmpty)
    }

    @Test func recentTransfersTellWhatWasCancelledAndWhatFailed() async throws {
        let answer = Later()
        core.answer("send_file") { _ in try await answer.wait() }
        let session = try await connect()
        try await session.transfers.send([file("a.txt"), file("b.txt")], to: mac)
        // The second file waits for the first one.
        session.transfers.cancel(session.transfers.jobs[1].id)
        #expect(recent(session) == ["send|b.txt|Mac|cancelled"])
        session.transfers.cancel(session.transfers.jobs[0].id)
        answer.fail("rejected", "cancelled")
        try await until("cancelled") { session.transfers.jobs.isEmpty }
        #expect(recent(session) == ["send|a.txt|Mac|cancelled", "send|b.txt|Mac|cancelled"])
        session.transfers.clearRecent()

        core.fail("receive_file", "rejected", "expired")
        try await receive(session, offer(1))
        try await until("ended by the relay") { session.transfers.recent.count == 1 }
        core.fail("receive_file", "delivery_unknown")
        try await receive(session, offer(2, content: "clipboard"))
        try await until("stopped") { session.transfers.jobs.first?.problem != nil }
        session.transfers.discard([uuid(2)])
        #expect(recent(session) == ["receive|Clipboard|Mac|failed|No answer from Mac.", "receive|a.txt|Mac|failed|why"])
    }

    @Test func savedTransferIsDoneWhenItIsDiscarded() async throws {
        receiveFiles("saved_unconfirmed")
        let session = try await connect()
        try await receive(session, offer(1))
        try await until("saved without confirmation") { session.transfers.jobs.first.map { $0.isSaved && $0.problem != nil } ?? false }
        #expect(session.transfers.recent.isEmpty)
        session.transfers.discard([uuid(1)])
        #expect(recent(session) == ["receive|a.txt|Mac|done|Mac may not know that it arrived."])
    }

    @Test func openTransfersAndDeclinedOffersAreNotRecent() async throws {
        let session = try await connect()
        core.fail("send_file", "rejected", "declined")
        try await session.transfers.send([file("a.txt")], to: mac)
        // It waits for Retry under a new ID.
        try await until("held") { session.transfers.jobs.first?.problem != nil }
        listOffers(offer(1))
        try await until("offer") { session.transfers.offers.count == 1 }
        try await session.transfers.reject(session.transfers.offers[0])
        core.answer("create_one_time_code", code)
        try await session.meetings.share([file("b.txt")])
        session.meetings.cancelShare()
        #expect(session.transfers.recent.isEmpty && session.transfers.jobs.count == 1)

        core.answer("send_file")
        session.transfers.retry()
        try await until("sent") { session.transfers.jobs.isEmpty }
        #expect(recent(session) == ["send|a.txt|Mac|done"])
    }

    @Test func unreadableListOfRecentTransfersStartsEmpty() async throws {
        var session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try await until("saved") { self.folder.list("data").contains("recent-transfers.enc") }
        await session.close()
        _ = folder.write("data/recent-transfers.enc")
        core = FakeCore()
        session = try await open()
        #expect(session.transfers.recent.isEmpty)
        try await until("connection") { session.state == .online }
        try await session.transfers.send([file("b.txt")], to: mac)
        try await until("sent") { session.transfers.recent.count == 1 }
        await session.close()
        session = try await open()
        #expect(recent(session) == ["send|b.txt|Mac|done"])
    }

    // One-time codes and text

    private let code = #"{"code":"123456","qr":"SENDCOPY1:x","validitySeconds":60}"#

    /// Our own content waits for another device.
    private func share() async throws -> RelaySession {
        core.answer("create_one_time_code", code)
        let session = try await connect()
        try await session.meetings.share([file("a.txt")])
        return session
    }

    @Test func usedCodeSendsItsFileToTheOtherDevice() async throws {
        let session = try await share(), meetings = session.meetings
        #expect(meetings.share?.code == "123456" && meetings.share?.qr == "SENDCOPY1:x" && meetings.share?.expires == clock.now + 60)
        await #expect(throws: SessionError.self) { try await meetings.share([self.file("b.txt")]) }
        // The core shows one code at a time.
        #expect(throws: SessionError.self) { try meetings.showGroup() }
        meet("waiting", "transfer", "host", #","code":"123456""#)
        meet("enter-number", "transfer", "host", #","code":"123456","deviceName":"Laptop""#)
        try await until("question") { self.stage(session) == .enterNumber(deviceName: "Laptop") }
        // The time of the code is over, but not the one of the meeting.
        clock.advance(100)
        session.tick()
        try await settle()
        #expect(meetings.share != nil && session.need.work == [.oneTimeCode, .meeting])
        meet("done", "transfer", "host", #","code":"123456","deviceId":"laptop","deviceName":"Laptop","platform":"linux""#)
        try await until("sent") { self.notices == ["Laptop received a.txt."] }
        #expect(core.callsTo("send_file").map { $0["deviceId"].text } == ["laptop"] && meetings.share == nil)
        try await until("cleaned up") { self.workFolders.isEmpty }
    }

    /// Events of an earlier code can come late, and the content of this one is for somebody else.
    @Test func earlierCodeDoesNotGetTheContentOfALaterOne() async throws {
        let session = try await share(), meetings = session.meetings
        meet("failed", "transfer", "host", #","code":"999999","reason":"offline","message":"The other device lost its connection.""#)
        meet("done", "transfer", "host", #","code":"999999","deviceId":"laptop","deviceName":"Laptop","platform":"linux""#)
        try await until("late events") { self.notices.count == 1 }
        try await settle()
        #expect(meetings.share?.code == "123456" && core.callsTo("send_file").isEmpty && session.transfers.jobs.isEmpty)
    }

    @Test func codeIsOverWhenItsMeetingFails() async throws {
        let session = try await share(), meetings = session.meetings
        // Another meeting has nothing to do with the code.
        meet("waiting", "transfer", "guest")
        meet("failed", "transfer", "guest", #","reason":"timeout","message":"It took too long.""#)
        try await until("other end") { self.notices == ["It took too long."] }
        #expect(meetings.share != nil)
        meet("enter-number", "transfer", "host", #","code":"123456","deviceName":"Laptop""#)
        meet("failed", "transfer", "host", #","code":"123456","reason":"wrong_number","message":"The numbers are not the same.""#)
        try await until("end") { meetings.share == nil && self.notices.last == "The numbers are not the same." && self.workFolders.isEmpty }
        #expect(core.callsTo("send_file").isEmpty)
    }

    @Test func codeEndsAfterItsTimeOrWithTheUser() async throws {
        let session = try await share(), meetings = session.meetings
        clock.advance(59)
        session.tick()
        try await settle()
        #expect(meetings.share != nil)
        // Somebody entered the code in the last moment, and the event is on its way.
        core.answer("meeting", #"{"stage":"waiting","purpose":"transfer","role":"host","code":"123456"}"#)
        clock.advance(1)
        session.tick()
        try await until("meeting") { meetings.current != nil }
        try await settle()
        // Whoever has used the code gets the content, also when the connection is away for a moment.
        core.emit("core-offline")
        clock.advance(500)
        core.emit("core-resync", #"{"cause":"reconnected"}"#)
        session.tick()
        try await settle()
        #expect(meetings.share != nil)
        meet("failed", "transfer", "host", #","code":"123456","reason":"cancelled","message":"Cancelled.""#)
        try await until("end") { meetings.share == nil }

        // The end of a meeting can get lost, but the content does not stay for ever. A new code can take its place before that.
        for isReplaced in [false, true] {
            try await meetings.share([file("b.txt")])
            meet("finishing", "transfer", "host", #","code":"123456""#)
            try await until("use") { meetings.share?.used != nil }
            await #expect(throws: SessionError.self) { try await meetings.share([self.file("c.txt")]) }
            core.answer("meeting")
            for _ in 0..<2 {
                clock.advance(3)
                session.tick()
                try await settle()
            }
            #expect(meetings.current == nil && meetings.share != nil)
            if isReplaced { try await meetings.share([file("c.txt")]) }
            clock.advance(10 * 60)
            session.tick()
            try await until("end of the content") { meetings.share == nil && self.workFolders.isEmpty }
        }
        notices = []

        try await meetings.share([file("b.txt")])
        clock.advance(60)
        session.tick()
        try await until("expiry") { meetings.share == nil && self.notices == ["The one-time code expired."] && self.workFolders.isEmpty }
        try await meetings.share([file("c.txt")])
        meetings.cancelShare()
        try await until("cancelled") { meetings.share == nil && self.workFolders.isEmpty }
        #expect(notices.count == 1 && core.callsTo("send_file").isEmpty)
    }

    @Test func codeAlsoEndsWhileTheConnectionIsAway() async throws {
        let session = try await share()
        core.emit("core-offline")
        try await until("offline") { session.state == .reconnecting }
        clock.advance(60)
        session.tick()
        try await until("expiry") { session.meetings.share == nil && self.notices == ["The one-time code expired."] }
    }

    @Test func cancellingACodeDoesNotEndAnotherMeeting() async throws {
        let session = try await share(), meetings = session.meetings
        meet("waiting", "join", "guest")
        try await until("other meeting") { meetings.current != nil }
        meetings.cancelShare()
        try await settle()
        #expect(meetings.share == nil && meetings.current != nil && core.callsTo("cancel_meeting").isEmpty)
    }

    @Test func failedCodeLeavesNothingBehind() async throws {
        core.fail("create_one_time_code", "rejected", "busy")
        let session = try await connect()
        await #expect(throws: CoreFailure.self) { try await session.meetings.share([self.file("a.txt")]) }
        try await until("cleaned up") { self.workFolders.isEmpty }
        #expect(session.meetings.share == nil)
        let answer = Later()
        core.answer("create_one_time_code") { _ in try await answer.wait() }
        let sharing = Task { try await session.meetings.share([file("a.txt")]) }
        try await until("request") { self.core.callsTo("create_one_time_code").count == 2 }
        try await session.disconnect()
        answer.give(try JSON(parsing: code))
        await #expect(throws: SessionError.self) { try await sharing.value }
        #expect(session.meetings.share == nil)
    }

    private func waitingText(_ id: String) { core.emit("text-waiting", #"{"messageId":"\#(id)","deviceId":"mac","deviceName":"Mac","text":"hi \#(id)"}"#) }

    @Test func eachTextWaitsForItsAnswer() async throws {
        let session = try await connect()
        waitingText("1")
        waitingText("2")
        try await until("texts") { session.textOffers == ["1", "2"].map { TextOffer(id: $0, text: "hi \($0)", senderName: "Mac") } }
        #expect(titles(session).isEmpty)
        session.setAppVisible(false)
        #expect(session.need.work == [.offer])
        session.setAppVisible(true)
        try await session.answerText(session.textOffers[0], accept: true)
        try await session.answerText(session.textOffers[0], accept: false)
        #expect(core.callsTo("answer_text").map { $0["accept"].flag } == [true, false] && core.callsTo("answer_text").map { $0["messageId"].text } == ["1", "2"])
        #expect(titles(session) == ["hi 1"] && session.textOffers.isEmpty)
        for number in 1...17 { waitingText("\(number)") }
        try await until("the last sixteen") { session.textOffers.first?.id == "2" && session.textOffers.count == 16 }
    }

    @Test func repeatedIdReplacesAWaitingText() async throws {
        let session = try await connect()
        waitingText("1")
        waitingText("2")
        core.emit("text-waiting", #"{"messageId":"1","deviceId":"mac","deviceName":"Mac","text":"other"}"#)
        try await until("other text") { session.textOffers.map(\.text) == ["hi 2", "other"] }
    }

    @Test func waitingTextSurvivesThePause() async throws {
        let session = try await connect()
        waitingText("1")
        try await until("text") { session.textOffers.count == 1 }
        session.setAppVisible(false)
        await session.pause()
        session.setAppVisible(true)
        try await until("return") { session.state == .online }
        // The core has forgotten it with the connection.
        core.fail("answer_text", "rejected", "unavailable")
        try await session.answerText(session.textOffers[0], accept: true)
        #expect(titles(session) == ["hi 1"] && session.textOffers.isEmpty)
    }

    // History

    @Test func sharedContentIsSentAndOnlyItsTextAndImagesAreRemembered() async throws {
        files.png.value = Data([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10] + Array(repeating: 0, count: 8) + [0, 0, 0, 10, 0, 0, 0, 10])
        let session = try await connect()
        func content(_ text: String?) -> SharedContent {
            SharedContent(text: text, files: [
                SharedFile(url: folder.write("in/0"), name: "0", isImage: true), SharedFile(url: folder.write("in/1"), name: "1", isImage: false),
            ], folder: folder["in"])
        }
        try await session.send(content("look"), to: mac)
        try await until("sent") { session.transfers.jobs.isEmpty }
        #expect(Set(core.callsTo("send_file").map { $0["name"].text }) == ["0", "1", "Clipboard"])
        #expect(core.callsTo("send_file").compactMap { $0["content"].text }.sorted() == ["clipboard", "file", "file"])
        try await until("history") { Set(session.history.current.entries.map(\.kind)) == [.text, .image] }
        try await until("private copies deleted") { !FileManager.default.fileExists(atPath: self.folder["in"].path) }

        // An image that declares a huge size is sent, but it does not enter the history.
        files.png.change { $0![16] = 1 }
        session.history.clear()
        try await session.send(content(nil), to: mac)
        try await until("sent") { session.transfers.jobs.isEmpty && !FileManager.default.fileExists(atPath: self.folder["in"].path) }
        #expect(titles(session).isEmpty)
    }

    @Test func privateCopiesStayWhenSendingFails() async throws {
        let session = try await connect()
        let content = SharedContent(files: [SharedFile(url: folder.write("in/empty", Data()), name: "empty", isImage: false)], folder: folder["in"])
        await #expect(throws: SessionError.self) { try await session.send(content, to: self.mac) }
        try await settle()
        #expect(folder.list("in") == ["empty"])
    }

    @Test func oldHistoryExpires() async throws {
        var session = try await open()
        for title in ["old", "pinned"] { session.history.add(ClipEntry(text: title, origin: "", now: clock.now)) }
        #expect(session.history.pin(session.history.current.entries[0].id))
        clock.advance(8 * 24 * 3600)
        session.tick()
        #expect(titles(session).count == 2)
        try await session.changeSettings { $0.keepDays = 7 }
        #expect(titles(session) == ["pinned"])
        await session.close()
        session = try await open()
        #expect(titles(session) == ["pinned"] && session.settings.keepDays == 7)
    }

    @Test func relayTrafficIsKnownWhileTheRelayHasLimits() async throws {
        let session = try await connect()
        #expect(session.traffic.usage == nil)
        core.answer("relay_usage", #"{"groupBytes":1288490189,"groupLimit":5368709120,"resetsAt":1800144000000}"#)
        session.traffic.refresh()
        let resets = Date(timeIntervalSince1970: 1_800_144_000)
        try await until("usage") { session.traffic.usage == RelayUsage(usedBytes: 1_288_490_189, limitBytes: 5_368_709_120, resets: resets) }
        core.answer("relay_usage", #"{"groupBytes":5,"resetsAt":1800144000000}"#)
        session.traffic.refresh()
        try await until("no limits") { session.traffic.usage == nil }
        core.emit("relay-usage-warning", #"{"groupBytes":4400000000,"groupLimit":5368709120,"resetsAt":1800144000000}"#)
        try await until("warning") { session.traffic.usage?.usedBytes == 4_400_000_000 && self.notices.contains { $0.hasPrefix("Your group has used most") } }
        try await session.disconnect()
        #expect(session.traffic.usage == nil)
    }

    @Test func olderAnswerDoesNotReplaceTheTrafficWarning() async throws {
        func usage(_ bytes: Int) -> String { #"{"groupBytes":\#(bytes),"groupLimit":1000,"resetsAt":1800144000000}"# }
        core.answer("relay_usage", usage(700))
        let session = try await connect()
        try await until("usage") { session.traffic.usage?.usedBytes == 700 }
        let answer = Later()
        let asked = Locked(false), answered = Locked(false)
        core.answer("relay_usage") { _ in
            asked.value = true
            defer { answered.value = true }
            return try await answer.wait()
        }
        session.traffic.refresh()
        try await until("question") { asked.value }
        core.emit("relay-usage-warning", usage(800))
        try await until("warning") { session.traffic.usage?.usedBytes == 800 }
        answer.give(try JSON(parsing: usage(790)))
        try await until("older answer") { answered.value }
        #expect(session.traffic.usage?.usedBytes == 800)
        core.answer("relay_usage", usage(810))
        session.traffic.refresh()
        try await until("newer answer") { session.traffic.usage?.usedBytes == 810 }
    }

    @Test func failedHistoryWriteIsReportedAndTriedAgain() async throws {
        let session = try await open()
        _ = folder.write("data/entries")
        session.history.add(ClipEntry(text: "a", origin: "", now: clock.now))
        try await until("report") { self.notices.contains { $0.hasPrefix("The history could not be saved") } }
        try FileManager.default.removeItem(at: folder["data/entries"])
        session.history.add(ClipEntry(text: "b", origin: "", now: clock.now))
        await session.close()
        #expect(core.isClosed)
        #expect(titles(try await open()).count == 2)
    }
}
