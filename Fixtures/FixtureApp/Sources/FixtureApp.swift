@preconcurrency import AVFoundation
import CoreImage
import ImageIO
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
            PreviewView(camera: camera)
                .ignoresSafeArea()
                .accessibilityIdentifier("preview")
            VStack(alignment: .leading, spacing: 4) {
                Text("device: \(camera.deviceName)").accessibilityIdentifier("device")
                Text("frames: \(camera.frameCount)").accessibilityIdentifier("frames")
                Text("center: \(camera.centerHex)").accessibilityIdentifier("center")
                Text("code: \(camera.currentCode)").accessibilityIdentifier("code")
            }
            .font(.system(.footnote, design: .monospaced))
            .padding(8)
            .background(.black.opacity(0.6))
            .foregroundStyle(.white)
        }
        .task {
            camera.start()
            // Machine-readable status for e2e tests:
            //   $(xcrun simctl get_app_container <udid> dev.staticsimcam.Fixture data)/tmp/status.json
            while !Task.isCancelled {
                camera.writeStatus()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}

struct PreviewView: UIViewRepresentable {
    let camera: Camera

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspect
        camera.previewLayer = view.previewLayer
        return view
    }

    func updateUIView(_ uiView: LayerView, context: Context) {}
}

@Observable
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                    AVCaptureMetadataOutputObjectsDelegate, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let photoOutput = AVCapturePhotoOutput()
    var photo = "-"
    var photoRaw = "-"
    var photoTopLeft = "-"
    var photoEvents: [String] = []
    private var photoRequested = false
    var deviceName = "none"
    var frameCount = 0
    var centerHex = "-"
    var code = "-"
    var pixelFormat = "-"
    var wiringError = ""
    private var codeSeenAt = Date.distantPast
    weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var device: AVCaptureDevice?
    // Rotation coordinators: one without a layer (capture angle), one for the preview layer.
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var layerCoordinator: AVCaptureDevice.RotationCoordinator?
    private var observations: [NSKeyValueObservation] = []
    var rotationCapture = "-"
    var rotationPreview = "-"
    var rotationPreviewLayer = "-"
    var zoom = "-"
    var zoomUpdates = 0
    var ramping = false
    var deviceInfo: [String: String] = [:]
    var photoInfo: [String: String] = [:]

    private let queue = DispatchQueue(label: "fixture.camera")

    var currentCode: String { Date().timeIntervalSince(codeSeenAt) < 1 ? code : "-" }

    func writeStatus() {
        let status: [String: Any] = [
            // A code not reported for 1 s has left the frame.
            "device": deviceName, "frames": frameCount, "center": centerHex,
            "code": currentCode,
            "pixelFormat": pixelFormat, "wiringError": wiringError,
            "photo": photo, "photoEvents": photoEvents.joined(separator: ","),
            "photoRaw": photoRaw, "photoTopLeft": photoTopLeft,
            "running": session.isRunning,
            // Launch arguments and FIXTURE_ECHO, to check `launch -- <args>` and `--env`.
            "launchArgs": CommandLine.arguments.dropFirst().joined(separator: "|"),
            "echoEnv": ProcessInfo.processInfo.environment["FIXTURE_ECHO"] ?? "",
            "rotationCapture": rotationCapture, "rotationPreview": rotationPreview,
            "rotationPreviewLayer": rotationPreviewLayer,
            "zoom": zoom, "zoomUpdates": "\(zoomUpdates)", "ramping": "\(ramping)",
        ].merging(deviceInfo, uniquingKeysWith: { a, _ in a }).merging(photoInfo, uniquingKeysWith: { a, _ in a })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("status.json")
        if let data = try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func start() {
        let env = ProcessInfo.processInfo.environment
        // FIXTURE_POSITION=front discovers the front camera via a discovery session;
        // FIXTURE_DEVICE_TYPE=triple|dualWide|dual|ultraWide|telephoto asks for that back camera.
        let device: AVCaptureDevice?
        let types: [String: AVCaptureDevice.DeviceType] = [
            "triple": .builtInTripleCamera, "dualWide": .builtInDualWideCamera, "dual": .builtInDualCamera,
            "ultraWide": .builtInUltraWideCamera, "telephoto": .builtInTelephotoCamera]
        if let name = env["FIXTURE_DEVICE_TYPE"], let type = types[name] {
            device = AVCaptureDevice.default(type, for: .video, position: .back)
        } else if env["FIXTURE_POSITION"] == "front" {
            device = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video,
                                                      position: .front).devices.first
        } else {
            device = AVCaptureDevice.default(for: .video)
        }
        guard let device else {
            deviceName = "none (no AVCaptureDevice)"
            return
        }
        deviceName = device.localizedName
        self.device = device
        describe(device)
        observeRotation(device)
        observeZoom(device)
        // FIXTURE_WIRING=manual wires the graph by hand, as VisionCamera and
        // multi-output apps do: inputs/outputs without automatic connections,
        // then AVCaptureConnection(inputPorts:output:) + addConnection.
        let manual = ProcessInfo.processInfo.environment["FIXTURE_WIRING"] == "manual"
        queue.async { [self] in
            session.beginConfiguration()
            var cameraInput: AVCaptureDeviceInput?
            if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                if manual { session.addInputWithNoConnections(input) } else { session.addInput(input) }
                cameraInput = input
            }
            func add(_ output: AVCaptureOutput, port mediaType: AVMediaType) {
                guard session.canAddOutput(output) else { return }
                guard manual else { session.addOutput(output); return }
                session.addOutputWithNoConnections(output)
                guard let port = cameraInput?.ports.first(where: { $0.mediaType == mediaType }) else {
                    wiringError = "no \(mediaType.rawValue) port on input"
                    return
                }
                let connection = AVCaptureConnection(inputPorts: [port], output: output)
                if session.canAddConnection(connection) {
                    session.addConnection(connection)
                } else {
                    wiringError = "cannot add \(mediaType.rawValue) connection"
                }
            }
            let video = AVCaptureVideoDataOutput()
            // FIXTURE_PIXEL_FORMAT=420f|420v|default exercises the YCbCr paths.
            switch ProcessInfo.processInfo.environment["FIXTURE_PIXEL_FORMAT"] {
            case "420f": video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            case "420v": video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String:
                                                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            case "default": break
            default: video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            }
            video.setSampleBufferDelegate(self, queue: queue)
            add(video, port: .video)

            let metadata = AVCaptureMetadataOutput()
            add(metadata, port: .metadataObject)
            metadata.setMetadataObjectsDelegate(self, queue: .main)
            metadata.metadataObjectTypes = metadata.availableMetadataObjectTypes

            add(photoOutput, port: .video)
            photoOutput.maxPhotoQualityPrioritization = .speed
            session.commitConfiguration()
            session.startRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let hex = Self.centerHex(pb)
        let format = CVPixelBufferGetPixelFormatType(pb)
        DispatchQueue.main.async { [self] in
            if ProcessInfo.processInfo.environment["FIXTURE_CAPTURE_PHOTO"] == "1", !photoRequested {
                photoRequested = true
                let settings = AVCapturePhotoSettings()
                settings.photoQualityPrioritization = .speed
                // FIXTURE_PHOTO_ROTATION=90|180|270 sets the photo connection's angle.
                // FIXTURE_PHOTO_ROTATION=coordinator uses the rotation coordinator's capture angle.
                let rotation = ProcessInfo.processInfo.environment["FIXTURE_PHOTO_ROTATION"]
                let angle = rotation == "coordinator" ? coordinator.map { Double($0.videoRotationAngleForHorizonLevelCapture) }
                                                      : rotation.flatMap(Double.init)
                if let angle, let connection = photoOutput.connection(with: .video) {
                    connection.videoRotationAngle = angle
                }
                photoOutput.capturePhoto(with: settings, delegate: self)
            }
            frameCount += 1
            centerHex = hex
            pixelFormat = Self.fourCC(format)
        }
    }

    private static let ciContext = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])

    /// Centre pixel as #RRGGBB, for any pixel format (YCbCr is converted by Core Image).
    static func centerHex(_ pb: CVPixelBuffer) -> String {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let image = CIImage(cvPixelBuffer: pb)
        var rgba = [UInt8](repeating: 0, count: 4)
        ciContext.render(image, toBitmap: &rgba, rowBytes: 4,
                         bounds: CGRect(x: w / 2, y: h / 2, width: 1, height: 1),
                         format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return String(format: "#%02X%02X%02X", rgba[0], rgba[1], rgba[2])
    }

    static func fourCC(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: photo delegate (records the callback sequence)

    private func photoEvent(_ name: String) {
        DispatchQueue.main.async { [self] in photoEvents.append(name) }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willBeginCaptureFor settings: AVCaptureResolvedPhotoSettings) {
        photoEvent("begin")
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor settings: AVCaptureResolvedPhotoSettings) {
        photoEvent("will")
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor settings: AVCaptureResolvedPhotoSettings) {
        photoEvent("did")
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        photoEvent("processed")
        // Oriented: what a viewer that honours EXIF shows. Raw: the stored pixels.
        guard error == nil, let data = photo.fileDataRepresentation(),
              let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            DispatchQueue.main.async { [self] in self.photo = "error: \(error?.localizedDescription ?? "no data")" }
            return
        }
        var rgba = [UInt8](repeating: 0, count: 4)
        let e = image.extent
        Self.ciContext.render(image, toBitmap: &rgba, rowBytes: 4,
                              bounds: CGRect(x: e.midX, y: e.midY, width: 1, height: 1),
                              format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let summary = String(format: "%dx%d #%02X%02X%02X", Int(e.width), Int(e.height), rgba[0], rgba[1], rgba[2])
        // Top-left of the oriented image (Core Image is y-up), a few pixels in.
        Self.ciContext.render(image, toBitmap: &rgba, rowBytes: 4,
                              bounds: CGRect(x: e.minX + 4, y: e.maxY - 5, width: 1, height: 1),
                              format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let topLeft = String(format: "#%02X%02X%02X", rgba[0], rgba[1], rgba[2])
        var raw = "?"
        var info: [String: String] = [:]
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
            let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
            let exif = props[kCGImagePropertyOrientation] as? Int ?? 1
            raw = "\(w)x\(h) exif \(exif)"
            let exifDict = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
            info = [
                "photoDateTimeOriginal": exifDict[kCGImagePropertyExifDateTimeOriginal] as? String ?? "",
                "photoOffsetTimeOriginal": exifDict[kCGImagePropertyExifOffsetTimeOriginal] as? String ?? "",
                "photoLensModel": exifDict[kCGImagePropertyExifLensModel] as? String ?? "",
                "photoMakerNote": "\(props[kCGImagePropertyMakerAppleDictionary] != nil)",
                "photoGPSLatitude": gps.flatMap { $0[kCGImagePropertyGPSLatitude] }.map { "\($0)" } ?? "",
            ]
        }
        let sourceType = photo.sourceDeviceType?.rawValue ?? ""
        DispatchQueue.main.async { [self] in
            self.photoInfo = info.merging(["photoSourceDeviceType": sourceType], uniquingKeysWith: { a, _ in a })
            self.photo = summary
            self.photoRaw = raw
            self.photoTopLeft = topLeft
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        photoEvent("finished")
    }

    // MARK: device properties, rotation, zoom

    private func describe(_ device: AVCaptureDevice) {
        deviceInfo = [
            "deviceType": device.deviceType.rawValue,
            "virtual": "\(device.isVirtualDevice)",
            "constituents": device.constituentDevices.map(\.deviceType.rawValue).joined(separator: ","),
            "switchOver": device.virtualDeviceSwitchOverVideoZoomFactors.map { "\($0)" }.joined(separator: ","),
            "zoomRange": "\(device.minAvailableVideoZoomFactor)-\(device.maxAvailableVideoZoomFactor)",
        ]
    }

    private func observeRotation(_ device: AVCaptureDevice) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        self.coordinator = coordinator
        observations.append(coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial]) {
            [weak self] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelCapture
            DispatchQueue.main.async { self?.rotationCapture = "\(Int(angle))" }
        })
        rotationPreview = "\(Int(coordinator.videoRotationAngleForHorizonLevelPreview))"
        if let previewLayer {
            let layerCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
            self.layerCoordinator = layerCoordinator
            observations.append(layerCoordinator.observe(\.videoRotationAngleForHorizonLevelPreview,
                                                         options: [.initial]) { [weak self] c, _ in
                let angle = c.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async { self?.rotationPreviewLayer = "\(Int(angle))" }
            })
        }
    }

    /// FIXTURE_ZOOM=<factor> sets the zoom; FIXTURE_ZOOM_RAMP=<factor> ramps to it.
    private func observeZoom(_ device: AVCaptureDevice) {
        observations.append(device.observe(\.videoZoomFactor, options: [.initial]) { [weak self] d, _ in
            let factor = d.videoZoomFactor
            DispatchQueue.main.async {
                self?.zoom = "\(factor)"
                self?.zoomUpdates += 1
            }
        })
        observations.append(device.observe(\.isRampingVideoZoom, options: [.initial]) { [weak self] d, _ in
            let ramping = d.isRampingVideoZoom
            DispatchQueue.main.async { self?.ramping = ramping }
        })
        let env = ProcessInfo.processInfo.environment
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if let factor = env["FIXTURE_ZOOM"].flatMap(Double.init) {
            device.videoZoomFactor = factor
        }
        if let factor = env["FIXTURE_ZOOM_RAMP"].flatMap(Double.init) {
            device.ramp(toVideoZoomFactor: factor, withRate: 4)
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        if let first = objects.first as? AVMetadataMachineReadableCodeObject {
            code = "\(first.type.rawValue):\(first.stringValue ?? "")"
            codeSeenAt = Date()
        }
    }
}
