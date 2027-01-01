using System.Text;
using SendCopy.Domain;
using SendCopy.Session;

namespace SendCopy.Presentation;

/// The clipboard of this PC. Throws an exception with a message for the user when another app blocks it.
public interface IClipboard
{
    /// What SendCopy writes is not recorded or sent to the group. `isPrivate` also asks other apps not to keep it.
    /// Returns the number of this content. Everything that is copied later has another one.
    Task<uint> WriteAsync(ClipEntry entry, bool isPrivate = false);

    /// Whether the content with this number is still there.
    bool Has(uint number);

    /// Empties the clipboard, if the content with this number is still there.
    Task ClearAsync(uint number);
}

/// Everything that the windows show, and every action of the user. It belongs to the UI thread, like the session.
public sealed class AppModel : Observable, IAsyncDisposable
{
    public static readonly IReadOnlyList<int> KeepChoices = [1, 7, 30, 90, 0];
    private static readonly TimeSpan AgePause = TimeSpan.FromSeconds(30), CodeTime = TimeSpan.FromSeconds(60), ClearPause = TimeSpan.FromSeconds(1);

    private readonly RelaySession _session;
    private readonly IClipboard _clipboard;
    private readonly SettingsFile _file;
    private readonly TimeProvider _time;
    private readonly List<string> _selectedFiles = [];
    private DateTimeOffset _nextAges;
    /// The number of the last verification code on the clipboard, and when it has to go.
    private (uint Number, DateTimeOffset End)? _code;

    public AppModel(RelaySession session, IClipboard clipboard, SettingsFile file, TimeProvider? time = null)
    {
        (_session, _clipboard, _file, _time) = (session, clipboard, file, time ?? TimeProvider.System);
        Settings = file.Load();
        Activity = new(_time);
        Devices = new(session, Activity);
        Known = new(session, Activity);
        Transfers = new(session, Activity, _time);
        (Panel, Library) = (new(_time), new(_time));
        session.Events.Changed += Refresh;
        session.Events.Notice += message => Activity.Note(message);
        session.Events.ClipReceived += entry =>
        {
            if (CopiesReceived) _ = CopyAsync(entry);
        };
        session.Events.CodeReceived += code => _ = TakeCodeAsync(code);
        if (session.History.UnreadableCount is > 0 and var count)
            Activity.Note($"{count} history items could not be read. They stay on disk until you clear the history.", stays: true);
        Refresh();
    }

    /// A verification code is on the clipboard: a title and a text for a notification. They do not have the code, because
    /// Windows keeps notifications.
    public event Action<string, string>? CodeArrived;

    public Activity Activity { get; }
    public DevicesModel Devices { get; }
    public KnownDevicesModel Known { get; }
    public TransfersModel Transfers { get; }
    /// History list of the quick paste panel.
    public HistoryList Panel { get; }
    /// History list of the main window.
    public HistoryList Library { get; }
    public AppSettings Settings { get; private set; }

    public bool IsPaused => Settings.IsPaused;
    public string PauseLabel => IsPaused ? "Resume recording" : "Pause recording";
    public bool HasHistory => !_session.History.Current.Entries.IsEmpty;
    public ClipEntry? Latest => _session.History.Current.Entries.FirstOrDefault();
    public string ReceiveFolder => _session.ReceiveFolder;
    public bool HasSelectedFiles => _selectedFiles.Count > 0;
    public string SelectedFileNames => string.Join(", ", _selectedFiles.Select(Path.GetFileName));
    public string HistoryLimitText => $"Older items are deleted. Pinned items stay. SendCopy keeps at most {ClipHistory.MaxEntries} items or {ClipHistory.MaxBytes / (1024 * 1024)} MB.";

    /// Null while the relay does not limit the group.
    private RelayUsage? Traffic => _session.Traffic.Usage;
    public bool HasTraffic => Traffic is not null;
    /// For example `1.2 GB of 5 GB`.
    public string GroupTraffic => Traffic is { } usage ? $"{Texts.Size(usage.UsedBytes)} of {Texts.Size(usage.LimitBytes)}" : "";
    public double GroupTrafficPercent => (Traffic?.Share ?? 0) * 100;
    public string TrafficHelp => Traffic is { } usage
        ? $"Resets on {Texts.Day(usage.Resets)}. Text, and files between devices on the same network, do not count. When it is used up, files are only sent on the same network."
        : "";

