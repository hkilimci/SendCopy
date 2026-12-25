import Foundation

/// What iOS shows about the transfers while the app is hidden. iOS takes the time back when this does not
/// move for about 30 seconds. So it counts in small steps, never goes back, and also lasts for the moment
/// between two files.
public struct LongProgress: Equatable, Sendable {
    /// Steps of one transfer. In whole percent, a large file on a slow network would not move for too long.
    private static let steps = 10_000.0
    private static let patience: TimeInterval = 20

    public private(set) var title = ""
    public private(set) var text = ""
    /// Finished share of each transfer that has moved, from 0 to 1.
    private var shares: [String: Double] = [:]
    private var lastMove = Date.distantPast

    public init() {}

    public var total: Int64 { Int64(shares.count) * Int64(Self.steps) }
    public var completed: Int64 { shares.values.reduce(0) { $0 + Int64($1 * Self.steps) } }

    /// Returns false when nothing needs the time any more. A transfer that waits for a person does not move, so it does not count.
    public mutating func follow(_ rows: [TransferRow], shares current: [String: Double], now: Date) -> Bool {
        let open = rows.filter { $0.phase != .stopped }
        let moving = open.filter { $0.phase == .running && current[$0.id] ?? 0 > 0 }
        for row in moving { shares[row.id] = max(shares[row.id] ?? 0, min(current[row.id] ?? 0, 1)) }
        for id in shares.keys where !open.contains(where: { $0.id == id }) { shares[id] = 1 }
        if let first = moving.first {
            lastMove = now
            title = moving.count > 1 ? "\(moving.count) transfers" : first.isSending ? "Sending" : "Receiving"
            text = first.title
            return true
        }
        if !open.isEmpty, now < lastMove + Self.patience { return true }
        self = LongProgress()
        return false
    }
}
