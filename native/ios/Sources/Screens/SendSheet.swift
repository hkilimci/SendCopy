#if os(iOS)
import Presentation
import SwiftUI
import UIKit

/// Asks for the device when something waits to be sent. One tap on a device sends.
struct SendSheet: View {
    let model: AppModel
    @ScaledMetric private var width = 96

    var body: some View {
        NavigationStack {
            ScrollView {
                if let question = model.send.state {
                    VStack(spacing: 24) {
                        UserText(question.title).font(.title3.weight(.semibold))
                        // The sheet covers the messages of the page.
                        if let message = model.activity.message { Text(verbatim: message.text).font(.subheadline).foregroundStyle(.secondary) }
                        if !question.peers.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: min(width, 220)), spacing: 12, alignment: .top)], spacing: 16) { ForEach(question.peers) { device($0) } }
                        }
                        if let hint = question.hint { Text(hint).foregroundStyle(.secondary) }
                        if question.canUseCode {
                            MainButton("Use a One-Time Code", id: "useCode", isQuiet: true) {
                                model.section = .transfers
                                model.send.sendByCode()
                            }
                        }
                    }
                    .multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Send To").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: model.send.cancel).accessibilityIdentifier("cancelSend") } }
        }
        // On an iPad the sheet is in the middle, and half of its height would cut off the last button.
        .presentationDetents(UIDevice.current.userInterfaceIdiom == .pad ? [.large] : [.medium, .large])
    }

    private func device(_ peer: PeerRow) -> some View {
        Button { model.send.send(to: peer.id) } label: {
            VStack(spacing: 6) {
                DeviceIcon(peer: peer, size: 68)
                UserText(peer.name).font(.footnote).foregroundStyle(Color.primary)
                if !peer.isOnline { Text("Offline").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(8).frame(maxWidth: .infinity)
        }
        .disabled(!peer.isOnline).accessibilityIdentifier("sendTo")
    }
}
#endif
