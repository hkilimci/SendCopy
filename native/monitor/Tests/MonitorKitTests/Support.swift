import Foundation
@testable import MonitorKit

/// Istanbul has no daylight saving time, so the expected days are easy to read.
let istanbul: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Istanbul")!
    calendar.firstWeekday = 2
    return calendar
}()

func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
func millis(_ text: String) -> Int64 { Int64(date(text).timeIntervalSince1970 * 1000) }

let now = date("2026-12-25T12:30:00Z")
let mac = #"{"id":"mac","name":"Work Mac","platform":"macos"}"#
let phone = #"{"id":"phone","name":"Phone","platform":"ios"}"#

func hour(_ at: String, kind: String = "file", route: String = "paired", transport: String = "relay", outcome: String = "completed", count: Int = 1, bytes: Int = 100) -> String {
    #"{"startedAt":\#(millis(at)),"kind":"\#(kind)","route":"\#(route)","transport":"\#(transport)","outcome":"\#(outcome)","count":\#(count),"bytes":\#(bytes)}"#
}

func link(_ sender: String, _ receiver: String, group: Int = 1, count: Int = 1, bytes: Int = 100, at: String = "2026-12-24T10:00:00Z") -> String {
    #"{"groupId":\#(group),"sender":\#(sender),"receiver":\#(receiver),"count":\#(count),"bytes":\#(bytes),"lastAt":\#(millis(at))}"#
}

func transfer(_ id: Int64, outcome: String = "completed") -> String {
    #"{"id":\#(id),"kind":"file","route":"paired","transport":"lan","outcome":"\#(outcome)","groupId":1,"sender":\#(mac),"receiver":\#(phone),"size":2048,"moved":1024,"startedAt":1000,"endedAt":3500}"#
}

/// An answer with the same fields as the one of the relay.
func snapshotJSON(hours: [String] = [], links: [String] = [], since: Int64 = 0) -> Data {
    Data("""
    {"groups":[{"id":1,"createdAt":\(millis("2026-12-01T00:00:00Z"))},{"id":2,"createdAt":\(millis("2026-12-20T00:00:00Z"))}],
     "devices":[{"id":"mac","name":"Work Mac","platform":"macos","groupId":1,"pairedAt":\(millis("2026-12-01T00:00:00Z")),"online":true},
                {"id":"phone","name":"Phone","platform":"ios","groupId":1,"pairedAt":\(millis("2026-12-02T00:00:00Z")),"online":false}],
     "links":[\(links.joined(separator: ","))],"hours":[\(hours.joined(separator: ","))],"running":[\(transfer(0, outcome: "accepted"))],
     "loggedSince":\(since),"now":\(millis("2026-12-25T12:30:00Z")),"connected":3,"traffic":{"bytes":250,"limit":1000,"resetsAt":\(millis("2027-01-01T00:00:00Z"))}}
    """.utf8)
}

func snapshot(hours: [String] = [], links: [String] = []) throws -> Snapshot { try RelaySource.decode(snapshotJSON(hours: hours, links: links)) }
func page(_ ids: [Int64], more: Bool) throws -> TransferPage { try RelaySource.decode(Data(#"{"transfers":[\#(ids.map { transfer($0) }.joined(separator: ","))],"more":\#(more)}"#.utf8)) }

@MainActor
final class MemoryStore: ConnectionStore {
    var address: String?
    var saved: String?
    var failure: StatisticsError?
    func token() throws -> String? { if let failure { throw failure } else { saved } }
    func save(token: String?) throws { if let failure { throw failure } else { saved = token } }
}

/// A relay whose answers the test decides on.
actor FakeRelay: StatisticsSource {
    var failure: StatisticsError?
    var log: [Int64] = []
    private(set) var asked: [String] = []
    /// Runs while the relay "works" on an answer.
    var meanwhile: (@Sendable () async -> Void)?

    func set(log: [Int64]) { self.log = log }
    func set(failure: StatisticsError?) { self.failure = failure }
    func set(meanwhile: @escaping @Sendable () async -> Void) { self.meanwhile = meanwhile }

    private func work() async throws {
        let step = meanwhile
        meanwhile = nil
        await step?()
        if let failure { throw failure }
    }

    func snapshot(since: Date, groupId: Int64, zone: TimeZone) async throws -> Snapshot {
        asked.append("stats \(groupId)")
        try await work()
        return try MonitorKitTests.snapshot(hours: [hour("2026-12-25T10:00:00Z", count: groupId == 0 ? 5 : 2)])
    }

    func transfers(_ filter: TransferFilter, since: Date, before: Int64?) async throws -> TransferPage {
        asked.append("transfers \(before ?? 0)")
        try await work()
        let rest = log.sorted(by: >).filter { $0 < before ?? .max }
        return try page(Array(rest.prefix(3)), more: rest.count > 3)
    }
}
