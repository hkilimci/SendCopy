import Domain
import Foundation
import Session

/// Waits until the condition holds, and lets the session work meanwhile.
@MainActor
public func until(_ what: String, seconds: Double = 10, _ condition: @MainActor () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        if ContinuousClock.now > end { throw DidNotHappen(what) }
        try await Task.sleep(for: .milliseconds(3))
    }
}

public struct DidNotHappen: Error, CustomStringConvertible {
    let what: String
    public init(_ what: String) { self.what = what }
    public var description: String { "Did not happen: \(what)" }
}

/// A value behind a lock.
public final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Value
    public init(_ value: Value) { current = value }
    public var value: Value {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
    public func change<T>(_ change: (inout Value) -> T) -> T { lock.withLock { change(&current) } }
}

public final class MemorySecrets: SecretStore {
    private let content = Locked<[String: Data]>([:])
    public init() {}
    public var values: [String: Data] { content.value }
    public func read(_ name: String) -> Data? { content.value[name] }
    public func write(_ name: String, _ value: Data) { content.change { $0[name] = value } }
    public func remove(_ name: String) { content.change { $0[name] = nil } }
    public func removeAll() { content.value = [:] }
}

public final class TestClock: Clock {
    private let time: Locked<Date>
    public init(_ now: Date = Date(timeIntervalSince1970: 1_800_000_000)) { time = Locked(now) }
    public var now: Date { time.value }
    public func advance(_ seconds: TimeInterval) { time.change { $0 += seconds } }
}

/// A folder that exists as long as this object.
public final class TemporaryFolder: Sendable {
    public let root: URL
    public init() {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("sendcopy-test-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: root) }
    public subscript(_ path: String) -> URL { root.appendingPathComponent(path) }
    public func list(_ path: String) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: self[path].path))?.sorted() ?? [] }
    public func write(_ path: String, _ data: Data = Data("abc".utf8)) -> URL {
        try! FileManager.default.createDirectory(at: self[path].deletingLastPathComponent(), withIntermediateDirectories: true)
        try! data.write(to: self[path])
        return self[path]
    }
}

/// The folder that the user sees.
public final class TestFiles: PhoneFiles {
    public let folder: URL
    public let publishProblem = Locked<SessionError?>(nil)
    public let png = Locked<Data?>(nil)
    /// What the test pictures say. Nil when the system cannot read them.
    public let pictureText = Locked<String?>("")
    public let picturesRead = Locked(0)

    public init(_ folder: URL) { self.folder = folder }

    public func url(of file: StoredFile) -> URL { folder.appendingPathComponent(file.path) }
    public func png(of file: SharedFile) -> Data? { png.value }
    public func text(in png: Data) -> String? {
        picturesRead.value += 1
        return pictureText.value
    }

    public func publish(_ file: URL, name: String) throws -> StoredFile {
        if let problem = publishProblem.value { throw problem }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let free = (1...).lazy.map { $0 == 1 ? name : "\(name) \($0)" }.first { !FileManager.default.fileExists(atPath: self.folder.appendingPathComponent($0).path) }!
        try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(free))
        return StoredFile(path: free)
    }
}

/// A core whose answers the test decides. Commands without an answer return null, or say that there is nothing.
@MainActor
public final class FakeCore: Core {
    public typealias Answer = @MainActor (JSON) async throws -> JSON

    private var listeners: [CheckedContinuation<JSON, any Error>] = []
    private var events: [JSON] = []
    private var answers: [String: Answer] = [:]
    public private(set) var calls: [JSON] = []
    public private(set) var connections = 0
    public private(set) var servers: [String] = []
    public private(set) var names: [String] = []
    /// Whether each connection started again as a new device.
    public private(set) var resets: [Bool] = []
    public private(set) var folders: [URL] = []
    public private(set) var lanes: [String: Set<CoreLane>] = [:]
    private let cancelledIds = Locked<[String]>([])
    private let closed = Locked(false)
    /// False while the core has not started the transfers.
    nonisolated public let isRunning = Locked(true)
    private let running = Locked<[String: RunProgress]>([:])

    nonisolated public init() {}

    nonisolated public var cancelled: [String] { cancelledIds.value }
    nonisolated public var isClosed: Bool { closed.value }
    nonisolated public func move(_ progress: [String: RunProgress]) { running.value = progress }

