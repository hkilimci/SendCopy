namespace SendCopy.Domain;

/// What happens when a known device sends something. Each device decides this for itself.
public enum DeviceRule
{
    Ask,
    Allow,
    /// Only a new one-time code works.
    OneTimeCode,
}

public static class DeviceRules
{
    public static string WireName(this DeviceRule rule) => rule switch
    {
        DeviceRule.Ask => "ask",
        DeviceRule.Allow => "allow",
        _ => "oneTimeCode",
    };

    /// Older entries can carry `deny`, which now also means that only a code works.
    public static DeviceRule Parse(string wireName) => wireName switch
    {
        "ask" => DeviceRule.Ask,
        "allow" => DeviceRule.Allow,
        _ => DeviceRule.OneTimeCode,
    };
}

/// A saved device outside the group. `Rule` is what this PC does when the device sends something.
/// `RemoteRule` is what the device does when this PC sends, and null until the device has saved this PC too.
public sealed record KnownDevice(
    string Id, string Name, string Platform, bool IsOnline, DeviceRule Rule, DeviceRule? RemoteRule, string Tag = "")
{
    public const int MaxTag = 40;

    /// The device takes content from this PC without a code.
    public bool IsReachable => RemoteRule is DeviceRule.Ask or DeviceRule.Allow;
    public Peer Peer => new(Id, Name, Platform, IsOnline, TransferRoute.Known);
}

/// A device that exchanged a one-time code with this PC and can be saved.
public sealed record Contact(string DeviceId, string Name, string Platform, string Fingerprint, string MetAt)
{
    /// A new code brings back a suggestion that the user has dismissed.
    public string Id => $"{DeviceId}|{MetAt}";
}

/// A device that entered the pairing code of this group and waits for a member.
public sealed record JoinRequest(string DeviceId, string Name, string Platform);
