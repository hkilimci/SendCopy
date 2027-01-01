using System.Collections.Immutable;
using System.Text;
using System.Text.Json;
using SendCopy.Domain;

namespace SendCopy.Session;

/// `Reconnecting` means that the core restores a lost connection on its own.
public enum ConnectionState { Disconnected, Connecting, Online, Reconnecting }

public sealed record SessionOptions(string DataFolder, string DefaultReceiveFolder, string DeviceName);

/// `KeepDays` limits the age of unpinned history. 0 keeps it until the size limit. `OwnServer` is the address that
/// the user typed, which stays while the PC uses the relay of SendCopy. An empty `DeviceName` uses the name of the PC.
/// `SharesCopies` sends copied text to the group by itself, and `CopiesReceived` puts received clipboard content on the
/// clipboard. `DismissedContacts` are suggestions to save a device that the user does not want to see again.
public sealed record SessionSettings(
    string Server = "", bool AutoConnect = false, int KeepDays = 30, string? ReceiveFolder = null, string OwnServer = "", string DeviceName = "",
    bool SharesCopies = false, bool CopiesReceived = true, IReadOnlyCollection<string>? DismissedContacts = null,
    bool AgentsAllowed = false, ImmutableList<string>? AgentFolders = null);

/// Text of a saved device that the user has to accept first.
public sealed record TextOffer(string Id, string Text, string SenderName);

/// The connection to the relay and the group of this device. It owns all other parts of the session.
///
/// The UI thread creates the session and makes every call. All state changes and events happen on
/// that thread, so nothing here needs a lock. Methods throw `CoreFailure` or `SessionException`
/// with a message for the user.
public sealed class RelaySession : IAsyncDisposable
{
    public const int MaxDeviceName = 60;
    /// The core keeps as many texts that wait for an answer.
    private const int MaxTexts = 16;
    private const string SettingsName = "settings";
    private static readonly TimeSpan ConnectPause = TimeSpan.FromSeconds(10), ListenPause = TimeSpan.FromSeconds(3), ExpiryPause = TimeSpan.FromMinutes(10);

    private readonly ICore _core;
    private readonly byte[] _seed;
    private readonly Vault _vault;
    private readonly SessionOptions _options;
    private readonly TimeProvider _time;
    private readonly GroupText _groupText = new();
    private readonly Reading _devices;
    /// The event about a new device can come before the device is in the list of the group.
    private ImmutableList<Newcomer> _newcomers = [];
    /// The relay that this device should be connected to. Null after the user disconnects.
    private string? _wanted;
    private DateTimeOffset _nextConnect, _nextExpiry;
    /// The name that the core has.
    private string _announcedName = "";
    /// Changes with each connection, so that the event loop of an old one stops.
    private int _connection;
    private bool _busy, _isConnecting;
    private string? _connectProblem;

    public RelaySession(
        SessionOptions options, ISecretStore secrets, ICore core, TimeProvider? time = null, Func<byte[]>? generateSeed = null, IPictureReader? pictures = null)
    {
        if (SynchronizationContext.Current is null) throw new InvalidOperationException("Create the session on the UI thread.");
        (_options, _core, _time) = (options, core, time ?? TimeProvider.System);
        _vault = Vault.Open(options.DataFolder, secrets);
        _seed = DeviceSeed.LoadOrCreate(secrets, generateSeed);
        _devices = new(ReadDevicesAsync);
        Settings = _vault.LoadJson<SessionSettings>(SettingsName) ?? new();
        History = new(new(_vault, pictures?.Languages), pictures, _time, Events);
        Transfers = new(core, _vault, History, () => ReceiveFolder, _time, Events);
        Meetings = new(core, _time, Events);
        Codes = new(core, Transfers, Meetings, _time, Events);
        Known = new(core, _devices);
        Traffic = new(core, Events);
        Events.ClipReceived += entry => _groupText.Received(PortableText(entry));
        Meetings.Done += Met;
        _wanted = Settings is { AutoConnect: true, Server.Length: > 0 } ? Settings.Server : null;
    }

    public SessionEvents Events { get; } = new();
    public HistoryLibrary History { get; }
    public TransferManager Transfers { get; }
    public Meetings Meetings { get; }
    public OneTimeCodes Codes { get; }
    public KnownDevices Known { get; }
    public RelayTraffic Traffic { get; }

