#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "SSCLog.h"

/// -init replacements are plain C functions; declare init-family ownership
/// so ARC treats `self` as consumed and the result as +1, like a real -init.
#define SSC_INIT_RESULT __attribute__((ns_returns_retained)) id
#define SSC_INIT_SELF __attribute__((ns_consumed)) id

/// Replaces -[cls sel]. If the method is inherited, the replacement is added
/// to `cls` itself so the superclass implementation is left untouched.
/// `*orig` receives the implementation that was in effect for `cls`.
static inline BOOL SSCSwizzleInstance(Class cls, SEL sel, IMP replacement, IMP *orig) {
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        SSCLogError(@"cannot hook missing -[%@ %@]", cls, NSStringFromSelector(sel));
        return NO;
    }
    IMP previous = method_getImplementation(m);
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) {
        previous = method_setImplementation(m, replacement);
    }
    if (orig) *orig = previous;
    return YES;
}

static inline BOOL SSCSwizzleClass(Class cls, SEL sel, IMP replacement, IMP *orig) {
    return cls ? SSCSwizzleInstance(object_getClass(cls), sel, replacement, orig) : NO;
}
