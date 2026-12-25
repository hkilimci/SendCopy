import Domain
import Foundation
import Observation
import Session

/// A file or clipboard content that waits for the user's answer.
public struct OfferRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let sender: String
    public let isBundle: Bool
    /// Clipboard content and one-time codes always need their own answer.
    public let canReceiveAll: Bool

    init(_ offer: IncomingOffer) {
        id = offer.id
        title = offer.isBundle ? "Incoming clipboard" : ReceivedFile.safeName(offer.fileName)
        detail = "\(offer.senderName) · \(Texts.size(offer.fileSize))"
        sender = offer.senderName
        isBundle = offer.isBundle
        canReceiveAll = !offer.isBundle && offer.route != .oneTime
    }
}

public enum TransferPhase: Sendable { case waiting, running, stopped }

/// One transfer in the list.
public struct TransferRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let isSending: Bool
    public let phase: TransferPhase
    /// Nil until the first part has arrived.
    public let percent: Int?
    /// What discarding means for this transfer.
    public let discardText: String
}

/// One transfer that is over.
public struct RecentRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    /// Why it failed, or what is not certain.
    public let note: String?
    public let isSending: Bool
    public let isFailed: Bool
}

/// Our own one-time code.
public struct ShareUi: Equatable, Sendable {
    public let code: String
    public let title: String
    public let countdown: String
}

/// Offers, running, stopped and recent transfers, and one-time codes.
@MainActor
@Observable
public final class TransfersModel {
    public var codeInput = ""

    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let transfers: TransferManager
    @ObservationIgnored private let activity: Activity
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let ticker: Ticker

    init(session: RelaySession, activity: Activity, clock: any Clock, ticker: Ticker) {
        self.session = session
        self.activity = activity
        self.clock = clock
        self.ticker = ticker
        transfers = session.transfers
    }

    public var offers: [OfferRow] { transfers.offers.map(OfferRow.init) }
    /// Text that waits for the user's answer.
    public var textOffer: TextOffer? { session.textOffer }
    public var rows: [TransferRow] { transfers.jobs.map(row) }
    /// Transfers that are over, the newest one first.
    public var recent: [RecentRow] {
        // At midnight the times get a date.
        _ = ticker.minute
        return transfers.recent.map(row)
    }
    /// Finished share of each running transfer, from 0 to 1.
    public var shares: [String: Double] { transfers.progress.mapValues(\.share) }
    /// Files are copied before they can be sent. They are not in `rows` yet.
    public var isPreparing: Bool { transfers.isPreparing }
    public var incomingCount: Int { transfers.offers.count + (session.textOffer == nil ? 0 : 1) }
    public var stoppedCount: Int { transfers.jobs.count { $0.problem != nil } }

    public var share: ShareUi? {
        guard let share = session.codes.share else { return nil }
        _ = ticker.second
        let left = max(0, Int(share.expires.timeIntervalSince(clock.now).rounded(.up)))
        return ShareUi(code: "\(share.code.prefix(3)) \(share.code.dropFirst(3))", title: share.title, countdown: "Expires in \(left) s")
    }

    public var canClaim: Bool { OneTimeShare.normalizeCode(codeInput).count == OneTimeShare.codeLength && session.state == .online && activity.current == nil }

    /// `all` also accepts the next files of this sender until none arrive for two minutes.
    public func accept(_ id: String, all: Bool = false) {
        answer(id) { [self] offer in activity.attempt { [self] in try await transfers.accept(offer, all: all) } }
    }

    public func decline(_ id: String) {
        answer(id) { [self] offer in activity.attempt(done: "Transfer declined.") { [self] in try await transfers.reject(offer) } }
    }

    public func answerText(accept: Bool) {
        activity.attempt(done: accept ? "Text accepted." : "Text declined.") { [self] in try await session.answerText(accept: accept) }
    }

    public func cancel(_ id: String) { transfers.cancel(id) }

    /// Without an ID it continues all stopped transfers.
    public func retry(_ id: String? = nil) {
        transfers.retry(id.map { [$0] })
        if session.state != .online { activity.note("Transfers continue when SendCopy is connected.") }
    }

    public func discard(_ id: String) { transfers.discard([id]) }

    public func discardStopped() {
        let ids = Set(transfers.jobs.filter { $0.problem != nil }.map(\.id))
        transfers.discard(ids)
        activity.note("\(Texts.count(ids.count, "transfer")) discarded.")
    }

    public func clearRecent() { transfers.clearRecent() }

    public func cancelShare() { session.codes.cancel() }

    public func claim() {
        guard canClaim else { return }
        let input = codeInput
        activity.run("Checking the code…") { [self] in
            try await session.codes.claim(input)
            codeInput = ""
        }
    }

    private func answer(_ id: String, _ action: (IncomingOffer) -> Void) {
        // The offer can end in the moment of the tap.
        if let offer = transfers.offers.first(where: { $0.id == id }) { action(offer) } else { activity.note("This offer is no longer available.") }
    }

    private func row(_ transfer: RecentTransfer) -> RecentRow {
        let isSending = transfer.direction == .send
        let result = switch transfer.result {
        case .done: isSending ? "Sent" : "Received"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        }
        return RecentRow(
            id: transfer.id, title: ReceivedFile.safeName(transfer.title),
            detail: "\(isSending ? "To" : "From") \(transfer.peerName) · \(Texts.moment(transfer.ended, now: clock.now)) · \(result)",
            note: transfer.note, isSending: isSending, isFailed: transfer.result == .failed
        )
    }

    private func row(_ job: TransferJob) -> TransferRow {
        let isSending = job.direction == .send
        let phase: TransferPhase = transfers.running.contains(job.id) ? .running : job.problem == nil ? .waiting : .stopped
        let progress = phase == .running ? transfers.progress[job.id] : nil
        let share = progress?.waitingFor == nil ? Int((progress?.share ?? 0) * 100) : 0
        let percent = share > 0 ? share : nil
        let state = if let problem = job.problem, phase == .stopped { problem }
            else if job.server != session.settings.server { "Waiting for \(job.server == RelayAddress.sendCopy ? "SendCopy" : job.server)" }
            else if phase == .waiting { "Waiting" }
            else if let reason = progress?.waitingFor { reason }
            else if let percent { "\(percent)%" }
            else if isSending { job.route == .paired ? "Waiting for the device" : "Waiting for approval" }
            else { "Starting" }
        return TransferRow(
            id: job.id, title: job.isBundle ? job.title : ReceivedFile.safeName(job.name), detail: "\(isSending ? "To" : "From") \(job.peerName) · \(state)",
            isSending: isSending, phase: phase, percent: percent,
            discardText: job.isSaved ? "The content is already saved on this device. Only the confirmation to the sender is missing."
                : "It also ends on the other device. Parts that already arrived are deleted."
        )
    }
}
