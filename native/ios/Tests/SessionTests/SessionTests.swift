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
    private func offer(_ id: Int, _ name: String = "a.txt", sender: String = "mac", route: String = "paired") -> String {
        #"{"transferId":"\#(uuid(id))","fileName":"\#(name)","fileSize":3,"senderDeviceId":"\#(sender)","senderDeviceName":"Mac","route":"\#(route)"}"#
    }

    /// Lets a receive command save the file, as the core does.
    private func receiveFiles(_ confirmation: String = "confirmed") {
        core.answer("receive_resumable_file") {
            try Data("abc".utf8).write(to: URL(fileURLWithPath: $0["destination"].text!))
            return .object(["confirmation": .string(confirmation)])
        }
    }

    private func listOffers(_ offers: String...) {
        core.answer("pending_offers", "[\(offers.joined(separator: ","))]")
        core.emit("transfer-v2-offers")
    }

    private func receive(_ session: RelaySession, _ offer: String, all: Bool = false) async throws {
        listOffers(offer)
        try await until("offer") { session.transfers.offers.count == 1 }
        try await session.transfers.accept(session.transfers.offers[0], all: all)
    }

    private var workFolders: [String] { folder.list("data/staging") }
    private func titles(_ session: RelaySession) -> [String] { session.history.current.entries.map(\.title) }

    // Connection and group

    @Test func theRelayOfSendCopyKeepsItsSavedNameAtItsNewAddress() async throws {
        secrets.write("vault-key", Data(count: 32))
        try FileManager.default.createDirectory(at: folder["data"], withIntermediateDirectories: true)
        secrets.write("pairing:\(RelayAddress.sendCopy)", Data("one two".utf8))
        let session = try await open()
        try await session.connect(RelayAddress.sendCopyNow)
        #expect(core.servers == [RelayAddress.sendCopyNow] && session.settings.server == RelayAddress.sendCopy && session.pairingCode == "one two")
    }

    @Test func groupReturnsAfterARestart() async throws {
        core.answer("generate_pairing_code", #"{"pairingCode":"one two"}"#)
        var session = try await connect()
        try await session.createGroup()
        #expect(session.pairingCode == "one two")
        // Nobody joins without the yes of a member.
        #expect(core.callsTo("generate_pairing_code").map { $0["approval"].flag } == [true] && core.callsTo("open_pairing").isEmpty)
        await session.close()

        core = FakeCore()
        session = try await open()
        try await until("automatic connection") { session.state == .online }
        #expect(session.pairingCode == "one two")
        #expect(core.callsTo("reattach").map { $0["pairingCode"].text } == ["one two"])
    }

    @Test func lostMembershipIsForgotten() async throws {
        let session = try await connect()
        try await session.joinGroup(" One Two ")
        core.emit("devices-updated", #"{"devices":[{"deviceId":"mac","deviceName":"Mac","platform":"macos","isConnected":true}]}"#)
        try await until("device list") { session.peers == [self.mac] }
        core.emit("core-offline")
        try await until("offline") { session.state == .reconnecting }
        #expect(session.pairingCode == "one two" && session.peers.isEmpty)
        core.emit("core-resync", #"{"cause":"reconnected","membership":"lost"}"#)
        try await until("group forgotten") { session.state == .online && self.secrets.values["pairing:\(self.server)"] == nil }
        try await until("notice") { self.notices.contains { $0.contains("no longer in the group") } }
        #expect(session.pairingCode == nil)
    }

    @Test func failedReturnToTheGroupIsTriedAgain() async throws {
        secrets.write("vault-key", Data(count: 32))
        try FileManager.default.createDirectory(at: folder["data"], withIntermediateDirectories: true)
        secrets.write("pairing:\(server)", Data("one two".utf8))
        core.fail("reattach", "timeout")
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
        core.answer("reattach")
        clock.advance(10)
        session.tick()
        try await until("connected with group") { session.state == .online && session.pairingCode == "one two" }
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
        core.answer("pair") { _ in try await answer.wait() }
        let session = try await connect()
        let screen = Task { try await session.joinGroup("one two") }
        try await until("request") { !self.core.callsTo("pair").isEmpty }
        screen.cancel()
        answer.give()
        try await until("group") { session.pairingCode == "one two" && self.secrets.values["pairing:\(self.server)"] != nil }
    }

    @Test func settingsSurviveWhenTheAppClosesAtOnce() async throws {
        await (try await connect()).close()
        let settings = try await open(isVisible: false).settings
        #expect(settings.server == server && settings.autoConnect && settings.deviceName == "iPhone")
    }

    @Test func newNameReachesTheRelayAndTheNextConnection() async throws {
        let session = try await connect()
        try await session.joinGroup("one two")
        try await session.rename("  ")
        #expect(session.settings.deviceName == "iPhone" && core.callsTo("update_device_info").isEmpty)
        try await session.rename(" Old iPhone ")
        #expect(core.callsTo("update_device_info").map { $0["deviceName"].text } == ["Old iPhone"])
        try await session.disconnect()
        try await session.connect(server)
        #expect(core.names == ["iPhone", "Old iPhone"])
    }

    @Test func newNameFollowsAfterALostConnection() async throws {
        let session = try await connect()
        core.emit("core-offline")
        try await until("offline") { session.state == .reconnecting }
        try await session.rename("Old iPhone")
        #expect(core.callsTo("update_device_info").isEmpty)
        // A name that did not arrive is sent again.
        core.fail("update_device_info", "timeout")
        core.emit("core-resync", #"{"cause":"reconnected"}"#)
        try await until("failure") { self.notices.contains("why") }
        core.answer("update_device_info")
        for _ in 0..<2 { core.emit("core-resync", #"{"cause":"reconnected"}"#) }
        try await until("name") { core.callsTo("update_device_info").count == 2 }
        try await settle()
        #expect(core.callsTo("update_device_info").map { $0["deviceName"].text } == ["Old iPhone", "Old iPhone"])
    }

    @Test func longNameFitsTheLimitOfTheCore() async throws {
        let session = try await open()
        try await session.rename(String(repeating: "👨‍👩‍👧‍👦", count: 60))
        #expect(session.settings.deviceName == String(repeating: "👨‍👩‍👧‍👦", count: 10))
    }

    @Test func disconnectingEndsAnAutomaticAttempt() async throws {
        let attempt = Later()
        core.answer("connect") { _ in try await attempt.wait() }
        secrets.write("pairing:\(server)", Data("one two".utf8))
        let session = try await open()
        let connecting = Task { try await session.connect(server) }
        try await until("attempt") { session.state == .connecting }
        try await session.disconnect()
        #expect(session.state == .disconnected && session.relay == nil)
        let before = core.callsTo("disconnect").count
        attempt.give()
        await #expect(throws: SessionError.self) { try await connecting.value }
        // The core is connected now, so it must be told again.
        #expect(core.callsTo("disconnect").count == before + 1 && core.callsTo("reattach").isEmpty && session.state == .disconnected)
    }

    @Test func lostEventsLeadToANewConnectionWhenTheGroupDoesNotAnswer() async throws {
        let session = try await connect()
        try await session.joinGroup("one two")
        core.fail("reattach", "rejected", "storage")
        core.emit("core-resync", #"{"cause":"overflow","membership":"kept"}"#)
        try await until("disconnected") { session.state == .disconnected }
        core.answer("reattach")
        session.tick()
        try await until("connected with group") { session.state == .online && session.pairingCode == "one two" }
    }

    // Joining

    /// The group has a Mac that is online.
    private let macIsOnline = #"{"devices":[{"deviceId":"mac","deviceName":"Mac","platform":"macos","isConnected":true}]}"#

    /// Another device must accept this phone.
    private func askToJoin() async throws -> RelaySession {
        core.fail("pair", "rejected", "approval_required")
        core.answer("join_state", #"{"state":"pending"}"#)
        let session = try await connect()
        #expect(try await !session.joinGroup(" One Two "))
        #expect(session.joining == "one two" && session.pairingCode == nil)
        return session
    }

    @Test func phoneJoinsWhenAMemberAcceptsIt() async throws {
        let session = try await askToJoin()
        core.emit("join-answered", #"{"pairingCode":"one two","accepted":true}"#)
        try await until("check") { !self.core.callsTo("join_state").isEmpty }
        #expect(session.joining == "one two")
        // The event can get lost, so the phone also asks from time to time.
        core.answer("pair")
        core.answer("join_state", #"{"state":"approved"}"#)
        clock.advance(30)
        session.tick()
        try await until("group") { session.pairingCode == "one two" && session.joining == nil }
        try await until("notice") { self.notices.contains("This device joined the group.") }
        #expect(secrets.values["pairing:\(server)"] != nil && secrets.values["joining:\(server)"] == nil)
    }

    @Test func hiddenPhoneWaitsAsLongAsIosAllows() async throws {
        let session = try await askToJoin()
        session.setAppVisible(false)
        clock.advance(20)
        session.tick()
        try await settle()
        #expect(session.need.work == [.joining] && session.state == .online)
        await session.pause()
        #expect(session.state == .disconnected && session.joining == "one two")
        // The answer came meanwhile. The user opens the app again.
        core.answer("pair")
        core.answer("join_state", #"{"state":"approved"}"#)
        session.setAppVisible(true)
        try await until("connection") { session.state == .online }
        session.tick()
        try await until("group") { session.pairingCode == "one two" }
    }

    @Test func requestSurvivesARestart() async throws {
        await (try await askToJoin()).close()
        core = FakeCore()
        core.answer("join_state", #"{"state":"approved"}"#)
        let session = try await open()
        try await until("connection") { session.state == .online }
        #expect(session.joining == "one two")
        session.tick()
        try await until("group") { session.pairingCode == "one two" && session.joining == nil }
        // The state changes first, and the secrets are written in the background.
        try await until("secrets") { self.secrets.values["joining:\(server)"] == nil && self.secrets.values["pairing:\(server)"] != nil }
    }

    @Test func acceptedPhoneGivesUpWhenTheGroupIsFull() async throws {
        let session = try await askToJoin()
        // A failure that can pass does not end the request.
        core.fail("pair", "rejected", "storage")
        core.answer("join_state", #"{"state":"approved"}"#)
        core.emit("join-answered", #"{"pairingCode":"one two","accepted":true}"#)
        try await until("first notice") { self.notices.contains("why") }
        try await settle()
        #expect(session.joining == "one two" && core.callsTo("cancel_join").isEmpty)
        core.fail("pair", "rejected", "rejected")
        core.emit("join-answered", #"{"pairingCode":"one two","accepted":true}"#)
        try await until("end") { session.joining == nil && self.core.callsTo("cancel_join").count == 1 }
        let attempts = core.callsTo("pair").count
        clock.advance(60)
        session.tick()
        try await settle()
        #expect(core.callsTo("pair").count == attempts && secrets.values["joining:\(server)"] == nil)
    }

    @Test func refusedOrCancelledRequestEndsTheWaiting() async throws {
        let session = try await askToJoin()
        core.answer("join_state", #"{"state":"none"}"#)
        core.emit("join-answered", #"{"pairingCode":"one two","accepted":false}"#)
        try await until("refusal") { session.joining == nil && self.notices.contains { $0.contains("did not accept") } }
        // The phone can ask again with the same code.
        #expect(try await !session.joinGroup("one two"))
        try await session.cancelJoin()
        #expect(session.joining == nil && core.callsTo("cancel_join").count == 1 && secrets.values["joining:\(server)"] == nil)
    }

    @Test func memberSeesAndAnswersJoinRequests() async throws {
        let session = try await connect()
        #expect(try await session.joinGroup("one two"))
        core.answer("join_requests", #"[{"deviceId":"pc","deviceName":"PC","platform":"windows","fingerprint":"x"}]"#)
        core.emit("join-requests-changed")
        try await until("request") { session.joinRequests == [JoinRequest(deviceId: "pc", name: "PC", platform: "windows")] }
        core.answer("join_requests", "[]")
        try await session.answerJoin(session.joinRequests[0], accept: true)
        #expect(session.joinRequests.isEmpty)
        #expect(core.callsTo("answer_join").map { $0["deviceId"].text } == ["pc"] && core.callsTo("answer_join")[0]["accept"].flag == true)
    }

    // Known devices and the clipboard

    @Test func groupFilesArriveWithoutAQuestion() async throws {
        receiveFiles()
        let session = try await connect()
        listOffers(offer(1).dropLast() + #","needsApproval":false}"#, offer(2, "b.txt", route: "known").dropLast() + #","needsApproval":true}"#)
        try await until("group file") { self.titles(session) == ["a.txt"] }
        #expect(session.transfers.offers.map(\.fileName) == ["b.txt"])
    }

    @Test func knownDeviceIsSavedChangedAndUsed() async throws {
        core.answer("contacts", #"[{"deviceId":"pc","deviceName":"PC","platform":"windows","fingerprint":"abc","metAt":"1"}]"#)
        let session = try await connect(), known = session.known
        try await until("contact") { known.contacts.count == 1 }
        core.answer("contacts", "[]")
        core.answer("known_devices", #"[{"knownDeviceId":"pc","knownDeviceName":"PC","knownDevicePlatform":"windows","action":"ask","remoteAction":"allow","tag":"Work","isConnected":true}]"#)
        try await known.save(known.contacts[0])
        let added = try #require(core.callsTo("add_known_device").first)
        #expect(added["fingerprint"].text == "abc" && added["action"].text == "ask" && added["device"]["deviceName"].text == "PC")
        try await until("list") { known.devices.count == 1 && known.contacts.isEmpty }
        let pc = known.devices[0]
        #expect(pc == KnownDevice(id: "pc", name: "PC", platform: "windows", isOnline: true, rule: .ask, remoteRule: .allow, tag: "Work"))

        try await known.setRule(.oneTimeCode, of: pc)
        try await known.setTag(" Family ", of: pc)
        #expect(core.callsTo("update_known_device").map { [$0["action"].text, $0["tag"].text] } == [["oneTimeCode", nil], [nil, "Family"]])
        try await session.transfers.send([file("a.txt")], to: pc.peer)
        try await until("sent") { !self.core.callsTo("send_resumable_file").isEmpty }
        #expect(core.callsTo("send_resumable_file").map { $0["route"].text } == ["known"])

        core.answer("known_devices", "[]")
        try await known.forget(pc)
        #expect(known.devices.isEmpty && core.callsTo("delete_known_device").map { $0["knownDeviceId"].text } == ["pc"])
        core.answer("known_devices", #"[{"knownDeviceId":"old","action":"deny"}]"#)
        core.emit("known-devices-changed")
        try await until("older entry") { known.devices.map(\.rule) == [.oneTimeCode] && known.devices[0].remoteRule == nil }

        core.emit("core-offline")
        try await until("offline") { known.devices.isEmpty }
    }

    @Test func copiedTextReachesTheGroupOnlyWhenTheUserWantsThat() async throws {
        let session = try await connect()
        try await session.joinGroup("one two")
        core.emit("devices-updated", macIsOnline)
        try await until("device list") { session.peers.count == 1 }
        try await session.remember(SharedContent(text: "off"))
        try await session.changeSettings { $0.sharesCopies = true }
        try await session.remember(SharedContent(text: "secret", isSensitive: true))
        try await session.remember(SharedContent(text: "hello"))
        try await session.remember(SharedContent(text: "hello"))
        core.emit("clipboard-update", #"{"text":"from Mac","from":{"deviceName":"Mac"}}"#)
        try await until("received") { self.titles(session).contains("from Mac") }
        // The text of the group does not go back to it.
        try await session.remember(SharedContent(text: "from Mac"))
        try await settle()
        #expect(core.callsTo("send_text_to_group").map { $0["text"].text } == ["hello"])
    }

    @Test func copiedTextWaitsAMomentForTheConnection() async throws {
        let session = try await open()
        try await session.changeSettings { $0.sharesCopies = true }
        try await session.remember(SharedContent(text: "hello"))
        try await session.connect(server)
        try await session.joinGroup("one two")
        #expect(core.callsTo("send_text_to_group").isEmpty)
        core.emit("devices-updated", macIsOnline)
        try await until("sent") { self.core.callsTo("send_text_to_group").count == 1 }

        core.emit("devices-updated", #"{"devices":[]}"#)
        try await until("alone") { session.peers.isEmpty }
        try await session.remember(SharedContent(text: "too old"))
        clock.advance(60)
        core.emit("devices-updated", macIsOnline)
        try await until("back") { session.peers.count == 1 }
        try await settle()
        #expect(core.callsTo("send_text_to_group").count == 1)
        // It never arrived, so the user can copy it again. The same holds after a failure.
        core.fail("send_text_to_group", "timeout")
        try await session.remember(SharedContent(text: "too old"))
        try await until("failure") { self.notices.contains("why") }
        core.answer("send_text_to_group")
        try await session.remember(SharedContent(text: "too old"))
        try await until("sent again") { self.core.callsTo("send_text_to_group").count == 3 }
    }

    @Test func receivedTextIsCopiedUnlessTheUserTurnedThatOff() async throws {
        let session = try await connect()
        var copied: [String] = []
        session.onCopy { copied.append($0.title) }
        core.emit("clipboard-update", #"{"text":"one","from":{"deviceName":"Mac"}}"#)
        try await until("copied") { copied == ["one"] }
        #expect(notices.last == "Received text from Mac. It is ready to paste.")
        try await session.changeSettings { $0.copiesReceived = false }
        core.emit("clipboard-update", #"{"text":"two","from":{"deviceName":"Mac"}}"#)
        try await until("received") { self.notices.last == "Received text from Mac. Select it to copy." }
        #expect(copied == ["one"] && titles(session) == ["two", "one"])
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
        core.fail("send_resumable_file", "disconnected")
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: Peer(id: "mac", name: "Mac", platform: "macos", isOnline: true))
        try await until("interruption") { session.transfers.running.isEmpty && session.transfers.jobs.count == 1 }
        try await session.connect("https://other.example")
        session.setAppVisible(false)
        #expect(session.need.work.isEmpty && session.transfers.jobs.count == 1)
    }

    @Test func phoneRestsWhileNobodyNeedsItAndReturnsWithTheUser() async throws {
        let session = try await connect()
        try await session.joinGroup("one two")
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
        try await until("return") { session.state == .online && session.pairingCode == "one two" }
        #expect(session.settings.autoConnect)
    }

    @Test func runningTransferUsesTheBackgroundTimeAndContinuesAfterThePause() async throws {
        let answer = Later()
        core.answer("send_resumable_file") { _ in try await answer.wait() }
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

        core.answer("send_resumable_file")
        session.setAppVisible(true)
        try await until("sent") { session.transfers.jobs.isEmpty }
        #expect(core.callsTo("send_resumable_file").map { $0["transferId"].text } == [id, id])
    }

    @Test func oldTransferAsksWhenTheUserReturnsAfterALongPause() async throws {
        core.fail("send_resumable_file", "disconnected")
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        session.setAppVisible(false)
        await session.pause()
        clock.advance(3600)
        session.setAppVisible(true)
        #expect(session.transfers.jobs[0].problem != nil)
        try await until("return") { session.state == .online }
        try await settle()
        #expect(core.callsTo("send_resumable_file").count == 1)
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
        core.answer("send_resumable_file") { if $0["name"].text == "a.txt" { throw FakeCore.failure("rejected", "declined") } else { .null } }
        try await session.transfers.send([file("a.txt"), file("b.txt")], to: mac)
        try await until("second file") { self.notices.contains("Mac received b.txt.") }
        let stopped = session.transfers.jobs[0]
        #expect(session.transfers.jobs.count == 1 && stopped.name == "a.txt" && stopped.problem == "why")
        #expect(core.callsTo("send_resumable_file")[0]["transferId"].text != stopped.id)

        core.answer("send_resumable_file")
        session.transfers.retry()
        try await until("retry") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        #expect(core.callsTo("send_resumable_file").last?["transferId"].text == stopped.id)
    }

    @Test func fileIsSentFromAPrivateCopy() async throws {
        let answer = Later()
        core.answer("send_resumable_file") { _ in try await answer.wait() }
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try FileManager.default.removeItem(at: folder["a.txt"])
        try await until("start") { !self.core.callsTo("send_resumable_file").isEmpty }
        let path = try #require(core.callsTo("send_resumable_file")[0]["path"].text)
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
        #expect(session.transfers.jobs.isEmpty && !session.transfers.isPreparing && core.callsTo("send_resumable_file").isEmpty)
    }

    @Test func unsavedTransferNeverReachesTheRelay() async throws {
        let session = try await connect()
        // A folder in place of the temporary file makes the list impossible to save.
        try FileManager.default.createDirectory(at: folder["data/transfers.enc.tmp"], withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await session.transfers.send([self.file("a.txt")], to: self.mac) }
        try await until("cleaned up") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        session.tick()
        try await settle()
        #expect(core.callsTo("send_resumable_file").isEmpty)
    }

    @Test func recentTransferContinuesByItselfAfterARestartAndAnOldOneAsks() async throws {
        core.fail("send_resumable_file", "disconnected")
        var session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try await until("interruption") { session.transfers.running.isEmpty && !self.core.callsTo("send_resumable_file").isEmpty }
        let id = session.transfers.jobs[0].id
        await session.close()

        core = FakeCore()
        core.fail("send_resumable_file", "disconnected")
        session = try await open()
        try await until("same ID") { self.core.callsTo("send_resumable_file").map { $0["transferId"].text } == [id] }
        try await until("interruption") { session.transfers.running.isEmpty }
        await session.close()

        clock.advance(3600)
        core = FakeCore()
        session = try await open()
        try await until("connection") { session.state == .online }
        try await settle()
        #expect(session.transfers.jobs[0].problem != nil && core.callsTo("send_resumable_file").isEmpty)
        session.transfers.retry([id])
        try await until("retry") { session.transfers.jobs.isEmpty }
        #expect(core.callsTo("send_resumable_file").map { $0["transferId"].text } == [id])
    }

    @Test func transferContinuesAfterIosMovedTheFolderOfTheApp() async throws {
        core.fail("send_resumable_file", "disconnected")
        let old = try await connect()
        try await old.transfers.send([file("a.txt")], to: mac)
        try await until("interruption") { old.transfers.running.isEmpty && !self.core.callsTo("send_resumable_file").isEmpty }
        await old.close()
        try FileManager.default.moveItem(at: folder["data"], to: folder["moved"])

        core = FakeCore()
        let session = try await RelaySession.open(folder: folder["moved"], deviceName: "iPhone", secrets: secrets, files: files, core: core, clock: clock) { Data(count: 32) }
        session.setAppVisible(true)
        try await until("sent") { session.transfers.jobs.isEmpty }
        #expect(core.callsTo("send_resumable_file")[0]["path"].text?.hasPrefix(folder["moved"].path) == true)
    }

    @Test func outagePausesNewAttemptsForAMoment() async throws {
        core.fail("send_resumable_file", "transport")
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        try await until("failure") { !self.core.callsTo("send_resumable_file").isEmpty && session.transfers.running.isEmpty }
        core.answer("send_resumable_file")
        session.tick()
        try await settle()
        #expect(session.transfers.jobs.count == 1)
        clock.advance(5)
        session.tick()
        try await until("next attempt") { session.transfers.jobs.isEmpty }
    }

    @Test func withdrawnOfferDisappearsAndAnUnknownOneDoesNotHideTheOthers() async throws {
        let session = try await connect()
        listOffers(offer(1), offer(2, route: "new-route"), offer(3))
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
        // The offer reaches the core exactly as it came.
        #expect(try core.callsTo("receive_resumable_file")[0]["offer"] == JSON(parsing: offer(1, "../.hidden")))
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
        #expect(core.callsTo("receive_resumable_file").count == 1)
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
        listOffers(offer(2, "b.txt"), offer(3, TransferJob.bundleName), offer(4, "c.txt", sender: "laptop"))
        try await until("second file") { self.titles(session).count == 2 }
        #expect(session.transfers.offers.map(\.id) == [uuid(3), uuid(4)])
    }

    @Test func acceptAllEndsWhenItsFileCannotBeAccepted() async throws {
        receiveFiles()
        let session = try await connect()
        try await receive(session, offer(1), all: true)
        try await until("first file") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
        let blocked = folder["data/transfers.enc.tmp"]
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
        core.fail("receive_resumable_file", "io")
        let session = try await connect()
        try await receive(session, offer(1))
        try await until("failure") { session.transfers.jobs.first?.problem != nil }
        session.transfers.cancel(uuid(1))
        try await until("relay informed") { self.core.callsTo("discard_resumable").map { $0["transferId"].text } == [self.uuid(1)] }
        try await until("cleaned up") { session.transfers.jobs.isEmpty && self.workFolders.isEmpty }
    }

    @Test func runningTransferIsCancelledThroughTheCore() async throws {
        let answer = Later()
        core.answer("send_resumable_file") { _ in try await answer.wait() }
        let session = try await connect()
        try await session.transfers.send([file("a.txt")], to: mac)
        let id = session.transfers.jobs[0].id
        session.transfers.discard([id])
        session.transfers.cancel(id)
        #expect(core.cancelled == [id] && session.transfers.jobs.count == 1)
        answer.fail("rejected", "cancelled")
        try await until("cancelled") { session.transfers.jobs.isEmpty }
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

        core.answer("generate_pairing_code", #"{"pairingCode":"one two"}"#)
        try await session.createGroup()
        try await session.leaveGroup()
        #expect(session.pairingCode == nil && recent(session) == expected)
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
        core.answer("send_resumable_file") { _ in try await answer.wait() }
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

        core.fail("receive_resumable_file", "rejected", "expired")
        try await receive(session, offer(1))
        try await until("ended by the relay") { session.transfers.recent.count == 1 }
        core.fail("receive_resumable_file", "delivery_unknown")
        try await receive(session, offer(2, TransferJob.bundleName))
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
        core.fail("send_resumable_file", "rejected", "declined")
        try await session.transfers.send([file("a.txt")], to: mac)
        // It waits for Retry under a new ID.
        try await until("held") { session.transfers.jobs.first?.problem != nil }
        listOffers(offer(1))
        try await until("offer") { session.transfers.offers.count == 1 }
        try await session.transfers.reject(session.transfers.offers[0])
        core.answer("create_one_time_file", #"{"code":"123456","validitySeconds":60}"#)
        try await session.codes.share([file("b.txt")])
        session.codes.cancel()
        #expect(session.transfers.recent.isEmpty && session.transfers.jobs.count == 1)

        core.answer("send_resumable_file")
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

    @Test func textIsConfirmedOnlyAfterItIsSaved() async throws {
        core.answer("claim_one_time_transfer", #"{"text":"hello","senderDeviceName":"Mac"}"#)
        var savedAtConfirmation = -1
        core.answer("confirm_one_time_text") { [folder] _ in
            savedAtConfirmation = folder.list("data/entries").count
            return .null
        }
        let session = try await connect()
        try await session.codes.claim("123 456")
        #expect(savedAtConfirmation == 1 && titles(session) == ["hello"] && session.history.current.entries[0].origin == "Mac")
        await #expect(throws: SessionError.self) { try await session.codes.claim("12345") }

        // A file in place of the folder makes every later write fail.
        try FileManager.default.removeItem(at: folder["data/entries"])
        _ = folder.write("data/entries")
        core.answer("claim_one_time_transfer", #"{"text":"lost?","senderDeviceName":"Mac"}"#)
        await #expect(throws: (any Error).self) { try await session.codes.claim("123456") }
        #expect(core.callsTo("confirm_one_time_text").count == 1)
    }

    @Test func enteredCodeApprovesItsFile() async throws {
        receiveFiles()
        core.answer("claim_one_time_transfer", #"{"creatorDeviceId":"laptop","senderDeviceName":"Laptop"}"#)
        let session = try await connect()
        try await session.codes.claim("123456")
        session.setAppVisible(false)
        #expect(session.need.work == [.oneTimeCode])
        listOffers(offer(1, sender: "laptop", route: "one-time"), offer(2, "b.txt", sender: "laptop", route: "one-time"))
        try await until("file by code") { self.titles(session) == ["a.txt"] }
        #expect(session.transfers.offers.map(\.id) == [uuid(2)])
    }

    @Test func lostClaimEventIsFoundAfterAReconnection() async throws {
        core.answer("create_one_time_file", #"{"code":"123456","validitySeconds":60}"#)
        core.answer("one_time_status", #"{"code":"123456"}"#)
        let session = try await connect()
        try await session.codes.share([file("a.txt")])
        await #expect(throws: SessionError.self) { try await session.codes.share([self.file("b.txt")]) }
        #expect(session.codes.share?.code == "123456" && session.codes.share?.expires == clock.now + 60)

        core.answer("one_time_status", #"{"code":"123456","receiverDeviceId":"laptop","receiverDeviceName":"Laptop"}"#)
        core.emit("core-resync", #"{"cause":"reconnected","membership":"none"}"#)
        try await until("sent by code") { self.notices.contains("Laptop received a.txt.") }
        let sent = core.callsTo("send_resumable_file")
        #expect(sent.count == 1 && ["route", "oneTimeCode", "targetDeviceId"].map { sent[0][$0].text } == ["one-time", "123456", "laptop"])
        #expect(session.codes.share == nil)
    }

    @Test func codeEndsAfterItsTime() async throws {
        core.answer("create_one_time_file", #"{"code":"123456","validitySeconds":60}"#)
        core.fail("one_time_status", "rejected", "unavailable")
        let session = try await connect()
        try await session.codes.share([file("a.txt")])
        clock.advance(62)
        session.tick()
        try await settle()
        #expect(session.codes.share != nil)
        clock.advance(2)
        session.tick()
        try await until("expiry") { session.codes.share == nil && self.workFolders.isEmpty }
    }

    @Test func textOfferIsOverAfterTheAnswer() async throws {
        let session = try await connect()
        core.emit("clipboard-incoming", #"{"clipboardTransferId":"1","text":"hi","from":{"deviceName":"Mac"}}"#)
        try await until("text offer") { session.textOffer == TextOffer(id: "1", text: "hi", senderName: "Mac") }
        session.setAppVisible(false)
        #expect(session.need.work == [.offer])
        session.setAppVisible(true)
        core.fail("clipboard_accept", "rejected")
        await #expect(throws: CoreFailure.self) { try await session.answerText(accept: true) }
        #expect(session.textOffer == nil)
        core.emit("clipboard-update", #"{"text":"hi","from":{"deviceName":"Mac"}}"#)
        try await until("text") { session.history.current.entries.map(\.origin) == ["Mac"] }

        core.emit("clipboard-incoming", #"{"clipboardTransferId":"2","text":"hi","from":{"deviceName":"Mac"}}"#)
        try await until("second offer") { session.textOffer != nil }
        clock.advance(120)
        session.tick()
        #expect(session.textOffer == nil)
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
        #expect(Set(core.callsTo("send_resumable_file").map { $0["name"].text }) == ["0", "1", TransferJob.bundleName])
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
