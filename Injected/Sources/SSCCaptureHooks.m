// SSCCaptureHooks — the AVFoundation surface. THIS IS THE SPIKE.
//
// The simulator's capture stack is a stub (no AVCaptureDevice at all on iOS
// 26+), so the whole capture graph has to be faked at the public API
// boundary. Frames come from SSCFrameStore; nothing here touches a real
// camera. See docs/design.md for the plan and prior art.
//
// Spike order (each step verified on iOS 27 with Fixtures/FixtureApp):
//
//  1. Device discovery
//     +[AVCaptureDevice defaultDeviceWithMediaType:], +devicesWithMediaType:,
//     AVCaptureDeviceDiscoverySession -devices, +deviceWithUniqueID:.
//     Vend fake back + front devices (runtime subclasses of AVCaptureDevice;
//     answer the capability getters apps probe: formats, activeFormat, zoom,
//     focus/exposure/torch support, lockForConfiguration:).
//     Known crash: AVCaptureDeviceFormat -figCaptureSourceVideoFormat must
//     return NULL on the fake format.
//
//  2. Input + session
//     -[AVCaptureDeviceInput initWithDevice:error:] must not reach the real
//     initializer with a fake device. AVCaptureSession canAddInput:/addInput:,
//     canAddOutput:/addOutput:, startRunning/stopRunning/isRunning, and the
//     DidStartRunning/DidStopRunning notifications.
//
//  3. AVCaptureVideoDataOutput
//     On startRunning, deliver CMSampleBuffers wrapping the store's
//     CVPixelBuffer at 30 fps (fresh PTS each time) to the delegate on its
//     queue. Honour alwaysDiscardsLateVideoFrames. Rebuild the format
//     description when SSCFrameStoreDidChangeNotification fires.
//
//  4. AVCaptureVideoPreviewLayer
//     Static frames need no display link: set `contents` once on
//     setSession:/startRunning and again on SSCFrameStoreDidChangeNotification,
//     honouring videoGravity.
//
//  5. AVCaptureMetadataOutput
//     For code sources the payload and symbology are known — emit exact
//     AVMetadataMachineReadableCodeObjects. For image sources, run
//     VNDetectBarcodesRequest once per config change.
//
//  6. AVCapturePhotoOutput  (hardest: AVCapturePhoto has no public init)
//     capturePhotoWithSettings:delegate: → synthesise the delegate sequence
//     with JPEG/HEIF data from the current frame.
//
//  7. UIImagePickerController (.camera)  — optional, lowest priority.
//
// Reference behaviour (read, don't copy): tddworks/baguette
// Injected/VirtualCamera, huyhunhngc/simulator-camera Inject/,
// mkemalgokce/fauxcam Guest/, dautovri/SimulatorCamera SimulatorInjection/.

#import "SSCCaptureHooks.h"
#import "SSCLog.h"

void SSCInstallCaptureHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SSCLog(@"capture hooks not implemented yet (spike pending)");
    });
}
