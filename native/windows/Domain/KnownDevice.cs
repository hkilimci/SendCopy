namespace SendCopy.Domain;

/// What happens when a saved device sends something. Each device decides this for itself, and no other device knows it.
public enum DeviceRule
{
    Ask,
    Allow,
    /// Only a new one-time code works.
    Deny,
}

public static class DeviceRules
{
    public static string WireName(this DeviceRule rule) => rule.ToString().ToLowerInvariant();

    /// A rule that this version does not know must not let anything in.
    public static DeviceRule Parse(string wireName) => wireName switch
    {
        "ask" => DeviceRule.Ask,
        "allow" => DeviceRule.Allow,
        _ => DeviceRule.Deny,
    };
}

/// A saved device outside the group. `IsOnline` means that this PC can send to it now: it is connected and has saved this PC too.
public sealed record KnownDevice(string Id, string Name, string Platform, bool IsOnline, DeviceRule Rule, string Tag = "")
{
    public const int MaxTag = 40;

    public Peer Peer => new(Id, Name, Platform, IsOnline, TransferRoute.Known);
}

/// A device that exchanged a one-time code with this PC and can be saved.
public sealed record Contact(string Id, string Name, string Platform);
