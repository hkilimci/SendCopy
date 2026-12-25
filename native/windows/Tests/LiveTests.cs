using System.Diagnostics;
using System.Net.Sockets;
using System.Security.Cryptography;
using SendCopy.Domain;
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
        public string Received => Directory.CreateDirectory(folder[name + "-received"]).FullName;
        public TransferManager Transfers => Session.Transfers;
        public Peer Peer(string other) => Session.Peers.Single(p => p.Name == other);
        public KnownDevice? Known => Session.Known.Devices.SingleOrDefault();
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
        await Enter(b, a);
        await Until(() => a.Session.Peers.Any(p => p.IsOnline) && b.Session.Peers.Any(p => p.IsOnline), "devices see each other");
        return (a, b);
    }

    /// The first device asks to join, and the member accepts it.
    private static async Task Enter(Device device, Device member)
    {
        var group = member.Session.PairingCode!;
        Assert.False(await device.Session.JoinGroupAsync(group));
        await Until(() => member.Session.JoinRequests.Count == 1, "join request");
        await member.Session.AnswerJoinAsync(member.Session.JoinRequests[0], accept: true);
        await Until(() => device.Session.PairingCode == group && device.Session.Joining is null, "membership");
    }

    /// They know each other from a code, so a file needs the answer of the receiver.
    private async Task<(Device A, Device B)> StartKnownPair()
    {
        var (a, b) = (await Start("a"), await Start("b"));
        await a.Session.Codes.ShareAsync(Make.Clip("hello"));
        await b.Session.Codes.ClaimAsync(a.Session.Codes.Share!.Code);
        await Until(() => new[] { a, b }.All(d => d.IsIdle && d.Session.Known.Contacts.Count == 1), "suggestion");
        await b.Session.Known.SaveAsync(b.Session.Known.Contacts[0]);
        await Until(() => new[] { a, b }.All(d => d.Known is { IsReachable: true, IsOnline: true }), "both know each other");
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
        Assert.Equal(a.Session.PairingCode, b.Session.PairingCode);
        b.Transfers.Retry();
        await Until(() => a.Transfers.Jobs.IsEmpty && b.Transfers.Jobs.IsEmpty, "whole file");
        Assert.Equal(File.ReadAllBytes(file), File.ReadAllBytes(Path.Combine(b.Received, "big.bin")));
        Assert.Single(Directory.GetFiles(b.Received));
    });

    [Fact]
    public Task Code_works_without_a_group() => Run(async () =>
    {
        var (a, b) = (await Start("a"), await Start("b"));
        await a.Session.Codes.ShareAsync(Make.Clip("by code"));
        await b.Session.Codes.ClaimAsync(a.Session.Codes.Share!.Code);
        await Until(() => b.History.Contains("by code") && a.Transfers.Jobs.IsEmpty && b.Transfers.Jobs.IsEmpty, "clipboard by code");
        Assert.Null(a.Session.Codes.Share);

        await b.Session.Codes.ShareAsync(ClipEntry.FileList([RandomFile("file.bin", 300_000)], "b", DateTimeOffset.UtcNow));
        await a.Session.Codes.ClaimAsync(b.Session.Codes.Share!.Code);
        await Until(() => a.History.Contains("file.bin") && b.Transfers.Jobs.IsEmpty, "file by code");
        await Assert.ThrowsAsync<CoreFailure>(() => a.Session.Codes.ClaimAsync("000000"));
    });

    [Fact]
    public Task Known_device_decides_how_it_receives() => Run(async () =>
    {
        var (a, b) = await StartKnownPair();
        var peer = a.Known!.Peer;
        await b.Session.Known.SetRuleAsync(b.Known!, DeviceRule.Allow);
        await b.Session.Known.SetTagAsync(b.Known!, "Family");
        await Until(() => a.Known?.RemoteRule == DeviceRule.Allow && b.Known?.Tag == "Family", "rule");
        await a.Transfers.SendAsync([RandomFile("allowed.bin", 1_000)], peer);
        await Until(() => b.History.Contains("allowed.bin") && a.IsIdle && b.IsIdle, "file without a question");

        await b.Session.Known.SetRuleAsync(b.Known!, DeviceRule.OneTimeCode);
        await Until(() => a.Known is { IsReachable: false }, "code only");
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
    public Task Request_can_be_declined_and_cancelled() => Run(async () =>
    {
        var (a, b) = (await Start("a"), await Start("b"));
        await a.Session.CreateGroupAsync();
        await b.Session.JoinGroupAsync(a.Session.PairingCode!);
        await Until(() => a.Session.JoinRequests.Count == 1, "request");
        Assert.Equal(("b", "windows"), (a.Session.JoinRequests[0].Name, a.Session.JoinRequests[0].Platform));
        await b.Session.CancelJoinAsync();
        await Until(() => a.Session.JoinRequests.IsEmpty, "cancelled request");
        await b.Session.JoinGroupAsync(a.Session.PairingCode!);
        await Until(() => a.Session.JoinRequests.Count == 1, "second request");
        await a.Session.AnswerJoinAsync(a.Session.JoinRequests[0], accept: false);
        await Until(() => b.Session.Joining is null, "refusal");
        Assert.Null(b.Session.PairingCode);
        Assert.Contains(b.Notices, n => n.Contains("did not accept"));
    });

    [Fact]
    public Task Removed_device_loses_its_group() => Run(async () =>
    {
        var (a, b) = await StartPair();
        var old = a.Session.PairingCode;
        await a.Session.RemoveDeviceAsync(a.Peer("b"));
        Assert.Empty(a.Session.Peers);
        await Until(() => b.Session.PairingCode is null, "removal");
        Assert.Contains(b.Notices, n => n.Contains("no longer in the group"));
        // It can come back with the same code, and a member decides again.
        await Enter(b, a);
        Assert.Equal(old, b.Session.PairingCode);
        await a.Session.LeaveGroupAsync();
        Assert.Null(a.Session.PairingCode);
        await a.Session.CreateGroupAsync();
        Assert.NotEqual(old, a.Session.PairingCode);
    });
}
