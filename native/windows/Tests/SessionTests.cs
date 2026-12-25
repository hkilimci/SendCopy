using System.Text.Json;
using SendCopy.Domain;
using SendCopy.Session;
using Xunit;

/// Behaviour of the session with a core whose answers and failures the test decides.
public class SessionTests : IDisposable
{
    private const string Server = "https://relay.example";
    private static readonly Peer Phone = new("phone", "Phone", "ios", true), Laptop = new("laptop", "Laptop", "macos", true);

    private readonly TempFolder _folder = new();
    private readonly MemorySecrets _secrets = new();
    private readonly Clock _clock = new();
    private FakeCore _core = new();
    private readonly List<string> _notices = [];
    private readonly List<RelaySession> _sessions = [];

    public SessionTests() => Directory.CreateDirectory(_folder["received"]);
    public void Dispose() => _folder.Dispose();

    private RelaySession Open(IPictureReader? pictures = null)
    {
        var session = new RelaySession(new(_folder["data"], _folder["received"], "PC"), _secrets, _core, _clock, () => new byte[32], pictures);
        session.Events.Notice += _notices.Add;
        _sessions.Add(session);
        return session;
    }

    /// Quits the app at the end, because Windows cannot delete the folder while a write is running.
    private Task Run(Func<Task> test) => UiThread.Run(async () =>
    {
        try { await test(); }
        finally { foreach (var session in _sessions) await session.DisposeAsync(); }
    });

    private async Task<RelaySession> Connect()
    {
        var session = Open();
        await session.ConnectAsync(Server);
        return session;
    }

    private static object Offer(string id, string name = "a.txt", string sender = "phone", string route = "paired") => new
    {
        transferId = id, fileName = name, fileSize = 3, senderDeviceId = sender, senderDeviceName = "Phone", route,
    };

    /// Lets a receive command save the file, as the core does.
    private void ReceiveFiles(string confirmation = "confirmed") => _core.Answers["receive_resumable_file"] = call =>
    {
        File.WriteAllText(call.GetProperty("destination").GetString()!, "abc");
        return Task.FromResult<object?>(new { confirmation });
    };

    /// A folder with the name of a file makes every attempt to save this file fail.
    private void BlockSaving(string name)
    {
        var path = _folder[Path.Combine("data", name + ".enc")];
        File.Delete(path);
        Directory.CreateDirectory(path);
    }

    private void ListOffers(params object[] offers)
    {
        _core.Answer("pending_offers", offers);
        _core.Emit("transfer-v2-offers");
    }

    private Task Until(Func<bool> condition, string what) => UiThread.Until(condition, what, 5);

    [Fact]
    public Task Session_belongs_to_the_UI_thread() => Task.Run(() => Assert.Throws<InvalidOperationException>(() => Open()));

    [Fact]
    public Task Group_returns_after_a_restart() => Run(async () =>
    {
        _core.Answer("generate_pairing_code", new { pairingCode = "one two" });
        var session = await Connect();
        await session.CreateGroupAsync();
        Assert.Equal("one two", session.PairingCode);
        Assert.True(_core.CallsTo("generate_pairing_code").Single().GetProperty("approval").GetBoolean());
        await session.DisposeAsync();

        _core = new();
        session = Open();
        Assert.Equal(ConnectionState.Disconnected, session.State);
        session.Tick();
        await Until(() => session.State == ConnectionState.Online, "automatic connection");
        Assert.Equal("one two", session.PairingCode);
        Assert.Equal("one two", _core.CallsTo("reattach").Single().GetProperty("pairingCode").GetString());
    });

    [Fact]
    public Task Lost_membership_is_forgotten() => Run(async () =>
    {
        var session = await Connect();
        await session.JoinGroupAsync(" One Two ");
        _core.Emit("devices-updated", new { devices = new[] { new { deviceId = "phone", deviceName = "Phone", platform = "ios", isConnected = true } } });
        await Until(() => session.Peers.SequenceEqual([Phone]), "device list");
        _core.Emit("core-offline");
        await Until(() => session.State == ConnectionState.Reconnecting, "offline");
        Assert.Equal(("one two", 0), (session.PairingCode, session.Peers.Count));
        _core.Emit("core-resync", new { cause = "reconnected", membership = "lost" });
        await Until(() => session.State == ConnectionState.Online, "online");
        Assert.Null(session.PairingCode);
        Assert.DoesNotContain("pairing:" + Server, _secrets.Values.Keys);
        Assert.Contains(_notices, n => n.Contains("no longer in the group"));
    });

    private static object[] OnePeer => [new { deviceId = "phone", deviceName = "Phone", platform = "ios", isConnected = true }];

    [Fact]
    public Task PC_joins_when_a_member_accepts_it() => Run(async () =>
    {
        _core.Fail("pair", "rejected", "approval_required");
        _core.Answer("join_state", new { state = "pending" });
        var session = await Connect();
        Assert.False(await session.JoinGroupAsync(" One Two "));
        Assert.Equal(("one two", null), (session.Joining, session.PairingCode));
        _core.Emit("join-answered", new { pairingCode = "one two", accepted = true });
        await Until(() => _core.CallsTo("join_state").Any(), "check");
        Assert.Equal("one two", session.Joining);

        // The event can get lost, so the PC also asks from time to time.
        _core.Answer("pair", null);
        _core.Answer("join_state", new { state = "approved" });
        _clock.Now += TimeSpan.FromSeconds(30);
        session.Tick();
        await Until(() => session is { PairingCode: "one two", Joining: null }, "group");
        Assert.Contains("pairing:" + Server, _secrets.Values.Keys);
        Assert.Empty(_notices);
    });

