import Foundation

/// Two devices meet once, and then they know each other's key. The core tells what the user has to do.
public struct Meeting: Equatable, Sendable {
    /// `join` brings the guest into the group of the host, and `transfer` brings it one file.
    public enum Purpose: String, Sendable { case join, transfer }

    /// The guest has entered the code that the host shows.
    public enum Role: String, Sendable { case guest, host }

    public enum Stage: Equatable, Sendable {
        /// The other device has to act.
        case waiting
        /// The user types this number on the other device.
        case showNumber(String)
        /// The other device shows a number.
        case enterNumber(deviceName: String)
        /// Only the user knows whether the other device has accepted the number.
        case confirm
        /// `afterNumber` is true when the user has typed the right number here. The other device then has to confirm it.
        case finishing(afterNumber: Bool)
    }

    public let purpose: Purpose
    public let role: Role
    public let stage: Stage
    /// Our one-time code that the other device has used.
    public let code: String?

    public init(purpose: Purpose, role: Role, stage: Stage, code: String? = nil) {
        self.purpose = purpose
        self.role = role
        self.stage = stage
        self.code = code
    }
}

/// A device that typed the words of the group and waits for a member. Nothing is known about it yet.
public struct JoinRequest: Identifiable, Equatable, Sendable {
    /// The ID of the meeting.
    public let id: String
    public init(id: String) { self.id = id }
}

/// The code that lets another device join the group.
public struct GroupCode: Equatable, Sendable {
    /// The text of the QR code. It works for one device and not for long.
    public let qr: String
    public let words: String
    public let expires: Date

    public init(qr: String, words: String, expires: Date) {
        self.qr = qr
        self.words = words
        self.expires = expires
    }
}
