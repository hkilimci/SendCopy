import Foundation

/// A word of the relay. A newer relay may use words that this app does not know yet.
public protocol RelayWord: RawRepresentable, Decodable, Hashable, CaseIterable, Sendable where RawValue == String {
    static var unknown: Self { get }
    var label: String { get }
}

extension RelayWord {
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }

    /// The words that the user can choose.
    public static var known: [Self] { allCases.filter { $0 != .unknown } }
}

/// What was sent.
public enum Kind: String, RelayWord {
    case file, text, clipboard, unknown

    public var label: String {
        switch self {
        case .file: "File"
        case .text: "Text"
        case .clipboard: "Image or rich text"
        case .unknown: "Other"
        }
    }
}

/// Why the sender may send to the receiver.
public enum Route: String, RelayWord {
    case paired, known, oneTime = "one-time", unknown

    public var label: String {
        switch self {
        case .paired: "Same group"
        case .known: "Known device"
        case .oneTime: "One-time code"
        case .unknown: "Other"
        }
    }
}

/// The way of the bytes. It is unknown when nothing moved.
public enum Transport: String, RelayWord {
    case relay, lan
    /// One part went directly, and the relay carried the other one.
    case mixed
    case unknown

    public var label: String {
        switch self {
        case .relay: "Relay"
        case .lan: "Direct"
        case .mixed: "Relay and direct"
        case .unknown: "–"
        }
    }
}

public enum Outcome: String, RelayWord {
    case completed, cancelled, rejected, expired
    /// A transfer with one of these is still open.
    case offered, accepted
    case unknown

    public static var closed: [Self] { [.completed, .cancelled, .rejected, .expired] }

    public var label: String {
        switch self {
        case .completed: "Completed"
        case .cancelled: "Cancelled"
        case .rejected: "Declined"
        case .expired: "Expired"
        case .offered: "Waiting for an answer"
        case .accepted: "Running"
        case .unknown: "Other"
        }
    }
}

/// A device as one side of a transfer. The people who own the devices choose the names.
public struct Party: Decodable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let platform: String

    public init(id: String, name: String, platform: String) {
        self.id = id
        let name = Self.visible(name)
        self.name = name.isEmpty ? "Unknown device \(id.prefix(4))" : name
        self.platform = platform
    }

    private enum Key: CodingKey { case id, name, platform }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        self.init(id: try values.decode(String.self, forKey: .id), name: try values.decode(String.self, forKey: .name), platform: try values.decode(String.self, forKey: .platform))
    }

    public var platformLabel: String {
        switch platform {
        case "macos": "macOS"
        case "ios": "iOS"
        case "android": "Android"
        case "windows": "Windows"
        case "linux": "Linux"
        case "": "Unknown"
        default: Self.visible(platform)
        }
    }

    /// Without control characters and direction marks, which could change the rest of the line.
    private static func visible(_ text: String) -> String {
        let scalars = text.unicodeScalars.filter { ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) || $0.value == 0x200D }
        return String(String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces).prefix(80))
    }
}

/// One item that went, or should have gone, from one device to one other device.
public struct Transfer: Decodable, Hashable, Sendable, Identifiable {
    public let id: Int64
    public let kind: Kind
    public let route: Route
    public let transport: Transport
    public let outcome: Outcome
    public let groupId: Int64
    public let sender: Party
    public let receiver: Party
    public let size: Int64
    /// Bytes that the receiver confirmed.
    public let moved: Int64
    public let startedAt: Date
    public let endedAt: Date

    /// From the offer to the end, so the time until the receiver answered is a part of it.
    public var duration: TimeInterval { max(0, endedAt.timeIntervalSince(startedAt)) }
    public var progress: Double { size > 0 ? min(1, Double(moved) / Double(size)) : 0 }
}
