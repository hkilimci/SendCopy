using System.Buffers.Text;
using System.Text;

namespace SendCopy.Platform;

/// Windows puts a header with byte positions before copied HTML. Other systems use the HTML alone, so SendCopy stores it that way.
internal static class ClipboardHtml
{
    private const string FragmentStart = "<!--StartFragment-->", FragmentEnd = "<!--EndFragment-->";

    /// The HTML without its header. Null when the header is not valid.
    /// This also drops the address of the page that the content came from.
    public static byte[]? Unwrap(ReadOnlySpan<byte> data)
    {
        var (start, end) = (Position(data, "StartHTML:"u8), Position(data, "EndHTML:"u8));
        // The two are -1 when the source gives only the fragment.
        if (start < 0 || end < 0) (start, end) = (Position(data, "StartFragment:"u8), Position(data, "EndFragment:"u8));
        return start > 0 && end > start && end <= data.Length ? data[start..end].ToArray() : null;
    }

    public static byte[] Wrap(ReadOnlySpan<byte> html)
    {
        var text = Encoding.UTF8.GetString(html);
        if (!text.Contains(FragmentStart, StringComparison.Ordinal) || !text.Contains(FragmentEnd, StringComparison.Ordinal)) text = MarkFragment(text);
        var header = Header(0, 0, 0, 0).Length;
        int Offset(int index) => header + Encoding.UTF8.GetByteCount(text.AsSpan(0, index));
        return Encoding.UTF8.GetBytes(Header(header, Offset(text.Length),
            Offset(text.IndexOf(FragmentStart, StringComparison.Ordinal) + FragmentStart.Length), Offset(text.LastIndexOf(FragmentEnd, StringComparison.Ordinal))) + text);
    }

    /// Marks the content of the body. That is the part that the other app pastes.
    private static string MarkFragment(string html)
    {
        var body = html.IndexOf("<body", StringComparison.OrdinalIgnoreCase);
        var start = body < 0 ? -1 : html.IndexOf('>', body) + 1;
        if (start <= 0) return $"<html><body>{FragmentStart}{html}{FragmentEnd}</body></html>";
        var end = html.LastIndexOf("</body", StringComparison.OrdinalIgnoreCase);
        if (end < start) end = html.Length;
        return html[..start] + FragmentStart + html[start..end] + FragmentEnd + html[end..];
    }

    /// Always has the same length.
    private static string Header(int start, int end, int fragmentStart, int fragmentEnd) =>
        $"Version:0.9\r\nStartHTML:{start:D10}\r\nEndHTML:{end:D10}\r\nStartFragment:{fragmentStart:D10}\r\nEndFragment:{fragmentEnd:D10}\r\n";

    private static int Position(ReadOnlySpan<byte> data, ReadOnlySpan<byte> field)
    {
        var at = data.IndexOf(field);
        return at >= 0 && Utf8Parser.TryParse(data[(at + field.Length)..], out int value, out _) ? value : -1;
    }
}
