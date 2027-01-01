using System.Diagnostics;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.Json;
using SendCopy.Core;
using SendCopy.Domain;
using SendCopy.Platform;
using SendCopy.Presentation;
using SendCopy.Session;
using Xunit;

/// Sessions with the real Rust core and a real relay. Set SENDCOPY_TEST_BACKEND to the compiled Go relay,
/// and put the folder of the core library on PATH (Windows) or LD_LIBRARY_PATH (Linux).
public class LiveTests : IDisposable
{
    private readonly TempFolder _folder = new();
    private readonly Relay _relay;
    private readonly List<Device> _devices = [];

    public LiveTests()
    {
        var binary = Environment.GetEnvironmentVariable("SENDCOPY_TEST_BACKEND");
        if (binary is null) Assert.Skip("SENDCOPY_TEST_BACKEND is not set.");
        _relay = new(binary, _folder.Root);
    }

    public void Dispose()
    {
        _relay?.Dispose();
        _folder.Dispose();
    }

    private sealed class Relay : IDisposable
    {
        private static int _next = Environment.ProcessId * 64;
        private readonly string _binary, _root;
        private readonly int _port;
        private Process _process;
        public string Address => $"http://127.0.0.1:{_port}";

        public Relay(string binary, string root)
        {
            (_binary, _root) = (binary, root);
            // Outside the range of outgoing connections.
            do _port = 10_000 + Interlocked.Increment(ref _next) % 20_000; while (Answers());
            _process = Start();
        }

        public void Stop()
        {
            _process.Kill();
            _process.WaitForExit();
        }

        public Process Start()
        {
            var info = new ProcessStartInfo(_binary) { WorkingDirectory = _root, RedirectStandardError = true, RedirectStandardOutput = true };
            (info.Environment["HOST"], info.Environment["PORT"], info.Environment["DB_PATH"]) = ("127.0.0.1", $"{_port}", Path.Combine(_root, "relay.db"));
            _process = Process.Start(info)!;
            _process.BeginErrorReadLine();
            _process.BeginOutputReadLine();
            for (var end = DateTime.UtcNow.AddSeconds(20); !Answers(); Thread.Sleep(50))
                if (_process.HasExited || DateTime.UtcNow > end) throw new InvalidOperationException("The relay did not start.");
            return _process;
        }

        private bool Answers()
        {
            using var client = new TcpClient();
            try { client.Connect("127.0.0.1", _port); }
            catch (SocketException) { return false; }
            return true;
        }

        public void Dispose()
        {
            Stop();
            _process.Dispose();
        }
    }

    /// One installation of the app. It keeps its data and secrets when the app starts again.
    private sealed class Device(string name, TempFolder folder, string relay)
    {
        private readonly MemorySecrets _secrets = new();
        private Timer? _timer;
        public RelaySession Session { get; private set; } = null!;
        public readonly List<string> Notices = [];
        public string Name => name;
        public string Received => Directory.CreateDirectory(folder[name + "-received"]).FullName;
        public string StateFile => folder[Path.Combine(name, "core", "state.sealed")];
        public TransferManager Transfers => Session.Transfers;
        public Peer Peer(string other) => Session.Peers.Single(p => p.Name == other);
        public KnownDevice? Known => Session.Known.Devices.SingleOrDefault();
        public Meeting? Meeting => Session.Meetings.Current;
        public bool IsIdle => Transfers.Jobs.IsEmpty;
        public IEnumerable<string> History => Session.History.Current.Entries.Select(e => e.Title);

        public async Task Start()
        {
            Session = new(new(folder[name], Received, name), _secrets, new CoreClient());
            Session.Events.Notice += Notices.Add;
            var ui = SynchronizationContext.Current!;
            var session = Session;
            _timer = new(_ => ui.Post(_ => { if (_timer is not null) session.Tick(); }, null), null, 100, 100);
            if (!Session.Settings.AutoConnect) await Session.ConnectAsync(relay);
            await UiThread.Until(() => Session.State == ConnectionState.Online, $"{name} online");
        }

        public async Task Quit()
        {
            _timer?.Dispose();
            _timer = null;
            await Session.DisposeAsync();
        }
    }

