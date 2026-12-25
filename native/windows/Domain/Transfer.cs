namespace SendCopy.Domain;

public enum TransferDirection { Send, Receive }

/// How the two devices are allowed to exchange a file.
public enum TransferRoute { Paired, Known, OneTime }

/// Another device that this PC can send to.
public sealed record Peer(string Id, string Name, string Platform, bool IsOnline, TransferRoute Route = TransferRoute.Paired);

/// A failed core command. Decisions use `Code` and `Reason`; `Message` is for people.
public sealed record CoreError(string Code, string Message, string? Reason = null);

/// A file from another device. `Raw` is the offer as the core returned it. `NeedsApproval` is false
/// for devices of the group, and for known devices that may always send.
public sealed record IncomingOffer(
    string TransferId, string FileName, long FileSize, string SenderId, string SenderName, TransferRoute Route, string Raw,
    bool NeedsApproval = true)
{
    public bool IsBundle => FileName == TransferJob.BundleName;
}

/// One transfer that is running, waiting, or stopped with a problem. The host saves it before it
/// starts, because its ID is what lets both devices continue after an interruption.
public sealed record TransferJob
{
    /// Clipboard content travels as a file with this name.
    public const string BundleName = "sendcopy-clipboard.scclip";
    private const string NewCode = "Create a new code to send it again.";

    public required string Id { get; init; }
    public required string Server { get; init; }
    public required TransferDirection Direction { get; init; }
    public required string Path { get; init; }
    public required string Name { get; init; }
    public required string PeerId { get; init; }
    public required string PeerName { get; init; }
    public TransferRoute Route { get; init; }
    public string? OneTimeCode { get; init; }
    /// Raw offer of a received transfer.
    public string? Offer { get; init; }
    /// The content is safe here. Only the confirmation to the sender is missing.
    public bool IsSaved { get; init; }
    /// Why the transfer stopped. It then waits for Retry or Discard.
    public string? Problem { get; init; }

    public bool IsBundle => Name == BundleName;
    public string Title => IsBundle ? "Clipboard" : Name;

    public static string NewId() => Guid.NewGuid().ToString();

    public static TransferJob Receive(IncomingOffer offer, string server, string path) => new()
    {
        Id = offer.TransferId, Server = server, Direction = TransferDirection.Receive, Path = path, Name = offer.FileName,
        PeerId = offer.SenderId, PeerName = offer.SenderName, Route = offer.Route, Offer = offer.Raw,
    };

    public TransferJob Stopped(string problem) => this with { Problem = problem };

    /// The content is safe here, but nobody could tell the sender. `name` is what the message calls it.
    public TransferOutcome.Drop Unconfirmed(string name)
    {
        var note = $"{PeerName} may not know that it arrived.";
        return new(TransferResult.Done, note, $"{name} saved. {note}");
    }

    /// The user removed this transfer from the list, so no message is needed.
    public TransferOutcome.Drop Discarded() => this switch
    {
        { IsSaved: true } => Unconfirmed(Title) with { Message = null },
        { Problem: { } problem } => new(TransferResult.Failed, NoteOf(problem)),
        _ => new(TransferResult.Cancelled),
    };

    public RecentTransfer Ended(TransferOutcome.Drop outcome, DateTimeOffset now) => new(Id, Direction, Title, PeerName, now, outcome.Result, outcome.Note);

    /// The list of recent transfers shows the title itself, and it has no Retry.
    private string NoteOf(string problem)
    {
        if (problem.StartsWith(Title + " ", StringComparison.Ordinal)) problem = "It" + problem[Title.Length..];
        return problem.LastIndexOf(". Retry ", StringComparison.Ordinal) is >= 0 and var advice ? problem[..(advice + 1)] : problem;
    }

    private TransferOutcome.Drop Failed(string message) => new(TransferResult.Failed, NoteOf(message), message);
    private TransferOutcome.Drop FailedWith(string note) => new(TransferResult.Failed, note, $"{Title}: {note}");

    /// Decides what happens to this transfer after an error, so that one failure never blocks the others.
    public TransferOutcome After(CoreError error, Predicate<string> isTaken) => (error.Code, error.Reason) switch
    {
        ("transport" or "disconnected" or "timeout" or "retry_later" or "busy", _) => new TransferOutcome.Wait(),
        ("delivery_unknown", _) => Hold(Stopped($"No answer from {PeerName}. Retry continues where it stopped.")),
        // Nothing is left to do here. For example, the user moved the file before the sender could be told.
        _ when IsSaved => Unconfirmed(Title),
        (_, "cancelled") => new TransferOutcome.Drop(TransferResult.Cancelled, Message: $"{Title}: transfer cancelled."),
        // The relay accepts only the first version of the file under this ID.
        ("integrity", _) or (_, "conflict") when Direction == TransferDirection.Send => OneTimeCode is not null
            ? Failed($"{Title} has changed since the transfer started. {NewCode}")
            : Hold(Stopped($"{Title} has changed since the transfer started. Retry sends the new version.") with { Id = NewId() }),
        // The relay accepts a code for one transfer only, so a one-time transfer cannot start again.
        (_, "claim_unavailable") when OneTimeCode is not null => FailedWith($"The code has ended. {NewCode}"),
        (_, "declined" or "peer_cancelled" or "not_accepted" or "expired" or "unavailable") when OneTimeCode is not null =>
            FailedWith($"{error.Message} {NewCode}"),
        // The relay has closed this ID for good. Sending again needs a new one.
        (_, "declined" or "peer_cancelled" or "not_accepted" or "expired" or "unavailable") => Direction == TransferDirection.Send
            ? Hold(Stopped(error.Message) with { Id = NewId() })
            : FailedWith(error.Message),
        (_, "destination_exists") => Hold(Stopped($"{System.IO.Path.GetFileName(Path)} already exists. Retry saves a second copy.") with
        {
            Path = ReceivedFile.Destination(Name, System.IO.Path.GetDirectoryName(Path) ?? "", isTaken),
        }),
        _ => Hold(Stopped(error.Message)),
    };

    private static TransferOutcome Hold(TransferJob job) => new TransferOutcome.Hold(job);
}

public abstract record TransferOutcome
{
    /// Connection trouble: continues without the user.
    public sealed record Wait : TransferOutcome;
    /// Stays in the list until the user decides.
    public sealed record Hold(TransferJob Job) : TransferOutcome;
    /// Over. The list of recent transfers keeps the result and the note. The message is for the user now.
    public sealed record Drop(TransferResult Result, string? Note = null, string? Message = null) : TransferOutcome;
}

public static class TransferQueue
{
    /// Transfers that may start now. Receiving never waits. Files to one device go one after another,
    /// but a device that has not answered yet does not hold up the others.
    public static IReadOnlyList<TransferJob> Startable(IReadOnlyCollection<TransferJob> jobs, IReadOnlySet<string> running, string server)
    {
        var occupied = jobs.Where(j => j.Direction == TransferDirection.Send && running.Contains(j.Id)).Select(j => j.PeerId).ToHashSet();
        return [.. jobs.Where(j => j.Problem is null && j.Server == server && !running.Contains(j.Id)
            && (j.Direction == TransferDirection.Receive || occupied.Add(j.PeerId)))];
    }

    /// Whether a download will use this path. Its file may not be on disk yet.
    public static bool Reserves(IEnumerable<TransferJob> jobs, string path) =>
        jobs.Any(j => j.Direction == TransferDirection.Receive && string.Equals(j.Path, path, StringComparison.OrdinalIgnoreCase));
}
