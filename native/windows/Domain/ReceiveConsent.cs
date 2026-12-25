namespace SendCopy.Domain;

/// Permission that the user already gave, so that an offer needs no second question.
public sealed class ReceiveConsent
{
    private static readonly TimeSpan CodeWindow = TimeSpan.FromMinutes(10);
    private static readonly TimeSpan Pause = TimeSpan.FromMinutes(2);

    private (string SenderId, DateTimeOffset Until)? _code;
    private string? _sender;
    private DateTimeOffset _until;
    /// Unfinished transfers under "Receive all". A transfer that the user accepted alone is not here,
    /// so it can never extend an old permission.
    private readonly HashSet<string> _open = [];

    /// The user entered a one-time code. It covers one transfer of that sender.
    public void CodeEntered(string senderId, DateTimeOffset now) => _code = (senderId, now + CodeWindow);

    /// The user chose "Receive all" on this offer. It covers further files of the sender until a pause of two minutes.
    public void ReceiveAll(IncomingOffer offer)
    {
        _open.Clear();
        _open.Add(offer.TransferId);
        _sender = offer.SenderId;
    }

    /// Whether the user already agreed to this offer. A yes uses up a one-time code.
    public bool Covers(IncomingOffer offer, DateTimeOffset now)
    {
        if (offer.Route == TransferRoute.OneTime)
        {
            if (_code is not { } code || code.SenderId != offer.SenderId || now >= code.Until) return false;
            _code = null;
            return true;
        }
        if (!offer.NeedsApproval) return true;
        // Clipboard content that needs an answer always needs its own.
        if (offer.IsBundle || offer.SenderId != _sender || (_open.Count == 0 && now >= _until)) return false;
        _open.Add(offer.TransferId);
        return true;
    }

    /// Call this when a received transfer finished, stopped or was discarded.
    public void Ended(string transferId, DateTimeOffset now)
    {
        if (_open.Remove(transferId)) _until = now + Pause;
    }

    /// Ends every permission, for example when the user disconnects.
    public void Withdraw() => (_code, _sender) = (null, null);
}
