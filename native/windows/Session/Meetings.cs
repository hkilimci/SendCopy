using System.Collections.Immutable;
using System.Text.Json;
using SendCopy.Domain;

namespace SendCopy.Session;

/// Lets this PC meet another device, and shows the code of the group. The core does the work and tells what the user has to do.
public sealed class Meetings
{
    private static readonly TimeSpan CheckPause = TimeSpan.FromSeconds(3);

    private readonly ICore _core;
    private readonly TimeProvider _time;
    private readonly SessionEvents _events;
    private readonly Reading _requests;
    /// Changes with each event about a meeting, so that an older answer does not replace a newer state.
    private int _version;
    /// Changes when the connection ends, so that a late answer is not used.
    private int _connection;
    /// `_isWanted` is false when the window of the group code was closed while the code was on its way.
    private bool _isRenewing, _isWanted;
    private DateTimeOffset _nextCheck;

    internal Meetings(ICore core, TimeProvider time, SessionEvents events)
    {
        (_core, _time, _events) = (core, time, events);
        _requests = new(ReadRequestsAsync);
    }

    /// Null while this PC meets nobody.
    public Meeting? Current { get; private set; }
    /// Devices that typed the words of the group. Any member can open the request.
    public ImmutableList<JoinRequest> Requests { get; private set; } = [];
    /// The code of the group, while its window is open.
    public GroupCode? GroupCode { get; private set; }

    /// Each state of a meeting that goes on.
    internal event Action<Meeting>? Seen;
    /// Both devices know each other now: the meeting, and the ID and name of the other device.
    internal event Action<Meeting, string, string>? Done;
    /// A meeting ended without a result.
    internal event Action<Meeting>? Failed;

    /// Takes the four words of a group, the six digits of a one-time code, or the text of a QR code.
    public async Task EnterCodeAsync(string code)
    {
        await _core.CallAsync(new { op = "enter_code", code });
        await ReadAsync();
    }

    /// The user is adding a device now, so this request must be from it.
    public Task OpenAsync(JoinRequest request) => AnswerAsync("open_request", request);

    public Task DeclineAsync(JoinRequest request) => AnswerAsync("decline_request", request);

    /// The number that the other device shows. A wrong one ends the meeting.
    public Task EnterNumberAsync(string number) => _core.CallAsync(new { op = "enter_number", number });

    /// The user has seen that the other device accepted the number.
    public Task ConfirmNumberAsync() => _core.CallAsync(new { op = "confirm_number" });

    public Task CancelAsync() => _core.CallAsync(new { op = "cancel_meeting" }, CoreLane.Local);

    /// Makes a new code for the group. It stays valid for one device until `HideGroupCode`, and `Tick` renews it.
    /// `GroupCode` stays null when `HideGroupCode` came first.
    public async Task ShowGroupCodeAsync()
    {
        _isWanted = true;
        var code = await MakeGroupCodeAsync();
        if (!_isWanted)
        {
            await HideCodeAsync();
            return;
        }
        GroupCode = code;
        _events.Change();
    }

    public void HideGroupCode()
    {
        _isWanted = false;
        if (GroupCode is null) return;
        CloseGroupCode();
        _events.Watch(HideCodeAsync());
    }

    /// The core shows only one code at a time, for the group or for a file.
    internal async Task HideCodeAsync()
    {
        try { await _core.CallAsync(new { op = "hide_code" }, CoreLane.Local); }
        // Without a connection there is no code any more.
        catch (CoreFailure) { }
    }

    /// The window of the code closes, because the code is over.
    internal void CloseGroupCode()
    {
        if (GroupCode is null) return;
        GroupCode = null;
        _events.Change();
    }

    /// The words change after each removal, and a group that stands still lets nobody in.
    internal void CheckGroupCode(DeviceGroup? group)
    {
        if (GroupCode is not { } shown) return;
        if (group is not { IsUsable: true }) HideGroupCode();
        else if (Current is null && group.PairingCode is { } words && words != shown.Words) Renew();
    }

    internal void Tick()
    {
        var now = _time.GetUtcNow();
        // An event can get lost, and nothing else would close the card then.
        if (Current is not null && now >= _nextCheck) _events.Watch(ReadAsync());
        if (GroupCode is { } code && Current is null && now >= code.Expires) Renew();
    }

