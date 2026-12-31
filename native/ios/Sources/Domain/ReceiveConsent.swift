import Foundation

/// Permission that the user already gave, so that an offer needs no second question.
public struct ReceiveConsent: Sendable {
    private static let pause: TimeInterval = 2 * 60

    private var sender: String?
    private var until = Date.distantPast
    /// Unfinished transfers under "Accept all". A transfer that the user accepted alone is not here,
    /// so it can never extend an old permission.
    private var open: Set<String> = []

    public init() {}

    /// The user chose "Accept all" on this offer. It covers further files of the sender until a pause of two minutes.
    public mutating func receiveAll(_ offer: IncomingOffer) {
        open = [offer.id]
        sender = offer.senderId
    }

    /// Whether the user already agreed to this offer.
    public mutating func covers(_ offer: IncomingOffer, now: Date) -> Bool {
        if !offer.needsApproval { return true }
        // Clipboard content that needs an answer always needs its own.
        if offer.isClipboard || offer.senderId != sender || (open.isEmpty && now >= until) { return false }
        open.insert(offer.id)
        return true
    }

    /// Call this when a received transfer finished, stopped or was discarded.
    public mutating func ended(_ transferId: String, now: Date) {
        if open.remove(transferId) != nil { until = now + Self.pause }
    }

    /// Ends the permission, for example when the user disconnects.
    public mutating func withdraw() { sender = nil }
}
