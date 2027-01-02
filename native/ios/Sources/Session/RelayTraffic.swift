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
    /// Changes when the connection ends and with each warning, so that an answer to an older question is not used.
    @ObservationIgnored private var version = 0

    init(core: any Core, background: Background) {
        self.core = core
        self.background = background
    }

    public func refresh() {
        let current = version
        background.launch { [self] in
            // Only for information. Without an answer, the next look asks again.
            guard let answer = try? await core.call(.request("relay_usage")), current == version else { return }
            usage = RelayUsage(parsing: answer)
        }
    }

    /// The relay sends it once, when the group has used most of its limit.
    func warn(_ data: JSON) {
        guard let warned = RelayUsage(parsing: data) else { return }
        // The core answers on another thread, so an older answer can still come after this.
        version += 1
        usage = warned
        background.notify("Your group has used most of its relay traffic for this month. Files between devices on the same network do not count.")
    }

    func offline() {
        version += 1
        usage = nil
    }
}

private extension RelayUsage {
    init?(parsing data: JSON) {
        guard let limit = data["groupLimit"].number, let used = data["groupBytes"].number, let resets = data["resetsAt"].number else { return nil }
        self.init(usedBytes: Int64(used), limitBytes: Int64(limit), resets: Date(timeIntervalSince1970: resets / 1000))
    }
}
