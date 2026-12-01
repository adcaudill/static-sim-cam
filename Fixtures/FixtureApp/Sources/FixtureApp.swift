@preconcurrency import AVFoundation
import SwiftUI

/// A deliberately ordinary camera app: discovers the default video device,
/// shows a preview layer, samples frames from AVCaptureVideoDataOutput and
/// decodes codes via AVCaptureMetadataOutput. The status text is what e2e
/// tests read (it is also exposed via accessibility identifiers).
@main
struct FixtureApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @State private var camera = Camera()

    var body: some View {
        ZStack(alignment: .bottom) {
            PreviewView(session: camera.session)
                .ignoresSafeArea()
                .accessibilityIdentifier("preview")
            VStack(alignment: .leading, spacing: 4) {
                Text("device: \(camera.deviceName)").accessibilityIdentifier("device")
                Text("frames: \(camera.frameCount)").accessibilityIdentifier("frames")
                Text("center: \(camera.centerHex)").accessibilityIdentifier("center")
                Text("code: \(camera.code)").accessibilityIdentifier("code")
            }
            .font(.system(.footnote, design: .monospaced))
            .padding(8)
            .background(.black.opacity(0.6))
            .foregroundStyle(.white)
        }
        .task { camera.start() }
    }
}

struct PreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: LayerView, context: Context) {}
}

@Observable
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                    AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    var deviceName = "none"
    var frameCount = 0
    var centerHex = "-"
    var code = "-"

    private let queue = DispatchQueue(label: "fixture.camera")

    func start() {
        guard let device = AVCaptureDevice.default(for: .video) else {
            deviceName = "none (no AVCaptureDevice)"
            return
        }
        deviceName = device.localizedName
        queue.async { [self] in
            session.beginConfiguration()
            if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                session.addInput(input)
            }
            let video = AVCaptureVideoDataOutput()
            video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            video.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(video) { session.addOutput(video) }

            let metadata = AVCaptureMetadataOutput()
            if session.canAddOutput(metadata) {
                session.addOutput(metadata)
                metadata.setMetadataObjectsDelegate(self, queue: .main)
                metadata.metadataObjectTypes = metadata.availableMetadataObjectTypes
            }
            session.commitConfiguration()
            session.startRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let row = CVPixelBufferGetBytesPerRow(pb)
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let p = base + (h / 2) * row + (w / 2) * 4  // BGRA
        let hex = String(format: "#%02X%02X%02X", p[2], p[1], p[0])
        DispatchQueue.main.async { [self] in
            frameCount += 1
            centerHex = hex
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        if let first = objects.first as? AVMetadataMachineReadableCodeObject {
            code = "\(first.type.rawValue):\(first.stringValue ?? "")"
        }
    }
}
