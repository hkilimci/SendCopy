using System.Collections.Specialized;
using SendCopy.Domain;
using SendCopy.Presentation;
using SendCopy.Session;
using Xunit;

/// What the windows show, and what the user's actions do. The core is a fake one.
public class PresentationTests : IDisposable
{
    private sealed class FakeClipboard : IClipboard
    {
        public ClipEntry? Content;
        public bool IsBlocked, IsPrivate;
        public Task WriteAsync(ClipEntry entry, bool isPrivate)
        {
            if (IsBlocked) throw new SessionException("Another app uses the clipboard.");
            (Content, IsPrivate) = (entry, isPrivate);
            return Task.CompletedTask;
        }
    }

    private readonly TempFolder _folder = new();
    private readonly Clock _clock = new();
    private readonly FakeCore _core = new();
    private readonly MemorySecrets _secrets = new();
    private readonly FakeClipboard _clipboard = new();
    private readonly List<AppModel> _models = [];

    public PresentationTests() => Directory.CreateDirectory(_folder["received"]);
    public void Dispose() => _folder.Dispose();

    private AppModel Open()
    {
        var session = new RelaySession(new(_folder["data"], _folder["received"], "PC"), _secrets, _core, _clock, () => new byte[32]);
        var model = new AppModel(session, _clipboard, new(_folder["app.json"]), _clock);
        _models.Add(model);
        return model;
    }

    private async Task<AppModel> Connect()
    {
        var model = Open();
        (model.Devices.UsesOwnRelay, model.Devices.ServerInput) = (true, "https://relay.example");
        await model.Devices.ToggleConnectionAsync();
        return model;
    }

    /// Types the words into the four boxes and joins.
    private static Task JoinGroup(AppModel model, string words)
    {
        model.Devices.TypeWord(0, words);
        return model.Devices.JoinGroupAsync();
    }

    private Task Run(Func<Task> test) => UiThread.Run(async () =>
    {
        try { await test(); }
        finally { foreach (var model in _models) await model.DisposeAsync(); }
    });

    private static Task Until(Func<bool> condition, string what) => UiThread.Until(condition, what, 5);

    private void Join(params object[] others)
    {
        _core.Emit("devices-updated", new { devices = others });
    }

    private static object Device(string id, bool online = true) => new { deviceId = id, deviceName = id.ToUpperInvariant(), platform = "macos", isConnected = online };

    private static string[] Titles(HistoryList list) => [.. list.Rows.Select(r => r.Title)];

    [Fact]
    public Task Copied_items_appear_in_both_lists() => Run(() =>
    {
        var model = Open();
        Assert.True(model.Panel.IsEmpty);
        model.Record(Make.Clip("one"));
        model.Record(Make.Clip("two"));
        Assert.Equal(["two", "one"], Titles(model.Panel));
        Assert.Equal(["two", "one"], Titles(model.Library));
        Assert.Equal(["Ctrl+1", "Ctrl+2"], model.Panel.Rows.Select(r => r.SlotText));
        Assert.Equal("one", model.Panel.AtSlot(1)?.Title);
        Assert.Null(model.Panel.AtSlot(2));
        return Task.CompletedTask;
    });

    [Fact]
    public Task Paused_recording_keeps_nothing_and_survives_a_restart() => Run(() =>
    {
        Open().TogglePause();
        var model = Open();
        Assert.True(model.IsPaused);
        model.Record(Make.Clip("secret"));
        Assert.False(model.HasHistory);
        return Task.CompletedTask;
    });

    [Fact]
    public Task New_item_changes_only_its_own_row() => Run(() =>
    {
        var model = Open();
        foreach (var text in new[] { "a", "b", "c" }) model.Record(Make.Clip(text));
        var changes = new List<NotifyCollectionChangedAction>();
        model.Library.Rows.CollectionChanged += (_, change) => changes.Add(change.Action);
        model.Library.Selected = model.Library.Rows[2];
        model.Record(Make.Clip("d"));
        Assert.Equal([NotifyCollectionChangedAction.Add], changes);
        Assert.Equal("a", model.Library.Selected?.Title);
        return Task.CompletedTask;
    });

    [Fact]
    public Task Search_and_filter_select_the_first_match() => Run(() =>
    {
        var model = Open();
        foreach (var text in new[] { "İzmir", "Ankara", "izin" }) model.Record(Make.Clip(text));
        model.Panel.Selected = model.Panel.Rows.Single(r => r.Title == "Ankara");
        model.Panel.Search = " iz ";
        Assert.Equal(["izin", "İzmir"], Titles(model.Panel));
        Assert.Equal("izin", model.Panel.Selected?.Title);
        Assert.Equal(3, model.Library.Rows.Count);
        model.Panel.Filter = HistoryList.Filters.Single(f => f.Kind == ClipKind.Image);
        Assert.Equal((true, "No matches"), (model.Panel.IsEmpty, model.Panel.EmptyText));
        model.Panel.Reset();
        Assert.Equal((3, "izin"), (model.Panel.Rows.Count, model.Panel.Selected?.Title));
        return Task.CompletedTask;
    });

