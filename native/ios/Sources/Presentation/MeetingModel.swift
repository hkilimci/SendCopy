import Domain
import Foundation
import Observation
import Session

/// What the user has to do so that this phone and another device know each other.
public struct MeetingUi: Equatable, Sendable {
    public enum Task: Equatable, Sendable {
        case wait
        /// The number for the other device, for example "123 456".
        case read(String)
        /// Type the number of the other device.
        case type
        case confirm
    }

    public let title: String
    public let detail: String?
    public let task: Task
    public let canCancel: Bool

    init(_ meeting: Meeting) {
        let isGuest = meeting.role == .guest
        (title, detail, task) = switch meeting.stage {
        case .waiting where isGuest && meeting.purpose == .join:
            ("Waiting for the other device…", "Open the request in SendCopy on a device of the group. Keep SendCopy open here until then.", .wait)
        case .waiting: ("Connecting to the other device…", nil, .wait)
        case .showNumber(let number): ("Type this number on the other device", "It shows that nobody is in between.", .read(SixDigits.spaced(number)))
        case .enterNumber(let name): ("Type the number that \(name) shows", "It is on the screen of the other device.", .type)
        case .confirm: ("Did the other device accept the number?", "Say yes only if you see it there.", .confirm)
        case .finishing(afterNumber: true): ("The number is right. Confirm it on the other device now.", nil, .wait)
        case .finishing: ("Connecting the devices…", nil, .wait)
        }
        canCancel = if case .finishing = meeting.stage { !isGuest } else { true }
    }
}

/// Our own one-time code.
public struct ShareUi: Equatable, Sendable {
    public let code: String
    /// The text of the QR code.
    public let qr: String
    public let title: String
    public let countdown: String
}

/// Joining a group, adding a device to it, and one-time codes.
@MainActor
@Observable
public final class MeetingModel {
    /// The boxes for the words of a group.
    public private(set) var words = PairingWords()
    /// The digits of a one-time code.
    public var codeInput = ""
    /// The number that the other device shows.
    public var numberInput = ""
    /// The camera looks for the QR code of another device.
    public var isScanning = false

    @ObservationIgnored private let meetings: Meetings
    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let activity: Activity
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let ticker: Ticker

    init(session: RelaySession, activity: Activity, clock: any Clock, ticker: Ticker) {
        self.session = session
        self.activity = activity
        self.clock = clock
        self.ticker = ticker
        meetings = session.meetings
        // The next meeting has another number.
        meetings.onNumberOver = { [weak self] in self?.numberInput = "" }
        meetings.onJoined = { [weak self] in self?.words = PairingWords() }
    }

    /// The meeting that runs now, if it is for this purpose.
    public func current(_ purpose: Meeting.Purpose) -> MeetingUi? { meetings.current.flatMap { $0.purpose == purpose ? MeetingUi($0) : nil } }

    /// Only one meeting can run at a time.
    public var canStart: Bool { session.state == .online && meetings.current == nil && activity.current == nil }
    public var canJoin: Bool { words.isComplete && canStart }
    public var canReceive: Bool { SixDigits.normalize(codeInput).count == SixDigits.count && canStart }

    /// Returns the box for the next word, or nil while the user still types this one.
    public func typeWord(_ text: String, in box: Int) -> Int? { words.type(text, in: box) }

    /// The words stay until this device is in the group, so that the user can ask again.
    public func join() {
        guard canJoin else { return }
        let code = words.code
        activity.run("Asking the group…") { [meetings] in try await meetings.enter(code) }
    }

    public func receive() {
        guard canReceive else { return }
        let code = SixDigits.normalize(codeInput)
        activity.run("Checking the code…") { [self] in
            try await meetings.enter(code)
            codeInput = ""
        }
    }

    /// The core knows whether the QR code is for a group or for a file.
    public func scanned(_ text: String) {
        // The camera can still find one in the moment in which the user closes it.
        guard isScanning else { return }
        isScanning = false
        guard text.hasPrefix(Meetings.qrPrefix) else { return activity.note("This is not a QR code of SendCopy.") }
        activity.run("Checking the code…") { [meetings] in try await meetings.enter(text) }
    }

    // MARK: The number

    public var canContinue: Bool { SixDigits.normalize(numberInput).count == SixDigits.count && activity.current == nil }

    public func enterNumber() {
        guard canContinue else { return }
        let number = SixDigits.normalize(numberInput)
        activity.run("Checking the number…") { [self] in
            try await meetings.enterNumber(number)
        }
    }

    public func confirmNumber() { activity.run("Connecting…") { [meetings] in try await meetings.confirmNumber() } }

    public func cancel() {
        activity.attempt { [meetings] in try await meetings.cancel() }
    }

    // MARK: Devices that want to join

    /// They wait while this phone meets another device.
    public var requests: [JoinRequest] { meetings.current == nil ? meetings.requests : [] }

    public func open(_ id: String) { answer(id) { [meetings] in try await meetings.open($0) } }
    public func decline(_ id: String) { answer(id, done: "Request declined.") { [meetings] in try await meetings.decline($0) } }

    private func answer(_ id: String, done: String? = nil, _ action: @escaping @MainActor (JoinRequest) async throws -> Void) {
        // Another member can answer in the moment of the tap.
        guard let request = requests.first(where: { $0.id == id }) else { return activity.note("This request is no longer waiting.") }
        activity.attempt(done: done) { try await action(request) }
    }

    /// The user looks at the code of the group. It is shown only on request, because everybody who scans it joins.
    public var isShowingGroup: Bool { meetings.isShowingGroup }
    /// Nil until the core has made one.
    public var groupCode: GroupCode? { meetings.groupCode }

    public func showGroup() { do { try meetings.showGroup() } catch { activity.note(error.localizedDescription) } }
    public func hideGroup() { meetings.hideGroup() }

    // MARK: Our one-time code

    /// Nil when there is none, and when another device has used it.
    public var share: ShareUi? {
        guard let share = meetings.share, share.used == nil else { return nil }
        _ = ticker.second
        let left = max(0, Int(share.expires.timeIntervalSince(clock.now).rounded(.up)))
        return ShareUi(code: SixDigits.spaced(share.code), qr: share.qr, title: share.title, countdown: "Expires in \(left) s")
    }

    public func cancelShare() { meetings.cancelShare() }
}
