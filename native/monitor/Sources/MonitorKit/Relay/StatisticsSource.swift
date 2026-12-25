import Foundation

/// Limits the list of transfers. Nil and 0 mean everything.
public struct TransferFilter: Hashable, Sendable {
    public var kind: Kind?
    public var route: Route?
    public var transport: Transport?
    public var outcome: Outcome?
    public var groupId: Int64 = 0
    public var device: Party?

    public init(groupId: Int64 = 0, device: Party? = nil) {
        self.groupId = groupId
        self.device = device
    }

    public var isEmpty: Bool { self == TransferFilter() }
}

/// One page of the log, newest first.
public struct TransferPage: Decodable, Sendable {
    public let transfers: [Transfer]
    public let more: Bool

    public init(transfers: [Transfer], more: Bool) {
        self.transfers = transfers
        self.more = more
    }
}

/// The relay, as far as this app needs it. It only reads.
public protocol StatisticsSource: Sendable {
    /// `groupId` limits only the transfers. 0 means all of them. The hours are those of `zone`.
    func snapshot(since: Date, groupId: Int64, zone: TimeZone) async throws -> Snapshot
    /// `before` is the ID of the last transfer of the page before.
    func transfers(_ filter: TransferFilter, since: Date, before: Int64?) async throws -> TransferPage
}

public enum StatisticsError: Error, Equatable, LocalizedError {
    case wrongToken, off, busy, unreachable(String), unreadable

    public var errorDescription: String? {
        switch self {
        case .wrongToken: "The relay does not accept this admin token."
        case .off: "This relay has no admin API. Install the current version on the relay, set ADMIN_TOKEN there and restart it."
        case .busy: "The relay got too many wrong requests. Try again in a minute."
        case .unreachable(let reason): "The relay does not answer. \(reason)"
        case .unreadable: "The relay sent an answer that this app does not understand. Update the relay and the app."
        }
    }
}
