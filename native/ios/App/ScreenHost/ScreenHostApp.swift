import Domain
import Platform
import Presentation
import Screens
import Session
import SessionTesting
import SwiftUI
import UIKit

/// The real screens with a fake core, for the UI tests. The variable `PAGE` selects what the app shows.
@main
struct ScreenHostApp: App {
    @State private var stage = Stage(page: ProcessInfo.processInfo.environment["PAGE"] ?? "welcome")

    /// The tests wait for the end of each animation.
    init() { UIView.setAnimationsEnabled(false) }

    var body: some Scene {
        WindowGroup {
            if stage.page == "share" { ShareLink("Share", item: "Hello from another app").accessibilityIdentifier("share") }
            else { RootView(host: stage.host).task { await stage.prepare() } }
        }
    }
}

@MainActor
private final class Stage {
    let page: String
    let host: Host
    private let core = FakeCore()
    private let folder = TemporaryFolder()
    private let secrets = MemorySecrets()

    init(page: String) {
        self.page = page
        // Data without its key cannot be opened.
        if page == "failed" { _ = folder.write("data/settings.enc") }
        host = Host(
            folder: folder["data"], secrets: secrets, files: PhoneStorage(folder["Documents"]), core: core, inbox: nil, asksForNotifications: false,
            askForCamera: { page == "scan-refused" ? .refused : .missing })
    }

