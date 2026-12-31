import Foundation
import Testing
@testable import Domain

struct TransferTests {
    private static let start = Date(timeIntervalSince1970: 0)
    private static func job(_ id: String, _ direction: TransferDirection, _ peer: String) -> TransferJob {
        TransferJob(id: id, server: "s", direction: direction, path: "folder/a.txt", name: "a.txt", peerId: peer, peerName: "Peer", started: start)
    }

    private let send = job("1", .send, "x")
    private let receive = job("2", .receive, "x")

    private func outcome(_ job: TransferJob, _ code: String, _ reason: String? = nil) -> TransferOutcome { job.after(CoreError(code: code, message: "why", reason: reason)) }
    private func held(_ outcome: TransferOutcome) throws -> TransferJob {
        guard case .hold(let job) = outcome else { throw Unexpected(outcome: outcome) }
        return job
    }
    private struct Unexpected: Error { let outcome: TransferOutcome }

    @Test func oneFilePerReceiverButOtherDevicesAtOnce() {
        let jobs = [send, Self.job("3", .send, "x"), Self.job("4", .send, "y"), receive, Self.job("5", .receive, "x")]
        func ids(_ jobs: [TransferJob], _ running: String...) -> [String] { jobs.startable(running: Set(running), server: "s").map(\.id) }
        #expect(ids(jobs) == ["1", "4", "2", "5"])
        #expect(ids(jobs, "1", "2") == ["4", "5"])
        #expect(ids([send.stopped("why")] + jobs.dropFirst()) == ["3", "4", "2", "5"])
        #expect(jobs.startable(running: [], server: "other").isEmpty)
    }