    public void RefreshTraffic() => _session.Traffic.Refresh();

    public int KeepDays
    {
        get => _session.Settings.KeepDays;
        set { if (value != KeepDays) Activity.Try(() => _session.ChangeSettings(s => s with { KeepDays = value })); }
    }

    /// Sends copied text to the group by itself.
    public bool SharesCopies
    {
        get => _session.Settings.SharesCopies;
        set { if (value != SharesCopies) Activity.Try(() => _session.ChangeSettings(s => s with { SharesCopies = value })); }
    }

    /// Puts received clipboard content on the clipboard.
    public bool CopiesReceived
    {
        get => _session.Settings.CopiesReceived;
        set { if (value != CopiesReceived) Activity.Try(() => _session.ChangeSettings(s => s with { CopiesReceived = value })); }
    }

    /// The host calls this twice a second.
    public void Tick()
    {
        Activity.Tick();
        _session.Tick();
        Transfers.UpdateCountdown();
        if (_code is { } code && _time.GetUtcNow() >= code.End) _ = ClearCodeAsync();
        if (_time.GetUtcNow() is var now && now < _nextAges) return;
        _nextAges = now + AgePause;
        Panel.UpdateAges();
        Library.UpdateAges();
        Transfers.UpdateTimes();
    }

    /// Something was copied on this PC. With `isLocal` the source app wants it to stay here.
    public void Record(ClipEntry entry, bool isLocal = false)
    {
        if (IsPaused) return;
        _session.History.Add(entry);
        if (!isLocal) _session.ShareCopy(entry);
    }

    /// Puts an item on the clipboard. Returns whether it worked.
    public async Task<bool> CopyAsync(ClipEntry entry, bool plain = false) => await CopyToPasteAsync(entry, plain) is not null;

    /// Puts an item on the clipboard, for another app that gets Ctrl+V next. The result tells whether the item is still there:
    /// text of another device or a verification code can take its place at any moment. Null when it did not work.
    public async Task<Func<bool>?> CopyToPasteAsync(ClipEntry entry, bool plain = false)
    {
        try
        {
            var number = await _clipboard.WriteAsync(plain ? entry.PlainText(_time.GetUtcNow()) ?? entry : entry);
            return () => _clipboard.Has(number);
        }
        catch (Exception error)
        {
            Activity.Note(error.Message);
            return null;
        }
    }

    /// The words let a device ask to join the group, so they stay out of the history and are not sent.
    public Task<bool> CopyWordsAsync() => Activity.RunAsync("Copying the words…", () => _clipboard.WriteAsync(PlainEntry(Devices.CodeWords, "This PC"), isPrivate: true));

    public Task<bool> CopyAgentCommandAsync(string command) =>
        Activity.RunAsync("Copying the command…", () => _clipboard.WriteAsync(PlainEntry(command, "This PC"), isPrivate: true));

    /// Puts a verification code on the clipboard for a minute. It stays out of the history and is not sent.
    private async Task TakeCodeAsync(VerificationCode code)
    {
        try { _code = (await _clipboard.WriteAsync(PlainEntry(code.Code, code.DeviceName), isPrivate: true), _time.GetUtcNow() + CodeTime); }
        catch (Exception error)
        {
            Activity.Note(error.Message);
            return;
        }
        Activity.Note($"{code.Code} from {code.Source} is on the clipboard. ({code.DeviceName})");
        CodeArrived?.Invoke($"Code from {code.Source}", $"It is on the clipboard for {CodeTime.TotalSeconds} seconds. ({code.DeviceName})");
    }

    /// Does nothing when the user has copied something else meanwhile.
    private async Task ClearCodeAsync()
    {
        if (_code is not { } code) return;
        _code = null;
        try { await _clipboard.ClearAsync(code.Number); }
        // Another app uses the clipboard. A new code can be there meanwhile, and it has its own time.
        catch (Exception) { _code ??= (code.Number, _time.GetUtcNow() + ClearPause); }
    }

