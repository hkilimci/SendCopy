import Domain
import Foundation
import Observation

/// `reconnecting` means that the core restores a lost connection on its own.
public enum ConnectionState: Sendable { case disconnected, connecting, online, reconnecting }

public enum Appearance: String, Codable, Sendable, CaseIterable { case system, light, dark }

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
        copiesReceived = try saved.decodeIfPresent(Bool.self, forKey: .copiesReceived) ?? copiesReceived
        dismissedContacts = try saved.decodeIfPresent(Set<String>.self, forKey: .dismissedContacts) ?? dismissedContacts
    }
}

/// Text that another device wants to put into the history.
public struct TextOffer: Equatable, Sendable {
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
    /// The relay drops a text offer that nobody answers after this time.
    private static let textOfferTime: TimeInterval = 2 * 60
    /// The relay refuses for good. Other reasons can pass, for example a failure of its storage.
    private static let rejected = "rejected"
    private static let approvalRequired = "approval_required"
    private static let joinPause: TimeInterval = 30
    private static let requestPause: TimeInterval = 60
    /// An older text would surprise the user on the other devices.
    private static let copyPatience: TimeInterval = 60

    public private(set) var settings: SessionSettings
    public private(set) var state = ConnectionState.disconnected
    /// The relay that this device belongs to, also while it is offline. Nil after the user disconnects.
    public private(set) var relay: String?
    /// iOS gives the app background time while this needs a connection.
    public private(set) var need = ConnectionNeed(isAppVisible: false, hasBackgroundTime: true)
    /// Nil when this device is not in a group or not connected.
    public private(set) var pairingCode: String?
    /// The pairing code of the group that this phone asked to join.
    public private(set) var joining: String?
    /// Devices that want to join the group of this phone.
    public private(set) var joinRequests: [JoinRequest] = []
    /// The other devices of the group.
    public private(set) var peers: [Peer] = []
    public private(set) var textOffer: TextOffer?
    @ObservationIgnored private var textOfferEnd = Date.distantFuture

    @ObservationIgnored public let history: HistoryLibrary
    @ObservationIgnored public let transfers: TransferManager
    @ObservationIgnored public let codes: OneTimeCodes
    @ObservationIgnored public let known: KnownDevices
    @ObservationIgnored public let traffic: RelayTraffic

    @ObservationIgnored private let core: any Core
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let files: any PhoneFiles
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let identity: DeviceIdentity
    @ObservationIgnored private let background: Background
    @ObservationIgnored private let received: ReceivedClips
    @ObservationIgnored private var settingsWriter: StateWriter<SessionSettings>!
    @ObservationIgnored private var isAppVisible = false
    @ObservationIgnored private var hasBackgroundTime = true
    @ObservationIgnored private var unneededSince: Date?
    @ObservationIgnored private var nextConnect = Date.distantPast
    @ObservationIgnored private var nextExpiry = Date.distantPast
    @ObservationIgnored private var nextJoinCheck = Date.distantPast
    @ObservationIgnored private var nextRequestCheck = Date.distantPast
    /// Copied text that no device of the group could receive yet.
    @ObservationIgnored private var copiedText: String?
    @ObservationIgnored private var copiedTextEnd = Date.distantPast
    /// Changes with each connection, so that the event loop of an old one stops.
    @ObservationIgnored private var connection = 0
    @ObservationIgnored private var isBusy = false
    @ObservationIgnored private var connectProblem: String?
    /// The name that the relay got from this connection.
    @ObservationIgnored private var announcedName: String?