    /// Events are only hints, so this is read again after a gap.
    internal void Refresh()
    {
        _events.Watch(_requests.RunAsync());
        _events.Watch(ReadAsync());
    }

    internal Task RefreshRequestsAsync() => _requests.RunAsync();

    /// Takes the data of the event `meeting`.
    internal void Follow(JsonElement data)
    {
        _version++;
        Show(Parse(data));
        if (Current is not null) return;
        var ended = ParsePart(data, MeetingStage.Finishing);
        switch (data.Text("stage"))
        {
            case "done":
                Done?.Invoke(ended, data.Text("deviceId") ?? "", ended.DeviceName);
                break;
            case "failed":
                if (data.Text("reason") != "cancelled") _events.Notify(data.Text("message") ?? "The devices could not be connected.");
                Failed?.Invoke(ended);
                // A device can have used up the code of the open window.
                if (GroupCode is not null) Renew();
                break;
        }
    }

    /// The core forgets the requests with the connection, and tells about the meeting itself.
    internal void Offline()
    {
        _connection++;
        Requests = [];
    }

    internal void Clear()
    {
        Offline();
        _version++;
        (Current, GroupCode, _isWanted) = (null, null, false);
    }

    private async Task AnswerAsync(string op, JoinRequest request)
    {
        try
        {
            await _core.CallAsync(new { op, meetingId = request.Id });
            Requests = Requests.Remove(request);
            _events.Change();
        }
        finally { _events.Watch(_requests.RunAsync()); }
    }

    private async Task ReadRequestsAsync()
    {
        var connection = _connection;
        var list = await _core.CallAsync(new { op = "join_requests" }, CoreLane.Local);
        if (connection != _connection) return;
        Requests = [.. list.EnumerateArray().Select(r => new JoinRequest(r.GetProperty("meetingId").GetString()!))];
        _events.Change();
    }

    private async Task ReadAsync()
    {
        var version = _version;
        _nextCheck = _time.GetUtcNow() + CheckPause;
        try
        {
            var meeting = await _core.CallAsync(new { op = "meeting" }, CoreLane.Local);
            if (version == _version) Show(Parse(meeting));
        }
        // The next check or connection reads it again.
        catch (CoreFailure) { }
    }

    private void Show(Meeting? meeting)
    {
        meeting = meeting?.After(Current);
        if (meeting is not null) Seen?.Invoke(meeting);
        if (meeting == Current) return;
        Current = meeting;
        _events.Change();
    }

    private async void Renew()
    {
        if (_isRenewing) return;
        _isRenewing = true;
        try
        {
            var code = await MakeGroupCodeAsync();
            // The user can have closed the window meanwhile.
            if (GroupCode is null) return;
            GroupCode = code;
            _events.Change();
        }
        catch (CoreFailure failure)
        {
            CloseGroupCode();
            _events.Notify(failure.Message);
        }
        finally { _isRenewing = false; }
    }

    private async Task<GroupCode> MakeGroupCodeAsync()
    {
        var code = await _core.CallAsync(new { op = "show_group_code" }, CoreLane.Local);
        return new(code.Text("qr") ?? "", code.Text("code") ?? "", _time.GetUtcNow().AddSeconds(code.Number("validitySeconds") ?? 120));
    }

    /// Null when nothing goes on, or for a stage that ends the meeting.
    private static Meeting? Parse(JsonElement data) => data.Text("stage") switch
    {
        "waiting" => ParsePart(data, MeetingStage.Waiting),
        "show-number" => ParsePart(data, MeetingStage.ShowNumber),
        "enter-number" => ParsePart(data, MeetingStage.EnterNumber),
        "confirm" => ParsePart(data, MeetingStage.Confirm),
        "finishing" => ParsePart(data, MeetingStage.Finishing),
        _ => null,
    };

    private static Meeting ParsePart(JsonElement data, MeetingStage stage) => new(
        stage, data.Text("purpose") == "transfer" ? MeetingPurpose.Transfer : MeetingPurpose.Join, data.Text("role") == "host",
        data.Text("number") ?? "", data.Text("deviceName") ?? "the other device", data.Text("code") ?? "");
}
