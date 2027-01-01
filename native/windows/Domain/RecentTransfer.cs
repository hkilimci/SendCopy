using System.Collections.Immutable;

namespace SendCopy.Domain;

public enum TransferResult { Done, Cancelled, Failed }

/// A transfer that is over. It has the ID of its job. `Note` says what the result alone does not.
public sealed record RecentTransfer(
    string Id, TransferDirection Direction, string Title, string PeerName, DateTimeOffset Ended, TransferResult Result, string? Note = null, string? AgentId = null)
{
    public const int Max = 50;

    /// Adds this one to a list with the newest first. A job can end twice when its first end was not saved, but it stays one entry.
    public ImmutableList<RecentTransfer> AddTo(ImmutableList<RecentTransfer> list) => [this, .. list.Where(t => t.Id != Id).Take(Max - 1)];
}
