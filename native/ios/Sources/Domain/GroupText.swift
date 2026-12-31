/// Decides which copied text goes to the group by itself. A text never goes back to the group that it came from.
public struct GroupText: Sendable {
    /// The limit of the core.
    private static let maxBytes = 400_000

    private var last: String?

    public init() {}

    /// The text of an item that the user just copied, if the group should get it.
    public mutating func next(_ text: String?) -> String? {
        guard let text, text.contains(where: { !$0.isWhitespace }), text != last, text.utf8.count <= Self.maxBytes else { return nil }
        last = text
        return text
    }

    /// The group did not get this text, so the user can copy it again.
    public mutating func failed(_ text: String) { if text == last { last = nil } }

    public mutating func received(_ text: String?) { if let text { last = text } }
}