    private async Task<Device> Start(string name)
    {
        var device = new Device(name, _folder, _relay.Address);
        _devices.Add(device);
        await device.Start();
        return device;
    }

    private async Task<(Device A, Device B)> StartPair()
    {
        var (a, b) = (await Start("a"), await Start("b"));
        await a.Session.CreateGroupAsync();
        await Scan(b, a);
        return (a, b);
    }

    /// The new device scans the QR code of a member.
    private static async Task Scan(Device device, Device member)
    {
        await Until(() => member.Session.Group?.PairingCode is not null, "words of the group");
        await member.Session.ShowGroupCodeAsync();
        await device.Session.Meetings.EnterCodeAsync(member.Session.Meetings.GroupCode!.Qr);
        await SeeEachOther(device, member);
    }

    /// The user types the words on the new device, and then its number on the member.
    private static async Task Type(Device device, Device member)
    {
        await Until(() => member.Session.Group?.PairingCode is not null, "words of the group");
        await device.Session.JoinGroupAsync(member.Session.Group!.PairingCode!);
        await Until(() => member.Session.Meetings.Requests.Count == 1, "request");
        await member.Session.Meetings.OpenAsync(member.Session.Meetings.Requests[0]);
        await Compare(device, member);
        await SeeEachOther(device, member);
    }

    /// The guest shows a number, the host types it, and the guest confirms it.
    private static async Task Compare(Device guest, Device host)
    {
        await Until(() => guest.Meeting?.Stage == MeetingStage.ShowNumber && host.Meeting?.Stage == MeetingStage.EnterNumber, "number");
        Assert.Equal((guest.Name, ""), (host.Meeting!.DeviceName, host.Meeting.Number));
        await host.Session.Meetings.EnterNumberAsync(guest.Meeting!.Number);
        await Until(() => guest.Meeting?.Stage == MeetingStage.Confirm && host.Meeting is { IsAccepted: true }, "right number");
        await guest.Session.Meetings.ConfirmNumberAsync();
        await Until(() => guest.Meeting is null && host.Meeting is null, "end of the meeting");
    }

    private static Task SeeEachOther(Device a, Device b) => Until(
        () => a.Session.Peers.Any(p => p.Name == b.Name && p.IsOnline) && b.Session.Peers.Any(p => p.Name == a.Name && p.IsOnline), "devices see each other");

    /// Both save the other one after a code, so a file needs the answer of the receiver.
    private async Task<(Device A, Device B)> StartKnownPair()
    {
        var (a, b) = (await Start("a"), await Start("b"));
        await a.Session.Codes.ShareAsync(Make.Clip("hello"));
        await b.Session.Meetings.EnterCodeAsync(a.Session.Codes.Share!.Qr);
        await Until(() => new[] { a, b }.All(d => d.IsIdle && d.Session.Known.Contacts.Count == 1) && b.History.Contains("hello"), "suggestion");
        foreach (var device in new[] { a, b }) await device.Session.Known.SaveAsync(device.Session.Known.Contacts[0]);
        await Until(() => new[] { a, b }.All(d => d.Known is { IsOnline: true, Rule: DeviceRule.Ask }), "both know each other");
        return (a, b);
    }

    private Task Run(Func<Task> test) => UiThread.Run(async () =>
    {
        try { await test(); }
        catch (Exception error) when (error is not CoreFailure)
        {
            foreach (var device in _devices) TestContext.Current.TestOutputHelper?.WriteLine(string.Join("\n", device.Notices.Prepend("Notices of a device:")));
            throw;
        }
        finally { foreach (var device in _devices) await device.Quit(); }
    });

    private static Task Until(Func<bool> condition, string what) => UiThread.Until(condition, what, 30);

    private static async Task<IncomingOffer> Offer(Device device, Func<IncomingOffer, bool>? which = null)
    {
        await Until(() => device.Transfers.Offers.Any(which ?? (_ => true)), "offer");
        return device.Transfers.Offers.First(which ?? (_ => true));
    }

    private string RandomFile(string name, int size)
    {
        File.WriteAllBytes(_folder[name], RandomNumberGenerator.GetBytes(size));
        return _folder[name];
    }

