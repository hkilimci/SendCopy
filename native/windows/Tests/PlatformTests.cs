using System.Buffers.Binary;
using System.Text;
using SendCopy.Domain;
using SendCopy.Platform;
using SendCopy.Presentation;
using Xunit;

/// Conversions between SendCopy and the clipboard formats of Windows. They need no Windows.
public class ClipboardFormatTests
{
    private static string Cut(string text, string field)
    {
        var bytes = Encoding.UTF8.GetBytes(text);
        int Position(string name) => int.Parse(text.Split(name + ":")[1].Split('\r')[0]);
        return Encoding.UTF8.GetString(bytes[Position("Start" + field)..Position("End" + field)]);
    }

    [Theory]
    [InlineData("<b>ığüş €</b>", "<b>ığüş €</b>")]
    [InlineData("<html><head><title>ş</title></head><BODY class=x><i>a</i></BODY></html>", "<i>a</i>")]
    [InlineData("<body>open", "open")]
    [InlineData("<html><body>x<!--StartFragment-->y<!--EndFragment-->z</body></html>", "y")]
    public void Html_gets_a_header_with_byte_positions(string html, string fragment)
    {
        var wrapped = ClipboardHtml.Wrap(Encoding.UTF8.GetBytes(html));
        var text = Encoding.UTF8.GetString(wrapped);
        Assert.Equal(fragment, Cut(text, "Fragment"));
        Assert.StartsWith("<", Cut(text, "HTML"));
        Assert.Equal(Cut(text, "HTML"), Encoding.UTF8.GetString(ClipboardHtml.Unwrap([.. wrapped, 0])!));
    }

    [Fact]
    public void Html_loses_its_source_address()
    {
        const string header = "Version:0.9\r\nStartHTML:-1\r\nEndHTML:-1\r\nStartFragment:0000000124\r\nEndFragment:0000000132\r\nSourceURL:https://secret.example/\r\n";
        var html = Encoding.UTF8.GetBytes(header.PadRight(124) + "<b>a</b>");
        Assert.Equal("<b>a</b>", Encoding.UTF8.GetString(ClipboardHtml.Unwrap(html)!));
    }

    [Theory]
    [InlineData("")]
    [InlineData("<b>no header</b>")]
    [InlineData("StartHTML:5\r\nEndHTML:999\r\n")]
    [InlineData("StartHTML:9\r\nEndHTML:3\r\nStartFragment:x\r\n")]
    public void Html_with_a_wrong_header_is_ignored(string data) => Assert.Null(ClipboardHtml.Unwrap(Encoding.UTF8.GetBytes(data)));

    private static byte[] Bitmap(int width, int height, short bits, int compression, int extra)
    {
        var dib = new byte[40 + extra];
        BinaryPrimitives.WriteInt32LittleEndian(dib, 40);
        BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(4), width);
        BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(8), height);
        BinaryPrimitives.WriteInt16LittleEndian(dib.AsSpan(14), bits);
        BinaryPrimitives.WriteInt32LittleEndian(dib.AsSpan(16), compression);
        return dib;
    }

    [Theory]
    [InlineData(32, 0, 54)]
    [InlineData(32, 3, 66)] // Three color masks.
    [InlineData(8, 0, 54 + 1024)] // A palette of 256 colors.
    [InlineData(1, 0, 54 + 8)]
    public void Bitmap_file_points_to_its_pixels(short bits, int compression, int pixels)
    {
        var file = ClipboardImage.BitmapFile(Bitmap(2, -2, bits, compression, 2048))!;
        Assert.Equal("BM", Encoding.ASCII.GetString(file, 0, 2));
        Assert.Equal((file.Length, pixels), (BinaryPrimitives.ReadInt32LittleEndian(file.AsSpan(2)), BinaryPrimitives.ReadInt32LittleEndian(file.AsSpan(10))));
    }

    [Fact]
    public void Damaged_or_huge_bitmap_is_ignored()
    {
        Assert.Null(ClipboardImage.BitmapFile(new byte[10]));
        Assert.Null(ClipboardImage.BitmapFile(Bitmap(0, 1, 32, 0, 64)));
        Assert.Null(ClipboardImage.BitmapFile(Bitmap(9000, 1, 32, 0, 64)));
        Assert.Null(ClipboardImage.BitmapFile(Bitmap(1, int.MinValue, 32, 0, 64)));
        Assert.Null(ClipboardImage.BitmapFile(Bitmap(2, 2, 8, 0, 100)));
    }

    [Fact]
    public void Bitmap_starts_with_the_bottom_row_on_white()
    {
        // Top: opaque blue. Bottom: invisible.
        var dib = ClipboardImage.Dib(1, 2, [255, 0, 0, 255, 9, 9, 9, 0]);
        Assert.Equal(new byte[] { 255, 255, 255, 255, 255, 0, 0, 255 }, dib[40..]);
        Assert.NotNull(ClipboardImage.BitmapFile(dib));
    }

    [Fact]
    public void Image_with_a_huge_size_is_not_safe()
    {
        static byte[] Png(uint width, uint height)
        {
            var data = new byte[24];
            new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A }.CopyTo(data, 0);
            BinaryPrimitives.WriteUInt32BigEndian(data.AsSpan(16), width);
            BinaryPrimitives.WriteUInt32BigEndian(data.AsSpan(20), height);
            return data;
        }
        Assert.True(PngImage.IsSafe(Png(4000, 4000)));
        Assert.False(PngImage.IsSafe(Png(8000, 8000)));
        Assert.False(PngImage.IsSafe(Png(uint.MaxValue, 1)));
        Assert.False(PngImage.IsSafe(Png(1, 1).AsSpan(0, 20)));
        Assert.False(PngImage.IsSafe(new byte[24]));
    }
}