    public func answer(_ op: String, _ value: String = "null") {
        let value = try! JSON(parsing: value)
        answers[op] = { _ in value }
    }
    public func answer(_ op: String, with answer: @escaping Answer) { answers[op] = answer }
    public func fail(_ op: String, _ code: String, _ reason: String? = nil) { answers[op] = { _ in throw Self.failure(code, reason) } }
    public func callsTo(_ op: String) -> [JSON] { calls.filter { $0["op"].text == op } }

    public func emit(_ name: String, _ data: String = "{}") {
        let event = try! JSON(parsing: #"{"name":"\#(name)","data":\#(data)}"#)
        if listeners.isEmpty { events.append(event) } else { listeners.removeFirst().resume(returning: event) }
    }

    /// What the core says about devices from now on. The parts are JSON.
    public func show(group: String = "null", saved: [String] = [], contacts: [String] = []) {
        answer("devices", #"{"device":{},"group":\#(group),"saved":[\#(saved.joined(separator: ","))],"contacts":[\#(contacts.joined(separator: ","))]}"#)
        emit("devices-changed")
    }

    nonisolated public static func group(_ members: String..., words: String = "river-stone-cloud-lamp", isStopped: Bool = false, warning: String = "null") -> String {
        #"{"pairingCode":"\#(words)","isStopped":\#(isStopped),"warning":\#(warning),"members":[\#(members.joined(separator: ","))]}"#
    }

    /// `more` begins with a comma.
    nonisolated public static func device(_ id: String, _ name: String, _ platform: String, _ isOnline: Bool = true, _ more: String = "") -> String {
        #"{"deviceId":"\#(id)","deviceName":"\#(name)","platform":"\#(platform)","isConnected":\#(isOnline)\#(more)}"#
    }

    public func connect(_ settings: ConnectionSettings) async throws {
        connections += 1
        servers.append(settings.server)
        names.append(settings.deviceName)
        resets.append(settings.reset)
        folders.append(settings.folder)
        _ = try await answers["connect"]?(.null)
    }

    public func call(_ request: JSON, on lane: CoreLane) async throws -> JSON {
        calls.append(request)
        lanes[request["op"].text ?? "", default: []].insert(lane)
        await Task.yield()
        switch request["op"].text {
        case "next_event":
            if !events.isEmpty { return events.removeFirst() }
            if isClosed { throw Self.failure("disconnected") }
            // A look at what is there already.
            if request["timeoutMs"].number == 1 { throw Self.failure("timeout") }
            return try await withCheckedThrowingContinuation { listeners.append($0) }
        case "disconnect":
            stopListeners()
            return try await answers["disconnect"]?(request) ?? .null
        case let op?:
            if let answer = answers[op] { return try await answer(request) }
            if op == "pack_clipboard_bundle", let path = request["destination"].text { try Data("bundle".utf8).write(to: URL(fileURLWithPath: path)) }
            return switch op {
            case "pending_offers", "join_requests": .array([])
            case "send_text_to_group": .array([.object(["deviceId": "mac", "state": "received"])])
            default: .null
            }
        case nil: return .null
        }
    }

    nonisolated public func cancel(_ transferId: String) -> Bool {
        cancelledIds.change { $0.append(transferId) }
        return isRunning.value
    }
    nonisolated public func progress() -> [String: RunProgress] { running.value }
    nonisolated public func close() {
        closed.value = true
        Task { await stopListeners() }
    }

    private func stopListeners() {
        for listener in listeners { listener.resume(throwing: Self.failure("disconnected")) }
        listeners = []
    }

    nonisolated public static func failure(_ code: String, _ reason: String? = nil) -> CoreFailure { CoreFailure(CoreError(code: code, message: "why", reason: reason)) }
}

/// An answer that the test gives later.
@MainActor
public final class Later {
    private var result: Result<JSON, any Error>?
    nonisolated public init() {}
    public func give(_ value: JSON = .null) { result = .success(value) }
    public func fail(_ code: String, _ reason: String? = nil) { result = .failure(FakeCore.failure(code, reason)) }
    public func wait() async throws -> JSON {
        while result == nil { try await Task.sleep(for: .milliseconds(2)) }
        return try result!.get()
    }
}
