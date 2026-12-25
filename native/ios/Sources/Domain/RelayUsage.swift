import Foundation

/// File traffic of the group in this month, on a relay that limits it. Text and files that go directly do not count.
public struct RelayUsage: Equatable, Sendable {
    public let usedBytes: Int64
    public let limitBytes: Int64
    public let resets: Date

    public init(usedBytes: Int64, limitBytes: Int64, resets: Date) {
        self.usedBytes = usedBytes
        self.limitBytes = limitBytes
        self.resets = resets
    }

    /// Used part of the limit, from 0 to 1.
    public var share: Double { limitBytes > 0 ? min(1, max(0, Double(usedBytes) / Double(limitBytes))) : 1 }
}
