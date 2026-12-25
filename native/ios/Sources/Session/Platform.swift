import Domain
import Foundation

/// Small secrets in the Keychain. The calls can block for a moment.
public protocol SecretStore: Sendable {
    func read(_ name: String) throws -> Data?
    func write(_ name: String, _ value: Data) throws
    func remove(_ name: String) throws
    func removeAll() throws
}

/// The folder that the user sees in the Files app, and images. The calls block, and the session makes them in the background.
public protocol PhoneFiles: Sendable {
    /// Where a received file is now. The user can have moved or deleted it.
    func url(of file: StoredFile) -> URL
    /// Copies `file` into the folder of the user, and adds a number when `name` is taken.
    func publish(_ file: URL, name: String) throws -> StoredFile
    /// The image as PNG for the history. Nil when it is too large or cannot be read.
    func png(of file: SharedFile) -> Data?
    /// The text in a picture of the history. Empty when there is none, and nil when the system cannot read it now. The first call can take half a minute.
    func text(in png: Data) -> String?
}

public protocol Clock: Sendable {
    var now: Date { get }
}

public struct SystemClock: Clock {
    public init() {}
    public var now: Date { Date() }
}

/// Runs blocking work away from the main thread.
func inBackground<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await Task.detached(priority: .userInitiated) { try work() }.value
}
