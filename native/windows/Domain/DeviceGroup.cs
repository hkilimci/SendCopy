using System.Collections.Immutable;

namespace SendCopy.Domain;

/// The group of this PC. `PairingCode` has its four words, and is null until the relay has sent them.
/// Nothing can be sent while the group `IsStopped`.
public sealed record DeviceGroup(string? PairingCode, bool IsStopped, GroupWarning? Warning, ImmutableList<Peer> Members)
{
    public bool IsUsable => !IsStopped && Warning is null;

    /// Without a connection nobody can get anything.
    public DeviceGroup Offline() => this with { Members = [.. Members.Select(m => m with { IsOnline = false })] };
}

/// The devices know different versions of the group. The name is null when it is not clear which device has another one.
public sealed record GroupWarning(string? DeviceName);

/// A device that has just come into the group. `AddedBy` is null when this PC has added it, and then the user can take it back.
public sealed record Newcomer(string Id, string Name, string? AddedBy);
