import Domain
import Foundation
import Observation

/// A transfer that has left the list although its relay still has it.
struct ClosingTransfer: Codable, Equatable, Sendable {
    let id: String
    let server: String
}

/// Sends and receives files and clipboard content. All transfers are in one saved list. They run in
/// parallel, and a transfer that stopped does not block the others.
@MainActor
@Observable
public final class TransferManager {
    nonisolated static let store = "open-transfers"
    nonisolated static let recentStore = "recent-transfers"
    nonisolated static let closingStore = "closing-transfers"
    private static let maxClosing = 200
    private static let saveProblem = "The transfer list could not be saved: "
    private static let retryPause: TimeInterval = 5

    public private(set) var jobs: [TransferJob]
    public private(set) var running: Set<String> = []
    /// Finished share of each running transfer, from 0 to 1.
    public private(set) var progress: [String: RunProgress] = [:]
    /// Offers that wait for an answer, exactly as the core lists them.
    public private(set) var offers: [IncomingOffer] = []
    /// Transfers that are over. The newest one is first.
    public private(set) var recent: [RecentTransfer]
    /// True while files are copied before they can be sent.
    public var isPreparing: Bool { outbox.isPreparing }

    @ObservationIgnored var consent = ReceiveConsent()
    @ObservationIgnored let outbox: Outbox
    @ObservationIgnored private let core: any Core
    @ObservationIgnored private let vault: Vault
    @ObservationIgnored private let history: HistoryLibrary
    @ObservationIgnored private let files: any PhoneFiles
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let background: Background
    @ObservationIgnored private let received: ReceivedClips
    @ObservationIgnored private var writer: StateWriter<[TransferJob]>!
    @ObservationIgnored private var recentWriter: StateWriter<[RecentTransfer]>!
    @ObservationIgnored private var closingWriter: StateWriter<[ClosingTransfer]>!
    /// The user gave them up, and their relay has not heard of it yet. The other device still waits for them.
    @ObservationIgnored private var closing: [ClosingTransfer]
    /// The user gave them up, and they have not ended yet.
    @ObservationIgnored private var cancelled: Set<String> = []
    /// The user gave them up, and their content is on its way into the history.
    @ObservationIgnored private var rescuing: Set<String> = []
    /// Nothing may reach the relay under an ID that is not on disk.
    @ObservationIgnored private var unsaved: Set<String> = []
    /// Offers whose jobs are not in the list yet.
    @ObservationIgnored private var accepting: Set<String> = []
    @ObservationIgnored private var server: String?
    @ObservationIgnored private var resumeAt = Date.distantPast
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var refreshAgain = false

    init(
        core: any Core, vault: Vault, history: HistoryLibrary, files: any PhoneFiles, clock: any Clock, background: Background, received: ReceivedClips, saved: [TransferJob],
        closing: [ClosingTransfer], recent: [RecentTransfer]
    ) {
        self.core = core
        self.vault = vault
        self.history = history
        self.files = files
        self.clock = clock
        self.background = background
        self.received = received
        outbox = Outbox(core: core, vault: vault, files: files)
        jobs = saved.map { $0.restored(now: clock.now) }
        self.recent = recent
        self.closing = closing
        writer = StateWriter(read: { [weak self] in self?.jobs }) { [vault] in try vault.save(Self.store, value: $0) }
        recentWriter = StateWriter(read: { [weak self] in self?.recent }) { [vault] in try vault.save(Self.recentStore, value: $0) }
        closingWriter = StateWriter(read: { [weak self] in self?.closing }) { [vault] in try vault.save(Self.closingStore, value: $0) }
    }

    /// Sends all items, or none of them when one cannot be sent.
    public func send(_ items: [Outgoing], to peer: Peer) async throws {
        try await background.complete { [self] in
            let server = try requireServer()
            let prepared = try await outbox.prepare(items)
            do {
                try await enqueue(prepared.map { TransferJob(sending: $0.path, name: $0.name, isClipboard: $0.isClipboard, to: peer, server: server, now: clock.now) })
            } catch {
                for item in prepared { removeWorkFolder(item.path) }
                throw error
            }
        }
    }

