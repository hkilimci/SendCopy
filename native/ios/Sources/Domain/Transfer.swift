import Foundation

public enum TransferDirection: String, Codable, Sendable { case send, receive }

/// How the two devices are allowed to exchange a file. The raw value is the name in the core.
public enum TransferRoute: String, Codable, Sendable {
    case paired, known
    case oneTime = "one-time"
}

/// Another device that this phone can send to.
public struct Peer: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let platform: String
    public let isOnline: Bool
    public let route: TransferRoute

    public init(id: String, name: String, platform: String, isOnline: Bool, route: TransferRoute = .paired) {
        self.id = id
        self.name = name
        self.platform = platform
        self.isOnline = isOnline
        self.route = route
    }
}

/// A failed core command. Decisions use `code` and `reason`; `message` is for people.
public struct CoreError: Equatable, Sendable {
    public let code: String
    public let message: String
    public let reason: String?

    public init(code: String, message: String, reason: String? = nil) {
        self.code = code
        self.message = message
        self.reason = reason
    }
}

/// A file from another device. `raw` is the offer as the core returned it.
public struct IncomingOffer: Identifiable, Equatable, Sendable {
    public let id: String
    public let fileName: String
    public let fileSize: Int64
    public let senderId: String
    public let senderName: String
    public let route: TransferRoute
    public let raw: String
    /// False for devices of the group, and for known devices that may always send.
    public let needsApproval: Bool

    public init(id: String, fileName: String, fileSize: Int64, senderId: String, senderName: String, route: TransferRoute, raw: String, needsApproval: Bool = true) {
        self.id = id
        self.fileName = fileName
        self.fileSize = fileSize
        self.senderId = senderId
        self.senderName = senderName
        self.route = route
        self.raw = raw
        self.needsApproval = needsApproval
    }

    public var isBundle: Bool { fileName == TransferJob.bundleName }
}

/// One transfer that is running, waiting, or stopped with a problem. The session saves it before it
/// starts, because its ID is what lets both devices continue after an interruption.
public struct TransferJob: Identifiable, Equatable, Codable, Sendable {
    /// Clipboard content travels as a file with this name.
    public static let bundleName = "sendcopy-clipboard.scclip"
    static let resumeWindow: TimeInterval = 60 * 60
    /// The relay has ended a transfer for good.
    private static let closed: Set = ["declined", "peer_cancelled", "not_accepted", "expired", "unavailable"]

    public private(set) var id: String
    public let server: String
    public let direction: TransferDirection
    /// The file in a private folder of this transfer, relative to the folder of all transfers. A
    /// received file stays there until the sender knows that it arrived, because the core looks for
    /// it when it repeats the confirmation.
    public let path: String
    public let name: String
    public let peerId: String
    public let peerName: String
    /// When the user started or last retried it.
    public private(set) var started: Date
    public let route: TransferRoute
    public let oneTimeCode: String?
    /// Raw offer of a received transfer.
    public let offer: String?
    /// The received file in the folder that the user sees.
    public var stored: StoredFile?
    /// The content reached its place on this phone. Only the confirmation to the sender is missing.
    public var isSaved = false
    /// Why the transfer stopped. It then waits for Retry or Discard.
    public private(set) var problem: String?

    public init(
        id: String = newId(), server: String, direction: TransferDirection, path: String, name: String, peerId: String, peerName: String, started: Date,
        route: TransferRoute = .paired, oneTimeCode: String? = nil, offer: String? = nil
    ) {
        self.id = id
        self.server = server
        self.direction = direction
        self.path = path
        self.name = name
        self.peerId = peerId
        self.peerName = peerName
        self.started = started
        self.route = route
        self.oneTimeCode = oneTimeCode
        self.offer = offer
    }

    public init(sending path: String, name: String, to peer: Peer, server: String, now: Date) {
        self.init(server: server, direction: .send, path: path, name: name, peerId: peer.id, peerName: peer.name, started: now, route: peer.route)
    }

