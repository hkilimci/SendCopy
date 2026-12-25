namespace SendCopy.Domain;

public static class RelayAddress
{
    /// The relay of SendCopy. The user can also choose an own one. This is its first address. It stays the name of the relay in
    /// the saved groups, transfers and settings, so it never changes.
    public const string SendCopy = "https://sendcopy-production.up.railway.app";

    /// Where the relay of SendCopy is now.
    public const string SendCopyNow = "https://relay.sendcopy.cc";

    /// The address to connect to, for a relay from Normalize.
    public static string ToConnect(string relay) => relay == SendCopy ? SendCopyNow : relay;

    /// Returns one spelling for each relay, because saved groups and transfers refer to it.
    /// Null when the address is not usable. Only this PC may be reached without TLS.
    public static string? Normalize(string input)
    {
        if (!Uri.TryCreate(input.Trim(), UriKind.Absolute, out var uri) || uri.Host.Length == 0 || uri.UserInfo.Length > 0) return null;
        var allowed = uri.Scheme is "https" or "wss" || (uri.Scheme is "http" or "ws" && uri.IsLoopback);
        if (!allowed) return null;
        var address = uri.GetLeftPart(UriPartial.Path).TrimEnd('/');
        return address == SendCopyNow ? SendCopy : address;
    }
}
