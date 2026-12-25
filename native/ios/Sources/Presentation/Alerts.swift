import Domain
import Foundation
import Observation
import Session

/// A notification for a user who does not see the app. The ID stays the same while its content changes.
public struct Alert: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let text: String
}

/// What the notifications of the phone show. A tap opens the app, and the answer is given there,
/// because iOS may already have paused the app and its connection.
@MainActor
@Observable
public final class Alerts {
    private static let join = "join:"

    /// The last thing that happened while the app was not visible.
    private var news: String?
    /// What stays on the screen after iOS has paused the app.
    private var frozen: [Alert]?
    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let transfers: TransfersModel
    @ObservationIgnored private let devices: DevicesModel

    var isAppVisible = false {
        didSet {
            guard isAppVisible else { return }
            news = nil
            frozen = nil
        }
    }

    init(session: RelaySession, transfers: TransfersModel, devices: DevicesModel) {
        self.session = session
        self.transfers = transfers
        self.devices = devices
    }

    /// Empty while the user sees the app, because the app shows the same.
    public var current: [Alert] {
        if isAppVisible { return [] }
        if let frozen { return frozen }
        var alerts = transfers.offers.map {
            Alert(
                id: "offer:\($0.id)", title: $0.isBundle ? "Incoming clipboard" : "Incoming file",
                text: $0.isBundle ? "\($0.sender) wants to send clipboard content." : "\($0.sender) wants to send \($0.title)."
            )
        }
        // The text itself can be private, and a notification can be on the lock screen.
        if let text = session.textOffer { alerts.append(Alert(id: "text", title: "Incoming text", text: "\(text.senderName) wants to send text.")) }
        for request in devices.requests { alerts.append(Alert(id: Self.join + request.id, title: "Join request", text: "\(request.name) wants to join your group.")) }
        if let news { alerts.append(Alert(id: "news", title: "SendCopy", text: news)) }
        return alerts
    }

    func tell(_ text: String) { news = text }

    static func isJoinRequest(_ id: String) -> Bool { id.hasPrefix(join) }

    /// The offers stay visible although the connection ends, and the user reads what is not finished.
    func freeze() {
        guard !isAppVisible, frozen == nil else { return }
        if session.need.work.contains(.transfer) { news = "The transfer is paused. Open SendCopy to continue." }
        else if session.codes.share != nil { news = "The one-time code ended. Keep SendCopy open until the other device has entered it." }
        else if session.joining != nil { news = "Accept this device on another device of your group, and then open SendCopy again." }
        frozen = current
    }
}
