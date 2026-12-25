import MonitorKit
import SwiftUI

@main
struct MonitorApp: App {
    @State private var model = MonitorModel(store: MacConnectionStore())

    var body: some Scene {
        Window("SendCopy Monitor", id: "monitor") {
            RootView(model: model).frame(minWidth: 940, minHeight: 600)
        }
        .defaultSize(width: 1200, height: 800)
    }
}
