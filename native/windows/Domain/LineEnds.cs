namespace SendCopy.Domain;

/// Windows ends a line with CR LF, and all other platforms with LF. Text has LF on its way between devices.
/// Text that was copied on this PC stays as it is, because an app can depend on its line ends.
public static class LineEnds
{
    private const byte Cr = (byte)'\r', Lf = (byte)'\n';

    /// UTF-8 text for another device.
    public static byte[] ToPortable(byte[] text)
    {
        if (text.AsSpan().IndexOf("\r\n"u8) < 0) return text;
        var result = new List<byte>(text.Length);
        for (var i = 0; i < text.Length; i++) if (text[i] != Cr || i + 1 == text.Length || text[i + 1] != Lf) result.Add(text[i]);
        return [.. result];
    }

    /// UTF-8 text from another device. No other character contains these bytes.
    public static byte[] ToWindows(byte[] text)
    {
        if (!text.AsSpan().Contains(Lf)) return text;
        var result = new List<byte>(text.Length + text.Length / 16);
        for (var i = 0; i < text.Length; i++)
        {
            if (text[i] == Lf && (i == 0 || text[i - 1] != Cr)) result.Add(Cr);
            result.Add(text[i]);
        }
        return [.. result];
    }
}
