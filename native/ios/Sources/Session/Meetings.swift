import Domain
import Foundation
import Observation

/// How this phone meets other devices: one of the two joins the group of the other one, or gets a file with a one-time code.
@MainActor
@Observable
public final class Meetings {
    /// How the text of each QR code of SendCopy begins.
    public static let qrPrefix = "SENDCOPY1:"
    private static let checkPause: TimeInterval = 3
    private static let screenTime: TimeInterval = 5 * 60
    /// The end of a meeting can get lost, and its content must not stay for ever.
    private static let longestUse: TimeInterval = 10 * 60

    /// The meeting that runs now. There is only one at a time, and it ends with the connection.
    public private(set) var current: Meeting? {
        didSet {
            if current != nil, current != oldValue { screenEnd = clock.now + Self.screenTime }
            if let code = current?.code, code == share?.code, share?.used == nil { share?.used = clock.now }
            if oldValue == nil, let current { onStart(current) }
            if case .enterNumber = current?.stage {} else { onNumberOver() }
        }
    }
    /// Devices that typed the words of the group. Any member can answer.
    public private(set) var requests: [JoinRequest] = []
    /// The user looks at the code of the group.
    public private(set) var isShowingGroup = false
    /// The code while the user looks at it. Nil until the core has made one.
    public private(set) var groupCode: GroupCode?
    /// Our content that waits for another device.
    public private(set) var share: OneTimeShare?

    @ObservationIgnored public var onStart: (Meeting) -> Void = { _ in }
    /// The user does not have to type a number any more.
    @ObservationIgnored public var onNumberOver: () -> Void = {}
    /// This phone has come into a group.
    @ObservationIgnored public var onJoined: () -> Void = {}
    /// Gets the ID of a device that this phone has met for a file.
    @ObservationIgnored var onMet: (String) -> Void = { _ in }
    @ObservationIgnored private let core: any Core
    @ObservationIgnored private let transfers: TransferManager
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let background: Background
    /// Changes when the connection ends, so that a late answer is not used.
    @ObservationIgnored private var connection = 0
    @ObservationIgnored private var nextCheck = Date.distantPast
    @ObservationIgnored private var isMissing = false
    @ObservationIgnored private var isRenewing = false
    /// Changes each time the user opens the code of the group.
    @ObservationIgnored private var opening = 0
    @ObservationIgnored private var isCreating = false
    @ObservationIgnored private var isExpiring = false
    @ObservationIgnored private var screenEnd = Date.distantPast

    init(core: any Core, transfers: TransferManager, clock: any Clock, background: Background) {
        self.core = core
        self.transfers = transfers
        self.clock = clock
        self.background = background
    }

    /// Takes what the user typed or scanned: the words or the QR code of a group, or the digits or the QR code for a file.
    /// `current` then tells what the user has to do.
    public func enter(_ code: String) async throws {
        try await command("enter_code", ["code": .string(code)])
        await refreshMeeting()
    }

    /// The user types the number of the other device. A wrong one ends the meeting.
    public func enterNumber(_ number: String) async throws { try await command("enter_number", ["number": .string(number)]) }

    /// The user has seen that the other device accepted the number.
    public func confirmNumber() async throws { try await command("confirm_number") }

    /// The lock of the phone would hide the app, and then everything here ends. But the user may also have gone away.
    public var needsScreen: Bool { (current != nil || isShowingGroup || share != nil) && clock.now < screenEnd }

    public func cancel() async throws {
        try await background.complete { [self] in
            // The event `meeting` tells the end.
            _ = try await core.call(.request("cancel_meeting"), on: .local)
        }
    }

    /// Starts the meeting with a device that waits for a member.
    public func open(_ request: JoinRequest) async throws { try await answer("open_request", request) }
    public func decline(_ request: JoinRequest) async throws { try await answer("decline_request", request) }

    /// Shows the code of the group until `hideGroup`, or until another device has joined.
    public func showGroup() throws {
        // The core shows one code at a time.
        if hasCode { throw SessionError("Cancel the one-time code first.") }
        isShowingGroup = true
        opening += 1
        screenEnd = clock.now + Self.screenTime
        renewGroupCode()
    }

    public func hideGroup() {
        guard isShowingGroup else { return }
        isShowingGroup = false
        groupCode = nil
        hideCode()
    }