    [Fact]
    public Task Agents_send_only_to_the_group_and_never_read_the_history() => Run(async () =>
    {
        var (a, b) = await StartPair();
        using var agents = new AgentServer(a.Session, _folder.Root);
        async Task<JsonElement> Ask(object request) => JsonSerializer.SerializeToElement(
            await agents.AnswerAsync(JsonSerializer.SerializeToElement(request), CancellationToken.None));

        await Assert.ThrowsAsync<SessionException>(() => Ask(new { op = "devices" }));
        a.Session.ChangeSettings(s => s with { AgentsAllowed = true });
        var id = a.Peer("b").Id;
        var devices = await Ask(new { op = "devices" });
        Assert.Equal(id, devices[0].GetProperty("id").GetString());
        Assert.False(devices[0].TryGetProperty("pairingCode", out _));
        await Assert.ThrowsAsync<SessionException>(() => Ask(new { op = "history" }));
        await Assert.ThrowsAsync<SessionException>(() => Ask(new { op = "send_text", device = "unknown", text = "no" }));
        var answer = await Ask(new { op = "send_text", device = id, text = "one" });
        Assert.Equal("b", answer.GetProperty("sent")[0].GetString());
        await Ask(new { op = "send_text", text = "two" });
        await Until(() => b.History.Contains("one") && b.History.Contains("two"), "agent texts");
        Assert.Empty(a.History);

        var code = await Ask(new { op = "create_code", text = "by code" });
        a.Session.Codes.Close();
        Assert.Equal(a.Session.Codes.Share!.Code, code.GetProperty("code").GetString());
        a.Session.Codes.Cancel();
        var source = RandomFile("agent.bin", 700_000);
        var send = new { op = "send_file", device = id, path = source };
        await Assert.ThrowsAsync<SessionException>(() => Ask(send));
        agents.AddFolder(_folder.Root);
        var transfer = await Ask(send);
        var content = File.ReadAllBytes(source);
        File.Delete(source);
        await Until(() => a.IsIdle && b.History.Contains("agent.bin"), "agent file");
        Assert.Equal(content, File.ReadAllBytes(Path.Combine(b.Received, "agent.bin")));
        var status = await Ask(new { op = "transfer", id = transfer.GetProperty("id").GetString() });
        Assert.Equal("done", status.GetProperty("state").GetString());
        await Assert.ThrowsAsync<SessionException>(() => Ask(new { op = "transfer", id = a.Transfers.Recent[0].Id }));
        agents.SetEnabled(false);
        Assert.False(a.Session.Settings.AgentsAllowed);
    });

    [Fact]
    public Task Windows_MCP_program_uses_the_local_pipe_only_while_allowed() => Run(async () =>
    {
        Assert.SkipUnless(OperatingSystem.IsWindows(), "Needs Windows named pipes.");
        var program = Environment.GetEnvironmentVariable("SENDCOPY_MCP");
        Assert.SkipUnless(program is not null, "Set SENDCOPY_MCP to the Windows helper.");
        var (a, b) = await StartPair();
        using var agents = new AgentServer(a.Session, _folder.Root);
        var start = new ProcessStartInfo(program) { UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true };
        start.Environment["SENDCOPY_DATA"] = _folder.Root;
        using var helper = Process.Start(start)!;
        async Task<string> Call(string name, object arguments, bool error = false)
        {
            var request = new { jsonrpc = "2.0", id = 1, method = "tools/call", @params = new { name, arguments } };
            await helper.StandardInput.WriteLineAsync(JsonSerializer.Serialize(request));
            var line = await helper.StandardOutput.ReadLineAsync().WaitAsync(TimeSpan.FromSeconds(45));
            var result = JsonSerializer.Deserialize<JsonElement>(line!).GetProperty("result");
            var text = result.GetProperty("content")[0].GetProperty("text").GetString()!;
            Assert.True(result.GetProperty("isError").GetBoolean() == error, text);
            return text;
        }
        try
        {
            await Call("list_devices", new { }, error: true);
            agents.SetEnabled(true);
            Assert.Contains(a.Peer("b").Id, await Call("list_devices", new { }));
            await Call("send_text", new { text = "from MCP", device = "b" });
            await Until(() => b.History.Contains("from MCP"), "MCP text");
            agents.AddFolder(_folder.Root);
            var path = RandomFile("pipe.bin", 1024);
            await Call("send_file", new { path, device = "b" });
            Assert.Equal(File.ReadAllBytes(path), File.ReadAllBytes(Path.Combine(b.Received, "pipe.bin")));
            await Call("transfer_status", new { transfer_id = a.Transfers.Recent[0].AgentId });
            await Call("create_one_time_code", new { text = "new code" });
            agents.SetEnabled(false);
            Assert.Null(a.Session.Codes.Share);
            await Call("list_devices", new { }, error: true);
        }
        finally
        {
            helper.StandardInput.Close();
            if (!helper.HasExited) helper.Kill();
            await helper.WaitForExitAsync();
        }
    });