    public SessionSettings Settings { get; private set; }
    public ConnectionState State { get; private set; }
    /// True until the user disconnects. While it is true, a failed connection is tried again.
    public bool WantsConnection => _wanted is not null;
    /// The core cannot open the keys of this device. The user has to decide before the next attempt:
    /// `StartAgainAsync` or `DisconnectAsync`.
    public bool IsDamaged { get; private set; }
    /// Folder for files from other devices.
    public string ReceiveFolder => Settings.ReceiveFolder ?? _options.DefaultReceiveFolder;
    /// What other devices call this PC.
    public string DeviceName => NameOr(Settings.DeviceName);
    /// Null when this device is not in a group.
    public DeviceGroup? Group { get; private set; }
    /// The other devices of the group.
    public ImmutableList<Peer> Peers => Group?.Members ?? [];
    /// Devices that have just come into the group, until the user has seen them.
    public IEnumerable<Newcomer> Newcomers => _newcomers.Where(n => Peers.Exists(p => p.Id == n.Id));
    /// Texts that wait for an answer, oldest first.
    public ImmutableList<TextOffer> TextOffers { get; private set; } = [];

    /// The host calls this twice a second.
    public void Tick()
    {
        var now = _time.GetUtcNow();
        if (now >= _nextExpiry) ExpireHistory();
        if (State == ConnectionState.Disconnected && _wanted is { } server && !IsDamaged && !_busy && now >= _nextConnect) Events.Watch(RetryConnectAsync(server));
        // Also without a connection, because a code ends by the clock.
        Codes.Tick();
        if (State == ConnectionState.Online)
        {
            Meetings.Tick();
            // The words can also change while a new code is on its way.
            Meetings.CheckGroupCode(Group);
        }
        Transfers.Tick();
    }

    public void ChangeSettings(Func<SessionSettings, SessionSettings> change)
    {
        var next = change(Settings);
        _vault.SaveJson(SettingsName, next);
        Settings = next;
        ExpireHistory();
        Events.Change();
    }

    /// Connects to a relay. If it fails, `Tick` tries again until `DisconnectAsync`.
    public Task ConnectAsync(string server) => ConnectAsync(server, reset: false);

    /// Connects as a new device, because the keys of the old one are lost. It has to join its group again.
    public Task StartAgainAsync() => ConnectAsync(_wanted ?? Settings.Server, reset: true);

    private Task ConnectAsync(string server, bool reset) => Exclusive(async () =>
    {
        var address = RelayAddress.Normalize(server) ?? throw new SessionException("Enter a relay address with https://. Only this PC can be reached without it.");
        _wanted = address;
        await DetachAsync();
        SetState(ConnectionState.Connecting);
        var connection = _connection;
        Transfers.CoreRelay = address;
        try
        {
            _announcedName = DeviceName;
            _isConnecting = true;
            try { await _core.ConnectAsync(new(address, Path.Combine(_options.DataFolder, "core"), _announcedName, reset), _seed); }
            finally { _isConnecting = false; }
            // The core finishes an attempt even when the user disconnects meanwhile.
            if (connection != _connection) throw new SessionException("The connection was interrupted.");
        }
        catch (Exception error)
        {
            _nextConnect = _time.GetUtcNow() + ConnectPause;
            await DetachAsync();
            if (_wanted is null || error is not CoreFailure { Error.Reason: "state_damaged" }) throw;
            IsDamaged = true;
            Events.Change();
            return;
        }
        _connectProblem = null;
        SetState(ConnectionState.Online);
        Events.Watch(ListenAsync(connection));
        Refresh();
        // Last, because the connection works even when the settings cannot be saved.
        ChangeSettings(s => s with { Server = address, AutoConnect = true, OwnServer = address == RelayAddress.SendCopy ? s.OwnServer : address });
    });

    /// Also ends an attempt to connect, because that can take long while the relay does not answer.
    public Task DisconnectAsync()
    {
        return State == ConnectionState.Connecting ? EndAsync() : Exclusive(EndAsync);

        async Task EndAsync()
        {
            _wanted = null;
            Transfers.Consent.Withdraw();
            await DetachAsync();
            ChangeSettings(s => s with { AutoConnect = false });
        }
    }

    /// An empty name returns to the name of the PC.
    public async Task RenameAsync(string input)
    {
        var typed = input.Trim();
        if (State == ConnectionState.Online) await AnnounceAsync(NameOr(typed));
        ChangeSettings(s => s with { DeviceName = typed });
    }

    public Task CreateGroupAsync() => Exclusive(async () =>
    {
        RequireGroup(false);
        await ChangeGroupAsync(new { op = "create_group" });
    });

    /// Asks a group to let this PC in. A member has to open the request first, and then `Meetings` tells what the user has to do.
    public Task JoinGroupAsync(string pairingCode) => Exclusive(async () =>
    {
        RequireGroup(false);
        await Meetings.EnterCodeAsync(pairingCode.Trim().ToLowerInvariant());
    });