    [Fact]
    public Task After_a_deletion_the_next_item_is_selected() => Run(() =>
    {
        var model = Open();
        foreach (var text in new[] { "a", "b", "c", "d" }) model.Record(Make.Clip(text));
        model.Library.Selected = model.Library.Rows[1];
        var selected = new List<string?>();
        while (model.Library.Selected is { } row)
        {
            model.Delete(row.Entry);
            selected.Add(model.Library.Selected?.Title);
        }
        Assert.Equal(["b", "a", "d", null], selected);
        return Task.CompletedTask;
    });

    [Fact]
    public Task Selection_stays_inside_the_list() => Run(() =>
    {
        var model = Open();
        model.Panel.Move(1);
        Assert.Null(model.Panel.Selected);
        foreach (var text in new[] { "a", "b" }) model.Record(Make.Clip(text));
        model.Panel.Reset();
        model.Panel.Move(-1);
        Assert.Equal("b", model.Panel.Selected?.Title);
        model.Panel.Move(1);
        model.Panel.Move(1);
        Assert.Equal("a", model.Panel.Selected?.Title);
        model.Delete(model.Panel.Selected!.Entry);
        Assert.Equal("b", model.Panel.Selected?.Title);
        return Task.CompletedTask;
    });

    [Fact]
    public Task Pinned_item_keeps_its_number() => Run(() =>
    {
        var model = Open();
        foreach (var text in new[] { "a", "b" }) model.Record(Make.Clip(text));
        model.TogglePin(model.Panel.Rows[1]);
        model.Record(Make.Clip("c"));
        Assert.Equal(["c", "a", "b"], Titles(model.Panel));
        Assert.Equal((true, "Ctrl+2"), (model.Panel.Rows[1].IsPinned, model.Panel.Rows[1].SlotText));
        model.Panel.Search = "c";
        Assert.Equal("a", model.Panel.AtSlot(1)?.Title);
        model.ClearHistory();
        Assert.Equal(["a"], Titles(model.Library));
        Assert.False(model.Activity.HasStatus);
        model.Panel.Reset();
        model.TogglePin(model.Panel.Rows[0]);
        Assert.False(model.Panel.Rows[0].IsPinned);
        return Task.CompletedTask;
    });

    [Fact]
    public Task Age_follows_the_clock() => Run(() =>
    {
        var model = Open();
        model.Record(Make.Clip("a"));
        Assert.Equal("now", model.Panel.Rows[0].Age);
        _clock.Now += TimeSpan.FromMinutes(61);
        model.Tick();
        Assert.Equal("1 hr", model.Panel.Rows[0].Age);
        return Task.CompletedTask;
    });

    [Fact]
    public Task Copy_reports_a_blocked_clipboard() => Run(async () =>
    {
        var model = Open();
        var rich = ClipEntry.Content([Make.Text("plain"), new(ClipFormat.Html, [1])], "PC", _clock.Now);
        Assert.True(await model.CopyAsync(rich));
        Assert.Same(rich, _clipboard.Content);
        Assert.True(await model.CopyAsync(rich, plain: true));
        Assert.Equal([Make.Text("plain")], _clipboard.Content!.Parts);
        _clipboard.IsBlocked = true;
        Assert.False(model.Activity.HasStatus);
        Assert.False(await model.CopyAsync(rich));
        Assert.Equal("Another app uses the clipboard.", model.Activity.Status);
    });

    [Fact]
    public Task Connection_button_stops_a_connection_that_is_tried_again() => Run(async () =>
    {
        var model = Open();
        Assert.Equal(("Connect", "Offline", true), (model.Devices.ConnectLabel, model.Devices.ConnectionText, model.Devices.CanEditServer));
        (model.Devices.UsesOwnRelay, model.Devices.ServerInput) = (true, "relay.example");
        await model.Devices.ToggleConnectionAsync();
        Assert.Contains("https://", model.Activity.Status);
        Assert.Equal("Connect", model.Devices.ConnectLabel);

        model.Devices.ServerInput = "https://relay.example/";
        await model.Devices.ToggleConnectionAsync();
        Assert.Equal(("Connected", "Disconnect", false), (model.Devices.ConnectionText, model.Devices.ConnectLabel, model.Devices.CanEditServer));
        Assert.Equal("https://relay.example", model.Devices.ServerInput);
        await JoinGroup(model, "one two three four");
        await model.Devices.ToggleConnectionAsync();

        _core.Fail("reattach", "timeout");
        await model.Devices.ToggleConnectionAsync();
        Assert.Equal(("Offline. SendCopy tries again.", "Disconnect", "why"), (model.Devices.ConnectionText, model.Devices.ConnectLabel, model.Activity.Status));
        await model.Devices.ToggleConnectionAsync();
        Assert.Equal(("Offline", "Connect", true), (model.Devices.ConnectionText, model.Devices.ConnectLabel, model.Devices.CanEditServer));
    });