public class PictureReaderTests
{
    [Fact]
    public void Turkish_the_language_of_the_user_and_English_are_read()
    {
        Assert.Equal(["tr", "de-DE", "en-US"], PictureReader.Choose(["en-US", "de-DE", "fr-FR", "tr"], "de-DE"));
        Assert.Equal(["en-GB"], PictureReader.Choose(["en-US", "en-GB"], "en-GB"));
        Assert.Equal(["tr"], PictureReader.Choose(["tr"], "tr-TR"));
        Assert.Equal(["fr-FR"], PictureReader.Choose(["fr-FR"], "fr-FR"));
        Assert.Empty(PictureReader.Choose([], null));
    }

    [Fact]
    public void Part_of_an_image_is_opaque()
    {
        // 3 x 2 pixels. Each has its number as blue, and the last one is transparent.
        byte[] pixels = [1, 0, 0, 255, 2, 0, 0, 255, 3, 0, 0, 255, 4, 0, 0, 255, 5, 0, 0, 255, 6, 0, 0, 0];
        Assert.Equal([2, 0, 0, 255, 3, 0, 0, 255, 5, 0, 0, 255, 255, 255, 255, 255], ClipboardImage.Part(3, pixels, 1, 0, 2, 2));
        Assert.Equal(pixels[12..16], ClipboardImage.Part(3, pixels, 0, 1, 1, 1));
    }

