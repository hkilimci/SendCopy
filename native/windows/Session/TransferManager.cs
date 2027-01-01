using System.Collections.Immutable;
using System.Text.Json;
using SendCopy.Domain;

namespace SendCopy.Session;

/// Sends and receives files and clipboard content. All transfers are in one saved list. They run in
/// parallel, and a transfer that stopped does not block the others.
public sealed class TransferManager
{
    private const string StoreName = "open-transfers", RecentName = "recent-transfers", ClosingName = "closing-transfers";
    /// The file with clipboard content, in a work folder of its own.
    private const string BundleName = "sendcopy-clipboard.scclip";
    private const int MaxClosing = 200;
    private static readonly TimeSpan RetryPause = TimeSpan.FromSeconds(5);

    /// `Destination` is that of a file whose parts are still on the disk.
    private sealed record ClosingTransfer(string Id, string Server, string? Destination = null);

    private readonly ICore _core;
    private readonly Vault _vault;
    private readonly HistoryLibrary _history;
    private readonly Func<string> _receiveFolder;
    private readonly TimeProvider _time;
    private readonly SessionEvents _events;
    private readonly Reading _offers;
    private string? _server;
    private DateTimeOffset _resumeAt = DateTimeOffset.MinValue;
    /// Transfers that the user has ended here, but the relay does not know it yet. The other device still waits for them.
    private ImmutableList<ClosingTransfer> _closing;
    /// The user gave these up before the core ran them.
    private readonly HashSet<string> _cancelled = [];

    internal TransferManager(ICore core, Vault vault, HistoryLibrary history, Func<string> receiveFolder, TimeProvider time, SessionEvents events)
    {
        (_core, _vault, _history, _receiveFolder, _time, _events) = (core, vault, history, receiveFolder, time, events);
        _offers = new(ReadOffersAsync);
        Jobs = [.. (vault.LoadJson<List<TransferJob>>(StoreName) ?? []).Select(j => j.Problem is null ? j.Stopped("Interrupted when SendCopy quit.") : j)];
        Recent = LoadOrEmpty<RecentTransfer>(RecentName);
        _closing = LoadOrEmpty<ClosingTransfer>(ClosingName);
        vault.RemoveUnusedWorkFolders(Jobs.Select(j => j.Path));
        var files = Jobs.Where(j => j is { Direction: TransferDirection.Receive, IsBundle: false, IsSaved: false }).ToList();
        if (files.Count > 0) events.Watch(Task.Run(() => files.ForEach(j => LocalFiles.MarkIfComplete(j.Path, j.Size))));
    }

    public ImmutableList<TransferJob> Jobs { get; private set; }
    /// Transfers that are over, newest first.
    public ImmutableList<RecentTransfer> Recent { get; private set; }
    public ImmutableHashSet<string> Running { get; private set; } = [];
    /// Finished share of each running transfer, from 0 to 1.
    public IReadOnlyDictionary<string, RunProgress> Progress { get; private set; } = new Dictionary<string, RunProgress>();
    /// Offers that wait for an answer, exactly as the core lists them.
    public ImmutableList<IncomingOffer> Offers { get; private set; } = [];
    /// The user must answer this new offer.
    public event Action<IncomingOffer>? OfferArrived;

    internal ReceiveConsent Consent { get; } = new();

    /// The relay that the core talks to or connects to, also while the connection is lost. Null when there is none.
    internal string? CoreRelay { get; set; }

    /// The content of a one-time code waits here, but the core has not begun to send it.
    public bool IsStartingByCode => Jobs.Any(j => j is { Direction: TransferDirection.Send, Route: TransferRoute.OneTime, Problem: null } && j.Server == CoreRelay && !Progress.ContainsKey(j.Id));

    /// Sends the files of an entry, or its content as one clipboard bundle.
    public async Task SendAsync(ClipEntry entry, Peer peer)
    {
        if (entry.Files.Count > 0)
        {
            await SendAsync(entry.Files, peer);
            return;
        }
        var server = RequireServer();
        var path = await PackAsync(entry);
        try { Enqueue([NewSend(path, peer, server) with { IsBundle = true }]); }
        catch
        {
            _vault.RemoveWorkFolder(path);
            throw;
        }
    }

