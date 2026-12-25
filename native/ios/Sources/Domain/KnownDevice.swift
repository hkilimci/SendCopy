/// What happens when a known device sends something. Each device decides this for itself. The raw value is the name in the core.
public enum DeviceRule: String, Sendable, CaseIterable {
    case ask, allow
    /// Only a new one-time code works.
    case oneTimeCode

    /// Older entries can carry `deny`, which now also means that only a code works.
    public init(wireName: String) { self = DeviceRule(rawValue: wireName) ?? .oneTimeCode }
}

/// A saved device outside the group.
public struct KnownDevice: Identifiable, Equatable, Sendable {
    public static let maxTag = 40

    public let id: String
    public let name: String
    public let platform: String
    public let isOnline: Bool
    /// What this phone does when the device sends something.
    public let rule: DeviceRule
    /// What the device does when this phone sends something. Nil until the device has saved this phone too.
    public let remoteRule: DeviceRule?
    public let tag: String

    public init(id: String, name: String, platform: String, isOnline: Bool, rule: DeviceRule, remoteRule: DeviceRule?, tag: String = "") {
        self.id = id
        self.name = name
        self.platform = platform
        self.isOnline = isOnline
        self.rule = rule
        self.remoteRule = remoteRule
        self.tag = tag
    }

    /// The device takes content from this phone without a code.
    public var isReachable: Bool { remoteRule == .ask || remoteRule == .allow }
    public var peer: Peer { Peer(id: id, name: name, platform: platform, isOnline: isOnline, route: .known) }
}

/// A device that exchanged a one-time code with this phone and can be saved.
public struct Contact: Identifiable, Equatable, Sendable {
    public let deviceId: String
    public let name: String
    public let platform: String
    public let fingerprint: String
    public let metAt: String

    public init(deviceId: String, name: String, platform: String, fingerprint: String, metAt: String) {
        self.deviceId = deviceId
        self.name = name
        self.platform = platform
        self.fingerprint = fingerprint
        self.metAt = metAt
    }

    /// A new code brings back a suggestion that the user has dismissed.
    public var id: String { "\(deviceId)|\(metAt)" }
}

/// A device that entered the pairing code of this group and waits for a member.
public struct JoinRequest: Equatable, Sendable {
    public let deviceId: String
    public let name: String
    public let platform: String

    public init(deviceId: String, name: String, platform: String) {
        self.deviceId = deviceId
        self.name = name
        self.platform = platform
    }
}
