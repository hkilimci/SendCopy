using System.Collections.Immutable;
using System.Text.Json;
using SendCopy.Domain;

namespace SendCopy.Session;

/// Sends and receives files and clipboard content. All transfers are in one saved list. They run in
/// parallel, and a transfer that stopped does not block the others.
public sealed class TransferManager
{
    private const string StoreName = "transfers", RecentName = "recent-transfers";
    private static readonly TimeSpan RetryPause = TimeSpan.FromSeconds(5);

    private readonly ICore _core;
    private readonly Vault _vault;
    private readonly HistoryLibrary _history;
    private readonly Func<string> _receiveFolder;
    private readonly TimeProvider _time;
    private readonly SessionEvents _events;
    private string? _server;
    private DateTimeOffset _resumeAt = DateTimeOffset.MinValue;
    private bool _refreshing, _refreshAgain;

    internal TransferManager(ICore core, Vault vault, HistoryLibrary history, Func<string> receiveFolder, TimeProvider time, SessionEvents events)
    {
        (_core, _vault, _history, _receiveFolder, _time, _events) = (core, vault, history, receiveFolder, time, events);
        Jobs = [.. (vault.LoadJson<List<TransferJob>>(StoreName) ?? []).Select(j => j.Problem is null ? j.Stopped("Interrupted when SendCopy quit.") : j)];
        Recent = LoadRecent(vault);
        vault.RemoveUnusedWorkFolders(Jobs.Select(j => j.Path));
        var files = Jobs.Where(j => j is { Direction: TransferDirection.Receive, IsBundle: false, IsSaved: false, Offer: not null }).ToList();
        if (files.Count > 0) events.Watch(Task.Run(() => files.ForEach(j => LocalFiles.MarkIfComplete(j.Path, OfferOf(j).GetProperty("fileSize").GetInt64()))));
    }

    public ImmutableList<TransferJob> Jobs { get; private set; }
    /// Transfers that are over, newest first.
    public ImmutableList<RecentTransfer> Recent { get; private set; }
    public ImmutableHashSet<string> Running { get; private set; } = [];
    /// Finished share of each running transfer, from 0 to 1.
    public IReadOnlyDictionary<string, RunProgress> Progress { get; private set; } = new Dictionary<string, RunProgress>();
    /// Offers that wait for an answer, exactly as the relay lists them.
    public ImmutableList<IncomingOffer> Offers { get; private set; } = [];
    /// The user must answer this new offer.
    public event Action<IncomingOffer>? OfferArrived;

