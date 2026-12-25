#if os(iOS)
import Foundation
import Observation
import Presentation
import UIKit
import UserNotifications

/// Tells the user what happens while the app is hidden. A tap opens the app.
@MainActor
@Observable
public final class PhoneNotifications: NSObject {
    /// True until iOS says otherwise, so that no hint flashes at the start.
    public private(set) var isDenied = false
    /// Gets the id of the alert.
    @ObservationIgnored var onOpen: ((String) -> Void)?
    @ObservationIgnored private let center = UNUserNotificationCenter.current()
    @ObservationIgnored private var shown: [Alert] = []

    @ObservationIgnored private let asks: Bool

    init(asks: Bool) {
        self.asks = asks
        super.init()
        center.delegate = self
    }

    /// iOS shows its question only once. After that this changes nothing.
    public func ask() {
        guard asks else { return }
        Task {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            await refresh()
        }
    }

    func refresh() async { isDenied = await center.notificationSettings().authorizationStatus == .denied }

    /// Shows exactly these alerts. One that changed is replaced without another sound.
    func show(_ alerts: [Alert]) {
        guard alerts != shown else { return }
        let old = Dictionary(uniqueKeysWithValues: shown.map { ($0.id, $0) })
        shown = alerts
        center.removeDeliveredNotifications(withIdentifiers: Set(old.keys).subtracting(alerts.map(\.id)).sorted())
        for alert in alerts where old[alert.id] != alert {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.text
            if old[alert.id] == nil { content.sound = .default }
            center.add(UNNotificationRequest(identifier: alert.id, content: content, trigger: nil))
        }
    }

    /// Also removes the one of the share extension, and those of an earlier run.
    func clear() {
        shown = []
        center.removeAllDeliveredNotifications()
    }
}

extension PhoneNotifications: UNUserNotificationCenterDelegate {
    /// Not the async variant: that one ends on another thread, and iOS stops the app when the handler is not called on the main thread.
    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        nonisolated(unsafe) let done = completionHandler
        let id = response.notification.request.identifier
        DispatchQueue.main.async {
            self.onOpen?(id)
            done()
        }
    }
}
#endif
