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

    /// One installation of the app. It keeps its data and secrets when the app starts again.
    @MainActor
    private final class Device {
        let name: String
        let files: TestFiles
        private let folder: TemporaryFolder
        private let secrets = MemorySecrets()
        private var ticks: Task<Void, Never>?
        private(set) var session: RelaySession!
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
        /// The one known device.
        var known: KnownDevice? { session.known.devices.first }
        func peer(_ name: String) throws -> Peer { try #require(session.peers.first { $0.name == name }) }

        func start(_ address: String) async throws {
            let session = try await RelaySession.open(folder: folder[name], deviceName: name, secrets: secrets, files: files)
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
        try await enter(b, a)
        try await wait("devices see each other") { [a, b].allSatisfy { $0.session.peers.contains(where: \.isOnline) } }
        return (a, b)
    }

    /// `new` enters the code of the group, and `member` accepts it.
    private func enter(_ new: Device, _ member: Device) async throws {
        #expect(try await !new.session.joinGroup(#require(member.session.pairingCode)))
        try await wait("request") { member.session.joinRequests.count == 1 }
        #expect(member.session.joinRequests[0].name == new.name)
        try await member.session.answerJoin(member.session.joinRequests[0], accept: true)
        try await wait("group") { new.session.pairingCode == member.session.pairingCode && new.session.joining == nil && member.session.joinRequests.isEmpty }
    }

    /// Two devices without a group that saved each other after a one-time code.
    private func startKnownPair() async throws -> (Device, Device) {
        let a = try await start("a"), b = try await start("b")
        try await a.session.codes.share(ClipEntry(text: "hello", origin: "", now: Date()).outgoing)
        try await b.session.codes.claim(#require(a.session.codes.share).code)
        try await wait("contacts") { [a, b].allSatisfy { $0.isIdle && $0.session.known.contacts.count == 1 } }
        for device in [a, b] { try await device.session.known.save(device.session.known.contacts[0]) }
        try await wait("known devices") { [a, b].allSatisfy { $0.known?.isReachable == true && $0.known?.isOnline == true && $0.session.known.contacts.isEmpty } }
        return (a, b)
    }

    private func finish() async { for device in devices { await device.quit() } }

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
        #expect(a.session.pairingCode == b.session.pairingCode && b.session.pairingCode != nil)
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
        try await a.session.codes.share(ClipEntry(text: "by code", origin: "", now: Date()).outgoing)
        try await b.session.codes.claim(#require(a.session.codes.share).code)
        try await wait("clipboard by code") { b.titles.contains("by code") && a.isIdle && b.isIdle }
        #expect(a.session.codes.share == nil)

        try await b.session.codes.share([outgoing(randomFile("file.bin", 300_000))])
        try await a.session.codes.claim(#require(b.session.codes.share).code)
        try await wait("file by code") { a.titles.contains("file.bin") && b.isIdle }
        await #expect(throws: CoreFailure.self) { try await a.session.codes.claim("000000") }
        await finish()
    }

    @Test func knownDeviceDecidesHowItReceives() async throws {
        let (a, b) = try await startKnownPair()
        let peer = try #require(a.known).peer
        try await a.transfers.send([outgoing(randomFile("asked.bin", 1_000))], to: peer)
        try await b.transfers.accept(b.offer())
        try await wait("accepted file") { b.titles.contains("asked.bin") && a.isIdle && b.isIdle }
        try await b.session.known.setRule(.allow, of: #require(b.known))
        try await b.session.known.setTag("Family", of: #require(b.known))
        try await wait("rule") { a.known?.remoteRule == .allow && b.known?.tag == "Family" }
        try await a.transfers.send([outgoing(randomFile("allowed.bin", 1_000))], to: peer)
        try await wait("file without a question") { b.titles.contains("allowed.bin") && a.isIdle && b.isIdle }

        try await b.session.known.setRule(.oneTimeCode, of: #require(b.known))
        try await wait("code only") { a.known?.isReachable == false }
        try await a.transfers.send([outgoing(randomFile("refused.bin", 1_000))], to: peer)
        try await wait("refusal") { a.transfers.jobs.first?.problem != nil }
        #expect(b.transfers.offers.isEmpty)
        try await b.session.known.forget(#require(b.known))
        try await wait("forgotten") { b.known == nil && a.known?.remoteRule == nil }
        await finish()
    }

    @Test func declinedAndCancelledRequestsEnd() async throws {
        let a = try await start("a"), b = try await start("b")
        try await a.session.createGroup()
        let code = try #require(a.session.pairingCode)
        #expect(try await !b.session.joinGroup(code))
        try await wait("request") { a.session.joinRequests.count == 1 }
        try await a.session.answerJoin(a.session.joinRequests[0], accept: false)
        try await wait("refusal") { b.session.joining == nil && b.notices.contains { $0.contains("did not accept") } }
        #expect(try await !b.session.joinGroup(code))
        try await wait("second request") { a.session.joinRequests.count == 1 }
        try await b.session.cancelJoin()
        try await wait("withdrawal") { a.session.joinRequests.isEmpty }
        #expect(b.session.joining == nil && b.session.pairingCode == nil)
        await finish()
    }

    /// The app of the new phone ends before a member answers.
    @Test func acceptedPhoneJoinsAfterItsRestart() async throws {
        let a = try await start("a"), b = try await start("b")
        try await a.session.createGroup()
        #expect(try await !b.session.joinGroup(#require(a.session.pairingCode)))
        try await wait("request") { a.session.joinRequests.count == 1 }
        await b.quit()
        try await a.session.answerJoin(a.session.joinRequests[0], accept: true)
        try await b.start(relay.address)
        try await wait("group") { b.session.pairingCode == a.session.pairingCode && a.session.peers.contains(where: \.isOnline) }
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
        await finish()
    }

    @Test func groupSurvivesADisconnectionAndANewName() async throws {
        let (a, b) = try await startPair()
        let group = b.session.pairingCode
        try await b.session.rename("Kitchen")
        try await wait("new name") { a.session.peers.map(\.name) == ["Kitchen"] }
        try await b.session.disconnect()
        try await wait("b offline") { !a.session.peers.contains(where: \.isOnline) }
        try await b.session.connect(relay.address)
        #expect(b.session.pairingCode == group)
        try await wait("b online") { a.session.peers.contains { $0.isOnline && $0.name == "Kitchen" } }
        await finish()
    }

    @Test func removedDeviceLosesItsGroup() async throws {
        let (a, b) = try await startPair()
        let old = a.session.pairingCode
        try await a.session.removeDevice(a.peer("b"))
        #expect(a.session.peers.isEmpty)
        try await wait("removal") { b.session.pairingCode == nil && b.notices.contains { $0.contains("no longer in the group") } }
        // It can come back with the same code, and a member decides again.
        // The relay makes it sign in again first.
        try await wait("b online") { b.session.state == .online }
        try await enter(b, a)
        #expect(b.session.pairingCode == old)
        try await a.session.leaveGroup()
        #expect(a.session.pairingCode == nil)
        try await a.session.createGroup()
        #expect(a.session.pairingCode != old)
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
