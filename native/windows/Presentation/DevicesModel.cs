using System.Collections.ObjectModel;
using SendCopy.Domain;
using SendCopy.Session;

namespace SendCopy.Presentation;

/// Another device of the group.
public sealed class PeerRow(Peer peer) : Observable
{
    private Peer _peer = peer;

    public Peer Peer => _peer;
    public string Name => _peer.Name;
    public bool IsOnline => _peer.IsOnline;
    public string Detail => _peer.IsOnline ? Texts.Platform(_peer.Platform) : $"{Texts.Platform(_peer.Platform)} · offline";
    /// It can send the verification codes of its messages.
    public bool HasCodes => _peer.Platform is "android" or "ios";
    public bool UsesShortcuts => _peer.Platform == "ios";
    public bool UsesAndroid => _peer.Platform == "android";
    public bool SendsCodes => _peer.SendsCodes;
    public string CodesText => $"Codes from messages on {Name} go to the clipboard for 60 seconds.";

    internal void Update(Peer peer)
    {
        if (!Set(ref _peer, peer, nameof(Peer))) return;
        foreach (var name in new[] { nameof(Name), nameof(IsOnline), nameof(Detail), nameof(HasCodes), nameof(UsesShortcuts), nameof(UsesAndroid), nameof(SendsCodes), nameof(CodesText) }) Raise(name);
    }

    /// The switch shows the choice of the user before the core has it. This returns to the state that is valid.
    internal void RestoreCodes() => Raise(nameof(SendsCodes));
}

/// A device that asks to join the group. Its name is not known yet.
public sealed class JoinRow(JoinRequest request)
{
    public const string Question = "A new device wants to join your group", Advice = "Open this only if you are adding a device now.";
    public JoinRequest Request => request;
    public string Title => Question;
    public string Detail => Advice;
}

/// A device that has just come into the group.
public sealed class NewcomerRow(Newcomer newcomer)
{
    public Newcomer Newcomer => newcomer;
    public string Title => $"{newcomer.Name} joined your group.";
    public string Detail => newcomer.AddedBy is { } name ? $"{name} added it." : "";
    public bool HasDetail => Detail.Length > 0;
    /// This PC has added it.
    public bool CanUndo => newcomer.AddedBy is null;
}

/// The connection to the relay, and the group of this PC.
public sealed class DevicesModel : Observable
{
    private readonly RelaySession _session;
    private readonly Activity _activity;
    private string _serverInput, _nameInput;
    private bool _usesOwnRelay;
    private PairingWords _words = PairingWords.Empty;
    private GroupCode? _code;
    private (ConnectionState, bool, bool IsDamaged, bool, bool HasWarning, string, bool, int, int, int, int) _shown;

    internal DevicesModel(RelaySession session, Activity activity)
    {
        var settings = session.Settings;
        (_session, _activity, _nameInput) = (session, activity, session.DeviceName);
        _usesOwnRelay = settings.Server.Length > 0 && settings.Server != RelayAddress.SendCopy;
        _serverInput = settings.OwnServer;
        Meeting = new(session, activity, MeetingPurpose.Join);
        Meeting.Attention += (title, text) => Attention?.Invoke(title, text);
    }

    /// Something about the group or the keys of this PC needs the user: a title and a text for a notification.
    public event Action<string, string>? Attention;

    /// How this PC joins a group, or lets another device in.
    public MeetingModel Meeting { get; }
    public ObservableCollection<PeerRow> Peers { get; } = [];
    public ObservableCollection<JoinRow> Requests { get; } = [];
    public ObservableCollection<NewcomerRow> Newcomers { get; } = [];

    /// False uses the relay of SendCopy.
    public bool UsesOwnRelay { get => _usesOwnRelay; set => Set(ref _usesOwnRelay, value); }
    /// The address of the own relay.
    public string ServerInput { get => _serverInput; set => Set(ref _serverInput, value); }
    public string NameInput
    {
        get => _nameInput;
        set { if (Set(ref _nameInput, value)) Raise(nameof(CanRename)); }
    }
    public bool CanRename => NameInput.Trim() != _session.DeviceName;
    /// The boxes for the words of a group.
    public PairingWords Words
    {
        get => _words;
        private set
        {
            _words = value;
            Raise();
            Raise(nameof(CanJoin));
        }
    }

