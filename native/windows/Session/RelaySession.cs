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
    bool SharesCopies = false, bool CopiesReceived = true, IReadOnlyCollection<string>? DismissedContacts = null);

/// Text that another device wants to put into the history.
public sealed record TextOffer(string Id, string Text, string SenderName);

/// The connection to the relay and the group of this device. It owns all other parts of the session.
///
/// The UI thread creates the session and makes every call. All state changes and events happen on
/// that thread, so nothing here needs a lock. Methods throw `CoreFailure` or `SessionException`
/// with a message for the user.
public sealed class RelaySession : IAsyncDisposable
{
    public const int MaxDeviceName = 60;
    private const string SettingsName = "settings";
    private static readonly TimeSpan ConnectPause = TimeSpan.FromSeconds(10), ListenPause = TimeSpan.FromSeconds(3), ExpiryPause = TimeSpan.FromMinutes(10),
        JoinPause = TimeSpan.FromSeconds(30), RequestPause = TimeSpan.FromMinutes(1), TextOfferTime = TimeSpan.FromMinutes(2);

    private readonly ICore _core;
    private readonly ISecretStore _secrets;
    private readonly DeviceIdentity _identity;
    private readonly Vault _vault;
    private readonly SessionOptions _options;
    private readonly TimeProvider _time;
    private readonly GroupText _groupText = new();
    /// The relay that this device should be connected to. Null after the user disconnects.
    private string? _wanted;
    private DateTimeOffset _nextConnect, _nextExpiry, _nextJoinCheck, _nextRequestCheck, _textOfferEnd;
    /// The name that the relay has.
    private string _announcedName = "";
    /// Changes with each connection, so that the event loop of an old one stops.
    private int _connection;
    private bool _busy;
    private string? _connectProblem;

    public RelaySession(
        SessionOptions options, ISecretStore secrets, ICore core, TimeProvider? time = null, Func<byte[]>? generateSeed = null, IPictureReader? pictures = null)
    {
        if (SynchronizationContext.Current is null) throw new InvalidOperationException("Create the session on the UI thread.");
        (_options, _secrets, _core, _time) = (options, secrets, core, time ?? TimeProvider.System);
        _vault = Vault.Open(options.DataFolder, secrets);
        _identity = DeviceIdentity.LoadOrCreate(secrets, generateSeed);
        Settings = _vault.LoadJson<SessionSettings>(SettingsName) ?? new();
        History = new(new(_vault, pictures?.Languages), pictures, _time, Events);
        Transfers = new(core, _vault, History, () => ReceiveFolder, _time, Events);
        Codes = new(core, History, Transfers, _time, Events);
        Known = new(core, Events);
        Traffic = new(core, Events);
        Events.ClipReceived += entry => _groupText.Received(PortableText(entry));
        _wanted = Settings is { AutoConnect: true, Server.Length: > 0 } ? Settings.Server : null;
    }

    public SessionEvents Events { get; } = new();
    public HistoryLibrary History { get; }
    public TransferManager Transfers { get; }
    public OneTimeCodes Codes { get; }
    public KnownDevices Known { get; }
    public RelayTraffic Traffic { get; }

    public SessionSettings Settings { get; private set; }
    public ConnectionState State { get; private set; }
    /// True until the user disconnects. While it is true, a failed connection is tried again.
    public bool WantsConnection => _wanted is not null;
    /// Folder for files from other devices.
    public string ReceiveFolder => Settings.ReceiveFolder ?? _options.DefaultReceiveFolder;
    /// What other devices call this PC.
    public string DeviceName => NameOr(Settings.DeviceName);
    /// Null when this device is not in a group.
    public string? PairingCode { get; private set; }
    /// Pairing code of the group that this device asked to join. A member of the group must accept it.
    public string? Joining { get; private set; }
    /// Devices that ask to join the group. Any member can answer.
    public ImmutableList<JoinRequest> JoinRequests { get; private set; } = [];
    /// The other devices of the group.
    public ImmutableList<Peer> Peers { get; private set; } = [];
    public TextOffer? TextOffer { get; private set; }

