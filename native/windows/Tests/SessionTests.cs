using System.Text.Json;
using SendCopy.Domain;
using SendCopy.Platform;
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

    private static object Offer(string id, string name = "a.txt", string sender = "phone", string content = "file", bool needsApproval = true) => new
    {
        transferId = id, fileName = name, fileSize = 3, senderDeviceId = sender, senderDeviceName = "Phone", content, needsApproval,
    };

    /// Lets a receive command save the file, as the core does.
    private void ReceiveFiles(string confirmation = "confirmed") => _core.Answers["receive_file"] = call =>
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

    [Fact]
    public Task An_unsaved_revocation_stays_visible_and_can_be_retried() => Run(async () =>
    {
        var session = Open();
        session.ChangeSettings(s => s with { AgentsAllowed = true });
        using var agents = new AgentServer(session, _folder.Root);
        if (OperatingSystem.IsWindows()) agents.SetEnabled(true);
        var obstacle = Directory.CreateDirectory(_folder[Path.Combine("data", "settings.enc.tmp")]);
        Assert.ThrowsAny<UnauthorizedAccessException>(() => agents.SetEnabled(false));
        Assert.False(agents.IsEnabled);
        Assert.True(agents.IsAllowed);
        obstacle.Delete();
        agents.SetEnabled(false);
        Assert.False(agents.IsAllowed);
        Assert.False(Open().Settings.AgentsAllowed);
        await Task.CompletedTask;
    });

    private void ListOffers(params object[] offers)
    {
        _core.Answer("pending_offers", offers);
        _core.Emit("offers-changed");
    }

    private Task Until(Func<bool> condition, string what) => UiThread.Until(condition, what, 5);

    /// Gives this device a group with these members.
    private async Task Join(RelaySession session, params object[] members)
    {
        _core.Know(members);
        await Until(() => session.Peers.Count == members.Length && session.Group is not null, "group");
    }

    private void Meet(string stage, string purpose = "join", string role = "guest", string? number = null, string? deviceName = null, string? code = null) =>
        _core.Emit("meeting", new { stage, purpose, role, number, deviceName, code });

    private void Fail(string reason, string message, string purpose = "join", string role = "guest", string? code = null) =>
        _core.Emit("meeting", new { stage = "failed", purpose, role, reason, message, code });

    [Fact]
    public Task Session_belongs_to_the_UI_thread() => Task.Run(() => Assert.Throws<InvalidOperationException>(() => Open()));

    [Fact]
    public Task Group_returns_after_a_restart() => Run(async () =>
    {
        var session = await Connect();
        Assert.Null(session.Group);
        _core.Answers["create_group"] = _ =>
        {
            _core.Know([]);
            return Task.FromResult<object?>(null);
        };
        await session.CreateGroupAsync();
        Assert.Equal("one-two-three-four", session.Group?.PairingCode);
        await session.DisposeAsync();

        _core = new();
        _core.Know([]);
        session = Open();
        Assert.Equal((ConnectionState.Disconnected, null), (session.State, session.Group));
        session.Tick();
        await Until(() => session is { State: ConnectionState.Online, Group: not null }, "automatic connection");
        Assert.Equal(new(Server, _folder[Path.Combine("data", "core")], "PC"), _core.Connected.Single());
        // The core keeps the group. The app has only the key for it.
        Assert.Equal(["device-seed", "vault-key"], _secrets.Values.Keys.Order());
    });

    [Fact]
    public Task Removed_device_loses_its_group() => Run(async () =>
    {
        var session = await Connect();
        await Join(session, FakeCore.Member("phone"));
        Assert.Equal([new Peer("phone", "PHONE", "macos", true)], session.Peers);
        _core.Emit("core-offline");
        await Until(() => session.State == ConnectionState.Reconnecting, "offline");
        Assert.Equal([false], session.Peers.Select(p => p.IsOnline));
        _core.Emit("core-resync", new { cause = "reconnected" });
        await Until(() => session.State == ConnectionState.Online && session.Peers[0].IsOnline, "online");
        _core.Know();
        _core.Emit("removed-from-group", new { by = "Mac" });
        await Until(() => session.Group is null && _notices.Count > 0, "removal");
        _core.Emit("removed-from-group", new { by = null as string });
        await Until(() => _notices.Count == 2, "removal without a name");
        Assert.Equal(["Mac removed this device from the group.", "This device is no longer in the group."], _notices);
    });

    [Fact]
    public Task Guest_joins_with_the_words_and_the_number() => Run(async () =>
    {
        var session = await Connect();
        _core.Answer("meeting", new { stage = "waiting", purpose = "join", role = "guest" });
        await session.JoinGroupAsync(" One-Two-Three-Four ");
        Assert.Equal("one-two-three-four", _core.CallsTo("enter_code").Single().Text("code"));
        Assert.Equal(new Meeting(MeetingStage.Waiting, MeetingPurpose.Join, false, DeviceName: "the other device"), session.Meetings.Current);
        Meet("show-number", number: "123456");
        await Until(() => session.Meetings.Current is { Stage: MeetingStage.ShowNumber, Number: "123456" }, "number");
        Meet("confirm");
        await Until(() => session.Meetings.Current?.Stage == MeetingStage.Confirm, "question");
        await session.Meetings.ConfirmNumberAsync();
        Assert.Single(_core.CallsTo("confirm_number"));
        Meet("finishing");
        await Until(() => session.Meetings.Current is { Stage: MeetingStage.Finishing, IsAccepted: false }, "last step");
        _core.Know([FakeCore.Member("mac")]);
        _core.Emit("meeting", new { stage = "done", purpose = "join", role = "guest", deviceId = "mac", deviceName = "Mac" });
        await Until(() => session is { Meetings.Current: null, Group: not null }, "group");
        Assert.Equal(["This device is now in a group with Mac."], _notices);
        await Assert.ThrowsAsync<SessionException>(() => session.JoinGroupAsync("one"));
    });

    [Fact]
    public Task Host_opens_a_request_and_types_the_number() => Run(async () =>
    {
        var session = await Connect();
        await Join(session);
        _core.Answer("join_requests", new[] { new { meetingId = "m1" }, new { meetingId = "m2" } });
        _core.Emit("requests-changed");
        await Until(() => session.Meetings.Requests.SequenceEqual([new("m1"), new("m2")]), "requests");
        _core.Answer("join_requests", Array.Empty<object>());
        await session.Meetings.DeclineAsync(new("m2"));
        await session.Meetings.OpenAsync(new("m1"));
        Assert.Equal(("m2", "m1"), (_core.CallsTo("decline_request").Single().Text("meetingId"), _core.CallsTo("open_request").Single().Text("meetingId")));
        Assert.Empty(session.Meetings.Requests);

        Meet("enter-number", role: "host", deviceName: "Phone");
        await Until(() => session.Meetings.Current is { Stage: MeetingStage.EnterNumber, DeviceName: "Phone" }, "question");
        await session.Meetings.EnterNumberAsync("123456");
        Assert.Equal("123456", _core.CallsTo("enter_number").Single().Text("number"));
        Meet("finishing", role: "host");
        await Until(() => session.Meetings.Current?.Stage == MeetingStage.Finishing, "right number");
        Assert.True(session.Meetings.Current!.IsAccepted);
        // The event can come before the list has the device.
        _core.Emit("member-added", new { deviceId = "phone", deviceName = "Phone", addedBy = null as string });
        _core.Emit("meeting", new { stage = "done", purpose = "join", role = "host", deviceId = "phone", deviceName = "Phone" });
        await Until(() => session.Meetings.Current is null, "end");
        Assert.Empty(session.Newcomers);
        await Join(session, FakeCore.Member("phone"));
        Assert.Equal([new Newcomer("phone", "Phone", null)], session.Newcomers);
        Assert.Empty(_notices);

        await session.UndoJoinAsync(session.Newcomers.Single());
        Assert.Equal("phone", _core.CallsTo("undo_join").Single().Text("deviceId"));
        Assert.Empty(session.Newcomers);
        _core.Emit("member-added", new { deviceId = "phone", deviceName = "Phone", addedBy = "Mac" });
        await Until(() => session.Newcomers.SingleOrDefault()?.AddedBy == "Mac", "device of another member");
        session.Dismiss(session.Newcomers.Single());
        Assert.Empty(session.Newcomers);
    });

    [Fact]
    public Task Scanned_code_needs_no_number() => Run(async () =>
    {
        var session = await Connect();
        await Join(session);
        Meet("finishing", role: "host");
        await Until(() => session.Meetings.Current is { Stage: MeetingStage.Finishing, IsAccepted: false }, "last step");
    });

    [Fact]
    public Task Meeting_ends_when_its_event_got_lost() => Run(async () =>
    {
        var session = await Connect();
        _core.Answer("meeting", new { stage = "waiting", purpose = "join", role = "guest" });
        await session.JoinGroupAsync("one");
        _core.Answer("meeting", null);
        session.Tick();
        await Task.Delay(50);
        Assert.NotNull(session.Meetings.Current);
        _clock.Now += TimeSpan.FromSeconds(3);
        session.Tick();
        await Until(() => session.Meetings.Current is null, "end");
        Assert.Empty(_notices);
    });

    [Fact]
    public Task Failed_meeting_says_why_unless_the_user_ended_it() => Run(async () =>
    {
        var session = await Connect();
        Meet("waiting");
        await Until(() => session.Meetings.Current is not null, "meeting");
        await session.Meetings.CancelAsync();
        Fail("cancelled", "Cancelled.");
        await Until(() => session.Meetings.Current is null, "cancelled");
        Meet("waiting");
        Fail("declined", "The other device declined.");
        await Until(() => _notices.Count > 0, "declined");
        Assert.Equal((null, "The other device declined."), (session.Meetings.Current, _notices.Single()));
    });

    [Fact]
    public Task Group_code_is_renewed_while_its_window_is_open() => Run(async () =>
    {
        var shown = 0;
        _core.Answers["show_group_code"] = _ => Task.FromResult<object?>(new { qr = $"SENDCOPY1:{++shown}", code = "one-two-three-four", validitySeconds = 120 });
        var session = await Connect();
        await Assert.ThrowsAsync<SessionException>(session.ShowGroupCodeAsync);
        await Join(session);
        await session.ShowGroupCodeAsync();
        Assert.Equal(new GroupCode("SENDCOPY1:1", "one-two-three-four", _clock.Now.AddSeconds(120)), session.Meetings.GroupCode);
        _clock.Now += TimeSpan.FromSeconds(119);
        session.Tick();
        Assert.Single(_core.CallsTo("show_group_code"));
        _clock.Now += TimeSpan.FromSeconds(1);
        session.Tick();
        await Until(() => session.Meetings.GroupCode?.Qr == "SENDCOPY1:2", "new code");

        // A device can have used it up without joining.
        Meet("finishing", role: "host");
        Fail("timeout", "It took too long.");
        await Until(() => session.Meetings.GroupCode?.Qr == "SENDCOPY1:3", "code after a failure");
        session.Meetings.HideGroupCode();
        Assert.Null(session.Meetings.GroupCode);
        await Until(() => _core.CallsTo("hide_code").Any(), "hidden code");

        await session.ShowGroupCodeAsync();
        var hidden = _core.CallsTo("hide_code").Count();
        Meet("finishing", role: "host");
        _core.Emit("meeting", new { stage = "done", purpose = "join", role = "host", deviceId = "phone", deviceName = "Phone" });
        await Until(() => session.Meetings.GroupCode is null, "closed window");
        // After typed words the QR code would still work.
        await Until(() => _core.CallsTo("hide_code").Count() == hidden + 1, "code that nobody can use");
        await session.ShowGroupCodeAsync();
        _core.Know();
        await Until(() => session.Meetings.GroupCode is null, "lost group");
    });

    [Fact]
    public Task Group_code_does_not_come_after_its_window_is_closed() => Run(async () =>
    {
        var answer = new TaskCompletionSource<object?>();
        _core.Answers["show_group_code"] = _ => answer.Task;
        var session = await Connect();
        await Join(session);
        var showing = session.ShowGroupCodeAsync();
        session.Meetings.HideGroupCode();
        answer.SetResult(new { qr = "SENDCOPY1:g", code = "one-two-three-four", validitySeconds = 120 });
        await showing;
        Assert.Null(session.Meetings.GroupCode);
        Assert.Equal(["show_group_code", "hide_code"], _core.Calls.Select(c => c.Text("op")).Where(op => op!.EndsWith("_code")));
        await session.ShowGroupCodeAsync();
        Assert.NotNull(session.Meetings.GroupCode);
    });

    [Fact]
    public Task Group_code_follows_the_group() => Run(async () =>
    {
        var words = "one-two-three-four";
        _core.Answers["show_group_code"] = _ => Task.FromResult<object?>(new { qr = "SENDCOPY1:" + words, code = words, validitySeconds = 120 });
        var session = await Connect();
        await Join(session, FakeCore.Member("a"), FakeCore.Member("b"));
        await session.ShowGroupCodeAsync();
        // The words change after each removal.
        words = "five-six-seven-eight";
        _core.Know([FakeCore.Member("a")], words: words);
        await Until(() => session.Meetings.GroupCode?.Words == words, "new words");
        foreach (var warning in new[] { null as object, new { deviceName = "A" } })
        {
            _core.Know([FakeCore.Member("a")], isStopped: true, warning: warning, words: words);
            await Until(() => session.Meetings.GroupCode is null && session.Group is { IsUsable: false }, "group that stands still");
            _core.Know([FakeCore.Member("a")], words: words);
            await Until(() => session.Group is { IsUsable: true }, "group");
            await session.ShowGroupCodeAsync();
        }
        Assert.Equal(2, _core.CallsTo("hide_code").Count());
    });

    [Fact]
    public Task Damaged_keys_wait_for_the_user() => Run(async () =>
    {
        _core.Connecting = Task.FromException(FakeCore.Failure("rejected", "state_damaged"));
        var session = Open();
        await session.ConnectAsync(Server);
        Assert.Equal((ConnectionState.Disconnected, true, true), (session.State, session.IsDamaged, session.WantsConnection));
        _clock.Now += TimeSpan.FromMinutes(5);
        session.Tick();
        await Task.Delay(50);
        Assert.Equal(1, _core.Connections);
        // No ends the attempt, and a new one asks again.
        await session.DisconnectAsync();
        Assert.Equal((false, false), (session.IsDamaged, session.WantsConnection));
        await session.ConnectAsync(Server);
        Assert.True(session.IsDamaged);

        _core.Connecting = Task.CompletedTask;
        await session.StartAgainAsync();
        Assert.Equal((ConnectionState.Online, false), (session.State, session.IsDamaged));
        Assert.Equal([false, false, true], _core.Connected.Select(c => c.Reset));
        Assert.Empty(_notices);
    });

    [Fact]
    public Task Group_that_cannot_be_left_can_be_forgotten() => Run(async () =>
    {
        _core.Fail("leave_group", "timeout");
        var session = await Connect();
        await Join(session, FakeCore.Member("mac"));
        await Assert.ThrowsAsync<CoreFailure>(session.LeaveGroupAsync);
        Assert.NotNull(session.Group);
        // It also works while the relay is away.
        _core.Emit("core-offline");
        await Until(() => session.State == ConnectionState.Reconnecting, "offline");
        _core.Answers["forget_group"] = _ =>
        {
            _core.Know();
            return Task.FromResult<object?>(null);
        };
        await session.ForgetGroupAsync();
        await Until(() => session.Group is null, "forgotten");
    });

    [Fact]
    public Task Verification_code_does_not_enter_the_history() => Run(async () =>
    {
        var session = await Connect();
        await Join(session, FakeCore.Member("pixel", platform: "android"));
        await session.AllowCodesAsync(session.Peers[0], true);
        var call = _core.CallsTo("allow_codes").Single();
        Assert.Equal(("pixel", true), (call.Text("deviceId"), call.GetProperty("allow").GetBoolean()));
        var codes = new List<VerificationCode>();
        session.Events.CodeReceived += codes.Add;
        session.ChangeSettings(s => s with { SharesCopies = true });
        _core.Emit("code", new { messageId = "1", deviceId = "pixel", deviceName = "Pixel 5", code = "482913", source = "Bank", app = "Messages" });
        _core.Emit("code", new { messageId = "2", deviceId = "pixel", deviceName = "Pixel 5", code = "7359", source = "", app = "Messages" });
        await Until(() => codes.Count == 2, "codes");
        Assert.Equal([new("482913", "Bank", "Pixel 5"), new("7359", "Messages", "Pixel 5")], codes);
        Assert.Empty(session.History.Current.Entries);
        Assert.Empty(_core.CallsTo("send_text_to_group"));
        Assert.Empty(_notices);
    });

    [Fact]
    public Task Group_content_arrives_without_a_question() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        ListOffers(Offer("1", needsApproval: false), Offer("2", "b.txt", "mac"));
        await Until(() => session.History.Current.Entries.Any(e => e.Title == "a.txt") && session.Transfers.Jobs.IsEmpty, "file of the group");
        Assert.Equal("b.txt", Assert.Single(session.Transfers.Offers).FileName);
        // Nothing needs the attention of the user.
        Assert.Empty(_notices);
    });

    [Fact]
    public Task Known_device_is_saved_changed_and_used() => Run(async () =>
    {
        _core.Know(contacts: [FakeCore.Met("mac")]);
        var session = await Connect();
        await Until(() => session.Known.Contacts.SequenceEqual([new("mac", "MAC", "ios")]), "contact");
        _core.Know(saved: [FakeCore.Saved("mac", tag: "Work")]);
        await session.Known.SaveAsync(session.Known.Contacts[0]);
        var added = _core.CallsTo("save_device").Single();
        Assert.Equal(("mac", "ask"), (added.Text("deviceId"), added.Text("rule")));
        await Until(() => session.Known is { Devices.Count: 1, Contacts.IsEmpty: true }, "list");
        var mac = session.Known.Devices[0];
        Assert.Equal(new KnownDevice("mac", "MAC", "macos", true, DeviceRule.Ask, "Work"), mac);

        await session.Known.SetRuleAsync(mac, DeviceRule.Deny);
        await session.Known.SetTagAsync(mac, " Family ");
        Assert.Equal([("deny", null), (null, "Family")], _core.CallsTo("update_device").Select(c => (c.Text("rule"), c.Text("tag"))));

        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], mac.Peer);
        await Until(() => _core.CallsTo("send_file").Any(), "sent");
        var sent = _core.CallsTo("send_file").Single();
        Assert.Equal(("mac", "a.txt", "file", _folder["a.txt"]), (sent.Text("deviceId"), sent.Text("name"), sent.Text("content"), sent.Text("path")));

        _core.Emit("core-offline");
        await Until(() => session.Known.Devices is [{ IsOnline: false }], "offline");
        await session.DisconnectAsync();
        Assert.Empty(session.Known.Devices);
    });

    [Fact]
    public Task Copied_text_reaches_the_group_only_when_the_user_wants_that() => Run(async () =>
    {
        _core.Answer("send_text_to_group", new[] { new { deviceId = "phone", state = "received" } });
        var session = await Connect();
        await Join(session, FakeCore.Member("phone", online: false));
        session.ChangeSettings(s => s with { SharesCopies = true });
        session.ShareCopy(Make.Clip("nobody is online"));
        _core.Know([FakeCore.Member("phone")], isStopped: true);
        await Until(() => session.Peers[0].IsOnline, "device list");
        session.ShareCopy(Make.Clip("nothing can be sent"));
        _core.Know([FakeCore.Member("phone")]);
        await Until(() => session.Group is { IsStopped: false }, "group");
        session.ChangeSettings(s => s with { SharesCopies = false });
        session.ShareCopy(Make.Clip("off"));
        session.ChangeSettings(s => s with { SharesCopies = true });
        session.ShareCopy(ClipEntry.FileList(["a.txt"], "PC", _clock.Now));
        session.ShareCopy(ClipEntry.Content([Make.Text("cells"), new(ClipFormat.Png, [1])], "PC", _clock.Now));
        session.ShareCopy(Make.Clip("hello\r\nworld"));
        session.ShareCopy(Make.Clip("hello\nworld"));
        var received = new List<string>();
        session.Events.ClipReceived += entry => received.Add(entry.Title);
        _core.Emit("text", new { messageId = "1", text = "from\nMac", deviceName = "Mac" });
        await Until(() => received.Count == 1, "received");
        // The text of the group does not go back to it.
        session.ShareCopy(session.History.Current.Entries[0]);
        await Task.Delay(50);
        Assert.Equal(["hello\nworld"], _core.CallsTo("send_text_to_group").Select(c => c.Text("text")));

        _core.Fail("send_text_to_group", "timeout");
        session.ShareCopy(Make.Clip("again"));
        await Until(() => _notices.Contains("The copied text did not reach your group: why"), "failure");
        _core.Answer("send_text_to_group", Array.Empty<object>());
        session.ShareCopy(Make.Clip("again"));
        await Until(() => _core.CallsTo("send_text_to_group").Count() == 3, "second attempt");
    });

    [Fact]
    public Task User_hears_when_a_text_may_not_have_arrived() => Run(async () =>
    {
        _core.Answer("send_text_to_group", new[] { new { deviceId = "a", state = "received" }, new { deviceId = "b", state = "unconfirmed" }, new { deviceId = "c", state = "offline" } });
        var session = await Connect();
        await Join(session, FakeCore.Member("a"), FakeCore.Member("b"), FakeCore.Member("c", online: false));
        session.ChangeSettings(s => s with { SharesCopies = true });
        session.ShareCopy(Make.Clip("text"));
        await Until(() => _notices.Count > 0, "notice");
        _core.Emit("text-answered", new { messageId = "1", deviceId = "a", deviceName = "A", accepted = true });
        _core.Emit("text-answered", new { messageId = "2", deviceId = "a", deviceName = "A", accepted = false });
        await Until(() => _notices.Count > 1, "second notice");
        Assert.Equal(["B may not have received the text.", "A declined the text."], _notices);
        // One device has it, so copying it again sends nothing.
        session.ShareCopy(Make.Clip("text"));
        // Nobody has this one.
        _core.Answer("send_text_to_group", new[] { new { deviceId = "b", state = "unconfirmed" } });
        session.ShareCopy(Make.Clip("other"));
        await Until(() => _notices.Count > 2, "third notice");
        session.ShareCopy(Make.Clip("other"));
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
        var call = _core.CallsTo("rename").Single();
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
        Assert.Empty(_core.CallsTo("rename"));
        _core.Emit("core-resync", new { cause = "reconnected" });
        await Until(() => _core.CallsTo("rename").Any(), "name");
        _core.Emit("core-resync", new { cause = "reconnected" });
        await Task.Delay(50);
        Assert.Equal("Office", _core.CallsTo("rename").Single().Text("deviceName"));
    });

    [Fact]
    public Task Own_relay_stays_when_the_PC_uses_another_one() => Run(async () =>
    {
        var session = await Connect();
        Assert.Equal((Server, Server), (session.Settings.Server, session.Settings.OwnServer));
        await session.ConnectAsync(RelayAddress.SendCopy);
        Assert.Equal((RelayAddress.SendCopy, Server), (session.Settings.Server, session.Settings.OwnServer));
        Assert.Equal([Server, "https://relay.sendcopy.cc"], _core.Connected.Select(c => c.Server));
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
        Assert.Empty(_core.CallsTo("devices"));
        Assert.Equal(ConnectionState.Disconnected, session.State);
    });

    [Fact]
    public Task Everything_is_read_again_after_a_gap() => Run(async () =>
    {
        var session = await Connect();
        await Until(() => _core.CallsTo("relay_usage").Any(), "first reading");
        foreach (var command in new[] { "devices", "meeting", "join_requests", "pending_offers", "relay_usage" }) Assert.Single(_core.CallsTo(command));
        _core.Emit("core-resync", new { cause = "overflow" });
        await Until(() => new[] { "devices", "meeting", "join_requests", "pending_offers", "relay_usage" }.All(c => _core.CallsTo(c).Count() == 2), "second reading");
    });

    [Fact]
    public Task Slow_commands_do_not_hold_up_the_others() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        _core.Answer("show_group_code", new { qr = "SENDCOPY1:g", code = "one-two-three-four", validitySeconds = 120 });
        var session = await Connect();
        await Join(session, FakeCore.Member("pixel", platform: "android"));
        session.ChangeSettings(s => s with { SharesCopies = true });
        session.ShareCopy(Make.Clip("text"));
        await session.ShowGroupCodeAsync();
        session.Meetings.HideGroupCode();
        await session.Meetings.CancelAsync();
        await session.AllowCodesAsync(session.Peers[0], true);
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        await session.Transfers.SendAsync([_folder["a.txt"]], session.Peers[0]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "sent file");
        CoreLane[] Lanes(params string[] commands) => [.. commands.Select(c => _core.Lanes[c]).Distinct()];
        // A text waits up to 15 seconds for its receipt, and a file as long as it takes.
        Assert.Equal([CoreLane.Own], Lanes("send_text_to_group", "send_file"));
        // These answer at once, also while the relay does not.
        Assert.Equal([CoreLane.Local], Lanes("devices", "meeting", "join_requests", "show_group_code", "hide_code", "cancel_meeting", "allow_codes"));
        Assert.Equal([CoreLane.Command], Lanes("create_one_time_code", "pending_offers", "relay_usage"));
        Assert.Equal([CoreLane.Events], Lanes("next_event"));
    });

    [Fact]
    public Task Failed_connection_is_tried_again() => Run(async () =>
    {
        _core.Connecting = Task.FromException(FakeCore.Failure("timeout"));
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
        _core.Connecting = Task.CompletedTask;
        _clock.Now += TimeSpan.FromSeconds(10);
        session.Tick();
        await Until(() => session.State == ConnectionState.Online, "connected");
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
        _core.Answers["send_file"] = call => call.GetProperty("name").GetString() == "a.txt" ? throw FakeCore.Failure("rejected", "declined") : Task.FromResult<object?>(null);
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc"), _folder.Write("b.txt", "abc")], Phone);
        await Until(() => _core.CallsTo("send_file").Count() == 2 && session.Transfers is { Running.IsEmpty: true, Jobs.Count: 1 }, "second file");
        var stopped = Assert.Single(session.Transfers.Jobs);
        Assert.Equal(("a.txt", "why"), (stopped.Name, stopped.Problem));
        Assert.NotEqual(_core.CallsTo("send_file").First().GetProperty("transferId").GetString(), stopped.Id);

        _core.Answer("send_file", null);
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
        _core.Fail("send_file", "disconnected");
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        await Until(() => session.Transfers.Running.IsEmpty, "interruption");
        var id = Assert.Single(session.Transfers.Jobs).Id;
        session.Tick();
        Assert.Single(_core.CallsTo("send_file"));
        await session.DisposeAsync();

        _core = new();
        session = await Connect();
        Assert.Equal("Interrupted when SendCopy quit.", session.Transfers.Jobs.Single().Problem);
        Assert.Empty(_core.CallsTo("send_file"));
        session.Transfers.Retry([id]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "transfer after restart");
        Assert.Equal(id, _core.CallsTo("send_file").Single().GetProperty("transferId").GetString());
    });

    [Fact]
    public Task Outage_pauses_new_attempts_for_a_moment() => Run(async () =>
    {
        _core.Fail("send_file", "transport");
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        await Until(() => session.Transfers.Running.IsEmpty, "failure");
        _core.Answer("send_file", null);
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
        var call = _core.CallsTo("receive_file").Single();
        Assert.Equal(("1", path), (call.Text("transferId"), call.Text("destination")));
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

    /// Lets a receive command save a bundle with this text, as the core does.
    private void ReceiveBundle(string text)
    {
        _core.Answers["receive_file"] = call =>
        {
            File.WriteAllText(call.Text("destination")!, text);
            return Task.FromResult<object?>(new { confirmation = "confirmed" });
        };
        _core.Answers["unpack_clipboard_bundle"] = call =>
        {
            var part = Path.Combine(call.Text("directory")!, "text");
            File.Copy(call.Text("path")!, part);
            return Task.FromResult<object?>(new[] { new { format = "text", path = part } });
        };
    }

    [Fact]
    public Task Downloaded_content_is_never_lost() => Run(async () =>
    {
        ReceiveBundle("only copy");
        var session = await Connect();
        // The disk is full at the wrong moment.
        File.WriteAllText(_folder[Path.Combine("data", "entries")], "");
        ListOffers(Offer(TransferJob.NewId(), content: "clipboard", needsApproval: false));
        await Until(() => session.Transfers.Jobs.SingleOrDefault() is { IsSaved: false, Problem: not null }, "failure");
        var bundle = session.Transfers.Jobs[0].Path;
        await session.DisposeAsync();
        File.Delete(_folder[Path.Combine("data", "entries")]);

        // The sender is gone meanwhile, and the core knows nothing of the transfer any more.
        var answers = _core.Answers;
        _core = new();
        foreach (var (op, answer) in answers.Where(a => a.Key != "pending_offers")) _core.Answers[op] = answer;
        _core.Fail("receive_file", "rejected", "unavailable");
        session = await Connect();
        Assert.True(File.Exists(bundle));
        _notices.Clear();
        var copied = new List<string>();
        session.Events.ClipReceived += entry => copied.Add(entry.Title);
        session.Transfers.Retry();
        await Until(() => session.Transfers.Jobs.IsEmpty, "end");
        Assert.Equal(["only copy"], copied);
        Assert.Equal("only copy", session.History.Current.Entries[0].Title);
        Assert.Equal(["Clipboard saved. Phone may not know that it arrived."], _notices);
        Assert.False(File.Exists(bundle));
    });

    [Fact]
    public Task Discarded_content_that_is_complete_comes_into_the_history() => Run(async () =>
    {
        ReceiveBundle("only copy");
        var session = await Connect();
        _core.Fail("unpack_clipboard_bundle", "io");
        ListOffers(Offer(TransferJob.NewId(), content: "clipboard", needsApproval: false));
        await Until(() => session.Transfers.Jobs.SingleOrDefault()?.Problem is not null, "failure");
        var id = session.Transfers.Jobs[0].Id;
        ReceiveBundle("only copy");
        session.Transfers.Discard([id]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "end");
        Assert.Equal("only copy", session.History.Current.Entries.Single().Title);
        Assert.Equal(TransferResult.Done, session.Transfers.Recent.Single().Result);

        // What cannot be read goes away, because the user wants that.
        _core.Fail("unpack_clipboard_bundle", "io");
        ListOffers(Offer(TransferJob.NewId(), content: "clipboard", needsApproval: false));
        await Until(() => session.Transfers.Jobs.SingleOrDefault()?.Problem is not null, "second failure");
        session.Transfers.Discard([session.Transfers.Jobs[0].Id]);
        await Until(() => session.Transfers.Jobs.IsEmpty, "second end");
        Assert.Empty(Directory.GetDirectories(_folder[Path.Combine("data", "staging")]));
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
        // Only the kind of the content counts. The name can be anything.
        ListOffers(Offer("2", "sendcopy-clipboard.scclip"), Offer("3", "b.txt", content: "clipboard"), Offer("4", "c.txt", "laptop"));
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
        var blocked = Directory.CreateDirectory(_folder[Path.Combine("data", "open-transfers.enc.tmp")]);
        ListOffers(Offer("2", "b.txt"));
        await Until(() => session.Transfers.Offers.Count == 1 && _notices.Count > 0, "failure");
        blocked.Delete();
        _clock.Now += TimeSpan.FromHours(1);
        ListOffers(Offer("3", "c.txt"));
        await Until(() => session.Transfers.Offers.Any(o => o.TransferId == "3"), "question for the next file");
        Assert.Empty(session.Transfers.Jobs);
    });

    [Fact]
    public Task Nothing_is_discarded_when_the_list_cannot_be_saved() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        _core.Fail("receive_file", "transport");
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0], all: true);
        await Until(() => session.Transfers.Running.IsEmpty, "failure");
        var blocked = Directory.CreateDirectory(_folder[Path.Combine("data", "open-transfers.enc.tmp")]);
        Assert.ThrowsAny<Exception>(() => session.Transfers.Discard(["1"]));
        Assert.Single(session.Transfers.Jobs);
        blocked.Delete();
        session.Transfers.Discard(["1"]);
        // "Receive all" ends two minutes after the last transfer under it.
        _clock.Now += TimeSpan.FromMinutes(3);
        ListOffers(Offer("2"));
        await Until(() => session.Transfers.Offers.Count == 1, "question for the next file");
        Assert.Empty(session.Transfers.Jobs);
    });

    [Fact]
    public Task Download_never_continues_on_another_relay() => Run(async () =>
    {
        _core.Fail("receive_file", "io");
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.SingleOrDefault()?.Problem is not null, "failure");
        // The PC changes the relay while the drive of the file has not answered.
        session.Transfers.Retry();
        session.Transfers.CoreRelay = "https://other.example";
        await Until(() => session.Transfers.Running.IsEmpty, "end");
        Assert.Single(_core.CallsTo("receive_file"));
        Assert.Null(session.Transfers.Jobs.Single().Problem);
    });

    [Fact]
    public Task Discarded_download_keeps_its_file_and_relay_until_both_are_done() => Run(async () =>
    {
        _core.Fail("receive_file", "io");
        _core.Fail("discard_transfer", "io");
        var session = await Connect();
        foreach (var id in new[] { "1", "2" })
        {
            ListOffers(Offer(id, id + ".txt"));
            await Until(() => session.Transfers.Offers.Count == 1, "offer");
            session.Transfers.Accept(session.Transfers.Offers[0]);
            await Until(() => session.Transfers.Jobs.Exists(j => j.Id == id && j.Problem is not null), "failure");
        }
        // Another program has the file open.
        session.Transfers.Discard(["1"]);
        await session.ConnectAsync("https://other.example");
        session.Transfers.Discard(["2"]);
        await Until(() => _core.CallsTo("relay_usage").Count() == 2, "other relay");
        await Until(() => _core.CallsTo("discard_transfer").Count() == 2, "the partial file of the second one");
        Assert.Equal([("1", false), ("2", true)], _core.CallsTo("discard_transfer").Select(c => (c.Text("transferId")!, c.GetProperty("localOnly").GetBoolean())));
        await session.DisposeAsync();

        _core = new();
        session = await Connect();
        await Until(() => _core.CallsTo("discard_transfer").Count() == 2, "second attempts");
        Assert.Equal([("1", _folder[Path.Combine("received", "1.txt")]), ("2", _folder[Path.Combine("received", "2.txt")])],
            _core.CallsTo("discard_transfer").Select(c => (c.Text("transferId")!, c.Text("destination")!)));
    });

    [Fact]
    public Task Discarding_ends_the_transfer_for_both_devices() => Run(async () =>
    {
        _core.Fail("receive_file", "io");
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.SingleOrDefault()?.Problem is not null, "failure");
        session.Transfers.Cancel("1");
        await Until(() => _core.CallsTo("discard_transfer").Any(), "relay informed");
        Assert.Equal(_folder[Path.Combine("received", "a.txt")], _core.CallsTo("discard_transfer").Single().GetProperty("destination").GetString());
        Assert.Empty(session.Transfers.Jobs);
    });

    [Fact]
    public Task Running_transfer_is_cancelled_through_the_core() => Run(async () =>
    {
        var answer = new TaskCompletionSource<object?>();
        _core.Answers["send_file"] = _ => answer.Task;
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

    [Fact]
    public Task Transfer_can_be_cancelled_before_the_core_runs_it() => Run(async () =>
    {
        _core.CanCancel = false;
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        // The app still looks for the folder of the file.
        session.Transfers.Cancel("1");
        await Until(() => session.Transfers.Jobs.IsEmpty, "end");
        Assert.Empty(_core.CallsTo("receive_file"));
        Assert.Equal("1", _core.CallsTo("discard_transfer").Single().Text("transferId"));
        Assert.Equal(TransferResult.Cancelled, session.Transfers.Recent.Single().Result);

        // The command is on its way, but the core has not begun with it.
        var answer = new TaskCompletionSource<object?>();
        _core.Answers["send_file"] = _ => answer.Task;
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        var id = session.Transfers.Jobs.Single().Id;
        session.Transfers.Cancel(id);
        session.Tick();
        Assert.Empty(_core.Cancelled);
        _core.CanCancel = true;
        session.Tick();
        session.Tick();
        Assert.Equal([id], _core.Cancelled);
        answer.SetException(FakeCore.Failure("rejected", "cancelled"));
        await Until(() => session.Transfers.Jobs.IsEmpty, "cancelled");

        // Something else stops it before the core hears of the user.
        _core.CanCancel = false;
        var failing = new TaskCompletionSource<object?>();
        _core.Answers["send_file"] = _ => failing.Task;
        await session.Transfers.SendAsync([_folder["a.txt"]], Phone);
        session.Transfers.Cancel(session.Transfers.Jobs.Single().Id);
        failing.SetException(FakeCore.Failure("transport"));
        await Until(() => session.Transfers.Jobs.IsEmpty, "discarded");
        Assert.Equal(2, _core.CallsTo("discard_transfer").Count());
    });

    [Fact]
    public Task Discarded_offer_does_not_come_back() => Run(async () =>
    {
        _core.Fail("receive_file", "io");
        _core.Fail("discard_transfer", "timeout");
        var session = await Connect();
        ListOffers(Offer("1"));
        await Until(() => session.Transfers.Offers.Count == 1, "offer");
        session.Transfers.Accept(session.Transfers.Offers[0]);
        await Until(() => session.Transfers.Jobs.SingleOrDefault()?.Problem is not null, "failure");
        session.Transfers.Discard(["1"]);
        ListOffers(Offer("1", needsApproval: false), Offer("2"));
        await Until(() => session.Transfers.Offers.Count == 1, "list");
        Assert.Equal(("2", 0), (session.Transfers.Offers[0].TransferId, session.Transfers.Jobs.Count));
    });

    [Fact]
    public Task Relay_hears_later_of_a_transfer_that_ended_without_it() => Run(async () =>
    {
        _core.Fail("send_file", "io");
        _core.Fail("discard_transfer", "disconnected");
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc"), _folder.Write("b.txt", "abc")], Phone);
        await Until(() => session.Transfers.Jobs.All(j => j.Problem is not null), "failures");
        string[] ids = [.. session.Transfers.Jobs.Select(j => j.Id)];
        session.Transfers.Discard(ids);
        await Until(() => _core.CallsTo("discard_transfer").Count() == 2, "attempts");
        await session.DisposeAsync();

        _core = new();
        _core.Answers["discard_transfer"] = call => call.Text("transferId") == ids[0] ? throw FakeCore.Failure("rejected", "unavailable") : throw FakeCore.Failure("timeout");
        session = Open();
        // Another relay knows nothing of them.
        await session.ConnectAsync("https://other.example");
        await Until(() => _core.CallsTo("relay_usage").Any(), "other relay");
        Assert.Empty(_core.CallsTo("discard_transfer"));
        await session.ConnectAsync(Server);
        await Until(() => _core.CallsTo("discard_transfer").Count() == 2, "second attempts");
        Assert.Equal(ids, _core.CallsTo("discard_transfer").Select(c => c.Text("transferId")));
        await Task.Delay(50);
        // The relay has answered for the first one.
        _core.Answer("discard_transfer", null);
        _core.Emit("core-resync", new { cause = "reconnected" });
        await Until(() => _core.CallsTo("discard_transfer").Count() == 3, "third attempt");
        Assert.Equal(ids[1], _core.CallsTo("discard_transfer").Last().Text("transferId"));
        await Task.Delay(50);
        _core.Emit("core-resync", new { cause = "reconnected" });
        await Until(() => _core.CallsTo("relay_usage").Count() == 4, "another connection");
        Assert.Equal(3, _core.CallsTo("discard_transfer").Count());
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
        _core.Fail("send_file", "disconnected");
        _core.Answer("create_one_time_code", Code);
        var session = await Connect();
        await session.Transfers.SendAsync([_folder.Write("a.txt", "abc")], Phone);
        await Until(() => session.Transfers.Running.IsEmpty, "interruption");
        // Declined, so the job waits for Retry under a new ID.
        _core.Fail("send_file", "rejected", "declined");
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
        _core.Answers["send_file"] = _ => answer.Task;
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
        await Join(session);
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
        _core.Fail("send_file", "io");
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

    /// The answer to `create_one_time_code`.
    private static object Code => new { qr = "SENDCOPY1:x", code = "123456", validitySeconds = 60 };

    /// Another device has entered this code, and both know each other then.
    private void MeetReceiver(string code = "123456")
    {
        Meet("finishing", "transfer", "host", code: code);
        _core.Emit("meeting", new { stage = "done", purpose = "transfer", role = "host", code, deviceId = "laptop", deviceName = "Laptop" });
    }

    [Fact]
    public Task Entered_code_brings_its_file() => Run(async () =>
    {
        ReceiveFiles();
        var session = await Connect();
        await Assert.ThrowsAsync<SessionException>(() => session.Codes.EnterAsync("12345"));
        await session.Codes.EnterAsync("123 456");
        Assert.Equal("123456", _core.CallsTo("enter_code").Single().Text("code"));
        _core.Emit("meeting", new { stage = "done", purpose = "transfer", role = "guest", deviceId = "laptop", deviceName = "Laptop" });
        await Until(() => _notices.Contains("Connected to Laptop. The content arrives now."), "notice");
        ListOffers(Offer("1", "a.txt", "laptop", needsApproval: false));
        await Until(() => session.History.Current.Entries.Count == 1, "file by code");
    });

    [Fact]
    public Task Shared_content_goes_to_the_device_that_entered_the_code() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        _core.Answers["pack_clipboard_bundle"] = call =>
        {
            File.WriteAllText(call.Text("destination")!, "bundle");
            return Task.FromResult<object?>(null);
        };
        var session = await Connect();
        await session.Codes.ShareAsync(Make.Clip("text"));
        await Assert.ThrowsAsync<SessionException>(() => session.Codes.ShareAsync(Make.Clip("second")));
        var share = session.Codes.Share!;
        Assert.Equal(("123456", "SENDCOPY1:x", _clock.Now.AddMinutes(1), true), (share.Code, share.Qr, share.Expires, share.IsBundle));

        // A late event can be about an earlier code, whose content is gone.
        MeetReceiver("999999");
        Meet("enter-number", "transfer", "host", deviceName: "Laptop", code: "123456");
        await Until(() => session.Meetings.Current?.Stage == MeetingStage.EnterNumber, "meeting");
        Assert.Empty(session.Transfers.Jobs);
        // The time of the code is over, its window is closed and the connection was away, but the meeting goes on.
        _clock.Now += TimeSpan.FromMinutes(9);
        session.Tick();
        session.Codes.Close();
        _core.Emit("core-offline");
        await Until(() => session.State == ConnectionState.Reconnecting, "offline");
        _core.Emit("core-resync", new { cause = "reconnected" });
        await Until(() => session is { State: ConnectionState.Online, Meetings.Current: null }, "online");
        session.Tick();
        Assert.Same(share, session.Codes.Share);
        MeetReceiver();
        await Until(() => _core.CallsTo("send_file").Any() && session.Transfers.Jobs.IsEmpty, "sent by code");
        var sent = _core.CallsTo("send_file").Single();
        Assert.Equal(("laptop", "clipboard"), (sent.Text("deviceId"), sent.Text("content")));
        Assert.Null(session.Codes.Share);
        Assert.Empty(Directory.GetDirectories(_folder[Path.Combine("data", "staging")]));
        Assert.Empty(_notices);
    });

    [Fact]
    public Task Code_is_over_after_a_failed_meeting() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        var session = await Connect();
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        // This PC enters another code meanwhile, and that has nothing to do with its own one.
        Meet("waiting", "transfer");
        Fail("timeout", "It took too long.", "transfer");
        Fail("timeout", "An earlier code.", "transfer", "host", "999999");
        await Until(() => _notices.Count == 2, "first failures");
        Assert.NotNull(session.Codes.Share);
        Meet("waiting", "transfer", "host", code: "123456");
        await Until(() => session.Meetings.Current is not null, "meeting");
        // The check can find the end before the event is here.
        _clock.Now += TimeSpan.FromSeconds(3);
        session.Tick();
        await Until(() => session.Meetings.Current is null, "end");
        Fail("wrong_number", "The numbers are not the same.", "transfer", "host", "123456");
        await Until(() => session.Codes.Share is null, "second failure");
        Assert.Equal("The numbers are not the same.", _notices.Last());
        Assert.Empty(session.Transfers.Jobs);
        Assert.True(File.Exists(_folder["a.txt"]));
    });

    [Fact]
    public Task Used_code_does_not_wait_for_ever() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        var session = await Connect();
        var file = ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now);
        await session.Codes.ShareAsync(file);
        Meet("waiting", "transfer", "host", code: "123456");
        await Until(() => session.Codes.IsUsed, "used code");
        _clock.Now += TimeSpan.FromMinutes(11);
        session.Tick();
        Assert.Equal((null, "The one-time code expired."), (session.Codes.Share, _notices.Single()));

        // The user can end it at any time.
        await session.Codes.ShareAsync(file);
        Assert.False(session.Codes.IsUsed);
        Meet("waiting", "transfer", "host", code: "123456");
        await Until(() => session.Codes.IsUsed, "used code");
        var before = _core.CallsTo("cancel_meeting").Count();
        session.Codes.Cancel();
        Assert.Null(session.Codes.Share);
        await Until(() => _core.CallsTo("cancel_meeting").Count() == before + 1, "cancelled meeting");
    });

    [Fact]
    public Task Code_also_ends_while_the_connection_is_away() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        var session = await Connect();
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        _core.Emit("core-offline");
        await Until(() => session.State == ConnectionState.Reconnecting, "offline");
        _clock.Now += TimeSpan.FromSeconds(64);
        session.Tick();
        Assert.Equal((null, "The one-time code expired."), (session.Codes.Share, _notices.Single()));
    });

    [Fact]
    public Task Cancelling_content_whose_meeting_is_over_leaves_other_meetings_alone() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        var session = await Connect();
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        BlockSaving("open-transfers");
        MeetReceiver();
        await Until(() => _notices.Count > 0, "content that waits");
        Meet("waiting", role: "host");
        await Until(() => session.Meetings.Current is { Purpose: MeetingPurpose.Join }, "other meeting");
        session.Codes.Cancel();
        Assert.Null(session.Codes.Share);
        await Until(() => _core.CallsTo("hide_code").Any(), "hidden code");
        Assert.Empty(_core.CallsTo("cancel_meeting"));
    });

    [Fact]
    public Task Next_code_waits_until_the_last_content_is_on_its_way() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        var answer = new TaskCompletionSource<object?>();
        _core.Answers["send_file"] = _ => answer.Task;
        var session = await Connect();
        var file = ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now);
        await session.Codes.ShareAsync(file);
        MeetReceiver();
        await Until(() => session.Transfers.IsStartingByCode, "sending");
        await Assert.ThrowsAsync<SessionException>(() => session.Codes.ShareAsync(file));
        await Assert.ThrowsAsync<SessionException>(() => session.Codes.EnterAsync("654321"));
        Assert.Empty(_core.CallsTo("enter_code"));
        _core.Running = new() { [session.Transfers.Jobs[0].Id] = new(0.1) };
        session.Tick();
        Assert.False(session.Transfers.IsStartingByCode);
        await session.Codes.ShareAsync(file);
        session.Codes.Cancel();
        // A problem frees it too.
        answer.SetException(FakeCore.Failure("io"));
        await Until(() => session.Transfers.Jobs[0].Problem is not null, "problem");
        await session.Codes.EnterAsync("654321");
    });

    [Fact]
    public Task Code_whose_window_is_closed_meanwhile_is_dropped() => Run(async () =>
    {
        var answer = new TaskCompletionSource<object?>();
        _core.Answers["create_one_time_code"] = _ => answer.Task;
        var session = await Connect();
        await Join(session);
        var sharing = session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        await Until(() => _core.CallsTo("create_one_time_code").Any(), "request");
        Assert.True(session.Codes.IsSharing);
        await Assert.ThrowsAsync<SessionException>(() => session.Codes.ShareAsync(Make.Clip("second")));
        await Assert.ThrowsAsync<SessionException>(session.ShowGroupCodeAsync);
        session.Codes.Close();
        answer.SetResult(Code);
        await Assert.ThrowsAsync<SessionException>(() => sharing);
        Assert.Equal((null, false), (session.Codes.Share, session.Codes.IsSharing));
        await Until(() => _core.CallsTo("hide_code").Any(), "hidden code");
    });

    [Fact]
    public Task Used_code_waits_until_the_transfer_list_can_be_saved() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        var session = await Connect();
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        BlockSaving("open-transfers");
        MeetReceiver();
        await Until(() => _notices.Count > 0, "report");
        Assert.Empty(session.Transfers.Jobs);
        Directory.Delete(_folder[Path.Combine("data", "open-transfers.enc")]);
        _clock.Now += TimeSpan.FromSeconds(5);
        session.Tick();
        await Until(() => _core.CallsTo("send_file").Any() && session.Transfers.Jobs.IsEmpty, "sent by code");
    });

    [Fact]
    public Task Only_one_code_is_shown_at_a_time() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        _core.Answer("show_group_code", new { qr = "SENDCOPY1:g", code = "one-two-three-four", validitySeconds = 120 });
        var session = await Connect();
        await Join(session);
        await session.ShowGroupCodeAsync();
        var file = ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now);
        await Assert.ThrowsAsync<SessionException>(() => session.Codes.ShareAsync(file));
        session.Meetings.HideGroupCode();
        await session.Codes.ShareAsync(file);
        await Assert.ThrowsAsync<SessionException>(session.ShowGroupCodeAsync);
        Assert.Single(_core.CallsTo("create_one_time_code"));
        session.Codes.Cancel();
        await Until(() => _core.CallsTo("hide_code").Count() == 2, "hidden code");
        await session.ShowGroupCodeAsync();
        Assert.NotNull(session.Meetings.GroupCode);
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
        Assert.Empty(_core.CallsTo("receive_file"));
        Directory.CreateDirectory(_folder["received"]);
        session.Transfers.Retry();
        await Until(() => session.Transfers.Jobs.IsEmpty, "retry");
        Assert.Single(session.History.Current.Entries);
    });

    [Fact]
    public Task Code_ends_after_its_time() => Run(async () =>
    {
        _core.Answer("create_one_time_code", Code);
        var session = await Connect();
        await session.Codes.ShareAsync(ClipEntry.FileList([_folder.Write("a.txt", "abc")], "PC", _clock.Now));
        _clock.Now += TimeSpan.FromSeconds(62);
        session.Tick();
        Assert.NotNull(session.Codes.Share);
        _clock.Now += TimeSpan.FromSeconds(2);
        session.Tick();
        Assert.Equal((null, "The one-time code expired."), (session.Codes.Share, _notices.Single()));
        await Until(() => _core.CallsTo("hide_code").Any(), "hidden code");
        Assert.True(File.Exists(_folder["a.txt"]));
    });

    private void EmitText(string id, string text) => _core.Emit("text-waiting", new { messageId = id, text, deviceId = "phone", deviceName = "Phone" });

    [Fact]
    public Task Text_of_a_saved_device_waits_for_the_answer() => Run(async () =>
    {
        var session = await Connect();
        EmitText("1", "hi\nyou");
        EmitText("2", "no");
        await Until(() => session.TextOffers.SequenceEqual([new("1", "hi\nyou", "Phone"), new("2", "no", "Phone")]), "texts");
        Assert.Empty(session.History.Current.Entries);
        _core.Answers["answer_text"] = call => Task.FromResult<object?>(new { text = call.GetProperty("accept").GetBoolean() ? "hi\nyou" : null });
        await session.AnswerTextAsync(session.TextOffers[1], accept: false);
        await session.AnswerTextAsync(session.TextOffers[0], accept: true);
        Assert.Empty(session.TextOffers);
        var entry = Assert.Single(session.History.Current.Entries);
        Assert.Equal("Phone", entry.Origin);
        Assert.Equal([Make.Text("hi\r\nyou")], entry.Parts);

        // The core does not have it any more.
        EmitText("3", "late");
        await Until(() => session.TextOffers.Count == 1, "third text");
        _core.Fail("answer_text", "rejected", "unavailable");
        await Assert.ThrowsAsync<CoreFailure>(() => session.AnswerTextAsync(session.TextOffers[0], accept: true));
        Assert.Empty(session.TextOffers);
    });

    [Fact]
    public Task Only_the_last_texts_wait() => Run(async () =>
    {
        var session = await Connect();
        for (var i = 0; i < 20; i++) EmitText($"{i}", "text");
        await Until(() => session.TextOffers.LastOrDefault()?.Id == "19", "texts");
        Assert.Equal((16, "4"), (session.TextOffers.Count, session.TextOffers[0].Id));
        // They wait in the core until the connection ends for good.
        _core.Emit("core-offline");
        await Until(() => session.State == ConnectionState.Reconnecting, "offline");
        Assert.Equal(16, session.TextOffers.Count);
        await session.DisconnectAsync();
        Assert.Empty(session.TextOffers);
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
