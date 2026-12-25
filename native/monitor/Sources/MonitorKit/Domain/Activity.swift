import Foundation

/// Number of transfers, or their bytes.
public enum Measure: String, CaseIterable, Sendable, Identifiable {
    case count, bytes

    public var id: Self { self }
    public var label: String { self == .count ? "Transfers" : "Data" }
    public func value(_ tally: Tally) -> Int64 { self == .count ? tally.count : tally.bytes }
    public func text(_ value: Int64) -> String { self == .count ? Texts.number(value) : Texts.size(value) }
}

/// One bar of the time chart.
public struct ActivityBar: Hashable, Sendable, Identifiable {
    public let start: Date
    public internal(set) var kinds: [Kind: Tally] = [:]

    public var id: Date { start }
    public var total: Tally { kinds.values.reduce(Tally(), +) }
    public subscript(kind: Kind) -> Tally { kinds[kind] ?? Tally() }
}

public struct Share<Item: Hashable & Sendable>: Hashable, Sendable, Identifiable {
    public let item: Item
    public let tally: Tally
    public var id: Item { item }
}

/// Answers when, how and how much from the hours of the relay.
public struct Activity: Sendable {
    public let hours: [HourSlot]
    private let calendar: Calendar

    public init(_ hours: [HourSlot], calendar: Calendar = .current) {
        self.hours = hours
        self.calendar = calendar
    }

    private var completed: [HourSlot] { hours.filter { $0.outcome == .completed } }
    public var total: Tally { completed.map(\.tally).reduce(Tally(), +) }
    /// Transfers that did not reach the receiver.
    public var unfinished: Int64 { hours.reduce(0) { $0 + ($1.outcome == .completed ? 0 : $1.count) } }

    /// The completed transfers of each step, also of the steps without one.
    public func bars(_ period: Period, now: Date) -> [ActivityBar] {
        var bars = period.starts(at: now, in: calendar).map { ActivityBar(start: $0) }
        for slot in completed {
            // The bars are sorted, so the last one that has started contains the hour.
            guard let index = bars.lastIndex(where: { $0.start <= slot.startedAt }) else { continue }
            bars[index].kinds[slot.kind, default: Tally()] += slot.tally
        }
        return bars
    }

    /// The completed transfers of each hour of the day, 0 to 23, in the time zone of the user.
    public var hoursOfDay: [Share<Int>] {
        var tallies = [Tally](repeating: Tally(), count: 24)
        for slot in completed { tallies[calendar.component(.hour, from: slot.startedAt)] += slot.tally }
        return tallies.enumerated().map { Share(item: $0.offset, tally: $0.element) }
    }

    /// How the completed transfers divide. The order is always the same, and unknown words come last.
    public func shares<Word: RelayWord>(by word: KeyPath<HourSlot, Word>) -> [Share<Word>] { Self.shares(completed, by: word) }
    public var outcomes: [Share<Outcome>] { Self.shares(hours, by: \.outcome) }

    private static func shares<Word: RelayWord>(_ slots: [HourSlot], by word: KeyPath<HourSlot, Word>) -> [Share<Word>] {
        let tallies = Dictionary(grouping: slots) { $0[keyPath: word] }.mapValues { $0.map(\.tally).reduce(Tally(), +) }
        return Word.allCases.compactMap { item in tallies[item].map { Share(item: item, tally: $0) } }
    }
}
