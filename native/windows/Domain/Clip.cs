using System.Text;

namespace SendCopy.Domain;

public enum ClipFormat { Text, Rtf, Html, Png }

public enum ClipKind { Text, RichText, Image, File }

/// One representation of copied content. Two parts are equal when their bytes are equal.
public sealed record ClipPart(ClipFormat Format, byte[] Data)
{
    public bool Equals(ClipPart? other) =>
        other is not null && Format == other.Format && Data.AsSpan().SequenceEqual(other.Data);

    public override int GetHashCode() => HashCode.Combine(Format, Data.Length);
}

/// One copied item. It holds either content in one or more formats, or file paths.
public sealed class ClipEntry
{
    public const int MaxPictureText = 10_000;
    private const int PreviewBytes = 4096;
    private const int TitleLength = 180;

    public Guid Id { get; }
    public DateTimeOffset Created { get; }
    /// Name of the device where the content was copied.
    public string Origin { get; }
    public IReadOnlyList<ClipPart> Parts { get; }
    public IReadOnlyList<string> Files { get; }
    public ClipKind Kind { get; }
    /// Derived once, because lists read these on every redraw and keystroke.
    public string Title { get; }
    public long Size { get; }
    /// The text in the picture, for the search alone. Null until the picture was read, and empty when it has none.
    public string? PictureText { get; private init; }
    private string PictureSearchText { get; init; } = "";
    private readonly string _searchText;

    /// Restores a saved entry. Use `Content` or `FileList` for new ones.
    public ClipEntry(Guid id, DateTimeOffset created, string origin, IReadOnlyList<ClipPart> parts, IReadOnlyList<string> files)
    {
        if (parts.Count == 0 == (files.Count == 0)) throw new ArgumentException("An entry holds either content or files.");
        if (parts.DistinctBy(p => p.Format).Count() != parts.Count) throw new ArgumentException("A format can occur only once.");
        (Id, Created, Origin, Parts, Files) = (id, created, origin, parts, files);
        Size = parts.Sum(p => (long)p.Data.Length);
        Kind = files.Count > 0 ? ClipKind.File
            : Has(ClipFormat.Png) ? ClipKind.Image
            : Has(ClipFormat.Rtf) || Has(ClipFormat.Html) ? ClipKind.RichText
            : ClipKind.Text;
        var text = files.Count > 0 ? string.Join(", ", files.Select(Path.GetFileName)) : LeadingText();
        Title = Shorten(text.TrimStart(), TitleLength) is { Length: > 0 } title ? title : Kind == ClipKind.Image ? "Clipboard image" : "Text";
        _searchText = SearchText.Fold($"{(text.Length > 0 ? text : Title)}\n{origin}");
    }

    public static ClipEntry Content(IReadOnlyList<ClipPart> parts, string origin, DateTimeOffset now) => new(Guid.NewGuid(), now, origin, parts, []);
    public static ClipEntry FileList(IReadOnlyList<string> files, string origin, DateTimeOffset now) => new(Guid.NewGuid(), now, origin, [], files);

    public ClipPart? Part(ClipFormat format) => Parts.FirstOrDefault(p => p.Format == format);

    /// Copy without formatting. Null when there is no text.
    public ClipEntry? PlainText(DateTimeOffset now) => Part(ClipFormat.Text) is { } text ? Content([text], Origin, now) : null;

    public bool HasSameContent(ClipEntry other) => Parts.SequenceEqual(other.Parts) && Files.SequenceEqual(other.Files);

    /// True for a picture whose text the search does not know yet.
    public bool NeedsReading => Kind == ClipKind.Image && PictureText is null;

    public ClipEntry WithPictureText(string? text) => text is null ? this : new(Id, Created, Origin, Parts, Files)
    {
        PictureText = Shorten(text, MaxPictureText),
        PictureSearchText = SearchText.Fold(Shorten(text, MaxPictureText)),
    };

    /// `folded` comes from `SearchText.Fold`.
    internal bool Matches(string folded) =>
        _searchText.Contains(folded, StringComparison.Ordinal) || PictureSearchText.Contains(folded, StringComparison.Ordinal);

    private bool Has(ClipFormat format) => Part(format) is not null;

    /// Start of the text, without decoding a large item completely.
    private string LeadingText()
    {
        if (Part(ClipFormat.Text)?.Data is not { } data) return "";
        var end = Math.Min(data.Length, PreviewBytes);
        // Do not cut a character in half: step back over UTF-8 continuation bytes.
        if (end < data.Length) while (end > 0 && (data[end] & 0xC0) == 0x80) end--;
        return Encoding.UTF8.GetString(data, 0, end);
    }

    private static string Shorten(string text, int length)
    {
        if (text.Length <= length) return text;
        return text[..(char.IsHighSurrogate(text[length - 1]) ? length - 1 : length)];
    }
}

internal static class SearchText
{
    /// Ignores case. The Turkish letters İ, I, ı and i are equal, because an
    /// invariant or a Turkish comparison alone each misses some of them.
    public static string Fold(string text) => text.ToLowerInvariant().Replace('İ', 'i').Replace('ı', 'i');
}
