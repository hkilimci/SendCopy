using SendCopy.Domain;

namespace SendCopy.Session;

/// Exchanges content with a device that is not in the group. Neither device needs a group.
public sealed class OneTimeCodes
{
    /// The other device may enter the code in the last second, and its event can arrive late.
    private static readonly TimeSpan Grace = TimeSpan.FromSeconds(3), RetryPause = TimeSpan.FromSeconds(5);
    /// The end of a meeting can get lost, but the content does not wait for ever.
    private static readonly TimeSpan LongestMeeting = TimeSpan.FromMinutes(10);

    private readonly ICore _core;
    private readonly TransferManager _transfers;
    private readonly Meetings _meetings;
    private readonly TimeProvider _time;
    private readonly SessionEvents _events;
    /// The device that has met this one for the content. It is set only while the transfer list cannot be saved.
    private (string Id, string Name)? _receiver;
    private DateTimeOffset _nextTry;
    private DateTimeOffset? _used;
    /// `_isUnwanted` means that the window of a code was closed while the code was on its way.
    private bool _creating, _isUnwanted;
    private bool _forAgent;

    internal OneTimeCodes(ICore core, TransferManager transfers, Meetings meetings, TimeProvider time, SessionEvents events)
    {
        (_core, _transfers, _meetings, _time, _events) = (core, transfers, meetings, time, events);
        meetings.Seen += meeting =>
        {
            if (_used is null && Share?.Code == meeting.Code) _used = _time.GetUtcNow();
        };
        meetings.Failed += meeting =>
        {
            // The code is over with the attempt to use it.
            if (Share?.Code == meeting.Code) Drop();
        };
    }

    /// The code that waits for another device.
    public OneTimeShare? Share { get; private set; }

    /// The core shows one code at a time, so a code also counts while it is being made.
    public bool IsSharing => Share is not null || _creating;

    /// Another device has used the code. The content stays until this meeting is over, also while the connection is away.
    public bool IsUsed => _used is not null;

    /// Creates a code for this entry. A code carries one file or one clipboard item.
    public async Task ShareAsync(ClipEntry entry, bool forAgent = false)
    {
        if (IsSharing) throw new SessionException("Cancel the current one-time code first.");
        RequireFree();
        // The core shows only one code at a time.
        if (_meetings.GroupCode is not null) throw new SessionException("First close the window that adds a device.");
        if (entry.Files.Count > 1) throw new SessionException("A one-time code can carry one file.");
        var server = _transfers.RequireServer();
        string? path = null;
        var isCreated = false;
        (_creating, _isUnwanted) = (true, false);
        _forAgent = forAgent;
        _events.Change();
        try
        {
            path = entry.Files.Count == 1 ? entry.Files[0] : await _transfers.PackAsync(entry);
            await LocalFiles.CheckSendableAsync(path);
            var created = await _core.CallAsync(new { op = "create_one_time_code" });
            isCreated = true;
            if (_isUnwanted) throw new SessionException("The one-time code was not created, because its window is closed.");
            // The connection may have ended meanwhile, and the code with it.
            _transfers.RequireServer();
            var expires = _time.GetUtcNow().AddSeconds(created.Number("validitySeconds") ?? 60);
            Set(new(
                created.Text("code") ?? throw new SessionException("The relay sent no code."), created.Text("qr") ?? "", expires,
                entry.Title, server, path, Path.GetFileName(path), entry.Files.Count == 0));
        }
        catch
        {
            if (path is not null) _transfers.RemoveWorkFolder(path);
            if (isCreated) _events.Watch(_meetings.HideCodeAsync());
            throw;
        }
        finally
        {
            _creating = false;
            _events.Change();
        }
    }

    /// The user does not want to send the content any more.
    public void Cancel()
    {
        if (Share is null) return;
        // After the meeting only the content is left, and another meeting can run.
        if (_meetings.Current is { IsHost: true } meeting && meeting.Code == Share.Code) _events.Watch(_meetings.CancelAsync());
        Drop();
        _events.Watch(_meetings.HideCodeAsync());
    }

    /// The window that shows the code is closed. A device that has used the code already still gets the content.
    public void Close()
    {
        // An agent can create a code while the window is closed.
        if (_forAgent) return;
        _isUnwanted = _creating;
        if (!IsUsed) Cancel();
    }

    public void StopAgentShare()
    {
        if (!_forAgent) return;
        _isUnwanted = _creating;
        if (!IsUsed) Cancel();
    }

    /// Enters a code from another device. When both devices have met, the content arrives as a transfer that needs no further answer.
    public async Task EnterAsync(string input)
    {
        var code = SixDigits.Normalize(input);
        if (code.Length != SixDigits.Length) throw new SessionException($"A one-time code has {SixDigits.Length} digits.");
        _transfers.RequireServer();
        RequireFree();
        await _meetings.EnterCodeAsync(code);
    }

    /// The core knows the device of only one code at a time. The next code would replace it before the file is on its way.
    private void RequireFree()
    {
        if (_transfers.IsStartingByCode) throw new SessionException("Wait until the content of the last one-time code is on its way.");
    }

    internal void Tick()
    {
        if (Share is not { } share || _time.GetUtcNow() is var now && now < _nextTry) return;
        if (_receiver is not null) Send();
        else if (now > (_used is { } used ? used + LongestMeeting : share.Expires + Grace))
        {
            Cancel();
            _events.Notify("The one-time code expired.");
        }
    }

    /// Another device met this one with this code: its content becomes a normal transfer.
    internal void Met(string code, string deviceId, string deviceName)
    {
        // The content of a newer code is for somebody else.
        if (Share?.Code != code) return;
        _receiver = (deviceId, deviceName);
        Send();
    }

    /// Drops the content that waits for another device.
    internal void Drop()
    {
        if (Share is not { } share) return;
        _transfers.RemoveWorkFolder(share.Path);
        Set(null);
    }

    private void Send()
    {
        if (Share is not { } share || _receiver is not var (id, name)) return;
        // First, because `Tick` tries again when the list cannot be saved.
        _nextTry = _time.GetUtcNow() + RetryPause;
        try { _transfers.Enqueue([share.SentTo(id, name)]); }
        catch (Exception error)
        {
            _events.Notify(error.Message);
            return;
        }
        Set(null);
    }

    private void Set(OneTimeShare? share)
    {
        (Share, _receiver, _nextTry, _used) = (share, null, default, null);
        _events.Change();
    }
}
