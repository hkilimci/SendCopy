using System.Collections.Immutable;
using SendCopy.Domain;
using Xunit;

public class TransferTests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 23, 9, 0, 0, TimeSpan.Zero);

    private static TransferJob Job(string id, TransferDirection direction, string peer) => new()
    {
        Id = id, Server = "s", Direction = direction, Path = Path.Combine("folder", "a.txt"), Name = "a.txt", PeerId = peer, PeerName = "Peer",
    };
    private static readonly TransferJob Send = Job("1", TransferDirection.Send, "x"), Receive = Job("2", TransferDirection.Receive, "x");

    private static TransferOutcome After(TransferJob job, string code, string? reason = null) => job.After(new(code, "why", reason), path => path == job.Path);
    private static TransferJob Held(TransferOutcome outcome) => Assert.IsType<TransferOutcome.Hold>(outcome).Job;
    private static string? Dropped(TransferOutcome outcome) => Assert.IsType<TransferOutcome.Drop>(outcome).Message;

    [Fact]
    public void One_file_per_receiver_but_other_devices_at_once()
    {
        TransferJob[] jobs = [Send, Job("3", TransferDirection.Send, "x"), Job("4", TransferDirection.Send, "y"), Receive, Job("5", TransferDirection.Receive, "x")];
        string[] Startable(string server, params string[] running) => [.. TransferQueue.Startable(jobs, running.ToHashSet(), server).Select(j => j.Id)];
        Assert.Equal(["1", "4", "2", "5"], Startable("s"));
        Assert.Equal(["4", "5"], Startable("s", "1", "2"));
        jobs[0] = Send.Stopped("why");
        Assert.Equal(["3", "4", "2", "5"], Startable("s"));
        Assert.Empty(Startable("other"));
    }

    [Theory]
    [InlineData("transport")]
    [InlineData("disconnected")]
    [InlineData("timeout")]
    [InlineData("retry_later", "rate_limited")]
    [InlineData("busy")]
    public void Connection_trouble_continues_without_the_user(string code, string? reason = null) =>
        Assert.IsType<TransferOutcome.Wait>(After(Send, code, reason));

    [Fact]
    public void Uncertain_delivery_keeps_the_ID() => Assert.Equal(Send.Id, Held(After(Send, "delivery_unknown")).Id);

    [Theory]
    [InlineData("declined")]
    [InlineData("peer_cancelled")]
    [InlineData("not_accepted")]
    [InlineData("expired")]
    [InlineData("unavailable")]
    public void Closed_transfer_needs_a_new_ID_to_send_again(string reason)
    {
        var next = Held(After(Send, "rejected", reason));
        Assert.NotEqual(Send.Id, next.Id);
        Assert.Equal(("why", Send.Path), (next.Problem, next.Path));
        Assert.Equal("a.txt: why", Dropped(After(Receive, "rejected", reason)));
    }

    [Fact]
    public void Used_code_cannot_send_again()
    {
        var shared = Send with { Route = TransferRoute.OneTime, OneTimeCode = "123456" };
        Assert.Equal("a.txt: why Create a new code to send it again.", Dropped(After(shared, "rejected", "declined")));
        Assert.Equal("a.txt: The code has ended. Create a new code to send it again.", Dropped(After(shared, "rejected", "claim_unavailable")));
        Assert.IsType<TransferOutcome.Wait>(After(shared, "disconnected"));
    }

    [Theory]
    [InlineData("integrity")]
    [InlineData("rejected", "conflict")]
    public void Changed_file_is_sent_under_a_new_ID(string code, string? reason = null)
    {
        var next = Held(After(Send, code, reason));
        Assert.NotEqual(Send.Id, next.Id);
        Assert.Equal(("a.txt has changed since the transfer started. Retry sends the new version.", Send.Path), (next.Problem, next.Path));
        var shared = Send with { Route = TransferRoute.OneTime, OneTimeCode = "123456" };
        Assert.Equal("a.txt has changed since the transfer started. Create a new code to send it again.", Dropped(After(shared, code, reason)));
        Assert.Equal(Receive.Id, Held(After(Receive, code, reason)).Id);
    }

    [Fact]
    public void Saved_content_is_never_reported_as_failed()
    {
        var saved = Receive with { IsSaved = true };
        foreach (var (code, reason) in new[] { ("rejected", "expired"), ("rejected", "destination_exists"), ("integrity", null as string) })
            Assert.Equal($"a.txt saved. {saved.PeerName} may not know that it arrived.", Dropped(After(saved, code, reason)));
        Assert.IsType<TransferOutcome.Wait>(After(saved, "timeout"));
        Assert.True(Held(After(saved, "delivery_unknown")).IsSaved);
    }

    [Fact]
    public void Cancelled_transfer_leaves_the_list() => Assert.Equal("a.txt: transfer cancelled.", Dropped(After(Send, "rejected", "cancelled")));

    /// Result and note in the list of recent transfers.
    private static (TransferResult, string?) Ended(TransferOutcome outcome)
    {
        var drop = Assert.IsType<TransferOutcome.Drop>(outcome);
        return (drop.Result, drop.Note);
    }

    [Fact]
    public void Finished_transfer_is_remembered_with_its_result()
    {
        var saved = Receive with { IsSaved = true };
        Assert.Equal((TransferResult.Done, "Peer may not know that it arrived."), Ended(After(saved, "rejected", "expired")));
        // The content is here, so it does not matter that the user cancelled.
        Assert.Equal((TransferResult.Done, "Peer may not know that it arrived."), Ended(After(saved, "rejected", "cancelled")));
        Assert.Equal((TransferResult.Cancelled, null), Ended(After(Send, "rejected", "cancelled")));
        Assert.Equal((TransferResult.Failed, "why"), Ended(After(Receive, "rejected", "peer_cancelled")));
        var shared = Send with { Route = TransferRoute.OneTime, OneTimeCode = "123456" };
        Assert.Equal((TransferResult.Failed, "why Create a new code to send it again."), Ended(After(shared, "rejected", "declined")));
        Assert.Equal((TransferResult.Failed, "The code has ended. Create a new code to send it again."), Ended(After(shared, "rejected", "claim_unavailable")));
        Assert.Equal((TransferResult.Failed, "It has changed since the transfer started. Create a new code to send it again."), Ended(After(shared, "integrity")));
    }

    [Fact]
    public void Discarded_transfer_is_remembered_with_its_problem()
    {
        Assert.Equal((TransferResult.Cancelled, null), Ended(Send.Discarded()));
        Assert.Equal((TransferResult.Failed, "why"), Ended(Send.Stopped("why").Discarded()));
        Assert.Equal((TransferResult.Done, "Peer may not know that it arrived."), Ended((Receive with { IsSaved = true }).Stopped("why").Discarded()));
        // The list has no Retry and shows the title itself.
        Assert.Equal((TransferResult.Failed, "No answer from Peer."), Ended(Held(After(Send, "delivery_unknown")).Discarded()));
        Assert.Equal((TransferResult.Failed, "It has changed since the transfer started."), Ended(Held(After(Send, "integrity")).Discarded()));
        Assert.Equal((TransferResult.Failed, "It already exists."), Ended(Receive.Stopped("a.txt already exists. Retry saves a second copy.").Discarded()));
        // Nobody has to be told what the user did.
        Assert.Null(Dropped(Send.Stopped("why").Discarded()));
    }

    [Fact]
    public void Recent_transfer_names_the_content_and_the_device()
    {
        var renamed = Receive with { Path = Path.Combine("folder", "a (2).txt") };
        Assert.Equal(new RecentTransfer("2", TransferDirection.Receive, "a.txt", "Peer", Now, TransferResult.Done), renamed.Ended(new(TransferResult.Done), Now));
        Assert.Equal("Clipboard", (Send with { Name = TransferJob.BundleName }).Ended(new(TransferResult.Done), Now).Title);
    }

    [Fact]
    public void Only_the_newest_transfers_are_remembered()
    {
        ImmutableList<RecentTransfer> list = [];
        for (var i = 0; i < 60; i++) list = Job($"{i}", TransferDirection.Send, "x").Ended(new(TransferResult.Done), Now.AddMinutes(i)).AddTo(list);
        Assert.Equal(Enumerable.Range(10, 50).Reverse().Select(i => $"{i}"), list.Select(t => t.Id));
        // The first end of a job could not be saved, so it ended again after a restart.
        list = Job("30", TransferDirection.Send, "x").Ended(new(TransferResult.Cancelled), Now).AddTo(list);
        Assert.Equal((50, "30", 1), (list.Count, list[0].Id, list.Count(t => t.Id == "30")));
    }

    [Fact]
    public void Taken_name_gets_a_number_and_keeps_the_ID()
    {
        var next = Held(After(Receive, "rejected", "destination_exists"));
        Assert.Equal((Receive.Id, Path.Combine("folder", "a (2).txt")), (next.Id, next.Path));
    }

    [Theory]
    [InlineData("io")]
    [InlineData("anything new")]
    public void Other_errors_wait_for_the_user(string code) => Assert.Equal((Send.Id, "why"), (Held(After(Send, code)).Id, Held(After(Send, code)).Problem));

    [Fact]
    public void Running_download_reserves_its_name()
    {
        Assert.True(TransferQueue.Reserves([Receive], Receive.Path.ToUpperInvariant()));
        Assert.False(TransferQueue.Reserves([Send], Send.Path));
    }

    [Fact]
    public void Claimed_code_becomes_a_transfer()
    {
        Assert.Equal("123456", OneTimeShare.NormalizeCode(" 123-456 7"));
        Assert.Equal("12", OneTimeShare.NormalizeCode("12a٣"));
        var job = new OneTimeShare("123456", Now, "Clipboard", "s", "p", TransferJob.BundleName).ClaimedBy("x", "Phone");
        Assert.Equal((TransferRoute.OneTime, "123456", "x", true), (job.Route, job.OneTimeCode, job.PeerId, job.IsBundle));
        Assert.True(Guid.TryParse(job.Id, out _));
    }
}