    /// The host calls this twice a second.
    public void Tick()
    {
        var now = _time.GetUtcNow();
        if (now >= _nextExpiry) ExpireHistory();
        // The relay forgets it too.
        if (TextOffer is not null && now >= _textOfferEnd)
        {
            TextOffer = null;
            Events.Change();
        }
        if (State == ConnectionState.Disconnected && _wanted is { } server && !_busy && now >= _nextConnect) Events.Watch(RetryConnectAsync(server));
        if (State == ConnectionState.Online)
        {
            Codes.Tick();
            // The relay also announces both, but an announcement can get lost.
            if (Joining is not null && now >= _nextJoinCheck) Events.Watch(CheckJoinAsync());
            if (PairingCode is not null && now >= _nextRequestCheck) Events.Watch(RefreshJoinRequestsAsync());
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

    /// Connects to a relay and returns to the group of this device there. If it fails, `Tick` tries again until `DisconnectAsync`.
    public Task ConnectAsync(string server) => Exclusive(async () =>
    {
        var address = RelayAddress.Normalize(server) ?? throw new SessionException("Enter a relay address with https://. Only this PC can be reached without it.");
        _wanted = address;
        await DetachAsync();
        SetState(ConnectionState.Connecting);
        var connection = _connection;
        // The core finishes an attempt even when the user disconnects meanwhile.
        void Continue()
        {
            if (connection != _connection) throw new SessionException("The connection was interrupted.");
        }
        try
        {
            _announcedName = DeviceName;
            await _core.ConnectAsync(RelayAddress.ToConnect(address), _identity, _announcedName);
            Continue();
            var group = ReadSecret(GroupSecret(address));
            Joining = group is null ? ReadSecret(JoinSecret(address)) : null;
            // Without this step the device would look connected but miss its group.
            if (group is not null) await ReattachAsync(group);
            Continue();
        }
        catch
        {
            _nextConnect = _time.GetUtcNow() + ConnectPause;
            await DetachAsync();
            throw;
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
            (_wanted, Joining) = (null, null);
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

    /// Creates a group with a new pairing code. Each new device needs the yes of a member.
    public Task CreateGroupAsync() => Exclusive(async () =>
    {
        RequireGroup(false);
        var created = await _core.CallAsync(new { op = "generate_pairing_code", approval = true });
        await PairAsync(created.Text("pairingCode") ?? throw new SessionException("The relay sent no pairing code."));
    });

    /// Returns false when a member of the group must accept this PC first. `Joining` then has the code, and the PC joins by itself.
    public async Task<bool> JoinGroupAsync(string pairingCode)
    {
        await Exclusive(async () =>
        {
            RequireGroup(false);
            var code = pairingCode.Trim().ToLowerInvariant();
            try { await PairAsync(code); }
            catch (CoreFailure failure) when (failure.Error.Reason == "approval_required")
            {
                _nextJoinCheck = _time.GetUtcNow() + JoinPause;
                WaitForApproval(code);
            }
        });
        return PairingCode is not null;
    }

    /// Withdraws the request of `JoinGroupAsync`.
    public async Task CancelJoinAsync()
    {
        WaitForApproval(null);
        await _core.CallAsync(new { op = "cancel_join" });
    }

    /// Lets a device into the group, or refuses it.
    public async Task AnswerJoinAsync(JoinRequest request, bool accept)
    {
        try
        {
            await _core.CallAsync(new { op = "answer_join", deviceId = request.DeviceId, accept });
            JoinRequests = JoinRequests.RemoveAll(r => r.DeviceId == request.DeviceId);
            Events.Change();
        }
        finally { Events.Watch(RefreshJoinRequestsAsync()); }
    }

    public Task LeaveGroupAsync() => Exclusive(async () =>
    {
        RequireGroup(true);
        await _core.CallAsync(new { op = "leave_group" });
        ForgetGroup();
    });

    public Task RemoveDeviceAsync(Peer peer) => Exclusive(async () =>
    {
        RequireGroup(true);
        await _core.CallAsync(new { op = "remove_device", deviceId = peer.Id });
        Peers = Peers.RemoveAll(p => p.Id == peer.Id);
        Events.Change();
    });

    /// Answers `TextOffer`. Accepted text arrives in the history.
    public Task AnswerTextAsync(bool accept) => Exclusive(async () =>
    {
        if (TextOffer is not { } offer) return;
        // It is also over when the answer fails, because then the relay has already dropped it.
        TextOffer = null;
        Events.Change();
        await _core.CallAsync(new { op = accept ? "clipboard_accept" : "clipboard_reject", offerId = offer.Id });
    });

    /// Sends copied text to the group when the user wants that. Files and pictures stay here.
    public void ShareCopy(ClipEntry entry)
    {
        if (!Settings.SharesCopies || State != ConnectionState.Online || PairingCode is null || !Peers.Any(p => p.IsOnline)) return;
        if (entry.Kind is not (ClipKind.Text or ClipKind.RichText) || _groupText.Next(PortableText(entry)) is not { } text) return;
        Events.Watch(SendAsync(), "The copied text did not reach your group: ");

        async Task SendAsync()
        {
            try { await _core.CallAsync(new { op = "send_text_to_group", text }); }
            catch
            {
                _groupText.Failed(text);
                throw;
            }
        }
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
        Codes.Cancel();
        LoseGroupState();
        GoOffline(ConnectionState.Disconnected);
        // On its own thread, because the command thread may wait for the relay.
        await _core.CallAsync(new { op = "disconnect" }, CoreLane.Own);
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
                if (data.Text("membership") == "lost") LoseGroup();
                // Events got lost. The relay sends the device list again after this.
                else if (data.Text("cause") == "overflow" && PairingCode is { } code) Events.Watch(RecoverAsync(code));
                Refresh();
                break;
            case "transfer-v2-offers":
                Events.Watch(Transfers.RefreshOffersAsync());
                break;
            case "devices-updated":
                Peers = [.. data.GetProperty("devices").EnumerateArray().Select(ParsePeer).Where(p => p.Id != _identity.Id)];
                Events.Change();
                break;
            case "join-requests-changed":
                Events.Watch(RefreshJoinRequestsAsync());
                break;
            case "join-answered":
                Events.Watch(CheckJoinAsync());
                break;
            case "known-devices-changed":
                Events.Watch(Known.RefreshAsync());
                break;
            case "relay-usage-warning":
                Traffic.Warn(data);
                break;
            case "device-removed":
                // The message can be about a group that this device already left.
                if (PairingCode is null || (data.Text("pairingCode") is { } group && group != PairingCode)) break;
                LoseGroup();
                Events.Watch(Transfers.RefreshOffersAsync());
                break;
            case "clipboard-update":
                if (data.Text("text") is { Length: > 0 } text)
                {
                    var entry = ClipEntry.Content([new(ClipFormat.Text, LineEnds.ToWindows(Encoding.UTF8.GetBytes(text)))], SenderName(data), _time.GetUtcNow());
                    History.Add(entry);
                    Events.Receive(entry);
                }
                break;
            case "clipboard-incoming":
                if (data.Text("clipboardTransferId") is { } id) (TextOffer, _textOfferEnd) = (new(id, data.Text("text") ?? "", SenderName(data)), _time.GetUtcNow() + TextOfferTime);
                Events.Change();
                break;
            case "one-time-file-ready-to-send":
                Codes.Claimed(data);
                break;
        }
    }

    /// Events are only hints, so everything the relay knows is read again after a gap.
    private void Refresh()
    {
        Transfers.Online(_wanted!);
        // The next tick checks both.
        _nextJoinCheck = _nextRequestCheck = DateTimeOffset.MinValue;
        Events.Watch(AnnounceAsync(DeviceName), "Other devices still see the old name: ");
        Events.Watch(Codes.CheckAsync());
        Events.Watch(Known.RefreshAsync());
        Traffic.Refresh();
    }

    private void GoOffline(ConnectionState state)
    {
        Transfers.Offline();
        Known.Offline();
        Traffic.Offline();
        (Peers, JoinRequests, TextOffer) = ([], [], null);
        SetState(state);
    }

    private async Task PairAsync(string code)
    {
        var secret = GroupSecret(_wanted!);
        await _core.CallAsync(new { op = "pair", pairingCode = code });
        _secrets.Write(secret, Encoding.UTF8.GetBytes(code));
        PairingCode = code;
        if (Joining is not null) WaitForApproval(null);
        Events.Change();
    }

    /// The answer can take a while, so the request also survives the end of the app. Null ends it.
    private void WaitForApproval(string? code)
    {
        if (_wanted is not { } server) return;
        if (code is null) _secrets.Remove(JoinSecret(server));
        else _secrets.Write(JoinSecret(server), Encoding.UTF8.GetBytes(code));
        Joining = code;
        Events.Change();
    }

    /// Joins when a member accepted this PC.
    private async Task CheckJoinAsync()
    {
        if (Joining is not { } code) return;
        var connection = _connection;
        _nextJoinCheck = _time.GetUtcNow() + JoinPause;
        string? state;
        try { state = (await _core.CallAsync(new { op = "join_state", pairingCode = code })).Text("state"); }
        // The next check asks again.
        catch (CoreFailure) { return; }
        if (Joining != code || connection != _connection) return;
        if (state == "none")
        {
            WaitForApproval(null);
            Events.Notify("The group did not accept this PC, or the request is too old. You can ask again.");
        }
        // Another action can run now. The next check then joins.
        else if (state == "approved" && _busy) _nextJoinCheck = DateTimeOffset.MinValue;
        else if (state == "approved")
        {
            try { await Exclusive(() => PairAsync(code)); }
            catch (CoreFailure failure) when (failure.Error.Reason == "rejected")
            {
                // For example, the group is full now. Another attempt would get the same answer.
                Events.Watch(CancelJoinAsync());
                throw;
            }
        }
    }

    private async Task RefreshJoinRequestsAsync()
    {
        if (PairingCode is not { } group) return;
        _nextRequestCheck = _time.GetUtcNow() + RequestPause;
        JsonElement list;
        try { list = await _core.CallAsync(new { op = "join_requests" }); }
        // The next check asks again.
        catch (CoreFailure) { return; }
        if (PairingCode != group || State != ConnectionState.Online) return;
        JoinRequests = [.. list.EnumerateArray().Select(ParseRequest)];
        Events.Change();
    }

    /// The core signs in again with the last name that it knows, so a name that the user changed while it was offline follows here.
    private async Task AnnounceAsync(string name)
    {
        if (name == _announcedName) return;
        await _core.CallAsync(new { op = "update_device_info", deviceName = name, platform = "windows" });
        _announcedName = name;
    }

    private async Task ReattachAsync(string code)
    {
        try
        {
            await _core.CallAsync(new { op = "reattach", pairingCode = code });
            PairingCode = code;
            Events.Change();
        }
        catch (CoreFailure failure) when (failure.Error.Reason == "membership_unavailable") { LoseGroup(); }
    }

    /// Without an answer the device list could stay wrong, so `Tick` connects again.
    private async Task RecoverAsync(string code)
    {
        var connection = _connection;
        try { await ReattachAsync(code); }
        catch (CoreFailure) when (connection == _connection) { await DetachAsync(); }
    }

    private void LoseGroup()
    {
        ForgetGroup();
        Events.Notify("This PC is no longer in the group. Enter the pairing code to ask to join again.");
    }

    private void ForgetGroup()
    {
        if (_wanted is { } server) _secrets.Remove(GroupSecret(server));
        LoseGroupState();
        Events.Change();
    }

    private void LoseGroupState() => (PairingCode, JoinRequests, Peers) = (null, [], []);

    private void ExpireHistory()
    {
        _nextExpiry = _time.GetUtcNow() + ExpiryPause;
        if (Settings.KeepDays > 0) History.RemoveOlderThan(TimeSpan.FromDays(Settings.KeepDays));
    }

    private void RequireGroup(bool member)
    {
        if (State != ConnectionState.Online) throw new SessionException("SendCopy is not connected.");
        if (PairingCode is not null != member) throw new SessionException(member ? "This PC is not in a group." : "Leave the current group first.");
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

    private string? ReadSecret(string name) => _secrets.Read(name) is { } saved ? Encoding.UTF8.GetString(saved) : null;

    private static string GroupSecret(string server) => "pairing:" + server;
    private static string JoinSecret(string server) => "joining:" + server;

    /// The text with the line ends that other devices use.
    private static string? PortableText(ClipEntry entry) =>
        entry.Part(ClipFormat.Text) is { } text ? Encoding.UTF8.GetString(LineEnds.ToPortable(text.Data)) : null;

    private static string SenderName(JsonElement data) =>
        data.TryGetProperty("from", out var info) && info.Text("deviceName") is { Length: > 0 } name ? name : "another device";

    private static JoinRequest ParseRequest(JsonElement request) => new(
        request.GetProperty("deviceId").GetString()!, request.Text("deviceName") ?? "Device", request.Text("platform") ?? "");

    private static Peer ParsePeer(JsonElement device) => new(
        device.GetProperty("deviceId").GetString()!, device.Text("deviceName") ?? "Device", device.Text("platform") ?? "",
        device.TryGetProperty("isConnected", out var online) && online.ValueKind == JsonValueKind.True);
}
