import Domain
import Foundation
import Observation
import Session

/// The clipboard of the phone.
@MainActor
public protocol Clipboard {
    /// Throws an error with a message for the user.
    func write(_ entry: ClipEntry) throws
    /// Text for another device of the user, such as the words of the group. It stays out of the history and out of the group.
    func writePrivate(_ text: String)
    /// Another app has copied something since the last `readNew` or `skipNew`. iOS asks the user nothing for this.
    var hasNew: Bool { get }
    /// The text that the user copied in another app since the last call. Nil when there is nothing new, or when it is private.
    /// iOS asks the user before it gives the text, so this reads nothing that the group would not get.
    func readNew() async -> SharedContent?
    /// The next `readNew` ignores what is on the clipboard now.
    func skipNew()
}

public struct ClipRow: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let kind: ClipKind
    public let title: String
    /// The device where the content was copied, and when.
    public let detail: String
    public let isPinned: Bool
}

/// The content of one item. Formatted text is shown as plain text, because it can come from another device.
public enum Preview: Equatable, Sendable {
    case text(String, isCut: Bool)
    case image(Data)
    case files([StoredFile])
    case nothing(String)
}

/// The item that the user opened.
public struct ClipDetail: Equatable, Sendable {
    public let row: ClipRow
    public let origin: String
    public let preview: Preview
    public let hasFormatting: Bool
}

/// The history list with its search and filter.
@MainActor
@Observable
public final class HistoryModel {
    /// A text view becomes very slow with more.
    private static let maxPreviewBytes = 100_000

    public var search = ""
    /// Nil shows all kinds.
    public var filter: ClipKind?

    /// Received content that waits for the user, because iOS gives the clipboard only to the app that the user sees.
    @ObservationIgnored private var received: ClipEntry?
    @ObservationIgnored private var isAppActive = false
    @ObservationIgnored private let session: RelaySession
    @ObservationIgnored private let library: HistoryLibrary
    @ObservationIgnored private let clipboard: any Clipboard
    @ObservationIgnored private let activity: Activity
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let ticker: Ticker

    init(session: RelaySession, clipboard: any Clipboard, activity: Activity, clock: any Clock, ticker: Ticker) {
        self.session = session
        self.clipboard = clipboard
        self.activity = activity
        self.clock = clock
        self.ticker = ticker
        library = session.history
    }

    public var rows: [ClipRow] {
        _ = ticker.minute
        return library.current.view(kind: filter, search: search).map(row)
    }

    /// Also true when only entries exist that cannot be read.
    public var canClear: Bool { !library.current.entries.isEmpty || library.unreadableCount > 0 }

    /// Nil when the item was deleted.
    public func detail(_ id: UUID) -> ClipDetail? {
        _ = ticker.minute
        return entry(id).map { ClipDetail(row: row($0), origin: $0.origin, preview: preview($0), hasFormatting: $0.kind == .richText && $0.data(.text) != nil) }
    }

    /// The content of a row, for example for a small picture in the list. Nil when it was deleted.
    public func entry(_ id: UUID) -> ClipEntry? { library.current.entries.first { $0.id == id } }

    /// Adds what the paste button gave. Nil means that SendCopy cannot read this content.
    public func add(_ content: SharedContent?) {
        activity.attempt { [self] in
            if let content, content.isSensitive {
                session.release(content)
                activity.note("This is private, so SendCopy does not keep it.")
            } else if let content, try await session.remember(content) > 0 { activity.note("Added to the history.") }
            else { activity.note("Only text and images up to 16 MB can be added. Send files with the Transfers page.") }
        }
    }

    public func copy(_ id: UUID, asPlainText: Bool = false) {
        guard let entry = entry(id) else { return }
        activity.attempt(done: "Copied.") { [self] in try clipboard.write(asPlainText ? entry.plainText(now: clock.now) ?? entry : entry) }
    }

    public func copyCode(_ code: String) { clipboard.writePrivate(code) }

    /// Puts content from another device on the clipboard, or keeps it until the user returns.
    func copyReceived(_ entry: ClipEntry) {
        guard isAppActive else { return received = entry }
        // After a failure the item stays in the history.
        activity.attempt { [self] in try clipboard.write(entry) }
    }

    /// The app calls this when the user can use it. With the setting it sends new text of the clipboard to the group.
    func becameActive() {
        isAppActive = true
        activity.attempt { [self] in
            if let entry = received {
                received = nil
                // What the user copied meanwhile stays.
                if !clipboard.hasNew { try clipboard.write(entry) }
            }
            guard session.settings.sharesCopies else { return clipboard.skipNew() }
            guard let content = await clipboard.readNew() else { return }
            if !content.isSensitive, content.files.isEmpty, !content.isEmpty { try await session.remember(content) } else { session.release(content) }
        }
    }

    func wasHidden() { isAppActive = false }

    public func togglePin(_ id: UUID) {
        if library.current.isPinned(id) { library.unpin(id) }
        else if !library.pin(id) { activity.note("Pinned items are limited to \(ClipHistory.maxPins) and \(Texts.size(Int64(ClipHistory.maxBytes))). Unpin one first.") }
    }

    public func delete(_ id: UUID) { library.remove(id) }

    public func clear() {
        library.clear()
        activity.note(library.current.entries.isEmpty ? "History cleared." : "History cleared. Pinned items stay.")
    }

    private func row(_ entry: ClipEntry) -> ClipRow {
        ClipRow(
            id: entry.id, kind: entry.kind, title: entry.title, detail: "\(entry.origin) · \(Texts.age(clock.now.timeIntervalSince(entry.created)))",
            isPinned: library.current.isPinned(entry.id)
        )
    }

    private func preview(_ entry: ClipEntry) -> Preview {
        if !entry.files.isEmpty { return .files(entry.files) }
        let png = entry.data(.png)
        if let png, PngImage.isSafe(png) { return .image(png) }
        guard let text = entry.leadingText(maxBytes: Self.maxPreviewBytes) else { return .nothing(png == nil ? "This item has no plain text." : "This image cannot be shown.") }
        return .text(text, isCut: entry.data(.text)!.count > Self.maxPreviewBytes)
    }
}