public class ReceiveConsentTests
{
    private static readonly DateTimeOffset Now = new(2026, 12, 23, 9, 0, 0, TimeSpan.Zero);
    private readonly ReceiveConsent _consent = new();

    private static IncomingOffer Offer(string id, string sender = "x", TransferRoute route = TransferRoute.Paired, string name = "a.txt") => new(id, name, 1, sender, "Peer", route, "{}");

    [Fact]
    public void Nothing_is_covered_without_an_answer()
    {
        Assert.False(_consent.Covers(Offer("1"), Now));
        Assert.False(_consent.Covers(Offer("1", route: TransferRoute.OneTime), Now));
    }

    [Fact]
    public void Code_covers_one_transfer_of_its_sender()
    {
        _consent.CodeEntered("x", Now);
        Assert.False(_consent.Covers(Offer("1", "y", TransferRoute.OneTime), Now));
        Assert.False(_consent.Covers(Offer("1"), Now));
        Assert.True(_consent.Covers(Offer("1", route: TransferRoute.OneTime), Now.AddMinutes(9)));
        Assert.False(_consent.Covers(Offer("2", route: TransferRoute.OneTime), Now.AddMinutes(9)));
        _consent.CodeEntered("x", Now);
        Assert.False(_consent.Covers(Offer("3", route: TransferRoute.OneTime), Now.AddMinutes(10)));
    }

