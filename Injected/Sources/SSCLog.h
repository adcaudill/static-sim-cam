// Logs go to the unified log under subsystem "static-sim-cam":
//   xcrun simctl spawn booted log stream --predicate 'subsystem == "static-sim-cam"'

#import <Foundation/Foundation.h>
#import <os/log.h>

static inline os_log_t SSCLogHandle(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("static-sim-cam", "inject"); });
    return log;
}

#define SSCLog(fmt, ...) \
    os_log(SSCLogHandle(), "%{public}@", [NSString stringWithFormat:fmt, ##__VA_ARGS__])
#define SSCLogError(fmt, ...) \
    os_log_error(SSCLogHandle(), "%{public}@", [NSString stringWithFormat:fmt, ##__VA_ARGS__])
