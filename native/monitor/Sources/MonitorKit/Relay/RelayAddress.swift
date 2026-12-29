import Foundation

public enum RelayAddress {
    /// The relay of SendCopy. The user can also choose an own one.
    public static let sendCopy = "https://relay.sendcopy.cc"
    /// The relay of SendCopy was here until December 2026. Nobody of SendCopy owns this host any more, so the token must not go there.
    private static let retiredHost = "sendcopy-production.up.railway.app"

    /// Nil when the address is not usable. The token opens the whole relay, so only a relay on this Mac may be reached without TLS.
    public static func url(_ input: String) -> URL? {
        guard var address = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = address.host?.lowercased(), !host.isEmpty, address.user == nil, address.password == nil else { return nil }
        if host == retiredHost { return URL(string: sendCopy) }
        switch address.scheme?.lowercased() {
        case "https": address.scheme = "https"
        case "http" where ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host): address.scheme = "http"
        default: return nil
        }
        address.query = nil
        address.fragment = nil
        while address.path.hasSuffix("/") { address.path.removeLast() }
        return address.url
    }
}