    /// Shows the code that lets one device into the group.
    public async Task ShowGroupCodeAsync()
    {
        RequireGroup(true);
        // The core shows only one code at a time.
        if (Codes.IsSharing) throw new SessionException("Cancel the current one-time code first.");
        await Meetings.ShowGroupCodeAsync();
    }

    public Task LeaveGroupAsync() => Exclusive(async () =>
    {
        RequireGroup(true);
        await ChangeGroupAsync(new { op = "leave_group" });
    });

    /// For a group that this PC cannot leave. It also works without the relay, as long as the core has its state. The other
    /// devices still see this PC until one of them removes it.
    public Task ForgetGroupAsync() => Exclusive(() => ChangeGroupAsync(new { op = "forget_group" }, CoreLane.Local));

    public Task RemoveDeviceAsync(Peer peer) => Exclusive(async () =>
    {
        RequireGroup(true);
        await ChangeGroupAsync(new { op = "remove_device", deviceId = peer.Id });
    });

    /// Takes back that a device came into the group, with every device that it brought.
    public Task UndoJoinAsync(Newcomer newcomer) => Exclusive(async () =>
    {
        RequireGroup(true);
        await ChangeGroupAsync(new { op = "undo_join", deviceId = newcomer.Id });
        Dismiss(newcomer);
    });

    /// The user has seen this new device.
    public void Dismiss(Newcomer newcomer)
    {
        _newcomers = _newcomers.Remove(newcomer);
        Events.Change();
    }

    /// Lets the verification codes of a phone in the group reach this PC, or not.
    public async Task AllowCodesAsync(Peer phone, bool allow)
    {
        try { await _core.CallAsync(new { op = "allow_codes", deviceId = phone.Id, allow }, CoreLane.Local); }
        finally { await _devices.RunAsync(); }
    }

    /// Accepted text arrives in the history.
    public Task AnswerTextAsync(TextOffer offer, bool accept) => Exclusive(async () =>
    {
        // It is also over when the answer fails, because then the core does not have it any more.
        TextOffers = TextOffers.Remove(offer);
        Events.Change();
        var answer = await _core.CallAsync(new { op = "answer_text", messageId = offer.Id, accept });
        if (answer.Text("text") is { } text) Receive(text, offer.SenderName);
    });

    /// Sends copied text to the group when the user wants that. Files and pictures stay here.
    public void ShareCopy(ClipEntry entry)
    {
        if (!Settings.SharesCopies || State != ConnectionState.Online || Group is not { IsUsable: true } || !Peers.Any(p => p.IsOnline)) return;
        if (entry.Kind is not (ClipKind.Text or ClipKind.RichText) || _groupText.Next(PortableText(entry)) is not { } text) return;
        Events.Watch(SendAsync(), "The copied text did not reach your group: ");

        async Task SendAsync()
        {
            JsonElement answers;
            // On its own thread, because it waits for the receipts.
            try { answers = await _core.CallAsync(new { op = "send_text_to_group", text }, CoreLane.Own); }
            catch
            {
                _groupText.Failed(text);
                throw;
            }
            var states = answers.EnumerateArray().Select(a => (Id: a.Text("deviceId"), State: a.Text("state"))).ToList();
            if (!states.Any(s => s.State is "received" or "accepted" or "waiting")) _groupText.Failed(text);
            // Nobody expects the text on a device that is offline.
            foreach (var (id, state) in states)
                if (ProblemOf(state, Peers.Find(p => p.Id == id)?.Name ?? "Another device") is { } problem) Events.Notify(problem);
        }
    }

    /// The caller gets the receipts without putting the text on the clipboard or in the history.
    public async Task<(List<string> Sent, List<string> Problems)> SendGroupTextAsync(string text, string? device)
    {
        RequireGroup(true);
        if (Group is not { IsUsable: true }) throw new SessionException("The group is not ready.");
        var peers = Peers;
        if (device is not null && !peers.Any(p => p.Id == device && p.IsOnline)) throw new SessionException("The device is offline.");
        text = text.Replace("\r\n", "\n");
        object command = device is null ? new { op = "send_text_to_group", text } : new { op = "send_text", text, deviceId = device, inGroup = true };
        var answer = await _core.CallAsync(command, CoreLane.Own);
        List<string> sent = [], problems = [];
        IEnumerable<JsonElement> receipts = device is null ? answer.EnumerateArray() : [answer];
        foreach (var receipt in receipts)
        {
            var name = peers.Find(p => p.Id == receipt.Text("deviceId"))?.Name ?? "Another device";
            var state = receipt.Text("state");
            if (state is "received" or "accepted") sent.Add(name);
            else if (ProblemOf(state, name) is { } problem) problems.Add(problem);
        }
        return (sent, problems);
    }

