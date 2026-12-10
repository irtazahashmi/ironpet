import AVFoundation
import SwiftUI
import UIKit

/// What the composer needs to know about the camera. Tests replace it, because a simulator has no camera and cannot answer the
/// system's permission prompt.
struct CameraAccess {
    var isAvailable: () -> Bool
    var status: () -> AVAuthorizationStatus
    var requestAccess: () async -> Bool

    static let system = CameraAccess(
        // The simulator can report the camera source as available with no capture device behind it, so both must agree.
        isAvailable: { UIImagePickerController.isSourceTypeAvailable(.camera) && AVCaptureDevice.default(for: .video) != nil },
        status: { AVCaptureDevice.authorizationStatus(for: .video) },
        requestAccess: { await AVCaptureDevice.requestAccess(for: .video) })

    /// The camera the app uses. UI tests launch with `--fake-camera available` or `--fake-camera denied`.
    static var current: CameraAccess {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--fake-camera"), arguments.indices.contains(index + 1) {
            let denied = arguments[index + 1] == "denied"
            return CameraAccess(isAvailable: { true }, status: { denied ? .denied : .authorized }, requestAccess: { !denied })
        }
        #endif
        return .system
    }

    /// True when the camera may open now. The first call asks the system for access, which shows its prompt once. False when the
    /// user refused, now or before, or when the device restricts the camera.
    func canOpen() async -> Bool {
        switch status() {
        case .authorized: return true
        case .notDetermined: return await requestAccess()
        default: return false
        }
    }
}

/// The rows of the composer's attach menu, in the order it shows them. File shows only for an agent that reads files, and Take Photo
/// only where a camera exists.
enum AttachMenuRow: Equatable {
    case photo, file, takePhoto

    static func rows(canAttachFiles: Bool, camera: CameraAccess) -> [AttachMenuRow] {
        [.photo] + (canAttachFiles ? [.file] : []) + (camera.isAvailable() ? [.takePhoto] : [])
    }
}

/// The system camera, full screen. `onCapture` gets the picture the user confirmed, and `onCancel` runs when they leave.
struct CameraPicker: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = ["public.image"]
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onCapture(image) } else { parent.onCancel() }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.onCancel() }
    }
}