    /// `all` also accepts further files of this sender while they keep arriving.
    public func accept(_ offer: IncomingOffer, all: Bool = false) async throws {
        try await background.complete { [self] in
            // The user can tap twice, or answer an offer that was withdrawn meanwhile.
            if offers.contains(where: { $0.id == offer.id }) { try await take(offer, all: all) }
        }
    }

    public func reject(_ offer: IncomingOffer) async throws {
        try await background.complete { [self] in
            offers.removeAll { $0.id == offer.id }
            do { try await core.call(.request("reject_transfer", ["transferId": .string(offer.id)])) } catch {
                background.launch { [self] in await refreshOffers() }
                throw error
            }
        }
    }

    /// Stops a running transfer. A waiting one is discarded.
    public func cancel(_ id: String) {
        guard running.contains(id) else { return discard([id]) }
        cancelled.insert(id)
        _ = core.cancel(id)
    }

    /// Continues stopped transfers. Without IDs it continues all of them.
    public func retry(_ ids: Set<String>? = nil) {
        let chosen = Set(jobs.filter { $0.problem != nil && ids?.contains($0.id) ?? true }.map(\.id))
        unsaved.formUnion(chosen)
        change(chosen) { $0 = $0.retried(now: clock.now) }
        resumeAt = .distantPast
        background.launch { [self] in
            defer {
                unsaved.subtract(chosen)
                pump()
            }
            do { try await writer.save() } catch {
                change(chosen) { $0 = $0.stopped("The transfer list could not be saved.") }
                throw error
            }
        }
    }

    /// Ends transfers for both devices and deletes what they left behind. Running ones are not touched.
    public func discard(_ ids: Set<String>) {
        let chosen = jobs.filter { ids.contains($0.id) && !running.contains($0.id) && !rescuing.contains($0.id) }
        // The user gives up the transfer, and not the content that is already here.
        for job in chosen where !job.isSaved && isDownloaded(job) { rescue(job) }
        remove(chosen.filter { !rescuing.contains($0.id) })
    }

    /// The job stays in the list until its content is in the saved history. Otherwise the content would be lost if iOS ends the app now.
    private func rescue(_ job: TransferJob) {
        rescuing.insert(job.id)
        consent.ended(job.id, now: clock.now)
        close([job])
        background.launch(Self.saveProblem) { [self] in
            defer { rescuing.remove(job.id) }
            // Damaged content cannot be kept, and the transfer has failed then.
            if let entry = try? await unpack(job) {
                try await history.keep(entry)
                change([job.id]) { $0.isSaved = true }
            }
            remove(jobs.filter { $0.id == job.id })
        }
    }

    private func remove(_ gone: [TransferJob]) {
        guard !gone.isEmpty else { return }
        setJobs(jobs.filter { job in !gone.contains { $0.id == job.id } })
        for job in gone {
            remember(job, job.discarded)
            consent.ended(job.id, now: clock.now)
        }
        // A saved transfer is complete, so there is nothing to end.
        close(gone.filter { !$0.isSaved })
        background.launch(Self.saveProblem) { [self] in
            try await writer.save()
            for job in gone { removeWorkFolder(job.path) }
            try await recentWriter.save()
        }
    }

    public func clearRecent() {
        setRecent([])
        background.launch(Self.saveProblem) { [self] in try await recentWriter.save() }
    }

    func online(_ server: String) {
        self.server = server
        resumeAt = .distantPast
        for transfer in closing where transfer.server == server { tellRelay(transfer) }
        background.launch { [self] in await refreshOffers() }
        pump()
    }

    /// Running transfers continue on their own after a short outage.
    func offline() {
        server = nil
        offers = []
    }

