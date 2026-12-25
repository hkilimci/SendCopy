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

    internal void Update(Peer peer)
    {
        if (!Set(ref _peer, peer, nameof(Peer))) return;
        Raise(nameof(Name));
        Raise(nameof(IsOnline));
        Raise(nameof(Detail));
    }
}

/// A device that asks to join the group.
public sealed class JoinRow(JoinRequest request)
{
    public JoinRequest Request => request;
    public string Title => $"{request.Name} wants to join your group";
    public string Detail => Texts.Platform(request.Platform);
}

/// The connection to the relay, and the group of this PC.
public sealed class DevicesModel : Observable
{
    private readonly RelaySession _session;
    private readonly Activity _activity;
    private string _serverInput, _nameInput;
    private bool _usesOwnRelay;
    private PairingWords _words = PairingWords.Empty;
    private (ConnectionState, bool, string?, string?, int, int, int) _shown;

    internal DevicesModel(RelaySession session, Activity activity)
    {
        var settings = session.Settings;
        (_session, _activity, _nameInput) = (session, activity, session.DeviceName);
        _usesOwnRelay = settings.Server.Length > 0 && settings.Server != RelayAddress.SendCopy;
        // Older versions saved only the relay that they used.
        _serverInput = settings.OwnServer.Length == 0 && _usesOwnRelay ? settings.Server : settings.OwnServer;
    }

    /// Another device wants to join: a title and a text for a notification.
    public event Action<string, string>? Attention;

    public ObservableCollection<PeerRow> Peers { get; } = [];
    public ObservableCollection<JoinRow> Requests { get; } = [];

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
    /// The boxes for the words of a pairing code.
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
        _ => _session.WantsConnection ? "Offline. SendCopy tries again." : "Offline",
    };
    /// One line for the panel.
    public string Summary => !IsOnline ? "Local clipboard" : Peers.Count(p => p.IsOnline) is var online && online == 1 ? "1 device online" : $"{online} devices online";

    public bool HasGroup => IsOnline && _session.PairingCode is not null;
    /// A member of the group must accept this PC first.
    public bool IsWaiting => IsOnline && !HasGroup && _session.Joining is not null;
    public bool NeedsGroup => IsOnline && !HasGroup && !IsWaiting;
    public bool HasNoPeers => HasGroup && Peers.Count == 0;
    public bool HasRequests => Requests.Count > 0;
    public string PairingCode => _session.PairingCode ?? "";
    public bool CanJoin => Words.IsComplete;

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
    public Task LeaveGroupAsync() => _activity.RunAsync("Leaving the group…", _session.LeaveGroupAsync);
    public Task RemoveAsync(PeerRow peer) => _activity.RunAsync($"Removing {peer.Name}…", () => _session.RemoveDeviceAsync(peer.Peer));
    public Task CancelJoinAsync() => _activity.RunAsync("Cancelling…", _session.CancelJoinAsync);
    public Task AnswerAsync(JoinRow row, bool accept) => _activity.RunAsync("Answering…", () => _session.AnswerJoinAsync(row.Request, accept));

    public async Task JoinGroupAsync()
    {
        if (CanJoin && await _activity.RunAsync("Joining the group…", () => _session.JoinGroupAsync(Words.Code))) Words = PairingWords.Empty;
    }

    internal void Refresh()
    {
        Peers.Sync(_session.Peers, r => r.Peer.Id, p => p.Id, p => new(p), (row, peer) => row.Update(peer));
        var added = _session.JoinRequests.Where(request => Requests.All(row => row.Request.DeviceId != request.DeviceId)).ToList();
        Requests.Sync(_session.JoinRequests, r => r.Request, r => r, r => new(r), (_, _) => { });
        var now = (_session.State, _session.WantsConnection, _session.PairingCode, _session.Joining, Peers.Count, Peers.Count(p => p.IsOnline), Requests.Count);
        if (now != _shown)
        {
            _shown = now;
            foreach (var name in new[]
            {
                nameof(IsOnline), nameof(IsOffline), nameof(CanEditServer), nameof(ConnectLabel), nameof(ConnectionText), nameof(Summary), nameof(HasGroup),
                nameof(IsWaiting), nameof(NeedsGroup), nameof(HasNoPeers), nameof(HasRequests), nameof(PairingCode),
            }) Raise(name);
        }
        foreach (var request in added) Attention?.Invoke($"{request.Name} wants to join your group", "Open SendCopy to accept or decline it.");
    }
}