    [Fact]
    public Task Files_and_clipboard_content_arrive() => Run(async () =>
    {
        var (a, b) = await StartPair();
        Assert.Equal("windows", a.Peer("b").Platform);
        string[] files = [RandomFile("one.bin", 700_000), RandomFile("two.bin", 10), RandomFile("three.bin", 6_000_000)];
        await a.Transfers.SendAsync(files, a.Peer("b"));
        // Nobody has to answer in a group.
        await Until(() => b.Session.History.Current.Entries.Count == 3 && a.IsIdle && b.IsIdle, "three files");
        foreach (var file in files) Assert.Equal(File.ReadAllBytes(file), File.ReadAllBytes(Path.Combine(b.Received, Path.GetFileName(file))));

        var clip = ClipEntry.Content([Make.Text("merhaba ✓"), new(ClipFormat.Html, "<b>merhaba</b>"u8.ToArray())], "b", DateTimeOffset.UtcNow);
        await b.Transfers.SendAsync(clip, b.Peer("a"));
        await Until(() => a.Transfers.Jobs.IsEmpty && b.Transfers.Jobs.IsEmpty && a.History.Contains("merhaba ✓"), "clipboard");
        Assert.True(a.Session.History.Current.Entries[0].HasSameContent(clip));
        foreach (var name in new[] { "a", "b" }) Assert.Empty(Directory.GetDirectories(_folder[Path.Combine(name, "staging")]));
    });

    [Fact]
    public Task Lines_end_as_on_each_platform() => Run(async () =>
    {
        var (a, b) = await StartPair();
        // The first text is from an app that ends lines like Linux. It must not change on its own PC.
        var clip = ClipEntry.Content([Make.Text("one\ntwo\r\n")], "b", DateTimeOffset.UtcNow);
        b.Session.History.Add(clip);
        await b.Transfers.SendAsync(clip, b.Peer("a"));
        await Until(() => a.Session.History.Current.Entries.Count == 1, "clipboard");
        Assert.Equal([Make.Text("one\r\ntwo\r\n")], a.Session.History.Current.Entries[0].Parts);
        Assert.Equal([Make.Text("one\ntwo\r\n")], b.Session.History.Current.Entries[0].Parts);
    });

    [Fact]
    public Task Both_devices_remember_a_finished_transfer() => Run(async () =>
    {
        var (a, b) = await StartPair();
        await a.Transfers.SendAsync([RandomFile("one.bin", 700_000)], a.Peer("b"));
        await Until(() => a.Transfers.Recent.Count == 1 && b.Transfers.Recent.Count == 1, "file");
        await b.Transfers.SendAsync(ClipEntry.Content([Make.Text("merhaba"), new(ClipFormat.Html, "<b>merhaba</b>"u8.ToArray())], "b", DateTimeOffset.UtcNow), b.Peer("a"));
        await Until(() => a.Transfers.Recent.Count == 2 && b.Transfers.Recent.Count == 2, "clipboard");
        (TransferDirection, string, string, TransferResult, string?)[] Recent(Device device) => [.. device.Transfers.Recent.Select(t => (t.Direction, t.Title, t.PeerName, t.Result, t.Note))];
        Assert.Equal([(TransferDirection.Receive, "Clipboard", "b", TransferResult.Done, null), (TransferDirection.Send, "one.bin", "b", TransferResult.Done, null)], Recent(a));
        Assert.Equal([(TransferDirection.Send, "Clipboard", "a", TransferResult.Done, null), (TransferDirection.Receive, "one.bin", "a", TransferResult.Done, null)], Recent(b));
    });

