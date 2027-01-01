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
    /// Devices outside of the group, as JSON.
    private var saved: [String] = []
    private var contacts: [String] = []

    init(page: String) {
        self.page = page
        // Data without its key cannot be opened.
        if page == "failed" { _ = folder.write("data/settings.enc") }
        host = Host(
            folder: folder["data"], secrets: secrets, files: PhoneStorage(folder["Documents"]), core: core, inbox: nil, asksForNotifications: false,
            askForCamera: { page == "scan-refused" ? .refused : .missing })
    }

    func prepare() async {
        playMeetings()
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
            case "devices-problem":
                core.show(group: FakeCore.group(warning: #"{"deviceName":"\#(Self.name("MacBook Pro"))"}"#))
                try await connect(model)
            case "join-waiting", "join-number", "join-confirm", "join-finishing":
                try await connect(model)
                let more = page == "join-number" ? #","number":"468975""# : ""
                meet(["join-waiting": "waiting", "join-number": "show-number", "join-confirm": "confirm"][page] ?? "finishing", "join", "guest", more)
                try await until("meeting") { model.meetings.current(.join) != nil }
            case "add-number":
                try await join(model)
                meet("enter-number", "join", "host", #","deviceName":"\#(Self.name("Tablet"))""#)
                try await until("meeting") { model.meetings.current(.join) != nil }
            case "file-number":
                try await connect(model)
                meet("show-number", "transfer", "guest", #","number":"468975""#)
                try await until("meeting") { model.meetings.current(.transfer) != nil }
            case "devices-lost":
                try await join(model)
                core.emit("core-offline")
                try await until("outage") { model.devices.canForgetGroup }
            case "damaged":
                core.fail("connect", "rejected", "state_damaged")
                show(.devices, model)
                model.devices.usesOwnRelay = true
                model.devices.serverInput = "https://relay.example"
                model.devices.connect()
            case "code", "code-request":
                try await join(model)
                if page == "code-request" { core.answer("join_requests", #"[{"meetingId":"tablet"}]"#) }
                model.meetings.showGroup()
                core.emit("requests-changed")
                try await until("code") { model.meetings.groupCode != nil && model.meetings.requests.isEmpty == (page == "code") }
            case "known":
                try await join(model)
                try await fillDevices(model)
                model.known.open("office")
            case "scan-refused", "scan-missing":
                try await connect(model)
                model.meetings.isScanning = true
            case "transfers-empty": show(.transfers, model)
            case "transfers":
                try await join(model)
                if Self.isStore { try await fillStoreTransfers(model) } else { try await fillTransfers(model) }
                show(.transfers, model)
            case "verification-codes":
                core.answer("send_code", #"{"state":"received"}"#)
                try await join(model)
                model.isSettingsOpen = true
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
        core.show(group: group())
        try await connect(model)
    }

    private func group(_ more: [String] = []) -> String {
        // Apple does not accept other phones in the pictures of the App Store.
        let others = Self.isStore
            ? [FakeCore.device("ipad", "iPad", "ios"), FakeCore.device("mini", "Mac mini", "macos", false)]
            : [FakeCore.device("android", "Pixel", "android"), FakeCore.device("pc", "PC", "windows", false)]
        return FakeCore.group(([FakeCore.device("mac", Self.name("MacBook Pro"), "macos")] + others + more).joined(separator: ","))
    }

    /// A join request, a new device, a device to save, and one known device for each rule.
    private func fillDevices(_ model: AppModel) async throws {
        func known(_ id: String, _ name: String, _ isOnline: Bool, _ rule: String, _ tag: String) -> String {
            FakeCore.device(id, name, Self.isStore ? "macos" : "windows", isOnline, #","rule":"\#(rule)","tag":"\#(tag)""#)
        }
        core.answer("join_requests", #"[{"meetingId":"tablet"}]"#)
        saved = [known("office", "Office", true, "allow", "Work"), known("home", "Home", false, "ask", "Family"), known("new", "New", false, "deny", "")]
        contacts = [FakeCore.device("laptop", Self.isStore ? "MacBook Air" : Self.name("Laptop"), Self.isStore ? "macos" : "linux")]
        showDevices()
        core.emit("requests-changed")
        if !Self.isStore {
            core.emit("member-added", #"{"deviceId":"android","deviceName":"Pixel","addedBy":null}"#)
            core.emit("member-added", #"{"deviceId":"pc","deviceName":"PC","addedBy":"\#(Self.name("MacBook Pro"))"}"#)
        }
        try await until("known devices") {
            model.known.rows.count == 3 && model.known.suggestions.count == 1 && model.meetings.requests.count == 1 && model.devices.newcomers.count == (Self.isStore ? 0 : 2)
        }
    }

    private func showDevices(_ more: String...) { core.show(group: group(more), saved: saved, contacts: contacts) }

    private func meet(_ stage: String, _ purpose: String, _ role: String, _ more: String = "") {
        let data = #"{"stage":"\#(stage)","purpose":"\#(purpose)","role":"\#(role)"\#(more)}"#
        core.answer("meeting", ["done", "failed"].contains(stage) ? "null" : data)
        core.emit("meeting", data)
    }

    /// The core for people who use the screens: the other device answers at once, and the right number is 123456.
    private func playMeetings() {
        core.answer("show_group_code", #"{"qr":"SENDCOPY1:\#(String(repeating: "mQ7x", count: 40))","code":"river-stone-cloud-lamp","validitySeconds":120}"#)
        core.answer("create_one_time_code", #"{"code":"123456","qr":"SENDCOPY1:\#(String(repeating: "mQ7x", count: 40))","validitySeconds":120}"#)
        core.answer("enter_code") { [self] _ in
            meet("show-number", "join", "guest", #","number":"123456""#)
            Task {
                try? await Task.sleep(for: .seconds(4))
                meet("confirm", "join", "guest")
            }
            return .null
        }
        core.answer("confirm_number") { [self] _ in
            showDevices()
            meet("done", "join", "guest", #","deviceId":"mac","deviceName":"MacBook Pro","platform":"macos""#)
            return .null
        }
        core.answer("open_request") { [self] _ in
            core.answer("join_requests", "[]")
            meet("enter-number", "join", "host", #","deviceName":"Tablet""#)
            return .null
        }
        core.answer("enter_number") { [self] request in
            guard request["number"].text == "123456" else {
                meet("failed", "join", "host", #","reason":"wrong_number","message":"The numbers are not the same.""#)
                return .null
            }
            showDevices(FakeCore.device("tablet", "Tablet", "android"))
            core.emit("member-added", #"{"deviceId":"tablet","deviceName":"Tablet","addedBy":null}"#)
            meet("done", "join", "host", #","deviceId":"tablet","deviceName":"Tablet","platform":"android""#)
            return .null
        }
        core.answer("cancel_meeting") { [self] _ in
            meet("failed", "join", "host", #","reason":"cancelled","message":"Cancelled.""#)
            return .null
        }
        core.answer("undo_join") { [self] _ in
            showDevices()
            return .null
        }
        core.answer("forget_group") { [core] _ in
            core.show()
            return .null
        }
        core.answer("forget_device") { [self] _ in
            saved = []
            showDevices()
            return .null
        }
        core.answer("update_device") { [self] request in
            saved = [FakeCore.device("office", "Office", "windows", true, #","rule":"\#(request["rule"].text ?? "allow")","tag":"\#(request["tag"].text ?? "Work")""#)]
            showDevices()
            return .null
        }
    }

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
        func offer(_ id: Int, _ name: String, _ content: String = "file") -> String {
            #"{"transferId":"00000000-0000-0000-0000-00000000000\#(id)","fileName":"\#(name)","fileSize":1536,"senderDeviceId":"mac","senderDeviceName":"MacBook Pro of a person with a long name","content":"\#(content)","needsApproval":true}"#
        }
        core.fail("receive_file", "io")
        core.answer("pending_offers", "[\(offer(1, "first.pdf")),\(offer(2, "second.pdf")),\(offer(3, Self.longName)),\(offer(4, "", "clipboard")),\(offer(5, Self.longName))]")
        core.emit("offers-changed")
        core.emit("text-waiting", #"{"messageId":"7","deviceId":"mac","deviceName":"Mac","text":"Meet me at the station at ten."}"#)
        try await until("offers") { model.transfers.incomingCount == 6 }
        let offers = model.transfers.offers
        for offer in offers.prefix(2) + offers.suffix(1) { model.transfers.accept(offer.id) }
        try await until("stopped transfers") { model.transfers.stopped.count == 3 }
        model.transfers.discard(offers[4].id)
        model.send.begin(ClipEntry(text: "Sent before", origin: "", now: Date()))
        model.send.send(to: "mac")
        try await until("recent transfers") { model.transfers.recent.count == 2 && model.activity.current == nil }
        model.send.begin(ClipEntry(text: "Shared by code", origin: "", now: Date()))
        model.send.sendByCode()
        try await until("code") { model.meetings.share != nil }
    }

    /// Two files and a text that arrive, a text that was sent, and our own code.
    private func fillStoreTransfers(_ model: AppModel) async throws {
        func offer(_ id: Int, _ name: String, _ size: Int) -> String {
            #"{"transferId":"00000000-0000-0000-0000-00000000000\#(id)","fileName":"\#(name)","fileSize":\#(size),"senderDeviceId":"mac","senderDeviceName":"MacBook Pro","content":"file","needsApproval":true}"#
        }
        let isTurkish = Locale.preferredLanguages.first?.hasPrefix("tr") == true
        core.answer("pending_offers", "[\(offer(1, isTurkish ? "Proje özeti.pdf" : "Project brief.pdf", 2_480_000)),\(offer(2, isTurkish ? "Tasarımlar.zip" : "Design assets.zip", 18_600_000))]")
        core.emit("offers-changed")
        core.emit("text-waiting", #"{"messageId":"7","deviceId":"mac","deviceName":"MacBook Pro","text":"\#(isTurkish ? "Saat onda istasyonda buluşalım." : "Meet me at the station at ten.")"}"#)
        try await until("offers") { model.transfers.incomingCount == 3 }
        model.send.begin(ClipEntry(text: isTurkish ? "Akşam görüşürüz!" : "See you this evening!", origin: "", now: Date()))
        model.send.send(to: "mac")
        try await until("recent transfers") { model.transfers.recent.count == 1 && model.activity.current == nil }
        model.send.begin(ClipEntry(text: isTurkish ? "Toplantı notları" : "Meeting notes", origin: "", now: Date()))
        model.send.sendByCode()
        try await until("code") { model.meetings.share != nil }
    }
}