    /// Saves the history and closes the connection. Transfers continue after the next start.
    public async ValueTask DisposeAsync()
    {
        _wanted = null;
        _connection++;
        Transfers.Offline();
        await History.FlushAsync();
        _core.Dispose();
    }

    /// Reports a problem once, not at each attempt.
    private async Task RetryConnectAsync(string server)
    {
        try { await ConnectAsync(server); }
        // The user ended the attempt.
        catch (Exception) when (_wanted is null) { }
        catch (Exception error) when (error.Message == _connectProblem) { }
        catch (Exception error)
        {
            _connectProblem = error.Message;
            throw;
        }
    }

    private async Task DetachAsync()
    {
        _connection++;
        Codes.Drop();
        Meetings.Clear();
        Known.Clear();
        (Group, _newcomers, TextOffers, IsDamaged) = (null, [], [], false);
        GoOffline(ConnectionState.Disconnected);
        // On its own thread, because the command thread may wait for the relay.
        await _core.CallAsync(new { op = "disconnect" }, CoreLane.Own);
        // An attempt that still runs connects the core once more.
        if (!_isConnecting) Transfers.CoreRelay = null;
    }

    /// Waits for relay events. The core reconnects while this waits.
    private async Task ListenAsync(int connection)
    {
        while (connection == _connection)
        {
            try
            {
                var relayEvent = await _core.CallAsync(new { op = "next_event", timeoutMs = 25_000 }, CoreLane.Events);
                if (connection == _connection) Handle(relayEvent.Text("name") ?? "", relayEvent.GetProperty("data"));
            }
            catch (CoreFailure failure) when (failure.Error.Code == "timeout") { }
            catch (CoreFailure)
            {
                if (connection != _connection) return;
                GoOffline(ConnectionState.Reconnecting);
                await Task.Delay(ListenPause, _time);
            }
            catch (Exception error) when (connection == _connection) { Events.Notify(error.Message); }
        }
    }

    private void Handle(string name, JsonElement data)
    {
        switch (name)
        {
            case "core-offline":
                GoOffline(ConnectionState.Reconnecting);
                break;
            case "core-resync":
                SetState(ConnectionState.Online);
                Refresh();
                break;
            case "devices-changed":
                Events.Watch(_devices.RunAsync());
                break;
            case "offers-changed":
                Events.Watch(Transfers.RefreshOffersAsync());
                break;
            case "requests-changed":
                Events.Watch(Meetings.RefreshRequestsAsync());
                break;
            case "meeting":
                Meetings.Follow(data);
                break;
            case "member-added":
                if (data.Text("deviceId") is not { } added) break;
                _newcomers = _newcomers.RemoveAll(n => n.Id == added).Add(new(added, data.Text("deviceName") ?? "A new device", data.Text("addedBy")));
                Events.Change();
                break;
            case "removed-from-group":
                Events.Notify(data.Text("by") is { } by ? $"{by} removed this device from the group." : "This device is no longer in the group.");
                Events.Watch(_devices.RunAsync());
                break;
            case "relay-usage-warning":
                Traffic.Warn(data);
                break;
            case "text":
                if (data.Text("text") is { Length: > 0 } text) Receive(text, SenderName(data));
                break;
            case "text-waiting":
                if (data.Text("messageId") is not { } id) break;
                TextOffers = [.. TextOffers.TakeLast(MaxTexts - 1), new(id, data.Text("text") ?? "", SenderName(data))];
                Events.Change();
                break;
            case "text-answered":
                if (!data.Flag("accepted")) Events.Notify(ProblemOf("declined", SenderName(data))!);
                break;
            case "code":
                if (data.Text("code") is not { } code) break;
                var source = new[] { data.Text("source"), data.Text("app") }.FirstOrDefault(name => !string.IsNullOrEmpty(name));
                Events.Receive(new VerificationCode(code, source ?? "a message", SenderName(data)));
                break;
        }
    }

    /// Events are only hints, so everything that the core knows is read again after a gap.
    private void Refresh()
    {
        Transfers.Online(_wanted!);
        Events.Watch(_devices.RunAsync());
        Meetings.Refresh();
        Events.Watch(AnnounceAsync(DeviceName), "Other devices still see the old name: ");
        Traffic.Refresh();
    }

    private void GoOffline(ConnectionState state)
    {
        Transfers.Offline();
        Known.Offline();
        Meetings.Offline();
        Traffic.Offline();
        Group = Group?.Offline();
        SetState(state);
    }

