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
    /// A tap on an alert whose ID starts with this opens the page of the devices.
    private static let devicesPage = "devices:"

    /// The last thing that happened while the app was not visible.
    private var news: String?
    /// What stays on the screen after iOS has paused the app.
    private var frozen: [Alert]?
    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let transfers: TransfersModel
    @ObservationIgnored private let devices: DevicesModel
    @ObservationIgnored private let meetings: MeetingModel

    var isAppVisible = false {
        didSet {
            guard isAppVisible else { return }
            news = nil
            frozen = nil
        }
    }

    init(session: RelaySession, transfers: TransfersModel, devices: DevicesModel, meetings: MeetingModel) {
        self.session = session
        self.transfers = transfers
        self.devices = devices
        self.meetings = meetings
    }

    /// Empty while the user sees the app, because the app shows the same.
    public var current: [Alert] {
        if isAppVisible { return [] }
        if let frozen { return frozen }
        var alerts = transfers.offers.map {
            Alert(
                id: "offer:\($0.id)", title: $0.isClipboard ? "Incoming clipboard" : "Incoming file",
                text: $0.isClipboard ? "\($0.sender) wants to send clipboard content." : "\($0.sender) wants to send \($0.title)."
            )
        }
        // The text itself can be private, and a notification can be on the lock screen.
        for text in session.textOffers { alerts.append(Alert(id: "text:\(text.id)", title: "Incoming text", text: "\(text.senderName) wants to send text.")) }
        for request in meetings.requests { alerts.append(Alert(id: Self.devicesPage + request.id, title: "Join request", text: "A new device wants to join your group.")) }
        for device in devices.newcomers { alerts.append(Alert(id: Self.devicesPage + device.id, title: "New device", text: [device.title, device.detail].compactMap(\.self).joined(separator: " "))) }
        for purpose in [Meeting.Purpose.join, .transfer] {
            // The number itself does not belong on the lock screen.
            guard let meeting = meetings.current(purpose), meeting.task != .wait else { continue }
            alerts.append(Alert(id: (purpose == .join ? Self.devicesPage : "") + "meeting", title: "Connecting a device", text: "Open SendCopy to continue."))
        }
        if let news { alerts.append(Alert(id: "news", title: "SendCopy", text: news)) }
        return alerts
    }

    func tell(_ text: String) { news = text }

    static func isAboutDevices(_ id: String) -> Bool { id.hasPrefix(devicesPage) }

    /// The offers stay visible although the connection ends, and the user reads what is not finished.
    /// Returns what the user has to start again.
    func freeze() -> String? {
        guard !isAppVisible, frozen == nil else { return nil }
        var lost: String?
        if let meeting = session.meetings.current {
            lost = meeting.purpose == .join && meeting.role == .guest ? "Your request to join ended, because iOS paused SendCopy. Ask again, and keep SendCopy open."
                : "The connection to the other device ended, because iOS paused SendCopy. Start again, and keep SendCopy open."
        } else if session.meetings.share != nil { lost = "The one-time code ended. Keep SendCopy open until the other device has used it." }
        if let lost { news = lost } else if session.need.work.contains(.transfer) { news = "The transfer is paused. Open SendCopy to continue." }
        frozen = current
        return lost
    }
}
