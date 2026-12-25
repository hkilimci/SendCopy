import Domain
import Foundation

/// The folder of SendCopy in the Files app. The user can change everything in it.
public struct VisibleFolder: Sendable {
    private let folder: URL

    public init(_ folder: URL) { self.folder = folder }

    public func url(of file: StoredFile) -> URL { folder.appendingPathComponent(file.path) }

    /// Copies `file` into the folder, and adds a number when `name` is taken. The user sees the file only when it is complete.
    public func publish(_ file: URL, name: String) throws -> StoredFile {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: file, to: temporary)
        for number in 1...10_000 {
            let free = Self.name(name, number)
            // This never replaces a file, also when another transfer takes the name in the same moment.
            do { try FileManager.default.moveItem(at: temporary, to: folder.appendingPathComponent(free)) } catch CocoaError.fileWriteFileExists { continue }
            return StoredFile(path: free)
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static func name(_ name: String, _ number: Int) -> String {
        if number == 1 { return name }
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return "\(name) \(number)" }
        return "\(name[..<dot]) \(number)\(name[dot...])"
    }
}
