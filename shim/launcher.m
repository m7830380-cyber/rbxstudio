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
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;
typedef int (*studio_entry_fn)(int, char **, char **, char **);
static studio_entry_fn g_entry;
static char **g_apple;

void rbx_launcher_log(const char *fmt, ...) {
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
            char dir[1024];
            snprintf(dir, sizeof dir, "%s/Documents", home);
            mkdir(dir, 0755);
            snprintf(alt, sizeof alt, "%s/Documents/RobloxStudioPort.log", home);
            fd = open(alt, O_WRONLY | O_CREAT | O_APPEND, 0644);
        }
    }
    if (fd >= 0) { write(fd, buf, n); close(fd); }
    if (isatty(STDERR_FILENO)) write(STDERR_FILENO, buf, n);
}
#define say rbx_launcher_log

static void *load(NSString *path) {
    void *h = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!h) {
        say("launcher: dlopen %s failed: %s", path.fileSystemRepresentation, dlerror());
        exit(70);
    }
    say("launcher: loaded %s", path.lastPathComponent.UTF8String);
    return h;
}

#include <malloc/malloc.h>
#include <mach/mach.h>
// Which image each allocator entry point resolves to, globally and from Studio's own image.
// On macOS Studio is the main executable, so its weak operator new/delete override every image's;
// as a dlopened dylib that coalescing may differ, and mixed allocators corrupt the heap.
static void report_allocators(void *core) {
    static const char *names[] = { "_Znwm", "_ZdlPv", "_Znam", "_ZdaPv", "_ZnwmRKSt9nothrow_t",
                                   "_ZnwmSt11align_val_t", "malloc", "free", "realloc", "calloc" };
    for (size_t i = 0; i < sizeof names / sizeof *names; i++) {
        void *g = dlsym(RTLD_DEFAULT, names[i]), *c = dlsym(core, names[i]);
        Dl_info dg = {0}, dc = {0};
        if (g) dladdr(g, &dg);
        if (c) dladdr(c, &dc);
        say("alloc %s: global=%p (%s) core=%p (%s)", names[i], g, dg.dli_fname ? dg.dli_fname : "-",
            c, dc.dli_fname ? dc.dli_fname : "-");
    }
    vm_address_t *zones = NULL; unsigned nz = 0;
    if (malloc_get_all_zones(mach_task_self(), NULL, &zones, &nz) == KERN_SUCCESS)
        for (unsigned i = 0; i < nz; i++) {
            malloc_zone_t *z = (malloc_zone_t *)zones[i];
            say("malloc zone %u: %s", i, z && z->zone_name ? z->zone_name : "?");
        }
}

// No-op crash reporter (see port.py patch_crash_reporter). Studio calls it as obj->impl->vfunc(...);
// slot 5 (+0x28) returns a std::string through x8, so it hands back an empty (all-zero) one.
struct rbx_str24 { long a, b, c; };
static long reporter_nop(void) { return 0; }
static struct rbx_str24 reporter_nop_str(void) { return (struct rbx_str24){0, 0, 0}; }
static void *g_reporter_vtbl[128];
static struct { void **vtbl; long pad[31]; } g_reporter_impl;
static struct { void **vtbl; void *impl; long pad[30]; } g_reporter;

static void install_crash_reporter(const struct mach_header *hdr) {
    long long slot = [[NSBundle.mainBundle objectForInfoDictionaryKey:@"RbxCrashSlot"] longLongValue];
    if (slot <= 0) return;
    for (size_t i = 0; i < sizeof g_reporter_vtbl / sizeof *g_reporter_vtbl; i++)
        g_reporter_vtbl[i] = (void *)reporter_nop;
    g_reporter_vtbl[5] = (void *)reporter_nop_str;
    g_reporter_impl.vtbl = g_reporter_vtbl;
    g_reporter.vtbl = g_reporter_vtbl;
    g_reporter.impl = &g_reporter_impl;
    *(void **)((char *)hdr + slot) = &g_reporter;
    say("launcher: no-op crash reporter at slot 0x%llx", slot);
}

extern void rbx_install_launcher_hook(void);
extern const char *rbx_selected_place_path(void);
static void *g_qios;

static int studio_main(int argc, char **argv) {
    void (*notify_started)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "rbxport_notify_studio_started");
    if (notify_started) notify_started();
    if (g_qios) {
        void (*install_ctrl)(void) = (void (*)(void))dlsym(g_qios, "rbx_install_mobile_controls_delayed");
        if (install_ctrl) install_ctrl();
    }
    const char *place = rbx_selected_place_path();
    int eff_argc = argc;
    char **eff_argv = argv;
    char **custom_argv = NULL;
    if (place && *place) {
        BOOL has_local = NO;
        for (int i = 1; i < argc; i++) {
            if (argv[i] && strcmp(argv[i], "-localPlaceFile") == 0) { has_local = YES; break; }
        }
        if (!has_local) {
            custom_argv = calloc((size_t)argc + 3, sizeof(char *));
            if (custom_argv) {
                for (int i = 0; i < argc; i++) custom_argv[i] = argv[i];
                custom_argv[argc] = (char *)"-localPlaceFile";
                custom_argv[argc + 1] = strdup(place);
                custom_argv[argc + 2] = NULL;
                eff_argc = argc + 2;
                eff_argv = custom_argv;
                say("launcher: opening imported place %s", place);
            }
        }
    }
    say("launcher: entering Studio main (argc=%d, QT_SCALE_FACTOR=%s, MOBILE_CONTROLS=%s)",
        eff_argc, getenv("QT_SCALE_FACTOR") ?: "-", getenv("RBXPORT_MOBILE_CONTROLS") ?: "-");
    int r = g_entry(eff_argc, eff_argv, environ, g_apple);
    if (custom_argv) {
        free(custom_argv[argc + 1]);
        free(custom_argv);
    }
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
        g_qios = qios;
        void *core = load([dir stringByAppendingPathComponent:@"RobloxStudioCore"]);
        report_allocators(core);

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
        install_crash_reporter(hdr);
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
    rbx_install_launcher_hook();
    say("launcher: starting UIApplicationMain");
    return run(argc, argv);
}
