using System.Collections.Immutable;

namespace SendCopy.Domain;

/// The four words of a pairing code, one for each box.
public sealed class PairingWords
{
    public const int Count = 4;
    public static readonly PairingWords Empty = new([.. Enumerable.Repeat("", Count)]);

    public ImmutableArray<string> Words { get; }
    public string Code => string.Join('-', Words);
    public bool IsComplete => Words.All(word => word.Length > 0);

    private PairingWords(ImmutableArray<string> words) => Words = words;

    /// Puts typed or pasted text into a box. A space or hyphen ends a word, and the rest goes into the next boxes.
    /// `Next` is the box for the next word, or null while the user still types this one.
    public (PairingWords Words, int? Next) Typed(string text, int box)
    {
        string[] parts = Split(text);
        if (parts.Length == 1) return (With(box, parts), null);
        string[] typed = [.. parts.Where(part => part.Length > 0)];
        if (typed.Length == 0) return (With(box, [""]), null);
        // A complete code fills all boxes, wherever it was pasted.
        var first = typed.Length >= Count ? 0 : box;
        var last = Math.Min(first + typed.Length, Count) - 1;
        return (With(first, typed), Math.Min(parts[^1].Length == 0 ? last + 1 : last, Count - 1));
    }

    private PairingWords With(int first, string[] typed) =>
        new([.. Words.Select((word, i) => i >= first && i < first + typed.Length ? typed[i - first] : word)]);

    /// Splits at every character that is not a letter.
    private static string[] Split(string text) =>
        string.Concat(text.ToLowerInvariant().Select(c => char.IsLetter(c) ? c : ' ')).Split(' ');
}
