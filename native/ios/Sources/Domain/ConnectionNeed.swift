import Foundation

/// A reason to stay connected while the user does not see the app.
public enum BackgroundWork: Sendable {
    /// A transfer runs, continues by itself, or its files are being prepared.
    case transfer
    /// An offer waits for the user's answer.
    case offer
    /// Another device can enter our code.
    case oneTimeCode
    /// This phone meets another device. That ends with the connection.
    case meeting
    /// A Shortcuts action is sending a verification code.
    case verificationCode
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
    ///   - isMeeting: this phone meets another device, or waits for one.
    public init(
        isAppVisible: Bool, hasBackgroundTime: Bool = true, isPreparing: Bool = false, jobs: [TransferJob] = [], offers: [IncomingOffer] = [],
        hasTextOffer: Bool = false, share: OneTimeShare? = nil, isMeeting: Bool = false, sendsCode: Bool = false
    ) {
        var work: Set<BackgroundWork> = []
        // A stopped transfer waits for the user and not for the network.
        if isPreparing || jobs.contains(where: { $0.problem == nil }) { work.insert(.transfer) }
        if !offers.isEmpty || hasTextOffer { work.insert(.offer) }
        if share != nil { work.insert(.oneTimeCode) }
        if isMeeting { work.insert(.meeting) }
        if sendsCode { work.insert(.verificationCode) }
        self.init(isAppVisible: isAppVisible, hasBackgroundTime: hasBackgroundTime, work: work)
    }

    public var isConnectionNeeded: Bool { isAppVisible || (hasBackgroundTime && !work.isEmpty) }
}
