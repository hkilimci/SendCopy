#if os(iOS)
import Domain
import Foundation
import Handover
import UniformTypeIdentifiers

/// Reads what another app offers: the items of the share sheet and of the paste button.
@MainActor
public enum SharedItems {
    /// The folder that the share extension and the app have in common. Its name is in the Info.plist of both.
    nonisolated public static func inbox() throws -> Inbox {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "SendCopyAppGroup") as? String,
              let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { throw CocoaError(.fileNoSuchFile) }
        var inbox = folder.appendingPathComponent("inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        // Shared content waits here unencrypted, so it must not reach a backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? inbox.setResourceValues(values)
        return Inbox(inbox)
    }

    /// Text formats become one text, and everything else becomes a file. Returns false when an item could not be read.
    public static func add(_ providers: [NSItemProvider], to draft: Inbox.Draft) async -> Bool {
        var isComplete = true
        for provider in providers where !(await add(provider, to: draft)) { isComplete = false }
        return isComplete
    }

    private static func add(_ provider: NSItemProvider, to draft: Inbox.Draft) async -> Bool {
        func has(_ type: UTType) -> Bool { provider.hasItemConformingToTypeIdentifier(type.identifier) }
        // A picture often comes with its address. The picture is what the user means.
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        // Copied text often comes with a private format of its app, which is no file.
        let isText = !has(.fileURL) && types.contains { textTypes.contains($0) }
        let content = types.first { isText ? $0.conforms(to: .image) : isFile($0) }
        if let content { return await addFile(provider, content, to: draft) }
        // Finder and Files offer a file only as its address.
        if has(.fileURL) { return await addFile(provider, .item, to: draft) }
        // The address of a web page.
        if has(.url), !has(.plainText), let url = await load(provider, .url), let text = String(data: url, encoding: .utf8) {
            draft.add(text: text)
            return true
        }
        guard let text = await loadText(provider) else { return false }
        draft.add(text: text, html: await load(provider, .html).map { String(decoding: $0, as: UTF8.self) }, rtf: await load(provider, .rtf))
        return true
    }

    nonisolated private static let textTypes: Set<UTType> = [.plainText, .utf8PlainText, .utf16PlainText, .text, .html, .rtf, .flatRTFD, .webArchive]

    /// Files with text, such as a source file, have a name. Selected text does not.
    nonisolated private static func isFile(_ type: UTType) -> Bool {
        if type.conforms(to: .url) || textTypes.contains(type) { return false }
        return type.conforms(to: .data) || type.conforms(to: .package)
    }

    private static func loadText(_ provider: NSItemProvider) async -> String? {
        guard provider.canLoadObject(ofClass: NSString.self) else { return nil }
        let text = await withCheckedContinuation { done in _ = provider.loadObject(ofClass: NSString.self) { text, _ in done.resume(returning: text as? String) } }
        if let text { return text }
        // iOS 26 fails to create the text of a share sheet that way, but it gives the text itself.
        return await withCheckedContinuation { done in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) { item, _ in
                done.resume(returning: item as? String ?? (item as? Data).flatMap { String(data: $0, encoding: .utf8) })
            }
        }
    }

    private static func loadFileName(_ provider: NSItemProvider) async -> String? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
        return await withCheckedContinuation { done in _ = provider.loadObject(ofClass: NSURL.self) { url, _ in done.resume(returning: (url as? URL)?.lastPathComponent) } }
    }

    private static func load(_ provider: NSItemProvider, _ type: UTType) async -> Data? {
        guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { return nil }
        return await withCheckedContinuation { done in _ = provider.loadDataRepresentation(for: type) { data, _ in done.resume(returning: data) } }
    }

    private static func addFile(_ provider: NSItemProvider, _ type: UTType, to draft: Inbox.Draft) async -> Bool {
        // Without a suggestion, the copy of iOS has a general name such as "PDF document". The address has the real one.
        let original = provider.suggestedName == nil ? await loadFileName(provider) : nil
        return await withCheckedContinuation { done in
            // iOS deletes its copy after this block, so the block copies it.
            nonisolated(unsafe) let draft = draft
            let suggested = provider.suggestedName ?? original
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                guard let url else { return done.resume(returning: false) }
                do {
                    try draft.add(file: url, name: name(url, suggested, type), isImage: type.conforms(to: .image))
                    done.resume(returning: true)
                } catch { done.resume(returning: false) }
            }
        }
    }

    /// The name that the other app suggests has no extension.
    nonisolated private static func name(_ url: URL, _ suggested: String?, _ type: UTType) -> String {
        guard let suggested, !suggested.isEmpty else { return url.lastPathComponent }
        let ending = url.pathExtension.isEmpty ? type.preferredFilenameExtension ?? "" : url.pathExtension
        return ending.isEmpty || suggested.lowercased().hasSuffix(".\(ending.lowercased())") ? suggested : "\(suggested).\(ending)"
    }
}
#endif
