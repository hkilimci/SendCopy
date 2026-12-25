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

    @Test(arguments: ["declined", "peer_cancelled", "not_accepted", "expired", "unavailable"])
    func closedTransferNeedsANewIdToSendAgain(reason: String) throws {
        let next = try held(outcome(send, "rejected", reason))
        #expect(next.id != send.id && next.problem == "why" && next.path == send.path)
        #expect(outcome(receive, "rejected", reason) == .drop("a.txt: why", TransferEnd(.failed, "why")))
    }

    @Test func usedCodeCannotSendAgain() {
        let shared = OneTimeShare(code: "123456", expires: Self.start, title: "a.txt", server: "s", path: "p", name: "a.txt").claimed(by: "x", name: "Mac", now: Self.start)
        func failed(_ problem: String) -> TransferOutcome { .drop("a.txt: \(problem)", TransferEnd(.failed, problem)) }
        #expect(outcome(shared, "rejected", "declined") == failed("why Create a new code to send it again."))
        #expect(outcome(shared, "rejected", "claim_unavailable") == failed("The code has ended. Create a new code to send it again."))
        #expect(outcome(shared, "disconnected") == .wait)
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

    @Test(arguments: ["integrity", "io", "anything new"])
    func otherErrorsWaitForTheUser(code: String) throws {
        #expect(try held(outcome(send, code)) == send.stopped("why"))
        #expect(try held(outcome(receive, "rejected", "destination_exists")) == receive.stopped("why"))
    }

    @Test func offerBecomesATransferWithTheSameId() {
        let offer = IncomingOffer(id: "id", fileName: TransferJob.bundleName, fileSize: 1, senderId: "x", senderName: "Mac", route: .known, raw: "{}")
        let job = TransferJob(receiving: offer, server: "s", path: "p", now: Self.start)
        #expect([job.id, job.peerId, job.peerName, job.offer, job.title] == ["id", "x", "Mac", "{}", "Clipboard"])
        #expect(job.direction == .receive && job.route == .known)
    }

    @Test func onlyARecentTransferContinuesAfterAnInterruption() {
        #expect(send.restored(now: Self.start + 3599) == send)
        let old = send.restored(now: Self.start + 3600)
        #expect(old.problem == "Interrupted while SendCopy was closed.")
        let again = old.retried(now: Self.start + 9000)
        #expect(again.problem == nil && again.restored(now: Self.start + 9001) == again)
        #expect(send.stopped("why").restored(now: .distantFuture).problem == "why")
    }

    @Test func claimedCodeBecomesATransfer() {
        #expect(OneTimeShare.normalizeCode(" 123-456 7") == "123456")
        #expect(OneTimeShare.normalizeCode("12a٣") == "12")
        let job = OneTimeShare(code: "123456", expires: Self.start, title: "Clipboard", server: "s", path: "p", name: TransferJob.bundleName).claimed(by: "x", name: "Mac", now: Self.start)
        #expect(job.route == .oneTime && job.oneTimeCode == "123456" && job.peerId == "x" && job.isBundle && UUID(uuidString: job.id) != nil)
    }
}

