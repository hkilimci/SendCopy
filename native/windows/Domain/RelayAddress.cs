namespace SendCopy.Domain;

public static class RelayAddress
{
    /// The relay of SendCopy. The user can also choose an own one.
    public const string SendCopy = "https://sendcopy-production.up.railway.app";

    /// Returns one spelling for each relay, because saved groups and transfers refer to it.
    /// Null when the address is not usable. Only this PC may be reached without TLS.
    public static string? Normalize(string input)
    {
        if (!Uri.TryCreate(input.Trim(), UriKind.Absolute, out var uri) || uri.Host.Length == 0 || uri.UserInfo.Length > 0) return null;
        var allowed = uri.Scheme is "https" or "wss" || (uri.Scheme is "http" or "ws" && uri.IsLoopback);
        return allowed ? uri.GetLeftPart(UriPartial.Path).TrimEnd('/') : null;
    }
}