    public async Task SendAsync(IReadOnlyList<string> files, Peer peer)
    {
        var server = RequireServer();
        foreach (var file in files) await LocalFiles.CheckSendableAsync(file);
        Enqueue(files.Select(file => NewSend(file, peer, server)));
    }

    /// A queued transfer must keep the exact file that was approved, even on retry or after a restart.
    public async Task<string> SendAgentFileAsync(FileStream source, Func<Peer> checkTarget, CancellationToken cancellation)
    {
        var server = RequireServer();
        var id = TransferJob.NewId();
        var path = Path.Combine(_vault.CreateWorkFolder(id), "content");
        try
        {
            await using (var copy = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, true))
                await source.CopyToAsync(copy, cancellation);
            await LocalFiles.CheckSendableAsync(path);
            cancellation.ThrowIfCancellationRequested();
            if (server != RequireServer()) throw new SessionException("The relay changed. Try again.");
            var peer = checkTarget();
            Enqueue([NewSend(path, peer, server) with { AgentId = id, Name = Path.GetFileName(source.Name) }]);
            return id;
        }
        catch
        {
            _vault.RemoveWorkFolder(path);
            throw;
        }
    }

    /// `all` also accepts further files of this sender while they keep arriving.
    public void Accept(IncomingOffer offer, bool all = false)
    {
        var server = RequireServer();
        var path = offer.IsBundle
            ? Path.Combine(_vault.CreateWorkFolder(offer.TransferId), "received.scclip")
            : ReceivedFile.Destination(offer.FileName, _receiveFolder(), IsTaken);
        Enqueue([TransferJob.Receive(offer, server, path)]);
        if (all) Consent.ReceiveAll(offer);
        Offers = Offers.RemoveAll(o => o.TransferId == offer.TransferId);
        _events.Change();
    }

    public async Task RejectAsync(IncomingOffer offer)
    {
        Offers = Offers.RemoveAll(o => o.TransferId == offer.TransferId);
        _events.Change();
        try { await _core.CallAsync(new { op = "reject_transfer", transferId = offer.TransferId }); }
        catch
        {
            _events.Watch(RefreshOffersAsync());
            throw;
        }
    }

    /// Stops a running transfer. A waiting one is discarded.
    public void Cancel(string id)
    {
        if (!Running.Contains(id)) Discard([id]);
        // `Tick` asks again until the core runs it.
        else if (!_core.Cancel(id)) _cancelled.Add(id);
    }

    /// Continues stopped transfers. Without IDs it continues all of them.
    public void Retry(IReadOnlyCollection<string>? ids = null)
    {
        SaveJobs([.. Jobs.Select(j => ids?.Contains(j.Id) ?? true ? j with { Problem = null } : j)]);
        _resumeAt = DateTimeOffset.MinValue;
        _events.Change();
        Pump();
    }

    /// Ends transfers for both devices and deletes what they left behind. Running ones are not touched.
    public void Discard(IReadOnlyCollection<string> ids)
    {
        var gone = Jobs.Where(j => ids.Contains(j.Id) && !Running.Contains(j.Id)).ToLookup(IsOnlyCopy);
        foreach (var job in gone[true]) _events.Watch(KeepAndEndAsync(job));
        End([.. gone[false]]);
    }

    private async Task KeepAndEndAsync(TransferJob job)
    {
        Running = Running.Add(job.Id);
        _events.Change();
        try { job = await KeepAsync(job); }
        // The user wants to get rid of it in any case.
        catch (Exception) { }
        Running = Running.Remove(job.Id);
        End([job]);
    }

    private void End(IReadOnlyList<TransferJob> gone)
    {
        SaveJobs(Jobs.RemoveRange(gone));
        Remember(gone.Select(j => j.Ended(j.Discarded(), _time.GetUtcNow())));
        foreach (var job in gone)
        {
            Forget(job);
            // A saved transfer is complete, so there is nothing to end.
            if (!job.IsSaved) Close(job);
        }
        _events.Change();
    }

    public void ClearRecent()
    {
        _vault.SaveJson(RecentName, Array.Empty<RecentTransfer>());
        Recent = [];
        _events.Change();
    }

    internal void Online(string server)
    {
        _server = server;
        _resumeAt = DateTimeOffset.MinValue;
        _events.Watch(RefreshOffersAsync());
        foreach (var closing in _closing.Where(c => c.Server == server)) _events.Watch(TellRelayAsync(closing));
        Pump();
    }

    /// Running transfers continue on their own after a short outage.
    internal void Offline()
    {
        _server = null;
        Offers = [];
    }

    internal void Tick()
    {
        _cancelled.RemoveWhere(_core.Cancel);
        if (Running.Count > 0)
        {
            var progress = _core.Progress();
            if (progress.Count != Progress.Count || progress.Any(p => !Progress.TryGetValue(p.Key, out var old) || old != p.Value))
            {
                Progress = progress;
                _events.Change();
            }
        }
        Pump();
    }

    /// Reads the offer list again. The list of the core is the truth, and events are only hints.
    internal Task RefreshOffersAsync() => _offers.RunAsync();

    /// Saves the jobs before anything reaches the relay, then starts what can start.
    internal void Enqueue(IEnumerable<TransferJob> jobs)
    {
        SaveJobs(Jobs.AddRange(jobs));
        _events.Change();
        Pump();
    }

    /// Packs clipboard formats into one file in a work folder of its own.
    internal async Task<string> PackAsync(ClipEntry entry)
    {
        var folder = _vault.CreateWorkFolder(TransferJob.NewId());
        var bundle = Path.Combine(folder, BundleName);
        try
        {
            var parts = entry.Parts.Select(p => new { format = FormatName.Of(p.Format), path = Path.Combine(folder, FormatName.Of(p.Format)) }).ToList();
            foreach (var (part, file) in entry.Parts.Zip(parts)) await File.WriteAllBytesAsync(file.path, part.Format == ClipFormat.Text ? LineEnds.ToPortable(part.Data) : part.Data);
            await _core.CallAsync(new { op = "pack_clipboard_bundle", parts, destination = bundle }, CoreLane.Own);
            foreach (var file in parts) File.Delete(file.path);
            return bundle;
        }
        catch
        {
            _vault.RemoveWorkFolder(bundle);
            throw;
        }
    }

    internal void RemoveWorkFolder(string path) => _vault.RemoveWorkFolder(path);

    internal string RequireServer() => _server ?? throw new SessionException("SendCopy is not connected.");

    private async Task ReadOffersAsync()
    {
        if (_server is not { } server) return;
        var list = await _core.CallAsync(new { op = "pending_offers" });
        if (_server == server) Show([.. list.EnumerateArray().Select(ParseOffer)]);
    }

    private void Show(ImmutableList<IncomingOffer> offers)
    {
        var known = Offers.Select(o => o.TransferId).ToHashSet();
        // One that the user has discarded stays on the list until its relay has closed it.
        Offers = offers.RemoveAll(o => Jobs.Any(j => j.Id == o.TransferId) || _closing.Any(c => c.Id == o.TransferId));
        foreach (var offer in Offers.Where(o => !known.Contains(o.TransferId)))
        {
            if (!Consent.Covers(offer, _time.GetUtcNow())) OfferArrived?.Invoke(offer);
            else
            {
                try { Accept(offer); }
                catch (Exception error)
                {
                    // Otherwise the permission would wait for this file and never end.
                    Consent.Ended(offer.TransferId, _time.GetUtcNow());
                    _events.Notify(error.Message);
                }
            }
        }
        _events.Change();
    }

    private void Pump()
    {
        if (_server is null || _time.GetUtcNow() < _resumeAt) return;
        foreach (var job in TransferQueue.Startable(Jobs, Running, _server)) _events.Watch(RunAsync(job));
    }

    private async Task RunAsync(TransferJob job)
    {
        Running = Running.Add(job.Id);
        _events.Change();
        TransferOutcome outcome;
        try
        {
            outcome = job.Direction == TransferDirection.Send ? await PerformSendAsync(job) : await PerformReceiveAsync(job);
        }
        // PerformReceiveAsync may have marked the job as saved meanwhile.
        catch (CoreFailure failure) { outcome = Latest(job).After(failure.Error, IsTaken); }
        catch (Exception error) { outcome = new TransferOutcome.Hold(Latest(job).Stopped(error.Message)); }
        Running = Running.Remove(job.Id);
        try
        {
            // Something else stopped it before the core heard of the user.
            if (_cancelled.Remove(job.Id) && outcome is TransferOutcome.Wait or TransferOutcome.Hold) Discard([job.Id]);
            else Settle(Latest(job), outcome);
        }
        catch (Exception error) { _events.Notify($"The transfer list could not be saved: {error.Message}"); }
        _events.Change();
        Pump();
    }

    private void Settle(TransferJob job, TransferOutcome outcome)
    {
        switch (outcome)
        {
            case TransferOutcome.Wait:
                _resumeAt = _time.GetUtcNow() + RetryPause;
                return;
            case TransferOutcome.Hold(var stopped):
                Consent.Ended(job.Id, _time.GetUtcNow());
                Jobs = Jobs.Replace(job, stopped);
                _events.Notify($"{stopped.Title}: {stopped.Problem}");
                break;
            case TransferOutcome.Drop drop:
                Jobs = Jobs.Remove(job);
                Forget(job);
                Remember([job.Ended(drop, _time.GetUtcNow())]);
                if (drop.Message is not null) _events.Notify(drop.Message);
                break;
        }
        SaveJobs();
    }

    private async Task<TransferOutcome> PerformSendAsync(TransferJob job)
    {
        await _core.CallAsync(new
        {
            op = "send_file", transferId = job.Id, deviceId = job.PeerId, path = job.Path, name = job.Name, content = job.IsBundle ? "clipboard" : "file",
            inGroup = job.AgentId is not null,
        }, CoreLane.Own);
        return new TransferOutcome.Drop(TransferResult.Done);
    }

    private async Task<TransferOutcome> PerformReceiveAsync(TransferJob job)
    {
        // The parts that already arrived are in this folder, so the transfer cannot move to another one.
        if (!job.IsSaved && !job.IsBundle && Path.GetDirectoryName(job.Path) is { } folder && !await Task.Run(() => Directory.Exists(folder)))
            throw new SessionException($"The folder {folder} is not available. Connect its drive or create it again, then retry.");
        if (_cancelled.Contains(job.Id) && !job.IsSaved && !IsOnlyCopy(job))
        {
            Close(job);
            throw new CoreFailure(new("rejected", "Transfer cancelled.", "cancelled"));
        }
        // A slow drive answers late. Another relay does not know the transfer, and the core would delete what has arrived.
        if (CoreRelay != job.Server) throw new CoreFailure(new("disconnected", "SendCopy is not connected."));
        JsonElement receipt = default;
        CoreFailure? problem = null;
        try { receipt = await _core.CallAsync(new { op = "receive_file", transferId = job.Id, destination = job.Path }, CoreLane.Own); }
        // What is only here comes into the history in any case.
        catch (CoreFailure failure) when (IsOnlyCopy(job)) { problem = failure; }
        if (!job.IsSaved) job = await KeepAsync(job);
        if (problem is not null) throw problem;
        if (receipt.Text("confirmation") == "saved_closed") return job.Unconfirmed(job.IsBundle ? job.Title : Path.GetFileName(job.Path));
        if (receipt.Text("confirmation") != "confirmed") throw new CoreFailure(new("delivery_unknown", "The sender has not been told yet."));
        return new TransferOutcome.Drop(TransferResult.Done);
    }

    /// The core gives a bundle its name when it is complete. Until its content is in the saved history, this file is the only copy.
    private static bool IsOnlyCopy(TransferJob job) =>
        job is { Direction: TransferDirection.Receive, IsBundle: true, IsSaved: false } && new FileInfo(job.Path) is { Exists: true, Length: > 0 };

    /// Puts what has arrived into the history. A bundle stays until its content is saved there.
    private async Task<TransferJob> KeepAsync(TransferJob job)
    {
        var entry = job.IsBundle ? await UnpackAsync(job) : ReceivedEntry(job);
        await _history.KeepAsync(entry);
        if (job.IsBundle) _events.Receive(entry);
        var saved = job with { IsSaved = true };
        Jobs = Jobs.Replace(job, saved);
        SaveJobs();
        return saved;
    }

    private ClipEntry ReceivedEntry(TransferJob job)
    {
        LocalFiles.MarkAsDownloaded(job.Path);
        return ClipEntry.FileList([job.Path], job.PeerName, _time.GetUtcNow());
    }

    private async Task<ClipEntry> UnpackAsync(TransferJob job)
    {
        var folder = Directory.CreateDirectory(Path.Combine(Path.GetDirectoryName(job.Path)!, Guid.NewGuid().ToString())).FullName;
        try
        {
            var unpacked = await _core.CallAsync(new { op = "unpack_clipboard_bundle", path = job.Path, directory = folder }, CoreLane.Own);
            var parts = new List<ClipPart>();
            foreach (var part in unpacked.EnumerateArray())
            {
                var (format, data) = (FormatName.Parse(part.GetProperty("format").GetString()!), await File.ReadAllBytesAsync(part.GetProperty("path").GetString()!));
                parts.Add(new(format, format == ClipFormat.Text ? LineEnds.ToWindows(data) : data));
            }
            return ClipEntry.Content(parts, job.PeerName, _time.GetUtcNow());
        }
        finally { Vault.TryDelete(folder); }
    }

    /// Ends a transfer for both devices.
    private void Close(TransferJob job)
    {
        var closing = new ClosingTransfer(job.Id, job.Server, job is { Direction: TransferDirection.Receive, IsBundle: false } ? job.Path : null);
        SaveClosing([.. _closing.Where(c => c.Id != job.Id).TakeLast(MaxClosing - 1), closing]);
        _events.Watch(TellRelayAsync(closing));
    }

    private async Task TellRelayAsync(ClosingTransfer closing)
    {
        // Another relay does not know it. Then only the partial file goes, and the rest waits for its own relay.
        var isLocal = CoreRelay is not null && CoreRelay != closing.Server;
        try { await _core.CallAsync(new { op = "discard_transfer", transferId = closing.Id, destination = closing.Destination, localOnly = isLocal }); }
        // The next connection tries again, also when only the partial file could not be deleted.
        catch (CoreFailure failure) when (failure.Error is { IsTemporary: true } or { Code: "io" }) { return; }
        // Every other answer means that there is nothing left to end.
        catch (CoreFailure) { }
        if (!isLocal) SaveClosing(_closing.Remove(closing));
    }

    private void SaveClosing(ImmutableList<ClosingTransfer> closing)
    {
        _closing = closing;
        try { _vault.SaveJson(ClosingName, closing); }
        // The relay also ends the transfers itself after some days.
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }

    private void Forget(TransferJob job)
    {
        Consent.Ended(job.Id, _time.GetUtcNow());
        _vault.RemoveWorkFolder(job.Path);
    }

    private TransferJob Latest(TransferJob job) => Jobs.Find(j => j.Id == job.Id) ?? job;

    private bool IsTaken(string path) => Path.Exists(path) || TransferQueue.Reserves(Jobs, path);

    private void SaveJobs() => _vault.SaveJson(StoreName, Jobs);

    /// Nothing changes when the list cannot be saved.
    private void SaveJobs(ImmutableList<TransferJob> next)
    {
        _vault.SaveJson(StoreName, next);
        Jobs = next;
    }

    private ImmutableList<T> LoadOrEmpty<T>(string name)
    {
        try { return _vault.LoadJson<ImmutableList<T>>(name) ?? []; }
        // Nothing depends on such a list, so the app starts without it.
        catch (Exception) { return []; }
    }

    /// The transfers themselves are over, so a list that cannot be saved is only worth a message.
    private void Remember(IEnumerable<RecentTransfer> ended)
    {
        foreach (var transfer in ended) Recent = transfer.AddTo(Recent);
        try { _vault.SaveJson(RecentName, Recent); }
        catch (Exception error) { _events.Notify($"The list of recent transfers could not be saved: {error.Message}"); }
    }

    private static TransferJob NewSend(string path, Peer peer, string server) => new()
    {
        Id = TransferJob.NewId(), Server = server, Direction = TransferDirection.Send, Path = path, Name = Path.GetFileName(path),
        PeerId = peer.Id, PeerName = peer.Name, Route = peer.Route,
    };

    private static IncomingOffer ParseOffer(JsonElement offer) => new(
        offer.GetProperty("transferId").GetString()!, offer.GetProperty("fileName").GetString()!, offer.GetProperty("fileSize").GetInt64(),
        offer.GetProperty("senderDeviceId").GetString()!, offer.Text("senderDeviceName") ?? "Device", offer.Text("content") == "clipboard",
        !offer.TryGetProperty("needsApproval", out var needs) || needs.ValueKind != JsonValueKind.False);
}