    /// Creates a one-time code. It carries one file or one clipboard item.
    public func share(_ items: [Outgoing]) async throws {
        try await background.complete { [self] in
            if hasCode { throw SessionError("Cancel the current one-time code first.") }
            guard items.count == 1 else { throw SessionError("A one-time code can carry one item.") }
            let server = try transfers.requireServer()
            isCreating = true
            defer { isCreating = false }
            hideGroup()
            // A used one whose meeting is over.
            dropShare()
            let current = connection
            let content = try await transfers.outbox.prepare(items)[0]
            do {
                // A large file takes time, and the user can choose another relay meanwhile.
                if current != connection { throw SessionError("The connection was interrupted.") }
                let created = try await core.call(.request("create_one_time_code"))
                // The code ends with the connection.
                if current != connection { throw SessionError("The connection was interrupted.") }
                guard let code = created["code"].text, let qr = created["qr"].text else { throw SessionError("The core gave no code.") }
                share = OneTimeShare(
                    code: code, qr: qr, expires: clock.now + (created["validitySeconds"].number ?? 60), title: content.title, server: server, path: content.path,
                    name: content.name, isClipboard: content.isClipboard
                )
                screenEnd = clock.now + Self.screenTime
            } catch {
                transfers.removeWorkFolder(content.path)
                throw error
            }
        }
    }

    /// Nobody can use the code after this, and nothing is sent.
    public func cancelShare() { if share != nil, current?.code == share?.code { background.launch { [self] in try await cancel() } } else { dropShare() } }

    /// Another device uses our code, or can do it now.
    public var isSharing: Bool { share != nil || current?.purpose == .transfer }

    // MARK: For the session

    /// Reads everything again, because events can get lost.
    func refresh() {
        background.launch { [self] in await refreshMeeting() }
        background.launch { [self] in await refreshRequests() }
        if isShowingGroup { renewGroupCode() }
    }

    func refreshRequests() async {
        let current = connection
        guard let list = try? await core.call(.request("join_requests"), on: .local), current == connection else { return }
        let new = (list.array ?? []).compactMap { $0["meetingId"].text.map(JoinRequest.init) }
        if new != requests { requests = new }
    }

    /// The event `meeting`.
    func handle(_ data: JSON) async throws {
        isMissing = false
        let purpose = data["purpose"].text.flatMap(Meeting.Purpose.init), name = data["deviceName"].text ?? "the other device"
        switch data["stage"].text {
        case "done":
            current = nil
            guard let id = data["deviceId"].text, let role = data["role"].text.flatMap(Meeting.Role.init) else { return }
            if purpose == .transfer { onMet(id) }
            switch (purpose, role) {
            case (.transfer, .host): try await give(data["code"].text, to: id, name)
            case (.transfer, .guest): background.notify("Connected to \(name). The content arrives now.")
            case (_, .host): hideGroup()
            case (_, .guest):
                onJoined()
                background.notify("This device is now in a group with \(name).")
            }
        case "failed":
            if data["reason"].text != "cancelled" { background.notify(data["message"].text ?? "The devices were not connected.") }
            end(data["code"].text)
        default: current = Meeting(parsing: data, after: current)
        }
    }

    /// The open window follows the group: its words change after a removal, and nobody can join a group that stands still.
    func groupChanged(_ group: DeviceGroup?) {
        guard isShowingGroup else { return }
        if group?.isUsable != true { hideGroup() } else if let groupCode, let words = group?.words, groupCode.words != words { renewGroupCode() }
    }

    func tick(isOnline: Bool) {
        let now = clock.now
        if let share, now >= share.used.map({ $0 + Self.longestUse }) ?? share.expires, !isExpiring { background.launch { [self] in await expire(share) } }
        guard isOnline else { return }
        if current != nil, now >= nextCheck { background.launch { [self] in await refreshMeeting() } }
        // A QR code is only good for a short time, and an open window gets a new one.
        if isShowingGroup, current == nil, groupCode.map({ now >= $0.expires }) ?? true { renewGroupCode() }
    }

    /// The connection ended, and with it everything that another device could answer to. An open window of the group gets a new code later.
    func offline() {
        connection += 1
        current = nil
        isMissing = false
        requests = []
        groupCode = nil
        dropShare()
    }

    // MARK: Work

