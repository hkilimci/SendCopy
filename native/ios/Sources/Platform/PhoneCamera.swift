#if os(iOS)
import AVFoundation

/// What the camera can do for SendCopy.
public enum CameraState: Sendable {
    case ready, refused, missing

    /// Asks the user for the camera when iOS has not asked yet.
    public static func ask() async -> CameraState {
        // A device without a camera needs no question.
        if AVCaptureDevice.default(for: .video) == nil { return .missing }
        return await AVCaptureDevice.requestAccess(for: .video) ? .ready : .refused
    }
}
#endif