    internal ReceiveConsent Consent { get; } = new();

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
        try { Enqueue([NewSend(path, peer, server)]); }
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
        try { await _core.CallAsync(new { op = "reject_resumable", transferId = offer.TransferId }); }
        catch
        {
            _events.Watch(RefreshOffersAsync());
            throw;
        }
    }

    /// Stops a running transfer. A waiting one is discarded.
    public void Cancel(string id)
    {
        if (Running.Contains(id)) _core.Cancel(id);
        else Discard([id]);
    }

    /// Continues stopped transfers. Without IDs it continues all of them.
    public void Retry(IReadOnlyCollection<string>? ids = null)
    {
        Jobs = [.. Jobs.Select(j => ids?.Contains(j.Id) ?? true ? j with { Problem = null } : j)];
        SaveJobs();
        _resumeAt = DateTimeOffset.MinValue;
        _events.Change();
        Pump();
    }

    /// Ends transfers for both devices and deletes what they left behind. Running ones are not touched.
    public void Discard(IReadOnlyCollection<string> ids)
    {
        var gone = Jobs.Where(j => ids.Contains(j.Id) && !Running.Contains(j.Id)).ToList();
        Jobs = Jobs.RemoveRange(gone);
        SaveJobs();
        Remember(gone.Select(j => j.Ended(j.Discarded(), _time.GetUtcNow())));
        foreach (var job in gone)
        {
            Forget(job);
            // A saved transfer is complete, so there is nothing to end.
            if (!job.IsSaved) _events.Watch(TellRelayAsync(job));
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

    /// Reads the offer list again. The relay's list is the truth, and events are only hints.
    internal async Task RefreshOffersAsync()
    {
        _refreshAgain = true;
        if (_refreshing) return;
        _refreshing = true;
        try
        {
            while (_refreshAgain && _server is { } server)
            {
                _refreshAgain = false;
                var list = await _core.CallAsync(new { op = "pending_offers" });
                if (_server == server) Show([.. list.EnumerateArray().Select(ParseOffer)]);
            }
        }
        // The next connection or event reads the list again.
        catch (CoreFailure) { }
        finally { _refreshing = false; }
    }

    /// Saves the jobs before anything reaches the relay, then starts what can start.
    internal void Enqueue(IEnumerable<TransferJob> jobs)
    {
        var before = Jobs;
        Jobs = Jobs.AddRange(jobs);
        try { SaveJobs(); }
        catch
        {
            Jobs = before;
            throw;
        }
        _events.Change();
        Pump();
    }

    /// Packs clipboard formats into one file in a work folder of its own.
    internal async Task<string> PackAsync(ClipEntry entry)
    {
        var folder = _vault.CreateWorkFolder(TransferJob.NewId());
        var bundle = Path.Combine(folder, TransferJob.BundleName);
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

    private void Show(ImmutableList<IncomingOffer> offers)
    {
        var known = Offers.Select(o => o.TransferId).ToHashSet();
        Offers = offers.RemoveAll(o => Jobs.Any(j => j.Id == o.TransferId));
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
        try { Settle(Latest(job), outcome); }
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
            op = "send_resumable_file", transferId = job.Id, targetDeviceId = job.PeerId, name = job.Name, path = job.Path,
            route = RouteName(job.Route), oneTimeCode = job.OneTimeCode,
        }, CoreLane.Own);
        return new TransferOutcome.Drop(TransferResult.Done);
    }

    private async Task<TransferOutcome> PerformReceiveAsync(TransferJob job)
    {
        var offer = OfferOf(job);
        // The parts that already arrived are in this folder, so the transfer cannot move to another one.
        if (!job.IsSaved && !job.IsBundle && Path.GetDirectoryName(job.Path) is { } folder && !await Task.Run(() => Directory.Exists(folder)))
            throw new SessionException($"The folder {folder} is not available. Connect its drive or create it again, then retry.");
        var receipt = await _core.CallAsync(new { op = "receive_resumable_file", offer, destination = job.Path }, CoreLane.Own);
        if (!job.IsSaved)
        {
            // The downloaded bundle stays until its content is in the saved history.
            var entry = job.IsBundle ? await UnpackAsync(job) : ReceivedEntry(job);
            await _history.KeepAsync(entry);
            if (job.IsBundle) _events.Receive(entry);
            Jobs = Jobs.Replace(job, job with { IsSaved = true });
            SaveJobs();
        }
        if (receipt.Text("confirmation") == "saved_closed") return job.Unconfirmed(job.IsBundle ? job.Title : Path.GetFileName(job.Path));
        if (receipt.Text("confirmation") != "confirmed") throw new CoreFailure(new("delivery_unknown", "The sender has not been told yet."));
        return new TransferOutcome.Drop(TransferResult.Done);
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

    private async Task TellRelayAsync(TransferJob job)
    {
        // With a destination the core also deletes the partial file, even when it is offline.
        var destination = job is { Direction: TransferDirection.Receive, IsBundle: false } ? job.Path : null;
        try { await _core.CallAsync(new { op = "discard_resumable", transferId = job.Id, destination }); }
        // The relay ends the transfer after its time limit.
        catch (CoreFailure) { }
    }

    private void Forget(TransferJob job)
    {
        Consent.Ended(job.Id, _time.GetUtcNow());
        _vault.RemoveWorkFolder(job.Path);
    }

    private static JsonElement OfferOf(TransferJob job) => JsonSerializer.Deserialize<JsonElement>(job.Offer ?? throw new SessionException("The saved offer is not valid."));

    private TransferJob Latest(TransferJob job) => Jobs.Find(j => j.Id == job.Id) ?? job;

    private bool IsTaken(string path) => Path.Exists(path) || TransferQueue.Reserves(Jobs, path);

    private void SaveJobs() => _vault.SaveJson(StoreName, Jobs);

    private static ImmutableList<RecentTransfer> LoadRecent(Vault vault)
    {
        try { return vault.LoadJson<ImmutableList<RecentTransfer>>(RecentName) ?? []; }
        // Nothing depends on this list, so the app starts without it.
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
        offer.GetProperty("senderDeviceId").GetString()!, offer.Text("senderDeviceName") ?? "Device",
        Enum.GetValues<TransferRoute>().Single(r => RouteName(r) == offer.Text("route")), offer.GetRawText(),
        !offer.TryGetProperty("needsApproval", out var needs) || needs.ValueKind != JsonValueKind.False);

    private static string RouteName(TransferRoute route) => route switch
    {
        TransferRoute.Known => "known",
        TransferRoute.OneTime => "one-time",
        _ => "paired",
    };
}
