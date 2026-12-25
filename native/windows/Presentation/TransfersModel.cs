using System.Collections.ObjectModel;
using SendCopy.Domain;
using SendCopy.Session;

namespace SendCopy.Presentation;

/// A file or clipboard content that waits for the user's answer.
public sealed class OfferRow(IncomingOffer offer)
{
    public IncomingOffer Offer => offer;
    public string Title => offer.IsBundle ? "Incoming clipboard" : offer.FileName;
    public string Detail => $"{offer.SenderName} · {Texts.Size(offer.FileSize)}";
    /// Clipboard content and one-time codes always need their own answer.
    public bool CanReceiveAll => !offer.IsBundle && offer.Route != TransferRoute.OneTime;
    public string ReceiveAllHint => $"Also accept the next files from {offer.SenderName} until none arrive for two minutes";
}

/// One transfer in the list.
public sealed class TransferRow(TransferJob job) : Observable
{
    private TransferJob _job = job;
    private bool _isRunning;
    private double _percent;
    private string? _waitingFor;
    private string _detail = "";

    public TransferJob Job => _job;
    public string Id => _job.Id;
    public string Title => _job.Title;
    public string Detail { get => _detail; private set => Set(ref _detail, value); }
    public bool IsSending => _job.Direction == TransferDirection.Send;
    public bool IsRunning => _isRunning;
    public bool IsStopped => !_isRunning && _job.Problem is not null;
    /// Neither running nor stopped.
    public bool IsWaiting => !_isRunning && _job.Problem is null;
    public bool HasProgress => _isRunning && _percent > 0;
    public double Percent => _percent;
    public string DiscardText => _job.IsSaved
        ? "The content is already saved on this PC. Only the confirmation to the sender is missing."
        : "It also ends on the other device. Parts that already arrived are deleted.";

    internal void Update(TransferJob job, bool running, RunProgress? progress, string server)
    {
        _waitingFor = progress?.WaitingFor;
        var share = _waitingFor is null ? progress?.Share ?? 0 : 0;
        var changed = Set(ref _job, job, nameof(Job)) | Set(ref _isRunning, running, nameof(IsRunning)) | Set(ref _percent, Math.Floor(share * 100), nameof(Percent));
        Detail = Describe(server);
        if (!changed) return;
        foreach (var name in new[] { nameof(Title), nameof(IsStopped), nameof(IsWaiting), nameof(HasProgress), nameof(DiscardText) }) Raise(name);
    }

    private string Describe(string server)
    {
        var state = _job.Problem is { } problem && !_isRunning ? problem
            : _job.Server != server ? $"Waiting for {_job.Server}"
            : !_isRunning ? "Waiting"
            : _waitingFor is not null ? _waitingFor
            : _percent > 0 ? $"{_percent:0}%"
            : !IsSending ? "Starting"
            : _job.Route == TransferRoute.Paired ? "Waiting for the device" : "Waiting for approval";
        return $"{(IsSending ? "To" : "From")} {_job.PeerName} · {state}";
    }
}

/// A transfer that is over.
public sealed class RecentRow(RecentTransfer transfer) : Observable
{
    private string _detail = "";

    public RecentTransfer Transfer => transfer;
    public string Title => transfer.Title;
    public bool IsSending => transfer.Direction == TransferDirection.Send;
    public string Detail { get => _detail; private set => Set(ref _detail, value); }
    public bool HasFailed => transfer.Result == TransferResult.Failed;
    public string Result => transfer.Result == TransferResult.Done ? IsSending ? "Sent" : "Received" : transfer.Result.ToString();
    public string Note => transfer.Note ?? "";
    public bool HasNote => Note.Length > 0;

    /// A time of today becomes a date at midnight.
    internal void UpdateTime(TimeProvider time) =>
        Detail = $"{(IsSending ? "To" : "From")} {transfer.PeerName} · {Texts.Moment(TimeZoneInfo.ConvertTime(transfer.Ended, time.LocalTimeZone), time.GetLocalNow())}";
}

/// Offers, running, stopped and recent transfers, and one-time codes.
public sealed class TransfersModel : Observable
{
    private readonly RelaySession _session;
    private readonly Activity _activity;
    private readonly TimeProvider _time;
    private TextOffer? _textOffer;
    private OneTimeShare? _share;
    private string _codeInput = "", _countdown = "";
    private bool _online;

    internal TransfersModel(RelaySession session, Activity activity, TimeProvider time)
    {
        (_session, _activity, _time) = (session, activity, time);
        session.Transfers.OfferArrived += offer => Attention?.Invoke(offer.IsBundle ? "Incoming clipboard" : "Incoming file",
            offer.IsBundle ? $"{offer.SenderName} wants to send clipboard content." : $"{offer.SenderName} wants to send {offer.FileName}.");
    }

    /// Something waits for an answer: a title and a text for a notification.
    public event Action<string, string>? Attention;

    public ObservableCollection<OfferRow> Offers { get; } = [];
    public ObservableCollection<TransferRow> Rows { get; } = [];
    public ObservableCollection<RecentRow> Recent { get; } = [];

    public bool HasTextOffer => _textOffer is not null;
    public string TextOfferTitle => _textOffer is { } offer ? $"Text from {offer.SenderName}" : "";
    public string TextOfferText => _textOffer?.Text ?? "";
    public int IncomingCount => Offers.Count + (HasTextOffer ? 1 : 0);
    public bool HasIncoming => IncomingCount > 0;

