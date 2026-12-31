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
    case member(peers: [PeerRow])
}

/// A device that has just come into the group.
public struct NewcomerRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String?
    /// This phone has added it.
    public let canUndo: Bool

    init(_ device: Newcomer) {
        id = device.id
        title = "\(device.name) joined your group."
        detail = device.addedBy.map { "\($0) added it." }
        canUndo = device.addedBy == nil
    }
}

/// Something that only the user can decide, because a yes cannot be taken back.
public struct Decision: Equatable, Sendable {
    public let title: String
    public let text: String
    public let button: String
}

/// The connection to the relay, and the group of this phone.
@MainActor
@Observable
public final class DevicesModel {
    /// False uses the relay of SendCopy.
    public var usesOwnRelay: Bool
    /// The address of the own relay.
    public var serverInput: String
    /// Why the user is asked to forget the group only on this device.
    private var forgetTitle: String?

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
        let isWanted = session.relay != nil && !session.isStateDamaged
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
        return session.group.map { .member(peers: $0.peers.map { PeerRow($0) }) } ?? .none
    }

    /// Why nothing can be sent to the group now.
    public var groupProblem: String? {
        switch session.group?.conflict {
        case .with(let name): "\(name) knows a different version of this group, so nothing is sent. Leave the group on one of the two devices and join again."
        case .unclear: "The devices of this group do not agree on its members, so nothing is sent. Leave the group and join again."
        case nil: nil
        }
    }

    /// The core still reads the group. This takes a moment and is no problem.
    public var isCheckingGroup: Bool { session.group?.isUsable == false && groupProblem == nil }
    public var canAddDevice: Bool { session.group?.isUsable == true }

    public var newcomers: [NewcomerRow] { session.newcomers.map(NewcomerRow.init) }

    /// What the app asks the user now.
    public var decision: Decision? {
        // After a yes, the reason stays until the work is done.
        if activity.current != nil { return nil }
        if session.isStateDamaged {
            return Decision(
                title: "SendCopy cannot open the keys of this device", text: "Start again as a new device? It then has to join its group again. Your history stays.",
                button: "Start Again"
            )
        }
        return forgetTitle.map { Decision(title: $0, text: "Forget the group only on this device? The other devices show it until one of them removes it.", button: "Forget") }
    }

    /// The relay is away, and leaving the group needs it.
    public var canForgetGroup: Bool { session.state == .reconnecting && session.group != nil }
    public func forgetGroup() { forgetTitle = "This works without the relay" }

    public func decide(_ yes: Bool) {
        if session.isStateDamaged {
            if yes { activity.run("Connecting…", done: "Connected as a new device.") { [self] in try await session.startAgain() } } else { disconnect() }
        } else {
            forgetTitle = nil
            if yes { activity.run("Leaving the group…", done: "This device has forgotten the group.") { [self] in try await session.forgetGroup() } }
        }
    }

    public func connect() {
        activity.run("Connecting…") { [self] in
            do { try await session.connect(usesOwnRelay ? serverInput : RelayAddress.sendCopy) } catch {
                // The user gets a question instead.
                if session.isStateDamaged { return }
                throw error
            }
            // Shows the spelling that the session uses.
            if usesOwnRelay { serverInput = session.settings.ownServer }
            onConnected()
            activity.note("Connected.")
        }
    }

    public func disconnect() { activity.run("Disconnecting…", done: "Disconnected.") { [self] in try await session.disconnect() } }

    public func createGroup() { activity.run("Creating a group…", done: "Now add your other devices.") { [self] in try await session.createGroup() } }

    public func leaveGroup() {
        activity.run("Leaving the group…") { [self] in
            do { try await session.leaveGroup() } catch let failure as CoreFailure {
                return forgetTitle = failure.error.isTemporary ? "The relay did not answer" : "This device could not leave the group"
            }
            activity.note("This device left the group.")
        }
    }

    /// Takes back that this phone has added a device.
    public func undoJoin(_ id: String) {
        guard let device = session.newcomers.first(where: { $0.id == id }) else { return }
        activity.run("Removing \(device.name)…", done: "\(device.name) was removed.") { [self] in try await session.undoJoin(device) }
    }

    /// The user has seen the new device.
    public func dismiss(_ id: String) { if let device = session.newcomers.first(where: { $0.id == id }) { session.dismiss(device) } }

    public func remove(_ id: String) {
        guard let peer = session.peers.first(where: { $0.id == id }) else { return }
        activity.run("Removing \(peer.name)…", done: "\(peer.name) was removed.") { [self] in try await session.removeDevice(peer) }
    }
}
