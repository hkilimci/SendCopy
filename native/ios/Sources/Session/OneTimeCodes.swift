import Domain
import Foundation
import Observation

/// Exchanges content with a device that is not in the group. Neither device needs a group.
@MainActor
@Observable
public final class OneTimeCodes {
    /// The other device may enter the code in the last second, and its event can arrive late.
    private static let grace: TimeInterval = 3
    private static let checkPause: TimeInterval = 5

    /// The code that waits for another device.
    public private(set) var share: OneTimeShare?

    @ObservationIgnored private let core: any Core
    @ObservationIgnored private let history: HistoryLibrary
    @ObservationIgnored private let transfers: TransferManager
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let background: Background
    @ObservationIgnored private let received: ReceivedClips
    @ObservationIgnored private var nextCheck = Date.distantPast
    @ObservationIgnored private var isChecking = false
    @ObservationIgnored private var isCreating = false

    init(core: any Core, history: HistoryLibrary, transfers: TransferManager, clock: any Clock, background: Background, received: ReceivedClips) {
        self.core = core
        self.history = history
        self.transfers = transfers
        self.clock = clock
        self.background = background
        self.received = received
    }

    /// Creates a code. It carries one file or one clipboard item.
    public func share(_ items: [Outgoing]) async throws {
        try await background.complete { [self] in
            if share != nil || isCreating { throw SessionError("Cancel the current one-time code first.") }
            guard items.count == 1 else { throw SessionError("A one-time code can carry one item.") }
            let server = try transfers.requireServer()
            isCreating = true
            defer { isCreating = false }
            let content = try await transfers.outbox.prepare(items)[0]
            do {
                let created = try await core.call(.request("create_one_time_file", ["name": .string(content.name), "fileSize": .int(content.size)]))
                // The connection may have ended meanwhile, and the code with it.
                _ = try transfers.requireServer()
                guard let code = created["code"].text else { throw SessionError("The relay sent no code.") }
                let expires = clock.now + (created["validitySeconds"].number ?? 60)
                share = OneTimeShare(code: code, expires: expires, title: content.title, server: server, path: content.path, name: content.name)
            } catch {
                transfers.removeWorkFolder(content.path)
                throw error
            }
        }
    }

    /// The relay keeps the code until it expires, but nothing is sent after this.
    public func cancel() {
        guard let share else { return }
        self.share = nil
        transfers.removeWorkFolder(share.path)
    }

    /// Enters a code from another device. Text arrives at once, and a file arrives as a transfer that needs no further answer.
    public func claim(_ input: String) async throws {
        try await background.complete { [self] in
            let code = OneTimeShare.normalizeCode(input)
            guard code.count == OneTimeShare.codeLength else { throw SessionError("A one-time code has \(OneTimeShare.codeLength) digits.") }
            _ = try transfers.requireServer()
            let claim = try await core.call(.request("claim_one_time_transfer", ["code": .string(code)]))
            let sender = claim["senderDeviceName"].text ?? "the sender"
            if let text = claim["text"].text, !text.isEmpty {
                // Until the confirmation the same code returns the text again.
                let entry = ClipEntry(text: text, origin: sender, now: clock.now)
                try await history.keep(entry)
                received.accept(entry)
                try await core.call(.request("confirm_one_time_text", ["code": .string(code)]))
                background.notify("Received text from \(sender). \(received.hint)")
            } else if let creator = claim["creatorDeviceId"].text {
                transfers.consent.codeEntered(senderId: creator, now: clock.now)
                background.notify("Code accepted. Waiting for \(sender)…")
                await transfers.refreshOffers()
            }
        }
    }

    func tick() {
        guard let share, clock.now > share.expires + Self.grace, clock.now >= nextCheck else { return }
        background.launch { [self] in try await check() }
    }

    /// Another device entered the code: the content becomes a normal transfer.
    func claimed(_ claim: JSON) async throws {
        guard let share, let receiver = claim["receiverDeviceId"].text, claim["code"].text == share.code else { return }
        // At once, because the event and the check can both report the claim.
        self.share = nil
        do { try await transfers.enqueue([share.claimed(by: receiver, name: claim["receiverDeviceName"].text ?? "the other device", now: clock.now)]) } catch {
            // The next check tries again.
            if self.share == nil { self.share = share }
            throw error
        }
    }

    /// Finds a claim whose event got lost, and ends the code after its time.
    func check() async throws {
        guard let share, !isChecking else { return }
        isChecking = true
        nextCheck = clock.now + Self.checkPause
        defer { isChecking = false }
        do {
            let state = try await core.call(.request("one_time_status", ["code": .string(share.code)]))
            if state["receiverDeviceId"].text != nil { try await claimed(state) } else { expire(share) }
        } catch let failure as CoreFailure {
            // Without an answer of the relay, the next check asks again.
            if failure.error.reason == "unavailable" { expire(share) }
        }
    }

    private func expire(_ expired: OneTimeShare) {
        guard share == expired, clock.now > expired.expires else { return }
        cancel()
        background.notify("The one-time code expired.")
    }
}
