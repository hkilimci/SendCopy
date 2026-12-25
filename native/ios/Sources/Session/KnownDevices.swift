import Domain
import Foundation
import Observation

/// Saved devices outside the group. The relay keeps the list, so it is known only while this phone is connected.
@MainActor
@Observable
public final class KnownDevices {
    public private(set) var devices: [KnownDevice] = []
    /// Devices of the last one-time codes that are not saved yet.
    public private(set) var contacts: [Contact] = []

    @ObservationIgnored private let core: any Core
    @ObservationIgnored private let background: Background
    /// Changes when the connection ends, so that a late answer is not used.
    @ObservationIgnored private var connection = 0

    init(core: any Core, background: Background) {
        self.core = core
        self.background = background
    }

    public func save(_ contact: Contact) async throws {
        try await change { [self] in
            try await core.call(.request("add_known_device", [
                "device": .object(["deviceId": .string(contact.deviceId), "deviceName": .string(contact.name), "platform": .string(contact.platform)]),
                "fingerprint": .string(contact.fingerprint), "action": .string(DeviceRule.ask.rawValue),
            ]))
            contacts.removeAll { $0.deviceId == contact.deviceId }
        }
    }

    public func setRule(_ rule: DeviceRule, of device: KnownDevice) async throws {
        try await change { [self] in try await core.call(.request("update_known_device", ["knownDeviceId": .string(device.id), "action": .string(rule.rawValue)])) }
    }

    /// An empty tag removes it.
    public func setTag(_ tag: String, of device: KnownDevice) async throws {
        let tag = String(tag.trimmingCharacters(in: .whitespacesAndNewlines).prefix(KnownDevice.maxTag))
        try await change { [self] in try await core.call(.request("update_known_device", ["knownDeviceId": .string(device.id), "tag": .string(tag)])) }
    }


    public func forget(_ device: KnownDevice) async throws {
        try await change { [self] in
            try await core.call(.request("delete_known_device", ["knownDeviceId": .string(device.id)]))
            devices.removeAll { $0.id == device.id }
        }
    }

    func refresh() async {
        let current = connection
        // Without an answer, the next connection or event reads the lists again.
        guard let saved = try? await core.call(.request("known_devices")), current == connection else { return }
        devices = (saved.array ?? []).compactMap(KnownDevice.init(parsing:))
        guard let met = try? await core.call(.request("contacts")), current == connection else { return }
        contacts = (met.array ?? []).compactMap(Contact.init(parsing:))
    }

    func offline() {
        connection += 1
        devices = []
        contacts = []
    }

    /// Reads the lists again also after a failure, because the relay may have changed them.
    private func change(_ action: @escaping @MainActor () async throws -> Void) async throws {
        try await background.complete { [self] in
            defer { background.launch { [self] in await refresh() } }
            try await action()
        }
    }
}

extension KnownDevice {
    init?(parsing device: JSON) {
        guard let id = device["knownDeviceId"].text else { return nil }
        self.init(
            id: id, name: device["knownDeviceName"].text ?? "Device", platform: device["knownDevicePlatform"].text ?? "", isOnline: device["isConnected"].flag == true,
            rule: DeviceRule(wireName: device["action"].text ?? ""), remoteRule: device["remoteAction"].text.map(DeviceRule.init(wireName:)), tag: device["tag"].text ?? ""
        )
    }
}

extension Contact {
    init?(parsing contact: JSON) {
        guard let id = contact["deviceId"].text else { return nil }
        self.init(
            deviceId: id, name: contact["deviceName"].text ?? "Device", platform: contact["platform"].text ?? "", fingerprint: contact["fingerprint"].text ?? "",
            metAt: contact["metAt"].text ?? ""
        )
    }
}
