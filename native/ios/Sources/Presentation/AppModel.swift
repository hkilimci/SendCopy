import Domain
import Foundation
import Observation
import Session

public enum Section: String, Sendable, CaseIterable { case history, devices, transfers }

/// Everything that the screens and notifications show, and every action of the user. Like the
/// session, there is one for the process. Actions return at once, and their result appears in the
/// state or in `activity`.
@MainActor
@Observable
public final class AppModel {
    @ObservationIgnored public let activity = Activity()
    @ObservationIgnored public let history: HistoryModel
    @ObservationIgnored public let devices: DevicesModel
    @ObservationIgnored public let meetings: MeetingModel
    @ObservationIgnored public let known: KnownModel
    @ObservationIgnored public let transfers: TransfersModel
    @ObservationIgnored public let send: SendModel
    @ObservationIgnored public let settings: SettingsModel
    @ObservationIgnored public let alerts: Alerts

    public var section = Section.history
    public var isSettingsOpen = false
    /// The first start asks only for the relay.
    public private(set) var isNew: Bool

    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let ticker: Ticker
    /// What ended when iOS paused the app. The user reads it at the return.
    @ObservationIgnored private var lost: String?

    public init(session: RelaySession, clipboard: any Clipboard, clock: any Clock = SystemClock()) {
        self.session = session
        ticker = Ticker(clock)
        history = HistoryModel(session: session, clipboard: clipboard, activity: activity, clock: clock, ticker: ticker)
        devices = DevicesModel(session: session, activity: activity)
        meetings = MeetingModel(session: session, activity: activity, clock: clock, ticker: ticker)
        known = KnownModel(session: session, activity: activity)
        transfers = TransfersModel(session: session, activity: activity, clock: clock, ticker: ticker)
        send = SendModel(session: session, activity: activity)
        settings = SettingsModel(session: session, activity: activity)
        alerts = Alerts(session: session, transfers: transfers, devices: devices, meetings: meetings)
        isNew = session.relay == nil && session.settings.server.isEmpty
        session.onNotice { [weak self] in
            guard let self else { return }
            if alerts.isAppVisible { activity.note($0) } else { alerts.tell($0) }
        }
        session.onCopy { [weak history] in history?.copyReceived($0) }
        devices.onConnected = { [weak self] in self?.welcomed() }
        // The user has to do something there, also when the other device has begun.
        session.meetings.onStart = { [weak self] in self?.section = $0.purpose == .join ? .devices : .transfers }
        let unreadable = session.history.unreadableCount
        if unreadable > 0 { activity.note("\(Texts.count(unreadable, "history item")) could not be read. Clear the history to delete what cannot be read.") }
    }

    public func skipWelcome() { isNew = false }

    /// The first connection works.
    private func welcomed() {
        guard isNew else { return }
        isNew = false
        // The next step is the group.
        section = .devices
    }

    /// The app calls this when it becomes visible and when it is hidden.
    public func setVisible(_ isVisible: Bool) {
        alerts.isAppVisible = isVisible
        if !isVisible { history.wasHidden() }
        session.setAppVisible(isVisible)
        ticker.tick()
        if isVisible, let lost {
            self.lost = nil
            activity.note(lost)
        }
    }

    /// The app calls this when the user can use it. iOS gives the clipboard only to that app.
    public func becameActive() { history.becameActive() }

    /// The user tapped a notification.
    public func open(alert id: String) { section = Alerts.isAboutDevices(id) ? .devices : .transfers }

    /// True while iOS should let the hidden app run.
    public var needsBackgroundTime: Bool { session.need.isConnectionNeeded || session.state != .disconnected || session.isClosing }

    /// True while the lock of the phone would end what the user waits for.
    public var needsScreen: Bool { session.meetings.needsScreen }

    /// iOS will stop the hidden app soon. The user reads what that means.
    public func pause() async {
        lost = alerts.freeze() ?? lost
        await session.pause()
    }

    /// The app calls this twice a second while it runs.
    public func tick() {
        session.tick()
        ticker.tick()
        // The first attempt can fail, and a later one works without the user.
        if session.state == .online { welcomed() }
    }

    public func close() async { await session.close() }
}
