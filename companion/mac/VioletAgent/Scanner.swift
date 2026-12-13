// Reads the phone's pairing code with the Mac's camera.
import AVFoundation
import SwiftUI
import Vision

final class ScannerController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    var onCode: (Invitation) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }
    private let queue = DispatchQueue(label: "scanner")
    private var active = false
    private var generation = UUID()
    private var found = false
    private var lastLook = Date.distantPast

    func start() {
        active = true
        let request = UUID()
        generation = request
        queue.async { self.found = false }
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async {
                guard self.active, self.generation == request else { return }
                guard ok else { return self.onError("Allow the camera for Violet Agent in System Settings › Privacy") }
                self.configure()
            }
        }
    }

    private func configure() {
        let kinds: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: kinds, mediaType: .video, position: .unspecified).devices
        guard let device = AVCaptureDevice.default(for: .video) ?? devices.first,
              let input = try? AVCaptureDeviceInput(device: device) else {
            return onError("No camera found. Connect one, or use an iPhone as a Continuity Camera.")
        }
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        session.sessionPreset = .high
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            return onError("This camera is unavailable. Close other camera apps and try again, or scan the Mac’s code with your phone.")
        }
        session.addInput(input)
        let out = AVCaptureVideoDataOutput()
        out.setSampleBufferDelegate(self, queue: queue)
        out.alwaysDiscardsLateVideoFrames = true
        guard session.canAddOutput(out) else {
            session.commitConfiguration()
            return onError("The camera couldn’t start. Try again, or scan the Mac’s code with your phone.")
        }
        session.addOutput(out)
        session.commitConfiguration()
        queue.async { self.session.startRunning() }
    }

    func stop() {
        active = false
        generation = UUID()
        queue.async { self.session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !found, Date().timeIntervalSince(lastLook) > 0.15, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        lastLook = Date()
        let req = VNDetectBarcodesRequest()
        req.symbologies = [.qr]
        try? VNImageRequestHandler(cvPixelBuffer: pixels, options: [:]).perform([req])
        for r in req.results ?? [] {
            if let code = r.payloadStringValue, let invitation = Invitation(code), !invitation.fromMac {
                found = true
                DispatchQueue.main.async {
                    if self.active { self.onCode(invitation) }
                }
                return
            }
        }
    }
}

struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        v.layer = layer
        v.wantsLayer = true
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct ScannerView: View {
    @ObservedObject var host: HostModel
    let onCancel: () -> Void
    @State private var controller = ScannerController()
    @State private var error: String?

    var body: some View {
        VStack(spacing: 18) {
            Text("Show your Violet’s code to the camera")
                .font(Violet.display(26)).foregroundStyle(Violet.ink)
                .multilineTextAlignment(.center)
            ZStack {
                CameraPreview(session: controller.session)
                    .clipShape(RoundedRectangle(cornerRadius: Violet.card))
                RoundedRectangle(cornerRadius: Violet.card)
                    .strokeBorder(.white.opacity(0.8), lineWidth: 1)
                    .shadow(color: .black.opacity(0.65), radius: 2)
                    .padding(30)
                if host.pairingConnecting {
                    ProgressView {
                        Text("Connecting…").font(Violet.text(12)).foregroundStyle(Violet.ink)
                    }
                    .padding(12)
                    .background(Violet.raised, in: RoundedRectangle(cornerRadius: Violet.card))
                } else if let error = host.pairingError ?? error {
                    Text(error)
                        .font(Violet.text(12))
                        .foregroundStyle(Violet.ink)
                        .multilineTextAlignment(.center)
                        .padding(12)
                        .background(Violet.raised, in: RoundedRectangle(cornerRadius: Violet.card))
                        .padding(.horizontal, 8)
                }
            }
            .frame(width: 236, height: 236)
            if !host.pairingConnecting && (host.pairingError != nil || error != nil) {
                Button("Try again", action: retry).buttonStyle(Pill(kind: .dark))
                    .accessibilityIdentifier("pairing.camera_retry")
            }
            Button("Cancel", action: onCancel)
                .buttonStyle(Pill())
                .keyboardShortcut(.cancelAction)
        }
        .onAppear { retry() }
        .onDisappear { controller.stop(); host.cancelScanning() }
    }

    private func retry() {
        error = nil
        controller.stop()
        guard host.beginScanning() else { return }
        // A retry gets its own capture session. Late frames from the retired
        // camera cannot satisfy the new attempt or race its configuration.
        let next = ScannerController()
        controller = next
        next.onCode = { [weak next, weak host] invitation in
            next?.stop()
            host?.pair(invitation)
        }
        next.onError = { [binding = $error] message in binding.wrappedValue = message }
        next.start()
    }
}
