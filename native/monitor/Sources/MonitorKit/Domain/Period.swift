import Foundation

extension TimeZone {
    /// The relay counts in hours. In some zones, such as India, they start in the middle of an hour of UTC.
    var minutesPastTheHour: Int { ((secondsFromGMT() / 60) % 60 + 60) % 60 }
}

/// The time that the statistics cover. It ends now and starts with a whole step, so the first bar is
/// not shorter than the others.
public enum Period: String, CaseIterable, Sendable, Identifiable {
    case day, week, month, quarter, year

    public var id: Self { self }

    public var label: String {
        switch self {
        case .day: "Last 24 hours"
        case .week: "Last 7 days"
        case .month: "Last 30 days"
        case .quarter: "Last 13 weeks"
        case .year: "Last 12 months"
        }
    }

    /// The width of one bar.
    public var step: Calendar.Component {
        switch self {
        case .day: .hour
        case .week, .month: .day
        case .quarter: .weekOfYear
        case .year: .month
        }
    }

    public var stepLabel: String {
        switch step {
        case .hour: "hour"
        case .day: "day"
        case .weekOfYear: "week"
        default: "month"
        }
    }

    private var steps: Int {
        switch self {
        case .day: 24
        case .week: 7
        case .month: 30
        case .quarter: 13
        case .year: 12
        }
    }

    /// How long the numbers may stay on the screen. Long periods cost the relay more work.
    public var refreshInterval: Duration {
        switch self {
        case .day, .week, .month: .seconds(15)
        case .quarter, .year: .seconds(120)
        }
    }

    public func start(at now: Date, in calendar: Calendar) -> Date { starts(at: now, in: calendar).first ?? now }

    /// The start of each bar, oldest first.
    public func starts(at now: Date, in calendar: Calendar) -> [Date] {
        guard let last = calendar.dateInterval(of: step, for: now)?.start else { return [] }
        return (0..<steps).reversed().compactMap { calendar.date(byAdding: step, value: -$0, to: last) }
    }
}