struct ReceiveConsentTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func after(_ minutes: Double, _ seconds: Double = 0) -> Date { now + minutes * 60 + seconds }
    private func offer(_ id: String, _ sender: String = "x", _ route: TransferRoute = .paired, name: String = "a.txt", needsApproval: Bool = true) -> IncomingOffer {
        IncomingOffer(id: id, fileName: name, fileSize: 1, senderId: sender, senderName: "Peer", route: route, raw: "{}", needsApproval: needsApproval)
    }

    @Test func devicesOfTheGroupNeedNoAnswer() {
        var consent = ReceiveConsent()
        let file = consent.covers(offer("1", needsApproval: false), now: now)
        let clipboard = consent.covers(offer("2", name: TransferJob.bundleName, needsApproval: false), now: now)
        // A code is always needed where the relay asks for one.
        let byCode = consent.covers(offer("3", "x", .oneTime, needsApproval: false), now: now)
        #expect(file && clipboard && !byCode)
    }

    @Test func nothingIsCoveredWithoutAnAnswer() {
        var consent = ReceiveConsent()
        let paired = consent.covers(offer("1"), now: now), byCode = consent.covers(offer("1", "x", .oneTime), now: now)
        #expect(!paired && !byCode)
    }

    @Test func codeCoversOneTransferOfItsSender() {
        var consent = ReceiveConsent()
        consent.codeEntered(senderId: "x", now: now)
        let other = consent.covers(offer("1", "y", .oneTime), now: now), paired = consent.covers(offer("1"), now: now)
        #expect(!other && !paired && consent.awaitsCodeTransfer(now: after(9)))
        let first = consent.covers(offer("1", "x", .oneTime), now: after(9)), second = consent.covers(offer("2", "x", .oneTime), now: after(9))
        #expect(first && !second && !consent.awaitsCodeTransfer(now: after(9)))
        consent.codeEntered(senderId: "x", now: now)
        let late = consent.covers(offer("3", "x", .oneTime), now: after(10))
        #expect(!late)
    }

    @Test func acceptAllLastsUntilAPause() {
        var consent = ReceiveConsent()
        consent.receiveAll(offer("1"))
        // A large file can take longer than the pause.
        let second = consent.covers(offer("2"), now: after(60))
        #expect(second)
        consent.ended("1", now: after(60))
        consent.ended("2", now: after(120))
        let other = consent.covers(offer("3", "y"), now: after(120)), bundle = consent.covers(offer("3", name: TransferJob.bundleName), now: after(120))
        #expect(!other && !bundle)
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

    @Test func withdrawEndsEveryPermission() {
        var consent = ReceiveConsent()
        consent.codeEntered(senderId: "x", now: now)
        consent.receiveAll(offer("1"))
        consent.withdraw()
        let paired = consent.covers(offer("2"), now: now), byCode = consent.covers(offer("2", "x", .oneTime), now: now)
        #expect(!paired && !byCode)
    }
}

struct ConnectionNeedTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var job: TransferJob { TransferJob(sending: "p", name: "a.txt", to: Peer(id: "x", name: "Mac", platform: "macos", isOnline: true), server: "s", now: now) }
    private let offer = IncomingOffer(id: "1", fileName: "a.txt", fileSize: 1, senderId: "x", senderName: "Mac", route: .paired, raw: "{}")

    @Test func waitingForAGroupKeepsTheConnection() {
        let need = ConnectionNeed(now: now, isAppVisible: false, isJoining: true)
        #expect(need.work == [.joining] && need.isConnectionNeeded)
        #expect(!ConnectionNeed(now: now, isAppVisible: false, hasBackgroundTime: false, isJoining: true).isConnectionNeeded)
    }

    @Test func phoneIsQuietWhenNobodyNeedsIt() {
        #expect(!ConnectionNeed(now: now, isAppVisible: false).isConnectionNeeded)
        #expect(ConnectionNeed(now: now, isAppVisible: true).isConnectionNeeded)
    }

    @Test func openWorkUsesTheBackgroundTimeButNotMore() {
        let need = ConnectionNeed(now: now, isAppVisible: false, jobs: [job], offers: [offer])
        #expect(need.work == [.transfer, .offer] && need.isConnectionNeeded)
        #expect(ConnectionNeed(now: now, isAppVisible: false, hasTextOffer: true).work == [.offer])
        #expect(!ConnectionNeed(now: now, isAppVisible: false, hasBackgroundTime: false, jobs: [job]).isConnectionNeeded)
        #expect(ConnectionNeed(now: now, isAppVisible: true, hasBackgroundTime: false).isConnectionNeeded)
    }

    @Test func stoppedTransferDoesNotHoldTheConnection() {
        #expect(!ConnectionNeed(now: now, isAppVisible: false, jobs: [job.stopped("why")]).isConnectionNeeded)
        #expect(ConnectionNeed(now: now, isAppVisible: false, isPreparing: true).work == [.transfer])
    }

    @Test func codesKeepTheConnectionInBothDirections() {
        let share = OneTimeShare(code: "123456", expires: now, title: "Clipboard", server: "s", path: "p", name: "n")
        #expect(ConnectionNeed(now: now, isAppVisible: false, share: share).work == [.oneTimeCode])
        var consent = ReceiveConsent()
        consent.codeEntered(senderId: "x", now: now)
        #expect(ConnectionNeed(now: now, isAppVisible: false, consent: consent).isConnectionNeeded)
        #expect(!ConnectionNeed(now: now + 600, isAppVisible: false, consent: consent).isConnectionNeeded)
    }
}
