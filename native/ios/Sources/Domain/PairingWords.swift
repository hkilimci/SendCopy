import Foundation

/// The four words of a pairing code, one for each box.
public struct PairingWords: Equatable, Sendable {
    public static let count = 4

    public private(set) var words: [String]

    public init(_ words: [String] = Array(repeating: "", count: count)) { self.words = words }

    /// Nil when `text` is not a pairing code.
    public init?(parsing text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split { $0.isWhitespace || $0 == "-" }
        guard words.count == Self.count, words.allSatisfy({ $0.allSatisfy(\.isLetter) }) else { return nil }
        self.words = words.map(String.init)
    }

    public var code: String { words.joined(separator: "-") }
    public var isComplete: Bool { !words.contains("") }

    /// Puts typed or pasted text into a box. A space or hyphen ends a word, and the rest goes into the next boxes.
    /// Returns the box for the next word, or nil while the user still types this one.
    public mutating func type(_ text: String, in box: Int) -> Int? {
        let parts = text.lowercased().split(omittingEmptySubsequences: false) { !$0.isLetter }.map(String.init)
        let typed = parts.filter { !$0.isEmpty }
        guard parts.count > 1, !typed.isEmpty else {
            words[box] = typed.first ?? ""
            return nil
        }
        // A complete code fills all boxes, wherever it was pasted.
        let first = typed.count >= Self.count ? 0 : box
        let end = min(first + typed.count, Self.count)
        for (word, box) in zip(typed, first..<end) { words[box] = word }
        return min(parts.last == "" ? end : end - 1, Self.count - 1)
    }
}
