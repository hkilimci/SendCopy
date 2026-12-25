import Domain
import Foundation

/// Clipboard content from other devices. The app puts it on the clipboard of the phone when the user wants that.
@MainActor
final class ReceivedClips {
    /// The setting of the user.
    var isWanted: () -> Bool = { false }
    /// iOS gives the clipboard only to the app that the user sees.
    var isAppVisible = false
    var onCopy: (ClipEntry) -> Void = { _ in }
    var groupText = GroupText()

    /// What the user can do with the content now.
    var hint: String { !isWanted() ? "Select it to copy." : isAppVisible ? "It is ready to paste." : "Open SendCopy, and it is ready to paste." }

    /// Call this when the content is in the history.
    func accept(_ entry: ClipEntry) {
        groupText.received(entry.data(.text).map { String(decoding: $0, as: UTF8.self) })
        if isWanted() { onCopy(entry) }
    }
}