    public bool IsOnline => _session.State == ConnectionState.Online;
    public bool IsOffline => !IsOnline;
    public bool CanEditServer => !_session.WantsConnection;
    public string ConnectLabel => _session.WantsConnection ? "Disconnect" : "Connect";
    public string ConnectionText => _session.State switch
    {
        ConnectionState.Online => "Connected",
        ConnectionState.Connecting => "Connecting…",
        ConnectionState.Reconnecting => "Connection lost. Reconnecting…",
        _ when IsDamaged => "Waiting for your answer",
        _ => _session.WantsConnection ? "Offline. SendCopy tries again." : "Offline",
    };
    /// One line for the panel.
    public string Summary => !IsOnline ? "Local clipboard" : Peers.Count(p => p.IsOnline) is var online && online == 1 ? "1 device online" : $"{online} devices online";

    /// The core cannot open the keys of this PC, so the user has to decide.
    public bool IsDamaged => _session.IsDamaged;
    public bool HasGroup => IsOnline && _session.Group is not null;
    public bool NeedsGroup => IsOnline && !HasGroup && !Meeting.IsOpen;
    public bool HasNoPeers => HasGroup && Peers.Count == 0;
    /// One device after the other: the requests wait while this PC meets a device.
    public bool HasRequests => Requests.Count > 0 && _session.Meetings.Current is null;
    public bool HasNewcomers => Newcomers.Count > 0;
    /// How many things on the page of the devices wait for the user.
    public int WaitingCount => (HasRequests ? Requests.Count : 0) + Newcomers.Count + (Meeting.NeedsUser ? 1 : 0) + (IsDamaged ? 1 : 0);
    /// Why nothing can be sent to the group. Empty when it works.
    public string GroupProblem => _session.Group switch
    {
        { Warning: { DeviceName: { } name } } =>
            $"{name} knows a different version of this group, so nothing is sent. Leave the group on one of the two devices and join again.",
        { Warning: not null } => "The devices of this group do not agree on its members, so nothing is sent. Leave the group and join again.",
        { IsStopped: true } => "Checking the group…",
        _ => "",
    };
    public bool HasGroupProblem => HasGroup && GroupProblem.Length > 0;
    public bool CanAddDevice => HasGroup && _session.Group is { IsUsable: true, PairingCode: not null };
    /// The relay is away, but the core still knows the group.
    public bool CanForgetGroup => _session.State == ConnectionState.Reconnecting && _session.Group is not null;
    public bool CanJoin => Words.IsComplete;

    /// The window with the code of the group is open.
    public bool HasCode => _code is not null;
    /// While a device joins, the window shows the meeting instead.
    public bool ShowsCode => HasCode && !Meeting.IsOpen && !HasRequests;
    /// Otherwise the page itself shows it.
    public bool ShowsMeeting => !HasCode && (Meeting.IsOpen || HasRequests);
    public string CodeQr => _code?.Qr ?? "";
    public string CodeWords => _code?.Words ?? "";

    public Task ToggleConnectionAsync() => _session.WantsConnection
        ? _activity.RunAsync("Disconnecting…", _session.DisconnectAsync)
        : _activity.RunAsync("Connecting…", async () =>
        {
            await _session.ConnectAsync(UsesOwnRelay ? ServerInput : RelayAddress.SendCopy);
            // Shows the spelling that the session uses.
            if (UsesOwnRelay) ServerInput = _session.Settings.OwnServer;
        });

    /// An empty name returns to the name of the PC.
    public async Task RenameAsync()
    {
        if (CanRename && await _activity.RunAsync("Saving the name…", () => _session.RenameAsync(NameInput))) NameInput = _session.DeviceName;
        Raise(nameof(CanRename));
    }

    /// Puts typed or pasted text into a box. Returns the box for the next word, or null while the user still types this one.
    public int? TypeWord(int box, string text)
    {
        (Words, var next) = Words.Typed(text, box);
        return next;
    }

