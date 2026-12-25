using System.Collections.Frozen;
using System.Globalization;

namespace SendCopy.Domain;

/// Names on this PC for files that another device named. The other device is not trusted.
public static class ReceivedFile
{
    private const string Fallback = "Received file";
    /// Windows allows 255. The rest is for a number.
    private const int MaxLength = 240;
    private const int MaxExtension = 32;

    private static readonly FrozenSet<string> Devices = new[] { "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }
        .Concat("123456789¹²³".SelectMany(n => new[] { $"COM{n}", $"LPT{n}" })).ToFrozenSet(StringComparer.OrdinalIgnoreCase);

    /// Returns a name that stays in its folder and that Windows stores as one normal file.
    public static string SafeName(string name)
    {
        name = name[(name.LastIndexOfAny(['/', '\\']) + 1)..];
        // A colon would write to a hidden alternate data stream.
        name = string.Concat(name.Where(c => !IsInvisible(c)).Select(c => "<>:\"|?*".Contains(c) ? '_' : c));
        // Windows drops dots and spaces at the end, so the file would get another name than expected.
        name = name.TrimStart().TrimEnd(' ', '.', '\u00A0');
        if (name.Length == 0) return Fallback;
        if (Devices.Contains(name.Split('.')[0].TrimEnd())) name = "_" + name;
        if (name.Length <= MaxLength) return name;
        var (stem, extension) = Split(name);
        var length = MaxLength - extension.Length;
        if (char.IsHighSurrogate(stem[length - 1])) length--;
        return stem[..length].TrimEnd(' ', '.') + extension;
    }

    /// Free path in `folder` for a name from another device.
    public static string Destination(string name, string folder, Predicate<string> isTaken)
    {
        var safe = SafeName(name);
        var (stem, extension) = Split(safe);
        var path = Path.Combine(folder, safe);
        for (var n = 2; isTaken(path); n++) path = Path.Combine(folder, $"{stem} ({n}){extension}");
        return path;
    }

    private static (string Stem, string Extension) Split(string name)
    {
        var dot = name.LastIndexOf('.');
        return dot > 0 && name.Length - dot <= MaxExtension ? (name[..dot], name[dot..]) : (name, "");
    }

    /// Control characters, and direction marks that make "exe" look like another extension.
    private static bool IsInvisible(char c) =>
        char.IsControl(c) || c is '\u200E' or '\u200F' or '\u061C' or (>= '\u202A' and <= '\u202E') or (>= '\u2066' and <= '\u2069')
        || CharUnicodeInfo.GetUnicodeCategory(c) is UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator;
}