    /// The core shows one code at a time, so a new one would end this one.
    private var hasCode: Bool { isCreating || share.map { $0.used == nil || current != nil } ?? false }

    private func command(_ op: String, _ fields: [String: JSON] = [:]) async throws {
        try await background.complete { [self] in
            _ = try transfers.requireServer()
            try await core.call(.request(op, fields))
        }
    }

    private func answer(_ op: String, _ request: JoinRequest) async throws {
        defer { background.launch { [self] in await refreshRequests() } }
        try await command(op, ["meetingId": .string(request.id)])
    }

    private func refreshMeeting() async {
        nextCheck = clock.now + Self.checkPause
        let before = connection
        guard let answer = try? await core.call(.request("meeting"), on: .local), before == connection else { return }
        if let meeting = Meeting(parsing: answer, after: current) {
            isMissing = false
            if meeting != current { current = meeting }
        } else if current != nil {
            // The event about its end is normally on the way.
            if isMissing { end(nil) }
            isMissing.toggle()
        }
    }

    /// The meeting has led to nothing.
    /// - Parameter code: our one-time code that is over with it. Nil when that is not certain.
    private func end(_ code: String?) {
        // A code works once, also in this case.
        if let code, code == share?.code { dropShare() }
        current = nil
        if isShowingGroup { renewGroupCode() }
    }

    /// The content becomes a normal transfer to the device that this one has met. A late event can be about an earlier code,
    /// and the content of this one is for somebody else.
    private func give(_ code: String?, to receiver: String, _ name: String) async throws {
        guard let share, share.code == code else { return }
        self.share = nil
        do { try await transfers.enqueue([share.transfer(to: receiver, name: name, now: clock.now)]) } catch {
            transfers.removeWorkFolder(share.path)
            throw error
        }
    }

    private func renewGroupCode() {
        guard !isRenewing else { return }
        isRenewing = true
        background.launch { [self] in
            defer { isRenewing = false }
            let (before, asked) = (connection, opening)
            do {
                let shown = try await core.call(.request("show_group_code"), on: .local)
                guard isShowingGroup, before == connection, asked == opening else {
                    // Closed meanwhile. A one-time code takes its place by itself, and a new window gets a code of its own with the next tick.
                    if !hasCode { _ = try? await core.call(.request("hide_code"), on: .local) }
                    return
                }
                guard let qr = shown["qr"].text, let words = shown["code"].text else { throw SessionError("The core gave no code.") }
                groupCode = GroupCode(qr: qr, words: words, expires: clock.now + (shown["validitySeconds"].number ?? 60))
            } catch {
                guard isShowingGroup, before == connection, asked == opening else { return }
                hideGroup()
                throw error
            }
        }
    }

    private func hideCode() {
        // Without a connection the core has forgotten the code already.
        background.launch { [core] in _ = try? await core.call(.request("hide_code"), on: .local) }
    }

    private func expire(_ expired: OneTimeShare) async {
        isExpiring = true
        defer { isExpiring = false }
        // Nobody can use the code after this. Somebody who did it in the last moment still gets the content.
        _ = try? await core.call(.request("hide_code"), on: .local)
        await refreshMeeting()
        guard share == expired else { return }
        dropShare()
        background.notify("The one-time code expired.")
    }

    private func dropShare() {
        guard let share else { return }
        self.share = nil
        transfers.removeWorkFolder(share.path)
        hideCode()
    }
}

extension Meeting {
    /// Nil when there is no meeting, or when it is over.
    /// - Parameter previous: the last known state. The core does not say that the user has typed the number here.
    init?(parsing data: JSON, after previous: Meeting?) {
        guard let purpose = data["purpose"].text.flatMap(Purpose.init), let role = data["role"].text.flatMap(Role.init) else { return nil }
        let stage: Stage
        switch data["stage"].text {
        case "waiting": stage = .waiting
        case "show-number": stage = .showNumber(data["number"].text ?? "")
        case "enter-number": stage = .enterNumber(deviceName: data["deviceName"].text ?? "the other device")
        case "confirm": stage = .confirm
        case "finishing":
            stage = switch previous?.stage {
            case .enterNumber: .finishing(afterNumber: true)
            case .finishing: previous!.stage
            default: .finishing(afterNumber: false)
            }
        default: return nil
        }
        self.init(purpose: purpose, role: role, stage: stage, code: data["code"].text)
    }
}
