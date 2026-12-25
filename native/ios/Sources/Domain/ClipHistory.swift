import Foundation

/// Copied and received items, newest first. It is a value, so a snapshot can be saved in the background.
public struct ClipHistory: Sendable {
    /// For unpinned items, and again for pinned ones.
    public static let maxBytes = 32 * 1024 * 1024
    public static let maxEntries = 500
    public static let maxPins = 9

    public private(set) var entries: [ClipEntry] = []
    /// Pinned items in the order in which the user pinned them.
    public private(set) var pins: [UUID] = []

    public init() {}

    /// Restores a saved history. Pins of items that are gone are dropped.
    public init(entries: [ClipEntry], pins: [UUID]) {
        self.entries = entries
        for id in pins { pin(id) }
    }

    public func isPinned(_ id: UUID) -> Bool { pins.contains(id) }

    /// Returns false when the entry is too large.
    @discardableResult
    public mutating func insert(_ entry: ClipEntry) -> Bool {
        guard entry.size <= Self.maxBytes else { return false }
        // The same picture has the same text.
        let entry = entry.pictureText == nil ? entry.with(pictureText: entries.first(where: entry.hasSameContent)?.pictureText) : entry
        // Adding a pinned item again replaces the entry, so its pin moves to the new one.
        let same = Set(entries.filter(entry.hasSameContent).map(\.id))
        var newPins: [UUID] = []
        for id in pins.map({ same.contains($0) ? entry.id : $0 }) where !newPins.contains(id) { newPins.append(id) }
        pins = newPins
        // Pinned items do not use up the limits. Otherwise full pins would push out every new item.
        var count = 0
        var bytes = 0
        entries = ([entry] + entries.filter { !same.contains($0.id) }).filter {
            if newPins.contains($0.id) { return true }
            count += 1
            guard count <= Self.maxEntries else { return false }
            bytes += $0.size
            return bytes <= Self.maxBytes
        }
        return true
    }

    /// Returns false when there are too many pins or when they are too large. The history is in
    /// memory, and a phone gives an app much less of it than a computer does.
    @discardableResult
    public mutating func pin(_ id: UUID) -> Bool {
        guard !isPinned(id), let entry = entries.first(where: { $0.id == id }) else { return isPinned(id) }
        let pinned = entries.filter { isPinned($0.id) }.reduce(0) { $0 + $1.size }
        guard pins.count < Self.maxPins, pinned + entry.size <= Self.maxBytes else { return false }
        pins.append(id)
        return true
    }

    /// The item then counts for the limits again, but only the next insert applies them.
    public mutating func unpin(_ id: UUID) { pins.removeAll { $0 == id } }

    public mutating func setPictureText(_ text: String, of id: UUID) {
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index] = entries[index].with(pictureText: text) }
    }

    public mutating func remove(_ id: UUID) {
        unpin(id)
        entries.removeAll { $0.id == id }
    }

    /// Deletes unpinned items that were added before `limit`.
    public mutating func removeOlder(than limit: Date) { entries = entries.filter { $0.created >= limit || isPinned($0.id) } }

    /// Pinned items stay until they are unpinned or deleted.
    public mutating func clear() { entries = entries.filter { isPinned($0.id) } }

    /// The rows of the list: pinned items first, then the others.
    public func view(kind: ClipKind? = nil, search: String = "") -> [ClipEntry] {
        let folded = foldForSearch(search.trimmingCharacters(in: .whitespacesAndNewlines))
        let found = entries.filter { (kind == nil || $0.kind == kind) && $0.matches(folded) }
        return pins.compactMap { id in found.first { $0.id == id } } + found.filter { !isPinned($0.id) }
    }
}
