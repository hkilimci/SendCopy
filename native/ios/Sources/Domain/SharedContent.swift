import Foundation

/// A file that another app gave to SendCopy. The other app also chose the name.
public struct SharedFile: Hashable, Sendable {
    public let url: URL
    public let name: String
    /// The history keeps a copy of a shared image. It does not keep other files.
    public let isImage: Bool

    public init(url: URL, name: String, isImage: Bool) {
        self.url = url
        self.name = name
        self.isImage = isImage
    }

    /// Why a file of this size cannot be sent. Nil when it can.
    public static func problem(size: Int64) -> String? { size <= 0 ? "The file is empty." : nil }
}

/// One thing to send. Each becomes a transfer of its own.
public enum Outgoing: Sendable {
    case clip(ClipEntry)
    case file(SharedFile)
    /// A file that this phone received before.
    case stored(StoredFile)
}

/// What the user chose in another app. It can hold text and files at once, for example a picture with its link.
public struct SharedContent: Sendable {
    public var text: String?
    public var html: String?
    public var rtf: Data?
    public var files: [SharedFile]
    /// The private folder that holds the files. It is deleted when nothing needs the content any more.
    public var folder: URL?
    /// The app that copied it says that nobody should keep it, for example a password.
    public var isSensitive: Bool

    public init(text: String? = nil, html: String? = nil, rtf: Data? = nil, files: [SharedFile] = [], folder: URL? = nil, isSensitive: Bool = false) {
        self.text = text
        self.html = html
        self.rtf = rtf
        self.files = files
        self.folder = folder
        self.isSensitive = isSensitive
    }

    private var hasText: Bool { text?.contains { !$0.isWhitespace } ?? false }
    public var isEmpty: Bool { !hasText && files.isEmpty }
    public var itemCount: Int { files.count + (hasText ? 1 : 0) }

    /// The shared text as a history item. Nil when there is none.
    public func textEntry(origin: String, now: Date) -> ClipEntry? {
        guard hasText, let text else { return nil }
        var parts = [ClipPart.text(text)]
        if let html, html.contains(where: { !$0.isWhitespace }) { parts.append(ClipPart(.html, Data(html.utf8))) }
        if let rtf, !rtf.isEmpty { parts.append(ClipPart(.rtf, rtf)) }
        return ClipEntry(created: now, origin: origin, parts: parts, files: [])
    }

    public func outgoing(origin: String, now: Date) -> [Outgoing] {
        files.map(Outgoing.file) + (textEntry(origin: origin, now: now).map { [.clip($0)] } ?? [])
    }
}
