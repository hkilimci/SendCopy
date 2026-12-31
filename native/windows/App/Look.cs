using System.Runtime.CompilerServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using SendCopy.Domain;
using SendCopy.Presentation;
using Windows.Storage.Streams;

namespace SendCopy.App;

/// Icons, pictures and small dialogs that several views use.
public static class Look
{
    private const int ThumbnailHeight = 72;
    /// Pixels for each module of a QR code, and the empty modules around it that a scanner needs.
    private const int ModulePixels = 8, QuietZone = 4;
    private static readonly ConditionalWeakTable<ClipEntry, BitmapImage> Thumbnails = [];
    private static bool _isAsking;

    /// Icon of the Segoe Fluent Icons font.
    public static string Glyph(ClipEntry entry) => entry.Kind switch
    {
        ClipKind.Image => "\uEB9F",
        ClipKind.File => "\uE8A5",
        ClipKind.RichText => "\uE8D2",
        _ => "\uE8E4",
    };

    public static string PinGlyph(bool isPinned) => isPinned ? "\uE841" : "\uE718";
    public static string DirectionGlyph(bool isSending) => isSending ? "\uE898" : "\uE896";
    public static string PauseGlyph(bool isPaused) => isPaused ? "\uE768" : "\uE769";

    /// Null when the item is no image.
    public static ImageSource? Thumbnail(ClipEntry entry)
    {
        if (entry.Part(ClipFormat.Png)?.Data is not { } png || !PngImage.IsSafe(png)) return null;
        return Thumbnails.GetValue(entry, _ => Decode(png, ThumbnailHeight));
    }

    /// A height of 0 keeps the size of the image.
    public static BitmapImage Decode(byte[] png, int height = 0)
    {
        var image = new BitmapImage { DecodePixelHeight = height };
        Load();
        return image;

        async void Load()
        {
            using var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(png.AsBuffer());
            stream.Seek(0);
            // A damaged image stays empty.
            try { await image.SetSourceAsync(stream); }
            catch (Exception) { }
        }
    }

    /// The QR code for a phone. Always dark on white, because some scanners read nothing else. Null when there is no text.
    public static ImageSource? QrPicture(string text)
    {
        if (text.Length == 0 || QrCode.Of(text) is not { } code) return null;
        var side = (code.Size + 2 * QuietZone) * ModulePixels;
        var pixels = new byte[side * side * 4];
        for (var y = 0; y < side; y++)
            for (var x = 0; x < side; x++)
            {
                var (column, row) = (x / ModulePixels - QuietZone, y / ModulePixels - QuietZone);
                var isDark = column >= 0 && column < code.Size && row >= 0 && row < code.Size && code[column, row];
                pixels.AsSpan((y * side + x) * 4, 3).Fill(isDark ? (byte)0 : (byte)255);
                pixels[(y * side + x) * 4 + 3] = 255;
            }
        var picture = new WriteableBitmap(side, side);
        pixels.CopyTo(picture.PixelBuffer);
        return picture;
    }

    public static Visibility VisibleWhen(bool one, bool other) => one || other ? Visibility.Visible : Visibility.Collapsed;

    /// Asks before something is lost. True when the user agrees.
    public static async Task<bool> ConfirmAsync(FrameworkElement owner, string title, string text, string action)
    {
        var dialog = new ContentDialog
        {
            Title = title, Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = action, CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close,
        };
        return await ShowAsync(owner, dialog) == ContentDialogResult.Primary;
    }

    /// Shows a dialog over the window of `owner` until it closes.
    public static async Task<ContentDialogResult> ShowAsync(FrameworkElement owner, ContentDialog dialog)
    {
        // WinUI fails when a second dialog opens, for example one in the panel and one in the main window.
        if (_isAsking) return ContentDialogResult.None;
        (dialog.XamlRoot, dialog.RequestedTheme) = (owner.XamlRoot, owner.ActualTheme);
        _isAsking = true;
        try { return await dialog.ShowAsync(); }
        finally { _isAsking = false; }
    }

    /// Fills a menu with the devices that can receive this item now.
    public static void FillSendMenu(IList<MenuFlyoutItemBase> menu, ClipEntry entry)
    {
        var model = App.Model;
        menu.Clear();
        var route = TransferRoute.Paired;
        foreach (var peer in model.Receivers)
        {
            // The group comes first.
            if (peer.Route != route) menu.Add(new MenuFlyoutItem { Text = "Known devices", IsEnabled = false });
            route = peer.Route;
            menu.Add(Item(peer.Name, () => _ = model.SendAsync(entry, peer)));
        }
        if (menu.Count == 0) menu.Add(new MenuFlyoutItem { Text = "No other device is online", IsEnabled = false });
        menu.Add(new MenuFlyoutSeparator());
        var share = Item("Send with one-time code", () =>
        {
            App.ShowMain(Section.Transfers);
            _ = model.Transfers.ShareAsync(entry);
        });
        share.IsEnabled = model.Transfers.CanShare && entry.Files.Count <= 1;
        menu.Add(share);
    }

    public static MenuFlyoutItem Item(string text, Action run)
    {
        var item = new MenuFlyoutItem { Text = text };
        item.Click += (_, _) => run();
        return item;
    }
}
