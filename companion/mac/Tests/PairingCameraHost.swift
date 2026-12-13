import AVFoundation
import CoreImage
import SwiftUI

@main
enum PairingCameraHost {
    // Use software-rendered frames, no capture device or camera approval required.
    static func frame(_ string: String) -> CVPixelBuffer {
        let qr = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(string.utf8)])!
            .outputImage!.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let width = Int(qr.extent.width) + 96
        var pixels: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, width, kCVPixelFormatType_32BGRA, nil, &pixels)
        precondition(status == kCVReturnSuccess)
        let padded = qr.transformed(by: CGAffineTransform(translationX: 48, y: 48))
            .composited(over: CIImage(color: .white))
        CIContext(options: [.useSoftwareRenderer: true]).render(padded, to: pixels!)
        return pixels!
    }

    @MainActor static func main() {
        let view = CameraPreview.View()
        let first = AVCaptureSession(), retry = AVCaptureSession()
        view.display(first)
        precondition(view.preview.session === first)
        view.display(retry)
        view.display(retry)
        precondition(view.preview.session === retry)
        CameraPreview.dismantleNSView(view, coordinator: ())
        precondition(view.preview.session == nil)

        let key = Data(repeating: 7, count: 32)
        let mac = Invitation.macCode(relay: "https://example.test", macKey: key,
                                     secret: Data(repeating: 9, count: 32), name: "Test")
        let phone = mac.replacingOccurrences(of: "&o=m", with: "")
        precondition(PairingCamera.decode(frame(phone))?.phoneKey == key)
        precondition(PairingCamera.decode(frame(mac)) == nil)
        precondition(PairingCamera.decode(frame("Unrelated QR code")) == nil)
        print("PairingCameraHost: ok")
    }
}
