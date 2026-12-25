import Foundation
#if canImport(CSendCopyCore)
import CSendCopyCore
#endif

/// Thin C-ABI bridge. Call blocking connect/call on a background queue
/// (never main actor). Store the generated seed in Keychain, not defaults.
/// The handle never changes, and the core allows overlapping calls, so every thread may use it.
public final class SendCopyCore: @unchecked Sendable {
    public let handle: UInt64

    public init?() {
        guard sc_abi_version() == 3 else { return nil }
        let engine = sc_engine_create()
        guard engine != 0 else { return nil }
        handle = engine
    }

    deinit { close() }

    /// Ends the connection, so that blocked calls return. A second call does nothing.
    public func close() { _ = sc_engine_close(handle) }

    public static func generateSeed() -> Data? {
        var buffer = [UInt8](repeating: 0, count: 32)
        defer { _ = buffer.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let ok = buffer.withUnsafeMutableBufferPointer {
            sc_seed_generate($0.baseAddress, $0.count)
        }
        return ok == 1 ? Data(buffer) : nil
    }

    private static func consume(_ result: UnsafeMutablePointer<CChar>?) -> String? {
        guard let result else { return nil }
        defer { sc_string_free(result) }
        return String(validatingUTF8: result)
    }

    public func connect(configurationJSON: String, seed: Data) -> String? {
        guard seed.count == 32 else { return nil }
        let request = Array(configurationJSON.utf8)
        return request.withUnsafeBufferPointer { config in
            seed.withUnsafeBytes { bytes in
                Self.consume(sc_engine_connect(handle, config.baseAddress, config.count,
                    bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count))
            }
        }
    }

    public func call(_ requestJSON: String) -> String? {
        let request = Array(requestJSON.utf8)
        return request.withUnsafeBufferPointer {
            Self.consume(sc_engine_call(handle, $0.baseAddress, $0.count))
        }
    }

    /// Request cancellation of one running transfer from any thread.
    public func cancel(_ transferID: String) -> Bool {
        let id = Array(transferID.utf8)
        return id.withUnsafeBufferPointer { sc_engine_cancel(handle, $0.baseAddress, $0.count) } == 1
    }

    /// Running transfers by ID. May be called while transfers are blocked.
    public func progress() -> String? {
        Self.consume(sc_engine_progress(handle))
    }
}
