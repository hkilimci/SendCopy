#if os(iOS)
import AVFoundation
import Platform
import Presentation
import SwiftUI
import UIKit

/// Looks for the QR code of another device.
struct ScanSheet: View {
    let devices: DevicesModel
    @Environment(Host.self) private var host
    @State private var camera: CameraState?
    @State private var hasFailed = false

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemGroupedBackground))
                .navigationTitle("Scan QR Code").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { devices.isScanning = false }.accessibilityIdentifier("closeScanner") } }
        }
        .task { camera = await host.askForCamera() }
    }

    @ViewBuilder
    private var content: some View {
        switch camera {
        case _ where hasFailed: Problem(title: "The camera does not work now", text: "Enter the four words instead.")
        case nil: Color.clear
        case .ready:
            CameraPicture(onFound: devices.scanned) { hasFailed = true }
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .bottom) {
                    Text("Point the camera at the QR code of your other device.").font(.subheadline).multilineTextAlignment(.center)
                        .padding(.horizontal, 18).padding(.vertical, 12).background(.regularMaterial, in: .rect(cornerRadius: 14)).padding(24)
                }
        case .refused:
            Problem(title: "SendCopy cannot use the camera", text: "Allow the camera in the settings of iOS, or enter the four words.") {
                MainButton("Open Settings", id: "openSettings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
            }
        case .missing: Problem(title: "There is no camera here", text: "Enter the four words instead.")
        }
    }
}

private struct Problem<Actions: View>: View {
    let title: String
    let text: String
    @ViewBuilder var actions: Actions

    var body: some View {
        ContentUnavailableView { Label(title, systemImage: "camera") } description: { Text(text) } actions: { actions }
            // The button keeps its own identifier.
            .accessibilityElement(children: .contain).accessibilityIdentifier("cameraProblem")
    }
}

extension Problem where Actions == EmptyView {
    init(title: String, text: String) { self.init(title: title, text: text) { EmptyView() } }
}

/// The picture of the camera. It gives the first QR code that it finds.
private struct CameraPicture: UIViewRepresentable {
    let onFound: (String) -> Void
    let onFailure: () -> Void

    func makeUIView(context: Context) -> CameraView { CameraView(onFound: onFound, onFailure: onFailure) }
    func updateUIView(_ view: CameraView, context: Context) {}
    static func dismantleUIView(_ view: CameraView, coordinator: ()) { view.stop() }
}

private final class CameraView: UIView, AVCaptureMetadataOutputObjectsDelegate {
    override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.sendcopy.camera")
    private var onFound: ((String) -> Void)?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationChange: NSKeyValueObservation?

    init(onFound: @escaping (String) -> Void, onFailure: @escaping () -> Void) {
        self.onFound = onFound
        super.init(frame: .zero)
        let preview = layer as! AVCaptureVideoPreviewLayer
        preview.videoGravity = .resizeAspectFill
        preview.session = session
        let output = AVCaptureMetadataOutput()
        guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input), session.canAddOutput(output) else {
            // SwiftUI builds the page now and cannot change it.
            Task { onFailure() }
            return
        }
        session.addInput(input)
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let rotation = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: preview)
        self.rotation = rotation
        rotationChange = rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: .initial) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        run(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Starting and stopping takes a moment and must not stop the app. AVFoundation allows both on another queue.
    private func run(_ isRunning: Bool) {
        nonisolated(unsafe) let session = session
        queue.async { if isRunning { session.startRunning() } else { session.stopRunning() } }
    }

    private func follow() {
        guard let rotation else { return }
        (layer as? AVCaptureVideoPreviewLayer)?.connection?.videoRotationAngle = rotation.videoRotationAngleForHorizonLevelPreview
    }

    func stop() {
        onFound = nil
        run(false)
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard let text = objects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first else { return }
        MainActor.assumeIsolated {
            // The camera sees the same code many times.
            let found = onFound
            stop()
            found?(text)
        }
    }
}
#endif
