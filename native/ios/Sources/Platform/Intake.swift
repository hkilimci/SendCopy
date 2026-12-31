#if os(iOS)
import CoreTransferable
import Domain
import Foundation
import Handover
import Sharing
import UniformTypeIdentifiers

/// Private copies of what the user pastes or picks. iOS ends the permission to read the originals soon.
public struct Intake: Sendable {
    public static let pasteTypes: [UTType] = [.image, .html, .rtf, .plainText, .url]

    private let inbox: Inbox

    /// The folder is not the one of the share extension: iOS may empty it, and it starts empty.
    public init(_ folder: URL = .temporaryDirectory.appending(path: "handover/picked")) {
        try? FileManager.default.removeItem(at: folder)
        inbox = Inbox(folder)
    }

    /// Nil when SendCopy cannot read the content.
    @MainActor
    public func pasted(_ providers: [NSItemProvider]) async -> SharedContent? {
        // Nothing of it is read.
        if SharedItems.isPrivate(providers) { return SharedContent(isSensitive: true) }
        guard let draft = try? inbox.draft() else { return nil }
        _ = await SharedItems.add(providers, to: draft)
        return finish(draft)
    }

    /// Files of the file picker. A file in iCloud is downloaded first.
    public func picked(_ urls: [URL]) async throws -> SharedContent {
        try await Task.detached { [inbox] in
            let draft = try inbox.draft()
            do {
                for url in urls {
                    let isOpen = url.startAccessingSecurityScopedResource()
                    defer { if isOpen { url.stopAccessingSecurityScopedResource() } }
                    var problem: NSError?
                    var result = Result<Void, any Error>.success(())
                    NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &problem) { readable in
                        let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
                        result = Result { try draft.add(file: readable, name: url.lastPathComponent, isImage: isImage) }
                    }
                    if let problem { throw problem }
                    try result.get()
                }
                return try draft.finish()
            } catch {
                draft.discard()
                throw error
            }
        }.value
    }

    /// Pictures and videos of the photo picker.
    public func picked(_ media: [PickedMedia]) throws -> SharedContent {
        defer { for item in media { item.discard() } }
        let draft = try inbox.draft()
        for item in media { try draft.add(file: item.url, name: item.url.lastPathComponent, isImage: item.isImage) }
        return finish(draft) ?? SharedContent()
    }

    private func finish(_ draft: Inbox.Draft) -> SharedContent? {
        if !draft.isEmpty, let content = try? draft.finish() { return content }
        draft.discard()
        return nil
    }
}

/// A picture or video, exactly as it is in the photo library.
public struct PickedMedia: Transferable, Sendable {
    let url: URL
    let folder: URL
    let isImage: Bool

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try PickedMedia($0, isImage: true) }
        FileRepresentation(importedContentType: .movie) { try PickedMedia($0, isImage: false) }
    }

    private init(_ received: ReceivedTransferredFile, isImage: Bool) throws {
        folder = .temporaryDirectory.appending(path: "media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appending(path: received.file.lastPathComponent)
        self.isImage = isImage
        do { try FileManager.default.copyItem(at: received.file, to: url) } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Deletes this private copy.
    public func discard() { try? FileManager.default.removeItem(at: folder) }
}
#endif