    public init(receiving offer: IncomingOffer, server: String, path: String, now: Date) {
        self.init(
            id: offer.id, server: server, direction: .receive, path: path, name: offer.fileName, peerId: offer.senderId, peerName: offer.senderName,
            started: now, route: offer.route, offer: offer.raw
        )
    }

    public static func newId() -> String { UUID().uuidString.lowercased() }

    public var isBundle: Bool { name == Self.bundleName }
    public var title: String { isBundle ? "Clipboard" : name }
    private var unconfirmed: String { "\(peerName) may not know that it arrived." }

    /// How it ends when the user removes it from the list.
    public var discarded: TransferEnd {
        if isSaved { return TransferEnd(.done, unconfirmed) }
        guard let problem else { return TransferEnd(.cancelled) }
        // The list of recent transfers has no Retry.
        return TransferEnd(.failed, problem.range(of: " Retry ", options: .backwards).map { String(problem[..<$0.lowerBound]) } ?? problem)
    }

    public func stopped(_ problem: String) -> TransferJob { changed { $0.problem = problem } }

    public func retried(now: Date) -> TransferJob {
        changed {
            $0.problem = nil
            $0.started = now
        }
    }

    /// The transfer after iOS paused or ended the app. That can happen at any time, so a recent
    /// transfer continues by itself. An old one asks first, because the user may no longer expect it.
    public func restored(now: Date) -> TransferJob {
        problem == nil && now >= started + Self.resumeWindow ? stopped("Interrupted while SendCopy was closed.") : self
    }

    /// Decides what happens to this transfer after an error, so that one failure never blocks the others.
    public func after(_ error: CoreError) -> TransferOutcome {
        if ["transport", "disconnected", "timeout", "retry_later", "busy"].contains(error.code) { return .wait }
        if error.code == "delivery_unknown" { return .hold(stopped("No answer from \(peerName). Retry continues where it stopped.")) }
        // Nothing is left to do here. For example, the relay no longer knows the transfer.
        if isSaved { return savedOnly(as: title) }
        if error.reason == "cancelled" { return .drop("\(title): transfer cancelled.", TransferEnd(.cancelled)) }
        // The relay accepts a code for one transfer only, so a one-time transfer cannot start again.
        if direction == .send, oneTimeCode != nil, let reason = error.reason, Self.closed.contains(reason) || reason == "claim_unavailable" {
            return failed("\(reason == "claim_unavailable" ? "The code has ended." : error.message) Create a new code to send it again.")
        }
        if let reason = error.reason, Self.closed.contains(reason) {
            // The relay has closed this ID. Sending again needs a new one.
            return direction == .send ? .hold(stopped(error.message).changed { $0.id = Self.newId() }) : failed(error.message)
        }
        // This includes "destination_exists": every transfer has a folder of its own, so a new name would not help.
        return .hold(stopped(error.message))
    }

    /// The content is safe, but the sender did not get the confirmation. `name` is the one on this phone.
    public func savedOnly(as name: String) -> TransferOutcome { .drop("\(name) saved. \(unconfirmed)", TransferEnd(.done, unconfirmed)) }

    private func failed(_ problem: String) -> TransferOutcome { .drop("\(title): \(problem)", TransferEnd(.failed, problem)) }

    private func changed(_ change: (inout TransferJob) -> Void) -> TransferJob {
        var copy = self
        change(&copy)
        return copy
    }
}

public enum TransferOutcome: Equatable, Sendable {
    /// Connection trouble: continues without the user.
    case wait
    /// Stays in the list until the user decides.
    case hold(TransferJob)
    /// Over. Only the message and the entry in the list of recent transfers are left.
    case drop(String, TransferEnd)
}

extension [TransferJob] {
    /// Transfers that may start now. Receiving never waits. Files to one device go one after
    /// another, but a device that has not answered yet does not hold up the others.
    public func startable(running: Set<String>, server: String) -> [TransferJob] {
        var occupied = Set(filter { $0.direction == .send && running.contains($0.id) }.map(\.peerId))
        return filter {
            $0.problem == nil && $0.server == server && !running.contains($0.id) && ($0.direction == .receive || occupied.insert($0.peerId).inserted)
        }
    }
}
