// libStaticSimCam.dylib entry point. Loaded into simulator apps via
// DYLD_INSERT_LIBRARIES, either per-launch (`static-sim-cam launch`, using
// SIMCTL_CHILD_*) or simulator-wide (`static-sim-cam arm`, via launchctl).

#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import "SSCCaptureHooks.h"
#import "SSCFrameStore.h"
#import "SSCLog.h"

#if !TARGET_OS_SIMULATOR
#error "libStaticSimCam is for the iOS Simulator only"
#endif

/// When armed simulator-wide, every process launchd starts inherits the
/// dylib. Only act inside user-installed apps; skip system daemons and app
/// extensions. STATIC_SIM_CAM_FORCE=1 overrides (e.g. for test runners).
static BOOL SSCShouldActivate(void) {
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    if (env[@"STATIC_SIM_CAM_DISABLE"]) return NO;
    if (env[@"STATIC_SIM_CAM_FORCE"]) return YES;

    char path[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return NO;
    return strstr(path, "/Containers/Bundle/Application/") != NULL && strstr(path, ".appex/") == NULL;
}

static void SSCImageAdded(const struct mach_header *mh, intptr_t slide) {
    SSCInstallCaptureHooks();
}

__attribute__((constructor))
static void SSCInjectInit(void) {
    if (!SSCShouldActivate()) return;
    SSCLog(@"loaded into pid %d (%@)", getpid(), NSProcessInfo.processInfo.processName);
    [[SSCFrameStore shared] start];
    SSCInstallCaptureHooks();
    // Re-run on later image loads so lazily-loaded AVFoundation is covered.
    _dyld_register_func_for_add_image(SSCImageAdded);
}
