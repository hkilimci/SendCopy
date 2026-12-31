import Foundation

/// Content that waits until another device enters or scans its code.
public struct OneTimeShare: Equatable, Sendable {
    public let code: String
    /// The text of the QR code.
    public let qr: String
    public let expires: Date
    public let title: String
    public let server: String
    /// Like `TransferJob.path`.
    public let path: String
    public let name: String
    public let isClipboard: Bool
    /// When another device has used the code. The content then has to stay until their meeting is over.
    public var used: Date?

    public init(code: String, qr: String, expires: Date, title: String, server: String, path: String, name: String, isClipboard: Bool) {
        self.code = code
        self.qr = qr
        self.expires = expires
        self.title = title
        self.server = server
        self.path = path
        self.name = name
        self.isClipboard = isClipboard
    }

    /// The content becomes a normal transfer to the device that this one has met.
    public func transfer(to receiverId: String, name receiverName: String, now: Date) -> TransferJob {
        TransferJob(
            server: server, direction: .send, path: path, name: name, peerId: receiverId, peerName: receiverName, started: now, isClipboard: isClipboard, isOneTime: true
        )
    }
}

/// One-time codes and the numbers of a meeting have six digits.
public enum SixDigits {
    public static let count = 6

    /// Keeps digits only, so a code that was copied as "123 456" works.
    public static func normalize(_ input: String) -> String { String(input.filter { ("0"..."9").contains($0) && $0.isASCII }.prefix(count)) }

    /// "123456" is easier to read as "123 456".
    public static func spaced(_ digits: String) -> String { "\(digits.prefix(3)) \(digits.dropFirst(3))" }
}
