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
    /// Clipboard content always needs its own answer.
    public bool CanReceiveAll => !offer.IsBundle;
    public string ReceiveAllHint => $"Also accept the next files from {offer.SenderName} until none arrive for two minutes";
}

/// Text of a saved device that waits for the user's answer.
public sealed class TextRow(TextOffer offer)
{
    public TextOffer Offer => offer;
    public string Title => $"Text from {offer.SenderName}";
    public string Text => offer.Text;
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
            : _job.Route == TransferRoute.Known ? "Waiting for approval" : "Waiting for the device";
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
    private OneTimeShare? _share;
    private string _codeInput = "", _countdown = "";
    private bool _online;

    internal TransfersModel(RelaySession session, Activity activity, TimeProvider time)
    {
        (_session, _activity, _time) = (session, activity, time);
        Meeting = new(session, activity, MeetingPurpose.Transfer);
        Meeting.Attention += (title, text) => Attention?.Invoke(title, text);
        session.Transfers.OfferArrived += offer => Attention?.Invoke(offer.IsBundle ? "Incoming clipboard" : "Incoming file",
            offer.IsBundle ? $"{offer.SenderName} wants to send clipboard content." : $"{offer.SenderName} wants to send {offer.FileName}.");
    }

    /// Something waits for an answer: a title and a text for a notification.
    public event Action<string, string>? Attention;

    /// How this PC meets a device that exchanges a one-time code with it.
    public MeetingModel Meeting { get; }
    public ObservableCollection<OfferRow> Offers { get; } = [];
    public ObservableCollection<TextRow> TextOffers { get; } = [];
    public ObservableCollection<TransferRow> Rows { get; } = [];
    public ObservableCollection<RecentRow> Recent { get; } = [];

    public int IncomingCount => Offers.Count + TextOffers.Count;
    public bool HasIncoming => IncomingCount > 0;
    /// How many things on the page of the transfers wait for the user.
    public int WaitingCount => IncomingCount + (Meeting.NeedsUser ? 1 : 0);

    public bool IsEmpty => Rows.Count == 0;
    public bool HasRecent => Recent.Count > 0;
    public string EmptyText => HasRecent ? "No open transfers." : "No transfers.";
    /// The transfer that matters most now.
    public TransferRow? Current => Rows.FirstOrDefault(r => r.IsRunning) ?? Rows.FirstOrDefault(r => r.IsStopped) ?? Rows.FirstOrDefault();
    public bool HasCurrent => Current is not null;
    public string MoreText => Rows.Count > 1 ? $"+{Rows.Count - 1} more" : "";
    public IReadOnlyList<string> Stopped => [.. Rows.Where(r => r.IsStopped).Select(r => r.Id)];
    public int StoppedCount => Stopped.Count;
    public bool HasManyStopped => StoppedCount > 1;

    /// While another device uses the code, the card of the meeting is there instead.
    public bool ShowsShare => _share is not null && !Meeting.IsOpen;
    public bool HasNoShare => _share is null;
    public string ShareCode => SixDigits.Spaced(_share?.Code ?? "");
    public string ShareQr => _share?.Qr ?? "";
    public string ShareTitle => _share?.Title ?? "";
    public string ShareCountdown { get => _countdown; private set => Set(ref _countdown, value); }
    /// The core shows one code at a time, so the window that adds a device must be closed.
    public bool CanShare => _online && !_session.Codes.IsSharing && !_session.Transfers.IsStartingByCode && _session.Meetings is { Current: null, GroupCode: null };
    public string CodeInput
    {
        get => _codeInput;
        set { if (Set(ref _codeInput, value)) Raise(nameof(CanEnterCode)); }
    }
    public bool CanEnterCode => _online && !_session.Transfers.IsStartingByCode && _session.Meetings.Current is null && SixDigits.Normalize(CodeInput).Length == SixDigits.Length;

    public void Accept(OfferRow row, bool all = false) => _activity.Try(() => _session.Transfers.Accept(row.Offer, all));
    public async Task RejectAsync(OfferRow row)
    {
        try { await _session.Transfers.RejectAsync(row.Offer); }
        catch (Exception error) { _activity.Note(error.Message); }
    }
    public Task AnswerTextAsync(TextRow row, bool accept) => _activity.RunAsync("Answering…", () => _session.AnswerTextAsync(row.Offer, accept));

    public void Cancel(TransferRow row) => _activity.Try(() => _session.Transfers.Cancel(row.Id));
    public void Retry(TransferRow row) => Continue([row.Id]);
    public void RetryAll() => Continue(null);
    public void Discard(TransferRow row) => _activity.Try(() => _session.Transfers.Discard([row.Id]));
    /// Only those of `ids` that are still stopped. The user has seen how many there are.
    public void DiscardStopped(IReadOnlyCollection<string> ids)
    {
        var stopped = Rows.Where(r => r.IsStopped && ids.Contains(r.Id)).Select(r => r.Id).ToList();
        _activity.Try(() => _session.Transfers.Discard(stopped));
    }

    public void ClearRecent() => _activity.Try(_session.Transfers.ClearRecent);

    public Task<bool> ShareAsync(ClipEntry entry) => _activity.RunAsync("Creating a code…", () => _session.Codes.ShareAsync(entry));
    public void CancelShare() => _activity.Try(_session.Codes.Cancel);
    public async Task EnterCodeAsync()
    {
        if (CanEnterCode && await _activity.RunAsync("Checking the code…", () => _session.Codes.EnterAsync(CodeInput))) CodeInput = "";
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

        Meeting.Refresh();
        var arrived = _session.TextOffers.Where(offer => TextOffers.All(row => row.Offer != offer)).ToList();
        TextOffers.Sync(_session.TextOffers, r => r.Offer, o => o, o => new(o), (_, _) => { });
        foreach (var name in new[] { nameof(IncomingCount), nameof(HasIncoming), nameof(WaitingCount) }) Raise(name);
        foreach (var offer in arrived) Attention?.Invoke("Incoming text", $"{offer.SenderName} wants to send text.");

        if (Set(ref _share, _session.Codes.Share, nameof(HasNoShare)))
        {
            foreach (var name in new[] { nameof(ShareCode), nameof(ShareQr), nameof(ShareTitle) }) Raise(name);
            UpdateCountdown();
        }
        _online = _session.State == ConnectionState.Online;
        // These also follow the meeting.
        foreach (var name in new[] { nameof(ShowsShare), nameof(CanShare), nameof(CanEnterCode) }) Raise(name);
    }

    internal void UpdateTimes()
    {
        foreach (var row in Recent) row.UpdateTime(_time);
    }

    internal void UpdateCountdown() =>
        ShareCountdown = _session.Codes.IsUsed ? "Another device has used this code." : _share is { } share ? $"Expires in {Math.Max(0, (int)Math.Ceiling((share.Expires - _time.GetUtcNow()).TotalSeconds))} s" : "";

    private void Continue(IReadOnlyCollection<string>? ids)
    {
        if (_activity.Try(() => _session.Transfers.Retry(ids)) && !_online) _activity.Note("Transfers continue when SendCopy is connected.");
    }
}
