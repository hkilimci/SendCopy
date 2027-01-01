import Domain
import Handover
import ImageIO
import Platform
import Presentation
import Session
import SessionTesting
import Sharing
import Testing
import UIKit
import UniformTypeIdentifiers

/// The calls to iOS. The tests run inside of the real app, because the Keychain and the app group need its rights.
@MainActor
final class PlatformTests {
    private let folder = TemporaryFolder()

    @Test func shortcutUsesTheRunningSessionAndRespectsRevocation() async throws {
        let core = FakeCore()
        core.show(group: FakeCore.group(FakeCore.device("pc", "PC", "windows")))
        core.answer("find_code", #"{"code":"482913"}"#)
        core.answer("send_code", #"{"state":"received"}"#)
        let host = Host(folder: folder["data"], secrets: MemorySecrets(), files: PhoneStorage(folder["files"]), core: core, inbox: nil, asksForNotifications: false)
        try await until("start") { host.model != nil }
        let model = try #require(host.model)
        model.devices.usesOwnRelay = true
        model.devices.serverInput = "https://relay.example"
        model.devices.connect()
        try await until("computer") { model.settings.computers.count == 1 }
        model.settings.allowCodes(true, to: model.settings.computers[0])
        try await until("allowed") { model.settings.codeReceivers.contains("pc") }
        try await host.sendVerificationCode(in: "Your verification code is 482913.")
        #expect(core.connections == 1 && core.callsTo("send_code").first?["deviceId"].text == "pc")
        model.settings.stopSendingCodes()
        try await until("off") { model.settings.codeReceivers.isEmpty }
        await #expect { try await host.sendVerificationCode(in: "Your verification code is 482913.") } throws: {
            $0.localizedDescription == "Choose a computer in SendCopy Settings under Send Verification Codes."
        }
        #expect(core.callsTo("send_code").count == 1)
    }

    // Keychain

    @Test func keychainKeepsSecretsOnThisPhone() throws {
        let secrets = KeychainSecrets(service: "test-\(UUID())")
        defer { try? secrets.removeAll() }
        #expect(try secrets.read("a") == nil)
        try secrets.write("a", Data([1]))
        try secrets.write("a", Data([2]))
        try secrets.write("b", Data([3]))
        #expect(try secrets.read("a") == Data([2]))
        try secrets.remove("a")
        try secrets.remove("a")
        #expect(try secrets.read("a") == nil && secrets.read("b") == Data([3]))

        let other = KeychainSecrets(service: "test-\(UUID())")
        try other.write("c", Data([4]))
        var result: CFTypeRef?
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrAccount: "c", kSecReturnAttributes: true]
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        #expect((result as? [CFString: Any])?[kSecAttrAccessible] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        try secrets.removeAll()
        #expect(try secrets.read("b") == nil && other.read("c") == Data([4]))
        try other.removeAll()
        try other.removeAll()
    }

    // Images

