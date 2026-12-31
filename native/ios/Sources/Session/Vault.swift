#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation

/// 32 random bytes that open the state of the core. Without that folder they are worthless.
public struct Seed: Sendable {
    private static let name = "device-seed"

    let bytes: Data

    static func loadOrCreate(_ secrets: any SecretStore, generate: () throws -> Data) throws -> Seed {
        if let saved = try secrets.read(name) {
            guard saved.count == 32 else { throw SessionError("The key of this device is not valid.") }
            return Seed(bytes: saved)
        }
        let created = Seed(bytes: try generate())
        try secrets.write(name, created.bytes)
        return created
    }
}

// A debugger or a log must not show the seed by accident.
extension Seed: CustomStringConvertible, CustomReflectable {
    public var description: String { "Seed" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// Encrypted files in one private folder. A file that was changed or renamed cannot be read. The calls block.
public struct Vault: Sendable {
    private static let keyName = "vault-key"
    private static let ending = "enc"

    private let root: URL
    private let staging: URL
    /// Belongs to the core alone. It is in the folder of the app and not in the one of the share extension: the core locks it,
    /// and iOS ends a hidden app that holds a lock in a shared folder.
    let core: URL
    private let key: SymmetricKey

    static func open(_ folder: URL, _ secrets: any SecretStore) throws -> Vault {
        let isNew = !FileManager.default.fileExists(atPath: folder.path)
        // The Keychain keeps its data when the user deletes the app, and iOS deletes the folder. The
        // user then expects a new start. The folder is created last, so an interrupted start is repeated.
        if isNew { try secrets.removeAll() }
        if let saved = try secrets.read(keyName) {
            guard saved.count == 32 else { throw SessionError("The key of the saved data is not valid.") }
            try createFolder(folder)
            return Vault(root: folder, key: SymmetricKey(data: saved))
        }
        // A new key would make the existing files unreadable for good.
        let existing = isNew ? [] : try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        if existing.contains(where: { $0.pathExtension == ending }) { throw SessionError("The key of the saved data is missing.") }
        let key = SymmetricKey(size: .bits256)
        try secrets.write(keyName, key.withUnsafeBytes { Data($0) })
        try createFolder(folder)
        return Vault(root: folder, key: key)
    }

    private init(root: URL, key: SymmetricKey) {
        self.root = root.standardizedFileURL
        self.key = key
        staging = self.root.appendingPathComponent("staging", isDirectory: true)
        core = self.root.appendingPathComponent("core", isDirectory: true)
    }

    func save(_ name: String, _ content: Data) throws {
        guard let encrypted = try AES.GCM.seal(content, using: key, authenticating: Data(name.utf8)).combined else { throw SessionError("\(name) could not be encrypted.") }
        let file = url(name)
        try Self.createFolder(file.deletingLastPathComponent())
        let temporary = file.appendingPathExtension("tmp")
        try encrypted.write(to: temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.synchronize()
        try handle.close()
        // Replace the file in one step, so that a crash leaves the old or the new content.
        guard rename(temporary.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Nil when the file does not exist.
    func load(_ name: String) throws -> Data? {
        let file = url(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: file)), using: key, authenticating: Data(name.utf8))
    }

    /// A binary property list, because base64 in JSON makes images a third larger.
    func save(_ name: String, value: some Encodable) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try save(name, encoder.encode(value))
    }

    func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T? { try load(name).map { try PropertyListDecoder().decode(type, from: $0) } }

    func remove(_ name: String) throws { try Self.remove(url(name)) }

    /// Names of the files in a folder of the vault.
    func list(_ folder: String) -> [String] {
        Self.contents(root.appendingPathComponent(folder)).filter { $0.pathExtension == Self.ending }.map { "\(folder)/\($0.deletingPathExtension().lastPathComponent)" }
    }

    /// Creates the private folder for the unencrypted files of one transfer, and returns its path for `workFile`.
    func createWorkFolder(_ transferId: String) throws -> String {
        // The ID can come from another device and must not lead to another folder.
        guard isId(transferId) else { throw SessionError("The transfer ID is not valid.") }
        let name = transferId.lowercased()
        try Self.createFolder(staging.appendingPathComponent(name))
        return name
    }

    func workFile(_ path: String) -> URL { staging.appendingPathComponent(path) }

    /// Deletes the work folder that holds `path`.
    func removeWorkFolder(_ path: String) {
        guard let folder = Self.workFolder(path) else { return }
        try? Self.remove(staging.appendingPathComponent(folder))
    }

    /// Deletes work folders that no path in `used` refers to, for example after a crash.
    func removeUnusedWorkFolders(used: [String]) {
        let keep = Set(used.compactMap(Self.workFolder))
        for folder in Self.contents(staging) where !keep.contains(folder.lastPathComponent) { try? Self.remove(folder) }
    }

    /// Whether a file is one of our own secrets. Those are never sent.
    func holds(_ file: URL) -> Bool {
        let path = file.resolvingSymlinksInPath().standardizedFileURL.path
        return path.hasPrefix(root.resolvingSymlinksInPath().path + "/")
    }

    private static func workFolder(_ path: String) -> String? { path.split(separator: "/").first.map(String.init).flatMap { isId($0) ? $0 : nil } }

    private func url(_ name: String) -> URL { root.appendingPathComponent(name).appendingPathExtension(Self.ending) }

    private static func contents(_ folder: URL) -> [URL] { (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] }

    private static func createFolder(_ folder: URL) throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    static func remove(_ file: URL) throws {
        do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
    }
}

private func isId(_ text: String) -> Bool { text.count == 36 && UUID(uuidString: text) != nil }