    public bool IsEmpty => Rows.Count == 0;
    public bool HasRecent => Recent.Count > 0;
    public string EmptyText => HasRecent ? "No open transfers." : "No transfers.";
    /// The transfer that matters most now.
    public TransferRow? Current => Rows.FirstOrDefault(r => r.IsRunning) ?? Rows.FirstOrDefault(r => r.IsStopped) ?? Rows.FirstOrDefault();
    public bool HasCurrent => Current is not null;
    public string MoreText => Rows.Count > 1 ? $"+{Rows.Count - 1} more" : "";
    public int StoppedCount => Rows.Count(r => r.IsStopped);
    public bool HasManyStopped => StoppedCount > 1;

    public bool HasShare => _share is not null;
    public bool HasNoShare => _share is null;
    public string ShareCode => _share is { } share ? $"{share.Code[..3]} {share.Code[3..]}" : "";
    public string ShareTitle => _share?.Title ?? "";
    public string ShareCountdown { get => _countdown; private set => Set(ref _countdown, value); }
    public bool CanShare => _online && _share is null;
    public string CodeInput
    {
        get => _codeInput;
        set { if (Set(ref _codeInput, value)) Raise(nameof(CanClaim)); }
    }
    public bool CanClaim => _online && OneTimeShare.NormalizeCode(CodeInput).Length == OneTimeShare.CodeLength;

    public void Accept(OfferRow row, bool all = false) => _activity.Try(() => _session.Transfers.Accept(row.Offer, all));
    public async Task RejectAsync(OfferRow row)
    {
        try { await _session.Transfers.RejectAsync(row.Offer); }
        catch (Exception error) { _activity.Note(error.Message); }
    }
    public Task AnswerTextAsync(bool accept) => _activity.RunAsync("Answering…", () => _session.AnswerTextAsync(accept));

    public void Cancel(TransferRow row) => _activity.Try(() => _session.Transfers.Cancel(row.Id));
    public void Retry(TransferRow row) => Continue([row.Id]);
    public void RetryAll() => Continue(null);
    public void Discard(TransferRow row) => _activity.Try(() => _session.Transfers.Discard([row.Id]));
    public void DiscardStopped()
    {
        var ids = Rows.Where(r => r.IsStopped).Select(r => r.Id).ToList();
        _activity.Try(() => _session.Transfers.Discard(ids));
    }

    public void ClearRecent() => _activity.Try(_session.Transfers.ClearRecent);

    public Task<bool> ShareAsync(ClipEntry entry) => _activity.RunAsync("Creating a code…", () => _session.Codes.ShareAsync(entry));
    public void CancelShare() => _activity.Try(_session.Codes.Cancel);
    public async Task ClaimAsync()
    {
        if (CanClaim && await _activity.RunAsync("Checking the code…", () => _session.Codes.ClaimAsync(CodeInput))) CodeInput = "";
    }

    internal void Refresh()
    {
        var transfers = _session.Transfers;
        Offers.Sync(transfers.Offers, r => r.Offer.TransferId, o => o.TransferId, o => new(o), (_, _) => { });
        Rows.Sync(transfers.Jobs, r => r.Id, j => j.Id, j => new(j),
            (row, job) => row.Update(job, transfers.Running.Contains(job.Id), transfers.Progress.GetValueOrDefault(job.Id), _session.Settings.Server));
        Recent.Sync(transfers.Recent, r => r.Transfer, t => t, t => new(t), (row, _) => row.UpdateTime(_time));
        foreach (var name in new[]
        {
            nameof(IsEmpty), nameof(Current), nameof(HasCurrent), nameof(MoreText), nameof(StoppedCount), nameof(HasManyStopped), nameof(HasRecent), nameof(EmptyText),
        }) Raise(name);

        var arrived = _textOffer is null && _session.TextOffer is not null;
        if (Set(ref _textOffer, _session.TextOffer, nameof(HasTextOffer)))
        {
            Raise(nameof(TextOfferTitle));
            Raise(nameof(TextOfferText));
        }
        Raise(nameof(IncomingCount));
        Raise(nameof(HasIncoming));
        if (arrived) Attention?.Invoke("Incoming text", $"{_textOffer!.SenderName} wants to send text.");

        if (Set(ref _share, _session.Codes.Share, nameof(HasShare)))
        {
            foreach (var name in new[] { nameof(HasNoShare), nameof(ShareCode), nameof(ShareTitle), nameof(CanShare) }) Raise(name);
            UpdateCountdown();
        }
        if (Set(ref _online, _session.State == ConnectionState.Online, nameof(CanShare))) Raise(nameof(CanClaim));
    }

    internal void UpdateTimes()
    {
        foreach (var row in Recent) row.UpdateTime(_time);
    }

    internal void UpdateCountdown() =>
        ShareCountdown = _share is { } share ? $"Expires in {Math.Max(0, (int)Math.Ceiling((share.Expires - _time.GetUtcNow()).TotalSeconds))} s" : "";

    private void Continue(IReadOnlyCollection<string>? ids)
    {
        if (_activity.Try(() => _session.Transfers.Retry(ids)) && !_online) _activity.Note("Transfers continue when SendCopy is connected.");
    }
}
