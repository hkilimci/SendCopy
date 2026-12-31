#if os(iOS)
import CoreImage.CIFilterBuiltins
import Domain
import Presentation
import SwiftUI

/// What the user has to do while this device meets another one.
struct MeetingCard: View {
    let meeting: MeetingUi
    @Bindable var model: MeetingModel

    var body: some View {
        RowStack {
            HStack(spacing: 12) {
                if meeting.task == .wait { ProgressView() }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: meeting.title).font(.headline).accessibilityIdentifier("meetingTitle")
                    if let detail = meeting.detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            switch meeting.task {
            case .wait: cancel("Cancel")
            case .read(let number):
                Digits(number).accessibilityIdentifier("meetingNumber")
                cancel("Cancel")
            case .type:
                TextField("Six digits", text: $model.numberInput, prompt: Text("123 456")).keyboardType(.numberPad).font(.title2).monospacedDigit().multilineTextAlignment(.center)
                    .onSubmit(model.enterNumber).padding(.horizontal, 12).frame(minHeight: 52).background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10)).accessibilityIdentifier("numberInput")
                Pair {
                    cancel("Cancel")
                    MainButton("Continue", id: "enterNumber", action: model.enterNumber).disabled(!model.canContinue)
                }
            case .confirm:
                Pair {
                    cancel("No")
                    MainButton("Yes", id: "confirmNumber", action: model.confirmNumber)
                }
            }
        }
    }

    @ViewBuilder
    private func cancel(_ title: String) -> some View { if meeting.canCancel { MainButton(title, id: "cancelMeeting", isQuiet: true, action: model.cancel) } }
}

/// A device that typed the words of the group.
struct RequestCard: View {
    let request: JoinRequest
    let model: MeetingModel

    var body: some View {
        RowStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("A new device wants to join your group").font(.headline)
                Text("Open this only if you are adding a device now.").font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Pair {
                MainButton("Decline", id: "declineJoin", isQuiet: true) { model.decline(request.id) }
                MainButton("Open", id: "openJoin") { model.open(request.id) }
            }
        }
    }
}

/// Six digits to read out or to type on another device.
struct Digits: View {
    let text: String
    @ScaledMetric(relativeTo: .largeTitle) private var size = 52

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text).font(.system(size: size, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.2).frame(maxWidth: .infinity)
            // Otherwise VoiceOver reads two large numbers.
            .accessibilityLabel(text.filter(\.isNumber).map(String.init).joined(separator: " "))
    }
}

struct QRCode: View {
    static let side: CGFloat = 220
    let text: String

    var body: some View {
        if let image {
            Image(uiImage: image).interpolation(.none).resizable().scaledToFit().frame(width: Self.side, height: Self.side)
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