    func prepare() async {
        guard page != "welcome", page != "failed" else { return }
        do {
            try await until("start") { host.model != nil }
            let model = host.model!
            switch page {
            case "history":
                if Self.isStore { fillStoreHistory(model) } else { fillHistory(model) }
            case "devices-offline": show(.devices, model)
            case "devices-no-group": try await connect(model)
            case "devices":
                try await join(model)
                try await fillDevices(model)
            case "devices-waiting":
                // The request of an earlier start.
                secrets.write("joining:https://relay.example", Data("river-stone-cloud-lamp".utf8))
                core.answer("join_state", #"{"state":"pending"}"#)
                try await connect(model)
                try await until("request") { model.devices.group == .waiting }
            case "code":
                try await join(model)
                model.devices.showCode()
            case "known":
                try await join(model)
                try await fillDevices(model)
                model.known.open("office")
            case "scan-refused", "scan-missing":
                try await connect(model)
                model.devices.isScanning = true
            case "transfers-empty": show(.transfers, model)
            case "transfers":
                try await join(model)
                if Self.isStore { try await fillStoreTransfers(model) } else { try await fillTransfers(model) }
                show(.transfers, model)
            case "settings-offline":
                show(.history, model)
                model.isSettingsOpen = true
            case "settings":
                if Self.isStore { fillStoreHistory(model) } else { fillHistory(model) }
                try await connect(model)
                model.isSettingsOpen = true
            case "send":
                try await join(model)
                model.send.begin(ClipEntry(text: "Something to send", origin: "", now: Date()))
            default: show(.history, model)
            }
        } catch { fatalError("\(error)") }
    }

    /// The captures for the App Store show what a person would see. The tests use long names, which must fit.
    private static let isStore = ProcessInfo.processInfo.arguments.contains("-ASC_SCREENSHOT")

    private static func name(_ short: String) -> String { isStore ? short : short + " of a person with a long name" }

    private func show(_ section: Presentation.Section, _ model: AppModel) {
        model.skipWelcome()
        model.section = section
    }

    private func connect(_ model: AppModel) async throws {
        model.devices.usesOwnRelay = true
        model.devices.serverInput = "https://relay.example"
        model.devices.connect()
        try await until("connection") { model.devices.connection.isOnline && model.activity.current == nil }
    }

    private func join(_ model: AppModel) async throws {
        try await connect(model)
        _ = model.devices.typeWord("river stone cloud lamp", in: 0)
        model.devices.joinGroup()
        try await until("group") { model.devices.group != .none && model.activity.current == nil }
        // Apple does not accept other phones in the pictures of the App Store.
        let others = Self.isStore
            ? [device("ipad", "iPad", "ios", true), device("mini", "Mac mini", "macos", false)]
            : [device("android", "Pixel", "android", true), device("pc", "PC", "windows", false)]
        core.emit("devices-updated", #"{"devices":[\#(([device("mac", Self.name("MacBook Pro"), "macos", true)] + others).joined(separator: ","))]}"#)
        try await until("devices") { if case .member(let peers) = model.devices.group { peers.count == 3 } else { false } }
    }

    /// A join request, a device to save, and one known device for each rule.
    private func fillDevices(_ model: AppModel) async throws {
        func known(_ id: String, _ name: String, _ more: String) -> String { #"{"knownDeviceId":"\#(id)","knownDeviceName":"\#(name)","knownDevicePlatform":"\#(Self.isStore ? "macos" : "windows")","isConnected":true,"action":"ask"\#(more)}"# }
        core.answer("join_requests", #"[{"deviceId":"tablet","deviceName":"\#(Self.isStore ? "iPad Air" : Self.name("Tablet"))","platform":"\#(Self.isStore ? "ios" : "android")"}]"#)
        core.answer("contacts", #"[{"deviceId":"laptop","deviceName":"\#(Self.isStore ? "MacBook Air" : Self.name("Laptop"))","platform":"\#(Self.isStore ? "macos" : "linux")","fingerprint":"f","metAt":"1"}]"#)
        core.answer("known_devices", "[\(known("office", "Office", #","remoteAction":"allow","tag":"Work""#)),\(known("home", "Home", #","remoteAction":"oneTimeCode","tag":"Family""#)),\(known("new", "New", ""))]")
        core.emit("join-requests-changed")
        core.emit("known-devices-changed")
        try await until("known devices") { model.known.rows.count == 3 && model.known.suggestions.count == 1 && model.devices.requests.count == 1 }
    }

    private func device(_ id: String, _ name: String, _ platform: String, _ isOnline: Bool) -> String { #"{"deviceId":"\#(id)","deviceName":"\#(name)","platform":"\#(platform)","isConnected":\#(isOnline)}"# }

    private static let longName = "A very long file name of a yearly report that nobody can read in one line 2026.pdf"

    private func fillStoreHistory(_ model: AppModel) {
        show(.history, model)
        let tr = Locale.preferredLanguages.first?.hasPrefix("tr") == true
        let entries = tr
            ? [("MacBook Pro", "https://example.com/proje-planı"), ("iPad", "Toplantı notları\nPazartesi 10.00"), ("MacBook Pro", "Tasarım dosyaları hazır."), ("iPhone", "Akşam görüşürüz!")]
            : [("MacBook Pro", "https://example.com/project-plan"), ("iPad", "Meeting notes\nMonday 10:00 AM"), ("MacBook Pro", "Design files are ready."), ("iPhone", "See you this evening!")]
        for (origin, text) in entries {
            if let entry = ClipEntry(created: Date(), origin: origin, parts: [.text(text)], files: []) { host.history!.add(entry) }
        }
        if let row = model.history.rows.last { model.history.togglePin(row.id) }
    }

    private func fillHistory(_ model: AppModel) {
        show(.history, model)
        let now = Date()
        func add(_ origin: String, _ parts: ClipPart..., files: [StoredFile] = []) { host.history!.add(ClipEntry(created: now, origin: origin, parts: parts, files: files)!) }
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 200)).pngData {
            UIColor.systemTeal.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        }
        _ = folder.write("Documents/\(Self.longName)")
        add("MacBook Pro", files: [StoredFile(path: Self.longName)])
        add("Mac", ClipPart(.png, picture))
        add("PC", .text("Formatted"), ClipPart(.html, Data("<b>Formatted</b>".utf8)))
        add("iPhone", .text("https://example.com/a/very/long/address/without/any/space/that/does/not/fit/into/one/line?and=more"))
        add("iPhone", .text("Short"))
        model.history.togglePin(model.history.rows.last!.id)
    }

    /// Two offers, a text offer, two stopped transfers and our own code.
    private func fillTransfers(_ model: AppModel) async throws {
        func offer(_ id: Int, _ name: String) -> String {
            #"{"transferId":"00000000-0000-0000-0000-00000000000\#(id)","fileName":"\#(name)","fileSize":1536,"senderDeviceId":"mac","senderDeviceName":"MacBook Pro of a person with a long name","route":"paired"}"#
        }
        core.fail("receive_resumable_file", "io")
        core.answer("create_one_time_file", #"{"code":"123456","validitySeconds":600}"#)
        core.answer("pending_offers", "[\(offer(1, "first.pdf")),\(offer(2, "second.pdf")),\(offer(3, Self.longName)),\(offer(4, TransferJob.bundleName)),\(offer(5, Self.longName))]")
        core.emit("transfer-v2-offers")
        core.emit("clipboard-incoming", #"{"clipboardTransferId":"7","text":"Meet me at the station at ten.","from":{"deviceName":"Mac"}}"#)
        try await until("offers") { model.transfers.incomingCount == 6 }
        let offers = model.transfers.offers
        for offer in offers.prefix(2) + offers.suffix(1) { model.transfers.accept(offer.id) }
        try await until("stopped transfers") { model.transfers.stoppedCount == 3 }
        model.transfers.discard(offers[4].id)
        model.send.begin(ClipEntry(text: "Sent before", origin: "", now: Date()))
        model.send.send(to: "mac")
        try await until("recent transfers") { model.transfers.recent.count == 2 && model.activity.current == nil }
        model.send.begin(ClipEntry(text: "Shared by code", origin: "", now: Date()))
        model.send.sendByCode()
        try await until("code") { model.transfers.share != nil }
    }

    /// Two files and a text that arrive, a text that was sent, and our own code.
    private func fillStoreTransfers(_ model: AppModel) async throws {
        func offer(_ id: Int, _ name: String, _ size: Int) -> String {
            #"{"transferId":"00000000-0000-0000-0000-00000000000\#(id)","fileName":"\#(name)","fileSize":\#(size),"senderDeviceId":"mac","senderDeviceName":"MacBook Pro","route":"paired"}"#
        }
        let isTurkish = Locale.preferredLanguages.first?.hasPrefix("tr") == true
        core.answer("create_one_time_file", #"{"code":"123456","validitySeconds":600}"#)
        core.answer("pending_offers", "[\(offer(1, isTurkish ? "Proje özeti.pdf" : "Project brief.pdf", 2_480_000)),\(offer(2, isTurkish ? "Tasarımlar.zip" : "Design assets.zip", 18_600_000))]")
        core.emit("transfer-v2-offers")
        core.emit("clipboard-incoming", #"{"clipboardTransferId":"7","text":"\#(isTurkish ? "Saat onda istasyonda buluşalım." : "Meet me at the station at ten.")","from":{"deviceName":"MacBook Pro"}}"#)
        try await until("offers") { model.transfers.incomingCount == 3 }
        model.send.begin(ClipEntry(text: isTurkish ? "Akşam görüşürüz!" : "See you this evening!", origin: "", now: Date()))
        model.send.send(to: "mac")
        try await until("recent transfers") { model.transfers.recent.count == 1 && model.activity.current == nil }
        model.send.begin(ClipEntry(text: isTurkish ? "Toplantı notları" : "Meeting notes", origin: "", now: Date()))
        model.send.sendByCode()
        try await until("code") { model.transfers.share != nil }
    }
}
