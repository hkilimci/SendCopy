using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using SendCopy.Domain;
using SendCopy.Session;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;

namespace SendCopy.Platform;

/// Reads the text in pictures with the recognition of Windows. An engine knows only the letters of its own
/// language, so each language reads the picture once.
public sealed class PictureReader : IPictureReader
{
    private const string Turkish = "tr", English = "en";

    public IReadOnlyCollection<string> Languages => Installed() is { Count: > 0 } installed
        ? Choose(installed, OcrEngine.TryCreateFromUserProfileLanguages()?.RecognizerLanguage.LanguageTag)
        : [];

    /// The user can add Turkish in the settings of Windows. Without it, the letters ğ, ı and ş are not found.
    public static bool IsTurkishMissing => !Installed().Any(tag => Primary(tag) == Turkish);

    public string? Read(byte[] png)
    {
        if (!PngImage.IsSafe(png)) return "";
        OcrEngine[] engines = [.. Languages.Select(tag => OcrEngine.TryCreateFromLanguage(new Language(tag))).OfType<OcrEngine>()];
        if (engines.Length == 0) return null;
        int width, height;
        byte[] pixels;
        try { (width, height, pixels) = ClipboardImage.DecodeAsync(BitmapDecoder.PngDecoderId, png).GetAwaiter().GetResult(); }
        // A damaged picture stays damaged.
        catch (COMException) { return ""; }

        var side = (int)Math.Min(PictureParts.Side, OcrEngine.MaxImageDimension);
        var lines = new List<string>();
        foreach (var engine in engines)
            foreach (var y in PictureParts.Starts(height, side))
                foreach (var x in PictureParts.Starts(width, side))
                {
                    var (partWidth, partHeight) = (Math.Min(side, width - x), Math.Min(side, height - y));
                    var part = ClipboardImage.Part(width, pixels, x, y, partWidth, partHeight);
                    using var bitmap = SoftwareBitmap.CreateCopyFromBuffer(part.AsBuffer(), BitmapPixelFormat.Bgra8, partWidth, partHeight);
                    lines.AddRange(engine.RecognizeAsync(bitmap).AsTask().GetAwaiter().GetResult().Lines.Select(line => line.Text));
                }
        return PictureParts.Join(lines);
    }

    /// Turkish, the language of the user, and English, because it is on most screens. Only installed ones, and each once.
    internal static IReadOnlyCollection<string> Choose(IReadOnlyCollection<string> installed, string? user) =>
        [.. new[] { Turkish, user, English }.OfType<string>()
            .Select(wanted => installed.FirstOrDefault(tag => tag == wanted) ?? installed.FirstOrDefault(tag => Primary(tag) == Primary(wanted)))
            .OfType<string>().DistinctBy(Primary)];

    private static IReadOnlyCollection<string> Installed()
    {
        try { return [.. OcrEngine.AvailableRecognizerLanguages.Select(language => language.LanguageTag)]; }
        // The app must also start on an edition of Windows without this part.
        catch (Exception) { return []; }
    }

    /// The language without its region, for example `tr` of `tr-TR`.
    private static string Primary(string tag) => tag.Split('-')[0].ToLowerInvariant();
}
