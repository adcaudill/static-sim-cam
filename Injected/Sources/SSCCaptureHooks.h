#import <Foundation/Foundation.h>

/// Installs the AVFoundation hooks. Idempotent and safe to call on every
/// image load (AVFoundation may be loaded lazily by RN/Flutter apps).
void SSCInstallCaptureHooks(void);
