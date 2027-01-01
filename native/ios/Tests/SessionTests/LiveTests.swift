#if os(Linux) || os(macOS)
import Domain
import Foundation
import SessionTesting
import Testing
@testable import Session

private let relayProgram = ProcessInfo.processInfo.environment["SENDCOPY_TEST_BACKEND"]

/// Sessions with the real Rust core and a real relay. Run them with `test.sh`.
@Suite(.enabled(if: relayProgram != nil, "SENDCOPY_TEST_BACKEND is not set."), .serialized)
@MainActor
final class LiveTests {
    private let folder = TemporaryFolder()
    private let relay: Relay
    private var devices: [Device] = []

    init() async throws {
        relay = Relay(folder)
        try await relay.start()
    }

    private final class Relay {
        private let folder: TemporaryFolder
        private let port = Int.random(in: 20_000..<60_000)
        private var process: Process?
        var address: String { "http://127.0.0.1:\(port)" }

        init(_ folder: TemporaryFolder) { self.folder = folder }
        deinit { process?.terminate() }

        @MainActor func start() async throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: relayProgram!)
            process.environment = ["HOST": "127.0.0.1", "PORT": "\(port)", "DB_PATH": folder["relay.db"].path]
            process.currentDirectoryURL = folder.root
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            self.process = process
            let port = port
            try await until("relay", seconds: 20) { answers(port) }
        }

        func stop() {
            process?.terminate()
            process?.waitUntilExit()
        }
    }

    /// Observe the real receiver's event without competing with its session for next_event.
    private final class ObservedCore: Core {
        let client: CoreClient
        let codes = Locked<[JSON]>([])
        init() throws { client = try CoreClient() }
        func connect(_ settings: ConnectionSettings) async throws { try await client.connect(settings) }
        func call(_ request: JSON, on lane: CoreLane) async throws -> JSON {
            let answer = try await client.call(request, on: lane)
            if request["op"].text == "next_event", answer["name"].text == "code" {
                codes.change { $0.append(answer["data"]) }
            }
            return answer
        }
        func cancel(_ transferId: String) -> Bool { client.cancel(transferId) }
        func progress() -> [String: RunProgress] { client.progress() }
        func close() { client.close() }
    }

    /// One installation of the app. It keeps its data and secrets when the app starts again.
    @MainActor
    private final class Device {
        let name: String
        let files: TestFiles
        private let folder: TemporaryFolder
        private let secrets = MemorySecrets()
        private var ticks: Task<Void, Never>?
        private(set) var session: RelaySession!
        private(set) var core: ObservedCore!
        private(set) var notices: [String] = []

        init(_ name: String, _ folder: TemporaryFolder) {
            self.name = name
            self.folder = folder
            files = TestFiles(folder["\(name)-documents"])
        }

        var transfers: TransferManager { session.transfers }
        var isIdle: Bool { transfers.jobs.isEmpty }
        var titles: [String] { session.history.current.entries.map(\.title) }
        var staging: [String] { folder.list("\(name)/staging") }
        var stage: Meeting.Stage? { session.meetings.current?.stage }
        /// The one known device.
        var known: KnownDevice? { session.known.devices.first }
        func peer(_ name: String) throws -> Peer { try #require(session.peers.first { $0.name == name }) }

        func start(_ address: String) async throws {
            let core = try ObservedCore()
            let session = try await RelaySession.open(folder: folder[name], deviceName: name, secrets: secrets, files: files, core: core)
            self.core = core
            self.session = session
            session.onNotice { [weak self] in self?.notices.append($0) }
            ticks = Task { while !Task.isCancelled { session.tick(); try? await Task.sleep(for: .milliseconds(50)) } }
            if !session.settings.autoConnect { try await session.connect(address) }
            session.setAppVisible(true)
            try await wait("\(name) online") { session.state == .online }
        }

        func quit() async {
            ticks?.cancel()
            await session.close()
        }

        func offer() async throws -> IncomingOffer {
            try await wait("offer") { !self.transfers.offers.isEmpty }
            return transfers.offers[0]
        }

        /// The app itself sends text only to the whole group.
        func sendText(_ text: String, to device: String) async throws -> String? {
            try await core.call(.request("send_text", ["deviceId": .string(device), "text": .string(text)]), on: .own)["state"].text
        }

        /// The core cannot read this.
        func damageState() throws { try Data("damaged".utf8).write(to: folder["\(name)/core/state.sealed"]) }
    }

    private static func wait(_ what: String, _ condition: @MainActor () -> Bool) async throws { try await until(what, seconds: 30, condition) }

    private func start(_ name: String) async throws -> Device {
        let device = Device(name, folder)
        devices.append(device)
        try await device.start(relay.address)
        return device
    }

    private func startPair() async throws -> (Device, Device) {
        let a = try await start("a"), b = try await start("b")
        try await a.session.createGroup()
        try await scan(b, a)
        return (a, b)
    }

    /// `new` scans the code of the group on `member`, and nobody has to do anything else.
    private func scan(_ new: Device, _ member: Device) async throws {
        try member.session.meetings.showGroup()
        try await wait("code") { member.session.meetings.groupCode != nil }
        try await new.session.meetings.enter(#require(member.session.meetings.groupCode).qr)
        try await wait("devices see each other") { [new, member].allSatisfy { $0.session.peers.contains(where: \.isOnline) && $0.session.meetings.current == nil } }
        try await wait("window closed") { !member.session.meetings.isShowingGroup }
    }

    /// The host types the number of the guest, and then the guest confirms.
    private func compareNumbers(_ guest: Device, _ host: Device) async throws {
        try await wait("number") { if case .showNumber = guest.stage { true } else { false } }
        guard case .showNumber(let number) = guest.stage else { throw DidNotHappen("number") }
        #expect(number.count == 6)
        try await wait("question for the number") { host.stage == .enterNumber(deviceName: guest.name) }
        try await host.session.meetings.enterNumber(number)
        #expect(host.stage == .finishing(afterNumber: true) || host.stage == nil)
        try await wait("last question") { guest.stage == .confirm }
        try await guest.session.meetings.confirmNumber()
        try await wait("end of the meeting") { guest.stage == nil && host.stage == nil }
    }

    /// Two devices without a group that saved each other after a one-time code.
    private func startKnownPair() async throws -> (Device, Device) {
        let a = try await start("a"), b = try await start("b")
        try await a.session.meetings.share(ClipEntry(text: "hello", origin: "", now: Date()).outgoing)
        try await b.session.meetings.enter(#require(a.session.meetings.share).qr)
        try await wait("content and contacts") { b.titles == ["hello"] && [a, b].allSatisfy { $0.isIdle && $0.session.known.contacts.count == 1 } }
        for device in [a, b] { try await device.session.known.save(device.session.known.contacts[0]) }
        try await wait("known devices") { [a, b].allSatisfy { $0.known?.isOnline == true && $0.session.known.contacts.isEmpty } }
        return (a, b)
    }

    private func finish() async { for device in devices { await device.quit() } }

    @Test func shortcutDeliversAVerificationCodeAfterAPause() async throws {
        let (phone, mac) = try await startPair()
        try await mac.core.call(.request("rename", ["deviceName": "Mac", "platform": "macos"]))
        try await wait("computer") { phone.session.computers.first?.isOnline == true }
        let target = try #require(phone.session.computers.first)
        try await mac.core.call(.request("allow_codes", ["deviceId": .string(try mac.peer("a").id), "allow": .bool(true)]))
        try await phone.session.changeSettings { $0.codeReceivers = [target.id] }
        phone.session.setAppVisible(false)
        await phone.session.pause()
        try await phone.session.sendVerificationCode(in: "Your order has shipped.")
        #expect(phone.session.state == .disconnected)
        try await phone.session.sendVerificationCode(in: "Doğrulama kodunuz: 571946. Kimseyle paylaşmayın.")
        try await wait("code received on the Mac") { !mac.core.codes.value.isEmpty }
        let received = try #require(mac.core.codes.value.first)
        #expect(received["code"].text == "571946")
        #expect(received["source"].text == "Shortcuts" && received["app"].text == "Shortcuts")
        #expect(!received.encoded.contains("Kimseyle"))
        let results = try await phone.session.sendTestCode()
        #expect(results.map(\.status) == [.received])
        try await wait("test code received on the Mac") { mac.core.codes.value.count == 2 }
        let test = try #require(mac.core.codes.value.last)
        #expect(test["code"].text == "482913" && test["source"].text == "Test code" && test["app"].text == "SendCopy")
        #expect(phone.titles.isEmpty && mac.titles.isEmpty)
        await finish()
    }

    private func randomFile(_ name: String, _ size: Int) -> URL {
        var generator = SystemRandomNumberGenerator()
        var data = Data(capacity: size + 8)
        while data.count < size { withUnsafeBytes(of: generator.next()) { data.append(contentsOf: $0) } }
        return folder.write("source/\(name)", data.prefix(size))
    }

    private func outgoing(_ file: URL) -> Outgoing { .file(SharedFile(url: file, name: file.lastPathComponent, isImage: false)) }
    private func received(_ device: Device, _ file: URL) throws -> Bool { try Data(contentsOf: device.files.folder.appendingPathComponent(file.lastPathComponent)) == Data(contentsOf: file) }

    @Test func filesAndClipboardContentArrive() async throws {
        let (a, b) = try await startPair()
        #expect(try a.peer("b").platform == "ios")
        // The last one is large enough for a direct connection.
        let files = [randomFile("one.bin", 700_000), randomFile("two.bin", 10), randomFile("three.bin", 6_000_000)]
        try await a.transfers.send(files.map(outgoing), to: a.peer("b"))
        try await wait("three files") { b.titles.count == 3 && a.isIdle && b.isIdle }
        for file in files { #expect(try received(b, file)) }

        // A received file can be sent again from the history.
        try await b.transfers.send(#require(b.session.history.current.entries.first { $0.title == "one.bin" }).outgoing, to: b.peer("a"))
        try await wait("file sent back") { a.titles == ["one.bin"] && b.isIdle }
        #expect(try received(a, files[0]))

        let clip = try #require(ClipEntry(created: Date(), origin: "b", parts: [.text("merhaba ✓"), ClipPart(.html, Data("<b>merhaba</b>".utf8))], files: []))
        try await b.transfers.send(clip.outgoing, to: b.peer("a"))
        try await wait("clipboard") { a.isIdle && b.isIdle && a.titles.contains("merhaba ✓") }
        #expect(a.session.history.current.entries[0].hasSameContent(as: clip))
        try await wait("work folders deleted") { a.staging.isEmpty && b.staging.isEmpty }
        await finish()
    }

    @Test func bothDevicesRememberATransfer() async throws {
        let (a, b) = try await startPair()
        try await a.transfers.send([outgoing(randomFile("one.bin", 10))], to: a.peer("b"))
        try await wait("records") { a.transfers.recent.count == 1 && b.transfers.recent.count == 1 }
        let sent = a.transfers.recent[0], received = b.transfers.recent[0]
        #expect(sent.direction == .send && sent.title == "one.bin" && sent.peerName == "b" && sent.result == .done && sent.note == nil)
        #expect(received.direction == .receive && received.title == "one.bin" && received.peerName == "a" && received.result == .done && received.note == nil)
        #expect(sent.id == received.id && a.isIdle && b.isIdle)
        await finish()
    }

    @Test func declinedAndCancelledTransfersEndOnBothDevices() async throws {
        let (a, b) = try await startKnownPair()
        try await a.transfers.send([outgoing(randomFile("one.bin", 10))], to: #require(a.known).peer)
        try await b.transfers.reject(b.offer())
        try await wait("declined") { a.transfers.jobs.first?.problem != nil }
        a.transfers.retry()
        _ = try await b.offer()
        a.transfers.cancel(a.transfers.jobs[0].id)
        try await wait("cancelled offer") { a.isIdle && b.transfers.offers.isEmpty }
        #expect(folder.list("b-documents").isEmpty)
        await finish()
    }

    @Test func transferContinuesAfterTheRelayAndTheAppRestart() async throws {
        let (a, b) = try await startPair()
        let file = randomFile("big.bin", 40_000_000)
        try await a.transfers.send([outgoing(file)], to: a.peer("b"))
        try await wait("part of the file") { b.transfers.progress.values.contains { $0.share > 0 && $0.share < 1 } }
        await b.quit()
        relay.stop()
        try await wait("outage") { a.session.state == .reconnecting }
        try await relay.start()
        try await b.start(relay.address)
        #expect(a.session.group?.words == b.session.group?.words && b.session.group != nil)
        // Nobody has to tap Retry, because the transfer is recent.
        try await wait("whole file") { a.isIdle && b.isIdle }
        #expect(try received(b, file) && folder.list("b-documents") == ["big.bin"])
        await finish()
    }

    /// iOS pauses the app of the receiver, and later the user returns.
    @Test func transferContinuesAfterAPause() async throws {
        let (a, b) = try await startPair()
        let file = randomFile("big.bin", 40_000_000)
        try await a.transfers.send([outgoing(file)], to: a.peer("b"))
        try await wait("part of the file") { b.transfers.progress.values.contains { $0.share > 0 && $0.share < 1 } }
        b.session.setAppVisible(false)
        await b.session.pause()
        try await wait("interruption") { b.transfers.running.isEmpty && b.session.state == .disconnected }
        #expect(b.transfers.jobs.map(\.problem) == [nil] && !b.isIdle)
        try await wait("b offline") { !a.session.peers.contains(where: \.isOnline) }
        b.session.setAppVisible(true)
        try await wait("whole file") { a.isIdle && b.isIdle }
        #expect(try received(b, file))
        await finish()
    }

    @Test func codeWorksWithoutAGroup() async throws {
        let a = try await start("a"), b = try await start("b")
        // Scanned, it needs no further step.
        try await a.session.meetings.share(ClipEntry(text: "by code", origin: "", now: Date()).outgoing)
        #expect(a.session.meetings.share?.qr.hasPrefix("SENDCOPY1:") == true)
        try await b.session.meetings.enter(#require(a.session.meetings.share).qr)
        try await wait("clipboard by code") { b.titles.contains("by code") && a.isIdle && b.isIdle }
        #expect(a.session.meetings.share == nil && b.transfers.offers.isEmpty && b.notices.contains("Connected to a. The content arrives now."))

        // Typed, it needs the number.
        let file = randomFile("file.bin", 300_000)
        try await b.session.meetings.share([outgoing(file)])
        try await a.session.meetings.enter(#require(b.session.meetings.share).code)
        try await compareNumbers(a, b)
        try await wait("file by code") { a.titles.contains("file.bin") && b.isIdle }
        #expect(try received(a, file))
        await #expect(throws: CoreFailure.self) { try await a.session.meetings.enter("000000") }
        #expect(a.stage == nil && a.session.group == nil)
        await finish()
    }

    /// The core connects a device with one other device for one file at a time.
    @Test func nextCodeWaitsUntilTheContentOfTheLastOneIsOnItsWay() async throws {
        let a = try await start("a"), b = try await start("b")
        try await a.session.meetings.share([outgoing(randomFile("one.bin", 10))])
        // Scanned with the core alone, so nobody takes the content.
        let guest = try CoreClient()
        try await guest.connect(ConnectionSettings(
            server: relay.address, folder: folder["guest"], seed: Seed.loadOrCreate(MemorySecrets(), generate: CoreClient.generateSeed), deviceName: "guest", reset: false
        ))
        try await guest.call(.request("enter_code", ["code": .string(#require(a.session.meetings.share).qr)]))
        try await wait("transfer") { a.transfers.jobs.first?.isOneTime == true }
        do {
            try await a.session.meetings.share([outgoing(randomFile("two.bin", 10))])
            Issue.record("The second code came too early.")
        } catch let failure as CoreFailure { #expect(failure.error.reason == "busy" && a.transfers.jobs.count == 1 && a.session.meetings.share == nil) }
        a.transfers.cancel(a.transfers.jobs[0].id)
        try await wait("end") { a.isIdle }
        try await a.session.meetings.share([outgoing(randomFile("three.bin", 10))])
        try await b.session.meetings.enter(#require(a.session.meetings.share).qr)
        try await wait("next file") { b.titles == ["three.bin"] && a.isIdle }
        guest.close()
        await finish()
    }

    @Test func wrongNumberEndsTheMeetingAndTheCode() async throws {
        let a = try await start("a"), b = try await start("b")
        try await a.session.meetings.share([outgoing(randomFile("file.bin", 10))])
        try await b.session.meetings.enter(#require(a.session.meetings.share).code)
        try await wait("question for the number") { a.stage == .enterNumber(deviceName: "b") }
        guard case .showNumber(let number) = b.stage else { throw DidNotHappen("number") }
        await #expect(throws: CoreFailure.self) { try await a.session.meetings.enterNumber(number == "111111" ? "222222" : "111111") }
        try await wait("end") { a.stage == nil && b.stage == nil && a.session.meetings.share == nil && a.staging.isEmpty }
        #expect(a.notices.contains { $0.contains("not the same") } && !b.notices.isEmpty && b.titles.isEmpty && a.session.known.contacts.isEmpty)
        await finish()
    }

    @Test func knownDeviceDecidesHowItReceives() async throws {
        let (a, b) = try await startKnownPair()
        let peer = try #require(a.known).peer
        try await a.transfers.send([outgoing(randomFile("asked.bin", 1_000))], to: peer)
        let offer = try await b.offer()
        #expect(offer.needsApproval && b.titles == ["hello"])
        try await b.transfers.accept(offer)
        try await wait("accepted file") { b.titles.contains("asked.bin") && a.isIdle && b.isIdle }
        #expect(try await a.sendText("asked text", to: peer.id) == "waiting")
        try await wait("text") { b.session.textOffers.map(\.text) == ["asked text"] }
        #expect(!b.titles.contains("asked text"))
        try await b.session.answerText(b.session.textOffers[0], accept: true)
        #expect(b.titles.first == "asked text" && b.session.history.current.entries[0].origin == "a")

        try await b.session.known.setRule(.allow, of: #require(b.known))
        try await b.session.known.setTag("Family", of: #require(b.known))
        #expect(b.known?.rule == .allow && b.known?.tag == "Family")
        try await a.transfers.send([outgoing(randomFile("allowed.bin", 1_000))], to: peer)
        try await wait("file without a question") { b.titles.contains("allowed.bin") && a.isIdle && b.isIdle }
        #expect(try await a.sendText("allowed text", to: peer.id) == "received")
        try await wait("text without a question") { b.titles.first == "allowed text" }

        // The other device cannot see the reason.
        try await b.session.known.setRule(.deny, of: #require(b.known))
        try await wait("code only") { a.known?.isOnline == false }
        try await a.transfers.send([outgoing(randomFile("refused.bin", 1_000))], to: peer)
        try await wait("refusal") { a.transfers.jobs.first?.problem != nil }
        #expect(b.transfers.offers.isEmpty)
        try await b.session.known.forget(#require(b.known))
        #expect(b.known == nil && a.known != nil)
        await finish()
    }

    @Test func typedWordsNeedTheNumber() async throws {
        let a = try await start("a"), b = try await start("b")
        try await a.session.createGroup()
        let words = try #require(a.session.group?.words)
        try await b.session.meetings.enter(words)
        #expect(b.session.meetings.current == Meeting(purpose: .join, role: .guest, stage: .waiting))
        try await wait("request") { a.session.meetings.requests.count == 1 }
        try await a.session.meetings.open(a.session.meetings.requests[0])
        try await compareNumbers(b, a)
        try await wait("group") { [a, b].allSatisfy { $0.session.peers.contains(where: \.isOnline) } }
        #expect(a.session.newcomers.map(\.name) == ["b"] && a.session.newcomers[0].addedBy == nil && a.session.meetings.requests.isEmpty)
        #expect(b.notices.contains("This device is now in a group with a."))
        let file = randomFile("one.bin", 700_000)
        try await a.transfers.send([outgoing(file)], to: a.peer("b"))
        try await b.transfers.send(ClipEntry(text: "back", origin: "", now: Date()).outgoing, to: b.peer("a"))
        try await wait("both ways") { b.titles == ["one.bin"] && a.titles == ["back"] && a.isIdle && b.isIdle }
        #expect(try received(b, file))
        await finish()
    }

    @Test func declinedAndCancelledRequestsEnd() async throws {
        let a = try await start("a"), b = try await start("b")
        try await a.session.createGroup()
        let words = try #require(a.session.group?.words)
        try await b.session.meetings.enter(words)
        try await wait("request") { a.session.meetings.requests.count == 1 }
        try await a.session.meetings.decline(a.session.meetings.requests[0])
        try await wait("refusal") { b.stage == nil && b.notices.contains("The other device declined.") }
        try await b.session.meetings.enter(words)
        try await wait("second request") { a.session.meetings.requests.count == 1 }
        let before = b.notices.count
        try await b.session.meetings.cancel()
        try await wait("withdrawal") { a.session.meetings.requests.isEmpty && b.stage == nil }
        #expect(b.notices.count == before && b.session.group == nil)
        await finish()
    }

    /// iOS pauses the app of the new phone before a member answers.
    @Test func requestEndsWithThePauseAndCanBeMadeAgain() async throws {
        let a = try await start("a"), b = try await start("b")
        try await a.session.createGroup()
        let words = try #require(a.session.group?.words)
        try await b.session.meetings.enter(words)
        try await wait("request") { a.session.meetings.requests.count == 1 }
        b.session.setAppVisible(false)
        await b.session.pause()
        try await wait("end of the request") { a.session.meetings.requests.isEmpty }
        b.session.setAppVisible(true)
        try await wait("return") { b.session.state == .online }
        #expect(b.stage == nil)
        try await b.session.meetings.enter(words)
        try await wait("new request") { a.session.meetings.requests.count == 1 }
        await finish()
    }

    @Test func damagedKeysLeadToANewDevice() async throws {
        let (a, b) = try await startPair()
        try await b.session.history.keep(ClipEntry(text: "mine", origin: "", now: Date()))
        try await b.session.disconnect()
        try b.damageState()
        await #expect(throws: CoreFailure.self) { try await b.session.connect(self.relay.address) }
        #expect(b.session.isStateDamaged && b.session.state == .disconnected)
        try await b.session.startAgain()
        #expect(b.session.state == .online && !b.session.isStateDamaged && b.session.group == nil && b.titles == ["mine"])
        // It is another device for the group.
        try await scan(b, a)
        #expect(a.session.peers.count == 2 && a.session.peers.filter(\.isOnline).count == 1)
        await finish()
    }

    @Test func copiedTextReachesTheGroup() async throws {
        let (a, b) = try await startPair()
        try await a.session.changeSettings { $0.sharesCopies = true }
        try await b.session.changeSettings { $0.sharesCopies = true }
        try await a.session.remember(SharedContent(text: "copied"))
        try await wait("text") { b.titles.contains("copied") }
        #expect(b.session.history.current.entries[0].origin == "a")
        // It does not come back when the other device puts it on its clipboard.
        try await b.session.remember(SharedContent(text: "copied"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(a.titles.count == 1)
        try await b.session.remember(SharedContent(text: "answer"))
        try await wait("answer") { a.titles.first == "answer" && b.notices.contains("Copied text sent to your group.") }
        await finish()
    }

    @Test func groupSurvivesADisconnectionARestartAndANewName() async throws {
        let (a, b) = try await startPair()
        let words = b.session.group?.words
        try await b.session.rename("Kitchen")
        try await wait("new name") { a.session.peers.map(\.name) == ["Kitchen"] }
        try await b.session.disconnect()
        try await wait("b offline") { !a.session.peers.contains(where: \.isOnline) }
        try await b.session.connect(relay.address)
        #expect(b.session.group?.words == words && words != nil)
        try await wait("b online") { a.session.peers.contains { $0.isOnline && $0.name == "Kitchen" } }
        await b.quit()
        try await b.start(relay.address)
        #expect(b.session.group?.words == words && b.session.peers.map(\.name) == ["a"])
        await finish()
    }

    @Test func removedDeviceLosesItsGroup() async throws {
        let (a, b) = try await startPair()
        let old = a.session.group?.words
        try await a.session.removeDevice(a.peer("b"))
        #expect(a.session.peers.isEmpty)
        try await wait("removal") { b.session.group == nil && b.notices.contains("a removed this device from the group.") }
        // The old words are worthless.
        try await wait("new words") { a.session.group?.words != nil && a.session.group?.words != old }
        await #expect(throws: CoreFailure.self) { try await b.session.meetings.enter(old!) }
        try await scan(b, a)
        try await b.session.leaveGroup()
        #expect(b.session.group == nil)
        try await wait("b left") { a.session.peers.isEmpty }
        try await a.session.forgetGroup()
        #expect(a.session.group == nil)
        await finish()
    }

    @Test func addedDeviceIsAnnouncedAndCanBeTakenBack() async throws {
        let (a, b) = try await startPair()
        #expect(a.session.newcomers.map(\.name) == ["b"] && b.session.newcomers.isEmpty)
        let c = try await start("c")
        try await scan(c, b)
        try await wait("cards") { a.session.newcomers.contains { $0.name == "c" && $0.addedBy == "b" } && b.session.newcomers.contains { $0.name == "c" && $0.addedBy == nil } }
        try await b.session.undoJoin(#require(b.session.newcomers.first))
        try await wait("undone") { c.session.group == nil && [a, b].allSatisfy { $0.session.peers.count == 1 && !$0.session.newcomers.contains { $0.name == "c" } } }
        await finish()
    }

    private func wait(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        do { try await Self.wait(what, condition) } catch {
            print(devices.map(\.notices))
            throw error
        }
    }
}

/// Whether something listens on this port of the computer.
private func answers(_ port: Int) -> Bool {
    #if os(Linux)
    let stream = Int32(SOCK_STREAM.rawValue)
    #else
    let stream = SOCK_STREAM
    #endif
    let handle = socket(AF_INET, stream, 0)
    defer { close(handle) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(port).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
}
#endif
