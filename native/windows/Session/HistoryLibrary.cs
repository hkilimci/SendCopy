using SendCopy.Domain;

namespace SendCopy.Session;

/// Reads the text in pictures for the search. It runs on this PC alone.
public interface IPictureReader
{
    /// The languages that it can read now. Empty when the system cannot read any text.
    IReadOnlyCollection<string> Languages { get; }

    /// Blocks the calling thread for a while. Empty when the picture has no text, and null when it cannot be read now.
    string? Read(byte[] png);
}

/// The clipboard history of this PC. The UI thread changes it, and another thread writes it to disk.
public sealed class HistoryLibrary
{
    private readonly HistoryStore _store;
    private readonly IPictureReader? _pictures;
    private readonly TimeProvider _time;
    private readonly SessionEvents _events;
    private ClipHistory _saved;
    private bool _forgetUnreadable;
    private Task _writing = Task.CompletedTask;
    private bool _isReading;
    /// Pictures that the system could not read. The next start tries them again.
    private readonly HashSet<Guid> _unread = [];

    internal HistoryLibrary(HistoryStore store, IPictureReader? pictures, TimeProvider time, SessionEvents events)
    {
        (_store, _pictures, _time, _events) = (store, pictures, time, events);
        Current = _saved = store.Load();
        UnreadableCount = store.UnreadableCount;
        ReadPictures();
    }

    public ClipHistory Current { get; private set; }
    /// Entries that could not be read at the start. They stay on disk until the user clears the history.
    public int UnreadableCount { get; private set; }

    public void Add(ClipEntry entry) => Apply(Current.Insert(entry));
    public void Remove(Guid id) => Apply(Current.Remove(id));
    public void Unpin(Guid id) => Apply(Current.Unpin(id));

    /// Pins to the slot that the list shows for the item, so that its number does not change.
    /// Returns false when all slots are in use.
    public bool Pin(Guid id, int? slot = null)
    {
        Apply(Current.Pin(id, slot));
        return Current.SlotOf(id) is not null;
    }

    /// Pinned items stay.
    public void Clear()
    {
        _forgetUnreadable = true;
        UnreadableCount = 0;
        Apply(Current.Clear(), force: true);
    }

    /// Returns when the entry is on disk. Received content is confirmed or deleted only after that.
    internal Task KeepAsync(ClipEntry entry)
    {
        var next = Current.Insert(entry);
        if (ReferenceEquals(next, Current)) throw new SessionException("The content is too large for the history.");
        Set(next);
        return _writing;
    }

    internal void RemoveOlderThan(TimeSpan age) => Apply(Current.RemoveOlderThan(_time.GetUtcNow() - age));

    /// Waits for running writes, for example before the app quits.
    internal async Task FlushAsync()
    {
        // Received content can start another write meanwhile.
        while (!_writing.IsCompleted)
        {
            try { await _writing; }
            catch (Exception) { /* Already reported. */ }
        }
        // The last write failed. This is the last chance to save what it held.
        try { await WriteAsync(Task.CompletedTask); }
        catch (Exception) { /* Nobody is left to read a message. */ }
    }

    private void Apply(ClipHistory next, bool force = false)
    {
        if (ReferenceEquals(next, Current) && !force) return;
        Set(next);
        _events.Watch(_writing, "The history could not be saved: ");
    }

    private void Set(ClipHistory next)
    {
        Current = next;
        _writing = WriteAsync(_writing);
        _events.Change();
        ReadPictures();
    }

    /// Makes the text in pictures searchable, one picture after the other.
    private async void ReadPictures()
    {
        if (_pictures is null || _isReading) return;
        _isReading = true;
        while (Current.Entries.Find(e => e.NeedsReading && !_unread.Contains(e.Id)) is { } picture)
        {
            if (await ReadAsync(_pictures, picture.Part(ClipFormat.Png)!.Data) is { } text) Apply(Current.SetPictureText(picture, text));
            else _unread.Add(picture.Id);
        }
        _isReading = false;
    }

    /// On a thread of its own, because it takes long and everything else comes first.
    private static Task<string?> ReadAsync(IPictureReader pictures, byte[] png)
    {
        var done = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        new Thread(() =>
        {
            try { done.SetResult(pictures.Read(png)); }
            catch (Exception) { done.SetResult(null); }
        }) { IsBackground = true, Priority = ThreadPriority.Lowest, Name = "sendcopy.pictures" }.Start();
        return done.Task;
    }

    /// Writes one after another. Each write takes the newest history, so the changes made meanwhile need no write of their own.
    private async Task WriteAsync(Task previous)
    {
        try { await previous; }
        catch (Exception) { /* Its own caller reports it. This write tries again. */ }
        var (snapshot, forget) = (Current, _forgetUnreadable);
        if (ReferenceEquals(snapshot, _saved) && !forget) return;
        _forgetUnreadable = false;
        try
        {
            await Task.Run(() =>
            {
                if (forget) _store.ForgetUnreadable();
                _store.Save(snapshot);
            });
        }
        catch
        {
            _forgetUnreadable |= forget;
            throw;
        }
        _saved = snapshot;
    }
}