    private func image(_ width: Int, _ height: Int, as type: UTType, orientation: Int = 1) -> SharedFile {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let picture = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let url = folder["\(UUID()).\(type.preferredFilenameExtension!)"]
        let target = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(target, picture.cgImage!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        #expect(CGImageDestinationFinalize(target))
        return SharedFile(url: url, name: url.lastPathComponent, isImage: true)
    }

    @Test func imagesBecomePngAndPhotosStandUpright() throws {
        let storage = PhoneStorage(folder["Documents"])
        for (type, orientation, size) in [(UTType.jpeg, 1, [30, 20]), (.jpeg, 6, [20, 30]), (.heic, 1, [30, 20]), (.png, 1, [30, 20])] {
            let png = try #require(storage.png(of: image(30, 20, as: type, orientation: orientation)), "\(type)")
            #expect(PngImage.isSafe(png))
            let decoded = try #require(PhoneStorage.image(png, side: 100))
            #expect([decoded.width, decoded.height] == size, "\(type) \(orientation)")
        }
        #expect(storage.png(of: image(9000, 10, as: .jpeg)) == nil && storage.png(of: image(9000, 10, as: .png)) == nil)
        #expect(storage.png(of: SharedFile(url: folder.write("text"), name: "", isImage: true)) == nil)
    }

    // Clipboard

    @Test func clipboardGetsEveryFormat() throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let files = PhoneStorage(folder["Documents"])
        let clipboard = PhoneClipboard(files: files, intake: Intake(folder["picked"]), pasteboard: pasteboard, saved: UserDefaults())
        let png = try #require(files.png(of: image(4, 4, as: .png)))
        let html = Data("<b>ğ</b>".utf8), rtf = Data(#"{\rtf1 a}"#.utf8)
        try clipboard.write(#require(ClipEntry(created: Date(), origin: "", parts: [.text("ğ"), ClipPart(.html, html), ClipPart(.rtf, rtf), ClipPart(.png, png)], files: [])))
        #expect(pasteboard.numberOfItems == 1 && pasteboard.string == "ğ")
        #expect(pasteboard.data(forPasteboardType: UTType.html.identifier) == html && pasteboard.data(forPasteboardType: UTType.rtf.identifier) == rtf)
        #expect(pasteboard.data(forPasteboardType: UTType.png.identifier) == png)

        let file = try #require(ClipEntry(created: Date(), origin: "", parts: [], files: [StoredFile(path: "a.txt")]))
        // The app and its tests each have their own `SessionError`.
        #expect { try clipboard.write(file) } throws: { $0.localizedDescription == "a.txt is no longer in Files." }
        _ = folder.write("Documents/a.txt")
        try clipboard.write(file)
        #expect(pasteboard.itemProviders.map(\.suggestedName) == ["a"])
    }

    @Test func onlyNewTextOfAnotherAppIsReadFromTheClipboard() async throws {
        let pasteboard = UIPasteboard.withUniqueName()
        let suite = "test-\(UUID())"
        let saved = try #require(UserDefaults(suiteName: suite))
        defer {
            UIPasteboard.remove(withName: pasteboard.name)
            saved.removePersistentDomain(forName: suite)
        }
        let clipboard = PhoneClipboard(files: PhoneStorage(folder["Documents"]), intake: Intake(folder["picked"]), pasteboard: pasteboard, saved: saved)
        pasteboard.string = "copied elsewhere"
        #expect(clipboard.hasNew)
        #expect(await clipboard.readNew()?.text == "copied elsewhere")
        #expect(!clipboard.hasNew)
        #expect(await clipboard.readNew() == nil)
        pasteboard.string = "skipped"
        clipboard.skipNew()
        #expect(!clipboard.hasNew)

        // Our own text does not come back, not even when the phone has started again and counts anew.
        try clipboard.write(ClipEntry(text: "from Mac", origin: "Mac", now: Date()))
        #expect(!clipboard.hasNew)
        saved.removePersistentDomain(forName: suite)
        #expect(!clipboard.hasNew && pasteboard.string == "from Mac")

        // Images, files and passwords are not read at all.
        pasteboard.image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) }
        #expect(clipboard.hasNew)
        #expect(await clipboard.readNew() == nil)
        pasteboard.setItemProviders([try #require(NSItemProvider(contentsOf: folder.write("a.pdf")))], localOnly: true, expirationDate: nil)
        #expect(await clipboard.readNew() == nil)
        pasteboard.setItems([[UTType.utf8PlainText.identifier: "password", "org.nspasteboard.ConcealedType": Data([1])]])
        #expect(clipboard.hasNew)
        #expect(await clipboard.readNew() == nil)
    }

    @Test func wordsOfTheGroupOnTheClipboardArePrivate() async throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let intake = Intake(folder["picked"])
        let clipboard = PhoneClipboard(files: PhoneStorage(folder["Documents"]), intake: intake, pasteboard: pasteboard, saved: UserDefaults())
        clipboard.writePrivate("river-stone-cloud-lamp")
        #expect(pasteboard.string == "river-stone-cloud-lamp" && !clipboard.hasNew)
        // The paste button gets the same items.
        let pasted = await intake.pasted(pasteboard.itemProviders)
        #expect(pasted?.isSensitive == true && pasted?.text == nil)
    }

    @Test func simulatorHasNoCamera() async { #expect(await CameraState.ask() == .missing) }

    // Text in pictures

    /// The first recognition after an installation can take more than 30 seconds.
    @Test(.timeLimit(.minutes(5))) func pictureIsReadWithTurkishText() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 300), format: format).pngData {
            UIColor.white.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 900, height: 300))
            ("Fatura tutarı ödendi\nİstanbul güneşli" as NSString).draw(at: CGPoint(x: 40, y: 60), withAttributes: [.font: UIFont.systemFont(ofSize: 60), .foregroundColor: UIColor.black])
        }
        let storage = PhoneStorage(folder["Documents"])
        let text = try #require(await Task.detached { storage.text(in: png) }.value)
        var history = ClipHistory()
        let entry = try #require(ClipEntry(created: Date(), origin: "", parts: [ClipPart(.png, png)], files: []))
        history.insert(entry)
        history.setPictureText(text, of: entry.id)
        for search in ["fatura", "ödendi", "istanbul", "güneşli"] { #expect(history.view(search: search).count == 1, "\(search): \(text)") }
    }

    // Content of other apps

    private func share(_ providers: NSItemProvider...) async throws -> SharedContent? {
        let draft = try Inbox(folder["inbox"]).draft()
        guard await SharedItems.add(providers, to: draft) else {
            draft.discard()
            return nil
        }
        return try draft.finish()
    }

    @Test func textAndAddressesAreRead() async throws {
        #expect(try await share(NSItemProvider(object: "hello" as NSString))?.text == "hello")
        let address = try #require(try await share(NSItemProvider(object: NSURL(string: "https://example.com/a")!)))
        #expect(address.text == "https://example.com/a" && address.files.isEmpty)

        let formatted = NSItemProvider(object: "bold" as NSString)
        formatted.registerDataRepresentation(for: .html, visibility: .all) { $0(Data("<b>bold</b>".utf8), nil); return nil }
        // An app adds its own format to the text.
        formatted.registerDataRepresentation(for: .pdf, visibility: .all) { $0(Data("private".utf8), nil); return nil }
        let content = try #require(try await share(formatted))
        #expect(content.text == "bold" && content.html == "<b>bold</b>" && content.files.isEmpty)
    }

    @Test func filesAndImagesAreCopied() async throws {
        let photo = image(8, 8, as: .jpeg)
        let picture = try #require(NSItemProvider(contentsOf: photo.url))
        let document = try #require(NSItemProvider(contentsOf: folder.write("source/report.pdf")))
        let code = try #require(NSItemProvider(contentsOf: folder.write("source/main.swift")))
        let content = try #require(try await share(picture, document, code, NSItemProvider(object: "caption" as NSString)))
        #expect(content.files.map(\.name) == [photo.name, "report.pdf", "main.swift"] && content.files.map(\.isImage) == [true, false, false] && content.text == "caption")
        #expect(try Data(contentsOf: content.files[0].url) == Data(contentsOf: photo.url) && Data(contentsOf: content.files[1].url) == Data("abc".utf8))

        let drawn = try #require(try await share(NSItemProvider(object: UIImage(contentsOfFile: photo.url.path)!)))
        #expect(drawn.files.count == 1 && drawn.files[0].isImage)
    }

    @Test func pastedAndPickedContentIsAPrivateCopy() async throws {
        // SendCopy refuses files that are next to its own copies.
        let intake = Intake(folder["own/picked"])
        let first = try #require(await intake.pasted([NSItemProvider(object: "one" as NSString)]))
        let second = try #require(await intake.pasted([NSItemProvider(object: "two" as NSString)]))
        #expect(first.text == "one" && second.text == "two" && first.folder != second.folder)
        #expect(await intake.pasted([NSItemProvider()]) == nil)

        let original = folder.write("a.png")
        let picked = try await intake.picked([original])
        try FileManager.default.removeItem(at: original)
        #expect(picked.files.map(\.name) == ["a.png"] && picked.files[0].isImage)
        #expect(try Data(contentsOf: picked.files[0].url) == Data("abc".utf8))
        await #expect(throws: (any Error).self) { try await intake.picked([original]) }
        #expect(folder.list("own/picked").count == 3)
    }

    @Test func appGroupWorks() throws {
        let draft = try SharedItems.inbox().draft()
        draft.add(text: "from the extension")
        #expect(try draft.finish().text == "from the extension")
        let content = try #require(try SharedItems.inbox().next())
        #expect(content.text == "from the extension")
        try FileManager.default.removeItem(at: #require(content.folder))
    }
}