    [Fact]
    public Task Declined_and_cancelled_transfers_end_on_both_devices() => Run(async () =>
    {
        var (a, b) = await StartKnownPair();
        await a.Transfers.SendAsync([RandomFile("one.bin", 10)], a.Known!.Peer);
        await b.Transfers.RejectAsync(await Offer(b));
        await Until(() => a.Transfers.Jobs.SingleOrDefault()?.Problem is not null, "declined");
        a.Transfers.Retry();
        await Offer(b);
        a.Transfers.Cancel(a.Transfers.Jobs.Single().Id);
        await Until(() => a.Transfers.Jobs.IsEmpty && b.Transfers.Offers.IsEmpty, "cancelled offer");
        Assert.Empty(Directory.GetFiles(b.Received));
        // The other device never accepted it, so it has nothing to remember.
        Assert.Equal(TransferResult.Cancelled, a.Transfers.Recent.Single(t => t.Title == "one.bin").Result);
        Assert.DoesNotContain(b.Transfers.Recent, t => t.Title == "one.bin");
    });

    [Fact]
    public Task Transfer_continues_after_the_relay_and_the_app_restart() => Run(async () =>
    {
        var (a, b) = await StartPair();
        var file = RandomFile("big.bin", 40_000_000);
        await a.Transfers.SendAsync([file], a.Peer("b"));
        await Until(() => !b.IsIdle, "transfer");
        var id = b.Transfers.Jobs[0].Id;
        await Until(() => b.Transfers.Progress.GetValueOrDefault(id) is { Share: > 0 and < 1 }, "part of the file");
        await b.Quit();
        _relay.Stop();
        await Until(() => a.Session.State == ConnectionState.Reconnecting, "outage");
        _relay.Start();
        await b.Start();
        Assert.Equal((id, true), (b.Transfers.Jobs.Single().Id, b.Transfers.Jobs.Single().Problem is not null));
        b.Transfers.Retry();
        await Until(() => a.Transfers.Jobs.IsEmpty && b.Transfers.Jobs.IsEmpty, "whole file");
        Assert.Equal(File.ReadAllBytes(file), File.ReadAllBytes(Path.Combine(b.Received, "big.bin")));
        Assert.Single(Directory.GetFiles(b.Received));
    });

    [Fact]
    public Task Code_works_without_a_group_in_both_ways() => Run(async () =>
    {
        var (a, b) = (await Start("a"), await Start("b"));
        // Six digits and the number of the other device.
        await a.Session.Codes.ShareAsync(Make.Clip("by code"));
        await b.Session.Codes.EnterAsync(a.Session.Codes.Share!.Code);
        await Compare(b, a);
        await Until(() => b.History.Contains("by code") && a.IsIdle && b.IsIdle, "clipboard by code");
        Assert.Null(a.Session.Codes.Share);
        Assert.Contains("Connected to a. The content arrives now.", b.Notices);

        // The QR code needs nothing else.
        await b.Session.Codes.ShareAsync(ClipEntry.FileList([RandomFile("file.bin", 300_000)], "b", DateTimeOffset.UtcNow));
        await a.Session.Meetings.EnterCodeAsync(b.Session.Codes.Share!.Qr);
        await Until(() => a.History.Contains("file.bin") && b.IsIdle, "file by code");
        await Assert.ThrowsAsync<CoreFailure>(() => a.Session.Codes.EnterAsync("000000"));
        Assert.Null(a.Session.Group);
    });

    [Fact]
    public Task Wrong_number_ends_the_code() => Run(async () =>
    {
        var (a, b) = (await Start("a"), await Start("b"));
        await a.Session.Codes.ShareAsync(Make.Clip("secret"));
        await b.Session.Codes.EnterAsync(a.Session.Codes.Share!.Code);
        await Until(() => b.Meeting?.Stage == MeetingStage.ShowNumber && a.Meeting?.Stage == MeetingStage.EnterNumber, "number");
        await Assert.ThrowsAsync<CoreFailure>(() => a.Session.Meetings.EnterNumberAsync(b.Meeting!.Number == "000000" ? "000001" : "000000"));
        await Until(() => a.Meeting is null && b.Meeting is null && a.Session.Codes.Share is null, "end");
        Assert.True(a.IsIdle && b.IsIdle);
        Assert.Contains(a.Notices, n => n.Contains("not the same"));
        Assert.DoesNotContain("secret", b.History);
    });