    [Fact]
    public Task Request_to_join_survives_a_restart() => Run(async () =>
    {
        _core.Fail("pair", "rejected", "approval_required");
        var first = await Connect();
        await first.JoinGroupAsync("one two");
        await first.DisposeAsync();

        _core = new();
        _core.Answer("join_state", new { state = "approved" });
        var session = Open();
        session.Tick();
        await Until(() => session.State == ConnectionState.Online, "connection");
        Assert.Equal("one two", session.Joining);
        session.Tick();
        await Until(() => session is { PairingCode: "one two", Joining: null }, "group");
        Assert.Equal((false, true), (_secrets.Values.ContainsKey("joining:" + Server), _secrets.Values.ContainsKey("pairing:" + Server)));
    });

    [Fact]
    public Task Accepted_PC_gives_up_only_when_the_group_refuses_it() => Run(async () =>
    {
        _core.Fail("pair", "rejected", "approval_required");
        var session = await Connect();
        await session.JoinGroupAsync("one two");
        // A failure that can pass does not end the request.
        _core.Fail("pair", "rejected", "storage");
        _core.Answer("join_state", new { state = "approved" });
        _core.Emit("join-answered", new { pairingCode = "one two", accepted = true });
        await Until(() => _notices.Contains("why"), "first failure");
        Assert.Equal("one two", session.Joining);
        _core.Fail("join_state", "timeout");
        _core.Emit("join-answered", new { pairingCode = "one two", accepted = true });
        await Until(() => _core.CallsTo("join_state").Count() == 2, "relay does not answer");
        Assert.Equal("one two", session.Joining);

        _core.Fail("pair", "rejected", "rejected");
        _core.Answer("join_state", new { state = "approved" });
        _core.Emit("join-answered", new { pairingCode = "one two", accepted = true });
        await Until(() => session.Joining is null && _core.CallsTo("cancel_join").Any(), "end");
        var attempts = _core.CallsTo("pair").Count();
        _clock.Now += TimeSpan.FromMinutes(1);
        session.Tick();
        await Task.Delay(50);
        Assert.Equal(attempts, _core.CallsTo("pair").Count());
        Assert.DoesNotContain("joining:" + Server, _secrets.Values.Keys);
    });

    [Fact]
    public Task Refused_or_cancelled_request_ends_the_waiting() => Run(async () =>
    {
        _core.Fail("pair", "rejected", "approval_required");
        var session = await Connect();
        await session.JoinGroupAsync("one two");
        _core.Answer("join_state", new { state = "none" });
        _core.Emit("join-answered", new { pairingCode = "one two", accepted = false });
        await Until(() => session.Joining is null && _notices.Any(n => n.Contains("did not accept")), "refusal");
        await session.JoinGroupAsync("one two");
        await session.CancelJoinAsync();
        Assert.Null(session.Joining);
        Assert.Single(_core.CallsTo("cancel_join"));
    });

    [Fact]
    public Task Member_sees_and_answers_requests() => Run(async () =>
    {
        var session = await Connect();
        await session.JoinGroupAsync("one two");
        _core.Answer("join_requests", new[] { new { deviceId = "phone", deviceName = "Phone", platform = "ios", fingerprint = "x" } });
        _core.Emit("join-requests-changed");
        await Until(() => session.JoinRequests.SequenceEqual([new("phone", "Phone", "ios")]), "request");
        _core.Answer("join_requests", Array.Empty<object>());
        await session.AnswerJoinAsync(session.JoinRequests[0], accept: true);
        Assert.Empty(session.JoinRequests);
        var answer = _core.CallsTo("answer_join").Single();
        Assert.Equal(("phone", true), (answer.GetProperty("deviceId").GetString(), answer.GetProperty("accept").GetBoolean()));

        // The announcement can get lost.
        _core.Answer("join_requests", new[] { new { deviceId = "mac", deviceName = "Mac", platform = "macos" } });
        _clock.Now += TimeSpan.FromMinutes(1);
        session.Tick();
        await Until(() => session.JoinRequests.Count == 1, "second request");
        _core.Emit("core-offline");
        await Until(() => session.JoinRequests.IsEmpty, "offline");
    });