    [Fact]
    public Task Action_during_another_one_is_refused_with_a_message() => Run(async () =>
    {
        var answer = new TaskCompletionSource<object?>();
        _core.Answers["claim_one_time_transfer"] = _ => answer.Task;
        var model = await Connect();
        model.Transfers.CodeInput = "123456";
        var claim = model.Transfers.ClaimAsync();
        await model.Transfers.ShareAsync(Make.Clip("a"));
        Assert.Equal((true, true), (model.Activity.Status.Contains("Wait"), model.Activity.IsBusy));
        model.Activity.CloseNotice();
        Assert.Equal("Checking the code…", model.Activity.Status);
        answer.SetResult(new { });
        await claim;
        Assert.False(model.Activity.HasStatus);
    });

    [Fact]
    public Task Group_and_devices_follow_the_session() => Run(async () =>
    {
        _core.Answer("generate_pairing_code", new { pairingCode = "one two" });
        var model = await Connect();
        Assert.True(model.Devices.NeedsGroup);
        await model.Devices.CreateGroupAsync();
        Assert.Equal((true, true, "one two"), (model.Devices.HasGroup, model.Devices.HasNoPeers, model.Devices.PairingCode));
        Join(Device("mac"), Device("phone", online: false));
        await Until(() => model.Devices.Peers.Count == 2, "devices");
        Assert.Equal(["macOS", "macOS · offline"], model.Devices.Peers.Select(p => p.Detail));
        Assert.Equal((false, "1 device online"), (model.Devices.HasNoPeers, model.Devices.Summary));
        var row = model.Devices.Peers[1];
        Join(Device("mac"), Device("phone"));
        await Until(() => row.IsOnline, "phone online");
        Assert.Same(row, model.Devices.Peers[1]);
        await model.Devices.LeaveGroupAsync();
        Assert.Equal((true, 0), (model.Devices.NeedsGroup, model.Devices.Peers.Count));
    });

    [Fact]
    public Task Failed_action_shows_its_message_and_keeps_the_input() => Run(async () =>
    {
        var model = await Connect();
        _core.Fail("pair", "rejected");
        await JoinGroup(model, "this code is wrong");
        Assert.Equal(("why", "this-code-is-wrong", false), (model.Activity.Status, model.Devices.Words.Code, model.Activity.IsBusy));
        _core.Answer("pair", null);
        await model.Devices.JoinGroupAsync();
        Assert.Equal((false, true), (model.Devices.CanJoin, model.Devices.HasGroup));
        // The new attempt made the message old.
        Assert.False(model.Activity.HasStatus);
    });

    [Fact]
    public Task Offer_asks_for_attention_and_becomes_a_transfer() => Run(async () =>
    {
        var model = await Connect();
        var attention = new List<string>();
        model.Transfers.Attention += (title, text) => attention.Add($"{title}: {text}");
        var receiving = new TaskCompletionSource<object?>();
        _core.Answers["receive_resumable_file"] = _ => receiving.Task;
        _core.Answer("pending_offers", new[]
        {
            new { transferId = "1", fileName = "a.txt", fileSize = 1536, senderDeviceId = "mac", senderDeviceName = "Mac", route = "paired" },
            new { transferId = "2", fileName = TransferJob.BundleName, fileSize = 3, senderDeviceId = "mac", senderDeviceName = "Mac", route = "paired" },
        });
        _core.Emit("transfer-v2-offers");
        await Until(() => model.Transfers.IncomingCount == 2, "offers");
        Assert.Equal(["Incoming file: Mac wants to send a.txt.", "Incoming clipboard: Mac wants to send clipboard content."], attention);
        Assert.Equal(("Mac · 1.5 KB".Replace(".", System.Globalization.CultureInfo.CurrentCulture.NumberFormat.NumberDecimalSeparator), true), (model.Transfers.Offers[0].Detail, model.Transfers.Offers[0].CanReceiveAll));
        Assert.False(model.Transfers.Offers[1].CanReceiveAll);

        model.Transfers.Accept(model.Transfers.Offers[0]);
        var row = Assert.Single(model.Transfers.Rows);
        Assert.Equal((true, "From Mac · Starting", 1), (row.IsRunning, row.Detail, model.Transfers.IncomingCount));
        receiving.SetException(FakeCore.Failure("io"));
        await Until(() => row.IsStopped, "stop");
        Assert.Equal("From Mac · why", row.Detail);
        Assert.Same(row, model.Transfers.Current);
        model.Transfers.Discard(row);
        Assert.Equal((true, false), (model.Transfers.IsEmpty, model.Transfers.HasCurrent));
    });

