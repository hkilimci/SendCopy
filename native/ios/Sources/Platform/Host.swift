#if os(iOS)
import Domain
import Foundation
import Handover
import Observation
import Presentation
import Session
import Sharing
import UIKit

/// Reading the saved data takes a moment, and it can fail.
public enum Startup {
    case running
    case ready(AppModel)
    /// For example a damaged key. The saved data stays as it is.
    case failed(String)
}

/// Holds the one `AppModel` of the process, and connects it to iOS. The app creates it at its start.
@MainActor
@Observable
public final class Host {
    private static let tickPause = Duration.milliseconds(500)

    public private(set) var startup = Startup.running
    @ObservationIgnored public let files: PhoneStorage
    @ObservationIgnored public let intake = Intake()
    @ObservationIgnored public let notifications: PhoneNotifications
    @ObservationIgnored public let askForCamera: () async -> CameraState

    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let core: (any Core)?
    @ObservationIgnored private let inbox: Inbox?
    @ObservationIgnored private let time = BackgroundTime()
    @ObservationIgnored private var progress = LongProgress()
    /// Names of the shares that the user has already seen in this run. Their folders stay until they are sent.
    @ObservationIgnored private var offered: Set<String> = []
    @ObservationIgnored private var ticks: Task<Void, Never>?
    @ObservationIgnored private var shortcuts = 0
    @ObservationIgnored private var waitingForStartup: [UUID] = []
    @ObservationIgnored private var session: RelaySession?
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// Tests give their own places and their own core.
    public init(
        folder: URL = .applicationSupportDirectory.appending(path: "SendCopy"), secrets: any SecretStore = KeychainSecrets(), files: PhoneStorage = PhoneStorage(),
        core: (any Core)? = nil, inbox: Inbox? = try? SharedItems.inbox(), asksForNotifications: Bool = true,
        askForCamera: @escaping () async -> CameraState = CameraState.ask
    ) {
        notifications = PhoneNotifications(asks: asksForNotifications)
        self.askForCamera = askForCamera
        self.folder = folder
        self.secrets = secrets
        self.files = files
        self.core = core
        self.inbox = inbox
        time.onEnd = { [weak self] in await self?.pause() }
        notifications.onOpen = { [weak self] in self?.model?.open(alert: $0) }
        observe(UIApplication.willEnterForegroundNotification) { $0.setVisible(true) }
        observe(UIApplication.didEnterBackgroundNotification) { $0.setVisible(false) }
        observe(UIApplication.didBecomeActiveNotification) { $0.becameActive() }
        start()
    }

    /// Reads the saved data. The app offers this again after a failure.
    public func start() {
        if case .ready = startup { return }
        startup = .running
        Task {
            do {
                let session = try await RelaySession.open(folder: folder, deviceName: UIDevice.current.name, secrets: secrets, files: files, core: core)
                // The key of this data cannot leave the phone, so a backup of it is useless.
                var data = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? data.setResourceValues(values)
                self.session = session
                startup = .ready(AppModel(session: session, clipboard: PhoneClipboard(files: files, intake: intake)))
                setVisible(UIApplication.shared.applicationState != .background)
                becameActive()
            } catch { startup = .failed(error.localizedDescription) }
        }
    }

    /// Tests fill it.
    public var history: HistoryLibrary? { session?.history }

    public var model: AppModel? { if case .ready(let model) = startup { model } else { nil } }

    /// A shortcut can launch the app without opening a scene, or wake a paused session.
    public func sendVerificationCode(in message: String) async throws {
        // Hand concurrent launches to the session in arrival order, even when startup finishes
        // between two callers' checks. The session then orders delivery per computer.
        let id = UUID()
        waitingForStartup.append(id)
        let deadline = ContinuousClock.now + .seconds(5)
        do {
            defer { waitingForStartup.removeAll { $0 == id } }
            while session == nil || waitingForStartup.first != id {
                if case .failed = startup { break }
                guard ContinuousClock.now < deadline else { throw SessionError("SendCopy took too long to start.") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        guard let session, let model else { throw SessionError("Open SendCopy to finish setup and try again.") }
        shortcuts += 1
        defer { shortcuts -= 1 }
        if !isVisible { time.begin() }
        if ticks == nil { ticks = Task { await run(model) } }
        try await session.sendVerificationCode(in: message)
    }

    private func observe(_ name: Notification.Name, _ action: @escaping @MainActor (Host) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        })
    }

    private func setVisible(_ isVisible: Bool) {
        self.isVisible = isVisible
        guard let model else { return }
        if isVisible { notifications.clear() } else { time.begin() }
        model.setVisible(isVisible)
        if isVisible { time.end() }
        if ticks == nil { ticks = Task { await run(model) } }
    }

    private func becameActive() {
        // The app can also start in the background, and iOS then gives it no clipboard.
        guard let model, UIApplication.shared.applicationState == .active else { return }
        model.becameActive()
        Task { await notifications.refresh() }
        // Something else already waits for an answer. The next one stays in the inbox until then.
        guard model.send.state == nil, let content = inbox?.next(skipping: offered) else { return }
        if let folder = content.folder { offered.insert(folder.lastPathComponent) }
        model.send.begin(content)
    }

    /// Runs while the user sees the app, and while iOS gives it time and it has something to do.
    private func run(_ model: AppModel) async {
        // The check comes last, so that the end of the work still reaches iOS and the user.
        while true {
            model.tick()
            let isMoving = progress.follow(model.transfers.rows, shares: model.transfers.shares, now: Date())
            time.follow(isMoving ? progress : nil)
            // The lock hides the app, and then iOS may stop a long transfer or a meeting with another device.
            UIApplication.shared.isIdleTimerDisabled = isVisible && (isMoving || model.needsScreen)
            notifications.show(model.alerts.current)
            if !isVisible, time.isEnding { await pause() }
            guard isVisible || model.needsBackgroundTime || shortcuts > 0 else { break }
            try? await Task.sleep(for: Self.tickPause)
        }
        ticks = nil
        // The user can return in this moment.
        if isVisible { setVisible(true) } else { time.end() }
    }

    private func pause() async {
        guard !isVisible, let model else { return }
        await model.pause()
        notifications.show(model.alerts.current)
    }
}
#endif
