import Foundation

/// A reason to stay connected while the user does not see the app.
public enum BackgroundWork: Sendable {
    /// A transfer runs, continues by itself, or its files are being prepared.
    case transfer
    /// An offer waits for the user's answer.
    case offer
    /// Another device can enter our code, or the file of an entered code is on its way.
    case oneTimeCode
    /// A member of a group has to accept this phone, and it joins only while it is connected.
    case joining
}

/// Decides whether the phone needs a connection now. iOS gives a hidden app only a short time, so
/// the app uses it for open work and not for waiting. Nothing can keep the phone reachable after that.
public struct ConnectionNeed: Equatable, Sendable {
    public let isAppVisible: Bool
    /// False when iOS will stop the app soon.
    public let hasBackgroundTime: Bool
    public let work: Set<BackgroundWork>

    public init(isAppVisible: Bool, hasBackgroundTime: Bool, work: Set<BackgroundWork> = []) {
        self.isAppVisible = isAppVisible
        self.hasBackgroundTime = hasBackgroundTime
        self.work = work
    }

    /// - Parameters:
    ///   - jobs: the transfers of the current relay. Others cannot continue on this connection.
    ///   - share: our own one-time code, if there is one.
    ///   - isJoining: this phone asked to join a group.
    public init(
        now: Date, isAppVisible: Bool, hasBackgroundTime: Bool = true, isPreparing: Bool = false, jobs: [TransferJob] = [], offers: [IncomingOffer] = [],
        hasTextOffer: Bool = false, share: OneTimeShare? = nil, consent: ReceiveConsent = ReceiveConsent(), isJoining: Bool = false
    ) {
        var work: Set<BackgroundWork> = []
        // A stopped transfer waits for the user and not for the network.
        if isPreparing || jobs.contains(where: { $0.problem == nil }) { work.insert(.transfer) }
        if !offers.isEmpty || hasTextOffer { work.insert(.offer) }
        if share != nil || consent.awaitsCodeTransfer(now: now) { work.insert(.oneTimeCode) }
        if isJoining { work.insert(.joining) }
        self.init(isAppVisible: isAppVisible, hasBackgroundTime: hasBackgroundTime, work: work)
    }

    public var isConnectionNeeded: Bool { isAppVisible || (hasBackgroundTime && !work.isEmpty) }
}
