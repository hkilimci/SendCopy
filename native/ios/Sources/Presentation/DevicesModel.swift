import Domain
import Foundation
import Observation
import Session

/// Another device that this phone can send to.
public struct PeerRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let detail: String
    public let isOnline: Bool
    public let isPhone: Bool

    init(_ peer: Peer, detail: String? = nil) {
        id = peer.id
        name = peer.name
        self.detail = detail ?? (peer.isOnline ? Texts.platform(peer.platform) : "\(Texts.platform(peer.platform)) · offline")
        isOnline = peer.isOnline
        isPhone = ["android", "ios"].contains(peer.platform.lowercased())
    }
}

public struct ConnectionUi: Equatable, Sendable {
    public let text: String
    public let isOnline: Bool
    /// The user wants a connection. The button then says Disconnect, also while the phone is offline.
    public let isWanted: Bool
}

/// The group of this phone.
public enum GroupUi: Equatable, Sendable {
    /// The group is known only while the phone is connected.
    case unknown
    case none
    /// A member of the group must accept this phone first.
    case waiting
    case member(peers: [PeerRow])
}

/// A device that wants to join the group.
public struct JoinRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let detail: String

    init(_ request: JoinRequest) {
        id = request.deviceId
        name = request.name
        detail = Texts.platform(request.platform)
    }
}

/// The connection to the relay, and the group of this phone.
@MainActor
@Observable
public final class DevicesModel {
    /// False uses the relay of SendCopy.
    public var usesOwnRelay: Bool
    /// The address of the own relay.
    public var serverInput: String
    /// The boxes for the words of a pairing code.
    public private(set) var pairingInput = PairingWords()
    /// The camera looks for the QR code of another device.
    public var isScanning = false
    /// The user opened the pairing code of the group.
    private var showsCode = false

    @ObservationIgnored var onConnected: () -> Void = {}
    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let activity: Activity

    init(session: RelaySession, activity: Activity) {
        self.session = session
        self.activity = activity
        let settings = session.settings
        let isOwn = !settings.server.isEmpty && settings.server != RelayAddress.sendCopy
        usesOwnRelay = isOwn
        serverInput = settings.ownServer.isEmpty && isOwn ? settings.server : settings.ownServer
    }

    /// What the settings call the current relay.
    public var relayName: String {
        guard let relay = session.relay else { return "" }
        return relay == RelayAddress.sendCopy ? "SendCopy" : relay.split(separator: "://", maxSplits: 1).last.map(String.init) ?? relay
    }

    public var connection: ConnectionUi {
        let isWanted = session.relay != nil
        let text = switch session.state {
        case .online: "Connected"
        case .connecting: "Connecting…"
        case .reconnecting: "Connection lost. Reconnecting…"
        case .disconnected: isWanted ? "Offline. SendCopy tries again." : "Not connected"
        }
        return ConnectionUi(text: text, isOnline: session.state == .online, isWanted: isWanted)
    }

    public var group: GroupUi {
        guard session.state == .online else { return .unknown }
        if session.pairingCode != nil { return .member(peers: session.peers.map { PeerRow($0) }) }
        return session.joining == nil ? .none : .waiting
    }

    /// Devices that wait for the answer of a member.
    public var requests: [JoinRow] { session.joinRequests.map(JoinRow.init) }

    /// The pairing code while the user looks at it. It is shown only on request, because everybody who sees it can ask to join.
    public var shownCode: String? { showsCode ? session.pairingCode : nil }
    public func showCode() { showsCode = true }
    public func hideCode() { showsCode = false }

    public var canJoin: Bool { pairingInput.isComplete && activity.current == nil }

    /// Returns the box for the next word, or nil while the user still types this one.
    public func typeWord(_ text: String, in box: Int) -> Int? { pairingInput.type(text, in: box) }

    /// The user scanned the QR code of another device.
    public func scanned(_ text: String) {
        isScanning = false
        guard let words = PairingWords(parsing: text) else { return activity.note("This is not a pairing code of SendCopy.") }
        pairingInput = words
        joinGroup()
    }

    public func connect() {
        activity.run("Connecting…", done: "Connected.") { [self] in
            if usesOwnRelay {
                try await session.connect(serverInput)
                // Shows the spelling that the session uses.
                serverInput = session.settings.ownServer
            } else { try await session.connect(RelayAddress.sendCopy) }
            onConnected()
        }
    }

    public func disconnect() { activity.run("Disconnecting…", done: "Disconnected.") { [self] in try await session.disconnect() } }

    public func createGroup() {
        // The code of an earlier group was open, and the one of this group must not open by itself.
        showsCode = false
        activity.run("Creating a group…", done: "Scan the QR code of this group with your other device, then accept it here.") { [self] in try await session.createGroup() }
    }

    public func leaveGroup() { activity.run("Leaving the group…", done: "This device left the group.") { [self] in try await session.leaveGroup() } }

    public func joinGroup() {
        guard canJoin else { return }
        let code = pairingInput.code
        showsCode = false
        activity.run("Joining the group…") { [self] in
            let isMember = try await session.joinGroup(code)
            pairingInput = PairingWords()
            activity.note(isMember ? "This device joined the group." : "Accept this device on another device of the group.")
        }
    }

    public func cancelJoin() { activity.run("Cancelling…", done: "Request cancelled.") { [self] in try await session.cancelJoin() } }

    /// Lets a device into the group, or refuses it.
    public func answer(_ id: String, accept: Bool) {
        // Another member can answer in the moment of the tap.
        guard let request = session.joinRequests.first(where: { $0.deviceId == id }) else { return activity.note("This request is no longer waiting.") }
        activity.attempt(done: accept ? "\(request.name) can join now." : "\(request.name) was declined.") { [self] in try await session.answerJoin(request, accept: accept) }
    }

    public func remove(_ id: String) {
        guard let peer = session.peers.first(where: { $0.id == id }) else { return }
        activity.run("Removing \(peer.name)…", done: "\(peer.name) was removed.") { [self] in try await session.removeDevice(peer) }
    }
}
