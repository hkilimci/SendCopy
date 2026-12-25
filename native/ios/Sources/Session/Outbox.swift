import Domain
import Foundation
import Observation

/// A private copy that is ready to be sent, alone in its work folder.
struct Prepared: Sendable {
    let path: String
    let name: String
    let title: String
    let size: Int64
}

/// Copies content into private work folders, because the user can change or delete the original during the transfer.
@MainActor
@Observable
final class Outbox {
    /// More than 0 while files are copied. A large file takes some time.
    private var running = 0
    var isPreparing: Bool { running > 0 }

    @ObservationIgnored private let core: any Core
    @ObservationIgnored private let vault: Vault
    @ObservationIgnored private let files: any PhoneFiles

    init(core: any Core, vault: Vault, files: any PhoneFiles) {
        self.core = core
        self.vault = vault
        self.files = files
    }

    /// Prepares all items or none of them.
    func prepare(_ items: [Outgoing]) async throws -> [Prepared] {
        var done: [Prepared] = []
        running += 1
        defer { running -= 1 }
        do {
            for item in items {
                switch item {
                case .file(let file): done.append(try await copy(file.url, name: ReceivedFile.safeName(file.name)))
                case .stored(let file): done.append(try await copy(files.url(of: file), name: file.name))
                case .clip(let entry): done.append(try await pack(entry))
                }
            }
            return done
        } catch {
            for item in done { vault.removeWorkFolder(item.path) }
            throw error
        }
    }

    private func copy(_ source: URL, name: String) async throws -> Prepared {
        try await inWorkFolder { [vault] folder in
            let path = "\(folder)/content"
            let size = try await inBackground {
                // Another app must not make SendCopy send its own private files.
                if vault.holds(source) { throw SessionError("\(name) cannot be sent.") }
                func check() throws -> Int64 {
                    guard let values = try? FileManager.default.attributesOfItem(atPath: source.path), let size = values[.size] as? Int64 ?? (values[.size] as? Int).map(Int64.init) else {
                        throw SessionError("\(name) is no longer there.")
                    }
                    // A folder, a link or something else that has no content of its own.
                    guard values[.type] as? FileAttributeType == .typeRegular else { throw SessionError("\(name) is not a single file. Compress it first.") }
                    if let problem = SharedFile.problem(size: size) { throw SessionError("\(name) cannot be sent. \(problem)") }
                    return size
                }
                _ = try check()
                let target = vault.workFile(path)
                do { try FileManager.default.copyItem(at: source, to: target) } catch { throw SessionError("\(name) could not be copied: \(error.localizedDescription)") }
                return Int64(try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            }
            return Prepared(path: path, name: name, title: name, size: size)
        }
    }

    /// Packs clipboard formats into one file.
    private func pack(_ entry: ClipEntry) async throws -> Prepared {
        try await inWorkFolder { [vault, core] folder in
            let path = "\(folder)/\(TransferJob.bundleName)"
            let bundle = vault.workFile(path)
            let parts = entry.parts.map { ($0, vault.workFile("\(folder)/\($0.format.rawValue)")) }
            try await inBackground { for (part, file) in parts { try part.data.write(to: file) } }
            try await core.call(.request("pack_clipboard_bundle", [
                "parts": .array(parts.map { .object(["format": .string($0.format.rawValue), "path": .string($1.path)]) }), "destination": .string(bundle.path),
            ]), on: .own)
            let size = try await inBackground {
                for (_, file) in parts { try Vault.remove(file) }
                return try bundle.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            }
            return Prepared(path: path, name: TransferJob.bundleName, title: entry.title, size: Int64(size))
        }
    }

    private func inWorkFolder(_ work: (String) async throws -> Prepared) async throws -> Prepared {
        let folder = try vault.createWorkFolder(TransferJob.newId())
        do { return try await work(folder) } catch {
            vault.removeWorkFolder(folder)
            throw error
        }
    }
}
