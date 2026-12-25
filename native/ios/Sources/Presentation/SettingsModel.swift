import Foundation
import Observation
import Session

/// File traffic of this month, in words.
public struct TrafficText: Equatable, Sendable {
    /// For example `1.2 GB of 5 GB`.
    public let group: String
    /// Used part of the limit, from 0 to 1.
    public let share: Double
    public let help: String
}

@MainActor
@Observable
public final class SettingsModel {
    /// Days. 0 is no time limit.
    public static let keepChoices = [1, 7, 30, 90, 0]
    /// iOS gives the clipboard only to the app that the user sees, and it asks the user before.
    public static let shareHelp = "Text that you copy on this device goes to your group when you open SendCopy. Images and files are not sent. "
        + "iOS asks each time, until you choose Allow for “Paste from Other Apps” in the settings of iOS."
    public static let privacy = "Encrypted on this device. SendCopy reads the clipboard only when you tap Paste, or when copied text goes to your group by itself."

    public var nameInput: String
    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let activity: Activity

    init(session: RelaySession, activity: Activity) {
        self.session = session
        self.activity = activity
        nameInput = session.settings.deviceName
    }

    public var keepDays: Int {
        get { session.settings.keepDays }
        set { activity.attempt { [self] in try await session.changeSettings { $0.keepDays = newValue } } }
    }

    public var appearance: Appearance {
        get { session.settings.appearance }
        set { activity.attempt { [self] in try await session.changeSettings { $0.appearance = newValue } } }
    }

    /// Send copied text to the group by itself.
    public var sharesCopies: Bool {
        get { session.settings.sharesCopies }
        set { activity.attempt { [self] in try await session.changeSettings { $0.sharesCopies = newValue } } }
    }

    /// Put received clipboard content on the clipboard of the phone.
    public var copiesReceived: Bool {
        get { session.settings.copiesReceived }
        set { activity.attempt { [self] in try await session.changeSettings { $0.copiesReceived = newValue } } }
    }

    /// Nil while the relay does not limit the group.
    public var traffic: TrafficText? {
        session.traffic.usage.map { usage in
            TrafficText(
                group: "\(Texts.size(usage.usedBytes)) of \(Texts.size(usage.limitBytes))", share: usage.share,
                help: "Resets on \(Texts.day(usage.resets)). Text, and files between devices on the same network, do not count. "
                    + "When it is used up, files are only sent on the same network."
            )
        }
    }

    public func refreshTraffic() { session.traffic.refresh() }

    /// Saves the name that the user typed. An empty one returns to the old name.
    public func rename() {
        let name = nameInput
        activity.attempt { [self] in
            defer { nameInput = session.settings.deviceName }
            try await session.rename(name)
        }
    }
}