    /// What `open` read from the disk.
    private struct Stored: Sendable {
        let vault: Vault
        let identity: DeviceIdentity
        let settings: SessionSettings
        let jobs: [TransferJob]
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
                vault: vault, identity: try DeviceIdentity.loadOrCreate(secrets, generateSeed: generateSeed),
                settings: try vault.load(settingsFile, as: SessionSettings.self) ?? SessionSettings(deviceName: deviceName), jobs: jobs,
                // It is only for reading, so a damaged list must not stop the app.
                recent: (try? vault.load(TransferManager.recentStore, as: [RecentTransfer].self)) ?? []
            )
        }
        let store = HistoryStore(stored.vault)
        let history = try await store.load()
        return RelaySession(stored, store, history, unreadableCount: await store.unreadable.count, core: core, secrets: secrets, files: files, clock: clock)
    }

    private init(
        _ stored: Stored, _ store: HistoryStore, _ loaded: ClipHistory, unreadableCount: Int, core: any Core, secrets: any SecretStore, files: any PhoneFiles, clock: any Clock
    ) {
        self.core = core
        self.secrets = secrets
        self.files = files
        self.clock = clock
        identity = stored.identity
        settings = stored.settings
        relay = stored.settings.autoConnect && !stored.settings.server.isEmpty ? stored.settings.server : nil
        background = Background()
        received = ReceivedClips()
        history = HistoryLibrary(store: store, loaded: loaded, unreadableCount: unreadableCount, files: files, clock: clock, background: background)
        transfers = TransferManager(
            core: core, vault: stored.vault, history: history, files: files, clock: clock, background: background, received: received, saved: stored.jobs,
            recent: stored.recent
        )
        codes = OneTimeCodes(core: core, history: history, transfers: transfers, clock: clock, background: background, received: received)
        known = KnownDevices(core: core, background: background)
        traffic = RelayTraffic(core: core, background: background)
        settingsWriter = StateWriter(read: { [weak self] in self?.settings }) { [vault = stored.vault] in try vault.save(Self.settingsFile, value: $0) }
        received.isWanted = { [weak self] in self?.settings.copiesReceived == true }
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
        if isVisible {
            if !hasBackgroundTime { transfers.returned() }
            hasBackgroundTime = true
            // The user looks at the app now, so do not wait for the next attempt.
            nextConnect = .distantPast
        }
        tick()
    }

    /// iOS will stop the hidden app soon. This saves everything and closes the connection, so that
    /// nothing is cut off in the middle. Interrupted transfers continue when the user returns.
    public func pause() async {
        guard !isAppVisible else { return }
        hasBackgroundTime = false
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
        if textOffer != nil, now >= textOfferEnd { textOffer = nil }
        updateNeed()
        if shouldConnect || shouldRest {
            background.launch { [self] in
                // An action of the user can come first.
                if let relay, shouldConnect { try await retryConnect(relay) } else if shouldRest { try await exclusive { await self.detach() } }
            }
        }
        if state == .online {
            codes.tick()
            // The relay also announces both, but an announcement can get lost.
            if joining != nil, now >= nextJoinCheck { background.launch { [self] in try await checkJoin() } }
            if pairingCode != nil, now >= nextRequestCheck { background.launch { [self] in await refreshJoinRequests() } }
        }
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
            // Otherwise the relay gets the name with the next connection.
            if state == .online { try await announceName() }
        }
    }

    /// The core signs in again with the name that it knows, so a name that the user changed meanwhile has to follow.
    private func announceName() async throws {
        let name = settings.deviceName
        guard name != announcedName else { return }
        announcedName = name
        do { try await core.call(.request("update_device_info", ["deviceName": .string(name), "platform": "ios"])) } catch {
            // The next connection tries again.
            announcedName = nil
            throw error
        }
    }

    /// Connects to a relay and returns to the group of this device there. If it fails, `tick` tries again until `disconnect`.
    public func connect(_ server: String) async throws { try await background.complete { [self] in try await exclusive { try await self.attach(server) } } }

    /// Also ends an attempt to connect, because that can take long while the relay does not answer.
    public func disconnect() async throws {
        try await background.complete { [self] in
            if state == .connecting { try await end() } else { try await exclusive { try await self.end() } }
        }
    }

    private func end() async throws {
        relay = nil
        joining = nil
        transfers.consent.withdraw()
        await detach()
        try await applySettings { $0.autoConnect = false }
    }

    /// Creates a group with a new pairing code. Each device that enters the code needs the yes of a member.
    public func createGroup() async throws {
        try await background.complete { [self] in
            try await exclusive { [self] in
                try requireGroup(false)
                let answer = try await core.call(.request("generate_pairing_code", ["approval": .bool(true)]))
                guard let code = answer["pairingCode"].text else { throw SessionError("The relay sent no pairing code.") }
                try await pair(code)
            }
        }
    }

    /// Returns false when a member of the group must accept this phone first. `joining` then has the code, and the phone joins by itself.
    @discardableResult
    public func joinGroup(_ pairingCode: String) async throws -> Bool {
        try await background.complete { [self] in
            let typed = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var isMember = false
            try await exclusive { [self] in
                try requireGroup(false)
                do {
                    try await pair(typed)
                    isMember = true
                } catch let failure as CoreFailure where failure.error.reason == Self.approvalRequired {
                    nextJoinCheck = clock.now + Self.joinPause
                    try await waitForApproval(typed)
                }
            }
            return isMember
        }
    }

    /// Withdraws the request of `joinGroup`.
    public func cancelJoin() async throws {
        try await background.complete { [self] in
            try await waitForApproval(nil)
            try await core.call(.request("cancel_join"))
        }
    }

    /// The answer can take a while, so the request also survives the end of the app.
    private func waitForApproval(_ pairingCode: String?) async throws {
        guard let relay else { return }
        joining = pairingCode
        try await inBackground { [secrets] in
            if let pairingCode { try secrets.write(Self.joinSecret(relay), Data(pairingCode.utf8)) } else { try secrets.remove(Self.joinSecret(relay)) }
        }
    }

    /// Any member can answer.
    public func answerJoin(_ request: JoinRequest, accept: Bool) async throws {
        try await background.complete { [self] in
            defer { background.launch { [self] in await refreshJoinRequests() } }
            try await core.call(.request("answer_join", ["deviceId": .string(request.deviceId), "accept": .bool(accept)]))
            joinRequests.removeAll { $0.deviceId == request.deviceId }
        }
    }

    public func leaveGroup() async throws {
        try await background.complete { [self] in
            try await exclusive { [self] in
                try requireGroup(true)
                try await core.call(.request("leave_group"))
                try await forgetGroup()
            }
        }
    }

    public func removeDevice(_ peer: Peer) async throws {
        try await background.complete { [self] in
            try await exclusive { [self] in
                try requireGroup(true)
                try await core.call(.request("remove_device", ["deviceId": .string(peer.id)]))
                peers.removeAll { $0.id == peer.id }
            }
        }
    }

    /// Answers `textOffer`. Accepted text arrives in the history.
    public func answerText(accept: Bool) async throws {
        try await background.complete { [self] in
            guard let offer = textOffer else { return }
            // It is also over when the answer fails, because then the relay has already dropped it.
            textOffer = nil
            try await core.call(.request(accept ? "clipboard_accept" : "clipboard_reject", ["offerId": .string(offer.id)]))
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
            try await codes.share(content.outgoing(origin: settings.deviceName, now: clock.now))
            background.launch { [self] in try await finish(content) }
        }
    }

    /// Puts text and images into the history, and returns how many items it added.
    @discardableResult
    public func remember(_ content: SharedContent) async throws -> Int {
        try await background.complete { [self] in
            let added = try await finish(content)
            if added > 0 { shareCopy(content) }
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

    private func attach(_ server: String) async throws {
        guard let address = RelayAddress.normalize(server) else { throw SessionError("Enter a relay address with https://.") }
        relay = address
        await detach()
        state = .connecting
        let current = connection
        // iOS paused the app, or the user disconnected. The core finishes the attempt nevertheless.
        func mustContinue() throws { if current != connection { throw SessionError("The connection was interrupted.") } }
        do {
            let name = settings.deviceName
            try await core.connect(server: RelayAddress.toConnect(address), identity: identity, deviceName: name)
            try mustContinue()
            let (saved, asked) = try await inBackground { [secrets] in
                let saved = try secrets.read(Self.groupSecret(address))
                return (saved, saved == nil ? try secrets.read(Self.joinSecret(address)) : nil)
            }
            try mustContinue()
            joining = asked.map { String(decoding: $0, as: UTF8.self) }
            // Without this step the device would look connected but miss its group.
            if let saved { try await reattach(String(decoding: saved, as: UTF8.self)) }
            try mustContinue()
            announcedName = name
        } catch {
            nextConnect = clock.now + Self.connectPause
            await detach()
            throw error
        }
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
            if !hasBackgroundTime || relay == nil || error.localizedDescription == connectProblem { return }
            connectProblem = error.localizedDescription
            throw error
        }
    }

    private func detach() async {
        connection += 1
        announcedName = nil
        codes.cancel()
        loseGroupState()
        goOffline(.disconnected)
        // On its own thread, because the command thread may wait for the relay.
        _ = try? await core.call(.request("disconnect"), on: .own)
    }

    /// Waits for relay events. The core reconnects while this waits.
    private func listen(_ current: Int) async throws {
        while current == connection {
            do {
                let event = try await core.call(.request("next_event", ["timeoutMs": 25_000]), on: .events)
                if current == connection { try await handle(event["name"].text ?? "", event["data"]) }
            } catch let failure as CoreFailure {
                if failure.error.code == "timeout" { continue }
                if current != connection { return }
                goOffline(.reconnecting)
                try await Task.sleep(for: Self.listenPause)
            } catch { background.notify(error.localizedDescription) }
        }
    }

    private func handle(_ name: String, _ data: JSON) async throws {
        switch name {
        case "core-offline": goOffline(.reconnecting)
        case "core-resync":
            state = .online
            if data["membership"].text == "lost" { try await loseGroup() }
            // Events got lost. The relay sends the device list again after this.
            else if data["cause"].text == "overflow", let group = pairingCode { background.launch { [self] in await recover(group) } }
            refresh()
        case "transfer-v2-offers": background.launch { [self] in await transfers.refreshOffers() }
        case "devices-updated":
            peers = (data["devices"].array ?? []).compactMap(Peer.init(parsing:)).filter { $0.id != identity.id }
            background.launch { [self] in try await sendCopiedText() }
        case "join-requests-changed": background.launch { [self] in await refreshJoinRequests() }
        case "join-answered": background.launch { [self] in try await checkJoin() }
        case "known-devices-changed": background.launch { [self] in await known.refresh() }
        case "relay-usage-warning": traffic.warn(data)
        case "device-removed":
            // The message can be about a group that this device already left.
            guard let group = pairingCode, data["pairingCode"].text ?? group == group else { return }
            try await loseGroup()
            background.launch { [self] in await transfers.refreshOffers() }
        case "clipboard-update":
            guard let text = data["text"].text, !text.isEmpty else { return }
            let sender = Self.senderName(data)
            let entry = ClipEntry(text: text, origin: sender, now: clock.now)
            history.add(entry)
            received.accept(entry)
            background.notify("Received text from \(sender). \(received.hint)")
        case "clipboard-incoming":
            guard let id = data["clipboardTransferId"].text else { return }
            textOffer = TextOffer(id: id, text: data["text"].text ?? "", senderName: Self.senderName(data))
            textOfferEnd = clock.now + Self.textOfferTime
        case "one-time-file-ready-to-send": background.launch { [self] in try await codes.claimed(data) }
        default: break
        }
    }

    /// Events are only hints, so everything the relay knows is read again after a gap.
    private func refresh() {
        guard let relay else { return }
        transfers.online(relay)
        nextJoinCheck = .distantPast
        nextRequestCheck = .distantPast
        background.launch { [self] in try await announceName() }
        background.launch { [self] in try await codes.check() }
        background.launch { [self] in await known.refresh() }
    }

    private func goOffline(_ state: ConnectionState) {
        transfers.offline()
        known.offline()
        traffic.offline()
        peers = []
        joinRequests = []
        textOffer = nil
        self.state = state
    }

    private func pair(_ code: String) async throws {
        guard let relay else { throw SessionError("SendCopy is not connected.") }
        try await core.call(.request("pair", ["pairingCode": .string(code)]))
        try await inBackground { [secrets] in try secrets.write(Self.groupSecret(relay), Data(code.utf8)) }
        if state == .online { pairingCode = code }
        if joining != nil { try await waitForApproval(nil) }
    }

    /// Joins when a member accepted this phone.
    private func checkJoin() async throws {
        guard let wanted = joining else { return }
        let current = connection
        nextJoinCheck = clock.now + Self.joinPause
        // Without an answer, the next check asks again.
        guard let answer = try? await core.call(.request("join_state", ["pairingCode": .string(wanted)])), joining == wanted, current == connection else { return }
        switch answer["state"].text {
        // Another action can run now. The next check then joins.
        case "approved" where isBusy: nextJoinCheck = .distantPast
        case "approved":
            do { try await exclusive { try await self.pair(wanted) } } catch let failure as CoreFailure where failure.error.reason == Self.rejected {
                // For example, the group is full now. Another attempt would get the same answer.
                background.launch { [self] in try await cancelJoin() }
                throw failure
            }
            background.notify("This device joined the group.")
        case "none":
            try await waitForApproval(nil)
            background.notify("The group did not accept this device, or the request is too old. You can ask again.")
        default: break
        }
    }

    private func refreshJoinRequests() async {
        guard let group = pairingCode else { return }
        nextRequestCheck = clock.now + Self.requestPause
        guard let list = try? await core.call(.request("join_requests")), pairingCode == group, state == .online else { return }
        joinRequests = (list.array ?? []).compactMap(JoinRequest.init(parsing:))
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
        } else if state == .online, pairingCode != nil, peers.contains(where: \.isOnline) {
            copiedText = nil
            do { try await core.call(.request("send_text_to_group", ["text": .string(text)])) } catch {
                received.groupText.failed(text)
                throw error
            }
            background.notify("Copied text sent to your group.")
        }
    }

    private func reattach(_ code: String) async throws {
        do {
            try await core.call(.request("reattach", ["pairingCode": .string(code)]))
            pairingCode = code
        } catch let failure as CoreFailure where failure.error.reason == "membership_unavailable" { try await loseGroup() }
    }

    /// Without an answer the device list could stay wrong, so `tick` connects again.
    private func recover(_ code: String) async {
        let current = connection
        do { try await reattach(code) } catch { if current == connection { await detach() } }
    }

    private func loseGroup() async throws {
        try await forgetGroup()
        background.notify("This device is no longer in the group. Enter the pairing code to ask to join again.")
    }

    private func forgetGroup() async throws {
        loseGroupState()
        guard let relay else { return }
        try await inBackground { [secrets] in try secrets.remove(Self.groupSecret(relay)) }
    }

    private func loseGroupState() {
        pairingCode = nil
        peers = []
        joinRequests = []
    }

    private var shouldConnect: Bool { !isBusy && relay != nil && need.isConnectionNeeded && state == .disconnected && clock.now >= nextConnect }

    /// Nobody needs the connection, so the phone can save its battery.
    private var shouldRest: Bool { !isBusy && state != .disconnected && unneededSince.map { clock.now >= $0 + Self.idlePause } ?? false }

    private func updateNeed() {
        let now = clock.now
        var new = ConnectionNeed(
            now: now, isAppVisible: isAppVisible, hasBackgroundTime: hasBackgroundTime, isPreparing: transfers.isPreparing, jobs: transfers.jobs.filter { $0.server == relay },
            offers: transfers.offers, hasTextOffer: textOffer != nil, share: codes.share, consent: transfers.consent, isJoining: joining != nil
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
        change(&settings)
        settingsWriter.changed()
        expireHistory()
        try await settingsWriter.save()
    }

    private func expireHistory() {
        nextExpiry = clock.now + Self.expiryPause
        if settings.keepDays > 0 { history.removeOlder(than: settings.keepDays) }
    }

    private func requireGroup(_ isMember: Bool) throws {
        guard state == .online else { throw SessionError("SendCopy is not connected.") }
        if (pairingCode != nil) != isMember { throw SessionError(isMember ? "This device is not in a group." : "Leave the current group first.") }
    }

    /// Actions that change the connection or the group do not overlap.
    private func exclusive(_ action: @MainActor () async throws -> Void) async throws {
        if isBusy { throw SessionError("Wait until the current action is finished.") }
        isBusy = true
        defer { isBusy = false }
        try await action()
    }

    nonisolated private static func groupSecret(_ server: String) -> String { "pairing:\(server)" }
    nonisolated private static func joinSecret(_ server: String) -> String { "joining:\(server)" }

    private static func senderName(_ data: JSON) -> String {
        let name = data["from"]["deviceName"].text ?? ""
        return name.isEmpty ? "another device" : name
    }
}

extension JoinRequest {
    init?(parsing device: JSON) {
        guard let id = device["deviceId"].text else { return nil }
        self.init(deviceId: id, name: device["deviceName"].text ?? "Device", platform: device["platform"].text ?? "")
    }
}

extension Peer {
    init?(parsing device: JSON) {
        guard let id = device["deviceId"].text else { return nil }
        self.init(id: id, name: device["deviceName"].text ?? "Device", platform: device["platform"].text ?? "", isOnline: device["isConnected"].flag == true)
    }
}
