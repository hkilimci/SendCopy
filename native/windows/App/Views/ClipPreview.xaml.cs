using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using SendCopy.Domain;
using SendCopy.Presentation;
using Windows.Storage;
using Windows.Storage.FileProperties;

namespace SendCopy.App.Views;

/// Shows the content of one item. Formatted text is shown as plain text, because it can come from another device.
public sealed partial class ClipPreview : UserControl
{
    /// A text box becomes very slow with more.
    private const int MaxCharacters = 100_000;
    /// Free space around a picture.
    private const double PictureSpace = 16;
    private const uint FilePictureSize = 480;

    private (double Width, double Height) _pictureSize;
    private IReadOnlyList<string> _files = [];
    /// Changes with each shown file, so that a slow answer about an earlier one is ignored.
    private int _fileNumber;

    public static readonly DependencyProperty RowProperty =
        DependencyProperty.Register(nameof(Row), typeof(ClipRow), typeof(ClipPreview), new(null, (view, _) => ((ClipPreview)view).Show()));

    public ClipPreview()
    {
        InitializeComponent();
        Show();
    }

    public ClipRow? Row
    {
        get => (ClipRow?)GetValue(RowProperty);
        set => SetValue(RowProperty, value);
    }

    private void Show()
    {
        var entry = Row?.Entry;
        var png = entry?.Part(ClipFormat.Png)?.Data is { } data && PngImage.IsSafe(data) ? data : null;
        FrameworkElement shown = entry is null ? EmptyView : entry.Files.Count > 0 ? FileView : png is not null ? ImageView : TextView;
        foreach (var view in new FrameworkElement[] { TextView, ImageView, FileView, EmptyView }) view.Visibility = view == shown ? Visibility.Visible : Visibility.Collapsed;
        // Large content must not stay in a hidden view.
        TextView.Text = shown == TextView ? TextOf(entry!) : "";
        Picture.Source = png is null ? null : Look.Decode(png);
        _pictureSize = png is null ? default : PngImage.Size(png);
        FitPicture();
        ShowFiles(shown == FileView ? entry!.Files : []);
    }

    private void FitPicture()
    {
        if (_pictureSize.Width == 0) return;
        // A pixel of the picture is a pixel of the screen, also when Windows makes everything larger.
        var scale = XamlRoot?.RasterizationScale ?? 1;
        (Picture.Width, Picture.Height) = PictureZoom.Fit(_pictureSize.Width / scale, _pictureSize.Height / scale, ImageView.ActualWidth - 2 * PictureSpace, ImageView.ActualHeight - 2 * PictureSpace);
        ImageView.ChangeView(0, 0, 1, true);
    }

    private void OnImageViewSizeChanged(object sender, SizeChangedEventArgs e) => FitPicture();

    private void OnPictureDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        var zoom = PictureZoom.Toggle(ImageView.ZoomFactor, _pictureSize.Width / XamlRoot.RasterizationScale, Picture.Width);
        // The point under the mouse moves to the middle.
        var point = e.GetPosition(Picture);
        ImageView.ChangeView(point.X * zoom - ImageView.ViewportWidth / 2, point.Y * zoom - ImageView.ViewportHeight / 2, zoom);
    }

    private void ShowFiles(IReadOnlyList<string> files)
    {
        _files = files;
        FileChoice.Visibility = files.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
        FileChoice.ItemsSource = files.Select(Path.GetFileName).ToList();
        // Without a choice this also removes the last picture.
        if (files.Count > 0) FileChoice.SelectedIndex = 0;
        else _ = ShowFileAsync(null);
    }

    private void OnFileChosen(object sender, SelectionChangedEventArgs e)
    {
        if (FileChoice.SelectedIndex >= 0 && FileChoice.SelectedIndex < _files.Count) _ = ShowFileAsync(_files[FileChoice.SelectedIndex]);
    }

    private async Task ShowFileAsync(string? path)
    {
        var number = ++_fileNumber;
        (FilePicture.Source, FileName.Text, FileDetail.Text, FilePath.Text) = (null, Path.GetFileName(path) ?? "", "", path ?? "");
        if (path is null) return;
        // A network drive can take long to answer.
        var (detail, isFolder) = await Task.Run(() => Describe(path));
        if (number != _fileNumber) return;
        FileDetail.Text = detail ?? "This file was moved or deleted.";
        if (detail is null) return;
        try
        {
            IStorageItemProperties item = isFolder ? await StorageFolder.GetFolderFromPathAsync(path) : await StorageFile.GetFileFromPathAsync(path);
            using var picture = await item.GetThumbnailAsync(ThumbnailMode.SingleItem, FilePictureSize);
            if (picture is null || number != _fileNumber) return;
            var image = new BitmapImage();
            await image.SetSourceAsync(picture);
            if (number == _fileNumber) FilePicture.Source = image;
        }
        // Not every place has pictures of its files. The name and the size are then enough.
        catch (Exception) { }
    }

    /// Null when there is no such file or folder.
    private static (string? Detail, bool IsFolder) Describe(string path)
    {
        try
        {
            if (Directory.Exists(path)) return ("Folder", true);
            var file = new FileInfo(path);
            return (file.Exists ? Texts.File(file.Length, file.LastWriteTime) : null, false);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return (null, false); }
    }

    private static string TextOf(ClipEntry entry)
    {
        if (entry.Part(ClipFormat.Text)?.Data is not { } data) return "This item has no plain text.";
        // No character has more than four bytes.
        var text = Encoding.UTF8.GetString(data, 0, Math.Min(data.Length, MaxCharacters * 4));
        return text.Length <= MaxCharacters ? text : text[..MaxCharacters] + "\n\n… The preview ends here. Copy and send use the complete text.";
    }
}
