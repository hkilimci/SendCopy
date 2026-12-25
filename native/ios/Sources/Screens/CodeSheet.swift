#if os(iOS)
import CoreImage.CIFilterBuiltins
import Presentation
import SwiftUI

/// The pairing code of the group, for the camera or the keyboard of another device.
struct CodeSheet: View {
    let model: AppModel
    let code: String
    @State private var isCopied = false
    @State private var height: CGFloat = 480
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Text("Pairing Code").font(.headline)
                QRCode(text: code)
                // It cannot be selected, because a normal copy is not marked as private.
                Text(verbatim: code).font(.title3.weight(.semibold)).multilineTextAlignment(.center).accessibilityIdentifier("pairingCode")
                Text("Tap Scan QR Code in Devices on the other device, or enter these words. Then accept it here.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Pair {
                    // The sheet covers the messages of the page.
                    MainButton(isCopied ? "Copied" : "Copy", id: "copyCode", isQuiet: true) {
                        model.history.copyCode(code)
                        isCopied = true
                    }
                    MainButton("Done", id: "closeCode", action: model.devices.hideCode)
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
}

private struct QRCode: View {
    let text: String

    var body: some View {
        if let image {
            Image(uiImage: image).interpolation(.none).resizable().scaledToFit().frame(width: 200, height: 200)
                // A scanner needs dark modules on a light ground, also in the dark appearance.
                .padding(16).background(.white, in: .rect(cornerRadius: 16))
                .accessibilityLabel("QR code").accessibilityIdentifier("qrCode")
        }
    }

    /// One pixel for each module.
    private var image: UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let modules = filter.outputImage else { return nil }
        return CIContext().createCGImage(modules, from: modules.extent).map { UIImage(cgImage: $0) }
    }
}
#endif
