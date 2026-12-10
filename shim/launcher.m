// Process entry of the iOS build. The Mac Studio executable becomes RobloxStudioCore (a dylib, see
// port.py exe_to_dylib) so that Qt's UIKit plugin can own startup:
//
//   1. load Frameworks/libqios.dylib (Qt's iOS platform plugin, registers itself as "ios")
//   2. load RobloxStudioCore, which runs Studio's static initializers
//   3. qt_main_wrapper -> UIApplicationMain -> app delegate -> Studio's main() on Qt's stack
//
// RBXPORT_DIRECT=1 (in /var/mobile/Documents/rbxport.env) skips UIKit and calls Studio's main
// directly, for use with QT_QPA_PLATFORM=offscreen.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <os/log.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern char **environ;
typedef int (*studio_entry_fn)(int, char **, char **, char **);
static studio_entry_fn g_entry;
static char **g_apple;

static void say(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf - 1, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof buf - 2) n = sizeof buf - 2;
    buf[n++] = '\n';
    os_log(OS_LOG_DEFAULT, "rbxport %{public}.*s", n - 1, buf);
    const char *path = getenv("RBXPORT_LOG");
    int fd = open(path ? path : "/var/mobile/Documents/RobloxStudioPort.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        // sandboxed (container) install: fall back to the app's own Documents
        char alt[1024];
        const char *home = getenv("HOME");
        if (home) {
            snprintf(alt, sizeof alt, "%s/Documents/RobloxStudioPort.log", home);
            fd = open(alt, O_WRONLY | O_CREAT | O_APPEND, 0644);
        }
    }
    if (fd >= 0) { write(fd, buf, n); close(fd); }
    if (isatty(STDERR_FILENO)) write(STDERR_FILENO, buf, n);
}

static void *load(NSString *path) {
    void *h = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        say("launcher: dlopen %s failed: %s", path.fileSystemRepresentation, dlerror());
        exit(70);
    }
    say("launcher: loaded %s", path.lastPathComponent.UTF8String);
    return h;
}

static int studio_main(int argc, char **argv) {
    say("launcher: entering Studio main (argc=%d)", argc);
    int r = g_entry(argc, argv, environ, g_apple);
    say("launcher: Studio main returned %d", r);
    return r;
}

int main(int argc, char **argv, char **envp, char **apple) {
    (void)envp;
    g_apple = apple;
    void *qios;
    @autoreleasepool {
        NSBundle *b = NSBundle.mainBundle;
        NSString *dir = b.bundlePath;
        long long off = [[b objectForInfoDictionaryKey:@"RbxEntryOffset"] longLongValue];
        say("==== launcher pid=%d bundle=%s entryoff=0x%llx", getpid(), dir.fileSystemRepresentation, off);
        if (off <= 0) {
            say("launcher: RbxEntryOffset missing from Info.plist");
            return 70;
        }
        qios = load([dir stringByAppendingPathComponent:@"Frameworks/libqios.dylib"]);
        load([dir stringByAppendingPathComponent:@"RobloxStudioCore"]);

        const struct mach_header *hdr = NULL;
        for (uint32_t i = 0; i < _dyld_image_count(); i++) {
            const char *n = _dyld_get_image_name(i);
            size_t l = n ? strlen(n) : 0;
            if (l >= 17 && strcmp(n + l - 17, "/RobloxStudioCore") == 0) {
                hdr = _dyld_get_image_header(i);
                break;
            }
        }
        if (!hdr) {
            say("launcher: RobloxStudioCore image not found after dlopen");
            return 70;
        }
        g_entry = (studio_entry_fn)((const char *)hdr + off);
    }

    const char *direct = getenv("RBXPORT_DIRECT");
    if (direct && *direct == '1') {
        say("launcher: RBXPORT_DIRECT set, skipping UIKit");
        return studio_main(argc, argv);
    }
    void (*set_main)(int (*)(int, char **)) = (void (*)(int (*)(int, char **)))dlsym(qios, "rbx_qios_set_user_main");
    int (*run)(int, char **) = (int (*)(int, char **))dlsym(qios, "rbx_qios_run");
    if (!set_main || !run) {
        say("launcher: libqios.dylib lacks rbx_qios_* entry points");
        return 70;
    }
    set_main(studio_main);
    say("launcher: starting UIApplicationMain");
    return run(argc, argv);
}
