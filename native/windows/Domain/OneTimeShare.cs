namespace SendCopy.Domain;

/// Content that waits until another device scans the QR code or enters the digits.
public sealed record OneTimeShare(string Code, string Qr, DateTimeOffset Expires, string Title, string Server, string Path, string Name, bool IsBundle)
{
    /// The content becomes a normal transfer to the device that met this one.
    public TransferJob SentTo(string deviceId, string deviceName) => new()
    {
        Id = TransferJob.NewId(), Server = Server, Direction = TransferDirection.Send, Path = Path, Name = Name, IsBundle = IsBundle,
        PeerId = deviceId, PeerName = deviceName, Route = TransferRoute.OneTime,
    };
}