    [Fact]
    public async Task Text_in_a_picture_is_found()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "Needs Windows.");
        var reader = new PictureReader();
        Assert.SkipWhen(reader.Languages.Count == 0, "Needs a language with text recognition.");
        // "Invoice number 4711" in black on white.
        var picture = Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAWgAAAA8BAAAAACrFpJdAAAFCklEQVR42u3YT2gjVRwH8O/kT9M2/RPwsIgsBg8riLA5rSCW5qxCe1IXhLTiYU82IqJ7SvS0e2oULPZii8ddpdmDl4bdBI8KJoInPaTsroItmG7abZo/M8/f77036eSPoU0jrPjmsJmdmfd7n/fvN28K8R88YNAGbdAGbdAGbdAGbdAGbdDnRjdzg57K5YeL/tvdwfdzxa4Lu1vqd7t4GnQBgx7DzHDopbGBtxu4LMQi5BGSVxZVRTZWnlh0qRtd1xXdf4LRMQ96nC9kVEVOdBToW1v/BvoYjHb+oqOAebrwEAr9GUaBHvYYjC5ItOpzq8KTQ6F/wdnQ9redt50fyp5c8I36bXU8tHevO+aPMjGUFXpPJx4nV1EndjujRAMuuoYpfhoBRtvAU6dHJ8PUxmCF1kdRrpKiqEeAV9w5/SkQ4BtfA37dFAfzdPUFPpml/6aDVP3dOPxbrRh8eUZ/L28L8XsEVoqfm4tiThU+wqsuuiSRcXzFFbUQ+OP06KUQGXFRVGWRtCWcGC+RlEI/4PNJIR63lw0bLqknbBd9hPfpwlSW/yG0D2qomxyZmurgObirOmvtumg5O0T8PUei/VtHZ0ADV+IYowXyLA9eSBzCd22RgRwrhktrQJlW+/NrEWxoNKw3opj2ouF7FxaC78DPA463ljmblRC8ESeiw41YUGUjkw2NbnBnCHFPSLSTF2dCP8PZhoqGeZCmKQOtCDtGUIpVp9bwMLb494FslkSvUBtDHegilfNXqHGMDvNwVUTcorlGzacCb/+plvwhEi666va4o0fhTOgNdRIPcrl5gQDd2UGC0Qcc+BizVZmcIiFdiY+HNeBFTwjxiBpM5coq4g5SDe4GkUZFFZBHxhIuehNbw6MtOtlHnoJwxRu2XNM16lWKtcOBnTc3dsDpIBnQlUwwxu9F0xgc8AzgQDIiNf9ItnQfRcddDVQi3EbH3JYMg6ZZSNg8g0UWFJMnQYs8FCuLin7wdi6XS1q6Eu7BTAd6gUd+RQWSeZrCHOI1KnQHG46avYIblnLRLdn0YdFBjeaaF4M0GeZloClGb+onN9VbF7qS6R50gtGrGj0uTTNVXSjlyMHjI+kTLromCw+LHtNoqoaj19Q6p95ktOpbmpjqKJ9U0ole8aIn5ESY3teFEq6KLo6tr3+Bp9dllYkRoEV0vE6dUOvX0xlrXR6iDzrZg1Y9PfsIV2WhfBvd1M2wZN35UaDT/gOq153TM4wuyDl9q5j1fut40Hyy1IMOqTnNE7hD1YFOW2IU6B2wsaWzh1yI+7I7EFbZ47vrnWg1uWM9aJ8ULKjscXSteDI9PqLjQ1z4WKXMUaAfI8qBvHla5ucGj/TlkyTVRgtOAE30oHkXU8JqXSYNSsdOx85cL8TI2EjQTbnLoEWX4hdantFNfhv/zG8x+eaZ6EJHaWQKfdAXKQCNftTKCztiiX5ou53xzocWEbmwqvBfX+bXNseK46U1WGXag1z4MqrfCifoNAIfoA8aV5e5/VkEby7RST90s50Gz4lOylK23OUlFPohn4f1r6/Shb7PiyrTgw7ww6tqf88n/dCNdpo+K7pEiTd5glZbanFMO8qX3f30J3KzLcTnxFvtyh5yQzdX4v20i64yevIO8KJQX1J4XfRF1/Xuy4OunQ79D4ez7fku2XO/XG6X+zz6a//vtV2dg+3tn8xfmAzaoA3aoA3aoA3aoA3aoA36f4T+GyMz6X92ukJcAAAAAElFTkSuQmCC");
        // Not on the thread of the test, because the reader waits for Windows.
        Assert.Contains("4711", await Task.Run(() => reader.Read(picture)));
        Assert.Equal("", await Task.Run(() => reader.Read([1, 2, 3])));
    }
}

/// The real clipboard, DPAPI, hotkey and tray. The classes share the clipboard, so they are one collection.
[Collection("Windows")]
public class PlatformTests : IDisposable
{
    /// The smallest useful image: 2 x 1 pixels, red and half transparent blue.
    private static readonly byte[] TwoPixels = Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR42mP4z8AAQg0AD3oDfmqBMeEAAAAASUVORK5CYII=");

    private readonly TempFolder _folder = new();
    public void Dispose() => _folder.Dispose();

