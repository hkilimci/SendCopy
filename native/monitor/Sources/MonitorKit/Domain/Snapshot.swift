import Foundation

public struct RelayGroup: Decodable, Hashable, Sendable, Identifiable {
    public let id: Int64
    public let createdAt: Date
}

/// A device that is in a group now.
public struct Device: Decodable, Hashable, Sendable, Identifiable {
    public let party: Party
    public let groupId: Int64
    public let pairedAt: Date
    public let isOnline: Bool
    public var id: String { party.id }

    private enum Key: String, CodingKey { case groupId, pairedAt, online }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        party = try Party(from: decoder)
        groupId = try values.decode(Int64.self, forKey: .groupId)
        pairedAt = try values.decode(Date.self, forKey: .pairedAt)
        isOnline = try values.decode(Bool.self, forKey: .online)
    }
}

/// A number of transfers and their bytes.
public struct Tally: Hashable, Sendable {
    public var count: Int64 = 0
    public var bytes: Int64 = 0

    public init(count: Int64 = 0, bytes: Int64 = 0) {
        self.count = count
        self.bytes = bytes
    }

    public static func + (a: Self, b: Self) -> Self { Self(count: a.count + b.count, bytes: a.bytes + b.bytes) }
    public static func += (a: inout Self, b: Self) { a = a + b }
}

/// The completed transfers from one device to another.
public struct DeviceLink: Decodable, Hashable, Sendable {
    public let groupId: Int64
    public let sender: Party
    public let receiver: Party
    public let count: Int64
    public let bytes: Int64
    public let lastAt: Date

    public var tally: Tally { Tally(count: count, bytes: bytes) }
}

/// Transfers of the same sort that ended in the same hour.
public struct HourSlot: Decodable, Hashable, Sendable {
    public let startedAt: Date
    public let kind: Kind
    public let route: Route
    public let transport: Transport
    public let outcome: Outcome
    public let count: Int64
    public let bytes: Int64

    public var tally: Tally { Tally(count: count, bytes: bytes) }
}

/// File bytes that the relay passed on in this billing month. Text and direct transfers do not count.
public struct Traffic: Decodable, Hashable, Sendable {
    public let bytes: Int64
    public let limit: Int64?
    public let resetsAt: Date

    public var share: Double? { limit.map { $0 > 0 ? min(1, Double(bytes) / Double($0)) : 1 } }
}

/// The relay at one moment, with its transfers of one period.
public struct Snapshot: Decodable, Sendable {
    public let now: Date
    /// Devices with an open connection, also those without a group.
    public let connected: Int
    public let traffic: Traffic
    public let groups: [RelayGroup]
    public let devices: [Device]
    public let links: [DeviceLink]
    public let hours: [HourSlot]
    /// The newest open transfers. They have no ID.
    public let running: [Transfer]
    /// The oldest transfer that the relay still knows, or nil without one.
    public let loggedSince: Date?

    private enum Key: CodingKey { case now, connected, traffic, groups, devices, links, hours, running, loggedSince }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        now = try values.decode(Date.self, forKey: .now)
        connected = try values.decode(Int.self, forKey: .connected)
        traffic = try values.decode(Traffic.self, forKey: .traffic)
        groups = try values.decode([RelayGroup].self, forKey: .groups)
        devices = try values.decode([Device].self, forKey: .devices)
        links = try values.decode([DeviceLink].self, forKey: .links)
        hours = try values.decode([HourSlot].self, forKey: .hours)
        running = try values.decode([Transfer].self, forKey: .running)
        let since = try values.decode(Date.self, forKey: .loggedSince)
        loggedSince = since.timeIntervalSince1970 > 0 ? since : nil
    }
}
