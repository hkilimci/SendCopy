import Foundation

public enum TransferDirection: String, Codable, Sendable { case send, receive }

/// Another device that this phone can send to.
public struct Peer: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let platform: String
    public let isOnline: Bool

    public init(id: String, name: String, platform: String, isOnline: Bool) {
        self.id = id
        self.name = name
        self.platform = platform
        self.isOnline = isOnline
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

    /// Trouble with the connection. The same command works later.
    public var isTemporary: Bool { ["transport", "disconnected", "timeout", "retry_later", "busy"].contains(code) }
}

/// A file or clipboard content from another device.
public struct IncomingOffer: Identifiable, Equatable, Sendable {
    public let id: String
    /// Only a text for people.
    public let fileName: String
    public let fileSize: Int64
    public let senderId: String
    public let senderName: String
    public let isClipboard: Bool
    /// False when the user has already agreed: for devices of the group, for known devices that may always send, and for an entered code.
    public let needsApproval: Bool

    public init(id: String, fileName: String, fileSize: Int64, senderId: String, senderName: String, isClipboard: Bool = false, needsApproval: Bool = true) {
        self.id = id
        self.fileName = fileName
        self.fileSize = fileSize
        self.senderId = senderId
        self.senderName = senderName
        self.isClipboard = isClipboard
        self.needsApproval = needsApproval
    }
}

/// One transfer that is running, waiting, or stopped with a problem. The session saves it before it
/// starts, because its ID is what lets both devices continue after an interruption.
public struct TransferJob: Identifiable, Equatable, Codable, Sendable {
    static let resumeWindow: TimeInterval = 60 * 60
    /// The transfer is over for good, and its ID cannot be used again.
    private static let closed: Set = ["declined", "peer_cancelled", "not_accepted", "expired", "unavailable", "removed"]
    /// The one-time code ended before the other device heard of the file.
    private static let codeEnded: Set = ["claim_unavailable", "not_authorized", "unknown_device"]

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
    /// Clipboard content travels as one file with all its formats.
    public let isClipboard: Bool
    /// It goes to a device that has entered a one-time code.
    public let isOneTime: Bool
    /// The received file in the folder that the user sees.
    public var stored: StoredFile?
    /// The content reached its place on this phone. Only the confirmation to the sender is missing.
    public var isSaved = false
    /// Why the transfer stopped. It then waits for Retry or Discard.
    public private(set) var problem: String?

    public init(
        id: String = newId(), server: String, direction: TransferDirection, path: String, name: String, peerId: String, peerName: String, started: Date,
        isClipboard: Bool = false, isOneTime: Bool = false
    ) {
        self.id = id
        self.server = server
        self.direction = direction
        self.path = path
        self.name = name
        self.peerId = peerId
        self.peerName = peerName
        self.started = started
        self.isClipboard = isClipboard
        self.isOneTime = isOneTime
    }

    public init(sending path: String, name: String, isClipboard: Bool = false, to peer: Peer, server: String, now: Date) {
        self.init(server: server, direction: .send, path: path, name: name, peerId: peer.id, peerName: peer.name, started: now, isClipboard: isClipboard)
    }

    public init(receiving offer: IncomingOffer, server: String, path: String, now: Date) {
        self.init(
            id: offer.id, server: server, direction: .receive, path: path, name: offer.fileName, peerId: offer.senderId, peerName: offer.senderName,
            started: now, isClipboard: offer.isClipboard
        )
    }

    public static func newId() -> String { UUID().uuidString.lowercased() }

    public var title: String { isClipboard ? "Clipboard" : name }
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
        if error.isTemporary { return .wait }
        if error.code == "delivery_unknown" { return .hold(stopped("No answer from \(peerName). Retry continues where it stopped.")) }
        // Nothing is left to do here. For example, the relay no longer knows the transfer.
        if isSaved { return savedOnly(as: title) }
        let reason = error.reason ?? ""
        if reason == "cancelled" { return .drop("\(title): transfer cancelled.", TransferEnd(.cancelled)) }
        // A code is valid for one transfer, so this one cannot start again.
        if isOneTime, Self.codeEnded.contains(reason) { return failed("The code has ended. Create a new code to send it again.") }
        // The core also gives up a file that is no longer the one that was offered.
        guard Self.closed.contains(reason) || direction == .send && (error.code == "integrity" || reason == "conflict") else {
            // This includes "destination_exists": every transfer has a folder of its own, so a new name would not help.
            return .hold(stopped(error.message))
        }
        if direction == .receive { return failed(error.message) }
        if isOneTime { return failed("\(error.message) Create a new code to send it again.") }
        // Sending again needs a new ID.
        return .hold(stopped(error.message).changed { $0.id = Self.newId() })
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
