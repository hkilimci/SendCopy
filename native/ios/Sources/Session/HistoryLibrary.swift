import Dispatch
import Domain
import Foundation
import Observation

/// Stores each entry in its own encrypted file, so a new item writes one entry and a small index
/// instead of the whole history.
actor HistoryStore {
    private struct Index: Codable {
        let ids: [UUID]
        let pins: [UUID]
        /// Here and not in the entries, so that reading a picture does not write it again. Older versions saved none.
        var pictureTexts: [UUID: String]?
    }

    private struct Saved: Codable {
        let created: Date
        let origin: String
        let parts: [ClipPart]
        let files: [StoredFile]
    }

    private static let folder = "entries"
    private static let index = "index"

    private let vault: Vault
    private var stored: Set<UUID> = []
    /// Entries that exist but cannot be read. They stay on disk until the user clears the history.
    private(set) var unreadable: [UUID] = []

    init(_ vault: Vault) { self.vault = vault }

    func load() throws -> ClipHistory {
        guard let index = try vault.load(Self.index, as: Index.self) else { return ClipHistory() }
        stored = Set(index.ids)
        let entries = index.ids.compactMap { id -> ClipEntry? in
            guard let saved = try? vault.load(Self.name(id), as: Saved.self),
                  let entry = ClipEntry(id: id, created: saved.created, origin: saved.origin, parts: saved.parts, files: saved.files)
            else {
                unreadable.append(id)
                return nil
            }
            return entry.with(pictureText: index.pictureTexts?[id])
        }
        // Left over from a crash between an entry and the index.
        let known = Set(index.ids.map(Self.name))
        for name in vault.list(Self.folder) where !known.contains(name) { try? vault.remove(name) }
        return ClipHistory(entries: entries, pins: index.pins)
    }

    func save(_ history: ClipHistory) throws {
        for entry in history.entries where !stored.contains(entry.id) {
            try vault.save(Self.name(entry.id), value: Saved(created: entry.created, origin: entry.origin, parts: entry.parts, files: entry.files))
            stored.insert(entry.id)
        }
        let ids = history.entries.map(\.id) + unreadable
        let texts = history.entries.compactMap { entry in entry.pictureText.map { (entry.id, $0) } }
        try vault.save(Self.index, value: Index(ids: ids, pins: history.pins, pictureTexts: Dictionary(uniqueKeysWithValues: texts)))
        for id in stored.subtracting(ids) {
            try vault.remove(Self.name(id))
            stored.remove(id)
        }
    }

    /// The next save deletes the unreadable entries.
    func forgetUnreadable() { unreadable = [] }

    private static func name(_ id: UUID) -> String { "\(folder)/\(id.uuidString)" }
}

/// The history of this phone. The main thread changes it, and it is written to disk in the background.
@MainActor
@Observable
public final class HistoryLibrary {
    private static let problem = "The history could not be saved: "
    /// Reading a picture blocks for a while, so it gets a thread of its own.
    private static let pictures = DispatchQueue(label: "sendcopy.pictures", qos: .utility)

    public private(set) var current: ClipHistory
    /// Entries that could not be read at the start. They stay on disk until the user clears the history.
    public private(set) var unreadableCount: Int

    /// iOS stops a hidden app, so pictures are read only while the app is visible.
    @ObservationIgnored var readsPictures = false {
        didSet {
            if readsPictures { unread = [] }
            readPictures()
        }
    }
    @ObservationIgnored private var isReading = false
    /// Pictures that iOS could not read. The app tries again when the user returns to it.
    @ObservationIgnored private var unread: Set<UUID> = []

    @ObservationIgnored private let store: HistoryStore
    @ObservationIgnored private let files: any PhoneFiles
    @ObservationIgnored private let clock: any Clock
    @ObservationIgnored private let background: Background
    @ObservationIgnored private var writer: StateWriter<ClipHistory>!

    init(store: HistoryStore, loaded: ClipHistory, unreadableCount: Int, files: any PhoneFiles, clock: any Clock, background: Background) {
        self.store = store
        self.files = files
        self.clock = clock
        self.background = background
        self.unreadableCount = unreadableCount
        current = loaded
        writer = StateWriter(read: { [weak self] in self?.current }) { try await store.save($0) }
    }

    /// Returns false when the entry is too large.
    @discardableResult
    public func add(_ entry: ClipEntry) -> Bool { change { $0.insert(entry) } }

    public func remove(_ id: UUID) { change { $0.remove(id) } }
    public func unpin(_ id: UUID) { change { $0.unpin(id) } }

    /// Returns false when there is no space for another pinned item.
    @discardableResult
    public func pin(_ id: UUID) -> Bool { change { $0.pin(id) } }

    /// Pinned items stay.
    public func clear() {
        unreadableCount = 0
        current.clear()
        writer.changed()
        background.launch(Self.problem) { [self] in
            await store.forgetUnreadable()
            try await writer.save()
        }
    }

    /// Returns when the entry is on disk. Received content is confirmed or deleted only after that.
    func keep(_ entry: ClipEntry) async throws {
        guard current.insert(entry) else { throw SessionError("The content is too large for the history.") }
        writer.changed()
        readPictures()
        try await writer.save()
    }

    func removeOlder(than days: Int) {
        let limit = clock.now - TimeInterval(days) * 24 * 60 * 60
        if current.entries.contains(where: { $0.created < limit && !current.isPinned($0.id) }) { change { $0.removeOlder(than: limit) } }
    }

    func flush() async throws { try await writer.save() }

    @discardableResult
    private func change<T>(_ change: (inout ClipHistory) -> T) -> T {
        let result = change(&current)
        writer.changed()
        background.launch(Self.problem) { [self] in try await writer.save() }
        readPictures()
        return result
    }

    /// Makes the text in pictures searchable, one picture after the other.
    private func readPictures() {
        guard readsPictures, !isReading, let entry = current.entries.first(where: { $0.needsReading && !unread.contains($0.id) }), let png = entry.data(.png)
        else { return }
        isReading = true
        Task { [files] in
            let text = await withCheckedContinuation { done in Self.pictures.async { done.resume(returning: files.text(in: png)) } }
            isReading = false
            if let text {
                change { $0.setPictureText(text, of: entry.id) }
            } else {
                unread.insert(entry.id)
                readPictures()
            }
        }
    }
}