    private ClipEntry PlainEntry(string text, string origin) => ClipEntry.Content([new(ClipFormat.Text, Encoding.UTF8.GetBytes(text))], origin, _time.GetUtcNow());

    /// The window that shows the codes is closed, so nobody may use them any more. A device that is entering one already goes on.
    public void HideCodes()
    {
        Devices.HideCode();
        _session.Codes.Close();
    }

    public void Delete(ClipEntry entry) => _session.History.Remove(entry.Id);

    public void ClearHistory() => _session.History.Clear();

    /// Pins an item to the number that its list shows, so that the number does not change.
    public void TogglePin(ClipRow row)
    {
        if (row.IsPinned) _session.History.Unpin(row.Entry.Id);
        else if (!_session.History.Pin(row.Entry.Id, row.Slot)) Activity.Note("All nine pins are in use. Unpin one first.");
    }

    /// The devices that can receive something now without a code.
    public IEnumerable<Peer> Receivers => Devices.Peers.Select(r => r.Peer).Where(p => p.IsOnline).Concat(Known.Rows.Where(r => r.IsOnline).Select(r => r.Device.Peer));

    public Task SendAsync(ClipEntry entry, Peer peer) => Activity.RunAsync("Preparing the transfer…", () => _session.Transfers.SendAsync(entry, peer));

    public Task<bool> SendFilesAsync(IReadOnlyList<string> files, Peer peer) => files.Count == 0
        ? Task.FromResult(false)
        : Activity.RunAsync("Preparing the transfer…", () => _session.Transfers.SendAsync(files, peer));

    public void SelectFile(string file)
    {
        if (_selectedFiles.Contains(file, StringComparer.Ordinal)) return;
        _selectedFiles.Add(file);
        RaiseFileSelection();
    }

    public void ClearSelectedFiles()
    {
        _selectedFiles.Clear();
        RaiseFileSelection();
    }

    public async Task SendSelectedFilesAsync(Peer peer)
    {
        var files = _selectedFiles.ToArray();
        if (!await SendFilesAsync(files, peer)) return;
        var sent = files.ToHashSet(StringComparer.Ordinal);
        _selectedFiles.RemoveAll(sent.Contains);
        RaiseFileSelection();
    }

    /// For a device that needs a one-time code. A code carries one file, and a message says that when there are more.
    public async Task ShareSelectedFilesAsync()
    {
        if (await Transfers.ShareAsync(ClipEntry.FileList([.. _selectedFiles], "This PC", _time.GetUtcNow()))) ClearSelectedFiles();
    }

    private void RaiseFileSelection()
    {
        Raise(nameof(HasSelectedFiles));
        Raise(nameof(SelectedFileNames));
    }

    public Task ShareFileAsync(string path) => Transfers.ShareAsync(ClipEntry.FileList([path], "This PC", _time.GetUtcNow()));

    public void SetReceiveFolder(string folder)
    {
        if (Activity.Try(() => _session.ChangeSettings(s => s with { ReceiveFolder = folder }))) Raise(nameof(ReceiveFolder));
    }

    public void TogglePause() => ChangeSettings(s => s with { IsPaused = !s.IsPaused });

    public void ChangeSettings(Func<AppSettings, AppSettings> change)
    {
        Settings = change(Settings);
        Activity.Try(() => _file.Save(Settings));
        foreach (var name in new[] { nameof(Settings), nameof(IsPaused), nameof(PauseLabel) }) Raise(name);
    }

    public async ValueTask DisposeAsync()
    {
        // Nobody would clear it later.
        await ClearCodeAsync();
        await _session.DisposeAsync();
    }

    private void Refresh()
    {
        Panel.Update(_session.History.Current);
        Library.Update(_session.History.Current);
        Devices.Refresh();
        Known.Refresh();
        Transfers.Refresh();
        Raise(nameof(HasHistory));
        Raise(nameof(KeepDays));
        Raise(nameof(SharesCopies));
        Raise(nameof(CopiesReceived));
        foreach (var name in new[] { nameof(HasTraffic), nameof(GroupTraffic), nameof(GroupTrafficPercent), nameof(TrafficHelp) }) Raise(name);
    }
}
