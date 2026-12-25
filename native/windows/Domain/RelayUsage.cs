namespace SendCopy.Domain;

/// File traffic of the group in this month, on a relay that limits it. Text and files that go directly do not count.
public sealed record RelayUsage(long UsedBytes, long LimitBytes, DateTimeOffset Resets)
{
    /// Used part of the limit, from 0 to 1.
    public double Share => LimitBytes > 0 ? Math.Clamp((double)UsedBytes / LimitBytes, 0, 1) : 1;
}
