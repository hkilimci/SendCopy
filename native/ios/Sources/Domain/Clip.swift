import Foundation

public enum ClipFormat: String, Codable, Sendable, CaseIterable {
    // The raw value is the name of the format in the shared clipboard bundle.
    case text, rtf, html, png
}

public enum ClipKind: String, Sendable, CaseIterable { case text, richText, image, file }

/// One representation of copied content.
public struct ClipPart: Equatable, Codable, Sendable {
    public let format: ClipFormat
    public let data: Data

    public init(_ format: ClipFormat, _ data: Data) {
        self.format = format
        self.data = data
    }

    public static func text(_ text: String) -> ClipPart { ClipPart(.text, Data(text.utf8)) }
}

/// A file in the folder that the user sees in the Files app. `path` is relative to that folder,
/// because iOS moves the folder of an app with each update.
public struct StoredFile: Hashable, Codable, Sendable {
    public let path: String

    public init(path: String) { self.path = path }

    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

/// One item of the history. It holds either content in one or more formats, or files.
public struct ClipEntry: Identifiable, Sendable {
    public let id: UUID
    public let created: Date
    /// Name of the device where the content was copied.
    public let origin: String
    public let parts: [ClipPart]
    public let files: [StoredFile]
    public let size: Int
    public let kind: ClipKind
    /// Derived once, because lists read it on every redraw.
    public let title: String
    private let searchText: String
    /// The text in the picture, for the search alone. Nil until the picture was read.
    public private(set) var pictureText: String?
    private var foldedPictureText = ""

    public static let maxPictureText = 10_000
    private static let previewBytes = 4096
    private static let titleLength = 180

    /// Nil when the entry holds both content and files, none of them, or a format twice.
    public init?(id: UUID = UUID(), created: Date, origin: String, parts: [ClipPart], files: [StoredFile]) {
        guard parts.isEmpty != files.isEmpty, Set(parts.map(\.format)).count == parts.count else { return nil }
        self.id = id
        self.created = created
        self.origin = origin
        self.parts = parts
        self.files = files
        size = parts.reduce(0) { $0 + $1.data.count }
        let formats = Set(parts.map(\.format))
        kind = if !files.isEmpty { .file } else if formats.contains(.png) { .image } else if formats.isDisjoint(with: [.rtf, .html]) { .text } else { .richText }
        let text = files.isEmpty ? Self.leadingText(of: parts, maxBytes: Self.previewBytes) ?? "" : files.map(\.name).joined(separator: ", ")
        let short = String(text.drop(while: \.isWhitespace).prefix(Self.titleLength))
        title = short.isEmpty ? (kind == .image ? "Clipboard image" : "Text") : short
        searchText = foldForSearch("\(text.isEmpty ? title : text)\n\(origin)")
    }

    public init(text: String, origin: String, now: Date) {
        self.init(created: now, origin: origin, parts: [.text(text)], files: [])!
    }

    public func data(_ format: ClipFormat) -> Data? { parts.first { $0.format == format }?.data }

    /// Copy without formatting. Nil when there is no text.
    public func plainText(now: Date) -> ClipEntry? {
        data(.text).flatMap { ClipEntry(created: now, origin: origin, parts: [ClipPart(.text, $0)], files: []) }
    }

    /// What travels to another device: each file alone, or the content as one item.
    public var outgoing: [Outgoing] { files.isEmpty ? [.clip(self)] : files.map(Outgoing.stored) }

    public func hasSameContent(as other: ClipEntry) -> Bool { parts == other.parts && files == other.files }

    /// Start of the text, without decoding a large item completely. Nil when there is no text.
    public func leadingText(maxBytes: Int) -> String? { Self.leadingText(of: parts, maxBytes: maxBytes) }

    /// True for a picture whose text the search does not know yet.
    public var needsReading: Bool { kind == .image && pictureText == nil }

    public func with(pictureText: String?) -> ClipEntry {
        var copy = self
        copy.pictureText = pictureText.map { String($0.prefix(Self.maxPictureText)) }
        copy.foldedPictureText = foldForSearch(copy.pictureText ?? "")
        return copy
    }

    /// `folded` comes from `foldForSearch`.
    func matches(_ folded: String) -> Bool { folded.isEmpty || searchText.contains(folded) || foldedPictureText.contains(folded) }

    private static func leadingText(of parts: [ClipPart], maxBytes: Int) -> String? {
        guard let data = parts.first(where: { $0.format == .text })?.data else { return nil }
        var start = data.prefix(maxBytes)
        // Do not cut a character in half: step back over UTF-8 continuation bytes.
        while start.endIndex < data.endIndex, !start.isEmpty, data[start.endIndex] & 0xC0 == 0x80 { start = start.dropLast() }
        return String(decoding: start, as: UTF8.self)
    }
}

/// Ignores case. The Turkish letters İ, I, ı and i are equal. They are replaced first, because
/// `lowercased` turns İ into two characters.
func foldForSearch(_ text: String) -> String {
    text.replacingOccurrences(of: "İ", with: "i").replacingOccurrences(of: "ı", with: "i").lowercased()
}
