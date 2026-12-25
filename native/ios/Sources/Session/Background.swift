import Foundation

/// Work that lives as long as the session, and not only as long as the screen that started it.
@MainActor
final class Background {
    /// Gets messages for the user about what happened in the background.
    var onNotice: ((String) -> Void)?
    private var isClosed = false

    func notify(_ message: String) { if !isClosed { onNotice?(message) } }

    /// Reports a failure, because no caller waits for this work.
    func launch(_ problem: String = "", _ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await work() } catch { notify(problem + error.localizedDescription) }
        }
    }

    /// Finishes `work` even when the caller goes away, for example because its screen was closed.
    func complete<T: Sendable>(_ work: @escaping @MainActor () async throws -> T) async throws -> T { try await Task { try await work() }.value }

    func close() { isClosed = true }
}

/// Saves the newest value, one write after another.
@MainActor
final class StateWriter<Value: Sendable> {
    /// Nil when the owner is gone.
    private let read: @MainActor () -> Value?
    private let write: @Sendable (Value) async throws -> Void
    private var version = 0
    private var saved = 0
    private var last: Task<Void, any Error>?

    init(read: @escaping @MainActor () -> Value?, write: @escaping @Sendable (Value) async throws -> Void) {
        self.read = read
        self.write = write
    }

    /// Call this with each change of the value.
    func changed() { version += 1 }

    /// Returns when the value of this moment, or a newer one, is on disk. A failed write is tried again by the next call.
    func save() async throws {
        let previous = last
        let task = Task {
            _ = await previous?.result
            guard saved != version, let value = read() else { return }
            let current = version
            try await write(value)
            saved = current
        }
        last = task
        try await task.value
    }
}
