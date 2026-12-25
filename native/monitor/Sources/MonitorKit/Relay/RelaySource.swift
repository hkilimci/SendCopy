import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Reads the admin API of a relay.
public struct RelaySource: StatisticsSource {
    private let address: URL
    private let token: String
    private let session: URLSession

    public init(address: URL, token: String) {
        self.address = address
        self.token = token
        // Nothing of the relay stays on the disk.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    public func snapshot(since: Date, groupId: Int64, zone: TimeZone) async throws -> Snapshot {
        try await read("stats", ["since": Self.number(since), "group": "\(groupId)", "shift": "\(zone.minutesPastTheHour)"])
    }

    public func transfers(_ filter: TransferFilter, since: Date, before: Int64?) async throws -> TransferPage {
        try await read("transfers", [
            "since": Self.number(since), "before": before.map { "\($0)" }, "limit": "100", "group": "\(filter.groupId)", "device": filter.device?.id,
            "kind": filter.kind?.rawValue, "route": filter.route?.rawValue, "transport": filter.transport?.rawValue, "outcome": filter.outcome?.rawValue,
        ])
    }

    /// `CharacterSet.alphanumerics` also has the letters of all languages.
    private static let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func number(_ date: Date) -> String { "\(Int64(max(0, date.timeIntervalSince1970) * 1000))" }

    private func read<Answer: Decodable>(_ path: String, _ query: [String: String?]) async throws -> Answer {
        var parts = URLComponents(url: address.appendingPathComponent("api/admin/\(path)"), resolvingAgainstBaseURL: false)!
        // A device chooses its own ID, so it can have characters with a meaning in an address.
        parts.percentEncodedQueryItems = query.compactMap { name, value in
            value?.addingPercentEncoding(withAllowedCharacters: Self.plain).map { URLQueryItem(name: name, value: $0) }
        }
        var request = URLRequest(url: parts.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw StatisticsError.unreachable(error.localizedDescription)
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: break
        case 401: throw StatisticsError.wrongToken
        case 404: throw StatisticsError.off
        case 429: throw StatisticsError.busy
        case let status: throw StatisticsError.unreachable("It answers with the status \(status).")
        }
        do {
            return try Self.decode(data)
        } catch {
            throw StatisticsError.unreadable
        }
    }

    static func decode<Answer: Decodable>(_ data: Data) throws -> Answer {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(Answer.self, from: data)
    }
}

/// The token must not go to another server.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