/// The life of the app, with the real core and a live relay.
@MainActor
@Suite(.serialized)
final class HostTests {
    private let folder = TemporaryFolder()
    private let relay: String

    init() throws { relay = "http://127.0.0.1:\(try #require(ProcessInfo.processInfo.environment["RELAY_PORT"], "The script starts the relay."))" }

    private func open(_ name: String, inbox: Inbox? = nil) async throws -> (Host, AppModel) {
        let host = Host(folder: folder[name], secrets: MemorySecrets(), files: PhoneStorage(folder["\(name)-documents"]), inbox: inbox, asksForNotifications: false)
        try await until("start") { host.model != nil }
        return (host, host.model!)
    }

    private func connect(_ model: AppModel) async throws {
        // Never the relay of SendCopy in a test.
        model.devices.usesOwnRelay = true
        model.devices.serverInput = relay
        model.devices.connect()
        try await until("connection", seconds: 20) { model.devices.connection.isOnline && model.activity.current == nil }
    }

    private func peers(_ model: AppModel) -> [PeerRow] { if case .member(let peers) = model.devices.group { peers } else { [] } }
    private func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: UIApplication.shared) }

    /// Two devices in one group.
    private func pair() async throws -> (AppModel, AppModel) {
        let (_, a) = try await open("a"), (_, b) = try await open("b")
        try await connect(a)
        try await connect(b)
        a.devices.createGroup()
        try await until("group", seconds: 20) { a.devices.group != .none && a.activity.current == nil }
        a.meetings.showGroup()
        try await until("code", seconds: 20) { a.meetings.groupCode != nil }
        // The lock would end the meeting.
        try await until("screen on", seconds: 5) { UIApplication.shared.isIdleTimerDisabled }
        b.meetings.isScanning = true
        b.meetings.scanned(try #require(a.meetings.groupCode).qr)
        try await until("devices", seconds: 20) { self.peers(a).contains(where: \.isOnline) && self.peers(b).contains(where: \.isOnline) }
        try await until("window closed", seconds: 20) { !a.meetings.isShowingGroup }
        return (a, b)
    }

    @Test func screenStaysOnOnlyWhileAFileMoves() async throws {
        let (a, b) = try await pair()
        try await until("screen off", seconds: 5) { !UIApplication.shared.isIdleTimerDisabled }
        // Large enough to move for some seconds.
        let intake = Intake(folder["own/picked"])
        a.send.begin(try await intake.picked([folder.write("long.bin", Data(count: 700_000_000))]))
        a.send.send(to: peers(a)[0].id)
        try await until("screen on", seconds: 60) { UIApplication.shared.isIdleTimerDisabled }
        #expect(!a.transfers.rows.isEmpty)
        try await until("file", seconds: 90) { a.transfers.rows.isEmpty && b.transfers.rows.isEmpty && b.history.rows.count == 1 }
        try await until("screen off", seconds: 10) { !UIApplication.shared.isIdleTimerDisabled }
    }

    @Test func filesArriveAndTheHiddenAppRestsAndReturns() async throws {
        let (a, b) = try await pair()
        // Large enough for a direct connection.
        let data = Data((0..<6_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let intake = Intake(folder["own/picked"])
        a.send.begin(try await intake.picked([folder.write("big.bin", data)]))
        a.send.send(to: peers(a)[0].id)
        // A device of the group needs no answer.
        try await until("file", seconds: 30) { a.transfers.rows.isEmpty && b.transfers.rows.isEmpty && b.history.rows.count == 1 }
        #expect(try Data(contentsOf: folder["b-documents/big.bin"]) == data)

        post(UIApplication.didEnterBackgroundNotification)
        try await until("rest", seconds: 25) { !a.needsBackgroundTime && !b.needsBackgroundTime }
        #expect(!a.devices.connection.isOnline && a.devices.connection.isWanted)
        post(UIApplication.willEnterForegroundNotification)
        try await until("return", seconds: 20) { self.peers(a).contains(where: \.isOnline) && self.peers(b).contains(where: \.isOnline) }
    }

    /// iOS ends a hidden app that holds a lock in the folder that it shares with the extension.
    @Test func stateOfTheCoreIsInThePrivateFolderAndOutOfBackups() async throws {
        let (_, model) = try await open("a")
        try await connect(model)
        #expect(folder.list("a/core").contains("state.sealed"))
        #expect(try folder["a"].resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let group = try #require(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.azrapps.sendcopy"))
        #expect(!URL.applicationSupportDirectory.path.hasPrefix(group.path))
        // The lock is open while the app is hidden, and a second program could use the folder.
        func isLocked() -> Bool {
            let file = Darwin.open(folder["a/core/lock"].path, O_RDWR)
            defer { Darwin.close(file) }
            return flock(file, LOCK_EX | LOCK_NB) != 0
        }
        #expect(isLocked())
        post(UIApplication.didEnterBackgroundNotification)
        try await until("rest", seconds: 25) { !model.needsBackgroundTime }
        #expect(!isLocked())
        post(UIApplication.willEnterForegroundNotification)
        try await until("return", seconds: 20) { model.devices.connection.isOnline }
    }

    @Test func sharedContentIsOfferedOneAfterAnother() async throws {
        let inbox = Inbox(folder["inbox"])
        for text in ["first", "second"] {
            let draft = try inbox.draft()
            draft.add(text: text)
            try draft.finish()
            try await Task.sleep(for: .milliseconds(20))
        }
        let (_, model) = try await open("a", inbox: inbox)
        try await until("first") { model.send.state?.title == "first" }
        post(UIApplication.didBecomeActiveNotification)
        #expect(model.send.state?.title == "first")
        model.send.cancel()
        try await until("deleted") { self.folder.list("inbox").count == 1 }
        post(UIApplication.didBecomeActiveNotification)
        #expect(model.send.state?.title == "second")
    }

    @Test func damagedDataIsReportedAndNotChanged() async throws {
        let file = folder.write("a/settings.enc")
        let host = Host(folder: folder["a"], secrets: MemorySecrets(), files: PhoneStorage(folder["d"]), inbox: nil, asksForNotifications: false)
        func problem() -> String? { if case .failed(let text) = host.startup { text } else { nil } }
        try await until("failure") { problem() != nil }
        #expect(problem() == "The key of the saved data is missing.")
        #expect(try Data(contentsOf: file) == Data("abc".utf8))
    }

    @Test func dataStaysOutOfBackups() async throws {
        _ = try await open("a")
        #expect(try folder["a"].resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }
}
