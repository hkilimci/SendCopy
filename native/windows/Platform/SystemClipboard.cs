using System.Buffers.Binary;
using System.Runtime.InteropServices;
using System.Text;
using SendCopy.Domain;
using SendCopy.Presentation;
using SendCopy.Session;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Memory;
using Windows.Win32.System.Ole;
using Windows.Win32.UI.Shell;

namespace SendCopy.Platform;

/// Watches and changes the clipboard of Windows. It belongs to the UI thread.
public sealed class SystemClipboard : IClipboard, IDisposable
{
    private const int MaxPart = 16 * 1024 * 1024, MaxBitmap = PngImage.MaxPixels * 4 + 1024, MaxFiles = 100;
    private const string Origin = "This PC";

    private static readonly uint Rtf = PInvoke.RegisterClipboardFormat("Rich Text Format"), Html = PInvoke.RegisterClipboardFormat("HTML Format"),
        Png = PInvoke.RegisterClipboardFormat("PNG"), DropEffect = PInvoke.RegisterClipboardFormat("Preferred DropEffect");
    /// Password managers and other apps mark content with these when nobody should keep it.
    private static readonly uint[] Private = [PInvoke.RegisterClipboardFormat("ExcludeClipboardContentFromMonitorProcessing"), PInvoke.RegisterClipboardFormat("Clipboard Viewer Ignore")];
    private static readonly uint AllowHistory = PInvoke.RegisterClipboardFormat("CanIncludeInClipboardHistory"),
        AllowCloud = PInvoke.RegisterClipboardFormat("CanUploadToCloudClipboard");

    private sealed record Snapshot(List<ClipPart> Parts, List<string> Files, byte[]? Bitmap)
    {
        /// The source app does not want the content to reach other devices.
        public bool IsLocal { get; init; }
    }

    private readonly MessageWindow _window;
    private readonly Func<bool> _isWatching;
    private readonly TimeProvider _time;
    /// The clipboard number of the last content that SendCopy knows.
    private uint _known;
    private Task _reading = Task.CompletedTask;

    /// Nothing is read while `isWatching` returns false.
    public SystemClipboard(MessageWindow window, Func<bool> isWatching, TimeProvider? time = null)
    {
        (_window, _isWatching, _time, _known) = (window, isWatching, time ?? TimeProvider.System, PInvoke.GetClipboardSequenceNumber());
        window.Received += OnMessage;
        PInvoke.AddClipboardFormatListener(window.Handle);
    }

    /// Something was copied in another app. True when it must stay on this PC.
    public event Action<ClipEntry, bool>? Copied;
    /// The history cannot keep what was copied: a message for the user.
    public event Action<string>? Skipped;

    public async Task<uint> WriteAsync(ClipEntry entry, bool isPrivate = false)
    {
        // The user may have copied something just now. It belongs in the history before it is replaced.
        await (_reading = RecordAsync(_reading));
        // Prepared first, because no other app can use the clipboard while it is open.
        var content = new List<(uint Format, byte[] Data)>();
        if (entry.Files.Count > 0)
        {
            // A disconnected network drive answers late, so the UI thread does not wait for it.
            if (await Task.Run(() => entry.Files.FirstOrDefault(f => !File.Exists(f) && !Directory.Exists(f))) is { } missing) throw new SessionException($"{Path.GetFileName(missing)} does not exist any more.");
            content.Add(((uint)CLIPBOARD_FORMAT.CF_HDROP, FileList(entry.Files)));
            content.Add((DropEffect, [1, 0, 0, 0])); // Copy, do not move.
        }
        foreach (var part in entry.Parts)
        {
            switch (part.Format)
            {
                case ClipFormat.Text: content.Add(((uint)CLIPBOARD_FORMAT.CF_UNICODETEXT, Encoding.Unicode.GetBytes(Encoding.UTF8.GetString(part.Data) + "\0"))); break;
                case ClipFormat.Rtf: content.Add((Rtf, [.. part.Data, 0])); break;
                case ClipFormat.Html: content.Add((Html, [.. ClipboardHtml.Wrap(part.Data), 0])); break;
                case ClipFormat.Png:
                    content.Add((Png, part.Data));
                    content.Add(((uint)CLIPBOARD_FORMAT.CF_DIB, await ClipboardImage.DibFromPngAsync(part.Data)));
                    break;
            }
        }
        // Zero means no. The marks come first, so that the content is never there without them.
        if (isPrivate) content.InsertRange(0, [(Private[0], [0]), (AllowHistory, new byte[4]), (AllowCloud, new byte[4])]);
        return _known = NumberAfter(await WithClipboardAsync(() => Replace(content)));
    }

