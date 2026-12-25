import Domain
import Foundation
import Observation

/// How much file traffic the relay still allows.
@MainActor
@Observable
public final class RelayTraffic {
    /// Nil without a connection and on a relay without limits.
    public private(set) var usage: RelayUsage?

    @ObservationIgnored private let core: any Core
    @ObservationIgnored private let background: Background
    /// Changes when the connection ends, so that a late answer is not used.
    @ObservationIgnored private var connection = 0

    init(core: any Core, background: Background) {
        self.core = core
        self.background = background
    }

    public func refresh() {
        background.launch { [self] in
            let current = connection
            // Only for information. Without an answer, the next look asks again.
            guard let answer = try? await core.call(.request("relay_usage")), current == connection else { return }
            usage = RelayUsage(parsing: answer)
        }
    }

    /// The relay sends it once, when the group has used most of its limit.
    func warn(_ data: JSON) {
        guard let warned = RelayUsage(parsing: data) else { return }
        usage = warned
        background.notify("Your group has used most of its relay traffic for this month. Files between devices on the same network do not count.")
    }

    func offline() {
        connection += 1
        usage = nil
    }
}

private extension RelayUsage {
    init?(parsing data: JSON) {
        guard let limit = data["groupLimit"].number, let used = data["groupBytes"].number, let resets = data["resetsAt"].number else { return nil }
        self.init(usedBytes: Int64(used), limitBytes: Int64(limit), resets: Date(timeIntervalSince1970: resets / 1000))
    }
}
