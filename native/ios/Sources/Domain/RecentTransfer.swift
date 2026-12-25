import Foundation

public enum TransferResult: String, Codable, Sendable { case done, cancelled, failed }

/// How a transfer left the list for good.
public struct TransferEnd: Equatable, Sendable {
    public let result: TransferResult
    public let note: String?

    public init(_ result: TransferResult, _ note: String? = nil) {
        self.result = result
        self.note = note
    }
}

/// A transfer that is over. The user reads here what happened to it.
public struct RecentTransfer: Identifiable, Equatable, Codable, Sendable {
    static let limit = 50

    /// The ID of the transfer.
    public let id: String
    public let direction: TransferDirection
    public let title: String
    public let peerName: String
    public let ended: Date
    public let result: TransferResult
    public let note: String?

    public init(_ job: TransferJob, _ end: TransferEnd, now: Date) {
        id = job.id
        direction = job.direction
        title = job.title
        peerName = job.peerName
        ended = now
        result = end.result
        note = end.note
    }
}

extension [RecentTransfer] {
    /// The newest one is first.
    public func adding(_ new: RecentTransfer) -> [RecentTransfer] { Array(([new] + filter { $0.id != new.id }).prefix(RecentTransfer.limit)) }
}
