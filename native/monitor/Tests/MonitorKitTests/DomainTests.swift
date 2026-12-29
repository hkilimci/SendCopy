import Foundation
import Testing
@testable import MonitorKit

struct DomainTests {
    @Test func answerOfTheRelayIsRead() throws {
        let found = try snapshot(links: [link(mac, phone)])
        #expect(found.connected == 3 && found.groups.map(\.id) == [1, 2] && found.loggedSince == nil && found.traffic.share == 0.25)
        #expect(found.devices.map(\.isOnline) == [true, false] && found.devices[0].party.platformLabel == "macOS")
        let running = try #require(found.running.first)
        #expect(running.outcome == .accepted && running.progress == 0.5 && running.transport == .lan && running.duration == 2.5)
    }

    @Test func wordsOfANewerRelayAreNoError() throws {
        let found = try snapshot(hours: [hour("2026-12-25T10:00:00Z", kind: "folder", route: "public", transport: "carrier-pigeon", outcome: "completed")])
        #expect(found.hours[0].kind == .unknown && found.hours[0].route == .unknown && found.hours[0].transport == .unknown)
        #expect(!Kind.known.contains(.unknown))
    }

    @Test(arguments: [("  Mac\nBook\u{202E} ", "MacBook"), ("", "Unknown device abcd"), ("\u{200F}", "Unknown device abcd"), ("aile 👨‍👩‍👧", "aile 👨‍👩‍👧")])
    func deviceNameIsSafeToShow(name: String, expected: String) { #expect(Party(id: "abcdef", name: name, platform: "ios").name == expected) }

    @Test func periodStartsWithAWholeStepOfTheUser() {
        // 12:30 UTC is 15:30 in Istanbul.
        #expect(Period.day.start(at: now, in: istanbul) == date("2026-12-24T13:00:00Z"))
        #expect(Period.week.start(at: now, in: istanbul) == date("2026-12-18T21:00:00Z"))
        #expect(Period.quarter.start(at: now, in: istanbul) == date("2026-09-27T21:00:00Z"))
        #expect(Period.year.start(at: now, in: istanbul) == date("2025-12-31T21:00:00Z"))
        #expect(Period.allCases.map { $0.starts(at: now, in: istanbul).count } == [24, 7, 30, 13, 12])
    }

    @Test(arguments: [("Europe/Istanbul", 0), ("Asia/Kolkata", 30), ("Asia/Kathmandu", 45), ("America/Caracas", 0), ("Pacific/Marquesas", 30)])
    func hoursOfAZoneStartAtItsMinute(zone: String, minutes: Int) { #expect(TimeZone(identifier: zone)?.minutesPastTheHour == minutes) }

    @Test func hourOfIndiaBelongsToItsDay() throws {
        var india = istanbul
        india.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        // The relay answers with this start for a transfer at 00:10 in India.
        let activity = Activity(try snapshot(hours: [hour("2026-12-24T18:30:00Z")]).hours, calendar: india)
        #expect(activity.bars(.week, now: now).last?.total.count == 1 && activity.hoursOfDay[0].tally.count == 1)
    }

    @Test func hoursBecomeDaysOfTheUser() throws {
        let activity = Activity(try snapshot(hours: [
            hour("2026-12-01T00:00:00Z"),
            hour("2026-12-24T20:00:00Z", bytes: 1), // 23:00 on the 24th
            hour("2026-12-24T21:00:00Z", kind: "text", bytes: 2), // 00:00 on the 25th
            hour("2026-12-25T09:00:00Z", kind: "text", transport: "lan", count: 2, bytes: 4),
            hour("2026-12-25T09:00:00Z", outcome: "expired", count: 7, bytes: 0),
        ]).hours, calendar: istanbul)

        let bars = activity.bars(.week, now: now)
        #expect(bars.count == 7 && bars.dropLast(2).allSatisfy { $0.total == Tally() }, "The transfer before the period is not in a bar.")
        #expect(bars[5][.file] == Tally(count: 1, bytes: 1) && bars[5][.text] == Tally())
        #expect(bars[6][.text] == Tally(count: 3, bytes: 6) && bars[6].total.count == 3)

        #expect(activity.total == Tally(count: 5, bytes: 107) && activity.unfinished == 7)
        #expect(activity.hoursOfDay.count == 24 && activity.hoursOfDay[23].tally.count == 1 && activity.hoursOfDay[0].tally.count == 1 && activity.hoursOfDay[12].tally.count == 2)
        #expect(activity.shares(by: \.kind).map(\.item) == [.file, .text])
        #expect(activity.shares(by: \.transport).map(\.tally.count) == [3, 2])
        #expect(activity.outcomes.map(\.item) == [.completed, .expired])
    }

    @Test func devicesOutsideAGroupAreListedToo() throws {
        let old = #"{"id":"guest","name":"Old name","platform":"android"}"#, new = #"{"id":"guest","name":"New name","platform":"android"}"#
        let found = try snapshot(links: [
            link(mac, phone, count: 3, bytes: 30), link(phone, mac, count: 1, bytes: 5, at: "2026-12-25T10:00:00Z"),
            link(old, mac, group: 0, at: "2026-12-20T10:00:00Z"), link(mac, new, group: 0, at: "2026-12-21T10:00:00Z"),
        ]).deviceSummaries.sorted { $0.id < $1.id }
        #expect(found.map(\.id) == ["guest", "mac", "phone"])
        #expect(found[0].party.name == "New name" && found[0].device == nil && found[0].groupId == 0 && found[0].total.count == 2)
        #expect(found[1].sent.count == 4 && found[1].received == Tally(count: 2, bytes: 105) && found[1].lastAt == date("2026-12-25T10:00:00Z"))
    }

    @Test func groupsThatEndedKeepTheirTransfers() throws {
        let found = try snapshot(links: [link(mac, phone), link(mac, phone, group: 9), link(mac, phone, group: 0)]).groupSummaries.sorted { $0.id < $1.id }
        #expect(found.map(\.id) == [1, 2, 9])
        #expect(found[0].total.count == 1 && found[0].online == 1 && found[0].memberNames == "Work Mac, Phone")
        #expect(found[1].memberNames == "No devices" && found[1].lastAt == nil)
        #expect(found[2].createdAt == nil && found[2].memberNames == "Ended")
    }

    @Test(arguments: [("https://Relay.example/", "https://relay.example"), (" https://relay.example:8443/a/?b=c#d ", "https://relay.example:8443/a"), ("http://localhost:3000", "http://localhost:3000"), ("http://[::1]:3000", "http://[::1]:3000"),
                      ("https://SendCopy-production.up.railway.app/", RelayAddress.sendCopy)])
    func addressIsAccepted(input: String, expected: String) { #expect(RelayAddress.url(input)?.absoluteString.lowercased() == expected) }

    @Test(arguments: ["", "relay.example", "http://relay.example", "http://localhost.example", "ftp://relay.example", "https://user:word@relay.example", "https://"])
    func addressIsRefused(input: String) { #expect(RelayAddress.url(input) == nil) }

    @Test func textsAreShort() {
        #expect(Texts.count(1, "device") == "1 device" && Texts.count(2, "device") == "2 devices" && Texts.group(12) == "Group 12")
        #expect([0.2, 59, 61, 7260].map(Texts.duration) == ["< 1 s", "59 s", "1 min 1 s", "2 h 1 min"])
        #expect(Texts.hour(7) == "07:00")
    }
}
