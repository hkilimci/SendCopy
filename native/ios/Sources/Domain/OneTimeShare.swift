import Foundation

/// Content that waits until another device enters its code.
public struct OneTimeShare: Equatable, Sendable {
    public static let codeLength = 6

    public let code: String
    public let expires: Date
    public let title: String
    public let server: String
    /// Like `TransferJob.path`.
    public let path: String
    public let name: String

    public init(code: String, expires: Date, title: String, server: String, path: String, name: String) {
        self.code = code
        self.expires = expires
        self.title = title
        self.server = server
        self.path = path
        self.name = name
    }

    /// The content becomes a normal transfer to the device that entered the code.
    public func claimed(by receiverId: String, name receiverName: String, now: Date) -> TransferJob {
        TransferJob(server: server, direction: .send, path: path, name: name, peerId: receiverId, peerName: receiverName, started: now, route: .oneTime, oneTimeCode: code)
    }

    /// Keeps digits only, so a code that was copied as "123 456" works.
    public static func normalizeCode(_ input: String) -> String { String(input.filter { ("0"..."9").contains($0) && $0.isASCII }.prefix(codeLength)) }
}
