import Foundation

/// Permission that the user already gave, so that an offer needs no second question.
public struct ReceiveConsent: Sendable {
    private static let codeWindow: TimeInterval = 10 * 60
    private static let pause: TimeInterval = 2 * 60

    private var code: (senderId: String, until: Date)?
    private var sender: String?
    private var until = Date.distantPast
    /// Unfinished transfers under "Accept all". A transfer that the user accepted alone is not here,
    /// so it can never extend an old permission.
    private var open: Set<String> = []

    public init() {}

    /// The user entered a one-time code. It covers one transfer of that sender.
    public mutating func codeEntered(senderId: String, now: Date) { code = (senderId, now + Self.codeWindow) }

    /// Whether the file of an entered code is still expected.
    public func awaitsCodeTransfer(now: Date) -> Bool { code.map { now < $0.until } ?? false }

    /// The user chose "Accept all" on this offer. It covers further files of the sender until a pause of two minutes.
    public mutating func receiveAll(_ offer: IncomingOffer) {
        open = [offer.id]
        sender = offer.senderId
    }

    /// Whether the user already agreed to this offer. A yes uses up a one-time code.
    public mutating func covers(_ offer: IncomingOffer, now: Date) -> Bool {
        if offer.route == .oneTime {
            guard code?.senderId == offer.senderId, awaitsCodeTransfer(now: now) else { return false }
            code = nil
            return true
        }
        if !offer.needsApproval { return true }
        // Clipboard content that needs an answer always needs its own.
        if offer.isBundle || offer.senderId != sender || (open.isEmpty && now >= until) { return false }
        open.insert(offer.id)
        return true
    }

    /// Call this when a received transfer finished, stopped or was discarded.
    public mutating func ended(_ transferId: String, now: Date) {
        if open.remove(transferId) != nil { until = now + Self.pause }
    }

    /// Ends every permission, for example when the user disconnects.
    public mutating func withdraw() {
        code = nil
        sender = nil
    }
}
