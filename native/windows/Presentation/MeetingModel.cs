using SendCopy.Domain;
using SendCopy.Session;

namespace SendCopy.Presentation;

/// What the user has to do while this PC meets another device, for one card. The page of the devices shows the meetings
/// for a group, and the page of the transfers those for a one-time code.
public sealed class MeetingModel : Observable
{
    private readonly RelaySession _session;
    private readonly Activity _activity;
    private readonly MeetingPurpose _purpose;
    private Meeting? _meeting;
    private string _numberInput = "";

    internal MeetingModel(RelaySession session, Activity activity, MeetingPurpose purpose) => (_session, _activity, _purpose) = (session, activity, purpose);

    /// The user has to do something now: a title and a text for a notification.
    internal event Action<string, string>? Attention;

    public bool IsOpen => _meeting is not null;
    /// Nothing goes on without the user.
    public bool NeedsUser => _meeting?.NeedsUser == true;
    public bool IsWaiting => IsOpen && !NeedsUser;
    public bool ShowsNumber => _meeting?.Stage == MeetingStage.ShowNumber;
    public bool AsksNumber => _meeting?.Stage == MeetingStage.EnterNumber;
    public bool AsksConfirmation => _meeting?.Stage == MeetingStage.Confirm;
    /// A guest cannot stop the last step, because the other device may have added it already.
    public bool CanCancel => _meeting is { Stage: not MeetingStage.Confirm } and not { Stage: MeetingStage.Finishing, IsHost: false };

    /// The number that the user types on the other device.
    public string Number => SixDigits.Spaced(_meeting?.Number ?? "");
    public string Title => _meeting switch
    {
        null or { Stage: MeetingStage.ShowNumber } => "",
        { Stage: MeetingStage.Waiting } => IsRequest ? "Waiting for the other device…" : "Connecting to the other device…",
        { Stage: MeetingStage.EnterNumber } => $"Type the number that {_meeting.DeviceName} shows",
        { Stage: MeetingStage.Confirm } => "Did the other device accept the number?",
        { IsAccepted: true } => "The number is right. Confirm it on the other device now.",
        _ => "Connecting the devices…",
    };
    public bool HasTitle => Title.Length > 0;
    public string Detail => _meeting?.Stage switch
    {
        MeetingStage.Waiting when IsRequest => "Open the request in SendCopy on a device of the group.",
        MeetingStage.ShowNumber => "Type this number on the other device. It shows that nobody is in between.",
        MeetingStage.EnterNumber => "It is on the screen of the other device.",
        MeetingStage.Confirm => "Say yes only if you see it there.",
        _ => "",
    };
    public bool HasDetail => Detail.Length > 0;

    public string NumberInput
    {
        get => _numberInput;
        set { if (Set(ref _numberInput, value)) Raise(nameof(CanContinue)); }
    }
    public bool CanContinue => AsksNumber && SixDigits.Normalize(NumberInput).Length == SixDigits.Length;

    /// A member of the group has to open the request of this PC.
    private bool IsRequest => _meeting is { IsHost: false, Purpose: MeetingPurpose.Join };

    /// Sends the number that the user typed.
    public Task ContinueAsync() => CanContinue
        ? _activity.RunAsync("Checking the number…", () => _session.Meetings.EnterNumberAsync(SixDigits.Normalize(NumberInput)))
        : Task.CompletedTask;

    public Task ConfirmAsync() => _activity.RunAsync("Connecting the devices…", _session.Meetings.ConfirmNumberAsync);

    /// Works also while another action runs.
    public async Task CancelAsync()
    {
        try { await _session.Meetings.CancelAsync(); }
        catch (Exception error) { _activity.Note(error.Message); }
    }

    internal void Refresh()
    {
        var before = _meeting;
        var now = _session.Meetings.Current is { } meeting && meeting.Purpose == _purpose ? meeting : null;
        if (now == before) return;
        _meeting = now;
        if (now?.Stage != before?.Stage) NumberInput = "";
        foreach (var name in new[]
        {
            nameof(IsOpen), nameof(NeedsUser), nameof(IsWaiting), nameof(ShowsNumber), nameof(AsksNumber), nameof(AsksConfirmation), nameof(CanCancel),
            nameof(Number), nameof(Title), nameof(HasTitle), nameof(Detail), nameof(HasDetail), nameof(CanContinue),
        }) Raise(name);
        if (NeedsUser && now!.Stage != before?.Stage) Attention?.Invoke(ShowsNumber ? "SendCopy shows a number" : Title, Detail);
    }
}
