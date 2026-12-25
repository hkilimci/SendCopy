import Domain
import Foundation
import Observation
import Session

/// A saved device outside the group.
public struct KnownRow: Identifiable, Equatable, Sendable {
    public let peer: PeerRow
    public let rule: DeviceRule
    public let tag: String
    /// Without a one-time code.
    public let canReceive: Bool

    public var id: String { peer.id }

    init(_ device: KnownDevice) {
        let state = switch device.remoteRule {
        case nil: " · has not saved this device, needs a one-time code"
        case .oneTimeCode: " · receives only with a one-time code"
        case _ where !device.isOnline: " · offline"
        case .ask: " · asks before it receives"
        case .allow: ""
        }
        peer = PeerRow(device.peer, detail: Texts.platform(device.platform) + state)
        rule = device.rule
        tag = device.tag
        canReceive = device.isReachable
    }
}

/// A device of the last one-time codes that the user can save.
public struct ContactRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let detail: String
}

/// Known devices: saved devices outside the group, with a rule for what they send and a tag.
@MainActor
@Observable
public final class KnownModel {
    private static let standardTags = ["Family", "Work", "Friends"]

    /// Limited like the tag itself.
    public var tagInput = "" { didSet { if tagInput.count > KnownDevice.maxTag { tagInput = String(tagInput.prefix(KnownDevice.maxTag)) } } }

    private var openedId: String?
    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let known: KnownDevices
    @ObservationIgnored private let activity: Activity

    init(session: RelaySession, activity: Activity) {
        self.session = session
        self.activity = activity
        known = session.known
    }

    public var rows: [KnownRow] { session.outside.map(KnownRow.init) }
    public var suggestions: [ContactRow] { contacts.map { ContactRow(id: $0.id, name: $0.name, detail: Texts.platform($0.platform)) } }

    /// Tags that the user can choose without typing.
    public var tags: [String] {
        var seen = Set<String>()
        return (known.devices.map(\.tag).filter { !$0.isEmpty }.sorted() + Self.standardTags).filter { seen.insert($0.lowercased()).inserted }
    }

    /// The device whose settings are open.
    public var opened: KnownRow? { device(openedId).map(KnownRow.init) }

    public func save(_ contactId: String) {
        guard let contact = known.contacts.first(where: { $0.id == contactId }) else { return }
        activity.run("Saving \(contact.name)…", done: "\(contact.name) saved. You can send to it without a code now.") { [known] in try await known.save(contact) }
    }

    /// The suggestion returns with the next one-time code.
    public func dismiss(_ contactId: String) {
        let current = Set(known.contacts.map(\.id))
        activity.attempt { [session] in try await session.changeSettings { $0.dismissedContacts = $0.dismissedContacts.intersection(current).union([contactId]) } }
    }

    public func open(_ id: String) {
        guard let device = device(id) else { return }
        tagInput = device.tag
        openedId = id
    }

    public func close() { openedId = nil }

    public func setRule(_ rule: DeviceRule) { change { [known] in if $0.rule != rule { try await known.setRule(rule, of: $0) } } }

    /// Saves what the user typed, or one of `tags`. An empty tag removes it.
    public func saveTag(_ text: String? = nil) {
        let tag = (text ?? tagInput).trimmingCharacters(in: .whitespacesAndNewlines)
        tagInput = tag
        change { [known] in if $0.tag != tag { try await known.setTag(tag, of: $0) } }
    }

    /// Gives the device, with its rule and tag, to the other devices of the group.
    public func forget() {
        guard let device = device(openedId) else { return }
        close()
        activity.run("Deleting \(device.name)…", done: "\(device.name) was deleted.") { [known] in try await known.forget(device) }
    }

    private func change(_ action: @escaping @MainActor (KnownDevice) async throws -> Void) {
        guard let device = device(openedId) else { return }
        activity.run("Saving \(device.name)…") { try await action(device) }
    }

    private func device(_ id: String?) -> KnownDevice? { known.devices.first { $0.id == id } }
    private var contacts: [Contact] { known.contacts.filter { !session.settings.dismissedContacts.contains($0.id) } }

    public static func label(_ rule: DeviceRule) -> String {
        switch rule {
        case .ask: "Ask Before Receiving"
        case .allow: "Always Allow"
        case .oneTimeCode: "One-Time Code Only"
        }
    }
}

extension RelaySession {
    /// Known devices that are not in the group. In the group, the group is the better way.
    var outside: [KnownDevice] { known.devices.filter { device in !peers.contains { $0.id == device.id } } }
}