    [Fact]
    public void Receive_all_lasts_until_a_pause()
    {
        _consent.ReceiveAll(Offer("1"));
        // A large file can take longer than the pause.
        Assert.True(_consent.Covers(Offer("2"), Now.AddHours(1)));
        _consent.Ended("1", Now.AddHours(1));
        _consent.Ended("2", Now.AddHours(2));
        Assert.False(_consent.Covers(Offer("3", "y"), Now.AddHours(2)));
        Assert.False(_consent.Covers(Offer("3", name: TransferJob.BundleName), Now.AddHours(2)));
        Assert.True(_consent.Covers(Offer("3"), Now.AddHours(2).AddSeconds(119)));
        _consent.Ended("3", Now.AddHours(3));
        Assert.False(_consent.Covers(Offer("4"), Now.AddHours(3).AddMinutes(2)));
    }

    [Fact]
    public void Single_accept_does_not_revive_an_old_permission()
    {
        _consent.ReceiveAll(Offer("1"));
        _consent.Ended("1", Now);
        var later = Now.AddHours(1);
        Assert.False(_consent.Covers(Offer("2"), later));
        // The user accepts only this file.
        _consent.Ended("2", later);
        Assert.False(_consent.Covers(Offer("3"), later));
    }

    [Fact]
    public void Withdraw_ends_every_permission()
    {
        _consent.CodeEntered("x", Now);
        _consent.ReceiveAll(Offer("1"));
        _consent.Withdraw();
        Assert.False(_consent.Covers(Offer("2"), Now));
        Assert.False(_consent.Covers(Offer("2", route: TransferRoute.OneTime), Now));
    }