    [Fact]
    public Task Recent_transfers_show_what_happened() => Run(async () =>
    {
        // Noon in the time zone of this PC, so that a minute more is the same day.
        _clock.Now = new(new DateTime(2026, 12, 23, 12, 0, 0, DateTimeKind.Local));
        var model = await Connect();
        Assert.Equal((false, "No transfers."), (model.Transfers.HasRecent, model.Transfers.EmptyText));
        await model.SendFilesAsync([_folder.Write("a.txt", "abc")], new Peer("mac", "Mac", "macos", true));
        await Until(() => model.Transfers is { IsEmpty: true, HasRecent: true }, "sent file");
        Assert.Equal("No open transfers.", model.Transfers.EmptyText);
        var sent = Assert.Single(model.Transfers.Recent);
        Assert.Equal(("a.txt", true, $"To Mac · {_clock.Now:t}", "Sent", false, false), (sent.Title, sent.IsSending, sent.Detail, sent.Result, sent.HasFailed, sent.HasNote));

        _core.Fail("receive_resumable_file", "io");
        _core.Answer("pending_offers", new[] { new { transferId = "1", fileName = "b.txt", fileSize = 3, senderDeviceId = "mac", senderDeviceName = "Mac", route = "paired" } });
        _core.Emit("transfer-v2-offers");
        await Until(() => model.Transfers.IncomingCount == 1, "offer");
        model.Transfers.Accept(model.Transfers.Offers[0]);
        await Until(() => model.Transfers.StoppedCount == 1, "stop");
        model.Transfers.DiscardStopped();
        var failed = model.Transfers.Recent[0];
        Assert.Equal(("b.txt", false, $"From Mac · {_clock.Now:t}", "Failed", true, "why"), (failed.Title, failed.IsSending, failed.Detail, failed.Result, failed.HasFailed, failed.Note));
        Assert.Same(sent, model.Transfers.Recent[1]);

        // Tomorrow the time alone says too little.
        var ended = _clock.Now;
        _clock.Now += TimeSpan.FromDays(1);
        model.Tick();
        Assert.Equal($"To Mac · {ended:g}", sent.Detail);

        model.Transfers.ClearRecent();
        Assert.Equal((0, false, "No transfers."), (model.Transfers.Recent.Count, model.Transfers.HasRecent, model.Transfers.EmptyText));
    });

    [Fact]
    public Task Text_offer_asks_for_attention_once() => Run(async () =>
    {
        var model = await Connect();
        var attention = 0;
        model.Transfers.Attention += (_, _) => attention++;
        _core.Emit("clipboard-incoming", new { clipboardTransferId = "7", text = "hello", from = new { deviceName = "Mac" } });
        await Until(() => model.Transfers.HasTextOffer, "text offer");
        model.Record(Make.Clip("other change"));
        Assert.Equal((1, "Text from Mac", "hello"), (attention, model.Transfers.TextOfferTitle, model.Transfers.TextOfferText));
        await model.Transfers.AnswerTextAsync(true);
        Assert.False(model.Transfers.HasIncoming);
    });

    [Fact]
    public Task One_time_code_shows_the_time_that_is_left() => Run(async () =>
    {
        _core.Answer("create_one_time_file", new { code = "123456", validitySeconds = 60 });
        var model = await Connect();
        Assert.True(model.Transfers.CanShare);
        await model.ShareFileAsync(_folder.Write("a.txt", "abc"));
        Assert.Equal(("123 456", "a.txt", "Expires in 60 s", false), (model.Transfers.ShareCode, model.Transfers.ShareTitle, model.Transfers.ShareCountdown, model.Transfers.CanShare));
        _clock.Now += TimeSpan.FromSeconds(18.5);
        model.Tick();
        Assert.Equal("Expires in 42 s", model.Transfers.ShareCountdown);
        model.Transfers.CancelShare();
        Assert.Equal((true, true), (model.Transfers.HasNoShare, model.Transfers.CanShare));
    });

    [Fact]
    public Task Entered_code_needs_six_digits() => Run(async () =>
    {
        var model = await Connect();
        model.Transfers.CodeInput = "123 45";
        Assert.False(model.Transfers.CanClaim);
        await model.Transfers.ClaimAsync();
        Assert.Empty(_core.CallsTo("claim_one_time_transfer"));
        _core.Answer("claim_one_time_transfer", new { senderDeviceName = "Mac", creatorDeviceId = "mac" });
        model.Transfers.CodeInput = "123 456";
        await model.Transfers.ClaimAsync();
        Assert.Equal(("", false), (model.Transfers.CodeInput, model.Activity.HasStatus));
        Assert.Single(_core.CallsTo("claim_one_time_transfer"));
    });

    [Fact]
    public Task Message_goes_away_by_itself_or_when_the_user_closes_it() => Run(() =>
    {
        var activity = Open().Activity;
        Assert.Equal((false, ""), (activity.HasStatus, activity.Status));
        activity.Note("a problem");
        _models[0].Tick();
        Assert.Equal((true, true, "a problem"), (activity.HasStatus, activity.HasNotice, activity.Status));
        _clock.Now += TimeSpan.FromSeconds(8);
        _models[0].Tick();
        Assert.False(activity.HasStatus);
        activity.Note("must be read", stays: true);
        _clock.Now += TimeSpan.FromDays(1);
        _models[0].Tick();
        Assert.Equal("must be read", activity.Status);
        activity.CloseNotice();
        Assert.False(activity.HasStatus);
        return Task.CompletedTask;
    });

