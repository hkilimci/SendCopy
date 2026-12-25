#if os(iOS)
import BackgroundTasks
import Presentation
import UIKit

/// The time that iOS gives the hidden app: about 30 seconds, and from iOS 26 on as long as a
/// transfer needs that started while the app was visible.
@MainActor
final class BackgroundTime {
    /// iOS stops the app a moment after this.
    private static let reserve: TimeInterval = 6

    /// iOS wants the time back now.
    var onEnd: (() async -> Void)?
    private var short = UIBackgroundTaskIdentifier.invalid
    private var long: Any?
    private static let longName = "\(Bundle.main.bundleIdentifier ?? "").transfer"
    /// iOS allows one registration in a process. The task belongs to the one that asked last.
    private static var isRegistered = false
    private static weak var asking: BackgroundTime?

    /// Asks for the short time. Call it when the app is hidden.
    func begin() {
        guard short == .invalid else { return }
        short = UIApplication.shared.beginBackgroundTask(withName: "Finish transfers") { [weak self] in
            Task { @MainActor in
                // The long time goes on without this one. Without it, `isEnding` normally comes first.
                if let self, self.long == nil { await self.onEnd?() }
                self?.end()
            }
        }
    }

    /// True when the hidden app must save its work now.
    var isEnding: Bool { long == nil && UIApplication.shared.backgroundTimeRemaining < Self.reserve }

    func end() {
        guard short != .invalid else { return }
        UIApplication.shared.endBackgroundTask(short)
        short = .invalid
    }

    /// Asks for the long time, and tells iOS how far the transfers are. iOS shows this to the user,
    /// and it takes the time back when nothing moves. Without it the short time remains.
    /// - Parameter progress: nil when no transfer moves.
    func follow(_ progress: LongProgress?) {
        #if compiler(>=6.2)
        guard #available(iOS 26, *) else { return }
        guard let progress else {
            (long as? BGContinuedProcessingTask)?.setTaskCompleted(success: true)
            long = nil
            return
        }
        if let task = long as? BGContinuedProcessingTask {
            if task.title != progress.title || task.subtitle != progress.text { task.updateTitle(progress.title, subtitle: progress.text) }
            task.progress.totalUnitCount = progress.total
            task.progress.completedUnitCount = progress.completed
        } else { request(progress.title, progress.text) }
        #endif
    }

    #if compiler(>=6.2)
    private var lastRequest = Date.distantPast

    @available(iOS 26, *)
    private func request(_ title: String, _ text: String) {
        // iOS accepts this only from a visible app, and its answer takes a moment.
        guard UIApplication.shared.applicationState == .active, lastRequest.timeIntervalSinceNow < -5 else { return }
        lastRequest = Date()
        Self.asking = self
        if !Self.isRegistered {
            Self.isRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.longName, using: .main) { task in
                MainActor.assumeIsolated {
                    guard let self = Self.asking, let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
                    self.long = task
                    // iOS calls this on a thread of its own, so it must not belong to the main actor.
                    nonisolated(unsafe) let granted = task
                    task.expirationHandler = { @Sendable [weak self] in
                        Task { @MainActor in
                            guard let self else { return }
                            self.long = nil
                            await self.onEnd?()
                            granted.setTaskCompleted(success: false)
                        }
                    }
                }
            }
        }
        guard Self.isRegistered else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: Self.longName, title: title, subtitle: text)
        // Later is of no use, because the transfer already runs.
        request.strategy = .fail
        try? BGTaskScheduler.shared.submit(request)
    }
    #endif
}
#endif