    [Fact]
    public void Trusted_devices_need_no_answer()
    {
        var file = Offer("1") with { NeedsApproval = false };
        Assert.True(_consent.Covers(file, Now));
        Assert.True(_consent.Covers(file with { FileName = TransferJob.BundleName, Route = TransferRoute.Known }, Now));
        // It is no permission for anything else.
        Assert.False(_consent.Covers(Offer("2"), Now));
        Assert.False(_consent.Covers(file with { Route = TransferRoute.OneTime }, Now));
    }
}

public class ReceivedFileTests
{
    [Theory]
    [InlineData("report.pdf", "report.pdf")]
    [InlineData(".gitignore", ".gitignore")]
    [InlineData("../../a.txt", "a.txt")]
    [InlineData(@"..\..\Startup\a.bat", "a.bat")]
    [InlineData(@"C:\Windows\a.dll", "a.dll")]
    [InlineData("C:a.txt", "C_a.txt")]
    [InlineData("..", "Received file")]
    [InlineData("", "Received file")]
    [InlineData("folder/", "Received file")]
    [InlineData("a.txt:hidden.exe", "a.txt_hidden.exe")]
    [InlineData("a.exe::$DATA", "a.exe__$DATA")]
    [InlineData("a.exe. . ", "a.exe")]
    [InlineData("NUL", "_NUL")]
    [InlineData("con.txt", "_con.txt")]
    [InlineData("com1 .log", "_com1 .log")]
    [InlineData("LPT¹", "_LPT¹")]
    [InlineData("console.txt", "console.txt")]
    [InlineData("invoice\u202Efdp.exe", "invoicefdp.exe")]
    [InlineData("a\nb\0.txt", "ab.txt")]
    [InlineData("aile 👨‍👩‍👧.jpg", "aile 👨‍👩‍👧.jpg")]
    public void Name_from_another_device_is_safe(string name, string expected) => Assert.Equal(expected, ReceivedFile.SafeName(name));

    [Fact]
    public void Long_name_keeps_its_extension()
    {
        var name = ReceivedFile.SafeName(string.Concat(Enumerable.Repeat("😀", 200)) + ".jpeg");
        Assert.True(name.Length <= 240 && name.EndsWith("😀.jpeg"));
        Assert.Equal(240, ReceivedFile.SafeName(new string('a', 300)).Length);
        Assert.Equal(240, ReceivedFile.SafeName("a." + new string('b', 300)).Length);
    }

    [Fact]
    public void Existing_file_is_never_the_destination()
    {
        var taken = new HashSet<string> { Path.Combine("f", "a.tar.gz"), Path.Combine("f", "a.tar (2).gz"), Path.Combine("f", ".env") };
        Assert.Equal(Path.Combine("f", "a.tar (3).gz"), ReceivedFile.Destination("a.tar.gz", "f", taken.Contains));
        Assert.Equal(Path.Combine("f", ".env (2)"), ReceivedFile.Destination(".env", "f", taken.Contains));
    }
}
