import Platform
import Screens
import SwiftUI

@main
struct SendCopyApp: App {
    @State private var host = Host()
    var body: some Scene { WindowGroup { RootView(host: host) } }
}
