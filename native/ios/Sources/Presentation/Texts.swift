import Domain
import Foundation

/// Short texts for values. The app is in English, so they do not follow the region of the phone.
public enum Texts {
    public static func size(_ bytes: Int64) -> String {
        let value = Double(bytes)
        func short(_ value: Double, _ digits: Int) -> String {
            var text = String(format: "%.\(digits)f", value)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text
        }
        return switch bytes {
        case 1: "1 byte"
        case ..<1024: "\(bytes) bytes"
        case ..<(1 << 20): "\(short(value / 1024, 1)) KB"
        case ..<(1 << 30): "\(short(value / Double(1 << 20), 1)) MB"
        default: "\(short(value / Double(1 << 30), 2)) GB"
        }
    }

    /// Changes at most once a minute.
    public static func age(_ seconds: TimeInterval) -> String {
        let minutes = Int(max(0, seconds) / 60)
        return switch minutes {
        case 0: "now"
        case ..<60: "\(minutes) min"
        case ..<(24 * 60): "\(minutes / 60) hr"
        default: count(minutes / (24 * 60), "day")
        }
    }

    /// For example `January 14`. The relay counts its days in UTC.
    public static func day(_ date: Date) -> String {
        var style = Date.FormatStyle(locale: Locale(identifier: "en_US"), timeZone: .gmt).month(.wide).day()
        style.calendar = Calendar(identifier: .gregorian)
        return date.formatted(style)
    }

    /// The time of today, and the date with the time for other days. The phone decides between 12 and 24 hours.
    public static func moment(_ date: Date, now: Date) -> String {
        date.formatted(date: Calendar.current.isDate(date, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
    }

    public static func kind(_ kind: ClipKind) -> String {
        switch kind {
        case .text: "Text"
        case .richText: "Rich text"
        case .image: "Image"
        case .file: "File"
        }
    }

    public static func platform(_ platform: String) -> String {
        let known = ["windows": "Windows", "macos": "macOS", "ios": "iOS", "android": "Android", "linux": "Linux", "": "Device"]
        return known[platform.lowercased()] ?? platform
    }

    public static func keepDays(_ days: Int) -> String { days == 0 ? "No time limit" : count(days, "day") }

    public static func count(_ count: Int, _ noun: String) -> String { count == 1 ? "1 \(noun)" : "\(count) \(noun)s" }
}
