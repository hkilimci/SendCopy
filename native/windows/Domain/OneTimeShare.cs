namespace SendCopy.Domain;

/// Content that waits until another device enters its code.
public sealed record OneTimeShare(string Code, DateTimeOffset Expires, string Title, string Server, string Path, string Name)
{
    public const int CodeLength = 6;

    /// Keeps digits only, so a code that was copied as "123 456" works.
    public static string NormalizeCode(string input) => string.Concat(input.Where(char.IsAsciiDigit).Take(CodeLength));

    /// The content becomes a normal transfer to the device that entered the code.
    public TransferJob ClaimedBy(string receiverId, string receiverName) => new()
    {
        Id = TransferJob.NewId(), Server = Server, Direction = TransferDirection.Send, Path = Path, Name = Name,
        PeerId = receiverId, PeerName = receiverName, Route = TransferRoute.OneTime, OneTimeCode = Code,
    };
}
