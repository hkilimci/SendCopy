namespace SendCopy.Domain;

/// Cuts a picture into parts for the recognition of its text. A recognizer makes a large picture smaller,
/// and then it misses text of a normal size, for example in a long screenshot.
public static class PictureParts
{
    public const int Side = 1280;
    /// Higher than a line of text, so that each line is complete in one of two parts.
    private const int Overlap = 160;

    /// Where the parts of one direction begin. The last one ends at the edge.
    public static IReadOnlyList<int> Starts(int length, int side = Side)
    {
        if (length <= side) return [0];
        var step = side - Overlap;
        var count = (length - Overlap + step - 1) / step;
        return [.. Enumerable.Range(0, count).Select(i => (int)((long)i * (length - side) / (count - 1)))];
    }

    /// Neighbours share the lines of their overlap, so each line stays only once.
    public static string Join(IEnumerable<string> texts) =>
        string.Join('\n', texts.SelectMany(text => text.Split(['\r', '\n'])).Where(line => !string.IsNullOrWhiteSpace(line)).Distinct());
}
