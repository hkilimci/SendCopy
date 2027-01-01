import Domain
import Foundation
import Observation

/// `reconnecting` means that the core restores a lost connection on its own.
public enum ConnectionState: Sendable { case disconnected, connecting, online, reconnecting }

public enum Appearance: String, Codable, Sendable, CaseIterable { case system, light, dark }

/// The result for one computer. Neither the message nor the code belongs in the report.
public struct CodeDelivery: Identifiable, Sendable, Equatable {
    public enum Status: String, Sendable {
        case received = "Received"
        case offline = "Offline"
        case unconfirmed = "No confirmation. Check the verification code permission on this computer."
        case cancelled = "Cancelled"
        case failed = "Could not send"
    }
    public let id: String
    public let name: String
    public let status: Status
}

public struct SessionSettings: Codable, Equatable, Sendable {
    public var server = ""
    /// The address that the user typed. It stays while the phone uses the relay of SendCopy.
    public var ownServer = ""
    public var autoConnect = false
    /// Limits the age of unpinned history. 0 keeps it until the size limit.
    public var keepDays = 30
    /// What other devices show. iOS tells an app only "iPhone" and not the name that the user gave the phone.
    public var deviceName: String
    public var appearance = Appearance.system
    /// Send copied text to the group by itself.
    public var sharesCopies = false
    /// Only these group computers can receive verification codes from Shortcuts.
    public var codeReceivers: Set<String> = []
    /// Put received clipboard content on the clipboard of the phone.
    public var copiesReceived = true
    /// Suggestions to save a device that the user does not want to see again.
    public var dismissedContacts: Set<String> = []
}

extension SessionSettings {
    /// Settings of an older version do not have all values.
    public init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        self.init(deviceName: try saved.decode(String.self, forKey: .deviceName))
        server = try saved.decodeIfPresent(String.self, forKey: .server) ?? server
        ownServer = try saved.decodeIfPresent(String.self, forKey: .ownServer) ?? ownServer
        autoConnect = try saved.decodeIfPresent(Bool.self, forKey: .autoConnect) ?? autoConnect
        keepDays = try saved.decodeIfPresent(Int.self, forKey: .keepDays) ?? keepDays
        appearance = try saved.decodeIfPresent(Appearance.self, forKey: .appearance) ?? appearance
        sharesCopies = try saved.decodeIfPresent(Bool.self, forKey: .sharesCopies) ?? sharesCopies
        codeReceivers = try saved.decodeIfPresent(Set<String>.self, forKey: .codeReceivers) ?? []
        copiesReceived = try saved.decodeIfPresent(Bool.self, forKey: .copiesReceived) ?? copiesReceived
        dismissedContacts = try saved.decodeIfPresent(Set<String>.self, forKey: .dismissedContacts) ?? dismissedContacts
    }
}

/// Text of a known device that the user has to accept first.
public struct TextOffer: Identifiable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let senderName: String
}

/// The connection to the relay and the group of this device. It owns all other parts of the session.
///
/// The app has one session, not one for each screen. All state changes happen on the main thread, so
/// nothing here needs a lock. Async calls finish also when their caller goes away. They throw errors
/// with a message for the user.
@MainActor
@Observable
public final class RelaySession {
    nonisolated private static let settingsFile = "settings"
    private static let settingsProblem = "The settings could not be saved: "
    /// Limit of one format in a clipboard bundle.
    private static let maxPartBytes = 16 * 1024 * 1024
    private static let maxNameLength = 60
    /// Limit of the core. One character can have many bytes.
    private static let maxNameBytes = 255
    private static let connectPause: TimeInterval = 10
    private static let listenPause = Duration.seconds(3)
    private static let expiryPause: TimeInterval = 10 * 60
    /// The user often leaves the app only for a moment, for example to copy something. iOS gives about 30 seconds.
    private static let idlePause: TimeInterval = 10
    /// The core keeps as many texts for an answer. The oldest one gives way.
    private static let maxTextOffers = 16
    /// An older text would surprise the user on the other devices.
    private static let copyPatience: TimeInterval = 60

