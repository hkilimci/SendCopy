import Foundation

/// What one device did in the period.
public struct DeviceSummary: Hashable, Sendable, Identifiable {
    public let party: Party
    /// Nil when the device is in no group now.
    public let device: Device?
    public internal(set) var sent = Tally()
    public internal(set) var received = Tally()
    public internal(set) var lastAt: Date?

    public var id: String { party.id }
    public var total: Tally { sent + received }
    public var isOnline: Bool { device?.isOnline ?? false }
    public var groupId: Int64 { device?.groupId ?? 0 }
    /// For sorting, because a table cannot sort missing values.
    public var lastSort: Date { lastAt ?? .distantPast }
}

/// What one group did in the period.
public struct GroupSummary: Hashable, Sendable, Identifiable {
    public let id: Int64
    /// Nil when the group does not exist any more. Only its transfers are left.
    public let createdAt: Date?
    public let members: [Device]
    public internal(set) var total = Tally()
    public internal(set) var lastAt: Date?

    public var name: String { Texts.group(id) }
    public var online: Int { members.count(where: \.isOnline) }
    public var memberNames: String { createdAt == nil ? "Ended" : members.isEmpty ? "No devices" : members.map(\.party.name).joined(separator: ", ") }
    public var createdSort: Date { createdAt ?? .distantPast }
    public var lastSort: Date { lastAt ?? .distantPast }
}

extension Snapshot {
    /// All devices that are in a group, and all others that sent or received something.
    public var deviceSummaries: [DeviceSummary] {
        var found = Dictionary(devices.map { ($0.id, DeviceSummary(party: $0.party, device: $0)) }) { first, _ in first }
        // The newest name wins for a device that is in no group.
        for link in links.sorted(by: { $0.lastAt > $1.lastAt }) {
            for (party, tally) in [(link.sender, \DeviceSummary.sent), (link.receiver, \DeviceSummary.received)] {
                var summary = found[party.id] ?? DeviceSummary(party: party, device: nil)
                summary[keyPath: tally] += link.tally
                summary.lastAt = max(summary.lastAt ?? .distantPast, link.lastAt)
                found[party.id] = summary
            }
        }
        return Array(found.values)
    }

    /// All groups that exist, and those whose transfers are still in the log.
    public var groupSummaries: [GroupSummary] {
        let members = Dictionary(grouping: devices, by: \.groupId)
        var found = Dictionary(groups.map { ($0.id, GroupSummary(id: $0.id, createdAt: $0.createdAt, members: members[$0.id] ?? [])) }) { first, _ in first }
        for link in links where link.groupId != 0 {
            var summary = found[link.groupId] ?? GroupSummary(id: link.groupId, createdAt: nil, members: [])
            summary.total += link.tally
            summary.lastAt = max(summary.lastAt ?? .distantPast, link.lastAt)
            found[link.groupId] = summary
        }
        return Array(found.values)
    }
}