    /// The user returns after iOS had paused the app, perhaps after a long time.
    func returned() {
        let old = Set(jobs.filter { !running.contains($0.id) && $0.restored(now: clock.now) != $0 }.map(\.id))
        guard !old.isEmpty else { return }
        change(old) { $0 = $0.restored(now: clock.now) }
        // They wait for the user now, so "Accept all" must not wait for them.
        for id in old { consent.ended(id, now: clock.now) }
        background.launch(Self.saveProblem) { [self] in try await writer.save() }
    }

    func tick() {
        let current = running.isEmpty ? [:] : core.progress()
        if current != progress { progress = current }
        // The core may have started it only after the user has given it up.
        for id in cancelled { _ = core.cancel(id) }
        pump()
    }

    /// Reads the offer list again. This list is the truth, and events are only hints.
    func refreshOffers() async {
        refreshAgain = true
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        while refreshAgain, let server {
            refreshAgain = false
            // Without an answer, the next connection or event reads the list again.
            guard let list = try? await core.call(.request("pending_offers")) else { return }
            if self.server == server { await show((list.array ?? []).compactMap(IncomingOffer.init(parsing:))) }
        }
    }

    /// Saves the jobs before anything reaches the relay, then starts what can start.
    func enqueue(_ new: [TransferJob]) async throws {
        let ids = Set(new.map(\.id))
        unsaved.formUnion(ids)
        setJobs(jobs + new)
        do { try await writer.save() } catch {
            setJobs(jobs.filter { !ids.contains($0.id) })
            unsaved.subtract(ids)
            throw error
        }
        unsaved.subtract(ids)
        pump()
    }

    func removeWorkFolder(_ path: String) {
        background.launch { [vault] in try await inBackground { vault.removeWorkFolder(path) } }
    }

    func flush() async throws {
        try await writer.save()
        try await recentWriter.save()
        try await closingWriter.save()
    }

    func requireServer() throws -> String {
        guard let server else { throw SessionError("SendCopy is not connected.") }
        return server
    }

    private func take(_ offer: IncomingOffer, all: Bool) async throws {
        let server = try requireServer()
        offers.removeAll { $0.id == offer.id }
        accepting.insert(offer.id)
        defer { accepting.remove(offer.id) }
        do {
            // The name of the other device is used only when the file leaves this folder.
            let path = try vault.createWorkFolder(offer.id) + "/content"
            try await enqueue([TransferJob(receiving: offer, server: server, path: path, now: clock.now)])
            if all { consent.receiveAll(offer) }
        } catch {
            if self.server == server { offers.append(offer) }
            throw error
        }
    }

    private func show(_ list: [IncomingOffer]) async {
        let known = Set(offers.map(\.id))
        var agreed: [IncomingOffer] = []
        var asked: [IncomingOffer] = []
        // One that the user has discarded is on the list until the relay has closed it.
        for offer in list where !closing.contains(where: { $0.id == offer.id }) && !accepting.contains(offer.id) && !jobs.contains(where: { $0.id == offer.id }) {
            if !known.contains(offer.id), consent.covers(offer, now: clock.now) { agreed.append(offer) } else { asked.append(offer) }
        }
        if offers != asked { offers = asked }
        for offer in agreed {
            do { try await take(offer, all: false) } catch {
                // Otherwise the permission would wait for this file and never end.
                consent.ended(offer.id, now: clock.now)
                background.notify(error.localizedDescription)
            }
        }
    }

    private func pump() {
        guard let server, clock.now >= resumeAt else { return }
        for job in jobs.filter({ !unsaved.contains($0.id) && !rescuing.contains($0.id) }).startable(running: running, server: server) {
            running.insert(job.id)
            background.launch(Self.saveProblem) { [self] in
                defer { pump() }
                try await settle(job, await run(job))
            }
        }
    }