    [Fact]
    public Task Known_device_decides_how_it_receives() => Run(async () =>
    {
        var (a, b) = await StartKnownPair();
        var peer = a.Known!.Peer;
        await a.Transfers.SendAsync([RandomFile("asked.bin", 1_000)], peer);
        var offer = await Offer(b);
        Assert.Equal((true, "asked.bin", false), (offer.NeedsApproval, offer.FileName, offer.IsBundle));
        Assert.True(b.IsIdle);
        b.Transfers.Accept(offer);
        await Until(() => b.History.Contains("asked.bin") && a.IsIdle && b.IsIdle, "file after the answer");

        await b.Session.Known.SetRuleAsync(b.Known!, DeviceRule.Allow);
        await b.Session.Known.SetTagAsync(b.Known!, "Family");
        await Until(() => b.Known is { Rule: DeviceRule.Allow, Tag: "Family" }, "rule");
        await a.Transfers.SendAsync([RandomFile("allowed.bin", 1_000)], peer);
        await Until(() => b.History.Contains("allowed.bin") && a.IsIdle && b.IsIdle, "file without a question");

        await b.Session.Known.SetRuleAsync(b.Known!, DeviceRule.Deny);
        // A does not know the rule. It only cannot send any more.
        await Until(() => a.Known is { IsOnline: false }, "code only");
        await a.Transfers.SendAsync([RandomFile("refused.bin", 1_000)], peer);
        await Until(() => a.Transfers.Jobs.SingleOrDefault()?.Problem is not null, "refusal");
        Assert.Empty(b.Transfers.Offers);
        await b.Session.Known.ForgetAsync(b.Known!);
        await Until(() => b.Known is null, "forgotten");
    });

    [Fact]
    public Task Copied_text_and_a_new_name_reach_the_group() => Run(async () =>
    {
        var (a, b) = await StartPair();
        await a.Session.RenameAsync("Office");
        await Until(() => b.Session.Peers.Single().Name == "Office", "new name");
        a.Session.ChangeSettings(s => s with { SharesCopies = true });
        a.Session.ShareCopy(Make.Clip("copied\r\ntext"));
        await Until(() => b.Session.History.Current.Entries.Count == 1, "text");
        var entry = b.Session.History.Current.Entries[0];
        Assert.Equal([Make.Text("copied\r\ntext")], entry.Parts);
        Assert.Equal("Office", entry.Origin);
        await Task.Delay(300);
        Assert.Empty(a.History);
    });

    [Fact]
    public Task Text_and_files_go_both_ways_after_joining_with_words() => Run(async () =>
    {
        var (a, b) = (await Start("a"), await Start("b"));
        await a.Session.CreateGroupAsync();
        await Type(b, a);
        // Only the device that added the other one can take it back.
        await Until(() => a.Session.Newcomers.Any(), "card");
        Assert.Equal(("b", null), (a.Session.Newcomers.Single().Name, a.Session.Newcomers.Single().AddedBy));
        Assert.Empty(b.Session.Newcomers);
        Assert.Contains("This device is now in a group with a.", b.Notices);
        foreach (var (from, to) in new[] { (a, b), (b, a) })
        {
            from.Session.ChangeSettings(s => s with { SharesCopies = true });
            from.Session.ShareCopy(Make.Clip("text of " + from.Name));
            await Until(() => to.History.Contains("text of " + from.Name), "text");
            await from.Transfers.SendAsync([RandomFile($"file of {from.Name}", 300_000)], from.Peer(to.Name));
            await Until(() => to.History.Contains($"file of {from.Name}") && from.IsIdle && to.IsIdle, "file");
        }
        Assert.Empty(a.Notices);
    });

