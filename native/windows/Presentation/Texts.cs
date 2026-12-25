using System.Globalization;
using SendCopy.Domain;

namespace SendCopy.Presentation;

/// Short texts for values.
public static class Texts
{
    public static string Size(long bytes) => bytes switch
    {
        < 1024 => $"{bytes} bytes",
        < 1024 * 1024 => $"{bytes / 1024.0:0.#} KB",
        < 1024 * 1024 * 1024 => $"{bytes / (1024.0 * 1024):0.#} MB",
        _ => $"{bytes / (1024.0 * 1024 * 1024):0.##} GB",
    };

    /// What a preview says about a file.
    public static string File(long bytes, DateTime changed) => $"{Size(bytes)} · {changed:g}";

    /// The date only when it is not today.
    public static string Moment(DateTimeOffset moment, DateTimeOffset now) => moment.ToString(moment.Date == now.Date ? "t" : "g");

    /// For example `January 14`. The relay counts its days in UTC.
    public static string Day(DateTimeOffset moment) => moment.UtcDateTime.ToString("MMMM d", CultureInfo.InvariantCulture);

    /// Changes at most once a minute.
    public static string Age(TimeSpan age) => age switch
    {
        { TotalMinutes: < 1 } => "now",
        { TotalHours: < 1 } => $"{(int)age.TotalMinutes} min",
        { TotalDays: < 1 } => $"{(int)age.TotalHours} hr",
        { TotalDays: < 2 } => "1 day",
        _ => $"{(int)age.TotalDays} days",
    };

    public static string Kind(ClipKind kind) => kind == ClipKind.RichText ? "Rich text" : kind.ToString();

    public static string Platform(string platform) => platform.ToLowerInvariant() switch
    {
        "windows" => "Windows", "macos" => "macOS", "ios" => "iOS", "android" => "Android", "linux" => "Linux", "" => "Device", _ => platform,
    };

    public static string KeepDays(int days) => days switch { 0 => "No time limit", 1 => "1 day", _ => $"{days} days" };
}
