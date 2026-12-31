/// The group of this phone, as its member log says.
public struct DeviceGroup: Equatable, Sendable {
    /// The devices know different versions of the group.
    public enum Conflict: Equatable, Sendable {
        /// This device knows another version.
        case with(name: String)
        case unclear
    }

    /// The four words. Nil until the relay has given them.
    public let words: String?
    /// Nothing can be sent until the core has read the member log, or until a conflict is over.
    public let isStopped: Bool
    public let conflict: Conflict?
    /// The other devices.
    public let peers: [Peer]
    /// Content can be sent, and devices can join.
    public var isUsable: Bool { !isStopped && conflict == nil }

    public init(words: String?, isStopped: Bool = false, conflict: Conflict? = nil, peers: [Peer] = []) {
        self.words = words
        self.isStopped = isStopped
        self.conflict = conflict
        self.peers = peers
    }
}

/// A device that has just come into the group.
public struct Newcomer: Identifiable, Equatable, Sendable {
    /// The ID of the device.
    public let id: String
    public let name: String
    /// The member that added it. Nil when it was this phone, which can then take it back.
    public let addedBy: String?

    public init(id: String, name: String, addedBy: String?) {
        self.id = id
        self.name = name
        self.addedBy = addedBy
    }
}
