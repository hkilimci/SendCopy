/// What happens when a known device sends something. Each device decides this for itself. The raw value is the name in the core.
public enum DeviceRule: String, Sendable, CaseIterable {
    case ask, allow
    /// Only a new one-time code works.
    case deny
}

/// A saved device outside the group.
public struct KnownDevice: Identifiable, Equatable, Sendable {
    public static let maxTag = 40

    public let id: String
    public let name: String
    public let platform: String
    /// This phone can send to it now. That needs a connection, and the device must have saved this phone too.
    public let isOnline: Bool
    /// What this phone does when the device sends something.
    public let rule: DeviceRule
    public let tag: String

    public init(id: String, name: String, platform: String, isOnline: Bool, rule: DeviceRule, tag: String = "") {
        self.id = id
        self.name = name
        self.platform = platform
        self.isOnline = isOnline
        self.rule = rule
        self.tag = tag
    }

    public var peer: Peer { Peer(id: id, name: name, platform: platform, isOnline: isOnline) }
}

/// A device that met this phone with a one-time code and can be saved.
public struct Contact: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let platform: String

    public init(id: String, name: String, platform: String) {
        self.id = id
        self.name = name
        self.platform = platform
    }
}
