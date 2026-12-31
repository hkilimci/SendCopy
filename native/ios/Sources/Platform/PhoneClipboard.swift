#if os(iOS)
import Domain
import Foundation
import Presentation
import Session
import Sharing
import UIKit
import UniformTypeIdentifiers

/// The clipboard of the phone. iOS asks the user before it gives content of another app, but not for its types and its number.
public struct PhoneClipboard: Clipboard {
    /// Marks what SendCopy wrote, because the number of the clipboard starts again with the phone.
    private static let own = "com.sendcopy.copied"
    private static let seen = "clipboardSeen"

    private let files: any PhoneFiles
    private let intake: Intake
    private let pasteboard: UIPasteboard
    private let saved: UserDefaults

    public init(files: any PhoneFiles, intake: Intake, pasteboard: UIPasteboard = .general, saved: UserDefaults = .standard) {
        self.files = files
        self.intake = intake
        self.pasteboard = pasteboard
        self.saved = saved
    }

    public var hasNew: Bool { pasteboard.changeCount != saved.object(forKey: Self.seen) as? Int && !pasteboard.contains(pasteboardTypes: [Self.own]) }
    public func skipNew() { saved.set(pasteboard.changeCount, forKey: Self.seen) }

    public func readNew() async -> SharedContent? {
        guard hasNew else { return nil }
        // The question of iOS interrupts the app, and the app looks again when it returns.
        skipNew()
        // Copied files also have an address.
        let isText = pasteboard.hasStrings || pasteboard.hasURLs
        guard isText, !pasteboard.hasImages, !pasteboard.contains(pasteboardTypes: [UTType.fileURL.identifier] + SharedItems.privateTypes) else { return nil }
        return await intake.pasted(pasteboard.itemProviders)
    }

    public func writePrivate(_ text: String) {
        pasteboard.setItems([[UTType.utf8PlainText.identifier: text, Self.own: Data([1]), SharedItems.concealed: Data([1])]])
        skipNew()
    }

    public func write(_ entry: ClipEntry) throws {
        defer { skipNew() }
        if entry.files.isEmpty {
            // The other formats are data, because UIKit would otherwise convert them.
            pasteboard.setItems([Dictionary(uniqueKeysWithValues: entry.parts.map { part -> (String, Any) in
                switch part.format {
                case .text: (UTType.utf8PlainText.identifier, String(decoding: part.data, as: UTF8.self))
                case .rtf: (UTType.rtf.identifier, part.data)
                case .html: (UTType.html.identifier, part.data)
                case .png: (UTType.png.identifier, part.data)
                }
            } + [(Self.own, Data([1]))])])
        } else {
            pasteboard.setItemProviders(try entry.files.map {
                let url = files.url(of: $0)
                guard FileManager.default.fileExists(atPath: url.path), let provider = NSItemProvider(contentsOf: url) else { throw SessionError("\($0.name) is no longer in Files.") }
                provider.suggestedName = url.deletingPathExtension().lastPathComponent
                return provider
            }, localOnly: false, expirationDate: nil)
        }
    }
}
#endif