    @Test(arguments: ["transport", "disconnected", "timeout", "busy", "retry_later"])
    func connectionTroubleContinuesWithoutTheUser(code: String) { #expect(outcome(send, code, "rate_limited") == .wait) }

    @Test func uncertainDeliveryKeepsTheId() throws { #expect(try held(outcome(send, "delivery_unknown")).id == send.id) }

    @Test(arguments: ["declined", "peer_cancelled", "not_accepted", "expired", "unavailable", "removed"])
    func closedTransferNeedsANewIdToSendAgain(reason: String) throws {
        let next = try held(outcome(send, "rejected", reason))
        #expect(next.id != send.id && next.problem == "why" && next.path == send.path)
        #expect(outcome(receive, "rejected", reason) == .drop("a.txt: why", TransferEnd(.failed, "why")))
    }

    @Test func fileThatIsNotTheOfferedOneNeedsANewIdToSendAgain() throws {
        for (code, reason) in [("integrity", nil), ("rejected", "conflict")] as [(String, String?)] {
            let next = try held(outcome(send, code, reason))
            #expect(next.id != send.id && next.problem == "why")
            #expect(try held(outcome(receive, code, reason)) == receive.stopped("why"))
        }
    }

    private func share(isClipboard: Bool = false) -> OneTimeShare {
        OneTimeShare(code: "123456", qr: "SENDCOPY1:x", expires: Self.start, title: "title", server: "s", path: "p", name: "a.txt", isClipboard: isClipboard)
    }

    @Test func usedCodeCannotSendAgain() throws {
        let shared = share().transfer(to: "x", name: "Mac", now: Self.start)
        func failed(_ problem: String) -> TransferOutcome { .drop("a.txt: \(problem)", TransferEnd(.failed, problem)) }
        for reason in ["declined", "removed", "not_accepted"] { #expect(outcome(shared, "rejected", reason) == failed("why Create a new code to send it again.")) }
        #expect(outcome(shared, "integrity") == failed("why Create a new code to send it again."))
        // The app was closed before the other device heard of the file.
        for reason in ["claim_unavailable", "not_authorized", "unknown_device"] {
            #expect(outcome(shared, "rejected", reason) == failed("The code has ended. Create a new code to send it again."))
        }
        #expect(outcome(shared, "disconnected") == .wait)
        // The ID still works, so nothing new is needed.
        #expect(try held(outcome(shared, "rejected", "relay_full")).id == shared.id && held(outcome(shared, "delivery_unknown")).id == shared.id)
    }

    @Test func savedContentIsNeverReportedAsFailed() throws {
        var saved = receive
        saved.isSaved = true
        #expect(outcome(saved, "rejected", "expired") == .drop("a.txt saved. Peer may not know that it arrived.", TransferEnd(.done, "Peer may not know that it arrived.")))
        #expect(outcome(saved, "integrity") == outcome(saved, "rejected", "expired") && outcome(saved, "timeout") == .wait)
        #expect(try held(outcome(saved, "delivery_unknown")).isSaved)
    }

    @Test func cancelledTransferLeavesTheList() { #expect(outcome(send, "rejected", "cancelled") == .drop("a.txt: transfer cancelled.", TransferEnd(.cancelled))) }

    @Test func removedTransferTellsHowItEnded() throws {
        #expect(send.discarded == TransferEnd(.cancelled) && send.stopped("why").retried(now: Self.start).discarded == TransferEnd(.cancelled))
        #expect(send.stopped("why").discarded == TransferEnd(.failed, "why"))
        // The list of recent transfers has no Retry.
        #expect(try held(outcome(send, "delivery_unknown")).discarded == TransferEnd(.failed, "No answer from Peer."))
        var saved = receive.stopped("why")
        saved.isSaved = true
        #expect(saved.discarded == TransferEnd(.done, "Peer may not know that it arrived."))
    }

    @Test func recentTransfersKeepTheNewestFifty() {
        var list: [RecentTransfer] = []
        for id in 1...51 { list = list.adding(RecentTransfer(Self.job("\(id)", .send, "x"), TransferEnd(.done), now: Self.start)) }
        #expect(list.map(\.id) == (2...51).reversed().map(String.init))
        // The same transfer never appears twice.
        list = list.adding(RecentTransfer(Self.job("7", .send, "x"), TransferEnd(.failed, "why"), now: Self.start))
        #expect(list.count == 50 && list[0].id == "7" && list[0].note == "why" && list.count { $0.id == "7" } == 1)
    }

    @Test(arguments: ["io", "invalid_input", "anything new"])
    func otherErrorsWaitForTheUser(code: String) throws {
        #expect(try held(outcome(send, code)) == send.stopped("why"))
        #expect(try held(outcome(receive, "rejected", "destination_exists")) == receive.stopped("why"))
    }

    @Test func offerBecomesATransferWithTheSameId() {
        let offer = IncomingOffer(id: "id", fileName: "name", fileSize: 1, senderId: "x", senderName: "Mac", isClipboard: true)
        let job = TransferJob(receiving: offer, server: "s", path: "p", now: Self.start)
        #expect([job.id, job.peerId, job.peerName, job.name, job.title] == ["id", "x", "Mac", "name", "Clipboard"])
        #expect(job.direction == .receive && job.isClipboard && !job.isOneTime)
    }

    @Test func onlyARecentTransferContinuesAfterAnInterruption() {
        #expect(send.restored(now: Self.start + 3599) == send)
        let old = send.restored(now: Self.start + 3600)
        #expect(old.problem == "Interrupted while SendCopy was closed.")
        let again = old.retried(now: Self.start + 9000)
        #expect(again.problem == nil && again.restored(now: Self.start + 9001) == again)
        #expect(send.stopped("why").restored(now: .distantFuture).problem == "why")
    }

    @Test func usedCodeBecomesATransfer() {
        let job = share(isClipboard: true).transfer(to: "x", name: "Mac", now: Self.start)
        #expect(job.isOneTime && job.peerId == "x" && job.path == "p" && job.title == "Clipboard" && UUID(uuidString: job.id) != nil)
        #expect(share().transfer(to: "x", name: "Mac", now: Self.start).title == "a.txt")
    }
}

struct ReceiveConsentTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func after(_ minutes: Double, _ seconds: Double = 0) -> Date { now + minutes * 60 + seconds }
    private func offer(_ id: String, _ sender: String = "x", isClipboard: Bool = false, needsApproval: Bool = true) -> IncomingOffer {
        IncomingOffer(id: id, fileName: "a.txt", fileSize: 1, senderId: sender, senderName: "Peer", isClipboard: isClipboard, needsApproval: needsApproval)
    }

    @Test func coreDecidesWhichOffersNeedAnAnswer() {
        var consent = ReceiveConsent()
        let file = consent.covers(offer("1", needsApproval: false), now: now), clipboard = consent.covers(offer("2", isClipboard: true, needsApproval: false), now: now)
        let asked = consent.covers(offer("3"), now: now)
        #expect(file && clipboard && !asked)
    }

    @Test func acceptAllLastsUntilAPause() {
        var consent = ReceiveConsent()
        consent.receiveAll(offer("1"))
        // A large file can take longer than the pause.
        let second = consent.covers(offer("2"), now: after(60))
        #expect(second)
        consent.ended("1", now: after(60))
        consent.ended("2", now: after(120))
        let other = consent.covers(offer("3", "y"), now: after(120)), clipboard = consent.covers(offer("3", isClipboard: true), now: after(120))
        #expect(!other && !clipboard)
        let third = consent.covers(offer("3"), now: after(121, 59))
        #expect(third)
        consent.ended("3", now: after(180))
        let fourth = consent.covers(offer("4"), now: after(182))
        #expect(!fourth)
    }

    @Test func singleAcceptDoesNotReviveAnOldPermission() {
        var consent = ReceiveConsent()
        consent.receiveAll(offer("1"))
        consent.ended("1", now: now)
        let second = consent.covers(offer("2"), now: after(60))
        // The user accepts only this file.
        consent.ended("2", now: after(60))
        let third = consent.covers(offer("3"), now: after(60))
        #expect(!second && !third)
    }

    @Test func withdrawEndsThePermission() {
        var consent = ReceiveConsent()
        consent.receiveAll(offer("1"))
        consent.withdraw()
        let second = consent.covers(offer("2"), now: now)
        #expect(!second)
    }
}

struct ConnectionNeedTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var job: TransferJob { TransferJob(sending: "p", name: "a.txt", to: Peer(id: "x", name: "Mac", platform: "macos", isOnline: true), server: "s", now: now) }
    private let offer = IncomingOffer(id: "1", fileName: "a.txt", fileSize: 1, senderId: "x", senderName: "Mac")

    @Test func meetingAndCodeKeepTheConnection() {
        let need = ConnectionNeed(isAppVisible: false, isMeeting: true)
        #expect(need.work == [.meeting] && need.isConnectionNeeded)
        #expect(!ConnectionNeed(isAppVisible: false, hasBackgroundTime: false, isMeeting: true).isConnectionNeeded)
        let share = OneTimeShare(code: "123456", qr: "q", expires: now, title: "Clipboard", server: "s", path: "p", name: "n", isClipboard: true)
        #expect(ConnectionNeed(isAppVisible: false, share: share).work == [.oneTimeCode])
    }

    @Test func phoneIsQuietWhenNobodyNeedsIt() {
        #expect(!ConnectionNeed(isAppVisible: false).isConnectionNeeded)
        #expect(ConnectionNeed(isAppVisible: true).isConnectionNeeded)
    }

    @Test func openWorkUsesTheBackgroundTimeButNotMore() {
        let need = ConnectionNeed(isAppVisible: false, jobs: [job], offers: [offer])
        #expect(need.work == [.transfer, .offer] && need.isConnectionNeeded)
        #expect(ConnectionNeed(isAppVisible: false, hasTextOffer: true).work == [.offer])
        #expect(!ConnectionNeed(isAppVisible: false, hasBackgroundTime: false, jobs: [job]).isConnectionNeeded)
        #expect(ConnectionNeed(isAppVisible: true, hasBackgroundTime: false).isConnectionNeeded)
    }

    @Test func stoppedTransferDoesNotHoldTheConnection() {
        #expect(!ConnectionNeed(isAppVisible: false, jobs: [job.stopped("why")]).isConnectionNeeded)
        #expect(ConnectionNeed(isAppVisible: false, isPreparing: true).work == [.transfer])
    }
}
