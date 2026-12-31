#if os(iOS)
import Domain
import Presentation
import SwiftUI

/// Adds a device to the group: a QR code for its camera, or the words for its keyboard.
struct CodeSheet: View {
    let model: AppModel
    @State private var isCopied = false
    @State private var height: CGFloat = 560
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Text("Add a Device").font(.headline)
                // The sheet covers the messages of the page.
                if let message = model.activity.message { Text(verbatim: message.text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                // The device that typed the words needs an answer, and that happens here.
                if let meeting = model.meetings.current(.join) { box { MeetingCard(meeting: meeting, model: model.meetings) } } else {
                    ForEach(model.meetings.requests) { request in box { RequestCard(request: request, model: model.meetings) } }
                    code
                }
            }
            .padding(24).frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color(.systemGroupedBackground))
        // Very large text needs the whole screen, and more.
        .presentationDetents(size.isAccessibilitySize ? [.large] : [.height(height)])
    }

    @ViewBuilder
    private var code: some View {
        let code = model.meetings.groupCode
        if let code {
            QRCode(text: code.qr)
            // It cannot be selected, because a normal copy is not marked as private.
            Text(verbatim: code.words).font(.title3.weight(.semibold)).multilineTextAlignment(.center).accessibilityIdentifier("groupWords")
        } else { ProgressView().frame(width: QRCode.side, height: QRCode.side) }
        Text("Scan this with SendCopy on the new device, and it joins at once. Without a camera, enter the four words there. The new device then shows a number that you type here.")
            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        Pair {
            MainButton(isCopied ? "Copied" : "Copy Words", id: "copyCode", isQuiet: true) {
                guard let code else { return }
                model.history.copyCode(code.words)
                isCopied = true
            }
            .disabled(code == nil)
            MainButton("Done", id: "closeCode", action: model.meetings.hideGroup)
        }
    }

    private func box(@ViewBuilder _ content: () -> some View) -> some View {
        content().padding(.horizontal, 16).padding(.vertical, 10).background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
    }
}
#endif