    [Fact]
    public Task Waiting_for_a_member_can_be_cancelled() => Run(async () =>
    {
        _core.Fail("pair", "rejected", "approval_required");
        var model = await Connect();
        await JoinGroup(model, "one two three four");
        Assert.Equal((true, false, false, ""), (model.Devices.IsWaiting, model.Devices.NeedsGroup, model.Devices.HasGroup, model.Devices.PairingCode));
        Assert.Equal((false, false), (model.Devices.CanJoin, model.Activity.HasStatus));
        await model.Devices.CancelJoinAsync();
        Assert.Equal((false, true), (model.Devices.IsWaiting, model.Devices.NeedsGroup));
    });

    [Fact]
    public Task Words_go_into_their_boxes() => Run(() =>
    {
        var devices = Open().Devices;
        Assert.Null(devices.TypeWord(0, "riv"));
        Assert.Equal(1, devices.TypeWord(0, "river "));
        Assert.Equal(3, devices.TypeWord(1, "stone-cloud-lamp"));
        Assert.Equal((true, "river-stone-cloud-lamp"), (devices.CanJoin, devices.Words.Code));
        return Task.CompletedTask;
    });

    [Fact]
    public Task Request_to_join_asks_for_attention_once() => Run(async () =>
    {
        var model = await Connect();
        await JoinGroup(model, "one two three four");
        var attention = new List<string>();
        model.Devices.Attention += (title, _) => attention.Add(title);
        _core.Answer("join_requests", new[] { new { deviceId = "phone", deviceName = "Phone", platform = "ios" } });
        _core.Emit("join-requests-changed");
        await Until(() => model.Devices.HasRequests, "request");
        _core.Emit("join-requests-changed");
        await Until(() => _core.CallsTo("join_requests").Count() == 2, "second list");
        Assert.Equal(["Phone wants to join your group"], attention);
        Assert.Equal("iOS", model.Devices.Requests[0].Detail);
        _core.Answer("join_requests", Array.Empty<object>());
        await model.Devices.AnswerAsync(model.Devices.Requests[0], accept: false);
        Assert.False(model.Devices.HasRequests);
        Assert.False(_core.CallsTo("answer_join").Single().GetProperty("accept").GetBoolean());
    });

    private static object Known(string id, string action = "ask", string? remote = "allow", string tag = "", bool online = true) => new
    {
        knownDeviceId = id, knownDeviceName = id.ToUpperInvariant(), knownDevicePlatform = "macos", action, remoteAction = remote, tag, isConnected = online,
    };

    [Fact]
    public Task Known_devices_show_what_they_accept() => Run(async () =>
    {
        _core.Answer("known_devices", new[]
        {
            Known("a"), Known("b", remote: "ask"), Known("c", remote: "oneTimeCode"), Known("d", remote: null), Known("e", online: false), Known("member"),
        });
        var model = await Connect();
        Join(Device("member"));
        await Until(() => model.Devices.Peers.Count == 1 && model.Known.Rows.Count == 5, "devices");
        Assert.Equal(
            ["macOS", "macOS · asks before it receives", "macOS · receives only with a one-time code", "macOS · has not saved this PC, needs a one-time code", "macOS · offline"],
            model.Known.Rows.Select(r => r.Detail));
        // Only these can receive something now without a code. The group comes first.
        Assert.Equal([("member", TransferRoute.Paired), ("a", TransferRoute.Known), ("b", TransferRoute.Known)], model.Receivers.Select(p => (p.Id, p.Route)));
        Assert.False(model.Known.IsEmpty);
    });

    [Fact]
    public Task Known_device_is_changed() => Run(async () =>
    {
        _core.Answer("known_devices", new[] { Known("a", tag: "work"), Known("b", tag: "Attic") });
        var model = await Connect();
        await Until(() => model.Known.Rows.Count == 2, "devices");
        Assert.Equal(["Attic", "work", "Family", "Friends"], model.Known.Tags);
        var row = model.Known.Rows[0];
        Assert.Equal(("work", false, 0), (row.TagInput, row.CanSaveTag, row.RuleIndex));

        _core.Answer("known_devices", new[] { Known("a", "allow", tag: "Family"), Known("b", tag: "Attic") });
        await model.Known.SetRuleAsync(row, DeviceRule.Allow);
        await Until(() => row.RuleIndex == 1, "rule");
        Assert.Equal("Family", row.TagInput);
        // Text that the user types stays when the list changes.
        row.TagInput = "Fam";
        _core.Answer("known_devices", new[] { Known("a", "allow", tag: "Home"), Known("b", tag: "Attic") });
        _core.Emit("known-devices-changed");
        await Until(() => row.Tag == "Home", "tag");
        Assert.Equal(("Fam", true), (row.TagInput, row.CanSaveTag));
        await model.Known.SaveTagAsync(row);
        Assert.Equal("Fam", _core.CallsTo("update_known_device").Last().GetProperty("tag").GetString());

        // A choice that the relay refused goes back.
        var shown = new List<int>();
        row.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(KnownRow.RuleIndex)) shown.Add(row.RuleIndex); };
        _core.Fail("update_known_device", "timeout");
        await model.Known.SetRuleAsync(row, DeviceRule.OneTimeCode);
        Assert.Equal((1, "why"), (shown.Last(), model.Activity.Status));

