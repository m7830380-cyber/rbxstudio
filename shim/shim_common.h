// Shared runtime for the generated RbxShimCore framework.
// Deliberately Foundation-free: generated stubs reuse macOS class names that iOS headers may declare.
#pragma once
#import <objc/runtime.h>
#import <objc/NSObject.h>
@class NSString;

__attribute__((visibility("hidden"))) void shim_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
__attribute__((visibility("hidden"))) BOOL shim_resolve(Class cls, SEL sel, BOOL meta);

// Log the first call of a stubbed C function.
#define SHIM_ONCE(name) do { static int _once; if (!_once) { _once = 1; shim_log("stub fn %s", name); } } while (0)

// Body for every generated stand-in ObjC class: any unknown message adds a nil-returning IMP.
#define SHIM_CLASS_BODY \
    + (BOOL)resolveInstanceMethod:(SEL)s { return shim_resolve(self, s, NO); } \
    + (BOOL)resolveClassMethod:(SEL)s { return shim_resolve(self, s, YES); }