    /// Returns the number of the new content.
    internal uint Replace(List<(uint Format, byte[] Data)> content)
    {
        if (!PInvoke.EmptyClipboard()) throw new SessionException("Windows did not accept the content.");
        try { foreach (var (format, data) in content) Put(format, data); }
        catch
        {
            // A part of the content must not stay, above all not without its marks.
            PInvoke.EmptyClipboard();
            _known = PInvoke.GetClipboardSequenceNumber();
            throw;
        }
        return PInvoke.GetClipboardSequenceNumber();
    }

    /// The number of what SendCopy has just put there. Windows can count on when the clipboard closes, but another app can also
    /// have replaced the content since then. `written` is the number from before, which then fits to nothing.
    private uint NumberAfter(uint written)
    {
        var number = PInvoke.GetClipboardSequenceNumber();
        return PInvoke.GetClipboardOwner() == _window.Handle ? number : written;
    }

    public bool Has(uint number) => PInvoke.GetClipboardSequenceNumber() == number;

    public async Task ClearAsync(uint number)
    {
        // While the clipboard is open, no other app can change it.
        var cleared = await WithClipboardAsync(() => Has(number) && PInvoke.EmptyClipboard() ? PInvoke.GetClipboardSequenceNumber() : 0);
        if (cleared != 0) _known = NumberAfter(cleared);
    }

    public void Dispose()
    {
        _window.Received -= OnMessage;
        PInvoke.RemoveClipboardFormatListener(_window.Handle);
    }

    /// Null when there is nothing to keep, or when the source app marked the content as private.
    internal async Task<ClipEntry?> ReadAsync() => (await ReadWithLimitAsync()).Entry;

    private async Task<(ClipEntry? Entry, bool IsLocal)> ReadWithLimitAsync()
    {
        if (await WithClipboardAsync(Take) is not { } snapshot) return default;
        if (snapshot.Files.Count > MaxFiles)
        {
            // A part of the files would look like all of them.
            Skipped?.Invoke($"The history keeps up to {MaxFiles} files at a time. These files are only on the clipboard.");
            return default;
        }
        if (snapshot.Files.Count > 0) return (ClipEntry.FileList(snapshot.Files, Origin, _time.GetUtcNow()), snapshot.IsLocal);
        if (snapshot.Bitmap is { } bitmap && await ClipboardImage.PngFromDibAsync(bitmap) is { Length: <= MaxPart } png) snapshot.Parts.Add(new(ClipFormat.Png, png));
        if (snapshot.Parts.Count == 0 || snapshot.Parts.Sum(p => (long)p.Data.Length) > ClipHistory.MaxBytes) return default;
        return (ClipEntry.Content(snapshot.Parts, Origin, _time.GetUtcNow()), snapshot.IsLocal);
    }

    private void OnMessage(uint message, nuint wParam, nint lParam)
    {
        if (message == PInvoke.WM_CLIPBOARDUPDATE) _reading = RecordAsync(_reading);
    }

    /// One after another, because the conversion of an image must not change the order.
    private async Task RecordAsync(Task previous)
    {
        await previous;
        var number = PInvoke.GetClipboardSequenceNumber();
        if (number == _known) return;
        _known = number;
        if (!_isWatching()) return;
        try { if (await ReadWithLimitAsync() is ({ } entry, var isLocal)) Copied?.Invoke(entry, isLocal); }
        // Another app blocks the clipboard, or its content is damaged. The next copy works again.
        catch (Exception) { }
    }

    /// Opens the clipboard for a moment. Another app may use it just now, so this tries some times.
    internal async Task<T> WithClipboardAsync<T>(Func<T> action)
    {
        for (var attempt = 1; !PInvoke.OpenClipboard(_window.Handle); attempt++)
        {
            if (attempt == 15) throw new SessionException("Another app uses the clipboard. Try again.");
            await Task.Delay(20);
        }
        try { return action(); }
        finally { PInvoke.CloseClipboard(); }
    }

    private static Snapshot? Take()
    {
        if (Private.Any(f => PInvoke.IsClipboardFormatAvailable(f))) return null;
        if (Forbids(AllowHistory)) return null;
        return Content() with { IsLocal = Forbids(AllowCloud) };
    }