    [Fact]
    public Task Request_can_be_declined_and_cancelled() => Run(async () =>
    {
        var (a, b) = (await Start("a"), await Start("b"));
        await a.Session.CreateGroupAsync();
        await Until(() => a.Session.Group?.PairingCode is not null, "words of the group");
        await b.Session.JoinGroupAsync(a.Session.Group!.PairingCode!);
        await Until(() => a.Session.Meetings.Requests.Count == 1 && b.Meeting is { Stage: MeetingStage.Waiting }, "request");
        await b.Session.Meetings.CancelAsync();
        await Until(() => a.Session.Meetings.Requests.IsEmpty && b.Meeting is null, "cancelled request");
        Assert.Empty(b.Notices);
        await b.Session.JoinGroupAsync(a.Session.Group.PairingCode!);
        await Until(() => a.Session.Meetings.Requests.Count == 1, "second request");
        await a.Session.Meetings.DeclineAsync(a.Session.Meetings.Requests[0]);
        await Until(() => b.Meeting is null, "refusal");
        Assert.Null(b.Session.Group);
        Assert.Contains(b.Notices, n => n.Contains("declined"));
    });

    [Fact]
    public Task Removed_device_loses_its_group() => Run(async () =>
    {
        var (a, b) = await StartPair();
        var old = a.Session.Group!.PairingCode;
        await a.Session.RemoveDeviceAsync(a.Peer("b"));
        await Until(() => a.Session.Peers.IsEmpty && b.Session.Group is null, "removal");
        Assert.Contains("a removed this device from the group.", b.Notices);
        // It can come back, but not with the old words.
        await Until(() => a.Session.Group?.PairingCode is { } words && words != old, "new words");
        await Scan(b, a);

        // Taking back an addition also removes the device.
        await Until(() => a.Session.Newcomers.Any(), "card");
        await a.Session.UndoJoinAsync(a.Session.Newcomers.Single());
        await Until(() => a.Session.Peers.IsEmpty && !a.Session.Newcomers.Any() && b.Session.Group is null, "undo");
        await a.Session.LeaveGroupAsync();
        await Until(() => a.Session.Group is null, "left group");
        await a.Session.CreateGroupAsync();
        await Until(() => a.Session.Group is not null, "new group");
        await a.Session.ForgetGroupAsync();
        await Until(() => a.Session.Group is null, "forgotten group");
    });

    [Fact]
    public Task Damaged_keys_lead_to_a_question() => Run(async () =>
    {
        var (a, b) = await StartPair();
        b.Session.History.Add(Make.Clip("stays"));
        await b.Session.DisconnectAsync();
        File.WriteAllText(b.StateFile, "damaged");
        await b.Session.ConnectAsync(_relay.Address);
        Assert.Equal((true, ConnectionState.Disconnected), (b.Session.IsDamaged, b.Session.State));
        await b.Session.StartAgainAsync();
        await Until(() => b.Session is { IsDamaged: false, State: ConnectionState.Online }, "new device");
        Assert.Null(b.Session.Group);
        Assert.Contains("stays", b.History);
        await Scan(b, a);
        // The old one is still in the list of A until the user removes it.
        Assert.Equal([false, true], a.Session.Peers.Select(p => p.IsOnline).Order());
    });

    /// The core of a phone, which can send verification codes. The Windows app cannot.
    private sealed class Phone : IDisposable
    {
        private readonly SendCopyCore _core = new();

        public Task Connect(string folder, string server, string platform = "android") =>
            Run(() => _core.Connect(JsonSerializer.Serialize(new { server, stateDirectory = folder, deviceName = "Phone", platform }), SendCopyCore.GenerateSeed()));

        public Task<JsonElement> Call(object request) => Run(() => _core.Call(JsonSerializer.Serialize(request)));

        /// The ID of the PC, as soon as this phone can send to it in their group. The list has the PC before the meeting is over.
        public async Task<string> FindPc()
        {
            for (var end = DateTime.UtcNow.AddSeconds(30); DateTime.UtcNow < end; await Task.Delay(50))
                if ((await Call(new { op = "meeting" })).ValueKind == JsonValueKind.Null
                    && (await Call(new { op = "devices" })).GetProperty("group") is { ValueKind: JsonValueKind.Object } group && !group.Flag("isStopped")
                    && group.List("members").FirstOrDefault() is var pc && pc.Flag("isConnected")) return pc.Text("deviceId")!;
            throw new TimeoutException("The phone cannot send to the PC.");
        }

