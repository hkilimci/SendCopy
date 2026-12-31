import Domain
import Foundation

/// `command` keeps short commands in order, and `local` does the same for those that never wait for the network. `events` waits
/// for events. `own` gives a command its own thread: a transfer, or a text, whose receipt can take 15 seconds.
public enum CoreLane: Sendable { case command, local, events, own }

/// Everything that the core needs for a connection.
public struct ConnectionSettings: Sendable {
    public let server: String
    /// The core keeps its state here, and nobody else writes there.
    public let folder: URL
    public let seed: Seed
    public let deviceName: String
    /// Starts again as a new device when the state cannot be read.
    public let reset: Bool
}

/// The Rust core. Its commands are in docs/native-apps.md.
public protocol Core: Sendable {
    func connect(_ settings: ConnectionSettings) async throws
    /// Throws `CoreFailure`.
    @discardableResult func call(_ request: JSON, on lane: CoreLane) async throws -> JSON
    /// Asks a running transfer to stop. Its own command then reports the outcome. False when the core does not run it.
    @discardableResult func cancel(_ transferId: String) -> Bool
    func progress() -> [String: RunProgress]
    /// Commands that still wait return `disconnected`.
    func close()
}

/// How far a running transfer is.
public struct RunProgress: Equatable, Sendable {
    /// Finished part, from 0 to 1.
    public let share: Double
    /// A sentence for the user while the relay does not carry the file and the devices do not reach each other.
    public let waitingFor: String?

    public init(share: Double, waitingFor: String? = nil) {
        self.share = share
        self.waitingFor = waitingFor
    }
}

extension Core {
    @discardableResult func call(_ request: JSON) async throws -> JSON { try await call(request, on: .command) }
}

public struct CoreFailure: LocalizedError, Sendable {
    public let error: CoreError
    public init(_ error: CoreError) { self.error = error }
    public var errorDescription: String? { error.message }
}

/// A problem that the user can understand and solve.
public struct SessionError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Every call of the bridge can run on any thread, so nothing here needs a lock.
public final class CoreClient: Core, @unchecked Sendable {
    private let native: SendCopyCore
    private let commands = Worker(name: "sendcopy.command")
    private let local = Worker(name: "sendcopy.local")
    private let events = Worker(name: "sendcopy.events")

    public init() throws {
        guard let native = SendCopyCore() else { throw SessionError("This version of SendCopy is damaged. Install it again.") }
        self.native = native
        // Another device can close a connection while the core writes to it. On Linux the system
        // would then end the process. On iOS the sockets of the core already prevent that, so there
        // this is only a second safeguard.
        signal(SIGPIPE, SIG_IGN)
    }

    public static func generateSeed() throws -> Data {
        guard let seed = SendCopyCore.generateSeed() else { throw SessionError("iOS gave no random numbers.") }
        return seed
    }

    public func connect(_ settings: ConnectionSettings) async throws {
        let configuration = JSON.object([
            "server": .string(settings.server), "stateDirectory": .string(settings.folder.path), "deviceName": .string(settings.deviceName), "platform": "ios",
            "reset": .bool(settings.reset),
        ]).encoded
        _ = try await run(.command) { $0.connect(configurationJSON: configuration, seed: settings.seed.bytes) }
    }

    @discardableResult public func call(_ request: JSON, on lane: CoreLane) async throws -> JSON {
        let text = request.encoded
        return try await run(lane) { $0.call(text) }
    }

    public func cancel(_ transferId: String) -> Bool { native.cancel(transferId) }

    public func progress() -> [String: RunProgress] {
        guard case .object(let transfers)? = try? Self.decode(native.progress()) else { return [:] }
        return transfers.compactMapValues {
            let total = $0["totalBytes"].number ?? 0
            let waitingFor = $0["waitingFor"].text
            guard total > 0 || waitingFor != nil else { return nil }
            return RunProgress(share: total > 0 ? min(1, ($0["bytesProcessed"].number ?? 0) / total) : 0, waitingFor: waitingFor)
        }
    }

    public func close() {
        native.close()
        commands.finish()
        local.finish()
        events.finish()
    }

    private func run(_ lane: CoreLane, _ call: @escaping @Sendable (SendCopyCore) -> String?) async throws -> JSON {
        try await withCheckedThrowingContinuation { done in
            let job: @Sendable () -> Void = { [native] in done.resume(with: Result { try Self.decode(call(native)) }) }
            switch lane {
            case .command: commands.add(job)
            case .local: local.add(job)
            case .events: events.add(job)
            case .own: Worker.thread("sendcopy.transfer", job).start()
            }
        }
    }

    private static func decode(_ response: String?) throws -> JSON {
        guard let response, let envelope = try? JSON(parsing: response) else { throw CoreFailure(CoreError(code: "unknown", message: "The core gave no answer.")) }
        if envelope["ok"].flag == true { return envelope["value"] }
        let error = envelope["error"]
        throw CoreFailure(CoreError(code: error["code"].text ?? "unknown", message: error["message"].text ?? "The core failed.", reason: error["reason"].text))
    }
}

/// One thread that runs its jobs in order.
private final class Worker: @unchecked Sendable {
    private let condition = NSCondition()
    private var jobs: [@Sendable () -> Void] = []
    private var isFinished = false

    init(name: String) { Self.thread(name) { [self] in work() }.start() }

    /// Rust runs transfers on the calling thread, and debug builds need more than the 512 KB of a normal thread.
    static func thread(_ name: String, _ job: @escaping @Sendable () -> Void) -> Thread {
        let thread = Thread(block: job)
        thread.name = name
        thread.stackSize = 8 * 1024 * 1024
        thread.qualityOfService = .userInitiated
        return thread
    }

    /// Jobs that were added before `finish` still run. A later one is not lost either, because its caller waits.
    func add(_ job: @escaping @Sendable () -> Void) {
        let isLate = condition.withLock {
            if !isFinished { jobs.append(job) }
            condition.signal()
            return isFinished
        }
        if isLate { Self.thread("sendcopy.late", job).start() }
    }

    func finish() {
        condition.withLock {
            isFinished = true
            condition.signal()
        }
    }

    private func work() {
        while let job = next() { job() }
    }

    private func next() -> (@Sendable () -> Void)? {
        condition.withLock {
            while jobs.isEmpty && !isFinished { condition.wait() }
            return jobs.isEmpty ? nil : jobs.removeFirst()
        }
    }
}