    private func run(_ job: TransferJob) async -> TransferOutcome {
        do { return job.direction == .send ? try await performSend(job) : try await performReceive(job) }
        // `performReceive` may have changed the job meanwhile.
        catch let failure as CoreFailure { return latest(job).after(failure.error) }
        catch { return .hold(latest(job).stopped(error.localizedDescription)) }
    }

    private func settle(_ job: TransferJob, _ outcome: TransferOutcome) async throws {
        if cancelled.remove(job.id) != nil, latest(job).id == job.id {
            // The connection ended before the relay heard of it. The user has decided nevertheless.
            if case .drop = outcome {} else {
                running.remove(job.id)
                return discard([job.id])
            }
        }
        switch outcome {
        case .wait:
            resumeAt = clock.now + Self.retryPause
            running.remove(job.id)
            return
        case .hold(let stopped):
            change([job.id]) { $0 = stopped }
            background.notify("\(stopped.title): \(stopped.problem ?? "")")
        case .drop(let message, let end):
            setJobs(jobs.filter { $0.id != job.id })
            remember(job, end)
            background.notify(message)
        }
        running.remove(job.id)
        consent.ended(job.id, now: clock.now)
        try await writer.save()
        guard case .drop = outcome else { return }
        removeWorkFolder(job.path)
        try await recentWriter.save()
    }

    /// Call this just before the core gets the transfer.
    private func check(_ job: TransferJob) throws {
        // The user has just chosen another relay, or the connection is gone.
        guard job.server == server else { throw CoreFailure(CoreError(code: "disconnected", message: "SendCopy is not connected.")) }
        guard cancelled.contains(job.id), !isDownloaded(job) else { return }
        if !job.isSaved { close([job]) }
        throw CoreFailure(CoreError(code: "rejected", message: "Cancelled.", reason: "cancelled"))
    }

    private func performSend(_ job: TransferJob) async throws -> TransferOutcome {
        try check(job)
        try await core.call(.request("send_file", [
            "transferId": .string(job.id), "deviceId": .string(job.peerId), "path": .string(vault.workFile(job.path).path), "name": .string(job.name),
            "content": job.isClipboard ? "clipboard" : "file",
        ]), on: .own)
        return .drop("\(job.peerName) received \(job.title).", TransferEnd(.done))
    }

    private func performReceive(_ job: TransferJob) async throws -> TransferOutcome {
        try check(job)
        var receipt = JSON.null
        var failure: (any Error)?
        do { receipt = try await core.call(.request("receive_file", ["transferId": .string(job.id), "destination": .string(vault.workFile(job.path).path)]), on: .own) } catch {
            // Content that is already here is kept in any case.
            guard !latest(job).isSaved, isDownloaded(job) else { throw error }
            failure = error
        }
        if !latest(job).isSaved {
            // The private copy stays until its content is in the saved history.
            let entry = job.isClipboard ? try await unpack(job) : ClipEntry(created: clock.now, origin: job.peerName, parts: [], files: [try await publish(job)])!
            try await history.keep(entry)
            if job.isClipboard { received.accept(entry) }
            change([job.id]) { $0.isSaved = true }
            try await writer.save()
        }
        if let failure { throw failure }
        let name = latest(job).stored?.name ?? job.title
        if receipt["confirmation"].text == "saved_closed" { return job.savedOnly(as: name) }
        guard receipt["confirmation"].text == "confirmed" else { throw CoreFailure(CoreError(code: "delivery_unknown", message: "The sender has not been told yet.")) }
        return .drop(job.isClipboard ? "Clipboard from \(job.peerName) received. \(received.hint)" : "\(name) saved in Files.", TransferEnd(.done))
    }