        _core.Answer("known_devices", new[] { Known("b") });
        await model.Known.ForgetAsync(row);
        Assert.Equal("B", Assert.Single(model.Known.Rows).Name);
    });

    [Fact]
    public Task Device_of_a_code_can_be_saved_or_dismissed() => Run(async () =>
    {
        object Contact(string id, string met) => new { deviceId = id, deviceName = id.ToUpperInvariant(), platform = "ios", fingerprint = "x", metAt = met };
        _core.Answer("contacts", new[] { Contact("a", "1"), Contact("b", "1") });
        var model = await Connect();
        await Until(() => model.Known.Contacts.Count == 2, "suggestions");
        Assert.Equal("Save A?", model.Known.Contacts[0].Title);
        model.Known.Dismiss(model.Known.Contacts[0]);
        Assert.Equal("Save B?", Assert.Single(model.Known.Contacts).Title);
        _core.Answer("contacts", new[] { Contact("a", "1") });
        await model.Known.SaveAsync(model.Known.Contacts[0]);
        await Until(() => !model.Known.HasContacts, "saved");
        // A new code brings the suggestion back.
        _core.Answer("contacts", new[] { Contact("a", "2") });
        _core.Emit("known-devices-changed");
        await Until(() => model.Known.HasContacts, "suggestion again");
    });

    [Fact]
    public Task Received_text_is_copied_unless_the_user_turned_that_off() => Run(async () =>
    {
        var model = await Connect();
        _core.Emit("clipboard-update", new { text = "one", from = new { deviceName = "Mac" } });
        await Until(() => _clipboard.Content?.Title == "one", "copied");
        Assert.False(model.Activity.HasStatus);
        model.CopiesReceived = false;
        _core.Emit("clipboard-update", new { text = "two", from = new { deviceName = "Mac" } });
        await Until(() => model.Latest?.Title == "two", "received");
        Assert.Equal("one", _clipboard.Content?.Title);
    });

    [Fact]
    public Task Copied_text_goes_to_the_group_with_limits() => Run(async () =>
    {
        var model = await Connect();
        await JoinGroup(model, "one two three four");
        Join(Device("mac"));
        await Until(() => model.Devices.Peers.Count == 1, "device");
        Assert.Equal((false, true), (model.SharesCopies, model.CopiesReceived));
        model.Record(Make.Clip("before"));
        model.SharesCopies = true;
        model.Record(Make.Clip("stays here"), isLocal: true);
        model.TogglePause();
        model.Record(Make.Clip("paused"));
        model.TogglePause();
        model.Record(Make.Clip("goes"));
        Assert.Equal(["goes", "stays here", "before"], Titles(model.Library));
        Assert.Equal("goes", _core.CallsTo("send_text_to_group").Single().GetProperty("text").GetString());
    });

    [Fact]
    public Task Pairing_code_is_copied_in_private() => Run(async () =>
    {
        var model = await Connect();
        await JoinGroup(model, "one two three four");
        Assert.True(await model.CopyPairingCodeAsync());
        Assert.Equal(("one-two-three-four", true, false), (_clipboard.Content!.Title, _clipboard.IsPrivate, model.HasHistory));
        await model.CopyAsync(Make.Clip("a"));
        Assert.False(_clipboard.IsPrivate);
    });

    [Fact]
    public Task Relay_of_SendCopy_is_the_standard() => Run(async () =>
    {
        var model = Open();
        Assert.Equal((false, ""), (model.Devices.UsesOwnRelay, model.Devices.ServerInput));
        await model.Devices.ToggleConnectionAsync();
        Assert.Equal("Connected", model.Devices.ConnectionText);
        await model.Devices.ToggleConnectionAsync();
        (model.Devices.UsesOwnRelay, model.Devices.ServerInput) = (true, " https://Relay.example/ ");
        await model.Devices.ToggleConnectionAsync();
        Assert.Equal("https://relay.example", model.Devices.ServerInput);
        await model.DisposeAsync();

        var next = Open();
        Assert.Equal((true, "https://relay.example"), (next.Devices.UsesOwnRelay, next.Devices.ServerInput));
    });

    [Fact]
    public Task Device_name_can_be_changed() => Run(async () =>
    {
        var devices = (await Connect()).Devices;
        Assert.Equal(("PC", false), (devices.NameInput, devices.CanRename));
        devices.NameInput = " Office ";
        Assert.True(devices.CanRename);
        await devices.RenameAsync();
        Assert.Equal(("Office", false), (devices.NameInput, devices.CanRename));
        devices.NameInput = "";
        await devices.RenameAsync();
        Assert.Equal("PC", devices.NameInput);
    });

    [Fact]
    public Task Appearance_is_kept() => Run(() =>
    {
        var model = Open();
        Assert.Equal(Appearance.System, model.Settings.Appearance);
        model.ChangeSettings(s => s with { Appearance = Appearance.Dark });
        Assert.Equal(Appearance.Dark, Open().Settings.Appearance);
        return Task.CompletedTask;
    });

    private sealed class FakeHotkeys : IHotkeys
    {
        public readonly HashSet<Shortcut> Taken = [];
        public Shortcut? Active;
        public Shortcut Standard { get; } = new(KeyModifiers.Control, 0xDE);
        public bool Activate(Shortcut shortcut) => (Active = Taken.Contains(shortcut) ? null : shortcut) is not null;
        public void Deactivate() => Active = null;
        public string Describe(Shortcut shortcut) => $"{shortcut.Modifiers} {shortcut.Key}";
        public bool TypesCharacter(Shortcut shortcut) => shortcut.Key == 'Q';
    }

    [Fact]
    public Task New_shortcut_replaces_the_standard_one() => Run(() =>
    {
        var (model, keys) = (Open(), new FakeHotkeys());
        var shortcut = new ShortcutModel(keys, model);
        Assert.Equal((keys.Standard, true, false), (keys.Active, shortcut.IsActive, shortcut.CanReset));
        shortcut.Press('V', KeyModifiers.Control | KeyModifiers.Shift);
        Assert.Equal(keys.Standard, shortcut.Current);

        shortcut.Record(true);
        Assert.Null(keys.Active);
        shortcut.Press(0x10, KeyModifiers.Shift);
        shortcut.Press('V', KeyModifiers.Control);
        Assert.Contains("other apps need it", model.Activity.Status);
        shortcut.Press('Q', KeyModifiers.Control | KeyModifiers.Alt);
        Assert.Contains("types a character", model.Activity.Status);
        keys.Taken.Add(new(KeyModifiers.Control | KeyModifiers.Shift, 'B'));
        shortcut.Press('B', KeyModifiers.Control | KeyModifiers.Shift);
        Assert.Contains("already in use", model.Activity.Status);
        Assert.True(shortcut.IsRecording);

        var chosen = new Shortcut(KeyModifiers.Control | KeyModifiers.Shift, 'V');
        shortcut.Press(chosen.Key, chosen.Modifiers);
        Assert.Equal((chosen, chosen, false, true), (keys.Active, Open().Settings.Shortcut, shortcut.IsRecording, shortcut.CanReset));
        shortcut.Reset();
        Assert.Equal((keys.Standard, false), (keys.Active, shortcut.CanReset));
        return Task.CompletedTask;
    });

    [Fact]
    public Task Cancelled_recording_returns_the_shortcut() => Run(() =>
    {
        var (model, keys) = (Open(), new FakeHotkeys());
        var shortcut = new ShortcutModel(keys, model);
        shortcut.Record(true);
        shortcut.Press(0x1B, KeyModifiers.None);
        Assert.Equal((keys.Standard, false), (keys.Active, shortcut.IsRecording));
        keys.Taken.Add(keys.Standard);
        shortcut.Record(true);
        shortcut.Record(false);
        Assert.False(shortcut.IsActive);
        Assert.Contains("Another app", shortcut.Help);
        return Task.CompletedTask;
    });

    [Theory]
    [InlineData(100, 50, 400, 400, 100, 50)] // Small pictures keep their size.
    [InlineData(4000, 1000, 400, 400, 400, 100)]
    [InlineData(100, 1000, 400, 500, 50, 500)]
    [InlineData(100, 100, -32, 0, 0, 0)] // The view has no size yet.
    public void Picture_fits_into_its_view(double width, double height, double roomWidth, double roomHeight, double shownWidth, double shownHeight) =>
        Assert.Equal((shownWidth, shownHeight), PictureZoom.Fit(width, height, roomWidth, roomHeight));

    [Theory]
    [InlineData(1, 1600, 400, 4)]
    [InlineData(1, 100, 100, 2)] // It already has its real size.
    [InlineData(1, 8000, 100, 10)]
    [InlineData(4, 1600, 400, 1)]
    [InlineData(1.5, 1600, 400, 1)]
    [InlineData(1, 1600, 0, 1)]
    public void Double_click_zooms_in_and_out(float zoom, double width, double fitted, float next) => Assert.Equal(next, PictureZoom.Toggle(zoom, width, fitted));

    [Fact]
    public void Preview_tells_size_and_date_of_a_file()
    {
        var changed = new DateTime(2026, 12, 23, 15, 10, 0);
        Assert.Equal($"5 bytes · {changed:g}", Texts.File(5, changed));
    }

    [Theory]
    [InlineData(KeyModifiers.Control, 0xDE, true)] // Ctrl+"
    [InlineData(KeyModifiers.Control, 'V', false)]
    [InlineData(KeyModifiers.Control, 0x20, false)]
    [InlineData(KeyModifiers.Control | KeyModifiers.Shift, 'V', true)]
    [InlineData(KeyModifiers.Shift, 'A', false)]
    [InlineData(KeyModifiers.None, 'A', false)]
    [InlineData(KeyModifiers.None, 0x78, true)] // F9
    [InlineData(KeyModifiers.Windows, 'Y', true)]
    [InlineData(KeyModifiers.Control | KeyModifiers.Shift, 0x10, false)] // Shift itself
    public void Shortcut_leaves_typing_and_common_commands_alone(KeyModifiers modifiers, int key, bool usable) =>
        Assert.Equal(usable, new Shortcut(modifiers, key).IsUsable);

    [Fact]
    public void Panel_takes_only_its_own_keys()
    {
        Assert.Equal(new PanelKey(PanelAction.Paste), PanelKey.From(0x0D, KeyModifiers.None));
        Assert.Equal(new PanelKey(PanelAction.PastePlain), PanelKey.From(0x0D, KeyModifiers.Shift));
        Assert.Equal(new PanelKey(PanelAction.PasteSlot, 8), PanelKey.From('9', KeyModifiers.Control));
        Assert.Equal(new PanelKey(PanelAction.PasteSlot), PanelKey.From(0x61, KeyModifiers.Control));
        Assert.Equal(new PanelKey(PanelAction.Delete), PanelKey.From(0x2E, KeyModifiers.None));
        Assert.Null(PanelKey.From(0x2E, KeyModifiers.Shift));
        Assert.Null(PanelKey.From('1', KeyModifiers.None));
        Assert.Null(PanelKey.From('A', KeyModifiers.Control));
        // Alt+Tab and Shift+Tab belong to Windows and to the focus order.
        Assert.Null(PanelKey.From(0x09, KeyModifiers.Alt));
    }

    [Fact]
    public Task Relay_traffic_and_a_file_that_waits_for_the_network_are_explained() => Run(async () =>
    {
        var usage = new { groupBytes = 1_288_490_189, groupLimit = 5_368_709_120, resetsAt = 1_800_144_000_000 };
        _core.Answer("relay_usage", usage);
        var model = await Connect();
        await Until(() => model.HasTraffic, "traffic");
        Assert.Equal(("1.2 GB of 5 GB", 24), (model.GroupTraffic.Replace(',', '.'), (int)Math.Round(model.GroupTrafficPercent)));
        Assert.StartsWith("Resets on January 17.", model.TrafficHelp);
        _core.Answer("relay_usage", new { groupBytes = 5, resetsAt = 1_800_144_000_000 });
        model.RefreshTraffic();
        await Until(() => !model.HasTraffic, "no limits");
        _core.Emit("relay-usage-warning", usage);
        await Until(() => model.HasTraffic, "warning");

        var receiving = new TaskCompletionSource<object?>();
        _core.Answers["receive_resumable_file"] = _ => receiving.Task;
        _core.Answer("pending_offers", new[] { new { transferId = "1", fileName = "a.txt", fileSize = 1536, senderDeviceId = "mac", senderDeviceName = "Mac", route = "paired" } });
        _core.Emit("transfer-v2-offers");
        await Until(() => model.Transfers.IncomingCount == 1, "offer");
        model.Transfers.Accept(model.Transfers.Offers[0]);
        var row = Assert.Single(model.Transfers.Rows);
        _core.Running = new() { ["1"] = new(0.4, "Both devices must be on the same network.") };
        model.Tick();
        Assert.Equal(("From Mac · Both devices must be on the same network.", false), (row.Detail, row.HasProgress));
        _core.Running = new() { ["1"] = new(0.4) };
        model.Tick();
        Assert.Equal(("From Mac · 40%", true), (row.Detail, row.HasProgress));
        receiving.SetException(FakeCore.Failure("io"));
        await Until(() => row.IsStopped, "stop");
        await model.Devices.ToggleConnectionAsync();
        Assert.False(model.HasTraffic);
    });

    [Fact]
    public void Settings_file_survives_damage_and_bad_shortcuts()
    {
        var file = new SettingsFile(_folder["app.json"]);
        Assert.Equal(new(), file.Load());
        file.Save(new(new(KeyModifiers.Control | KeyModifiers.Shift, 'V'), CompactPanel: true));
        Assert.Equal((new Shortcut(KeyModifiers.Control | KeyModifiers.Shift, 'V'), true), (file.Load().Shortcut!, file.Load().CompactPanel));
        file.Save(new(new(KeyModifiers.Control, 'V'), CompactPanel: true));
        Assert.Equal(new(CompactPanel: true), file.Load());
        _folder.Write("app.json", "{");
        Assert.Equal(new(), file.Load());
    }
}
