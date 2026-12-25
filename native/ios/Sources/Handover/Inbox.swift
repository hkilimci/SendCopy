import Domain
import Foundation

/// Content on its way from another app to SendCopy, in a folder that the share extension and the app
/// have in common. Each share is one folder. Its description is written last, and the folder gets its
/// final name after that, so the app never sees half of it.
public struct Inbox: Sendable {
    private struct Description: Codable {
        struct File: Codable {
            let name: String
            let isImage: Bool
        }
        var text: String?
        var html: String?
        var rtf: Data?
        var files: [File] = []
    }

    private static let descriptionName = "description.json"
    private static let unfinished = "unfinished"
    /// iOS can end the extension at any time. A slow download into it takes less than this.
    private static let patience: TimeInterval = 60 * 60

    private let folder: URL

    public init(_ folder: URL) { self.folder = folder }

    /// One share that is being written.
    public final class Draft {
        private let inbox: Inbox
        private let folder: URL
        private var description = Description()

        fileprivate init(_ inbox: Inbox) throws {
            self.inbox = inbox
            folder = inbox.folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(Inbox.unfinished)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        public var isEmpty: Bool { description.files.isEmpty && description.text == nil }

        public func add(text: String? = nil, html: String? = nil, rtf: Data? = nil) {
            if let text { description.text = [description.text, text].compactMap { $0 }.joined(separator: "\n") }
            if let html { description.html = html }
            if let rtf { description.rtf = rtf }
        }

        /// Copies the file at once. The other app deletes its own copy soon.
        public func add(file: URL, name: String, isImage: Bool) throws {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            // Another app could name a file of ours, and SendCopy would then send its own secrets.
            guard values.isRegularFile == true, values.isSymbolicLink != true, !inbox.isOwn(file) else { throw CocoaError(.fileReadNoPermission) }
            try FileManager.default.copyItem(at: file, to: next)
            description.files.append(.init(name: name, isImage: isImage))
        }

        public func add(data: Data, name: String, isImage: Bool) throws {
            try data.write(to: next)
            description.files.append(.init(name: name, isImage: isImage))
        }

        @discardableResult
        public func finish() throws -> SharedContent {
            try JSONEncoder().encode(description).write(to: folder.appendingPathComponent(Inbox.descriptionName))
            let final = folder.deletingPathExtension()
            try FileManager.default.moveItem(at: folder, to: final)
            return Inbox.content(description, in: final)
        }

        public func discard() { try? FileManager.default.removeItem(at: folder) }

        private var next: URL { folder.appendingPathComponent("\(description.files.count)") }
    }

    public func draft() throws -> Draft { try Draft(self) }

    /// The oldest share that is complete. It stays in the inbox until its folder is deleted, so nothing
    /// is lost when the app ends before the user has answered.
    /// - Parameter names: folders that the app has already taken. It may still be copying them.
    public func next(skipping names: Set<String> = [], now: Date = Date()) -> SharedContent? {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let found = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? [])
            .map { (url: $0, date: (try? $0.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast) }
            .sorted { $0.date < $1.date }
        for (url, date) in found where !names.contains(url.lastPathComponent) {
            if url.pathExtension == Self.unfinished {
                if date + Self.patience < now { try? FileManager.default.removeItem(at: url) }
            } else if let content = read(url) { return content } else { try? FileManager.default.removeItem(at: url) }
        }
        return nil
    }

    private func read(_ share: URL) -> SharedContent? {
        guard let data = try? Data(contentsOf: share.appendingPathComponent(Self.descriptionName)), let description = try? JSONDecoder().decode(Description.self, from: data) else { return nil }
        return Self.content(description, in: share)
    }

    private static func content(_ description: Description, in share: URL) -> SharedContent {
        let files = description.files.enumerated().map { SharedFile(url: share.appendingPathComponent("\($0.offset)"), name: $0.element.name, isImage: $0.element.isImage) }
        return SharedContent(text: description.text, html: description.html, rtf: description.rtf, files: files, folder: share)
    }

    private func isOwn(_ file: URL) -> Bool {
        let path = file.resolvingSymlinksInPath().standardizedFileURL.path
        // The inbox is inside of the common folder of the app and the extension.
        let common = folder.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        return path.hasPrefix(common + "/")
    }
}
