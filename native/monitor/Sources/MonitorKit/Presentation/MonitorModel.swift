import Foundation
import Observation

public enum MonitorSection: String, CaseIterable, Sendable, Identifiable {
    case overview, groups, devices, transfers
    public var id: Self { self }
    public var label: String { rawValue.capitalized }
}

/// Keeps the relay and its token between two starts of the app.
@MainActor
public protocol ConnectionStore {
    var address: String? { get set }
    /// The token opens the statistics of the whole relay, so it belongs in the Keychain.
    func token() throws -> String?
    func save(token: String?) throws
}

/// Everything that the window shows, and every action of the user.
@MainActor
@Observable
public final class MonitorModel {
    public var section = MonitorSection.overview
    public var measure = Measure.count
    public var period = Period.month {
        didSet {
            guard period != oldValue else { return }
            groupActivity = nil
            transfers.reset()
        }
    }

    /// The group whose details are open, 0 without one.
    public var selectedGroup: Int64 = 0 {
        didSet { if selectedGroup != oldValue { groupActivity = nil } }
    }

    public private(set) var isConnected = false
    public private(set) var isConnecting = false
    public private(set) var snapshot: Snapshot?
    /// The period of `snapshot`. After a new choice the old numbers stay until the new ones are here, so they keep their own period.
    public private(set) var shownPeriod = Period.month
    /// The hours of the open group.
    public private(set) var groupActivity: Activity?
    public private(set) var problem: String?

    public let transfers: TransferList

    @ObservationIgnored private var store: any ConnectionStore
    @ObservationIgnored private let connect: (URL, String) -> any StatisticsSource
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var source: (any StatisticsSource)?
    /// Changes with each connection, so an answer for an earlier one is dropped.
    @ObservationIgnored private var generation = 0

    public init(store: any ConnectionStore, calendar: Calendar = .current, clock: @escaping () -> Date = { Date() },
                connect: @escaping (URL, String) -> any StatisticsSource = { RelaySource(address: $0, token: $1) }) {
        self.store = store
        self.calendar = calendar
        self.clock = clock
        self.connect = connect
        transfers = TransferList()
        do {
            // Without its address nobody knows which relay the token is for.
            guard let url = store.address.flatMap(RelayAddress.url), let token = try store.token() else { return }
            source = connect(url, token)
            isConnected = true
        } catch {
            problem = error.localizedDescription
        }
    }

    /// A saved address can be an old one of the relay of SendCopy, so the window shows the one that the app uses.
    public var address: String { store.address.map { RelayAddress.url($0)?.absoluteString ?? $0 } ?? RelayAddress.sendCopy }
    public var activity: Activity? { snapshot.map { Activity($0.hours, calendar: calendar) } }
    /// True when the log is younger than the period, so its first bars say nothing.
    public var isLogShort: Bool { snapshot.map { snapshot in snapshot.loggedSince.map { $0 > shownPeriod.start(at: snapshot.now, in: calendar) } ?? true } ?? false }
    public var query: Query { Query(isConnected: isConnected, section: section, period: period, group: selectedGroup, filter: transfers.filter) }

    /// Changes when the window needs other numbers.
    public struct Query: Hashable, Sendable {
        let isConnected: Bool
        let section: MonitorSection
        let period: Period
        let group: Int64
        let filter: TransferFilter
    }

    /// Saves the relay only after it has accepted the token.
    public func connect(address: String, token: String) async {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = RelayAddress.url(address) else {
            problem = "Enter an address that starts with https://."
            return
        }
        guard !token.isEmpty, token.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else {
            problem = "Enter the admin token of the relay."
            return
        }
        isConnecting = true
        defer { isConnecting = false }
        let candidate = connect(url, token)
        let period = period
        do {
            let first = try await candidate.snapshot(since: periodStart, groupId: 0, zone: calendar.timeZone)
            try store.save(token: token)
            store.address = url.absoluteString
            source = candidate
            generation += 1
            snapshot = first
            shownPeriod = period
            transfers.reset()
            problem = nil
            isConnected = true
        } catch is CancellationError {
        } catch {
            problem = error.localizedDescription
        }
    }

    public func disconnect() {
        do { try store.save(token: nil) } catch {
            problem = error.localizedDescription
            return
        }
        generation += 1
        source = nil
        snapshot = nil
        groupActivity = nil
        problem = nil
        selectedGroup = 0
        transfers.filter = TransferFilter()
        transfers.reset()
        isConnected = false
    }

    /// Reads what the open section shows. After a problem the last numbers stay, together with the message.
    public func refresh() async {
        guard let source else { return }
        let (generation, period, group, since) = (generation, period, selectedGroup, periodStart)
        do {
            let fresh = try await source.snapshot(since: since, groupId: 0, zone: calendar.timeZone)
            guard generation == self.generation, period == self.period else { return }
            snapshot = fresh
            shownPeriod = period
            if section == .groups, group != 0 {
                let hours = try await source.snapshot(since: since, groupId: group, zone: calendar.timeZone).hours
                guard generation == self.generation, period == self.period, group == selectedGroup else { return }
                groupActivity = Activity(hours, calendar: calendar)
            }
            if section == .transfers {
                try await transfers.refresh(source, since: since)
                guard generation == self.generation else { return }
            }
            problem = nil
        } catch is CancellationError {
        } catch {
            if generation == self.generation { problem = error.localizedDescription }
        }
    }

    public func loadMore() async {
        guard let source else { return }
        do { try await transfers.loadMore(source, since: periodStart) } catch is CancellationError {} catch { problem = error.localizedDescription }
    }

    public func showTransfers(_ filter: TransferFilter) {
        transfers.filter = filter
        section = .transfers
    }

    private var periodStart: Date { period.start(at: clock(), in: calendar) }
}

/// The log of the relay, page by page.
@MainActor
@Observable
public final class TransferList {
    public var filter = TransferFilter() {
        didSet { if filter != oldValue { reset() } }
    }

    public private(set) var items: [Transfer] = []
    public private(set) var hasMore = false
    /// False until the first page of this filter is here.
    public private(set) var isLoaded = false
    public private(set) var isLoadingMore = false

    /// Changes with the filter, so a page for an earlier one is dropped.
    @ObservationIgnored private var generation = 0

    func reset() {
        generation += 1
        items = []
        hasMore = false
        isLoaded = false
        isLoadingMore = false
    }

    /// Puts the new transfers in front and keeps the pages that the user has already opened.
    func refresh(_ source: any StatisticsSource, since: Date) async throws {
        let generation = generation
        let page = try await source.transfers(filter, since: since, before: nil)
        guard generation == self.generation else { return }
        if let oldest = page.transfers.last?.id, page.more, let known = items.first?.id, known >= oldest {
            items = page.transfers + items.filter { $0.id < oldest }
        } else {
            items = page.transfers
            hasMore = page.more
        }
        isLoaded = true
    }

    func loadMore(_ source: any StatisticsSource, since: Date) async throws {
        guard hasMore, !isLoadingMore, let last = items.last?.id else { return }
        let generation = generation
        isLoadingMore = true
        defer { if generation == self.generation { isLoadingMore = false } }
        let page = try await source.transfers(filter, since: since, before: last)
        guard generation == self.generation else { return }
        // A refresh meanwhile can have replaced the list.
        guard items.last?.id == last else { return }
        items += page.transfers
        hasMore = page.more
    }
}