    [Fact]
    public Task Group_content_arrives_without_a_question() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        ListOffers(
            new { transferId = "1", fileName = "a.txt", fileSize = 3, senderDeviceId = "phone", senderDeviceName = "Phone", route = "paired", needsApproval = false },
            new { transferId = "2", fileName = "b.txt", fileSize = 3, senderDeviceId = "mac", senderDeviceName = "Mac", route = "known", needsApproval = true });
        await Until(() => session.History.Current.Entries.Any(e => e.Title == "a.txt") && session.Transfers.Jobs.IsEmpty, "file of the group");
        Assert.Equal("b.txt", Assert.Single(session.Transfers.Offers).FileName);
        // Nothing needs the attention of the user.
        Assert.Empty(_notices);
    });

    [Fact]
    public Task Known_device_is_saved_changed_and_used() => Run(async () =>
    {
        _core.Answer("contacts", new[] { new { deviceId = "mac", deviceName = "Mac", platform = "macos", fingerprint = "abc", metAt = "1" } });
        var session = await Connect();
        await Until(() => session.Known.Contacts.Count == 1, "contact");
        _core.Answer("contacts", Array.Empty<object>());
        _core.Answer("known_devices", new[]
        {
            new { knownDeviceId = "mac", knownDeviceName = "Mac", knownDevicePlatform = "macos", action = "ask", remoteAction = "allow", tag = "Work", isConnected = true },
        });
        await session.Known.SaveAsync(session.Known.Contacts[0]);
        var added = _core.CallsTo("add_known_device").Single();
        Assert.Equal(("abc", "ask", "mac"), (added.GetProperty("fingerprint").GetString(), added.GetProperty("action").GetString(), added.GetProperty("device").GetProperty("deviceId").GetString()));
        await Until(() => session.Known is { Devices.Count: 1, Contacts.IsEmpty: true }, "list");
        var mac = session.Known.Devices[0];
        Assert.Equal(new KnownDevice("mac", "Mac", "macos", true, DeviceRule.Ask, DeviceRule.Allow, "Work"), mac);

        await session.Known.SetRuleAsync(mac, DeviceRule.OneTimeCode);
        await session.Known.SetTagAsync(mac, " Family ");
        Assert.Equal([("oneTimeCode", null), (null, "Family")], _core.CallsTo("update_known_device").Select(c => (c.Text("action"), c.Text("tag"))));

        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], mac.Peer);
        await Until(() => _core.CallsTo("send_resumable_file").Any(), "sent");
        Assert.Equal("known", _core.CallsTo("send_resumable_file").Single().Text("route"));

        _core.Emit("core-offline");
        await Until(() => session.Known.Devices.IsEmpty, "offline");
    });

    [Fact]
    public Task Copied_text_reaches_the_group_only_when_the_user_wants_that() => Run(async () =>
    {
        var session = await Connect();
        await session.JoinGroupAsync("one two");
        session.ChangeSettings(s => s with { SharesCopies = true });
        session.ShareCopy(Make.Clip("nobody is online"));
        _core.Emit("devices-updated", new { devices = OnePeer });
        await Until(() => session.Peers.Count == 1, "device list");
        session.ChangeSettings(s => s with { SharesCopies = false });
        session.ShareCopy(Make.Clip("off"));
        session.ChangeSettings(s => s with { SharesCopies = true });
        session.ShareCopy(ClipEntry.FileList(["a.txt"], "PC", _clock.Now));
        session.ShareCopy(ClipEntry.Content([Make.Text("cells"), new(ClipFormat.Png, [1])], "PC", _clock.Now));
        session.ShareCopy(Make.Clip("hello\r\nworld"));
        session.ShareCopy(Make.Clip("hello\nworld"));
        var received = new List<string>();
        session.Events.ClipReceived += entry => received.Add(entry.Title);
        _core.Emit("clipboard-update", new { text = "from\nMac", from = new { deviceName = "Mac" } });
        await Until(() => received.Count == 1, "received");
        // The text of the group does not go back to it.
        session.ShareCopy(session.History.Current.Entries[0]);
        await Task.Delay(50);
        Assert.Equal(["hello\nworld"], _core.CallsTo("send_text_to_group").Select(c => c.Text("text")));

        _core.Fail("send_text_to_group", "timeout");
        session.ShareCopy(Make.Clip("again"));
        await Until(() => _notices.Contains("The copied text did not reach your group: why"), "failure");
        _core.Answer("send_text_to_group", null);
        session.ShareCopy(Make.Clip("again"));
        await Until(() => _core.CallsTo("send_text_to_group").Count() == 3, "second attempt");
    });

    /// Reads the first byte of a picture as its text.
    private sealed class FakeReader : IPictureReader
    {
        private int _running;
        public readonly List<byte> Read = [];
        public bool WasParallel, IsBroken;
        public IReadOnlyCollection<string> Languages => ["en"];

        string? IPictureReader.Read(byte[] png)
        {
            WasParallel |= Interlocked.Increment(ref _running) > 1;
            Thread.Sleep(5);
            Interlocked.Decrement(ref _running);
            Read.Add(png[0]);
            return png[0] == 0 ? throw new InvalidOperationException() : IsBroken ? null : $"number {png[0]}";
        }
    }

    private ClipEntry Picture(byte value) => ClipEntry.Content([new(ClipFormat.Png, [value])], "PC", _clock.Now);

    [Fact]
    public Task Pictures_are_read_one_after_the_other() => Run(async () =>
    {
        var reader = new FakeReader { IsBroken = true };
        var session = Open(reader);
        foreach (byte value in new[] { 0, 1, 2 }) session.History.Add(Picture(value));
        session.History.Add(Make.Clip("text"));
        await Until(() => reader.Read.Count == 3, "attempts");
        session.History.Add(Picture(3));
        await Until(() => reader.Read.Count == 4, "last attempt");
        // What could not be read waits for the next start.
        Assert.Equal([0, 1, 2, 3], [.. reader.Read.Order()]);
        Assert.All(session.History.Current.Entries, e => Assert.Null(e.PictureText));
        await session.DisposeAsync();

        reader = new();
        session = Open(reader);
        await Until(() => reader.Read.Count == 4, "pictures of the last start");
        await Until(() => session.History.Current.View(search: "number 2").Rows.Count == 1, "search");
        Assert.False(reader.WasParallel);
        // A second copy of a picture needs no second reading.
        session.History.Add(Picture(2));
        await session.DisposeAsync();
        Assert.Equal("number 2", session.History.Current.Entries[0].PictureText);
        Assert.Equal(4, reader.Read.Count);
        reader = new();
        session = Open(reader);
        await Until(() => reader.Read.Count == 1, "the broken picture again");
        Assert.Equal([0], reader.Read);
        Assert.Equal("number 3", session.History.Current.Entries[1].PictureText);
    });

    [Fact]
    public Task New_name_reaches_the_relay_and_survives_a_restart() => Run(async () =>
    {
        var session = await Connect();
        await session.RenameAsync(" Office ");
        var call = _core.CallsTo("update_device_info").Single();
        Assert.Equal(("Office", "windows"), (call.Text("deviceName"), call.Text("platform")));
        await session.DisposeAsync();
        var next = Open();
        Assert.Equal("Office", next.DeviceName);
        await next.RenameAsync("");
        Assert.Equal("PC", next.DeviceName);
    });

    [Fact]
    public Task New_name_follows_after_a_lost_connection() => Run(async () =>
    {
        var session = await Connect();
        _core.Emit("core-offline");
        await Until(() => session.State == ConnectionState.Reconnecting, "offline");
        await session.RenameAsync("Office");
        Assert.Empty(_core.CallsTo("update_device_info"));
        _core.Emit("core-resync", new { cause = "reconnected" });
        await Until(() => _core.CallsTo("update_device_info").Any(), "name");
        _core.Emit("core-resync", new { cause = "reconnected" });
        await Task.Delay(50);
        Assert.Equal("Office", _core.CallsTo("update_device_info").Single().Text("deviceName"));
    });

    [Fact]
    public Task Own_relay_stays_when_the_PC_uses_another_one() => Run(async () =>
    {
        var session = await Connect();
        Assert.Equal((Server, Server), (session.Settings.Server, session.Settings.OwnServer));
        await session.ConnectAsync(RelayAddress.SendCopy);
        Assert.Equal((RelayAddress.SendCopy, Server), (session.Settings.Server, session.Settings.OwnServer));
        // The saved name is the first address, but the relay is at a new one.
        Assert.Equal([Server, RelayAddress.SendCopyNow], _core.Servers);
    });

    [Fact]
    public Task Connection_works_when_the_settings_cannot_be_saved() => Run(async () =>
    {
        var session = Open();
        BlockSaving("settings");
        await Assert.ThrowsAnyAsync<Exception>(() => session.ConnectAsync(Server));
        Assert.Equal(ConnectionState.Online, session.State);
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "event");
        await Assert.ThrowsAnyAsync<Exception>(session.DisconnectAsync);
        Assert.Equal((ConnectionState.Disconnected, false), (session.State, session.WantsConnection));
    });

    [Fact]
    public Task Disconnecting_ends_an_automatic_attempt() => Run(async () =>
    {
        var attempt = new TaskCompletionSource();
        _core.Connecting = attempt.Task;
        _core.Fail("reattach", "timeout");
        _secrets.Write("pairing:" + Server, "one two"u8.ToArray());
        var session = Open();
        var connecting = session.ConnectAsync(Server);
        await Until(() => session.State == ConnectionState.Connecting, "attempt");
        await session.DisconnectAsync();
        Assert.Equal((ConnectionState.Disconnected, false), (session.State, session.WantsConnection));
        var before = _core.CallsTo("disconnect").Count();
        attempt.SetResult();
        await Assert.ThrowsAsync<SessionException>(() => connecting);
        // The core is connected now, so it must be told again.
        Assert.Equal(before + 1, _core.CallsTo("disconnect").Count());
        Assert.Empty(_core.CallsTo("reattach"));
        Assert.Equal(ConnectionState.Disconnected, session.State);
    });

    [Fact]
    public Task Lost_events_lead_to_a_new_connection_when_the_group_does_not_answer() => Run(async () =>
    {
        var session = await Connect();
        await session.JoinGroupAsync("one two");
        _core.Fail("reattach", "rejected", "storage");
        _core.Emit("core-resync", new { cause = "overflow", membership = "kept" });
        await Until(() => session.State == ConnectionState.Disconnected, "disconnected");
        _core.Answer("reattach", null);
        session.Tick();
        await Until(() => session is { State: ConnectionState.Online, PairingCode: "one two" }, "connected with group");
    });

    [Fact]
    public Task Failed_return_to_the_group_is_tried_again() => Run(async () =>
    {
        _secrets.Write("pairing:" + Server, "one two"u8.ToArray());
        _core.Fail("reattach", "timeout");
        var session = Open();
        await Assert.ThrowsAsync<CoreFailure>(() => session.ConnectAsync(Server));
        Assert.Equal(ConnectionState.Disconnected, session.State);
        session.Tick();
        Assert.Equal(1, _core.Connections);
        for (var i = 0; i < 3; i++)
        {
            _clock.Now += TimeSpan.FromSeconds(10);
            session.Tick();
            await Until(() => _core.Connections == i + 2 && session.State == ConnectionState.Disconnected, "next attempt");
        }
        Assert.Single(_notices);
        _core.Answer("reattach", null);
        _clock.Now += TimeSpan.FromSeconds(10);
        session.Tick();
        await Until(() => session is { State: ConnectionState.Online, PairingCode: "one two" }, "connected with group");
    });

    [Fact]
    public Task Disconnecting_stops_automatic_connections() => Run(async () =>
    {
        var session = await Connect();
        await session.DisconnectAsync();
        _clock.Now += TimeSpan.FromMinutes(1);
        session.Tick();
        Open().Tick();
        await Task.Delay(50);
        Assert.Equal((1, ConnectionState.Disconnected), (_core.Connections, session.State));
        await Assert.ThrowsAsync<SessionException>(() => session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone));
    });

    [Fact]
    public Task Stopped_transfer_does_not_block_the_others() => Run(async () =>
    {
        var session = await Connect();
        _core.Answers["send_resumable_file"] = call => call.GetProperty("name").GetString() == "a.txt" ? throw FakeCore.Failure("rejected", "declined") : Task.FromResult<object?>(null);
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc"), _folder.Write("b.txt", "abc")], Phone);
        await Until(() => _core.CallsTo("send_resumable_file").Count() == 2 && session.Transfers is { Running.IsEmpty: true, Jobs.Count: 1 }, "second file");
        var stopped = Assert.Single(session.Transfers.Jobs);
        Assert.Equal(("a.txt", "why"), (stopped.Name, stopped.Problem));
        Assert.NotEqual(_core.CallsTo("send_resumable_file").First().GetProperty("transferId").GetString(), stopped.Id);

        _core.Answer("send_resumable_file", null);
        session.Transfers.Retry();
        await Until(() => session.Transfers.Jobs.IsEmpty, "retry");
    });

    [Fact]
    public Task Nothing_is_enqueued_when_one_file_cannot_be_sent() => Run(async () =>
    {
        var session = await Connect();
        await Assert.ThrowsAsync<SessionException>(() => session.Transfers.SendAsync([_folder.Write("a.txt", "abc"), _folder.Write("empty", "")], Phone));
        await Assert.ThrowsAsync<SessionException>(() => session.Transfers.SendAsync([_folder.Root], Phone));
        Assert.Empty(session.Transfers.Jobs);
    });

    [Fact]
    public Task Interrupted_transfer_continues_with_its_ID() => Run(async () =>
    {
        _core.Fail("send_resumable_file", "disconnected");
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        await Until(() => session.Transfers.Running.IsEmpty, "interruption");
        var id = Assert.Single(session.Transfers.Jobs).Id;
        session.Tick();
        Assert.Single(_core.CallsTo("send_resumable_file"));
        await session.DisposeAsync();

        _core = new();
        session = await Connect();
        Assert.Equal("Interrupted when SendCopy quit.", session.Transfers.Jobs.Single().Problem);
        Assert.Empty(_core.CallsTo("send_resumable_file"));
        session.Transfers.Retry([id]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "transfer after restart");
        Assert.Equal(id, _core.CallsTo("send_resumable_file").Single().GetProperty("transferId").GetString());
    });

    [Fact]
    public Task Outage_pauses_new_attempts_for_a_moment() => Run(async () =>
    {
        _core.Fail("send_resumable_file", "transport");
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        await Until(() => session.Transfers.Running.IsEmpty, "failure");
        _core.Answer("send_resumable_file", null);
        session.Tick();
        Assert.Single(session.Transfers.Jobs);
        _clock.Now += TimeSpan.FromSeconds(5);
        session.Tick();
        await Until(() => session.Transfers.Jobs.IsEmpty, "next attempt");
    });

    [Fact]
    public Task Withdrawn_offer_disappears() => Run(async () =>
    {
        var session = await Connect();
        var asked = new List<string>();
        session.Transfers.OfferArrived += o => asked.Add(o.TransferId);
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        ListOffers(Offer("1"), Offer("2"));
        await Until(() => session.Transfers.Offers.Count == 2, "second offer");
        ListOffers();
        await Until(() => session.Transfers.Offers.IsEmpty, "withdrawn offers");
        Assert.Equal(["1", "2"], asked);
    });

    [Fact]
    public Task Received_file_gets_a_free_name_and_enters_the_history() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        File.WriteAllText(_folder[Path.Combine("received", "a.txt")], "existing");
        ListOffers(Offer("1", "../a.txt"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "received");
        var path = _folder[Path.Combine("received", "a (2).txt")];
        Assert.Equal([path], session.History.Current.Entries.Single().Files);
        Assert.Equal("existing", File.ReadAllText(_folder[Path.Combine("received", "a.txt")]));
        // The offer reaches the core exactly as it came.
        Assert.Equal("1", _core.CallsTo("receive_resumable_file").Single().GetProperty("offer").GetProperty("transferId").GetString());
        if (OperatingSystem.IsWindows()) Assert.Contains("ZoneId=3", File.ReadAllText(path + ":Zone.Identifier"));
    });

    [Fact]
    public Task Unconfirmed_file_enters_the_history_only_once() => Run(async () =>
    {
        ReceiveFiles("saved_unconfirmed");
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.SingleOrDefault() is { IsSaved: true, Problem: not null }, "saved without confirmation");
        ReceiveFiles();
        session.History.Clear();
        session.Transfers.Retry();
        await Until(() => session.Transfers.Jobs.IsEmpty, "confirmation");
        Assert.Empty(session.History.Current.Entries);
    });

    [Fact]
    public Task Saved_file_of_a_closed_transfer_is_kept() => Run(async () =>
    {
        ReceiveFiles("saved_closed");
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "the end");
        Assert.Single(session.History.Current.Entries);
    });

    [Fact]
    public Task Receive_all_covers_files_but_not_clipboard_content() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0], all: true);
        await Until(() => session.Transfers.Jobs.IsEmpty, "first file");
        ListOffers(Offer("2", "b.txt"), Offer("3", TransferJob.BundleName), Offer("4", "c.txt", "laptop"));
        await Until(() => session.History.Current.Entries.Count == 2, "second file");
        Assert.Equal(["3", "4"], session.Transfers.Offers.Select(o => o.TransferId));
    });

    [Fact]
    public Task Receive_all_ends_when_its_file_cannot_be_accepted() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0], all: true);
        await Until(() => session.Transfers.Jobs.IsEmpty, "first file");
        // A folder in place of the temporary file makes the list impossible to save.
        var blocked = Directory.CreateDirectory(_folder[Path.Combine("data", "transfers.enc.tmp")]);
        ListOffers(Offer("2", "b.txt"));
        await Until(() => session.Transfers.Offers.Count == 1 && _notices.Count > 0, "failure");
        blocked.Delete();
        _clock.Now += TimeSpan.FromHours(1);
        ListOffers(Offer("3", "c.txt"));
        await Until(() => session.Transfers.Offers.Any(o => o.TransferId == "3"), "question for the next file");
        Assert.Empty(session.Transfers.Jobs);
    });

    [Fact]
    public Task Discarding_ends_the_transfer_for_both_devices() => Run(async () =>
    {
        _core.Fail("receive_resumable_file", "io");
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.SingleOrDefault()?.Problem is not null, "failure");
        session.Transfers.Cancel("1");
        await Until(() => _core.CallsTo("discard_resumable").Any(), "relay informed");
        Assert.Equal(_folder[Path.Combine("received", "a.txt")], _core.CallsTo("discard_resumable").Single().GetProperty("destination").GetString());
        Assert.Empty(session.Transfers.Jobs);
    });

    [Fact]
    public Task Running_transfer_is_cancelled_through_the_core() => Run(async () =>
    {
        var answer = new TaskCompletionSource<object?>();
        _core.Answers["send_resumable_file"] = _ => answer.Task;
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        var id = session.Transfers.Jobs.Single().Id;
        session.Transfers.Discard([id]);
        session.Transfers.Cancel(id);
        Assert.Equal([id], _core.Cancelled);
        Assert.Single(session.Transfers.Jobs);
        answer.SetException(FakeCore.Failure("rejected", "cancelled"));
        await Until(() => session.Transfers.Jobs.IsEmpty, "cancelled");
        Assert.True(File.Exists(_folder["a.txt"]));
    });

    /// Direction, title, device, result and note of the recent transfers.
    private static IEnumerable<(TransferDirection, string, string, TransferResult, string?)> Recent(RelaySession session) =>
        session.Transfers.Recent.Select(t => (t.Direction, t.Title, t.PeerName, t.Result, t.Note));

    [Fact]
    public Task Finished_transfers_are_remembered_after_a_restart() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("b.txt", "abc")], Laptop);
        await Until(() => session.Transfers.Jobs.IsEmpty, "sent file");
        _clock.Now += TimeSpan.FromMinutes(1);
        // The saved file gets another name, but the list shows the one that the sender knows.
        _folder.Write(Path.Combine("received", "a.txt"), "other");
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "received file");
        Assert.True(File.Exists(_folder[Path.Combine("received", "a (2).txt")]));
        Assert.Equal([(TransferDirection.Receive, "a.txt", "Phone", TransferResult.Done, null), (TransferDirection.Send, "b.txt", "Laptop", TransferResult.Done, null)], Recent(session));
        Assert.Equal([_clock.Now, _clock.Now - TimeSpan.FromMinutes(1)], session.Transfers.Recent.Select(t => t.Ended));
        var before = session.Transfers.Recent;
        await session.DisposeAsync();

        _core = new();
        Assert.Equal(before, Open().Transfers.Recent);
        Assert.DoesNotContain("b.txt", File.ReadAllText(_folder[Path.Combine("data", "recent-transfers.enc")]));
    });

    [Fact]
    public Task Only_the_end_of_a_transfer_is_remembered() => Run(async () =>
    {
        _core.Fail("send_resumable_file", "disconnected");
        _core.Answer("create_one_time_file", new { code = "123456", validitySeconds = 60 });
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        await Until(() => session.Transfers.Running.IsEmpty, "interruption");
        // Declined, so the job waits for Retry under a new ID.
        _core.Fail("send_resumable_file", "rejected", "declined");
        session.Transfers.Retry();
        await Until(() => session.Transfers.Jobs.Single().Problem is not null, "declined");
        ListOffers(Offer("1", "b.txt"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        await session.Transfers.RejectAsync(session.Transfers.Offers[0]);
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder["a.txt"]], "PC", _clock.Now));
        session.Codes.Cancel();
        Assert.Empty(session.Transfers.Recent);

        session.Transfers.Discard([session.Transfers.Jobs.Single().Id]);
        Assert.Equal([(TransferDirection.Send, "a.txt", "Phone", TransferResult.Failed, "why")], Recent(session));
    });

    [Fact]
    public Task Cancelled_transfers_are_remembered_as_cancelled() => Run(async () =>
    {
        var answer = new TaskCompletionSource<object?>();
        _core.Answers["send_resumable_file"] = _ => answer.Task;
        var session = await Connect();
        // One file at a time for each device, so the second one waits.
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc"), _folder.Write("b.txt", "abc")], Phone);
        session.Transfers.Cancel(session.Transfers.Jobs.Single(j => j.Name == "b.txt").Id);
        session.Transfers.Cancel(session.Transfers.Jobs.Single().Id);
        answer.SetException(FakeCore.Failure("rejected", "cancelled"));
        await Until(() => session.Transfers.Jobs.IsEmpty, "cancelled");
        Assert.Equal([(TransferDirection.Send, "a.txt", "Phone", TransferResult.Cancelled, null), (TransferDirection.Send, "b.txt", "Phone", TransferResult.Cancelled, null)], Recent(session));
    });

    [Fact]
    public Task Saved_file_without_a_confirmation_is_remembered_as_received() => Run(async () =>
    {
        ReceiveFiles("saved_closed");
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "the end");
        Assert.Equal([(TransferDirection.Receive, "a.txt", "Phone", TransferResult.Done, "Phone may not know that it arrived.")], Recent(session));
        Assert.Equal(["a.txt saved. Phone may not know that it arrived."], _notices);
    });

    [Fact]
    public Task Recent_transfers_stay_after_leaving_the_group_until_they_are_cleared() => Run(async () =>
    {
        var session = await Connect();
        await session.JoinGroupAsync("one two");
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        await Until(() => session.Transfers.Jobs.IsEmpty, "sent file");
        await session.LeaveGroupAsync();
        Assert.Single(session.Transfers.Recent);
        session.Transfers.ClearRecent();
        Assert.Empty(session.Transfers.Recent);
        await session.DisposeAsync();
        Assert.Empty(Open().Transfers.Recent);
    });

    [Fact]
    public Task Unreadable_list_of_recent_transfers_starts_empty() => Run(async () =>
    {
        _core.Fail("send_resumable_file", "io");
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc"), _folder.Write("b.txt", "abc")], Phone);
        await Until(() => session.Transfers.Jobs.All(j => j.Problem is not null), "failures");
        session.Transfers.Discard([session.Transfers.Jobs[0].Id]);
        await session.DisposeAsync();
        _folder.Write(Path.Combine("data", "recent-transfers.enc"), "broken");

        _core = new();
        session = await Connect();
        Assert.Equal((0, 1), (session.Transfers.Recent.Count, session.Transfers.Jobs.Count));
        session.Transfers.Retry();
        await Until(() => session.Transfers.Jobs.IsEmpty, "transfer after restart");
        await session.DisposeAsync();
        Assert.Equal([(TransferDirection.Send, "b.txt", "Phone", TransferResult.Done, null)], Recent(Open()));
    });

    [Fact]
    public Task Transfer_ends_although_the_recent_ones_cannot_be_saved() => Run(async () =>
    {
        var session = await Connect();
        BlockSaving("recent-transfers");
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        await Until(() => session.Transfers.Jobs.IsEmpty, "sent file");
        Assert.StartsWith("The list of recent transfers could not be saved: ", Assert.Single(_notices));
        Assert.Single(session.Transfers.Recent);
        await session.DisposeAsync();
        session = Open();
        Assert.Equal((0, 0), (session.Transfers.Jobs.Count, session.Transfers.Recent.Count));
    });

    [Fact]
    public Task Text_is_confirmed_only_after_it_is_saved() => Run(async () =>
    {
        _core.Answer("claim_one_time_transfer", new { text = "hello", senderDeviceName = "Phone" });
        var savedAtConfirmation = -1;
        _core.Answers["confirm_one_time_text"] = _ =>
        {
            savedAtConfirmation = Directory.GetFiles(_folder[Path.Combine("data", "entries")]).Length;
            return Task.FromResult<object?>(null);
        };
        var session = await Connect();
        await session.Codes.ClaimAsync("123 456");
        Assert.Equal((1, "hello", "Phone"), (savedAtConfirmation, session.History.Current.Entries[0].Title, session.History.Current.Entries[0].Origin));
        await Assert.ThrowsAsync<SessionException>(() => session.Codes.ClaimAsync("12345"));

        // A file in place of the folder makes every later write fail.
        Directory.Delete(_folder[Path.Combine("data", "entries")], recursive: true);
        File.WriteAllText(_folder[Path.Combine("data", "entries")], "");
        _core.Answer("claim_one_time_transfer", new { text = "lost?", senderDeviceName = "Phone" });
        await Assert.ThrowsAnyAsync<IOException>(() => session.Codes.ClaimAsync("123456"));
        Assert.Single(_core.CallsTo("confirm_one_time_text"));
    });

    [Fact]
    public Task Entered_code_approves_its_file() => Run(async () =>
    {
        ReceiveFiles();
        _core.Answer("claim_one_time_transfer", new { creatorDeviceId = "laptop", senderDeviceName = "Laptop" });
        var session = await Connect();
        await session.Codes.ClaimAsync("123456");
        ListOffers(Offer("1", "a.txt", "laptop", "one-time"), Offer("2", "b.txt", "laptop", "one-time"));
        await Until(() => session.History.Current.Entries.Count == 1, "file by code");
        Assert.Equal(["2"], session.Transfers.Offers.Select(o => o.TransferId));
    });

    [Fact]
    public Task Lost_claim_event_is_found_after_a_reconnection() => Run(async () =>
    {
        _core.Answer("create_one_time_file", new { code = "123456", validitySeconds = 60 });
        _core.Answer("one_time_status", new { code = "123456" });
        var session = await Connect();
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        await Assert.ThrowsAsync<SessionException>(() => session.Codes.ShareAsync(Make.Clip("second")));
        Assert.Equal(("123456", _clock.Now.AddMinutes(1)), (session.Codes.Share!.Code, session.Codes.Share.Expires));

        _core.Answer("one_time_status", new { code = "123456", receiverDeviceId = "laptop", receiverDeviceName = "Laptop" });
        _core.Emit("core-resync", new { cause = "reconnected", membership = "none" });
        await Until(() => _core.CallsTo("send_resumable_file").Any() && session.Transfers.Jobs.IsEmpty, "sent by code");
        var sent = _core.CallsTo("send_resumable_file").Single();
        Assert.Equal(("one-time", "123456", "laptop"), (sent.GetProperty("route").GetString(), sent.GetProperty("oneTimeCode").GetString(), sent.GetProperty("targetDeviceId").GetString()));
        Assert.Null(session.Codes.Share);
    });

    [Fact]
    public Task Claimed_code_waits_until_the_transfer_list_can_be_saved() => Run(async () =>
    {
        _core.Answer("create_one_time_file", new { code = "123456", validitySeconds = 60 });
        _core.Answer("one_time_status", new { code = "123456" });
        var session = await Connect();
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        BlockSaving("transfers");
        _core.Answer("one_time_status", new { code = "123456", receiverDeviceId = "laptop", receiverDeviceName = "Laptop" });
        _core.Emit("one-time-file-ready-to-send", new { code = "123456", receiverDeviceId = "laptop", receiverDeviceName = "Laptop" });
        await Until(() => _notices.Count > 0, "report");
        Assert.Empty(session.Transfers.Jobs);
        Directory.Delete(_folder[Path.Combine("data", "transfers.enc")]);
        _clock.Now += TimeSpan.FromSeconds(70);
        session.Tick();
        await Until(() => _core.CallsTo("send_resumable_file").Any() && session.Transfers.Jobs.IsEmpty, "sent by code");
    });

    [Fact]
    public Task Missing_folder_stops_a_receive_before_it_starts() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        Directory.Delete(_folder["received"]);
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.SingleOrDefault()?.Problem?.Contains("not available") == true, "problem");
        Assert.Empty(_core.CallsTo("receive_resumable_file"));
        Directory.CreateDirectory(_folder["received"]);
        session.Transfers.Retry();
        await Until(() => session.Transfers.Jobs.IsEmpty, "retry");
        Assert.Single(session.History.Current.Entries);
    });

    [Fact]
    public Task Code_ends_after_its_time() => Run(async () =>
    {
        _core.Answer("create_one_time_file", new { code = "123456", validitySeconds = 60 });
        _core.Fail("one_time_status", "rejected", "unavailable");
        var session = await Connect();
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        _clock.Now += TimeSpan.FromSeconds(62);
        session.Tick();
        Assert.NotNull(session.Codes.Share);
        _clock.Now += TimeSpan.FromSeconds(2);
        session.Tick();
        await Until(() => session.Codes.Share is null, "expiry");
        Assert.True(File.Exists(_folder["a.txt"]));
    });

    [Fact]
    public Task Text_offer_is_over_after_the_answer() => Run(async () =>
    {
        var session = await Connect();
        _core.Emit("clipboard-incoming", new { clipboardTransferId = "1", text = "hi", from = new { deviceName = "Phone" } });
        await Until(() => session.TextOffer == new TextOffer("1", "hi", "Phone"), "text offer");
        _core.Fail("clipboard_accept", "rejected");
        await Assert.ThrowsAsync<CoreFailure>(() => session.AnswerTextAsync(true));
        Assert.Null(session.TextOffer);
        _core.Emit("clipboard-update", new { text = "hi\nyou", from = new { deviceName = "Phone" } });
        await Until(() => session.History.Current.Entries.SingleOrDefault()?.Origin == "Phone", "text");
        Assert.Equal([Make.Text("hi\r\nyou")], session.History.Current.Entries[0].Parts);
    });

    [Fact]
    public Task Text_offer_ends_without_an_answer() => Run(async () =>
    {
        var session = await Connect();
        _core.Emit("clipboard-incoming", new { clipboardTransferId = "1", text = "hi", from = new { deviceName = "Phone" } });
        await Until(() => session.TextOffer is not null, "text offer");
        _clock.Now += TimeSpan.FromSeconds(119);
        session.Tick();
        Assert.NotNull(session.TextOffer);
        _clock.Now += TimeSpan.FromSeconds(1);
        session.Tick();
        Assert.Null(session.TextOffer);
    });

    [Fact]
    public Task Old_history_expires() => Run(async () =>
    {
        var session = Open();
        session.History.Add(ClipEntry.Content([Make.Text("old")], "PC", _clock.Now));
        session.History.Add(ClipEntry.Content([Make.Text("pinned")], "PC", _clock.Now));
        Assert.True(session.History.Pin(session.History.Current.Entries[0].Id));
        session.Tick();
        _clock.Now += TimeSpan.FromDays(8);
        session.Tick();
        Assert.Equal(2, session.History.Current.Entries.Count);
        session.ChangeSettings(s => s with { KeepDays = 7 });
        Assert.Equal("pinned", session.History.Current.Entries.Single().Title);
        await session.DisposeAsync();
        session = Open();
        Assert.Equal(("pinned", 7), (session.History.Current.Entries.Single().Title, session.Settings.KeepDays));
    });

    [Fact]
    public Task Failed_history_write_is_reported_and_tried_again() => Run(async () =>
    {
        var session = Open();
        File.WriteAllText(_folder[Path.Combine("data", "entries")], "");
        session.History.Add(Make.Clip("a"));
        await Until(() => _notices.Any(n => n.StartsWith("The history could not be saved")), "report");
        File.Delete(_folder[Path.Combine("data", "entries")]);
        session.History.Add(Make.Clip("b"));
        await session.DisposeAsync();
        Assert.Equal(2, Open().History.Current.Entries.Count);
    });

    [Fact]
    public Task Failed_history_write_is_tried_again_at_the_end() => Run(async () =>
    {
        var session = Open();
        File.WriteAllText(_folder[Path.Combine("data", "entries")], "");
        session.History.Add(Make.Clip("a"));
        await Until(() => _notices.Any(n => n.StartsWith("The history could not be saved")), "report");
        File.Delete(_folder[Path.Combine("data", "entries")]);
        await session.DisposeAsync();
        Assert.Single(Open().History.Current.Entries);
    });
}
