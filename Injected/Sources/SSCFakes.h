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

@interface SSCConnection : AVCaptureConnection
/// Resolves the device lazily: an output's session may gain its input after
/// the output was added.
@property (nonatomic, copy, nullable) SSCDevice * _Nullable (^deviceProvider)(void);
@end

@interface SSCCodeObject : AVMetadataMachineReadableCodeObject
@end

/// The fixed back/front fake devices (process-lifetime singletons).
SSCDevice *SSCDeviceForPosition(AVCaptureDevicePosition position);
NSArray<SSCDevice *> *SSCAllDevices(void);

SSCDeviceInput *SSCMakeDeviceInput(SSCDevice *device);
SSCConnection *SSCMakeConnection(AVMediaType mediaType, AVCaptureOutput * _Nullable output,
                                 AVCaptureVideoPreviewLayer * _Nullable layer);
SSCCodeObject *SSCMakeCodeObject(NSString *type, NSString *value, CGRect bounds,
                                 NSArray<NSValue *> *corners, CMTime time);

/// Routes the fakes' -dealloc straight to NSObject. Call once before use.
void SSCInstallFakeDealloc(void);

/// Makes instances of `cls` (an AVFoundation subclass allocated without
/// -init) dealloc through NSObject, skipping AVFoundation's teardown.
void SSCUseNSObjectDealloc(Class cls);

NS_ASSUME_NONNULL_END
