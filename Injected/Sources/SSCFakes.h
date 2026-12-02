// Fake AVFoundation objects. AVFoundation offers no public initialisers for
// these, so they are subclasses allocated without -init. Every accessor apps
// are known to use is overridden so uninitialised superclass state is never
// read, and -dealloc skips AVFoundation's teardown (see SSCInstallFakeDealloc).

#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SSCDevice : AVCaptureDevice
/// "back" or "front" — the SSCFrameStore position this device shows.
@property (nonatomic, readonly) NSString *storePosition;
/// wide | ultrawide | tele, or triple | dualWide | dual for virtual devices.
@property (nonatomic, readonly) NSString *lens;
/// The lens capturing at the current zoom: the device's own lens, a virtual
/// device's constituent, or "front".
@property (nonatomic, readonly) NSString *activeLens;
@end

@interface SSCDeviceFormat : AVCaptureDeviceFormat
@end

@interface SSCFrameRateRange : AVFrameRateRange
@end

@interface SSCDeviceInput : AVCaptureDeviceInput
@end

/// A port of an SSCDeviceInput (video or metadata object). Apps that wire sessions by
/// hand (addInputWithNoConnections + AVCaptureConnection(inputPorts:output:))
/// read it from `input.ports`.
@interface SSCInputPort : AVCaptureInputPort
@end

@interface SSCConnection : AVCaptureConnection
/// Resolves the device lazily: an output's session may gain its input after
/// the output was added.
@property (nonatomic, copy, nullable) SSCDevice * _Nullable (^deviceProvider)(void);
/// Ports of a manually built connection (AVCaptureConnection(inputPorts:...)).
@property (nonatomic, copy, nullable) NSArray<AVCaptureInputPort *> *ports;
/// For automatic connections: the session's current camera port, resolved lazily.
@property (nonatomic, copy, nullable) NSArray<AVCaptureInputPort *> * (^portsProvider)(void);
@property (nonatomic, readonly, nullable) AVCaptureVideoPreviewLayer *layer;
@property (nonatomic, readonly) AVMediaType mediaType;  // private on AVCaptureConnection
@end

@interface SSCCodeObject : AVMetadataMachineReadableCodeObject
@end

/// Optics of a lens (wide, ultrawide, tele, front), for device properties and
/// photo EXIF. Typical of a recent iPhone; they only need to be plausible.
typedef struct {
    float aperture;     // f-number
    float focalLength;  // mm
    int focal35mm;      // 35 mm equivalent
} SSCOptics;
SSCOptics SSCOpticsForLens(NSString *lens);

/// The back wide / front fake devices (process-lifetime singletons).
SSCDevice *SSCDeviceForPosition(AVCaptureDevicePosition position);
/// The back device for a lens (wide, ultrawide, tele, triple, dualWide, dual).
SSCDevice *SSCDeviceForLens(NSString *lens);
/// The devices the current config exposes: back wide first, then any other
/// lenses and their virtual device, then front.
NSArray<SSCDevice *> *SSCAllDevices(void);
/// A visible device of `type` at `position` (any position if unspecified), or nil.
SSCDevice * _Nullable SSCDeviceWithType(AVCaptureDeviceType type, AVCaptureDevicePosition position);

SSCDeviceInput *SSCMakeDeviceInput(SSCDevice *device);
/// The fake input's port for `mediaType` (video or metadataObject), or nil if
/// `input` is not one of ours.
SSCInputPort * _Nullable SSCPortForInput(AVCaptureInput *input, AVMediaType mediaType);
SSCConnection *SSCMakeConnection(AVMediaType mediaType, AVCaptureOutput * _Nullable output,
                                 AVCaptureVideoPreviewLayer * _Nullable layer);
SSCCodeObject *SSCMakeCodeObject(NSString *type, NSString *value, CGRect bounds,
                                 NSArray<NSValue *> *corners, CMTime time);

/// Routes the fakes' -dealloc straight to NSObject. Call once before use.
void SSCInstallFakeDealloc(void);

/// Makes instances of `cls` (an AVFoundation subclass allocated without
/// -init) dealloc through NSObject, skipping AVFoundation's teardown.
void SSCUseNSObjectDealloc(Class cls);

/// For -init replacements that return a fake instead of `obj`: `obj` was
/// allocated but never initialised, so AVFoundation's -dealloc would crash on
/// it when ARC releases it. This re-classes it to an ivar-less subclass whose
/// -dealloc goes through NSObject (same instance size, so it is memory-safe).
void SSCDiscardUninitialized(id obj);

NS_ASSUME_NONNULL_END
