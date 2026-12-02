// Session helpers shared between hook modules.

#import <AVFoundation/AVFoundation.h>
#import "SSCFakes.h"

NS_ASSUME_NONNULL_BEGIN

/// The virtual session an output was added to, if any.
AVCaptureSession * _Nullable SSCOwnerSession(id output);
/// The fake camera feeding `session`, if it has one as an input.
SSCDevice * _Nullable SSCSessionDevice(AVCaptureSession * _Nullable session);
BOOL SSCSessionIsRunning(AVCaptureSession * _Nullable session);

/// Installs AVCapturePhotoOutput hooks (SSCPhotoOutput.m).
void SSCInstallPhotoHooks(void);
/// Installs the AVCaptureDeviceRotationCoordinator hook (SSCRotation.m).
void SSCInstallRotationHooks(void);

NS_ASSUME_NONNULL_END
