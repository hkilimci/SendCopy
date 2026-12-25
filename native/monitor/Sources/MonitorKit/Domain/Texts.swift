import Foundation

public enum Texts {
    public static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file, spellsOutZero: false)) }
    public static func number(_ value: Int64) -> String { value.formatted() }
    public static func count(_ value: Int64, _ noun: String) -> String { "\(number(value)) \(noun)\(value == 1 ? "" : "s")" }
    public static func group(_ id: Int64) -> String { id == 0 ? "–" : "Group \(id)" }
    public static func percent(_ share: Double) -> String { share.formatted(.percent.precision(.fractionLength(0))) }

    public static func duration(_ seconds: TimeInterval) -> String {
        switch seconds {
        case ..<1: "< 1 s"
        case ..<60: "\(Int(seconds)) s"
        case ..<3600: "\(Int(seconds) / 60) min \(Int(seconds) % 60) s"
        default: "\(Int(seconds) / 3600) h \(Int(seconds) % 3600 / 60) min"
        }
    }

    public static func hour(_ hour: Int) -> String { String(format: "%02d:00", hour) }
}