    public private(set) var settings: SessionSettings {
        didSet {
            // Turning permission back on must not revive a code that was waiting when it was revoked.
            for id in oldValue.codeReceivers.subtracting(settings.codeReceivers) { codeOrder[id] = nil }
        }
    }
    public private(set) var state = ConnectionState.disconnected
    /// The relay that this device belongs to, also while it is offline. Nil after the user disconnects.
    public private(set) var relay: String?
    /// More than 0 while the core closes a connection. It holds a lock on its folder until then, so iOS must not stop the app.
    private var closing = 0
    public var isClosing: Bool { closing > 0 || !late.isEmpty }
    /// Connections that have ended while the core still works for them: an attempt that it finishes, or a text on its way to this session.
    private var late: Set<Int> { pending.filter { $0 != connection } }
    private var pending: Set<Int> = []
    /// iOS gives the app background time while this needs a connection.
    public private(set) var need = ConnectionNeed(isAppVisible: false, hasBackgroundTime: true)
    /// The core cannot read the keys of this device. The user decides with `startAgain` or `disconnect`, and nothing connects before that.
    public private(set) var isStateDamaged = false
    /// Nil when this device is not in a group or not connected.
    public private(set) var group: DeviceGroup?
    /// The other devices of the group.
    public var peers: [Peer] { group?.peers ?? [] }
    public var computers: [Peer] { peers.filter { $0.platform == "macos" || $0.platform == "windows" } }
    @ObservationIgnored private var codeRequests = 0
    /// Reserve each destination before reading the message, so a later code cannot overtake this one.
    @ObservationIgnored private var codeOrder: [String: [UUID]] = [:]
    /// Devices that came into the group and that the user has not seen yet.
    public var newcomers: [Newcomer] { added.filter { device in peers.contains { $0.id == device.id } } }
    /// The core can announce a device before the list of the group has it.
    private var added: [Newcomer] = []
    public private(set) var textOffers: [TextOffer] = []

    @ObservationIgnored public let history: HistoryLibrary
    @ObservationIgnored public let transfers: TransferManager
    @ObservationIgnored public let meetings: Meetings
    @ObservationIgnored public let known = KnownDevices()
    @ObservationIgnored public let traffic: RelayTraffic

    @ObservationIgnored private let core: any Core
    @ObservationIgnored private let files: any PhoneFiles
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let seed: Seed
    @ObservationIgnored private let stateFolder: URL
    @ObservationIgnored private let background: Background
    @ObservationIgnored private let received: ReceivedClips
    @ObservationIgnored private var settingsWriter: StateWriter<SessionSettings>!
    @ObservationIgnored private var isAppVisible = false
    @ObservationIgnored private var hasBackgroundTime = true
    @ObservationIgnored private var unneededSince: Date?
    @ObservationIgnored private var nextConnect = Date.distantPast
    @ObservationIgnored private var nextExpiry = Date.distantPast
    /// Copied text that no device of the group could receive yet.
    @ObservationIgnored private var copiedText: String?
    @ObservationIgnored private var copiedTextEnd = Date.distantPast
    /// Changes when this device leaves a group.
    @ObservationIgnored private var groupsLeft = 0
    /// Changes with each connection, so that the event loop of an old one stops.
    private var connection = 0
    @ObservationIgnored private var isBusy = false
    @ObservationIgnored private var connectProblem: String?

    /// What `open` read from the disk.
    private struct Stored: Sendable {
        let vault: Vault
        let seed: Seed
        let settings: SessionSettings
        let jobs: [TransferJob]
        let closing: [ClosingTransfer]
        let recent: [RecentTransfer]
    }

    /// Reads the saved data in the background and creates the session.
    /// - Parameter deviceName: the name of this device until the user chooses another one.
    public static func open(
        folder: URL, deviceName: String, secrets: any SecretStore, files: any PhoneFiles, core: (any Core)? = nil, clock: any Clock = SystemClock(),
        generateSeed: @escaping @Sendable () throws -> Data = CoreClient.generateSeed
    ) async throws -> RelaySession {
        let core = try core ?? CoreClient()
        let stored = try await inBackground {
            let vault = try Vault.open(folder, secrets)
            let jobs = try vault.load(TransferManager.store, as: [TransferJob].self) ?? []
            vault.removeUnusedWorkFolders(used: jobs.map(\.path))
            return Stored(
                vault: vault, seed: try Seed.loadOrCreate(secrets, generate: generateSeed),
                settings: try vault.load(settingsFile, as: SessionSettings.self) ?? SessionSettings(deviceName: deviceName), jobs: jobs,
                closing: try vault.load(TransferManager.closingStore, as: [ClosingTransfer].self) ?? [],
                // It is only for reading, so a damaged list must not stop the app.
                recent: (try? vault.load(TransferManager.recentStore, as: [RecentTransfer].self)) ?? []
            )
        }
        let store = HistoryStore(stored.vault)
        let history = try await store.load()
        return RelaySession(stored, store, history, unreadableCount: await store.unreadable.count, core: core, files: files, clock: clock)
    }

