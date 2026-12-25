import Foundation

/// Limits for images. The data can come from another device, and a small file can declare a huge image.
public enum PngImage {
    public static let maxSide = 8192
    public static let maxPixels = 16_000_000

    public static func isAcceptable(width: Int, height: Int) -> Bool {
        (1...maxSide).contains(width) && (1...maxSide).contains(height) && width * height <= maxPixels
    }

    /// Reads the declared size without decoding the image. False when this is no PNG or when it is too large.
    public static func isSafe(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(24))
        guard head.count == 24, head.starts(with: [0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]) else { return false }
        func number(at start: Int) -> Int { head[start..<start + 4].reduce(0) { $0 << 8 | Int($1) } }
        return isAcceptable(width: number(at: 16), height: number(at: 20))
    }
}

/// Names on this phone for files that another device or another app named.
public enum ReceivedFile {
    /// iOS allows 255 bytes, not characters. The rest is for the number that is added when the name is taken.
    private static let maxBytes = 240
    private static let maxExtensionBytes = 32

    /// Returns a visible name that stays in its folder.
    public static func safeName(_ name: String) -> String {
        let last = name.unicodeScalars.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }.last ?? []
        var safe = String.UnicodeScalarView()
        // The Files app shows a colon as a slash.
        for scalar in last where !isInvisible(scalar) { safe.append(scalar == ":" ? "_" : scalar) }
        let trimmed = trimEnd(String(safe).drop(while: \.isWhitespace), [" ", ".", "\u{A0}"])
        if trimmed.isEmpty { return "Received file" }
        // The Files app hides files that start with a dot.
        return limit(trimmed.hasPrefix(".") ? "_\(trimmed)" : trimmed)
    }

    private static func limit(_ name: String) -> String {
        guard name.utf8.count > maxBytes else { return name }
        var stem = name[...]
        var ending = ""
        if let dot = name.lastIndex(of: "."), dot > name.startIndex, name[dot...].utf8.count <= maxExtensionBytes {
            ending = String(name[dot...])
            stem = name[..<dot]
        }
        while stem.utf8.count + ending.utf8.count > maxBytes { stem = stem.dropLast() }
        return trimEnd(stem, [" ", "."]) + ending
    }

    private static func trimEnd(_ text: Substring, _ characters: Set<Character>) -> String {
        var text = text
        while let last = text.last, characters.contains(last) { text = text.dropLast() }
        return String(text)
    }

    /// Control characters, and direction marks that make one extension look like another.
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.generalCategory == .control { return true }
        return switch scalar.value {
        case 0x200E, 0x200F, 0x061C, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }
}

public enum RelayAddress {
    /// The relay of SendCopy. The user can also choose an own one. This is its first address. It stays the name of the relay in
    /// the saved groups, transfers and settings, so it never changes.
    public static let sendCopy = "https://sendcopy-production.up.railway.app"
    /// Where the relay of SendCopy is now.
    public static let sendCopyNow = "https://relay.sendcopy.cc"
    private static let defaultPorts = ["https": 443, "wss": 443, "http": 80, "ws": 80]

    /// Returns one spelling for each relay, because saved groups and transfers refer to it.
    /// Nil when the address is not usable. Only this phone may be reached without TLS.
    public static func normalize(_ input: String) -> String? {
        guard let address = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = address.scheme?.lowercased(), var host = address.host?.lowercased(), !host.isEmpty, address.user == nil, address.password == nil
        else { return nil }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        guard host.wholeMatch(of: /[a-z0-9._-]+|\[[0-9a-f:.]+\]/) != nil, address.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        switch scheme {
        case "https", "wss": break
        case "http", "ws": guard host.wholeMatch(of: /localhost|127(\.\d{1,3}){3}|\[::1\]/) != nil else { return nil }
        default: return nil
        }
        let port = address.port.flatMap { $0 == defaultPorts[scheme] ? nil : ":\($0)" } ?? ""
        var path = address.percentEncodedPath[...]
        while path.hasSuffix("/") { path = path.dropLast() }
        let relay = "\(scheme)://\(host)\(port)\(path)"
        return relay == sendCopyNow ? sendCopy : relay
    }

    /// The address to connect to, for a relay from `normalize`.
    public static func toConnect(_ relay: String) -> String { relay == sendCopy ? sendCopyNow : relay }
}
