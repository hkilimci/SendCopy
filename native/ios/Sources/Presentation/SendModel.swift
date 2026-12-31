import Domain
import Foundation
import Observation
import Session

/// The question "Send to which device?".
public struct SendUi: Equatable, Sendable {
    public let title: String
    public let peers: [PeerRow]
    /// Why there is no device to choose.
    public let hint: String?
    public let canUseCode: Bool
}

/// Content that waits until the user chooses where it goes. It comes from the share sheet, a picker or the history.
@MainActor
@Observable
public final class SendModel {
    private enum Content {
        /// It enters the history when it is sent.
        case shared(SharedContent)
        case item(ClipEntry)
    }

    /// The user is asked about the last one. A slow picker can bring its content while another question is open.
    private var contents: [Content] = []
    private var content: Content? { contents.last }
    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let activity: Activity

    init(session: RelaySession, activity: Activity) {
        self.session = session
        self.activity = activity
    }

    /// Nil when nothing waits.
    public var state: SendUi? { content.map { SendUi(title: title($0), peers: targets.map { PeerRow($0) }, hint: hint, canUseCode: canUseCode($0)) } }

    public func begin(_ shared: SharedContent) {
        if shared.isEmpty {
            session.release(shared)
            activity.note("There is nothing to send.")
        } else { contents.append(.shared(shared)) }
    }

    public func begin(_ entry: ClipEntry) { contents.append(.item(entry)) }

    public func cancel() {
        if case .shared(let shared) = content { session.release(shared) }
        _ = contents.popLast()
    }

    public func send(to peerId: String) {
        guard let peer = targets.first(where: { $0.id == peerId && $0.isOnline }) else { return }
        finish(done: "Sending to \(peer.name)…") { [session] in
            switch $0 {
            case .shared(let shared): try await session.send(shared, to: peer)
            case .item(let entry): try await session.transfers.send(entry.outgoing, to: peer)
            }
        }
    }

    public func sendByCode() {
        finish(done: "Scan or enter the code on the other device.") { [session] in
            switch $0 {
            case .shared(let shared): try await session.shareByCode(shared)
            case .item(let entry): try await session.meetings.share(entry.outgoing)
            }
        }
    }

    /// Closes the question at once, because a large file takes some time. After a failure the user can choose again.
    private func finish(done: String, _ action: @escaping @MainActor (Content) async throws -> Void) {
        guard let chosen = contents.popLast() else { return }
        activity.attempt(done: done) { [self] in
            do { try await action(chosen) } catch {
                contents.append(chosen)
                throw error
            }
        }
    }

    private func title(_ content: Content) -> String {
        switch content {
        case .item(let entry): entry.title
        case .shared(let shared):
            switch shared.files.count {
            case 0: String((shared.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
            case 1: shared.files[0].name
            default: "\(shared.files.count) files"
            }
        }
    }

    /// A code carries one item.
    private func canUseCode(_ content: Content) -> Bool {
        let items = switch content {
        case .item(let entry): entry.outgoing.count
        case .shared(let shared): shared.itemCount
        }
        return items == 1 && session.state == .online && session.meetings.share == nil && session.meetings.current == nil
    }

    private var hint: String? {
        if session.relay == nil { return "Connect to a relay in Settings first." }
        if session.state != .online { return "Connecting…" }
        if targets.contains(where: \.isOnline) { return nil }
        if !targets.isEmpty { return "No other device is online. Open SendCopy there." }
        return session.group == nil ? "This device is not in a group. Add it in Devices, or use a one-time code." : "There are no other devices in your group yet."
    }

    /// The group, and known devices that take something without a code now.
    private var targets: [Peer] { session.peers + session.outside.filter(\.isOnline).map(\.peer) }
}
