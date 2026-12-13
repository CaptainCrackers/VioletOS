import AVFoundation
import SwiftUI
import Vision

enum PairingCamera {
    static func decode(_ pixels: CVPixelBuffer) -> Invitation? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        do {
            try VNImageRequestHandler(cvPixelBuffer: pixels, options: [:]).perform([request])
        } catch { return nil }
        for result in request.results ?? [] {
            if let payload = result.payloadStringValue, let invitation = Invitation(payload), !invitation.fromMac {
                return invitation
            }
        }
        return nil
    }
}

struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    final class View: NSView {
        let preview = AVCaptureVideoPreviewLayer()

        // SwiftUI reuses the view when the scanner replaces its controller on
        // first appearance and retry. Never leave it showing the retired session.
        func display(_ session: AVCaptureSession) {
            if preview.session !== session { preview.session = session }
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.preview.videoGravity = .resizeAspectFill
        view.layer = view.preview
        view.wantsLayer = true
        view.display(session)
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        view.display(session)
    }

    static func dismantleNSView(_ view: View, coordinator: ()) {
        view.preview.session = nil
    }
}