    private async Task ReadDevicesAsync()
    {
        var connection = _connection;
        var devices = await _core.CallAsync(new { op = "devices" }, CoreLane.Local);
        if (connection != _connection) return;
        Group = ParseGroup(devices);
        Known.Show(devices);
        if (Group is null) _newcomers = [];
        Meetings.CheckGroupCode(Group);
        Events.Change();
    }

    /// Reads the devices again also after a failure, because the group can have changed.
    private async Task ChangeGroupAsync(object command, CoreLane lane = CoreLane.Command)
    {
        try { await _core.CallAsync(command, lane); }
        finally { await _devices.RunAsync(); }
    }

    /// Two devices know each other now.
    private void Met(Meeting meeting, string deviceId, string deviceName)
    {
        // The event about the new member brings its own card.
        if (meeting is { Purpose: MeetingPurpose.Join, IsHost: true }) Meetings.HideGroupCode();
        else if (meeting.Purpose == MeetingPurpose.Join) Events.Notify($"This device is now in a group with {deviceName}.");
        else
        {
            if (meeting.IsHost) Codes.Met(meeting.Code, deviceId, deviceName);
            else Events.Notify($"Connected to {deviceName}. The content arrives now.");
            // A new code brings back a suggestion that the user has dismissed.
            if (Settings.DismissedContacts?.Contains(deviceId) == true)
                ChangeSettings(s => s with { DismissedContacts = [.. s.DismissedContacts!.Where(id => id != deviceId)] });
        }
    }

    private void Receive(string text, string senderName)
    {
        var entry = ClipEntry.Content([new(ClipFormat.Text, LineEnds.ToWindows(Encoding.UTF8.GetBytes(text)))], senderName, _time.GetUtcNow());
        History.Add(entry);
        Events.Receive(entry);
    }

    /// The core signs in again with the last name that it knows, so a name that the user changed while it was offline follows here.
    private async Task AnnounceAsync(string name)
    {
        if (name == _announcedName) return;
        await _core.CallAsync(new { op = "rename", deviceName = name, platform = "windows" });
        _announcedName = name;
    }

    private void ExpireHistory()
    {
        _nextExpiry = _time.GetUtcNow() + ExpiryPause;
        if (Settings.KeepDays > 0) History.RemoveOlderThan(TimeSpan.FromDays(Settings.KeepDays));
    }

    private void RequireGroup(bool member)
    {
        if (State != ConnectionState.Online) throw new SessionException("SendCopy is not connected.");
        if (Group is not null != member) throw new SessionException(member ? "This PC is not in a group." : "Leave the current group first.");
    }

    /// Actions that change the connection or the group do not overlap.
    private async Task Exclusive(Func<Task> action)
    {
        if (_busy) throw new SessionException("Wait until the current action is finished.");
        _busy = true;
        try { await action(); }
        finally { _busy = false; }
    }

    private void SetState(ConnectionState state)
    {
        State = state;
        Events.Change();
    }

    private string NameOr(string typed) => typed.Length > 0 ? typed : _options.DeviceName;

    /// The text with the line ends that other devices use.
    private static string? PortableText(ClipEntry entry) =>
        entry.Part(ClipFormat.Text) is { } text ? Encoding.UTF8.GetString(LineEnds.ToPortable(text.Data)) : null;

    private static string SenderName(JsonElement data) => data.Text("deviceName") is { Length: > 0 } name ? name : "another device";

    /// What the user should know about a text for this device. Null when there is nothing to say.
    private static string? ProblemOf(string? state, string name) => state switch
    {
        "waiting" => $"{name} has to accept the text.",
        "declined" => $"{name} declined the text.",
        "unconfirmed" => $"{name} may not have received the text.",
        _ => null,
    };

    /// Null when this device is not in a group.
    private static DeviceGroup? ParseGroup(JsonElement devices)
    {
        if (!devices.TryGetProperty("group", out var group) || group.ValueKind != JsonValueKind.Object) return null;
        var warning = group.TryGetProperty("warning", out var found) && found.ValueKind == JsonValueKind.Object ? new GroupWarning(found.Text("deviceName")) : null;
        return new(group.Text("pairingCode"), group.Flag("isStopped"), warning, [.. group.List("members").Select(ParsePeer)]);
    }

    private static Peer ParsePeer(JsonElement device) => new(
        device.GetProperty("deviceId").GetString()!, device.Text("deviceName") ?? "Device", device.Text("platform") ?? "",
        device.Flag("isConnected"), SendsCodes: device.Flag("sendsCodes"));
}