    /// Runs on a thread with a Windows message loop, because Windows sends its messages there.
    private static Task OnWindows(Func<MessageWindow, Task> test)
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "Needs Windows.");
        return WindowsLoop.Run(async () =>
        {
            using var window = new MessageWindow("SendCopy.Test." + Guid.NewGuid());
            await test(window);
        });
    }

    private static Task RoundTrip(ClipEntry entry, Action<ClipEntry> check) => OnWindows(async window =>
    {
        using var clipboard = new SystemClipboard(window, () => true);
        await clipboard.WriteAsync(entry);
        check(await clipboard.ReadAsync() ?? throw new InvalidOperationException("Nothing was read."));
    });

    [Fact]
    public Task Text_formats_survive_the_clipboard() => RoundTrip(
        ClipEntry.Content([Make.Text("ığüş €\r\n🎉"), new(ClipFormat.Rtf, "{\\rtf1 a}"u8.ToArray()), new(ClipFormat.Html, "<body><b>ş</b></body>"u8.ToArray())], "PC", DateTimeOffset.UtcNow),
        read =>
        {
            Assert.Equal([ClipFormat.Text, ClipFormat.Rtf, ClipFormat.Html], read.Parts.Select(p => p.Format));
            Assert.Equal("ığüş €\r\n🎉", Encoding.UTF8.GetString(read.Parts[0].Data));
            Assert.Equal("{\\rtf1 a}", Encoding.UTF8.GetString(read.Parts[1].Data));
            Assert.Contains("<b>ş</b>", Encoding.UTF8.GetString(read.Parts[2].Data));
        });

    [Fact]
    public Task Image_survives_the_clipboard() => RoundTrip(ClipEntry.Content([new(ClipFormat.Png, TwoPixels)], "PC", DateTimeOffset.UtcNow),
        read => Assert.Equal(TwoPixels, Assert.Single(read.Parts).Data));

    [Fact]
    public Task Bitmap_becomes_an_image() => OnWindows(async _ =>
    {
        var dib = await ClipboardImage.DibFromPngAsync(TwoPixels);
        // Blue with half transparency on white.
        Assert.Equal(new byte[] { 0, 0, 255, 255, 255, 127, 127, 255 }, dib[40..]);
        var png = await ClipboardImage.PngFromDibAsync(dib);
        Assert.True(PngImage.IsSafe(png));
        Assert.Equal(dib, await ClipboardImage.DibFromPngAsync(png!));
    });

    [Fact]
    public Task Files_survive_the_clipboard()
    {
        string[] files = [_folder.Write("ığ.txt", "a"), _folder.Write("b c.txt", "b")];
        return RoundTrip(ClipEntry.FileList(files, "PC", DateTimeOffset.UtcNow), read => Assert.Equal(files, read.Files));
    }

    [Fact]
    public Task Too_many_files_are_reported_and_not_recorded_in_part() => OnWindows(async window =>
    {
        var files = Enumerable.Range(0, 101).Select(i => _folder.Write($"{i}.txt", "a")).ToList();
        using var clipboard = new SystemClipboard(window, () => true);
        var skipped = new List<string>();
        clipboard.Skipped += skipped.Add;
        await clipboard.WriteAsync(ClipEntry.FileList(files, "PC", DateTimeOffset.UtcNow));
        Assert.Null(await clipboard.ReadAsync());
        Assert.Contains("100 files", Assert.Single(skipped));
    });

    [Fact]
    public Task Only_copies_of_other_apps_are_recorded() => OnWindows(async window =>
    {
        var watching = true;
        using var clipboard = new SystemClipboard(window, () => watching);
        using var other = new SystemClipboard(window, () => false);
        var copied = new List<string>();
        clipboard.Copied += (entry, _) => copied.Add(entry.Title);
        await clipboard.WriteAsync(Make.Clip("own"));
        await other.WriteAsync(Make.Clip("other"));
        await UiThread.Until(() => copied.Count > 0, "copy");
        watching = false;
        await other.WriteAsync(Make.Clip("paused"));
        await Task.Delay(300);
        watching = true;
        await other.WriteAsync(Make.Clip("again"));
        await UiThread.Until(() => copied.Count > 1, "second copy");
        Assert.Equal(["other", "again"], copied);
    });

    [Fact]
    public Task Copy_is_recorded_before_it_is_replaced() => OnWindows(async window =>
    {
        using var clipboard = new SystemClipboard(window, () => true);
        using var other = new SystemClipboard(window, () => false);
        var copied = new List<string>();
        clipboard.Copied += (entry, _) => copied.Add(entry.Title);
        await other.WriteAsync(Make.Clip("other"));
        await clipboard.WriteAsync(Make.Clip("own"));
        Assert.Equal(["other"], copied);
        Assert.Equal("own", (await clipboard.ReadAsync())?.Title);
    });

    [Fact]
    public Task Private_text_is_not_recorded() => OnWindows(async window =>
    {
        using var clipboard = new SystemClipboard(window, () => true);
        using var other = new SystemClipboard(window, () => false);
        var copied = new List<string>();
        clipboard.Copied += (entry, _) => copied.Add(entry.Title);
        await other.WriteAsync(Make.Clip("one-two-three-four"), isPrivate: true);
        Assert.Null(await clipboard.ReadAsync());
        // Other apps can paste it: 13 is the number of plain text.
        Assert.True(Windows.Win32.PInvoke.IsClipboardFormatAvailable(13));
        // Windows keeps it out of its own history and of other devices, too.
        foreach (var format in new[] { "ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard" })
            Assert.True(Windows.Win32.PInvoke.IsClipboardFormatAvailable(Windows.Win32.PInvoke.RegisterClipboardFormat(format)), format);
        await other.WriteAsync(Make.Clip("public"));
        await UiThread.Until(() => copied.Count > 0, "copy");
        Assert.Equal(["public"], copied);
    });

    [Fact]
    public Task Failed_write_leaves_nothing_behind() => OnWindows(async window =>
    {
        using var clipboard = new SystemClipboard(window, () => true);
        var copied = new List<string>();
        clipboard.Copied += (entry, _) => copied.Add(entry.Title);
        // Windows has no format with the number 0, so the second part fails.
        await Assert.ThrowsAnyAsync<Exception>(() => clipboard.WithClipboardAsync(() => clipboard.Replace([(13, Encoding.Unicode.GetBytes("482913\0")), (0, [1])])));
        Assert.False(Windows.Win32.PInvoke.IsClipboardFormatAvailable(13));
        await Task.Delay(300);
        Assert.Empty(copied);
    });

    [Fact]
    public Task Only_unchanged_content_is_cleared() => OnWindows(async window =>
    {
        using var clipboard = new SystemClipboard(window, () => true);
        using var other = new SystemClipboard(window, () => false);
        var copied = new List<string>();
        clipboard.Copied += (entry, _) => copied.Add(entry.Title);
        var code = await clipboard.WriteAsync(Make.Clip("482913"), isPrivate: true);
        await clipboard.ClearAsync(code);
        Assert.False(Windows.Win32.PInvoke.IsClipboardFormatAvailable(13));

        code = await clipboard.WriteAsync(Make.Clip("482913"), isPrivate: true);
        await other.WriteAsync(Make.Clip("copied later"));
        await clipboard.ClearAsync(code);
        Assert.Equal("copied later", (await clipboard.ReadAsync())?.Title);
        await UiThread.Until(() => copied.Count > 0, "copy");
        Assert.Equal(["copied later"], copied);
    });

    [Fact]
    public void Start_at_sign_in_follows_the_entry_of_windows()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "Needs Windows.");
        var path = @"Software\SendCopyTests\" + Guid.NewGuid();
        // A key of its own, so that the test never changes what this PC starts.
        using var user = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(path);
        try
        {
            string? Entry() { using var run = user.OpenSubKey(SignInStart.RunKey); return run?.GetValue(SignInStart.Name) as string; }
            var start = new SignInStart(user, @"C:\Old folder\SendCopy.exe");
            start.Refresh();
            Assert.False(start.IsOn);
            Assert.Null(Entry());

            start.Set(true);
            Assert.True(start.IsOn);
            Assert.Equal("\"C:\\Old folder\\SendCopy.exe\" --at-sign-in", Entry());
            var moved = new SignInStart(user, @"D:\SendCopy.exe");
            moved.Refresh();
            Assert.Equal("\"D:\\SendCopy.exe\" --at-sign-in", Entry());

            // What Task Manager does when the user switches an app off there.
            using (var approved = user.CreateSubKey(SignInStart.ApprovedKey)) approved.SetValue(SignInStart.Name, new byte[] { 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            Assert.False(moved.IsOn);
            moved.Refresh();
            Assert.False(moved.IsOn);
            moved.Set(true);
            Assert.True(moved.IsOn);

            moved.Set(false);
            Assert.False(moved.IsOn);
            Assert.Null(Entry());
        }
        finally { Microsoft.Win32.Registry.CurrentUser.DeleteSubKeyTree(path); }
    }

    [Fact]
    public void Secrets_are_encrypted_and_bound_to_their_name()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "Needs Windows.");
        var secrets = new DpapiSecrets(_folder["secrets"]);
        Assert.Null(secrets.Read("device-seed"));
        secrets.Write("device-seed", "one two"u8.ToArray());
        secrets.Write("other", [1]);
        secrets.Write("other", [2]);
        Assert.Equal("one two"u8.ToArray(), new DpapiSecrets(_folder["secrets"]).Read("device-seed"));
        Assert.Equal([2], secrets.Read("other")!);
        var files = Directory.GetFiles(_folder["secrets"]);
        Assert.Equal(2, files.Length);
        Assert.All(files, f => Assert.DoesNotContain("one two", File.ReadAllText(f)));
        var (first, second) = (File.ReadAllBytes(files[0]), File.ReadAllBytes(files[1]));
        File.WriteAllBytes(files[0], second);
        File.WriteAllBytes(files[1], first);
        Assert.ThrowsAny<System.Security.Cryptography.CryptographicException>(() => secrets.Read("other"));
        secrets.Remove("other");
        Assert.Null(secrets.Read("other"));
    }

    [Fact]
    public Task Hotkey_belongs_to_one_window() => OnWindows(window =>
    {
        using var second = new MessageWindow("SendCopy.Test." + Guid.NewGuid());
        using Hotkey first = new(window), other = new(second);
        // Ctrl+Alt+Shift+F20 exists on no keyboard, so nobody uses it.
        var shortcut = new Shortcut(KeyModifiers.Control | KeyModifiers.Alt | KeyModifiers.Shift, 0x83);
        Assert.True(first.Activate(shortcut));
        Assert.True(first.Activate(shortcut));
        Assert.False(other.Activate(shortcut));
        first.Deactivate();
        Assert.True(other.Activate(shortcut));
        return Task.CompletedTask;
    });

    [Fact]
    public void Taskbar_is_no_app_to_paste_into()
    {
        Assert.True(LastApp.IsTaskbar("Shell_TrayWnd"));
        Assert.False(LastApp.IsTaskbar("Notepad"));
    }

    [Fact]
    public Task Keys_reach_only_apps_without_more_rights() => OnWindows(_ =>
    {
        Assert.True(ActiveApp.AcceptsKeys((uint)Environment.ProcessId));
        // Windows itself. It has more rights than every app.
        Assert.False(ActiveApp.AcceptsKeys(4));
        // The test has no window, so this only must not fail.
        using var last = new LastApp();
        Assert.NotEqual("SendCopy.Tests", last.Current?.Name);
        return Task.CompletedTask;
    });

    [Fact]
    public void Shortcuts_have_names()
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "Needs Windows.");
        Assert.True(Keyboard.StandardShortcut.IsUsable);
        Assert.Equal("Ctrl+Shift+V", Keyboard.Describe(new(KeyModifiers.Control | KeyModifiers.Shift, 'V')));
        Assert.Equal("Win+F9", Keyboard.Describe(new(KeyModifiers.Windows, 0x78)));
        Assert.False(Keyboard.TypesCharacter(new(KeyModifiers.Control | KeyModifiers.Shift, 'V')));
    }

    [Fact]
    public Task Second_start_finds_the_first() => OnWindows(async window =>
    {
        var name = MessageWindow.NameFor(_folder.Root);
        Assert.Equal(name, MessageWindow.NameFor(_folder.Root.ToUpperInvariant()));
        Assert.False(MessageWindow.ShowRunning(name));
        using var running = new MessageWindow(name);
        var requests = 0;
        running.ShowRequested += () => requests++;
        Assert.True(MessageWindow.ShowRunning(name));
        await UiThread.Until(() => requests == 1, "request");
    });

    [Fact]
    public Task Explorer_paths_reach_the_running_app() => OnWindows(async _ =>
    {
        var name = MessageWindow.NameFor(_folder.Root);
        using var running = new MessageWindow(name);
        var received = new List<string>();
        running.FileRequested += received.Add;
        string[] files = [Path.Combine(_folder.Root, "two words.txt"), Path.Combine(_folder.Root, "çığ.txt")];
        foreach (var file in files)
            Assert.True(await Task.Run(() => MessageWindow.SendFileToRunning(name, file)));
        Assert.False(await Task.Run(() => MessageWindow.SendFileToRunning(name, "relative.txt")));
        await UiThread.Until(() => received.Count == files.Length, "file requests");
        Assert.Equal(files, received);
    });
}
