import Foundation
import Testing
@testable import Domain

struct HistoryTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func clip(_ text: String, origin: String = "This phone") -> ClipEntry { ClipEntry(text: text, origin: origin, now: now) }
    private func block(_ letter: Character, _ bytes: Int) -> ClipEntry { clip(String(repeating: letter, count: bytes)) }
    private func content(_ parts: ClipPart...) -> ClipEntry? { ClipEntry(created: now, origin: "", parts: parts, files: []) }

    /// The first text is the newest one.
    private func history(_ texts: String...) -> ClipHistory {
        var history = ClipHistory()
        for text in texts.reversed() { history.insert(clip(text)) }
        return history
    }

    private func titles(_ entries: [ClipEntry]) -> [String] { entries.map(\.title) }
    private func id(_ title: String, in history: ClipHistory) -> UUID { history.entries.first { $0.title == title }!.id }

    @Test func kindFollowsTheRichestFormat() throws {
        let text = ClipPart.text("a"), html = ClipPart(.html, Data([1])), png = ClipPart(.png, Data([1]))
        #expect(clip("a").kind == .text)
        #expect(content(text, html)?.kind == .richText)
        #expect(content(text, html, png)?.kind == .image)
        #expect(content(png)?.title == "Clipboard image")
        #expect(content(png)?.plainText(now: now) == nil)
        #expect(content(text, html)?.plainText(now: now)?.parts == [text])
        let files = try #require(ClipEntry(created: now, origin: "", parts: [], files: [StoredFile(path: "a.txt"), StoredFile(path: "b/c.txt")]))
        #expect(files.kind == .file)
        #expect(files.title == "a.txt, c.txt")
        #expect(files.outgoing.count == 2)
    }

    @Test func entryHoldsContentOrFiles() {
        #expect(content() == nil)
        #expect(ClipEntry(created: now, origin: "", parts: [.text("a")], files: [StoredFile(path: "b")]) == nil)
        #expect(content(.text("a"), .text("b")) == nil)
    }

    @Test func longTextIsNeverCutInsideACharacter() {
        #expect(clip("\n  " + String(repeating: "ğ", count: 9000)).title == String(repeating: "ğ", count: 180))
        // The 4096-byte preview ends inside a three-byte character.
        #expect(history(String(repeating: "€", count: 3000)).view(search: "\u{FFFD}").isEmpty)
        #expect(clip("a" + String(repeating: "👨‍👩‍👧", count: 200)).title.hasSuffix("👨‍👩‍👧"))
    }

    @Test func addingAgainMovesTheItemToTheTop() {
        var history = history("a", "b")
        history.insert(clip("b"))
        #expect(titles(history.entries) == ["b", "a"])
    }

    @Test func pinnedItemsStayOnTopInTheOrderOfPinning() {
        var history = history("a", "b", "c")
        history.pin(id("c", in: history))
        history.pin(id("b", in: history))
        history.insert(clip("new"))
        #expect(titles(history.view()) == ["c", "b", "new", "a"])

        // The same content again keeps its pin and its place.
        let old = id("c", in: history)
        history.insert(clip("c"))
        #expect(id("c", in: history) != old)
        #expect(titles(history.view()) == ["c", "b", "new", "a"])
        history.unpin(id("c", in: history))
        #expect(titles(history.view()) == ["b", "c", "new", "a"])
    }

    @Test func limitsApplyToUnpinnedItemsOnly() {
        var pinned = history("pinned")
        pinned.pin(id("pinned", in: pinned))
        for i in 0..<600 { pinned.insert(clip("\(i)")) }
        #expect(pinned.entries.count == ClipHistory.maxEntries + 1)
        #expect(titles(pinned.entries).contains("pinned"))

        var quarters = ClipHistory()
        for letter in "abcde" { quarters.insert(block(letter, ClipHistory.maxBytes / 4)) }
        #expect(quarters.entries.count == 4)
        let tooLarge = quarters.insert(block("x", ClipHistory.maxBytes + 1))
        #expect(!tooLarge && quarters.entries.count == 4)
    }

    @Test func pinsHaveALimitOfTheirOwn() {
        var history = ClipHistory()
        for i in (0..<10).reversed() { history.insert(clip("\(i)")) }
        let results = history.entries.map { history.pin($0.id) }
        #expect(results == Array(repeating: true, count: 9) + [false])
        #expect(history.pins.count == ClipHistory.maxPins)
        let unknown = history.pin(UUID())
        #expect(!unknown)

        // Large pins must not fill the memory of the phone.
        var large = ClipHistory()
        for letter in "abc" { large.insert(block(letter, ClipHistory.maxBytes / 3)) }
        for entry in large.entries { large.pin(entry.id) }
        large.insert(block("d", ClipHistory.maxBytes / 3))
        let fits = large.pin(large.entries[0].id)
        #expect(!fits && large.pins.count == 3)
    }

    @Test func clearingAndAgeingKeepPinnedItems() {
        var history = history("a", "b")
        history.pin(id("b", in: history))
        history.removeOlder(than: now)
        #expect(history.entries.count == 2)
        history.removeOlder(than: now + 1)
        #expect(titles(history.entries) == ["b"])
        history.insert(clip("c"))
        history.clear()
        #expect(titles(history.entries) == ["b"])
        history.remove(id("b", in: history))
        #expect(history.pins.isEmpty && history.entries.isEmpty)
    }

    @Test func restoringDropsInvalidPins() {
        let entry = clip("a")
        #expect(ClipHistory(entries: [entry], pins: [UUID(), entry.id, entry.id]).pins == [entry.id])
    }

    @Test(arguments: [("ISPARTA", "ısparta"), ("İstanbul", "istanbul"), ("istanbul", "İST"), ("FILE", "file"), ("file", "FILE"), ("Ağrı", "AĞRI ")])
    func searchIgnoresCaseAlsoInTurkish(text: String, search: String) {
        #expect(history(text).view(search: search).count == 1)
    }

    @Test func searchCoversOriginAndKind() {
        var history = history("a")
        history.insert(clip("b", origin: "iPhone"))
        #expect(titles(history.view(search: "iphone")) == ["b"])
        #expect(history.view(kind: .image).isEmpty)
        #expect(history.view(kind: .text).count == 2)
    }

    @Test func pictureIsFoundByItsText() throws {
        var history = history("other")
        let picture = try #require(content(ClipPart(.png, Data([1]))))
        history.insert(picture)
        #expect(picture.needsReading && history.view(search: "fatura").isEmpty)
        history.setPictureText("İstanbul\nFATURA no 12", of: picture.id)
        for search in ["fatura", "istanbul", " NO 12 "] { #expect(history.view(search: search).map(\.id) == [picture.id], "\(search)") }
        // The list shows the picture itself, and not its text.
        #expect(history.entries[0].title == "Clipboard image" && !history.entries[0].needsReading)
        history.setPictureText("", of: picture.id)
        #expect(!history.entries[0].needsReading && history.view(search: "fatura").isEmpty)
        history.setPictureText(String(repeating: "x", count: ClipEntry.maxPictureText + 1), of: picture.id)
        #expect(history.entries[0].pictureText?.count == ClipEntry.maxPictureText)
        #expect(!clip("text").needsReading)
    }

    @Test func samePictureKeepsItsText() throws {
        var history = ClipHistory()
        let first = try #require(content(ClipPart(.png, Data([1])))), again = try #require(content(ClipPart(.png, Data([1])))), other = try #require(content(ClipPart(.png, Data([2]))))
        history.insert(first)
        history.setPictureText("text", of: first.id)
        history.insert(again)
        history.insert(other)
        #expect(history.entries.map(\.pictureText) == [nil, "text"] && history.entries.map(\.id) == [other.id, again.id])
    }
}