    /// Whether the source app said no in this format.
    private static bool Forbids(uint format) => Bytes(format, 64) is { Length: >= 4 } allowed && BinaryPrimitives.ReadInt32LittleEndian(allowed) == 0;

    private static Snapshot Content()
    {
        if (Files() is { Count: > 0 } files) return new([], files, null);

        var parts = new List<ClipPart>();
        void Add(ClipFormat format, byte[]? data)
        {
            if (data is { Length: > 0 and <= MaxPart }) parts.Add(new(format, data));
        }
        Add(ClipFormat.Text, Text());
        Add(ClipFormat.Rtf, Bytes(Rtf, MaxPart) is { } rtf ? rtf.AsSpan().TrimEnd((byte)0).ToArray() : null);
        Add(ClipFormat.Html, Bytes(Html, MaxPart) is { } html ? ClipboardHtml.Unwrap(html) : null);
        // Office apps add a picture of copied text and cells. The text is what the user means.
        if (parts.Any(p => p.Format == ClipFormat.Text)) return new(parts, [], null);
        var png = Bytes(Png, MaxPart);
        if (png is not null && PngImage.IsSafe(png)) Add(ClipFormat.Png, png);
        else return new(parts, [], Bytes((uint)CLIPBOARD_FORMAT.CF_DIB, MaxBitmap));
        return new(parts, [], null);
    }

    private static byte[]? Text()
    {
        if (Bytes((uint)CLIPBOARD_FORMAT.CF_UNICODETEXT, MaxPart * 2) is not { } data) return null;
        var text = MemoryMarshal.Cast<byte, char>(data);
        var end = text.IndexOf('\0');
        return Encoding.UTF8.GetBytes(new string(end < 0 ? text : text[..end]));
    }

    /// One more than `MaxFiles` is enough to see that there are too many.
    private static unsafe List<string> Files()
    {
        var handle = PInvoke.GetClipboardData((uint)CLIPBOARD_FORMAT.CF_HDROP);
        if (handle.IsNull) return [];
        var (drop, files) = ((HDROP)handle.Value, new List<string>());
        var count = Math.Min(PInvoke.DragQueryFile(drop, uint.MaxValue, null, 0), MaxFiles + 1);
        for (uint i = 0; i < count; i++)
        {
            var name = new char[PInvoke.DragQueryFile(drop, i, null, 0) + 1];
            fixed (char* text = name) if (PInvoke.DragQueryFile(drop, i, text, (uint)name.Length) > 0) files.Add(new(name, 0, name.Length - 1));
        }
        return files;
    }

    /// Null when the format is missing or larger than `limit`.
    private static unsafe byte[]? Bytes(uint format, int limit)
    {
        var handle = PInvoke.GetClipboardData(format);
        if (handle.IsNull) return null;
        var memory = (HGLOBAL)handle.Value;
        var size = PInvoke.GlobalSize(memory);
        if (size == 0 || size > (nuint)limit) return null;
        var data = PInvoke.GlobalLock(memory);
        if (data is null) return null;
        try { return new ReadOnlySpan<byte>(data, (int)size).ToArray(); }
        finally { PInvoke.GlobalUnlock(memory); }
    }

    private static unsafe void Put(uint format, byte[] content)
    {
        var memory = PInvoke.GlobalAlloc(GLOBAL_ALLOC_FLAGS.GMEM_MOVEABLE, (nuint)content.Length);
        if (memory.IsNull) throw new OutOfMemoryException();
        content.CopyTo(new Span<byte>(PInvoke.GlobalLock(memory), content.Length));
        PInvoke.GlobalUnlock(memory);
        // After this the memory belongs to Windows.
        if (!PInvoke.SetClipboardData(format, (HANDLE)memory.Value).IsNull) return;
        PInvoke.GlobalFree(memory);
        throw new SessionException("Windows did not accept the content.");
    }

    /// The paths, each with an end mark, behind a header.
    private static byte[] FileList(IReadOnlyList<string> files)
    {
        var header = new DROPFILES { pFiles = (uint)Marshal.SizeOf<DROPFILES>(), fWide = true };
        var bytes = new byte[Marshal.SizeOf<DROPFILES>()];
        MemoryMarshal.Write(bytes, header);
        return [.. bytes, .. Encoding.Unicode.GetBytes(string.Concat(files.Select(f => f + "\0")) + "\0")];
    }
}