    /// The core gives a file its name when it is complete. Until clipboard content is in the history, this file is the only copy.
    private func isDownloaded(_ job: TransferJob) -> Bool {
        guard job.isClipboard, job.direction == .receive else { return false }
        return (try? vault.workFile(job.path).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 > 0
    }

    /// Copies the file to the folder of the user once, also when a later step fails and the user tries again.
    private func publish(_ job: TransferJob) async throws -> StoredFile {
        if let stored = latest(job).stored { return stored }
        let stored = try await inBackground { [files, vault] in try files.publish(vault.workFile(job.path), name: ReceivedFile.safeName(job.name)) }
        change([job.id]) { $0.stored = stored }
        try await writer.save()
        return stored
    }

    private func unpack(_ job: TransferJob) async throws -> ClipEntry {
        let folder = vault.workFile(job.path).deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? Vault.remove(folder) }
        let unpacked = try await core.call(.request("unpack_clipboard_bundle", ["path": .string(vault.workFile(job.path).path), "directory": .string(folder.path)]), on: .own)
        let parts = try await inBackground {
            try (unpacked.array ?? []).map { part in
                guard let format = part["format"].text.flatMap(ClipFormat.init), let path = part["path"].text else { throw SessionError("Unknown clipboard format.") }
                return ClipPart(format, try Data(contentsOf: URL(fileURLWithPath: path)))
            }
        }
        guard let entry = ClipEntry(created: clock.now, origin: job.peerName, parts: parts, files: []) else { throw SessionError("The clipboard content is not valid.") }
        return entry
    }

    /// Ends transfers for the other device too. Without an answer of their relay, the next connection to it tries it again.
    private func close(_ jobs: [TransferJob]) {
        guard !jobs.isEmpty else { return }
        let new = jobs.map { ClosingTransfer(id: $0.id, server: $0.server) }
        setClosing(closing.filter { !new.contains($0) } + new)
        for transfer in new where transfer.server == server { tellRelay(transfer) }
        background.launch(Self.saveProblem) { [self] in try await closingWriter.save() }
    }

    private func tellRelay(_ transfer: ClosingTransfer) {
        background.launch(Self.saveProblem) { [self] in
            do { try await core.call(.request("discard_transfer", ["transferId": .string(transfer.id)]), on: .own) }
            catch let failure as CoreFailure where failure.error.isTemporary || ["delivery_unknown", "io"].contains(failure.error.code) || failure.error.reason == "storage" { return }
            // Every other answer means that the relay has nothing left to end.
            catch {}
            setClosing(closing.filter { $0 != transfer })
            try await closingWriter.save()
        }
    }

    private func setClosing(_ new: [ClosingTransfer]) {
        closing = Array(new.suffix(Self.maxClosing))
        closingWriter.changed()
    }

    private func latest(_ job: TransferJob) -> TransferJob { jobs.first { $0.id == job.id } ?? job }

    private func change(_ ids: Set<String>, _ change: (inout TransferJob) -> Void) {
        setJobs(jobs.map { job in
            guard ids.contains(job.id) else { return job }
            var job = job
            change(&job)
            return job
        })
    }

    private func setJobs(_ new: [TransferJob]) {
        jobs = new
        writer.changed()
    }

    private func remember(_ job: TransferJob, _ end: TransferEnd) { setRecent(recent.adding(RecentTransfer(job, end, now: clock.now))) }

    private func setRecent(_ new: [RecentTransfer]) {
        recent = new
        recentWriter.changed()
    }
}

extension IncomingOffer {
    /// Nil for an offer that this version does not understand, so that it does not hide the others.
    init?(parsing offer: JSON) {
        guard let id = offer["transferId"].text, let name = offer["fileName"].text, let size = offer["fileSize"].number, let sender = offer["senderDeviceId"].text,
              let content = offer["content"].text, ["file", "clipboard"].contains(content)
        else { return nil }
        self.init(
            id: id, fileName: name, fileSize: Int64(size), senderId: sender, senderName: offer["senderDeviceName"].text ?? "Device", isClipboard: content == "clipboard",
            needsApproval: offer["needsApproval"].flag != false
        )
    }
}