    public Task CreateGroupAsync() => _activity.RunAsync("Creating a group…", _session.CreateGroupAsync);
    public Task<bool> LeaveGroupAsync() => _activity.RunAsync("Leaving the group…", _session.LeaveGroupAsync);
    public Task RemoveAsync(PeerRow peer) => _activity.RunAsync($"Removing {peer.Name}…", () => _session.RemoveDeviceAsync(peer.Peer));
    /// For a group that this PC cannot leave.
    public Task ForgetGroupAsync() => _activity.RunAsync("Forgetting the group…", _session.ForgetGroupAsync);
    public Task OpenAsync(JoinRow row) => _activity.RunAsync("Opening the request…", () => _session.Meetings.OpenAsync(row.Request));
    public Task DeclineAsync(JoinRow row) => _activity.RunAsync("Declining…", () => _session.Meetings.DeclineAsync(row.Request));
    public Task UndoAsync(NewcomerRow row) => _activity.RunAsync($"Removing {row.Newcomer.Name}…", () => _session.UndoJoinAsync(row.Newcomer));
    public void Dismiss(NewcomerRow row) => _session.Dismiss(row.Newcomer);

    /// Connects as a new device, because the keys of the old one are lost.
    public Task StartAgainAsync() => _activity.RunAsync("Connecting…", _session.StartAgainAsync);
    public Task StayOfflineAsync() => _activity.RunAsync("Disconnecting…", _session.DisconnectAsync);

    /// Asks for the code of the group. Its window stays open as long as `HasCode` is true. False when there is no code to show.
    public async Task<bool> ShowCodeAsync() => await _activity.RunAsync("Preparing the code…", _session.ShowGroupCodeAsync) && HasCode;
    public void HideCode() => _session.Meetings.HideGroupCode();

    /// Lets the verification codes of a phone reach this PC, or not.
    public async Task AllowCodesAsync(PeerRow row, bool allow)
    {
        if (row.SendsCodes == allow) return;
        if (!await _activity.RunAsync($"Saving {row.Name}…", () => _session.AllowCodesAsync(row.Peer, allow))) row.RestoreCodes();
    }

    public async Task JoinGroupAsync()
    {
        if (CanJoin && await _activity.RunAsync("Joining the group…", () => _session.JoinGroupAsync(Words.Code))) Words = PairingWords.Empty;
    }

    internal void Refresh()
    {
        Meeting.Refresh();
        Peers.Sync(_session.Peers, r => r.Peer.Id, p => p.Id, p => new(p), (row, peer) => row.Update(peer));
        var asked = _session.Meetings.Requests.Any(request => Requests.All(row => row.Request != request));
        Requests.Sync(_session.Meetings.Requests, r => r.Request, r => r, r => new(r), (_, _) => { });
        List<Newcomer> newcomers = [.. _session.Newcomers];
        var joined = newcomers.Where(newcomer => Newcomers.All(row => row.Newcomer != newcomer)).ToList();
        Newcomers.Sync(newcomers, r => r.Newcomer, n => n, n => new(n), (_, _) => { });
        var before = _shown;
        var now = (_session.State, _session.WantsConnection, IsDamaged, _session.Group is not null, _session.Group?.Warning is not null, GroupProblem, CanAddDevice,
            Peers.Count, Peers.Count(p => p.IsOnline), Newcomers.Count, WaitingCount);
        if (now != before)
        {
            _shown = now;
            foreach (var name in new[]
            {
                nameof(IsOnline), nameof(IsOffline), nameof(IsDamaged), nameof(CanEditServer), nameof(ConnectLabel), nameof(ConnectionText), nameof(Summary),
                nameof(HasGroup), nameof(HasNoPeers), nameof(HasNewcomers), nameof(WaitingCount), nameof(GroupProblem),
                nameof(HasGroupProblem), nameof(CanAddDevice), nameof(CanForgetGroup),
            }) Raise(name);
        }
        // These also follow the meeting.
        Raise(nameof(NeedsGroup));
        Raise(nameof(HasRequests));
        if (Set(ref _code, _session.Meetings.GroupCode, nameof(HasCode)))
        {
            Raise(nameof(CodeQr));
            Raise(nameof(CodeWords));
        }
        Raise(nameof(ShowsCode));
        Raise(nameof(ShowsMeeting));

        if (asked) Attention?.Invoke(JoinRow.Question, JoinRow.Advice);
        foreach (var newcomer in joined) Attention?.Invoke("A new device is in your group", new NewcomerRow(newcomer).Title);
        if (_shown.IsDamaged && !before.IsDamaged) Attention?.Invoke("SendCopy cannot connect", "It cannot open the keys of this device. Open SendCopy to decide what to do.");
        if (_shown.HasWarning && !before.HasWarning) Attention?.Invoke("Nothing is sent to your group", GroupProblem);
    }
}