        private static Task<JsonElement> Run(Func<string> call)
        {
            var done = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
            new Thread(() =>
            {
                try
                {
                    var answer = JsonSerializer.Deserialize<JsonElement>(call());
                    if (!answer.GetProperty("ok").GetBoolean()) throw new InvalidOperationException(answer.GetRawText());
                    done.SetResult(answer.GetProperty("value"));
                }
                catch (Exception error) { done.SetException(error); }
            }, 8 * 1024 * 1024) { IsBackground = true }.Start();
            return done.Task;
        }

        public void Dispose() => _core.Dispose();
    }

    [Theory]
    [InlineData("android")]
    [InlineData("ios")]
    public Task Verification_code_reaches_the_clipboard_only_when_the_switch_is_on(string platform) => Run(async () =>
    {
        var pc = await Start("a");
        var clipboard = new FakeClipboard();
        var model = new AppModel(pc.Session, clipboard, new(_folder["app.json"]));
        using var phone = new Phone();
        await phone.Connect(_folder["phone"], _relay.Address, platform);
        await model.Devices.CreateGroupAsync();
        await Until(() => model.Devices.CanAddDevice, "words of the group");
        Assert.True(await model.Devices.ShowCodeAsync());
        await phone.Call(new { op = "enter_code", code = model.Devices.CodeQr });
        await Until(() => model.Devices.Peers.SingleOrDefault() is { IsOnline: true, HasCodes: true } && !model.Devices.HasCode, "phone");
        var row = model.Devices.Peers[0];
        Assert.Equal(platform == "ios", row.UsesShortcuts);
        Assert.Equal(platform == "android", row.UsesAndroid);
        Assert.False(row.SendsCodes);

        var id = await phone.FindPc();
        Task<JsonElement> Send(string code) => phone.Call(new { op = "send_code", deviceId = id, code, source = "Bank", app = "Messages" });
        var refused = Send("111111");
        await Task.Delay(1_000);
        Assert.Null(clipboard.Content);
        await model.Devices.AllowCodesAsync(row, true);
        await Until(() => row.SendsCodes, "switch");
        Assert.Equal("received", (await Send("482913")).Text("state"));
        await Until(() => clipboard.Content is not null, "code");
        Assert.Equal(("482913", true, "482913 from Bank is on the clipboard. (Phone)"), (clipboard.Content!.Title, clipboard.IsPrivate, model.Activity.Status));
        Assert.Empty(pc.History);
        Assert.Equal("unconfirmed", (await refused).Text("state"));

        await model.Devices.AllowCodesAsync(row, false);
        await Until(() => !row.SendsCodes, "switch off");
        clipboard.Content = null;
        _ = Send("222222");
        await Task.Delay(1_000);
        Assert.Null(clipboard.Content);
    });

    [Fact]
    public Task Text_of_a_saved_device_waits_for_the_answer() => Run(async () =>
    {
        var pc = await Start("a");
        using var phone = new Phone();
        await phone.Connect(_folder["phone"], _relay.Address);
        await pc.Session.Codes.ShareAsync(Make.Clip("hello"));
        await phone.Call(new { op = "enter_code", code = pc.Session.Codes.Share!.Qr });
        await Until(() => pc.Session.Known.Contacts.Count == 1, "suggestion");
        await pc.Session.Known.SaveAsync(pc.Session.Known.Contacts[0]);
        var id = (await phone.Call(new { op = "devices" })).GetProperty("contacts")[0].GetProperty("deviceId").GetString();
        await phone.Call(new { op = "save_device", deviceId = id, rule = "allow" });
        await Until(() => pc.Known is { IsOnline: true }, "saved phone");
        Assert.Equal("waiting", (await phone.Call(new { op = "send_text", deviceId = id, text = "ask me" })).Text("state"));
        await Until(() => pc.Session.TextOffers.Count == 1, "text");
        Assert.DoesNotContain("ask me", pc.History);
        await pc.Session.AnswerTextAsync(pc.Session.TextOffers[0], accept: true);
        Assert.Contains("ask me", pc.History);
    });
}
