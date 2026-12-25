/// Decides which copied text goes to the group by itself. A text never goes back to the group that it came from.
public struct GroupText: Sendable {
    /// The relay takes messages of up to 512 KB.
    private static let maxBytes = 400_000

    private var last: String?

    public init() {}

    /// The text of an item that the user just copied, if the group should get it.
    public mutating func next(_ text: String?) -> String? {
        guard let text, text.contains(where: { !$0.isWhitespace }), text != last, Self.messageSize(text) <= Self.maxBytes else { return nil }
        last = text
        return text
    }

    /// The group did not get this text, so the user can copy it again.
    public mutating func failed(_ text: String) { if text == last { last = nil } }

    public mutating func received(_ text: String?) { if let text { last = text } }

    /// A quote or a line break takes more space in a message than in the text.
    private static func messageSize(_ text: String) -> Int {
        text.utf8.reduce(0) { size, byte in
            switch byte {
            case 0..<32: size + 6
            case UInt8(ascii: "\""), UInt8(ascii: "\\"): size + 2
            default: size + 1
            }
        }
    }
}