    private init(_ stored: Stored, _ store: HistoryStore, _ loaded: ClipHistory, unreadableCount: Int, core: any Core, files: any PhoneFiles, clock: any Clock) {
        self.core = core
        self.files = files
        self.clock = clock
        seed = stored.seed
        stateFolder = stored.vault.core
        settings = stored.settings
        relay = stored.settings.autoConnect && !stored.settings.server.isEmpty ? stored.settings.server : nil
        background = Background()
        received = ReceivedClips()
        history = HistoryLibrary(store: store, loaded: loaded, unreadableCount: unreadableCount, files: files, clock: clock, background: background)
        transfers = TransferManager(
            core: core, vault: stored.vault, history: history, files: files, clock: clock, background: background, received: received, saved: stored.jobs,
            closing: stored.closing, recent: stored.recent
        )
        meetings = Meetings(core: core, transfers: transfers, clock: clock, background: background)
        traffic = RelayTraffic(core: core, background: background)
        settingsWriter = StateWriter(read: { [weak self] in self?.settings }) { [vault = stored.vault] in try vault.save(Self.settingsFile, value: $0) }
        received.isWanted = { [weak self] in self?.settings.copiesReceived == true }
        known.change = { [weak self] op, fields in try await self?.background.complete { try await self?.changeDevices(op, fields) } }
        // A new code brings back a suggestion that the user has dismissed.
        meetings.onMet = { [weak self] id in
            guard let self, settings.dismissedContacts.contains(id) else { return }
            background.launch(Self.settingsProblem) { [self] in try await applySettings { $0.dismissedContacts.remove(id) } }
        }
    }

    /// Gets messages for the user about what happened in the background.
    public func onNotice(_ handler: @escaping @MainActor (String) -> Void) { background.onNotice = handler }

    /// Gets received content that belongs on the clipboard of the phone now. It is already in the history.
    public func onCopy(_ handler: @escaping @MainActor (ClipEntry) -> Void) { received.onCopy = handler }

    /// The app calls this when it becomes visible and when it is hidden.
    public func setAppVisible(_ isVisible: Bool) {
        isAppVisible = isVisible
        history.readsPictures = isVisible
        received.isAppVisible = isVisible
        if isVisible { resumeSession() }
        tick()
    }

    /// A shortcut can wake this process before the user opens the app.
    private func resumeSession() {
        if !hasBackgroundTime { transfers.returned() }
        hasBackgroundTime = true
        nextConnect = .distantPast
    }

    /// iOS will stop the hidden app soon. This saves everything and closes the connection, so that
    /// nothing is cut off in the middle. Interrupted transfers continue when the user returns, and a meeting has to start again.
    public func pause() async {
        guard !isAppVisible else { return }
        hasBackgroundTime = false
        codeOrder.removeAll()
        updateNeed()
        // The user can return meanwhile. A new connection must wait, or this would end it.
        let wasBusy = isBusy
        isBusy = true
        defer { if !wasBusy { isBusy = false } }
        // An action that runs now fails when the connection ends.
        await detach()
        await flush()
    }

    /// The app calls this twice a second while it runs.
    public func tick() {
        let now = clock.now
        if now >= nextExpiry { expireHistory() }
        updateNeed()
        if shouldConnect || shouldRest {
            background.launch { [self] in
                // An action of the user can come first.
                if let relay, shouldConnect { try await retryConnect(relay) } else if shouldRest { try await exclusive { await self.detach() } }
            }
        }
        if state == .online || state == .reconnecting { meetings.tick(isOnline: state == .online) }
        transfers.tick()
    }

    public func changeSettings(_ change: @escaping @MainActor (inout SessionSettings) -> Void) async throws {
        try await background.complete { [self] in try await applySettings(change) }
    }

