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
        let model = try await connect()
        type("one two three four", model)
        model.devices.joinGroup()
        core.emit("devices-updated", #"{"devices":[\#(device("mac", "Mac", "macos", true)),\#(device("pc", "PC", "windows", false))]}"#)
        try await until("devices") { self.peers(model).count == 2 && model.activity.current == nil }
        return model
    }

    private func type(_ code: String, _ model: AppModel) { _ = model.devices.typeWord(code, in: 0) }
    private func isMember(_ model: AppModel) -> Bool { if case .member = model.devices.group { true } else { false } }
    private func peers(_ model: AppModel) -> [PeerRow] { if case .member(let peers) = model.devices.group { peers } else { [] } }
    private func device(_ id: String, _ name: String, _ platform: String, _ isOnline: Bool) -> String {
        #"{"deviceId":"\#(id)","deviceName":"\#(name)","platform":"\#(platform)","isConnected":\#(isOnline)}"#
    }

    private func uuid(_ id: Int) -> String { "00000000-0000-0000-0000-00000000000\(id)" }
    private func offer(_ id: Int, _ name: String = "a.txt", route: String = "paired") -> String {
        #"{"transferId":"\#(uuid(id))","fileName":"\#(name)","fileSize":1536,"senderDeviceId":"mac","senderDeviceName":"Mac","route":"\#(route)"}"#
    }

    private func listOffers(_ offers: String...) {
        core.answer("pending_offers", "[\(offers.joined(separator: ","))]")
        core.emit("transfer-v2-offers")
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

    @Test func firstStartAsksOnlyForTheRelayAndLeadsToPairing() async throws {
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
        // Without its group the phone must not look connected.
        core.fail("reattach", "timeout")
        model.devices.connect()
        try await until("next attempts") { model.activity.message?.text == "why" && model.activity.current == nil }
        #expect(model.devices.connection == ConnectionUi(text: "Offline. SendCopy tries again.", isOnline: false, isWanted: true))
        model.devices.disconnect()
        try await until("no more attempts") { !model.devices.connection.isWanted && model.activity.current == nil }
    }

    @Test func groupAndDevicesFollowTheSession() async throws {
        core.answer("generate_pairing_code", #"{"pairingCode":"one two"}"#)
        let model = try await connect()
        #expect(model.devices.group == .none)
        model.devices.createGroup()
        try await until("group") { model.devices.group == .member(peers: []) && model.activity.current == nil }
        // The code is shown only when the user asks for it.
        #expect(model.devices.shownCode == nil)
        model.devices.showCode()
        #expect(model.devices.shownCode == "one two")
        model.history.copyCode("one two")
        #expect(clipboard.privateText == "one two" && clipboard.content == nil && titles(model).isEmpty)
        model.devices.leaveGroup()
        try await until("left") { model.devices.group == .none && model.devices.shownCode == nil && model.activity.current == nil }
        // The code of the next group does not open by itself.
        model.devices.createGroup()
        try await until("next group") { self.isMember(model) && model.activity.current == nil }
        #expect(model.devices.shownCode == nil)
        model.devices.showCode()
        model.devices.hideCode()
        #expect(model.devices.shownCode == nil)
        core.emit("core-offline")
        try await until("unknown") { model.devices.group == .unknown }
    }

    @Test func phoneWaitsForAMemberAndJoins() async throws {
        core.fail("pair", "rejected", "approval_required")
        let model = try await connect()
        type("one two three four", model)
        model.devices.joinGroup()
        try await until("waiting") { model.devices.group == .waiting && model.activity.current == nil }
        #expect(model.activity.message?.text == "Accept this device on another device of the group.")
        model.setVisible(false)
        #expect(model.needsBackgroundTime)
        await model.pause()
        #expect(model.alerts.current.map(\.text) == ["Accept this device on another device of your group, and then open SendCopy again."])
        model.setVisible(true)
        try await until("return") { model.devices.group == .waiting }
        core.answer("pair")
        core.answer("join_state", #"{"state":"approved"}"#)
        core.emit("join-answered")
        try await until("group") { self.isMember(model) }
    }

    @Test func requestCanBeCancelled() async throws {
        core.fail("pair", "rejected", "approval_required")
        let model = try await connect()
        type("one two three four", model)
        model.devices.joinGroup()
        try await until("waiting") { model.devices.group == .waiting && model.activity.current == nil }
        model.devices.cancelJoin()
        try await until("cancelled") { model.devices.group == .none && model.activity.message?.text == "Request cancelled." }
    }

    @Test func joinRequestIsAnsweredInTheAppAndANotificationLeadsThere() async throws {
        let model = try await pair()
        core.answer("join_requests", #"[{"deviceId":"tab","deviceName":"Tablet","platform":"android"},{"deviceId":"pc2","deviceName":"PC 2","platform":"windows"}]"#)
        core.emit("join-requests-changed")
        try await until("requests") { model.devices.requests.map { "\($0.name) \($0.detail)" } == ["Tablet Android", "PC 2 Windows"] }
        core.answer("join_requests", #"[{"deviceId":"pc2","deviceName":"PC 2","platform":"windows"}]"#)
        model.devices.answer("tab", accept: true)
        try await until("accepted") { model.activity.message?.text == "Tablet can join now." }

        model.setVisible(false)
        let alert = try #require(model.alerts.current.first)
        #expect(model.alerts.current.count == 1 && alert.text == "PC 2 wants to join your group.")
        model.section = .history
        model.open(alert: alert.id)
        #expect(model.section == .devices)
        model.open(alert: "news")
        #expect(model.section == .transfers)
        model.setVisible(true)
        core.answer("join_requests", "[]")
        model.devices.answer("pc2", accept: false)
        try await until("declined") { model.activity.message?.text == "PC 2 was declined." && model.devices.requests.isEmpty }
        #expect(core.callsTo("answer_join").map { $0["accept"].flag } == [true, false])
        model.devices.answer("pc2", accept: true)
        #expect(model.activity.message?.text == "This request is no longer waiting.")
    }

    @Test func knownDeviceIsSavedTaggedSyncedAndChosen() async throws {
        core.answer("contacts", #"[{"deviceId":"pc2","deviceName":"Office","platform":"windows","fingerprint":"f","metAt":"1"},{"deviceId":"x","deviceName":"Other","platform":"linux","fingerprint":"g","metAt":"1"}]"#)
        let model = try await pair()
        try await until("suggestions") { model.known.suggestions.map(\.name) == ["Office", "Other"] }
        model.known.dismiss("x|1")
        try await until("dismissed") { model.known.suggestions.count == 1 }

        func office(_ more: String) -> String { #"{"knownDeviceId":"pc2","knownDeviceName":"Office","knownDevicePlatform":"windows","isConnected":true,\#(more)}"# }
        // The Mac is in the group, so it is not in this list.
        let mac = #"{"knownDeviceId":"mac","knownDeviceName":"Mac","knownDevicePlatform":"macos","action":"ask"}"#
        core.answer("known_devices", "[\(mac),\(office(#""action":"ask","remoteAction":"ask""#))]")
        core.answer("contacts", "[]")
        model.known.save("pc2|1")
        try await until("saved") { model.known.rows.count == 1 && model.activity.current == nil }
        let row = model.known.rows[0]
        #expect(row.peer.detail == "Windows · asks before it receives" && row.canReceive)

        model.known.open("pc2")
        #expect(model.known.opened == row)
        core.answer("known_devices", "[\(office(#""action":"allow","remoteAction":"oneTimeCode","tag":"Studio""#))]")
        model.known.saveTag("Studio")
        try await until("tag") { model.known.opened?.tag == "Studio" && model.activity.current == nil }
        #expect(model.known.tags == ["Studio", "Family", "Work", "Friends"] && model.known.tagInput == "Studio")
        #expect(model.known.opened?.rule == .allow && model.known.opened?.peer.detail == "Windows · receives only with a one-time code")
        model.known.tagInput = String(repeating: "x", count: 50)
        #expect(model.known.tagInput.count == 40)

        // A device that needs a code is no choice for sending.
        model.send.begin(SharedContent(text: "look"))
        #expect(model.send.state?.peers.map(\.name) == ["Mac", "PC"])
        core.answer("known_devices", "[]")
        model.known.forget()
        try await until("forgotten") { model.known.rows.isEmpty && model.known.opened == nil && model.activity.message?.text == "Office was deleted." }
    }

    @Test func knownDeviceCanBeChosenWithoutAGroup() async throws {
        core.answer("known_devices", #"[{"knownDeviceId":"pc2","knownDeviceName":"Office","knownDevicePlatform":"windows","isConnected":true,"action":"ask","remoteAction":"ask"}]"#)
        let model = try await connect()
        try await until("list") { model.known.rows.count == 1 }
        model.send.begin(SharedContent(files: [shared("a.txt")]))
        #expect(model.send.state?.peers.map(\.id) == ["pc2"] && model.send.state?.hint == nil)
        model.send.send(to: "pc2")
        try await until("sent") { self.core.callsTo("send_resumable_file").count == 1 }
        #expect(core.callsTo("send_resumable_file")[0]["route"].text == "known")
    }

    @Test func settingsChangeTheLookAndTheClipboard() async throws {
        let model = try await pair()
        model.settings.appearance = .dark
        try await until("dark") { model.settings.appearance == .dark }
        core.emit("clipboard-update", #"{"text":"from Mac","from":{"deviceName":"Mac"}}"#)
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
            core.emit("clipboard-update", #"{"text":"\#(text)","from":{"deviceName":"Mac"}}"#)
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

    @Test func failedActionShowsItsMessageAndKeepsTheInput() async throws {
        let model = try await connect()
        core.fail("pair", "rejected")
        #expect(!model.devices.canJoin)
        type("wrong code of nobody", model)
        #expect(model.devices.canJoin)
        model.devices.joinGroup()
        try await until("message") { model.activity.message?.text == "why" && model.activity.current == nil }
        #expect(model.devices.pairingInput.words == ["wrong", "code", "of", "nobody"])
        core.answer("pair")
        model.devices.joinGroup()
        try await until("joined") { self.isMember(model) && model.devices.pairingInput == PairingWords() }
    }

    @Test func codeIsTypedIntoFourBoxesOrScanned() async throws {
        let model = try await connect()
        #expect(model.devices.typeWord("River ", in: 0) == 1)
        #expect(model.devices.typeWord("stone", in: 1) == nil)
        #expect(!model.devices.canJoin)
        model.devices.joinGroup()
        model.devices.scanned("https://example.com")
        #expect(model.activity.message?.text == "This is not a pairing code of SendCopy.")
        #expect(model.devices.pairingInput.words == ["river", "stone", "", ""] && core.callsTo("pair").isEmpty)
        model.devices.scanned("cloud-lamp-river-stone")
        try await until("joined") { self.isMember(model) }
        #expect(core.callsTo("pair").map { $0["pairingCode"].text } == ["cloud-lamp-river-stone"])
    }

    @Test func nameCanBeChangedButNotEmptied() async throws {
        let model = try await pair()
        model.settings.nameInput = " Old iPhone "
        model.settings.rename()
        try await until("name") { model.settings.nameInput == "Old iPhone" }
        model.settings.nameInput = " "
        model.settings.rename()
        try await until("old name") { model.settings.nameInput == "Old iPhone" }
        #expect(core.callsTo("update_device_info").count == 1)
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
        core.answer("receive_resumable_file", #"{"confirmation":"confirmed"}"#)
        core.answer("unpack_clipboard_bundle", #"[{"format":"png","path":"\#(folder.write("image", Data(count: 24)).path)"}]"#)
        let model = try await connect()
        listOffers(offer(1, TransferJob.bundleName))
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
        try await until("sent") { self.core.callsTo("send_resumable_file").count == 2 }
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
        #expect(core.callsTo("send_resumable_file").isEmpty)
    }

    @Test func questionExplainsWhyThereIsNoDevice() async throws {
        let model = try await open()
        model.send.begin(SharedContent(text: "a"))
        #expect(model.send.state?.hint == "Connect to a relay in Settings first." && model.send.state?.canUseCode == false)
        model.devices.connect()
        try await until("no group") { model.send.state?.hint?.hasPrefix("This device is not in a group.") == true }
        #expect(model.send.state?.canUseCode == true)
        model.send.begin(SharedContent())
        #expect(model.send.state == nil && model.activity.message?.text == "There is nothing to send.")
    }

    // Codes and transfers

    @Test func oneTimeCodeShowsTheTimeThatIsLeft() async throws {
        core.answer("create_one_time_file", #"{"code":"123456","validitySeconds":60}"#)
        let model = try await connect()
        try await add("hello", to: model)
        model.send.begin(try #require(model.history.entry(id("hello", model))))
        model.send.sendByCode()
        try await until("code") { model.transfers.share == ShareUi(code: "123 456", title: "hello", countdown: "Expires in 60 s") }
        clock.advance(18.5)
        model.tick()
        #expect(model.transfers.share?.countdown == "Expires in 42 s")
        model.transfers.cancelShare()
        #expect(model.transfers.share == nil)
    }

    @Test func enteredCodeNeedsSixDigits() async throws {
        core.answer("claim_one_time_transfer", #"{"senderDeviceName":"Mac","text":"hello"}"#)
        let model = try await connect()
        model.transfers.codeInput = "123 45"
        #expect(!model.transfers.canClaim)
        model.transfers.codeInput = "123 456"
        #expect(model.transfers.canClaim)
        model.transfers.claim()
        try await until("text") { self.titles(model) == ["hello"] && model.transfers.codeInput.isEmpty }
        #expect(model.activity.message?.text == "Received text from Mac. It is ready to paste.")
    }

    @Test func offerBecomesATransferThatCanBeDiscarded() async throws {
        let receiving = Later()
        core.answer("receive_resumable_file") { _ in try await receiving.wait() }
        let model = try await connect()
        // The name is made to look like a PDF.
        listOffers(offer(1, "invoice\\u202Efdp.app"), offer(2, TransferJob.bundleName), offer(3, route: "one-time"))
        try await until("offers") { model.transfers.incomingCount == 3 }
        #expect(model.transfers.offers.map(\.title) == ["invoicefdp.app", "Incoming clipboard", "a.txt"])
        #expect(model.transfers.offers.map(\.canReceiveAll) == [true, false, false] && model.transfers.offers[0].detail == "Mac · 1.5 KB")

        model.transfers.accept(uuid(1))
        try await until("running") { model.transfers.rows.first?.phase == .running }
        #expect(model.transfers.rows[0].detail == "From Mac · Starting" && model.transfers.incomingCount == 2)
        receiving.fail("io")
        try await until("stopped") { model.transfers.stoppedCount == 1 }
        #expect(model.transfers.rows[0].detail == "From Mac · why")
        model.transfers.discardStopped()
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
        listOffers(offer(1), offer(2, TransferJob.bundleName))
        core.emit("clipboard-incoming", #"{"clipboardTransferId":"7","text":"my secret","from":{"deviceName":"Mac"}}"#)
        try await until("incoming") { model.transfers.incomingCount == 3 }
        #expect(model.alerts.current.isEmpty)
        model.setVisible(false)
        #expect(model.alerts.current.map(\.text) == ["Mac wants to send a.txt.", "Mac wants to send clipboard content.", "Mac wants to send text."])
        // The connection ends, but the relay still has the offers.
        let alerts = model.alerts.current
        await model.pause()
        #expect(model.transfers.incomingCount == 0 && model.alerts.current == alerts && !model.needsBackgroundTime)
        model.setVisible(true)
        #expect(model.alerts.current.isEmpty)
        try await until("offers again") { model.transfers.incomingCount == 2 }
    }

    @Test func userReadsWhatThePauseInterrupted() async throws {
        let sending = Later()
        core.answer("send_resumable_file") { _ in try await sending.wait() }
        core.answer("create_one_time_file", #"{"code":"123456","validitySeconds":60}"#)
        let model = try await pair()
        model.send.begin(ClipEntry(text: "a", origin: "", now: clock.now))
        model.send.sendByCode()
        try await until("code") { model.transfers.share != nil }
        model.setVisible(false)
        #expect(model.needsBackgroundTime)
        await model.pause()
        #expect(model.alerts.current.map(\.text) == ["The one-time code ended. Keep SendCopy open until the other device has entered it."])
        model.setVisible(true)
        try await until("return") { model.devices.connection.isOnline }
        core.emit("devices-updated", #"{"devices":[\#(device("mac", "Mac", "macos", true))]}"#)
        try await until("device") { self.peers(model).count == 1 }

        model.send.begin(SharedContent(files: [shared("a.txt")]))
        model.send.send(to: "mac")
        try await until("transfer") { !self.core.callsTo("send_resumable_file").isEmpty }
        model.setVisible(false)
        sending.fail("disconnected")
        await model.pause()
        #expect(model.alerts.current.map(\.text) == ["The transfer is paused. Open SendCopy to continue."])
    }

    @Test func newsWaitsUntilTheUserReturns() async throws {
        let sending = Later()
        core.answer("send_resumable_file") { _ in try await sending.wait() }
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
        core.answer("send_resumable_file") { _ in try await sending.wait() }
        core.answer("relay_usage", #"{"groupBytes":1288490189,"groupLimit":5368709120,"resetsAt":1800144000000}"#)
        let model = try await pair()
        model.settings.refreshTraffic()
        try await until("traffic") { model.settings.traffic != nil }
        let traffic = try #require(model.settings.traffic)
        #expect(traffic.group == "1.2 GB of 5 GB" && traffic.help.hasPrefix("Resets on January 17."))
        model.send.begin(SharedContent(files: [shared("a.txt")]))
        model.send.send(to: "mac")
        try await until("transfer") { !self.core.callsTo("send_resumable_file").isEmpty }
        let id = try #require(core.callsTo("send_resumable_file")[0]["transferId"].text)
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
