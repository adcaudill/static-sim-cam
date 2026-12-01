// Fake AVFoundation objects. AVFoundation offers no public initialisers for
// these, so they are subclasses allocated without -init. Every accessor apps
// are known to use is overridden so uninitialised superclass state is never
// read, and -dealloc skips AVFoundation's teardown (see SSCInstallFakeDealloc).

#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SSCDevice : AVCaptureDevice
/// "back" or "front" — the SSCFrameStore position this device shows.
@property (nonatomic, readonly) NSString *storePosition;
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

/// The fixed back/front fake devices (process-lifetime singletons).
SSCDevice *SSCDeviceForPosition(AVCaptureDevicePosition position);
NSArray<SSCDevice *> *SSCAllDevices(void);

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
