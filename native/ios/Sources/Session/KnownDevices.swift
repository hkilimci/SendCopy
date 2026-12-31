import Domain
import Foundation
import Observation

/// Saved devices outside the group. The core keeps the list, so it is known only while this phone is connected.
@MainActor
@Observable
public final class KnownDevices {
    public private(set) var devices: [KnownDevice] = []
    /// Devices of the last one-time codes that are not saved yet.
    public private(set) var contacts: [Contact] = []

    /// Sends a command, and reads all devices again.
    @ObservationIgnored var change: (String, [String: JSON]) async throws -> Void = { _, _ in }

    public func save(_ contact: Contact) async throws { try await change("save_device", ["deviceId": .string(contact.id), "rule": .string(DeviceRule.ask.rawValue)]) }

    public func setRule(_ rule: DeviceRule, of device: KnownDevice) async throws {
        try await change("update_device", ["deviceId": .string(device.id), "rule": .string(rule.rawValue)])
    }

    /// An empty tag removes it.
    public func setTag(_ tag: String, of device: KnownDevice) async throws {
        let tag = String(tag.trimmingCharacters(in: .whitespacesAndNewlines).prefix(KnownDevice.maxTag))
        try await change("update_device", ["deviceId": .string(device.id), "tag": .string(tag)])
    }

    public func forget(_ device: KnownDevice) async throws { try await change("forget_device", ["deviceId": .string(device.id)]) }

    /// Takes over the lists from the answer of the core. Without an answer they are empty.
    func show(_ all: JSON) {
        let saved = (all["saved"].array ?? []).compactMap(KnownDevice.init(parsing:)), met = (all["contacts"].array ?? []).compactMap(Contact.init(parsing:))
        if saved != devices { devices = saved }
        if met != contacts { contacts = met }
    }
}

extension KnownDevice {
    init?(parsing device: JSON) {
        guard let peer = Peer(parsing: device), let rule = device["rule"].text.flatMap(DeviceRule.init) else { return nil }
        self.init(id: peer.id, name: peer.name, platform: peer.platform, isOnline: peer.isOnline, rule: rule, tag: device["tag"].text ?? "")
    }
}

extension Contact {
    init?(parsing device: JSON) {
        guard let peer = Peer(parsing: device) else { return nil }
        self.init(id: peer.id, name: peer.name, platform: peer.platform)
    }
}
