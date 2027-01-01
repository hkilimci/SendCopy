import Platform
import Screens
import SwiftUI

@main
struct SendCopyApp: App {
    // Shortcuts and scenes must use one connection and one owner of the device keys.
    static let host = Host()
    var body: some Scene { WindowGroup { RootView(host: Self.host) } }
}