    /// Changes the name that other devices show. An empty name changes nothing.
    public func rename(_ name: String) async throws {
        try await background.complete { [self] in
            var name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxNameLength))
            while name.utf8.count > Self.maxNameBytes { name.removeLast() }
            guard !name.isEmpty, name != settings.deviceName else { return }
            try await applySettings { $0.deviceName = name }
            // Otherwise the core gets the name with the next connection.
            if state == .online || state == .reconnecting { try await tellName() }
        }
    }

    private func tellName() async throws {
        do { try await core.call(.request("rename", ["deviceName": .string(settings.deviceName), "platform": "ios"])) }
        // The core has the name already, and tells the others when it is connected again.
        catch let failure as CoreFailure where failure.error.isTemporary {}
    }

    /// Connects to a relay and returns to the group of this device there. If it fails, `tick` tries again until `disconnect`.
    public func connect(_ server: String) async throws { try await background.complete { [self] in try await exclusive { try await self.attach(server) } } }

    /// Connects as a new device, because the core cannot read the keys of this one. It is then in no group, and the history stays.
    public func startAgain() async throws {
        try await background.complete { [self] in
            guard let relay, isStateDamaged else { return }
            try await exclusive { try await self.attach(relay, reset: true) }
        }
    }

    /// Also ends an attempt to connect, because that can take long while the relay does not answer.
    public func disconnect() async throws {
        try await background.complete { [self] in
            if state == .connecting { try await end() } else { try await exclusive { try await self.end() } }
        }
    }

    private func end() async throws {
        relay = nil
        codeOrder.removeAll()
        isStateDamaged = false
        transfers.consent.withdraw()
        meetings.hideGroup()
        await detach()
        try await applySettings { $0.autoConnect = false }
    }

    /// Creates a group with only this device in it.
    public func createGroup() async throws { try await changeGroup("create_group", isMember: false) }

    /// When this fails, `forgetGroup` still works.
    public func leaveGroup() async throws { try await changeGroup("leave_group", isMember: true) }

    /// Ends the group only on this device, also while the relay does not answer. The others see it until one of them removes it.
    public func forgetGroup() async throws { try await background.complete { [self] in try await exclusive { try await self.changeDevices("forget_group") } } }

    public func removeDevice(_ peer: Peer) async throws { try await changeGroup("remove_device", ["deviceId": .string(peer.id)], isMember: true) }

    /// Takes back that this phone has added a device, with everybody who came in through it.
    public func undoJoin(_ device: Newcomer) async throws { try await changeGroup("undo_join", ["deviceId": .string(device.id)], isMember: true) }

    /// The user has seen the new device.
    public func dismiss(_ device: Newcomer) { added.removeAll { $0.id == device.id } }

    private func changeGroup(_ op: String, _ fields: [String: JSON] = [:], isMember: Bool) async throws {
        try await background.complete { [self] in
            try await exclusive { [self] in
                guard state == .online else { throw SessionError("SendCopy is not connected.") }
                if (group != nil) != isMember { throw SessionError(isMember ? "This device is not in a group." : "Leave the current group first.") }
                try await changeDevices(op, fields)
            }
        }
    }

    /// Reads the devices again also after a failure, because the core may have changed them before.
    private func changeDevices(_ op: String, _ fields: [String: JSON] = [:]) async throws {
        var problem: (any Error)?
        do { try await core.call(.request(op, fields)) } catch { problem = error }
        await refreshDevices()
        if let problem { throw problem }
    }

    /// Answers a text of `textOffers`. Accepted text enters the history.
    public func answerText(_ offer: TextOffer, accept: Bool) async throws {
        try await background.complete { [self] in
            guard textOffers.contains(offer) else { return }
            textOffers.removeAll { $0 == offer }
            do { try await core.call(.request("answer_text", ["messageId": .string(offer.id), "accept": .bool(accept)])) }
            // iOS has paused the app meanwhile, and the core forgot the text with the connection. It is still here, only its sender does not hear of the answer.
            catch let failure as CoreFailure where failure.error.code == "disconnected" || failure.error.reason == "unavailable" {}
            if accept { receive(offer.text, from: offer.senderName) }
        }
    }

    /// Sends what another app shared. Its text and images also enter the history.
    public func send(_ content: SharedContent, to peer: Peer) async throws {
        try await background.complete { [self] in
            try await transfers.send(content.outgoing(origin: settings.deviceName, now: clock.now), to: peer)
            background.launch { [self] in try await finish(content) }
        }
    }

    /// The same for a device that is not in the group.
    public func shareByCode(_ content: SharedContent) async throws {
        try await background.complete { [self] in
            try await meetings.share(content.outgoing(origin: settings.deviceName, now: clock.now))
            background.launch { [self] in try await finish(content) }
        }
    }

    /// Puts text and images into the history, and returns how many items it added.
    @discardableResult
    public func remember(_ content: SharedContent) async throws -> Int {
        try await background.complete { [self] in
            let before = groupsLeft
            let added = try await finish(content)
            if added > 0, before == groupsLeft { shareCopy(content) }
            return added
        }
    }

    /// Deletes the private copies of content that the user does not want to send after all.
    public func release(_ content: SharedContent) {
        guard let folder = content.folder else { return }
        background.launch { try await inBackground { try Vault.remove(folder) } }
    }

    /// Saves everything and closes the connection for good. The app itself never needs this.
    public func close() async {
        relay = nil
        connection += 1
        transfers.offline()
        await flush()
        background.close()
        core.close()
    }

    private func flush() async {
        // Nobody is left to read a message, and the other parts can still be saved.
        try? await history.flush()
        try? await transfers.flush()
        try? await settingsWriter.save()
    }

    private func attach(_ server: String, reset: Bool = false) async throws {
        guard let address = RelayAddress.normalize(server) else { throw SessionError("Enter a relay address with https://.") }
        relay = address
        await detach()
        state = .connecting
        let current = connection
        // An attempt that is over still locks the folder, until the core has finished it and heard of the end below.
        pending.insert(current)
        defer { pending.remove(current) }
        // iOS paused the app, or the user disconnected. The core finishes the attempt nevertheless.
        func mustContinue() throws { if current != connection { throw SessionError("The connection was interrupted.") } }
        do {
            let name = settings.deviceName
            try await core.connect(ConnectionSettings(server: address, folder: stateFolder, seed: seed, deviceName: name, reset: reset))
            try mustContinue()
            // Without this step the device would look connected but miss its group.
            show(try await core.call(.request("devices"), on: .local))
            try mustContinue()
            if name != settings.deviceName { background.launch { [self] in try await tellName() } }
        } catch {
            if current == connection {
                nextConnect = clock.now + Self.connectPause
                if (error as? CoreFailure)?.error.reason == "state_damaged" { isStateDamaged = true }
            }
            await detach()
            throw error
        }
        isStateDamaged = false
        connectProblem = nil
        state = .online
        settings.server = address
        if address != RelayAddress.sendCopy { settings.ownServer = address }
        settings.autoConnect = true
        settingsWriter.changed()
        background.launch(Self.settingsProblem) { [self] in try await settingsWriter.save() }
        background.launch { [self] in try await listen(current) }
        refresh()
    }

    /// Reports a problem once, not at each attempt.
    private func retryConnect(_ server: String) async throws {
        do { try await exclusive { try await self.attach(server) } } catch {
            // The user gets a question about damaged keys.
            if !hasBackgroundTime || relay == nil || isStateDamaged || error.localizedDescription == connectProblem { return }
            connectProblem = error.localizedDescription
            throw error
        }
    }

    private func detach() async {
        closing += 1
        defer { closing -= 1 }
        connection += 1
        meetings.offline()
        goOffline(.disconnected)
        show(.null)
        // The senders of these texts have heard already that they arrived.
        while let event = try? await core.call(.request("next_event", ["timeoutMs": 1]), on: .own) { keepText(event) }
        // The command thread may wait for the relay.
        _ = try? await core.call(.request("disconnect"), on: .local)
    }

    /// Waits for events. The core reconnects while this waits.
    private func listen(_ current: Int) async throws {
        while current == connection {
            do {
                pending.insert(current)
                defer { pending.remove(current) }
                let event = try await core.call(.request("next_event", ["timeoutMs": 25_000]), on: .events)
                if current == connection { try await handle(event["name"].text ?? "", event["data"]) } else {
                    keepText(event)
                    try await history.flush()
                }
            } catch let failure as CoreFailure {
                if failure.error.code == "timeout" { continue }
                if current != connection { return }
                goOffline(.reconnecting)
                await refreshDevices()
                try await Task.sleep(for: Self.listenPause)
            } catch { background.notify(error.localizedDescription) }
        }
    }

    private func handle(_ name: String, _ data: JSON) async throws {
        switch name {
        case "core-offline":
            goOffline(.reconnecting)
            await refreshDevices()
        case "core-resync":
            state = .online
            refresh()
        case "devices-changed": await refreshDevices()
        case "offers-changed": background.launch { [self] in await transfers.refreshOffers() }
        case "requests-changed": await meetings.refreshRequests()
        case "meeting": try await meetings.handle(data)
        case "member-added":
            guard let id = data["deviceId"].text else { return }
            added.removeAll { $0.id == id }
            added.append(Newcomer(id: id, name: data["deviceName"].text ?? "A new device", addedBy: data["addedBy"].text))
            await refreshDevices()
        case "removed-from-group":
            await refreshDevices()
            background.notify(data["by"].text.map { "\($0) removed this device from the group." } ?? "This device is no longer in the group.")
            background.launch { [self] in await transfers.refreshOffers() }
        case "relay-usage-warning": traffic.warn(data)
        case "text":
            guard let text = data["text"].text, !text.isEmpty else { return }
            let sender = Self.senderName(data)
            receive(text, from: sender)
            background.notify("Received text from \(sender). \(received.hint)")
        case "text-waiting": ask(about: data)
        default: break
        }
    }

    /// The connection has ended, but the core gives this text to nobody else.
    private func keepText(_ event: JSON) {
        switch event["name"].text {
        case "text": if let text = event["data"]["text"].text, !text.isEmpty { receive(text, from: Self.senderName(event["data"])) }
        case "text-waiting": ask(about: event["data"])
        default: break
        }
    }

    private func ask(about data: JSON) {
        guard let id = data["messageId"].text else { return }
        // After a new connection a device can use an ID again.
        textOffers = textOffers.filter { $0.id != id }.suffix(Self.maxTextOffers - 1) + [TextOffer(id: id, text: data["text"].text ?? "", senderName: Self.senderName(data))]
    }

    private func receive(_ text: String, from sender: String) {
        let entry = ClipEntry(text: text, origin: sender, now: clock.now)
        history.add(entry)
        received.accept(entry)
    }

    /// Events are only hints, so everything is read again after a gap.
    private func refresh() {
        guard let relay else { return }
        transfers.online(relay)
        meetings.refresh()
        traffic.refresh()
        background.launch { [self] in await refreshDevices() }
    }

    private func refreshDevices() async {
        let current = connection
        guard let devices = try? await core.call(.request("devices"), on: .local), current == connection else { return }
        show(devices)
    }

    /// Takes over the answer of `devices`. Without a connection there is none.
    private func show(_ devices: JSON) {
        let new = DeviceGroup(parsing: devices["group"])
        if new != group { group = new }
        if state != .disconnected {
            if group == nil || group?.isUsable == true {
                let members = Set(peers.map(\.id))
                if !settings.codeReceivers.isSubset(of: members) {
                    settings.codeReceivers.formIntersection(members)
                    settingsWriter.changed()
                    background.launch(Self.settingsProblem) { [self] in try await settingsWriter.save() }
                }
            }
            meetings.groupChanged(group)
            if group == nil {
                added = []
                groupsLeft += 1
                // It was for the devices of the group that this one has left.
                if let copiedText { received.groupText.failed(copiedText) }
                copiedText = nil
            }
        }
        known.show(devices)
        if copiedText != nil { background.launch { [self] in try await sendCopiedText() } }
    }

    private func goOffline(_ state: ConnectionState) {
        transfers.offline()
        traffic.offline()
        self.state = state
    }

    /// Shortcuts supplies text, without a verified sender or messaging app.
    public func sendVerificationCode(in message: String) async throws {
        let results = try await sendCodes(.shortcut(message))
        if results.contains(where: { $0.status != .received }) {
            throw SessionError(results.map { "\($0.name) — \($0.status.rawValue)" }.joined(separator: "\n"))
        }
    }

    public func sendTestCode() async throws -> [CodeDelivery] { try await sendCodes(.test) }

    private enum CodeInput { case shortcut(String), test }

    private func sendCodes(_ input: CodeInput) async throws -> [CodeDelivery] {
        let selected = settings.codeReceivers
        guard !selected.isEmpty else { throw SessionError("Choose a computer in SendCopy Settings under Send Verification Codes.") }
        let ticket = UUID()
        for id in selected { codeOrder[id, default: []].append(ticket) }
        // Also release reservations for unrelated messages, cancellation and failed connections.
        defer { for id in selected { releaseCode(ticket, for: id) } }

        let code: String, source: String, app: String
        switch input {
        case .shortcut(let message):
            let found = try await core.call(.request("find_code", ["text": .string(message)]), on: .local)
            guard let value = found["code"].text else { return [] }
            (code, source, app) = (value, "Shortcuts", "Shortcuts")
        case .test:
            (code, source, app) = ("482913", "Test code", "SendCopy")
        }
        try Task.checkCancellation()
        guard let server = relay, !isStateDamaged else { throw SessionError("Connect this device in SendCopy first.") }
        guard selected.contains(where: { codeOrder[$0]?.contains(ticket) == true }) else { throw SessionError("Sending was cancelled.") }
        codeRequests += 1
        defer { codeRequests -= 1; updateNeed() }
        resumeSession()
        tick()
        let deadline = ContinuousClock.now + .seconds(8)
        while true {
            try Task.checkCancellation()
            guard hasBackgroundTime, server == relay, !isStateDamaged else { throw SessionError("SendCopy was disconnected.") }
            let targets = computers.filter { selected.contains($0.id) && settings.codeReceivers.contains($0.id) }
            guard !selected.isDisjoint(with: settings.codeReceivers) else { throw SessionError("No selected computer is still in this group.") }
            let timedOut = ContinuousClock.now >= deadline
            if state == .online, group?.isUsable == true, !targets.isEmpty, targets.contains(where: \.isOnline) || timedOut {
                let fields: [String: JSON] = ["code": .string(code), "source": .string(source), "app": .string(app)]
                return try await withThrowingTaskGroup(of: CodeDelivery.self) { group in
                    for peer in targets {
                        group.addTask { [self] in
                            try await deliverCode(fields, to: peer, on: server, ticket: ticket)
                        }
                    }
                    var results: [CodeDelivery] = []
                    for try await result in group { results.append(result) }
                    return results.sorted { $0.name < $1.name }
                }
            }
            guard !timedOut else { throw SessionError("No selected computer is online in SendCopy.") }
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    private func releaseCode(_ ticket: UUID, for id: String) {
        codeOrder[id]?.removeAll { $0 == ticket }
        if codeOrder[id]?.isEmpty == true { codeOrder[id] = nil }
    }

    private func deliverCode(_ fields: [String: JSON], to peer: Peer, on server: String, ticket: UUID) async throws -> CodeDelivery {
        defer { releaseCode(ticket, for: peer.id) }
        func result(_ status: CodeDelivery.Status) -> CodeDelivery { CodeDelivery(id: peer.id, name: peer.name, status: status) }
        while let line = codeOrder[peer.id], line.contains(ticket), line.first != ticket {
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        guard codeOrder[peer.id]?.first == ticket, settings.codeReceivers.contains(peer.id), hasBackgroundTime, server == relay else { return result(.cancelled) }
        guard state == .online, group?.isUsable == true, computers.contains(where: { $0.id == peer.id && $0.isOnline }) else { return result(.offline) }
        var request = fields
        request["deviceId"] = .string(peer.id)
        do {
            let answer = try await core.call(.request("send_code", request), on: .own)
            return result(answer["state"].text == "received" ? .received : .unconfirmed)
        } catch {
            try Task.checkCancellation()
            return result(.failed)
        }
    }

    /// Sends copied text to the group when the user wants that. The phone may still be connecting.
    private func shareCopy(_ content: SharedContent) {
        guard settings.sharesCopies, !content.isSensitive, content.files.isEmpty else { return }
        // An unsent text can come again, and otherwise this one takes its place.
        if let copiedText { received.groupText.failed(copiedText) }
        copiedText = received.groupText.next(content.text)
        guard copiedText != nil else { return }
        copiedTextEnd = clock.now + Self.copyPatience
        background.launch { [self] in try await sendCopiedText() }
    }

    private func sendCopiedText() async throws {
        guard let text = copiedText else { return }
        if clock.now >= copiedTextEnd || !settings.sharesCopies {
            copiedText = nil
            received.groupText.failed(text)
        } else if state == .online, group?.isUsable == true, peers.contains(where: \.isOnline) {
            copiedText = nil
            do {
                let answers = try await core.call(.request("send_text_to_group", ["text": .string(text)]), on: .own).array ?? []
                // A device that is offline is no problem. When all are, the user can copy the text again.
                let reached = answers.filter { $0["state"].text != "offline" }
                if reached.isEmpty { return received.groupText.failed(text) }
                let unsure = reached.filter { $0["state"].text != "received" }.map { answer in peers.first { $0.id == answer["deviceId"].text }?.name ?? "Another device" }
                background.notify(unsure.isEmpty ? "Copied text sent to your group." : "\(unsure.joined(separator: " and ")) may not have received the text.")
            } catch {
                received.groupText.failed(text)
                throw error
            }
        }
    }

    private var shouldConnect: Bool { !isBusy && relay != nil && !isStateDamaged && need.isConnectionNeeded && state == .disconnected && clock.now >= nextConnect }

    /// Nobody needs the connection, so the phone can save its battery.
    private var shouldRest: Bool { !isBusy && state != .disconnected && unneededSince.map { clock.now >= $0 + Self.idlePause } ?? false }

    private func updateNeed() {
        let now = clock.now
        var new = ConnectionNeed(
            isAppVisible: isAppVisible, hasBackgroundTime: hasBackgroundTime, isPreparing: transfers.isPreparing, jobs: transfers.jobs.filter { $0.server == relay },
            offers: transfers.offers, hasTextOffer: !textOffers.isEmpty, share: meetings.share, isMeeting: meetings.current != nil, sendsCode: codeRequests > 0
        )
        // Without a relay there is nothing to stay connected to.
        if relay == nil { new = ConnectionNeed(isAppVisible: isAppVisible, hasBackgroundTime: hasBackgroundTime) }
        if new != need { need = new }
        unneededSince = need.isConnectionNeeded ? nil : unneededSince ?? now
    }

    /// Text and images enter the history, and then nothing needs the private copies any more.
    @discardableResult
    private func finish(_ content: SharedContent) async throws -> Int {
        let origin = settings.deviceName
        let files = files
        var added = 0
        // One after another, because the pictures of a large share do not fit into the memory together.
        for image in content.files where image.isImage {
            let png = try await inBackground { files.png(of: image) }
            if let png, png.count <= Self.maxPartBytes, PngImage.isSafe(png), let entry = ClipEntry(created: clock.now, origin: origin, parts: [ClipPart(.png, png)], files: []), history.add(entry) { added += 1 }
        }
        if let text = content.textEntry(origin: origin, now: clock.now), history.add(text) { added += 1 }
        try await history.flush()
        release(content)
        return added
    }

    private func applySettings(_ change: (inout SessionSettings) -> Void) async throws {
        let before = settings
        change(&settings)
        let new = settings
        settingsWriter.changed()
        do { try await settingsWriter.save() } catch {
            // The settings show what is on the disk.
            if settings == new { settings = before }
            throw error
        }
        expireHistory()
    }

    private func expireHistory() {
        nextExpiry = clock.now + Self.expiryPause
        if settings.keepDays > 0 { history.removeOlder(than: settings.keepDays) }
    }

    /// Actions that change the connection or the group do not overlap.
    private func exclusive(_ action: @MainActor () async throws -> Void) async throws {
        if isBusy { throw SessionError("Wait until the current action is finished.") }
        isBusy = true
        defer { isBusy = false }
        try await action()
    }

    private static func senderName(_ data: JSON) -> String {
        let name = data["deviceName"].text ?? ""
        return name.isEmpty ? "another device" : name
    }
}

extension DeviceGroup {
    /// Nil when this device is in no group.
    init?(parsing group: JSON) {
        guard let members = group["members"].array else { return nil }
        let conflict: Conflict? = group["warning"] == .null ? nil : group["warning"]["deviceName"].text.map { .with(name: $0) } ?? .unclear
        self.init(words: group["pairingCode"].text, isStopped: group["isStopped"].flag == true, conflict: conflict, peers: members.compactMap(Peer.init(parsing:)))
    }
}

extension Peer {
    init?(parsing device: JSON) {
        guard let id = device["deviceId"].text else { return nil }
        self.init(id: id, name: device["deviceName"].text ?? "Device", platform: device["platform"].text ?? "", isOnline: device["isConnected"].flag == true)
    }
}
