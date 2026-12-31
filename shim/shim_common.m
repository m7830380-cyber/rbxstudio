// Logging, message-absorbing stub classes and process boot for the ported Studio.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "shim_common.h"
#include <objc/message.h>
#include <CommonCrypto/CommonDigest.h>
#include <execinfo.h>
#include <fcntl.h>
#include <os/lock.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/utsname.h>

static int g_logfd = -1;
static char g_diag_head[8][256];
static _Atomic int g_diag_head_count;
static char g_diag_tail[16][256];
static _Atomic int g_diag_tail_count;

static void diag_store(char dst[256], const char *buf, int n) {
    int len = n < 255 ? n : 255;
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) len--;
    memcpy(dst, buf, (size_t)len);
    dst[len] = '\0';
}

static void diag_capture(const char *buf, int n) {
    if (!buf || n <= 0) return;
    if (!strstr(buf, "device ") && !strstr(buf, "supportsFamily") && !strstr(buf, "supportsFeatureSet") &&
        !strstr(buf, "newLibraryWith") && !strstr(buf, "metallib") && !strstr(buf, "render pipeline") &&
        !strstr(buf, "throw ") && !strstr(buf, "NSAlert") && !strstr(buf, "MTL") && !strstr(buf, "setLayer:") &&
        !strstr(buf, "CAMetalLayer"))
        return;
    int h = atomic_load(&g_diag_head_count);
    if (h < 8) {
        int idx = atomic_fetch_add(&g_diag_head_count, 1);
        if (idx >= 0 && idx < 8) { diag_store(g_diag_head[idx], buf, n); return; }
    }
    int t = atomic_fetch_add(&g_diag_tail_count, 1);
    if (t >= 0) diag_store(g_diag_tail[t & 15], buf, n);
}

void shim_log(const char *fmt, ...) {
    char buf[2048];
    va_list ap; va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf - 2, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof buf - 2) n = sizeof buf - 2;
    buf[n++] = '\n';
    diag_capture(buf, n);
    if (g_logfd >= 0) write(g_logfd, buf, n);
    if (g_logfd != STDERR_FILENO) write(STDERR_FILENO, buf, n);
}

static id shim_nil_imp(id self, SEL _cmd, ...) { return nil; }
static id shim_self_imp(id self, SEL _cmd, ...) { return self; }

BOOL shim_resolve(Class cls, SEL sel, BOOL meta) {
    Class target = meta ? object_getClass((id)cls) : cls;
    const char *name = sel_getName(sel);
    BOOL is_init = !meta && strncmp(name, "init", 4) == 0 &&
        (name[4] == '\0' || name[4] == ':' || (name[4] >= 'A' && name[4] <= 'Z'));
    class_addMethod(target, sel, (IMP)(is_init ? shim_self_imp : shim_nil_imp), "@@:");
    shim_log("stub msg %c[%s %s]", meta ? '+' : '-', class_getName(cls), name);
    return YES;
}

#include <dlfcn.h>
#include <sys/ucontext.h>
#include <mach-o/dyld.h>

static void crash_addr(const char *tag, uintptr_t a) {
    char buf[512]; Dl_info di; int n;
    if (a && dladdr((void *)a, &di) && di.dli_fname) {
        const char *b = strrchr(di.dli_fname, '/'); b = b ? b + 1 : di.dli_fname;
        n = snprintf(buf, sizeof buf, "%s=0x%lx %s+0x%lx %s\n", tag, (unsigned long)a, b,
                     (unsigned long)(a - (uintptr_t)di.dli_fbase), di.dli_sname ? di.dli_sname : "");
    } else n = snprintf(buf, sizeof buf, "%s=0x%lx\n", tag, (unsigned long)a);
    if (g_logfd >= 0) write(g_logfd, buf, n);
    if (g_logfd != STDERR_FILENO) write(STDERR_FILENO, buf, n);
}

static void crash_handler(int sig, siginfo_t *si, void *uc_) {
    char hdr[64];
    int n = snprintf(hdr, sizeof hdr, "\n=== fatal signal %d code %d ===\n", sig, si ? si->si_code : 0);
    if (g_logfd >= 0) write(g_logfd, hdr, n);
    if (g_logfd != STDERR_FILENO) write(STDERR_FILENO, hdr, n);
    if (si) crash_addr("fault", (uintptr_t)si->si_addr);
#if defined(__arm64__)
    ucontext_t *uc = uc_;
    if (uc && uc->uc_mcontext) {
        _STRUCT_ARM_THREAD_STATE64 *ts = &uc->uc_mcontext->__ss;
        crash_addr("pc", (uintptr_t)__darwin_arm_thread_state64_get_pc(*ts));
        crash_addr("lr", (uintptr_t)__darwin_arm_thread_state64_get_lr(*ts));
        crash_addr("sp", (uintptr_t)__darwin_arm_thread_state64_get_sp(*ts));
        char tag[8];
        for (int i = 0; i < 29; i++) { snprintf(tag, sizeof tag, "x%d", i); crash_addr(tag, ts->__x[i]); }
        crash_addr("fp", (uintptr_t)__darwin_arm_thread_state64_get_fp(*ts));
        // Walk the frame-pointer chain of the faulting thread (backtrace() may not get this far).
        uintptr_t fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(*ts);
        uintptr_t sp0 = (uintptr_t)__darwin_arm_thread_state64_get_sp(*ts);
        for (int i = 0; i < 64 && fp && !(fp & 7) && fp >= sp0 && fp < sp0 + (64u << 20); i++) {
            uintptr_t *f = (uintptr_t *)fp;
            uintptr_t ret = f[1] & 0x0000000fffffffffull;
            if (!ret) break;
            crash_addr("fr", ret);
            if (f[0] <= fp) break;
            fp = f[0];
        }
    }
#endif
    void *frames[128];
    int count = backtrace(frames, 128);
    for (int i = 0; i < count; i++) crash_addr("bt", (uintptr_t)frames[i]);
    signal(sig, SIG_DFL);
    raise(sig);
}

static void exception_handler(NSException *e) {
    shim_log("uncaught %s: %s", e.name.UTF8String, e.reason.UTF8String);
    for (NSString *s in e.callStackSymbols) shim_log("  %s", s.UTF8String);
}

static void load_env_file(const char *path) {
    FILE *f = fopen(path, "r");
    if (!f) return;
    char line[1024];
    while (fgets(line, sizeof line, f)) {
        line[strcspn(line, "\r\n")] = 0;
        if (!line[0] || line[0] == '#') continue;
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = 0;
        setenv(line, eq + 1, 1);
        shim_log("env %s=%s", line, eq + 1);
    }
    fclose(f);
}

static int open_port_log(void) {
    const char *logpath = getenv("RBXPORT_LOG");
    if (logpath && *logpath) {
        int fd = open(logpath, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) return fd;
    }
    int fd = open("/var/mobile/Documents/RobloxStudioPort.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) return fd;
    const char *home = getenv("HOME");
    if (home && *home) {
        char dir[1024], alt[1024];
        snprintf(dir, sizeof dir, "%s/Documents", home);
        mkdir(dir, 0755);
        snprintf(alt, sizeof alt, "%s/Documents/RobloxStudioPort.log", home);
        fd = open(alt, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (fd >= 0) return fd;
    }
    return open("/tmp/RobloxStudioPort.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
}

__attribute__((constructor)) static void rbxport_boot(void) {
    g_logfd = open_port_log();

    // Launched from SpringBoard there is no terminal: send stdout/stderr (Qt's log) to the file too.
    if (g_logfd >= 0 && !isatty(STDERR_FILENO)) {
        dup2(g_logfd, STDOUT_FILENO);
        dup2(g_logfd, STDERR_FILENO);
        g_logfd = STDERR_FILENO;
    }

    struct utsname u; uname(&u);
    NSString *bundle = [[NSBundle mainBundle] bundlePath];
    shim_log("==== RobloxStudio port boot pid=%d %s %s bundle=%s", getpid(), u.machine, u.release, bundle.UTF8String);

    NSString *plugins = [bundle stringByAppendingPathComponent:@"qtplugins"];
    setenv("QT_PLUGIN_PATH", plugins.fileSystemRepresentation, 0);
    setenv("QT_QPA_PLATFORM", "ios", 0);  // Qt's UIKit plugin, Frameworks/libqios.dylib
    setenv("QT_LOGGING_TO_CONSOLE", "1", 0);
    load_env_file("/var/mobile/Documents/rbxport.env");

    int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGFPE };
    struct sigaction sa; memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = crash_handler; sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    static char altstack[65536];
    stack_t ss = { .ss_sp = altstack, .ss_size = sizeof altstack, .ss_flags = 0 };
    sigaltstack(&ss, NULL);
    for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) sigaction(sigs[i], &sa, NULL);
    NSSetUncaughtExceptionHandler(exception_handler);
}

// ---- libc interposes (active because the launcher links RbxShimCore at launch) ----
// The iOS sandbox has no passwd database for the app user, so getpwuid() returns NULL, and Studio
// dereferences pw->pw_dir unchecked (its home-directory lookup in main). Answer with $HOME.
#include <pwd.h>
#include <errno.h>
#define SHIM_INTERPOSE(repl, orig) \
    __attribute__((used)) static const struct { const void *r, *o; } _interpose_##orig \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)repl, (const void *)orig };

static void fill_pw(struct passwd *pw, uid_t uid) {
    const char *home = getenv("HOME");
    pw->pw_name = (char *)"mobile"; pw->pw_passwd = (char *)"*";
    pw->pw_uid = uid; pw->pw_gid = getgid(); pw->pw_change = 0; pw->pw_class = (char *)"";
    pw->pw_gecos = (char *)"Mobile User"; pw->pw_dir = (char *)(home ? home : "/var/mobile");
    pw->pw_shell = (char *)"/bin/sh"; pw->pw_expire = 0;
}

static struct passwd *shim_getpwuid(uid_t uid) {
    struct passwd *r = getpwuid(uid);
    const char *home = getenv("HOME");
    if (r) {
        if (uid == getuid() && home && *home && r->pw_dir && strcmp(r->pw_dir, home) != 0) {
            static struct passwd pw;
            pw = *r;
            pw.pw_dir = (char *)home;
            SHIM_ONCE("getpwuid redirected pw_dir -> $HOME");
            return &pw;
        }
        return r;
    }
    static struct passwd pw; fill_pw(&pw, uid);
    SHIM_ONCE("getpwuid fallback");
    return &pw;
}
static struct passwd *shim_getpwnam(const char *name) {
    struct passwd *r = getpwnam(name);
    const char *home = getenv("HOME");
    if (r) {
        if (r->pw_uid == getuid() && home && *home && r->pw_dir && strcmp(r->pw_dir, home) != 0) {
            static struct passwd pw;
            pw = *r;
            pw.pw_dir = (char *)home;
            SHIM_ONCE("getpwnam redirected pw_dir -> $HOME");
            return &pw;
        }
        return r;
    }
    static struct passwd pw; fill_pw(&pw, getuid());
    SHIM_ONCE("getpwnam fallback");
    return &pw;
}
static int shim_getpwuid_r(uid_t uid, struct passwd *pw, char *buf, size_t len, struct passwd **out) {
    int e = getpwuid_r(uid, pw, buf, len, out);
    const char *home = getenv("HOME");
    if (e == 0 && *out) {
        if (uid == getuid() && home && *home && (*out)->pw_dir && strcmp((*out)->pw_dir, home) != 0) {
            size_t hlen = strlen(home) + 1;
            if (hlen > len) { *out = NULL; return ERANGE; }
            fill_pw(pw, uid);
            memcpy(buf, home, hlen);
            pw->pw_dir = buf;
            SHIM_ONCE("getpwuid_r redirected pw_dir -> $HOME");
        }
        return 0;
    }
    if (!home || !*home) home = "/var/mobile";
    if (strlen(home) + 1 > len) { *out = NULL; return ERANGE; }
    fill_pw(pw, uid); strcpy(buf, home); pw->pw_dir = buf; *out = pw;
    SHIM_ONCE("getpwuid_r fallback");
    return 0;
}
static int shim_getpwnam_r(const char *name, struct passwd *pw, char *buf, size_t len, struct passwd **out) {
    int e = getpwnam_r(name, pw, buf, len, out);
    const char *home = getenv("HOME");
    if (e == 0 && *out) {
        if ((*out)->pw_uid == getuid() && home && *home && (*out)->pw_dir && strcmp((*out)->pw_dir, home) != 0) {
            size_t hlen = strlen(home) + 1;
            if (hlen > len) { *out = NULL; return ERANGE; }
            fill_pw(pw, (*out)->pw_uid);
            memcpy(buf, home, hlen);
            pw->pw_dir = buf;
            SHIM_ONCE("getpwnam_r redirected pw_dir -> $HOME");
        }
        return 0;
    }
    if (!home || !*home) home = "/var/mobile";
    if (strlen(home) + 1 > len) { *out = NULL; return ERANGE; }
    fill_pw(pw, getuid()); strcpy(buf, home); pw->pw_dir = buf; *out = pw;
    SHIM_ONCE("getpwnam_r fallback");
    return 0;
}
SHIM_INTERPOSE(shim_getpwuid, getpwuid)
SHIM_INTERPOSE(shim_getpwnam, getpwnam)
SHIM_INTERPOSE(shim_getpwuid_r, getpwuid_r)
SHIM_INTERPOSE(shim_getpwnam_r, getpwnam_r)

// ---- NSAlert: macOS-only, so the generated stand-in drops its text. Log the text and who ran it,
// and present a real UIAlertController on iOS so fatal errors (e.g. "Studio is unable to connect")
// are visible to the user instead of silently exiting on a black screen.
static const void *kRbxAlertMsgKey = &kRbxAlertMsgKey;
static const void *kRbxAlertInfoKey = &kRbxAlertInfoKey;
static const void *kRbxAlertBtnsKey = &kRbxAlertBtnsKey;

static void alert_set_message(id self, SEL _cmd, id s) {
    NSString *str = s ? [s description] : nil;
    shim_log("NSAlert %s %s", sel_getName(_cmd), str ? [str UTF8String] : "(nil)");
    objc_setAssociatedObject(self, kRbxAlertMsgKey, str, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
static void alert_set_informative(id self, SEL _cmd, id s) {
    NSString *str = s ? [s description] : nil;
    shim_log("NSAlert %s %s", sel_getName(_cmd), str ? [str UTF8String] : "(nil)");
    objc_setAssociatedObject(self, kRbxAlertInfoKey, str, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
static id alert_add_button(id self, SEL _cmd, id s) {
    NSString *str = s ? [s description] : nil;
    shim_log("NSAlert addButtonWithTitle: %s", str ? [str UTF8String] : "(nil)");
    if (str.length > 0) {
        NSMutableArray *btns = objc_getAssociatedObject(self, kRbxAlertBtnsKey);
        if (!btns) {
            btns = [NSMutableArray array];
            objc_setAssociatedObject(self, kRbxAlertBtnsKey, btns, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [btns addObject:str];
    }
    return nil;
}
static long alert_run_modal(id self, SEL _cmd) {
    (void)_cmd;
    shim_log("NSAlert runModal from:");
    void *frames[12];
    int count = backtrace(frames, 12);
    for (int i = 1; i < count; i++) crash_addr("  bt", (uintptr_t)frames[i]);

    const char *synth = getenv("RBXPORT_SYNTH_AUTH");
    const char *direct = getenv("RBXPORT_DIRECT");
    if ((synth && *synth == '1') || (direct && *direct == '1')) return 1000;

    NSString *title = objc_getAssociatedObject(self, kRbxAlertMsgKey) ?: @"Roblox Studio";
    NSString *info = objc_getAssociatedObject(self, kRbxAlertInfoKey);
    NSArray *btns = objc_getAssociatedObject(self, kRbxAlertBtnsKey);
    if (btns.count == 0) btns = @[@"OK"];

    Class appCls = NSClassFromString(@"UIApplication");
    Class winCls = NSClassFromString(@"UIWindow");
    Class vcCls = NSClassFromString(@"UIViewController");
    Class acCls = NSClassFromString(@"UIAlertController");
    Class aaCls = NSClassFromString(@"UIAlertAction");
    Class scrCls = NSClassFromString(@"UIScreen");
    if (!appCls || !winCls || !vcCls || !acCls || !aaCls || !scrCls) return 1000;

    __block long ret = 1000;
    __block BOOL done = NO;
    dispatch_semaphore_t sem = [NSThread isMainThread] ? nil : dispatch_semaphore_create(0);

    void (^present)(void) = ^{
        id app = ((id (*)(Class, SEL))objc_msgSend)(appCls, sel_registerName("sharedApplication"));
        id scene = nil;
        if (app && [app respondsToSelector:sel_registerName("connectedScenes")]) {
            NSSet *scenes = ((NSSet *(*)(id, SEL))objc_msgSend)(app, sel_registerName("connectedScenes"));
            Class wsCls = NSClassFromString(@"UIWindowScene");
            for (id s in scenes) {
                if (wsCls && [s isKindOfClass:wsCls]) { scene = s; break; }
            }
        }
        id win = nil;
        if (scene) {
            win = ((id (*)(id, SEL, id))objc_msgSend)([winCls alloc], sel_registerName("initWithWindowScene:"), scene);
        } else {
            id scr = ((id (*)(Class, SEL))objc_msgSend)(scrCls, sel_registerName("mainScreen"));
            CGRect b = scr ? ((CGRect (*)(id, SEL))objc_msgSend)(scr, sel_registerName("bounds")) : (CGRect){{0, 0}, {390, 844}};
            win = ((id (*)(id, SEL, CGRect))objc_msgSend)([winCls alloc], sel_registerName("initWithFrame:"), b);
        }
        if (!win) {
            done = YES;
            if (sem) dispatch_semaphore_signal(sem);
            return;
        }
        id vc = [[vcCls alloc] init];
        ((void (*)(id, SEL, double))objc_msgSend)(win, sel_registerName("setWindowLevel:"), 1000001.0);
        ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("setRootViewController:"), vc);
        ((void (*)(id, SEL))objc_msgSend)(win, sel_registerName("makeKeyAndVisible"));

        id ac = ((id (*)(Class, SEL, id, id, NSInteger))objc_msgSend)(
            acCls, sel_registerName("alertControllerWithTitle:message:preferredStyle:"),
            title, info, 1);
        for (NSUInteger i = 0; i < btns.count; i++) {
            NSString *bTitle = btns[i];
            long code = 1000 + (long)i;
            id act = ((id (*)(Class, SEL, id, NSInteger, void (^)(id)))objc_msgSend)(
                aaCls, sel_registerName("actionWithTitle:style:handler:"),
                bTitle, 0, ^(id a) {
                    (void)a;
                    ret = code;
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(win, sel_registerName("setHidden:"), YES);
                    ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("setRootViewController:"), nil);
                    done = YES;
                    if (sem) dispatch_semaphore_signal(sem);
                });
            ((void (*)(id, SEL, id))objc_msgSend)(ac, sel_registerName("addAction:"), act);
        }
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
            vc, sel_registerName("presentViewController:animated:completion:"), ac, YES, nil);
    };

    if ([NSThread isMainThread]) {
        present();
        while (!done) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }
    } else {
        dispatch_async(dispatch_get_main_queue(), present);
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    }
    return ret;
}

__attribute__((constructor)) static void rbxport_hook_alert(void) {
    Class c = objc_getClass("NSAlert");
    if (!c) return;
    class_addMethod(c, sel_registerName("setMessageText:"), (IMP)alert_set_message, "v@:@");
    class_addMethod(c, sel_registerName("setInformativeText:"), (IMP)alert_set_informative, "v@:@");
    class_addMethod(c, sel_registerName("runModal"), (IMP)alert_run_modal, "q@:");
    class_addMethod(c, sel_registerName("addButtonWithTitle:"), (IMP)alert_add_button, "@@:@");
}

// ---- macOS bundle layout ----
// Studio finds its content as <dir of executable>/../Resources (Contents/MacOS/../Resources on macOS).
// The IPA keeps Studio's Resources in <app>/Studio/Resources and an almost empty <app>/Studio/bin,
// and the executable is reported as <app>/Studio/bin/<name> so that relative path resolves.
// NSBundle.mainBundle.resourcePath likewise answers <app>/Studio/Resources. (A top-level Resources
// directory would make iOS treat the app as an old-style bundle and miss its Info.plist.)
#include <libgen.h>
#include <limits.h>
// Only Studio's own code (RobloxStudioCore) sees the moved path: CoreFoundation derives the main
// bundle from it too, and that must stay <app>.
#include <dlfcn.h>
static bool image_ends(const void *ra, const char *suffix) {
    Dl_info di;
    if (!dladdr(ra, &di) || !di.dli_fname) return false;
    size_t l = strlen(di.dli_fname), k = strlen(suffix);
    return l >= k && strcmp(di.dli_fname + l - k, suffix) == 0;
}
static bool caller_is_studio(const void *ra) { return image_ends(ra, "/RobloxStudioCore"); }
static int shim_NSGetExecutablePath(char *buf, uint32_t *bufsize) {
    if (!caller_is_studio(__builtin_return_address(0))) return _NSGetExecutablePath(buf, bufsize);
    char real[PATH_MAX]; uint32_t n = sizeof real;
    if (_NSGetExecutablePath(real, &n) != 0) return -1;
    char d[PATH_MAX], b[PATH_MAX];
    strlcpy(d, real, sizeof d); strlcpy(b, real, sizeof b);
    char out[PATH_MAX];
    int len = snprintf(out, sizeof out, "%s/Studio/bin/%s", dirname(d), basename(b));
    if (len < 0 || (uint32_t)len + 1 > *bufsize) { *bufsize = (uint32_t)len + 1; return -1; }
    memcpy(buf, out, (size_t)len + 1);
    return 0;
}
SHIM_INTERPOSE(shim_NSGetExecutablePath, _NSGetExecutablePath)

// QCoreApplication::applicationFilePath() on Darwin is CFBundleCopyExecutableURL(main bundle), and
// Studio builds paths such as applicationDirPath()/../Resources/ssl/cacert.pem from it. Answer
// QtCore and Studio with the same <app>/Studio/bin/<name> as _NSGetExecutablePath. Qt keeps the
// path only if that file exists, so the IPA has a placeholder file there (see port.py).
static CFURLRef shim_CFBundleCopyExecutableURL(CFBundleRef b) {
    CFURLRef u = CFBundleCopyExecutableURL(b);
    const void *ra = __builtin_return_address(0);
    if (!u || b != CFBundleGetMainBundle() || !(caller_is_studio(ra) || image_ends(ra, "/QtCore"))) return u;
    CFURLRef dir = CFURLCreateCopyDeletingLastPathComponent(NULL, u);
    CFStringRef name = CFURLCopyLastPathComponent(u);
    CFURLRef studio = CFURLCreateCopyAppendingPathComponent(NULL, dir, CFSTR("Studio"), true);
    CFURLRef bin = CFURLCreateCopyAppendingPathComponent(NULL, studio, CFSTR("bin"), true);
    CFURLRef out = CFURLCreateCopyAppendingPathComponent(NULL, bin, name, false);
    CFRelease(dir); CFRelease(name); CFRelease(studio); CFRelease(bin); CFRelease(u);
    return out;
}
SHIM_INTERPOSE(shim_CFBundleCopyExecutableURL, CFBundleCopyExecutableURL)

// Studio derives some paths from the real <app> (not the reported <app>/Studio/bin) and looks for
// <app>/../Resources/..., i.e. <container>/Resources/... outside the bundle. Redirect those
// lookups to <app>/Studio/Resources/..., and log lookups of settings files so a missing one shows
// the path it was looked for at.
#include <sys/stat.h>
#include <fcntl.h>
#include <stdarg.h>
#include <dispatch/dispatch.h>
#include <dirent.h>
static char g_bad1[PATH_MAX], g_bad2[PATH_MAX], g_good[PATH_MAX], g_home_lib_rbx[PATH_MAX];
static size_t g_bad1_len, g_bad2_len;
static void redirect_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char real[PATH_MAX]; uint32_t n = sizeof real;
        if (_NSGetExecutablePath(real, &n) == 0) {
            char a[PATH_MAX]; strlcpy(a, real, sizeof a);
            char app[PATH_MAX]; strlcpy(app, dirname(a), sizeof app);          // <app>
            char c[PATH_MAX]; strlcpy(c, app, sizeof c);
            snprintf(g_bad1, sizeof g_bad1, "%s/Resources/", dirname(c));       // <container>/Resources/
            snprintf(g_bad2, sizeof g_bad2, "%s/../Resources/", app);           // <app>/../Resources/
            snprintf(g_good, sizeof g_good, "%s/Studio/Resources/", app);
            g_bad1_len = strlen(g_bad1); g_bad2_len = strlen(g_bad2);
        }
        const char *home = getenv("HOME");
        if (home && *home && strcmp(home, "/var/mobile") != 0 && strcmp(home, "/private/var/mobile") != 0) {
            snprintf(g_home_lib_rbx, sizeof g_home_lib_rbx, "%s/Library/Roblox", home);
        }
    });
}
// Returns p, or buf holding the redirected path.
static const char *redirect(const char *p, char *buf, size_t size) {
    if (!p) return p;
    redirect_init();
    const char *rest = NULL;
    if (g_bad1_len && strncmp(p, g_bad1, g_bad1_len) == 0) rest = p + g_bad1_len;
    else if (g_bad2_len && strncmp(p, g_bad2, g_bad2_len) == 0) rest = p + g_bad2_len;
    if (rest) {
        snprintf(buf, size, "%s%s", g_good, rest);
        return buf;
    }
    if (g_home_lib_rbx[0]) {
        static const char kMob1[] = "/var/mobile/Library/Roblox";
        static const char kMob2[] = "/private/var/mobile/Library/Roblox";
        const char *tail = NULL;
        if (strncmp(p, kMob1, sizeof kMob1 - 1) == 0 && (p[sizeof kMob1 - 1] == '\0' || p[sizeof kMob1 - 1] == '/'))
            tail = p + sizeof kMob1 - 1;
        else if (strncmp(p, kMob2, sizeof kMob2 - 1) == 0 && (p[sizeof kMob2 - 1] == '\0' || p[sizeof kMob2 - 1] == '/'))
            tail = p + sizeof kMob2 - 1;
        if (tail) {
            snprintf(buf, size, "%s%s", g_home_lib_rbx, tail);
            return buf;
        }
    }
    return p;
}
static bool watched_path(const char *p) { return p && (strstr(p, "AppSettings") || strstr(p, ".pem") || strstr(p, ".xml")); }
static int shim_stat(const char *p, struct stat *st) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    int r = stat(q, st);
    if (watched_path(p) || q != p) shim_log("stat %s -> %d", q, r);
    return r;
}
SHIM_INTERPOSE(shim_stat, stat)
static int shim_lstat(const char *p, struct stat *st) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    return lstat(q, st);
}
SHIM_INTERPOSE(shim_lstat, lstat)
static FILE *shim_fopen(const char *p, const char *m) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    FILE *f = fopen(q, m);
    if (watched_path(p) || q != p) shim_log("fopen %s -> %p", q, (void *)f);
    return f;
}
SHIM_INTERPOSE(shim_fopen, fopen)
static int shim_access(const char *p, int mode) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    int r = access(q, mode);
    if (watched_path(p) || q != p) shim_log("access %s -> %d", q, r);
    return r;
}
SHIM_INTERPOSE(shim_access, access)
static int shim_open(const char *p, int flags, ...) {
    int mode = 0;
    if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, int); va_end(ap); }
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    // MemoryProfilingStorage opens its mapped file with O_TRUNC from two instances; the second
    // truncation can cut the file out from under the first one's mapping (SIGBUS). It ftruncates
    // to the size it needs right after, so dropping O_TRUNC is safe.
    if ((flags & O_TRUNC) && ((p && strstr(p, "memProfStorage")) || (q && strstr(q, "memProfStorage")))) flags &= ~O_TRUNC;
    int r = open(q, flags, mode);
    if (watched_path(p) || q != p || (flags & O_TRUNC)) shim_log("open %s flags %#x -> %d", q, flags, r);
    return r;
}
SHIM_INTERPOSE(shim_open, open)
static DIR *shim_opendir(const char *p) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    return opendir(q);
}
SHIM_INTERPOSE(shim_opendir, opendir)
static char *shim_realpath(const char *p, char *out) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    return realpath(q, out);
}
SHIM_INTERPOSE(shim_realpath, realpath)
static int shim_mkdir(const char *p, mode_t mode) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    return mkdir(q, mode);
}
SHIM_INTERPOSE(shim_mkdir, mkdir)
static int shim_rmdir(const char *p) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    return rmdir(q);
}
SHIM_INTERPOSE(shim_rmdir, rmdir)
static int shim_unlink(const char *p) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    return unlink(q);
}
SHIM_INTERPOSE(shim_unlink, unlink)
static int shim_rename(const char *oldp, const char *newp) {
    char b1[PATH_MAX], b2[PATH_MAX];
    return rename(redirect(oldp, b1, sizeof b1), redirect(newp, b2, sizeof b2));
}
SHIM_INTERPOSE(shim_rename, rename)
static int shim_chmod(const char *p, mode_t mode) {
    char b[PATH_MAX]; const char *q = redirect(p, b, sizeof b);
    return chmod(q, mode);
}
SHIM_INTERPOSE(shim_chmod, chmod)

// Writable shared file mappings: Studio's MemoryProfilingStorage maps a file it ftruncates, then
// writes into it. In the simulator the first write SIGBUSed at offset 0 (file shorter than the
// mapping). Make sure the file covers the mapping before handing it out, and log what happened.
#include <sys/mman.h>
static void *shim_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    if (fd >= 0 && (flags & MAP_SHARED) && (prot & PROT_WRITE)) {
        struct stat st;
        int sr = fstat(fd, &st);
        char path[PATH_MAX] = "?";
        fcntl(fd, F_GETPATH, path);
        if (sr == 0 && S_ISREG(st.st_mode) && st.st_size < off + (off_t)len) {
            int tr = ftruncate(fd, off + (off_t)len);
            shim_log("mmap %s: file %lld < %lld, ftruncate -> %d (errno %d)", path,
                     (long long)st.st_size, (long long)(off + len), tr, tr ? errno : 0);
        } else {
            shim_log("mmap %s len %zu size %lld", path, len, sr == 0 ? (long long)st.st_size : -1LL);
        }
    }
    return mmap(addr, len, prot, flags, fd, off);
}
SHIM_INTERPOSE(shim_mmap, mmap)
static int shim_ftruncate(int fd, off_t len) {
    int r = ftruncate(fd, len);
    if (r) { char path[PATH_MAX] = "?"; fcntl(fd, F_GETPATH, path);
             shim_log("ftruncate %s %lld -> %d errno %d", path, (long long)len, r, errno); }
    return r;
}
SHIM_INTERPOSE(shim_ftruncate, ftruncate)

static IMP g_orig_resource_path;
static id bundle_resource_path(id self, SEL _cmd) {
    if (self == (id)[NSBundle mainBundle])
        return [[(NSBundle *)self bundlePath] stringByAppendingPathComponent:@"Studio/Resources"];
    return ((id (*)(id, SEL))g_orig_resource_path)(self, _cmd);
}
static IMP g_orig_resource_url;
static id bundle_resource_url(id self, SEL _cmd) {
    if (self == (id)[NSBundle mainBundle])
        return [NSURL fileURLWithPath:[[(NSBundle *)self bundlePath] stringByAppendingPathComponent:@"Studio/Resources"] isDirectory:YES];
    return ((id (*)(id, SEL))g_orig_resource_url)(self, _cmd);
}
__attribute__((constructor)) static void rbxport_hook_bundle(void) {
    Method m = class_getInstanceMethod([NSBundle class], @selector(resourcePath));
    if (m) g_orig_resource_path = method_setImplementation(m, (IMP)bundle_resource_path);
    m = class_getInstanceMethod([NSBundle class], @selector(resourceURL));
    if (m) g_orig_resource_url = method_setImplementation(m, (IMP)bundle_resource_url);
}

// ---- AppKit messages sent to UIKit objects ----
// Studio treats Qt's native views/windows as NSView/NSWindow (e.g. -setTitlebarAppearsTransparent:).
// On iOS they are UIView/UIWindow subclasses: an AppKit-only selector raises "unrecognized
// selector". For UIResponder subclasses, answer such messages with 0/nil and log each one once.
// respondsToSelector: is untouched, so UIKit's optional-method checks still see the truth.
static IMP g_orig_msig;
static id responder_msig(id self, SEL _cmd, SEL sel) {
    id sig = ((id (*)(id, SEL, SEL))g_orig_msig)(self, _cmd, sel);
    if (sig) return sig;
    return [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
static void responder_forward(id self, SEL _cmd, NSInvocation *inv) {
    static NSMutableSet *seen; static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet new]; });
    NSString *key = [NSString stringWithFormat:@"%s %s", class_getName(object_getClass(self)), sel_getName(inv.selector)];
    BOOL first;
    @synchronized (seen) { first = ![seen containsObject:key]; if (first) [seen addObject:key]; }
    if (first) shim_log("stub msg -[%s] (AppKit on UIKit object)", key.UTF8String);
    NSUInteger len = inv.methodSignature.methodReturnLength;
    if (len) { void *z = calloc(1, len); [inv setReturnValue:z]; free(z); }
}
static bool g_responder_hooked;
static void hook_responder(void) {
    if (g_responder_hooked) return;
    Class r = objc_getClass("UIResponder");
    if (!r) return;
    g_responder_hooked = true;
    Method m = class_getInstanceMethod(r, @selector(methodSignatureForSelector:));
    g_orig_msig = method_getImplementation(m);
    class_replaceMethod(r, @selector(methodSignatureForSelector:), (IMP)responder_msig, method_getTypeEncoding(m));
    m = class_getInstanceMethod(r, @selector(forwardInvocation:));
    class_replaceMethod(r, @selector(forwardInvocation:), (IMP)responder_forward, method_getTypeEncoding(m));
}
// iOS has a private NSColor class without AppKit's constructors; Studio builds colors with them and
// only uses the result as a color object (CGColor). Answer with a UIColor.
// Note: RbxShimCore also defines _OBJC_CLASS_$_NSColor for dyld binding, so both UIKitCore's
// private NSColor and RbxShimCore's NSColor exist in the ObjC runtime; hook every class named NSColor.
#include <objc/message.h>
static id ui_rgba(double r, double g, double b, double a) {
    return ((id (*)(Class, SEL, double, double, double, double))objc_msgSend)(
        objc_getClass("UIColor"), sel_registerName("colorWithRed:green:blue:alpha:"), r, g, b, a);
}
static id nscolor_rgba(id self, SEL _cmd, double r, double g, double b, double a) { return ui_rgba(r, g, b, a); }
static id nscolor_white(id self, SEL _cmd, double w, double a) { return ui_rgba(w, w, w, a); }
static id nscolor_black(id self, SEL _cmd) { return ui_rgba(0.0, 0.0, 0.0, 1.0); }
static id nscolor_white1(id self, SEL _cmd) { return ui_rgba(1.0, 1.0, 1.0, 1.0); }
static id nscolor_clear(id self, SEL _cmd) { return ui_rgba(0.0, 0.0, 0.0, 0.0); }
static id nscolor_gray(id self, SEL _cmd) { return ui_rgba(0.5, 0.5, 0.5, 1.0); }
static id nscolor_light_gray(id self, SEL _cmd) { return ui_rgba(0.75, 0.75, 0.75, 1.0); }
static id nscolor_dark_gray(id self, SEL _cmd) { return ui_rgba(0.33, 0.33, 0.33, 1.0); }
static id nscolor_window_bg(id self, SEL _cmd) { return ui_rgba(0.925, 0.929, 0.941, 1.0); }
static id nscolor_separator(id self, SEL _cmd) { return ui_rgba(0.82, 0.82, 0.84, 1.0); }
static id nscolor_label(id self, SEL _cmd) { return ui_rgba(0.12, 0.12, 0.14, 1.0); }
static id nscolor_secondary_label(id self, SEL _cmd) { return ui_rgba(0.45, 0.45, 0.48, 1.0); }
static id nscolor_accent(id self, SEL _cmd) { return ui_rgba(0.0, 0.48, 1.0, 1.0); }
static id nscolor_red(id self, SEL _cmd) { return ui_rgba(1.0, 0.0, 0.0, 1.0); }
static id nscolor_green(id self, SEL _cmd) { return ui_rgba(0.0, 1.0, 0.0, 1.0); }
static id nscolor_yellow(id self, SEL _cmd) { return ui_rgba(1.0, 1.0, 0.0, 1.0); }
static id nscolor_alt_bgs(id self, SEL _cmd) {
    return @[ ui_rgba(1.0, 1.0, 1.0, 1.0), ui_rgba(0.96, 0.96, 0.97, 1.0) ];
}
static id uicolor_self(id self, SEL _cmd, id unused) { (void)_cmd; (void)unused; return self; }
static void uicolor_rgba_comps(id self, double *r, double *g, double *b, double *a) {
    *r = *g = *b = 0.0; *a = 1.0;
    BOOL ok = ((BOOL (*)(id, SEL, double *, double *, double *, double *))objc_msgSend)(
        self, sel_registerName("getRed:green:blue:alpha:"), r, g, b, a);
    if (!ok) {
        double w = 0.0;
        if (((BOOL (*)(id, SEL, double *, double *))objc_msgSend)(self, sel_registerName("getWhite:alpha:"), &w, a)) {
            *r = *g = *b = w;
        }
    }
}
static double uicolor_red(id self, SEL _cmd) { (void)_cmd; double r, g, b, a; uicolor_rgba_comps(self, &r, &g, &b, &a); return r; }
static double uicolor_green(id self, SEL _cmd) { (void)_cmd; double r, g, b, a; uicolor_rgba_comps(self, &r, &g, &b, &a); return g; }
static double uicolor_blue(id self, SEL _cmd) { (void)_cmd; double r, g, b, a; uicolor_rgba_comps(self, &r, &g, &b, &a); return b; }
static double uicolor_alpha(id self, SEL _cmd) { (void)_cmd; double r, g, b, a; uicolor_rgba_comps(self, &r, &g, &b, &a); return a; }
static void hook_nscolor_class(Class c) {
    if (!c) return;
    Class meta = object_getClass((id)c);
    const char *rgba[] = {"colorWithSRGBRed:green:blue:alpha:", "colorWithCalibratedRed:green:blue:alpha:",
                          "colorWithDeviceRed:green:blue:alpha:", "colorWithRed:green:blue:alpha:",
                          "colorWithDisplayP3Red:green:blue:alpha:"};
    for (size_t i = 0; i < sizeof rgba / sizeof *rgba; i++)
        class_replaceMethod(meta, sel_registerName(rgba[i]), (IMP)nscolor_rgba, "@@:dddd");
    const char *white[] = {"colorWithCalibratedWhite:alpha:", "colorWithDeviceWhite:alpha:",
                           "colorWithGenericGamma22White:alpha:", "colorWithWhite:alpha:"};
    for (size_t i = 0; i < sizeof white / sizeof *white; i++)
        class_replaceMethod(meta, sel_registerName(white[i]), (IMP)nscolor_white, "@@:dd");
    class_replaceMethod(meta, sel_registerName("blackColor"), (IMP)nscolor_black, "@@:");
    class_replaceMethod(meta, sel_registerName("whiteColor"), (IMP)nscolor_white1, "@@:");
    class_replaceMethod(meta, sel_registerName("clearColor"), (IMP)nscolor_clear, "@@:");
    class_replaceMethod(meta, sel_registerName("grayColor"), (IMP)nscolor_gray, "@@:");
    class_replaceMethod(meta, sel_registerName("lightGrayColor"), (IMP)nscolor_light_gray, "@@:");
    class_replaceMethod(meta, sel_registerName("darkGrayColor"), (IMP)nscolor_dark_gray, "@@:");
    class_replaceMethod(meta, sel_registerName("redColor"), (IMP)nscolor_red, "@@:");
    class_replaceMethod(meta, sel_registerName("greenColor"), (IMP)nscolor_green, "@@:");
    class_replaceMethod(meta, sel_registerName("blueColor"), (IMP)nscolor_accent, "@@:");
    class_replaceMethod(meta, sel_registerName("yellowColor"), (IMP)nscolor_yellow, "@@:");
    const char *bg_sels[] = {
        "windowBackgroundColor", "controlBackgroundColor", "underPageBackgroundColor",
        "controlColor", "headerColor", "windowFrameColor"
    };
    for (size_t i = 0; i < sizeof bg_sels / sizeof *bg_sels; i++)
        class_replaceMethod(meta, sel_registerName(bg_sels[i]), (IMP)nscolor_window_bg, "@@:");
    class_replaceMethod(meta, sel_registerName("textBackgroundColor"), (IMP)nscolor_white1, "@@:");
    class_replaceMethod(meta, sel_registerName("separatorColor"), (IMP)nscolor_separator, "@@:");
    class_replaceMethod(meta, sel_registerName("gridColor"), (IMP)nscolor_separator, "@@:");
    class_replaceMethod(meta, sel_registerName("shadowColor"), (IMP)nscolor_black, "@@:");
    class_replaceMethod(meta, sel_registerName("highlightColor"), (IMP)nscolor_white1, "@@:");
    const char *lbl_sels[] = {
        "labelColor", "textColor", "controlTextColor", "headerTextColor", "windowFrameTextColor"
    };
    for (size_t i = 0; i < sizeof lbl_sels / sizeof *lbl_sels; i++)
        class_replaceMethod(meta, sel_registerName(lbl_sels[i]), (IMP)nscolor_label, "@@:");
    const char *sec_sels[] = {
        "secondaryLabelColor", "tertiaryLabelColor", "quaternaryLabelColor",
        "disabledControlTextColor", "placeholderTextColor"
    };
    for (size_t i = 0; i < sizeof sec_sels / sizeof *sec_sels; i++)
        class_replaceMethod(meta, sel_registerName(sec_sels[i]), (IMP)nscolor_secondary_label, "@@:");
    const char *acc_sels[] = {
        "controlAccentColor", "selectedControlColor", "selectedTextBackgroundColor",
        "selectedContentBackgroundColor", "systemBlueColor", "linkColor"
    };
    for (size_t i = 0; i < sizeof acc_sels / sizeof *acc_sels; i++)
        class_replaceMethod(meta, sel_registerName(acc_sels[i]), (IMP)nscolor_accent, "@@:");
    class_replaceMethod(meta, sel_registerName("alternatingContentBackgroundColors"), (IMP)nscolor_alt_bgs, "@@:");
}
static void hook_nscolor(void) {
    Class ui = objc_getClass("UIColor");
    if (ui) {
        class_addMethod(ui, sel_registerName("colorUsingColorSpace:"), (IMP)uicolor_self, "@@:@");
        class_addMethod(ui, sel_registerName("colorUsingColorSpaceName:"), (IMP)uicolor_self, "@@:@");
        class_addMethod(ui, sel_registerName("redComponent"), (IMP)uicolor_red, "d@:");
        class_addMethod(ui, sel_registerName("greenComponent"), (IMP)uicolor_green, "d@:");
        class_addMethod(ui, sel_registerName("blueComponent"), (IMP)uicolor_blue, "d@:");
        class_addMethod(ui, sel_registerName("alphaComponent"), (IMP)uicolor_alpha, "d@:");
    }
    unsigned int count = 0;
    Class *list = objc_copyClassList(&count);
    BOOL hooked = NO;
    if (list) {
        for (unsigned int i = 0; i < count; i++) {
            if (strcmp(class_getName(list[i]), "NSColor") == 0) {
                hook_nscolor_class(list[i]);
                hooked = YES;
            }
        }
        free(list);
    }
    if (!hooked) {
        Class c = objc_getClass("NSColor");
        if (!c) { c = objc_allocateClassPair(objc_getClass("NSObject"), "NSColor", 0); objc_registerClassPair(c); }
        hook_nscolor_class(c);
    }
}

// Virtual cursor / mouse / modifier state shared between mobile controls and Quartz/NSEvent shims.
static os_unfair_lock g_cursor_lock = OS_UNFAIR_LOCK_INIT;
static CGPoint g_rbx_virtual_cursor = { 0.0, 0.0 };
static bool g_rbx_cursor_warped = false;
static CGPoint g_rbx_warp_target = { 0.0, 0.0 };
static uint32_t g_rbx_pressed_mouse_buttons = 0;
static uint64_t g_rbx_modifier_flags = 0;
static double g_rbx_mouse_delta_x = 0.0;
static double g_rbx_mouse_delta_y = 0.0;
static double g_rbx_last_step_dx = 0.0;
static double g_rbx_last_step_dy = 0.0;
static int64_t g_rbx_last_button_number = 0;

static CGPoint read_virtual_cursor(void) {
    os_unfair_lock_lock(&g_cursor_lock);
    CGPoint pt = g_rbx_virtual_cursor;
    os_unfair_lock_unlock(&g_cursor_lock);
    return pt;
}
void rbxport_set_virtual_cursor(double x, double y) {
    os_unfair_lock_lock(&g_cursor_lock);
    g_rbx_virtual_cursor = CGPointMake(x, y);
    os_unfair_lock_unlock(&g_cursor_lock);
}
bool rbxport_consume_cursor_warp(double *gx, double *gy) {
    os_unfair_lock_lock(&g_cursor_lock);
    bool w = g_rbx_cursor_warped;
    if (w) {
        g_rbx_cursor_warped = false;
        if (gx) *gx = g_rbx_warp_target.x;
        if (gy) *gy = g_rbx_warp_target.y;
    }
    os_unfair_lock_unlock(&g_cursor_lock);
    return w;
}
void rbxport_set_mouse_delta(double dx, double dy) {
    os_unfair_lock_lock(&g_cursor_lock);
    g_rbx_mouse_delta_x += dx;
    g_rbx_mouse_delta_y += dy;
    g_rbx_last_step_dx = dx;
    g_rbx_last_step_dy = dy;
    os_unfair_lock_unlock(&g_cursor_lock);
}
void rbxport_set_pressed_mouse_buttons(uint32_t mask) {
    os_unfair_lock_lock(&g_cursor_lock);
    g_rbx_pressed_mouse_buttons = mask;
    if (mask == 0) {
        g_rbx_last_step_dx = 0.0;
        g_rbx_last_step_dy = 0.0;
    }
    os_unfair_lock_unlock(&g_cursor_lock);
}
void rbxport_set_modifier_flags(uint64_t mask) {
    os_unfair_lock_lock(&g_cursor_lock);
    g_rbx_modifier_flags = mask;
    os_unfair_lock_unlock(&g_cursor_lock);
}

static NSUInteger nsevent_pressed_buttons(id self, SEL _cmd) {
    os_unfair_lock_lock(&g_cursor_lock);
    NSUInteger m = g_rbx_pressed_mouse_buttons;
    os_unfair_lock_unlock(&g_cursor_lock);
    return m;
}
static double nsevent_double_click_interval(id self, SEL _cmd) { return 0.5; }
static double nsevent_key_repeat_delay(id self, SEL _cmd) { return 0.5; }
static double nsevent_key_repeat_interval(id self, SEL _cmd) { return 0.05; }
static CGPoint nsevent_mouse_location(id self, SEL _cmd) {
    CGPoint pt = read_virtual_cursor();
    // macOS NSEvent.mouseLocation uses bottom-left origin (Y increases upward),
    // whereas CGEventGetLocation / Qt global coordinates use top-left origin.
    CGRect b = CGRectMake(0.0, 0.0, 1024.0, 768.0);
    Class scrCls = objc_getClass("UIScreen");
    if (scrCls) {
        id scr = ((id (*)(Class, SEL))objc_msgSend)(scrCls, sel_registerName("mainScreen"));
        if (scr) b = ((CGRect (*)(id, SEL))objc_msgSend)(scr, sel_registerName("bounds"));
    }
    const char *sf = getenv("QT_SCALE_FACTOR");
    double scale = sf ? atof(sf) : 1.0;
    double h = b.size.height;
    if (scale >= 0.25 && scale <= 4.0 && h > 0.0) h /= scale;
    return CGPointMake(pt.x, h - pt.y);
}
static NSUInteger nsevent_modifier_flags(id self, SEL _cmd) {
    os_unfair_lock_lock(&g_cursor_lock);
    NSUInteger m = (NSUInteger)g_rbx_modifier_flags;
    os_unfair_lock_unlock(&g_cursor_lock);
    return m;
}
static double nsevent_delta_x(id self, SEL _cmd) {
    os_unfair_lock_lock(&g_cursor_lock);
    double v = g_rbx_last_step_dx;
    os_unfair_lock_unlock(&g_cursor_lock);
    return v;
}
static double nsevent_delta_y(id self, SEL _cmd) {
    os_unfair_lock_lock(&g_cursor_lock);
    double v = g_rbx_last_step_dy;
    os_unfair_lock_unlock(&g_cursor_lock);
    return v;
}
static double nsevent_zero_double(id self, SEL _cmd) { return 0.0; }
static NSInteger nsevent_zero_int(id self, SEL _cmd) { return 0; }
static BOOL nsevent_no_bool(id self, SEL _cmd) { return NO; }
static id nsevent_empty_str(id self, SEL _cmd) { return @""; }

// Synthetic NSEvent payload + local monitor registry for Studio's macOS mouse-look handlers.
typedef struct {
    uint64_t type;
    double x, y;
    double winX, winY;
    double dx, dy;
    NSInteger buttonNumber;
    NSInteger clickCount;
    uint64_t modifierFlags;
    double timestamp;
} RbxSynthEventData;

static const char kRbxSynthEventDataKey = 0;
static const char kRbxSynthEventCGKey = 0;

typedef id (^RbxNSEventMonitorHandler)(id event);

@interface RbxNSEventMonitorEntry : NSObject
@property (nonatomic, assign) uint64_t tokenId;
@property (nonatomic, assign) uint64_t mask;
@property (nonatomic, copy) RbxNSEventMonitorHandler handler;
@end
@implementation RbxNSEventMonitorEntry
@end

static NSMutableArray<RbxNSEventMonitorEntry *> *g_nsevent_monitors = nil;
static uint64_t g_nsevent_next_token = 1;
static __strong id g_current_nsevent = nil;
static __strong id g_nsapp_singleton = nil;

static bool read_synth_event(id self, RbxSynthEventData *out) {
    if (!self || !out) return false;
    NSData *d = objc_getAssociatedObject(self, &kRbxSynthEventDataKey);
    if (!d || d.length != sizeof(RbxSynthEventData)) return false;
    memcpy(out, d.bytes, sizeof(RbxSynthEventData));
    return true;
}

static uint64_t nsevent_inst_type(id self, SEL _cmd) {
    (void)_cmd;
    RbxSynthEventData d;
    return read_synth_event(self, &d) ? d.type : 0;
}
static double nsevent_inst_delta_x(id self, SEL _cmd) {
    RbxSynthEventData d;
    if (read_synth_event(self, &d)) return d.dx;
    return nsevent_delta_x(self, _cmd);
}
static double nsevent_inst_delta_y(id self, SEL _cmd) {
    RbxSynthEventData d;
    if (read_synth_event(self, &d)) return d.dy;
    return nsevent_delta_y(self, _cmd);
}
static CGPoint nsevent_inst_location(id self, SEL _cmd) {
    RbxSynthEventData d;
    if (read_synth_event(self, &d)) return CGPointMake(d.winX, d.winY);
    return nsevent_mouse_location(self, _cmd);
}
static NSInteger nsevent_inst_button_number(id self, SEL _cmd) {
    (void)_cmd;
    RbxSynthEventData d;
    return read_synth_event(self, &d) ? d.buttonNumber : 0;
}
static NSInteger nsevent_inst_click_count(id self, SEL _cmd) {
    (void)_cmd;
    RbxSynthEventData d;
    return read_synth_event(self, &d) ? d.clickCount : 1;
}
static NSUInteger nsevent_inst_modifier_flags(id self, SEL _cmd) {
    RbxSynthEventData d;
    if (read_synth_event(self, &d)) return (NSUInteger)d.modifierFlags;
    return nsevent_modifier_flags(self, _cmd);
}
static double nsevent_inst_timestamp(id self, SEL _cmd) {
    (void)_cmd;
    RbxSynthEventData d;
    if (read_synth_event(self, &d)) return d.timestamp;
    return [[NSProcessInfo processInfo] systemUptime];
}
static NSInteger nsevent_inst_window_number(id self, SEL _cmd) {
    (void)_cmd;
    return 1;
}
static id nsevent_inst_window(id self, SEL _cmd) {
    (void)_cmd;
    Class appCls = objc_getClass("UIApplication");
    if (!appCls) return nil;
    id app = ((id (*)(Class, SEL))objc_msgSend)(appCls, sel_registerName("sharedApplication"));
    return app ? ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("keyWindow")) : nil;
}
static const void *nsevent_inst_cgevent(id self, SEL _cmd) {
    (void)_cmd;
    NSData *cg = objc_getAssociatedObject(self, &kRbxSynthEventCGKey);
    if (cg) return (__bridge const void *)cg;
    RbxSynthEventData d;
    CGPoint pt = read_synth_event(self, &d) ? CGPointMake(d.x, d.y) : read_virtual_cursor();
    NSData *newCg = [NSData dataWithBytes:&pt length:sizeof(pt)];
    if (self && newCg) {
        objc_setAssociatedObject(self, &kRbxSynthEventCGKey, newCg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return (__bridge const void *)newCg;
}

static id nsevent_add_local_monitor(id self, SEL _cmd, uint64_t mask, id handler) {
    (void)self; (void)_cmd;
    if (!handler) return nil;
    RbxNSEventMonitorEntry *entry = [RbxNSEventMonitorEntry new];
    entry.mask = mask;
    entry.handler = (RbxNSEventMonitorHandler)handler;
    os_unfair_lock_lock(&g_cursor_lock);
    if (!g_nsevent_monitors) g_nsevent_monitors = [NSMutableArray new];
    entry.tokenId = g_nsevent_next_token++;
    [g_nsevent_monitors addObject:entry];
    NSUInteger count = g_nsevent_monitors.count;
    os_unfair_lock_unlock(&g_cursor_lock);
    shim_log("NSEvent addLocalMonitorForEventsMatchingMask:0x%llx -> token=%llu (total=%lu)",
             (unsigned long long)mask, (unsigned long long)entry.tokenId, (unsigned long)count);
    return @(entry.tokenId);
}

static void nsevent_remove_monitor(id self, SEL _cmd, id token) {
    (void)self; (void)_cmd;
    if (!token || ![token isKindOfClass:[NSNumber class]]) return;
    uint64_t tid = [(NSNumber *)token unsignedLongLongValue];
    os_unfair_lock_lock(&g_cursor_lock);
    if (g_nsevent_monitors) {
        for (NSUInteger i = g_nsevent_monitors.count; i > 0; i--) {
            if (g_nsevent_monitors[i - 1].tokenId == tid) {
                [g_nsevent_monitors removeObjectAtIndex:i - 1];
            }
        }
    }
    os_unfair_lock_unlock(&g_cursor_lock);
    shim_log("NSEvent removeMonitor: token=%llu", (unsigned long long)tid);
}

static id rbx_make_synth_nsevent(uint64_t nsType, double gx, double gy,
                                 double dx, double dy,
                                 NSInteger buttonNumber, uint64_t mods) {
    Class evCls = objc_getClass("NSEvent");
    if (!evCls) return nil;
    id ev = [[evCls alloc] init];
    if (!ev) return nil;

    // Compute bottom-left Y for NSEvent.locationInWindow.
    double h = 768.0;
    Class scrCls = objc_getClass("UIScreen");
    if (scrCls) {
        id scr = ((id (*)(Class, SEL))objc_msgSend)(scrCls, sel_registerName("mainScreen"));
        if (scr) {
            CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(scr, sel_registerName("bounds"));
            if (b.size.height > 0.0) h = b.size.height;
        }
    }
    const char *sf = getenv("QT_SCALE_FACTOR");
    double scale = sf ? atof(sf) : 1.0;
    if (scale >= 0.25 && scale <= 4.0 && h > 0.0) h /= scale;

    RbxSynthEventData d;
    d.type = nsType;
    d.x = gx;
    d.y = gy;
    d.winX = gx;
    d.winY = h - gy;
    d.dx = dx;
    d.dy = dy;
    d.buttonNumber = buttonNumber;
    d.clickCount = 1;
    d.modifierFlags = mods;
    d.timestamp = [[NSProcessInfo processInfo] systemUptime];
    objc_setAssociatedObject(ev, &kRbxSynthEventDataKey,
                             [NSData dataWithBytes:&d length:sizeof(d)],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return ev;
}

void rbxport_begin_nsevent_mouse(uint64_t nsType, double gx, double gy,
                                 double dx, double dy,
                                 NSInteger buttonNumber, uint64_t mods) {
    if (nsType == 0 || nsType >= 64) return;
    os_unfair_lock_lock(&g_cursor_lock);
    g_rbx_last_step_dx = dx;
    g_rbx_last_step_dy = dy;
    g_rbx_last_button_number = (int64_t)buttonNumber;
    os_unfair_lock_unlock(&g_cursor_lock);

    id ev = rbx_make_synth_nsevent(nsType, gx, gy, dx, dy, buttonNumber, mods);
    if (!ev) return;
    g_current_nsevent = ev;

    uint64_t bit = (1ULL << nsType);
    NSMutableArray<RbxNSEventMonitorHandler> *matched = nil;
    os_unfair_lock_lock(&g_cursor_lock);
    if (g_nsevent_monitors.count > 0) {
        matched = [NSMutableArray arrayWithCapacity:g_nsevent_monitors.count];
        for (RbxNSEventMonitorEntry *e in g_nsevent_monitors) {
            if ((e.mask & bit) != 0 && e.handler) {
                [matched addObject:e.handler];
            }
        }
    }
    os_unfair_lock_unlock(&g_cursor_lock);

    static int logged = 0;
    if (logged++ < 12) {
        shim_log("NSEvent begin type=%llu pos=(%.1f,%.1f) delta=(%.1f,%.1f) btn=%ld monitors=%lu",
                 (unsigned long long)nsType, gx, gy, dx, dy, (long)buttonNumber,
                 (unsigned long)(matched ? matched.count : 0));
    }

    if (matched && matched.count > 0) {
        id cur = ev;
        for (RbxNSEventMonitorHandler hdl in matched) {
            id res = hdl(cur);
            if (!res) break;
            cur = res;
        }
        g_current_nsevent = cur;
    }
}

void rbxport_end_nsevent_mouse(void) {
    g_current_nsevent = nil;
}

void rbxport_dispatch_nsevent_mouse(uint64_t nsType, double gx, double gy,
                                    double dx, double dy,
                                    NSInteger buttonNumber, uint64_t mods) {
    rbxport_begin_nsevent_mouse(nsType, gx, gy, dx, dy, buttonNumber, mods);
    rbxport_end_nsevent_mouse();
}

static id nsapp_shared(id self, SEL _cmd) {
    (void)_cmd;
    if (!g_nsapp_singleton && self) g_nsapp_singleton = [[(Class)self alloc] init];
    return g_nsapp_singleton;
}
static id nsapp_current_event(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    static int logged = 0;
    if (logged++ < 8) {
        shim_log("NSApp currentEvent -> %p", (__bridge void *)g_current_nsevent);
    }
    return g_current_nsevent;
}
static void nsapp_send_event(id self, SEL _cmd, id ev) {
    (void)self; (void)_cmd; (void)ev;
}

static void hook_nsevent_class(Class c) {
    if (!c) return;
    Class meta = object_getClass((id)c);
    class_replaceMethod(meta, sel_registerName("pressedMouseButtons"), (IMP)nsevent_pressed_buttons, "Q@:");
    class_replaceMethod(meta, sel_registerName("doubleClickInterval"), (IMP)nsevent_double_click_interval, "d@:");
    class_replaceMethod(meta, sel_registerName("keyRepeatDelay"), (IMP)nsevent_key_repeat_delay, "d@:");
    class_replaceMethod(meta, sel_registerName("keyRepeatInterval"), (IMP)nsevent_key_repeat_interval, "d@:");
    class_replaceMethod(meta, sel_registerName("mouseLocation"), (IMP)nsevent_mouse_location, "{CGPoint=dd}@:");
    class_replaceMethod(meta, sel_registerName("modifierFlags"), (IMP)nsevent_modifier_flags, "Q@:");
    class_replaceMethod(meta, sel_registerName("addLocalMonitorForEventsMatchingMask:handler:"), (IMP)nsevent_add_local_monitor, "@@:Q@?");
    class_replaceMethod(meta, sel_registerName("removeMonitor:"), (IMP)nsevent_remove_monitor, "v@:@");
    class_replaceMethod(c, sel_registerName("type"), (IMP)nsevent_inst_type, "Q@:");
    class_replaceMethod(c, sel_registerName("subtype"), (IMP)nsevent_zero_int, "s@:");
    class_replaceMethod(c, sel_registerName("locationInWindow"), (IMP)nsevent_inst_location, "{CGPoint=dd}@:");
    class_replaceMethod(c, sel_registerName("deltaX"), (IMP)nsevent_inst_delta_x, "d@:");
    class_replaceMethod(c, sel_registerName("deltaY"), (IMP)nsevent_inst_delta_y, "d@:");
    class_replaceMethod(c, sel_registerName("deltaZ"), (IMP)nsevent_zero_double, "d@:");
    class_replaceMethod(c, sel_registerName("scrollingDeltaX"), (IMP)nsevent_zero_double, "d@:");
    class_replaceMethod(c, sel_registerName("scrollingDeltaY"), (IMP)nsevent_zero_double, "d@:");
    class_replaceMethod(c, sel_registerName("timestamp"), (IMP)nsevent_inst_timestamp, "d@:");
    class_replaceMethod(c, sel_registerName("modifierFlags"), (IMP)nsevent_inst_modifier_flags, "Q@:");
    class_replaceMethod(c, sel_registerName("buttonNumber"), (IMP)nsevent_inst_button_number, "q@:");
    class_replaceMethod(c, sel_registerName("clickCount"), (IMP)nsevent_inst_click_count, "q@:");
    class_replaceMethod(c, sel_registerName("windowNumber"), (IMP)nsevent_inst_window_number, "q@:");
    class_replaceMethod(c, sel_registerName("window"), (IMP)nsevent_inst_window, "@@:");
    class_replaceMethod(c, sel_registerName("CGEvent"), (IMP)nsevent_inst_cgevent, "^v@:");
    class_replaceMethod(c, sel_registerName("charactersIgnoringModifiers"), (IMP)nsevent_empty_str, "@@:");
    class_replaceMethod(c, sel_registerName("isARepeat"), (IMP)nsevent_no_bool, "c@:");
}
static void hook_nsevent(void) {
    unsigned int count = 0;
    Class *list = objc_copyClassList(&count);
    BOOL hooked = NO;
    if (list) {
        for (unsigned int i = 0; i < count; i++) {
            const char *nm = class_getName(list[i]);
            if (strcmp(nm, "NSEvent") == 0) {
                hook_nsevent_class(list[i]);
                hooked = YES;
            } else if (strcmp(nm, "NSApplication") == 0) {
                Class ac = list[i];
                Class am = object_getClass((id)ac);
                class_replaceMethod(am, sel_registerName("sharedApplication"), (IMP)nsapp_shared, "@@:");
                class_replaceMethod(ac, sel_registerName("currentEvent"), (IMP)nsapp_current_event, "@@:");
                class_replaceMethod(ac, sel_registerName("keyWindow"), (IMP)nsevent_inst_window, "@@:");
                class_replaceMethod(ac, sel_registerName("mainWindow"), (IMP)nsevent_inst_window, "@@:");
                class_replaceMethod(ac, sel_registerName("sendEvent:"), (IMP)nsapp_send_event, "v@:@");
                if (!g_nsapp_singleton) g_nsapp_singleton = [[ac alloc] init];
            }
        }
        free(list);
    }
    if (!hooked) hook_nsevent_class(objc_getClass("NSEvent"));
    // RobloxStudioCore imports the global _NSApp variable (not +[NSApplication sharedApplication]).
    // Populate it so [NSApp currentEvent] / [NSApp keyWindow] / [NSApp mainWindow] are non-nil.
    void **nsapp_ptr = (void **)dlsym(RTLD_DEFAULT, "NSApp");
    if (nsapp_ptr && !*nsapp_ptr) {
        if (!g_nsapp_singleton) {
            Class ac = objc_getClass("NSApplication");
            if (ac) g_nsapp_singleton = [[ac alloc] init];
        }
        if (g_nsapp_singleton) {
            *nsapp_ptr = (void *)CFBridgingRetain(g_nsapp_singleton);
            shim_log("NSApp global initialized -> %p", *nsapp_ptr);
        }
    }
}
static CGRect nsview_zero_rect(id self, SEL _cmd) { return CGRectZero; }
static double nsview_one_double(id self, SEL _cmd) { return 1.0; }
static void hook_nsview_stub(void) {
    unsigned int count = 0;
    Class *list = objc_copyClassList(&count);
    if (!list) return;
    for (unsigned int i = 0; i < count; i++) {
        if (strcmp(class_getName(list[i]), "NSView") == 0) {
            Class c = list[i];
            class_replaceMethod(c, sel_registerName("frame"), (IMP)nsview_zero_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
            class_replaceMethod(c, sel_registerName("bounds"), (IMP)nsview_zero_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
            class_replaceMethod(c, sel_registerName("visibleRect"), (IMP)nsview_zero_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
            class_replaceMethod(c, sel_registerName("backingScaleFactor"), (IMP)nsview_one_double, "d@:");
            class_replaceMethod(c, sel_registerName("alphaValue"), (IMP)nsview_one_double, "d@:");
        }
    }
    free(list);
}
// NSScreen API sent to UIScreen (Studio's NSScreen references resolve to UIScreen objects).
static IMP g_screen_orig_msig;
static id screen_msig(id self, SEL _cmd, SEL sel) {
    id sig = ((id (*)(id, SEL, SEL))g_screen_orig_msig)(self, _cmd, sel);
    return sig ? sig : [NSMethodSignature signatureWithObjCTypes:"@@:"];
}
static double screen_scale(id self) { return ((double (*)(id, SEL))objc_msgSend)(self, sel_registerName("scale")); }
static double screen_min_interval(id self, SEL _cmd) {
    long fps = ((long (*)(id, SEL))objc_msgSend)(self, sel_registerName("maximumFramesPerSecond"));
    return 1.0 / (fps > 0 ? fps : 60);
}
static double screen_max_interval(id self, SEL _cmd) { return 1.0 / 30; }
static double screen_granularity(id self, SEL _cmd) { return 0; }
static double screen_backing(id self, SEL _cmd) { return screen_scale(self); }
static CGRect screen_frame(id self, SEL _cmd) {
    return ((CGRect (*)(id, SEL))objc_msgSend)(self, sel_registerName("bounds"));
}
static id screen_desc(id self, SEL _cmd) {
    CGRect b = screen_frame(self, _cmd);
    double sc = screen_scale(self);
    CGSize res = { 72 * sc, 72 * sc };
    return @{ @"NSScreenNumber": @1, @"NSDeviceSize": [NSValue valueWithBytes:&b.size objCType:@encode(CGSize)],
              @"NSDeviceResolution": [NSValue valueWithBytes:&res objCType:@encode(CGSize)] };
}
static id screen_name(id self, SEL _cmd) { return @"Built-in Display"; }
static id screen_screens(id self, SEL _cmd) {
    id m = ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("UIScreen"), sel_registerName("mainScreen"));
    return m ? @[ m ] : @[];
}
static id screen_main(id self, SEL _cmd) {
    return ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("UIScreen"), sel_registerName("mainScreen"));
}
static void hook_uiscreen(void) {
    Class c = objc_getClass("UIScreen");
    if (!c) return;
    Method m = class_getInstanceMethod(c, @selector(methodSignatureForSelector:));
    g_screen_orig_msig = method_getImplementation(m);
    class_replaceMethod(c, @selector(methodSignatureForSelector:), (IMP)screen_msig, method_getTypeEncoding(m));
    m = class_getInstanceMethod(c, @selector(forwardInvocation:));
    class_replaceMethod(c, @selector(forwardInvocation:), (IMP)responder_forward, method_getTypeEncoding(m));
    class_addMethod(c, sel_registerName("minimumRefreshInterval"), (IMP)screen_min_interval, "d@:");
    class_addMethod(c, sel_registerName("maximumRefreshInterval"), (IMP)screen_max_interval, "d@:");
    class_addMethod(c, sel_registerName("displayUpdateGranularity"), (IMP)screen_granularity, "d@:");
    class_addMethod(c, sel_registerName("backingScaleFactor"), (IMP)screen_backing, "d@:");
    class_addMethod(c, sel_registerName("frame"), (IMP)screen_frame, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
    class_addMethod(c, sel_registerName("visibleFrame"), (IMP)screen_frame, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
    class_addMethod(c, sel_registerName("deviceDescription"), (IMP)screen_desc, "@@:");
    class_addMethod(c, sel_registerName("localizedName"), (IMP)screen_name, "@@:");
    class_addMethod(object_getClass((id)c), sel_registerName("screens"), (IMP)screen_screens, "@@:");
    Class ns = objc_getClass("NSScreen");   // stub class from RbxShimCore: answer with the UIScreen
    if (ns && ns != c) {
        class_replaceMethod(object_getClass((id)ns), sel_registerName("mainScreen"), (IMP)screen_main, "@@:");
        class_replaceMethod(object_getClass((id)ns), sel_registerName("screens"), (IMP)screen_screens, "@@:");
    }
}
static void responder_image_added(const struct mach_header *mh, intptr_t slide) {
    bool was = g_responder_hooked;
    hook_responder();
    if (!was && g_responder_hooked) hook_nscolor(), hook_uiscreen(), hook_nsevent(), hook_nsview_stub();
}
__attribute__((constructor)) static void rbxport_hook_responder(void) {
    hook_responder();
    if (g_responder_hooked) hook_nscolor(), hook_uiscreen(), hook_nsevent(), hook_nsview_stub();
    else _dyld_register_func_for_add_image(responder_image_added);
}

// ---- layer-backed NSView emulation for Studio's render view ----
// Studio does view.wantsLayer = YES; view.layer = [CAMetalLayer layer]; then checks
// [view.layer isKindOfClass:CAMetalLayer] and renders into it. A UIView's layer is fixed, so the
// given layer becomes a sublayer that tracks the view's bounds, and the view's class is switched to
// a subclass whose -layer answers that sublayer to callers in RobloxStudioCore only (UIKit keeps
// seeing the real layer).
#include <objc/runtime.h>
#include <mach-o/getsect.h>
static uintptr_t g_core_lo, g_core_hi;
static bool from_core(const void *ra) {
    if (!g_core_hi) {
        for (uint32_t i = 0, n = _dyld_image_count(); i < n; i++) {
            const char *nm = _dyld_get_image_name(i);
            size_t l = nm ? strlen(nm) : 0;
            if (l < 17 || strcmp(nm + l - 17, "/RobloxStudioCore") != 0) continue;
            const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
            unsigned long size = 0;
            uint8_t *text = getsegmentdata(mh, "__TEXT", &size);
            if (text) { g_core_lo = (uintptr_t)text; g_core_hi = (uintptr_t)text + size; }
            break;
        }
        if (!g_core_hi) return false;
    }
    return (uintptr_t)ra >= g_core_lo && (uintptr_t)ra < g_core_hi;
}
static const char kHostedLayer = 0;
// superclass of the RbxHosting_ class in self's chain (KVO may subclass it again)
static Class hosting_super(id self) {
    for (Class c = object_getClass(self); c; c = class_getSuperclass(c))
        if (strncmp(class_getName(c), "RbxHosting_", 11) == 0) return class_getSuperclass(c);
    return class_getSuperclass(object_getClass(self));
}
static id hosted_layer(id self, SEL _cmd) {
    id hosted = objc_getAssociatedObject(self, &kHostedLayer);
    struct objc_super sup = { self, hosting_super(self) };
    if (hosted && from_core(__builtin_return_address(0))) return hosted;
    return ((id (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd);
}
static void hosted_layout(id self, SEL _cmd) {
    struct objc_super sup = { self, hosting_super(self) };
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd);
    id hosted = objc_getAssociatedObject(self, &kHostedLayer);
    if (hosted) {
        CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(self, sel_registerName("bounds"));
        ((void (*)(id, SEL, CGRect))objc_msgSend)(hosted, sel_registerName("setFrame:"), b);
    }
}
static void view_set_layer(id self, SEL _cmd, id layer) {
    Class cls = object_getClass(self);
    if (!layer) return;
    id real = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("layer"));
    if (layer == real) return;
    id prev = objc_getAssociatedObject(self, &kHostedLayer);
    if (prev && prev != layer) {
        ((void (*)(id, SEL))objc_msgSend)(prev, sel_registerName("removeFromSuperlayer"));
    }
    shim_log("setLayer: %s on %s (hosted as sublayer)", object_getClassName(layer), class_getName(cls));
    objc_setAssociatedObject(self, &kHostedLayer, layer, OBJC_ASSOCIATION_RETAIN);
    Class mlCls = NSClassFromString(@"CAMetalLayer");
    if (mlCls && [layer isKindOfClass:mlCls]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(layer, sel_registerName("setOpaque:"), YES);
    }
    ((void (*)(id, SEL, id))objc_msgSend)(real, sel_registerName("setContents:"), nil);
    CGColorSpaceRef bgCs = CGColorSpaceCreateDeviceRGB();
    if (bgCs) {
        CGFloat comps[4] = { 0.12, 0.12, 0.14, 1.0 };
        CGColorRef bgCol = CGColorCreate(bgCs, comps);
        if (bgCol) {
            ((void (*)(id, SEL, CGColorRef))objc_msgSend)(real, sel_registerName("setBackgroundColor:"), bgCol);
            CGColorRelease(bgCol);
        }
        CGColorSpaceRelease(bgCs);
    }
    ((void (*)(id, SEL, id, unsigned))objc_msgSend)(real, sel_registerName("insertSublayer:atIndex:"), layer, 0u);
    CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(self, sel_registerName("bounds"));
    ((void (*)(id, SEL, CGRect))objc_msgSend)(layer, sel_registerName("setFrame:"), b);
    for (Class c = cls; c; c = class_getSuperclass(c))
        if (strncmp(class_getName(c), "RbxHosting_", 11) == 0) return;
    char name[256]; snprintf(name, sizeof name, "RbxHosting_%s", class_getName(cls));
    Class sub = objc_getClass(name);
    if (!sub) {
        sub = objc_allocateClassPair(cls, name, 0);
        class_addMethod(sub, sel_registerName("layer"), (IMP)hosted_layer, "@@:");
        class_addMethod(sub, sel_registerName("layoutSubviews"), (IMP)hosted_layout, "v@:");
        objc_registerClassPair(sub);
    }
    object_setClass(self, sub);
}

// ---- Per-launch random debug background sentinel fix ----
// Studio's unstyled Qt docking chrome / QMainWindow backing surface renders a per-launch random
// solid color (e.g. #CF1748 crimson, #651AC8 purple) behind Metal docks and in tab/dock spacings.
// Detect and cache the launch debug RGB on large frames, then remap it to neutral Studio light-gray
// (#ECEDF0) across ALL CALayer.contents CGImages (including small tab/dock layers and narrow gaps),
// CALayer/UIView backgroundColor, and Metal render pass clearColor.
static _Atomic uint32_t g_cached_debug_rgb = 0; // 0 = unknown; else 0x01000000u | (r<<16) | (g<<8) | b
static _Atomic int g_cached_debug_misses = 0;

static inline bool is_crimson_rgbf(double r, double g, double b) {
    if (r >= 0.77 && r <= 0.85 && g >= 0.05 && g <= 0.14 && b >= 0.24 && b <= 0.33) return true;
    uint32_t c = atomic_load(&g_cached_debug_rgb);
    if (c) {
        int tr = (int)((c >> 16) & 0xFF);
        int tg = (int)((c >> 8) & 0xFF);
        int tb = (int)(c & 0xFF);
        int ir = (int)llround(r * 255.0);
        int ig = (int)llround(g * 255.0);
        int ib = (int)llround(b * 255.0);
        if (abs(ir - tr) <= 6 && abs(ig - tg) <= 6 && abs(ib - tb) <= 6) return true;
    }
    return false;
}
static CGColorRef neutral_cgcolor(void) {
    static CGColorRef c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat comps[4] = { 0.925, 0.929, 0.941, 1.0 };
        c = CGColorCreate(cs, comps);
        CGColorSpaceRelease(cs);
    });
    return c;
}
static bool cgcolor_is_crimson(CGColorRef col) {
    if (!col) return false;
    size_t n = CGColorGetNumberOfComponents(col);
    const CGFloat *c = CGColorGetComponents(col);
    if (!c || n < 3) return false;
    return is_crimson_rgbf(c[0], c[1], c[2]);
}
static bool is_debug_bg_rgb8(uint8_t r, uint8_t g, uint8_t b);
static bool is_qt_view_class(id obj) {
    if (!obj) return false;
    const char *cname = object_getClassName(obj);
    return cname && (strstr(cname, "QUIView") != NULL || strstr(cname, "QUIWindow") != NULL);
}
static bool cgcolor_is_saturated_debug(CGColorRef col, uint8_t *outR, uint8_t *outG, uint8_t *outB) {
    if (!col) return false;
    size_t n = CGColorGetNumberOfComponents(col);
    const CGFloat *c = CGColorGetComponents(col);
    if (!c || n < 3) return false;
    if (n >= 4 && c[3] < 0.5) return false;
    int r = (int)llround(c[0] * 255.0); if (r < 0) r = 0; if (r > 255) r = 255;
    int g = (int)llround(c[1] * 255.0); if (g < 0) g = 0; if (g > 255) g = 255;
    int b = (int)llround(c[2] * 255.0); if (b < 0) b = 0; if (b > 255) b = 255;
    if (!is_debug_bg_rgb8((uint8_t)r, (uint8_t)g, (uint8_t)b)) return false;
    if (outR) *outR = (uint8_t)r;
    if (outG) *outG = (uint8_t)g;
    if (outB) *outB = (uint8_t)b;
    return true;
}
static IMP g_orig_layer_setbg, g_orig_layer_setcontents, g_orig_view_setbg;
static void shim_layer_setbg(id self, SEL _cmd, CGColorRef col) {
    if (cgcolor_is_crimson(col)) {
        SHIM_ONCE("red-ui: remapped debug bg in CALayer.setBackgroundColor:");
        col = neutral_cgcolor();
    } else if (col) {
        id del = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("delegate"));
        uint8_t r = 0, g = 0, b = 0;
        if (is_qt_view_class(del) && cgcolor_is_saturated_debug(col, &r, &g, &b)) {
            static int bg_log = 0;
            if (bg_log++ < 10) {
                shim_log("red-ui: remapped QUIView CALayer.setBackgroundColor rgb(%u,%u,%u) delegate=%s",
                         r, g, b, object_getClassName(del));
            }
            col = neutral_cgcolor();
        }
    }
    ((void (*)(id, SEL, CGColorRef))g_orig_layer_setbg)(self, _cmd, col);
}
static void shim_view_setbg(id self, SEL _cmd, id uicol) {
    if (uicol) {
        CGColorRef cg = ((CGColorRef (*)(id, SEL))objc_msgSend)(uicol, sel_registerName("CGColor"));
        uint8_t r = 0, g = 0, b = 0;
        if (cgcolor_is_crimson(cg)) {
            SHIM_ONCE("red-ui: remapped debug bg in UIView.setBackgroundColor:");
            uicol = ((id (*)(Class, SEL, CGColorRef))objc_msgSend)(
                objc_getClass("UIColor"), sel_registerName("colorWithCGColor:"), neutral_cgcolor());
        } else if (is_qt_view_class(self) && cgcolor_is_saturated_debug(cg, &r, &g, &b)) {
            static int vbg_log = 0;
            if (vbg_log++ < 10) {
                shim_log("red-ui: remapped QUIView UIView.setBackgroundColor rgb(%u,%u,%u) cls=%s",
                         r, g, b, object_getClassName(self));
            }
            uicol = ((id (*)(Class, SEL, CGColorRef))objc_msgSend)(
                objc_getClass("UIColor"), sel_registerName("colorWithCGColor:"), neutral_cgcolor());
        }
    }
    ((void (*)(id, SEL, id))g_orig_view_setbg)(self, _cmd, uicol);
}
static bool is_debug_bg_rgb8(uint8_t r, uint8_t g, uint8_t b) {
    uint8_t mx = r > g ? (r > b ? r : b) : (g > b ? g : b);
    uint8_t mn = r < g ? (r < b ? r : b) : (g < b ? g : b);
    if ((mx - mn) < 48) return false;
    // Avoid false-positiving on Roblox Studio's standard brand/selection blue (#00A2FF / #007AFF).
    if (r < 30 && g >= 115 && g <= 175 && b >= 235) return false;
    return true;
}
static void cgimage_pixel_offsets(CGBitmapInfo bi, int *ro, int *go, int *bo, int *ao) {
    uint32_t order = bi & kCGBitmapByteOrderMask;
    uint32_t alpha = bi & kCGBitmapAlphaInfoMask;
    if (order == kCGBitmapByteOrder32Little) {
        if (alpha == kCGImageAlphaPremultipliedFirst || alpha == kCGImageAlphaFirst || alpha == kCGImageAlphaNoneSkipFirst) {
            *bo = 0; *go = 1; *ro = 2; *ao = 3; // BGRA
        } else {
            *ao = 0; *bo = 1; *go = 2; *ro = 3; // ABGR
        }
    } else {
        if (alpha == kCGImageAlphaPremultipliedFirst || alpha == kCGImageAlphaFirst || alpha == kCGImageAlphaNoneSkipFirst) {
            *ao = 0; *ro = 1; *go = 2; *bo = 3; // ARGB
        } else {
            *ro = 0; *go = 1; *bo = 2; *ao = 3; // RGBA
        }
    }
}
static bool cgimage_has_rgb_fast(CGImageRef img, int tr, int tg, int tb) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    if (w == 0 || h == 0) return false;
    if (CGImageGetBitsPerComponent(img) == 8 && CGImageGetBitsPerPixel(img) == 32) {
        CGDataProviderRef dp = CGImageGetDataProvider(img);
        CFDataRef data = dp ? CGDataProviderCopyData(dp) : NULL;
        if (data) {
            const uint8_t *bytes = CFDataGetBytePtr(data);
            size_t len = (size_t)CFDataGetLength(data);
            size_t bpr = CGImageGetBytesPerRow(img);
            int ro, go, bo, ao;
            cgimage_pixel_offsets(CGImageGetBitmapInfo(img), &ro, &go, &bo, &ao);
            bool found = false;
            size_t stepY = (h >= 32) ? 2 : 1;
            size_t stepX = (w >= 32) ? 2 : 1;
            for (size_t y = 0; y < h && !found; y += stepY) {
                size_t rowOff = y * bpr;
                if (rowOff + w * 4 > len) break;
                const uint8_t *row = bytes + rowOff;
                for (size_t x = 0; x < w; x += stepX) {
                    const uint8_t *p = row + x * 4;
                    if (abs((int)p[ro] - tr) <= 6 && abs((int)p[go] - tg) <= 6 && abs((int)p[bo] - tb) <= 6) {
                        found = true;
                        break;
                    }
                }
            }
            CFRelease(data);
            return found;
        }
    }
    return true;
}
// Detect a flat, saturated per-launch debug background color in raw 32bpp CGImage pixels.
// Scans both the top 200px tab/ribbon strip (catching 2-8px tab spacings) and a 24x24 full-frame grid.
static bool detect_debug_bg_raw(CGImageRef img, uint8_t *outR, uint8_t *outG, uint8_t *outB,
                                bool *outDarkTheme, int *outHits, int *outRegions) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    if (w < 16 || h < 8) return false;
    if (CGImageGetBitsPerComponent(img) != 8 || CGImageGetBitsPerPixel(img) != 32) return false;
    CGDataProviderRef dp = CGImageGetDataProvider(img);
    CFDataRef data = dp ? CGDataProviderCopyData(dp) : NULL;
    if (!data) return false;
    const uint8_t *bytes = CFDataGetBytePtr(data);
    size_t len = (size_t)CFDataGetLength(data);
    size_t bpr = CGImageGetBytesPerRow(img);
    int ro, go, bo, ao;
    CGBitmapInfo bi = CGImageGetBitmapInfo(img);
    uint32_t alphaInfo = bi & kCGBitmapAlphaInfoMask;
    bool checkAlpha = (alphaInfo != kCGImageAlphaNone && alphaInfo != kCGImageAlphaNoneSkipFirst &&
                       alphaInfo != kCGImageAlphaNoneSkipLast);
    cgimage_pixel_offsets(bi, &ro, &go, &bo, &ao);

    struct { uint8_t r, g, b; int hits; uint32_t xmask; uint8_t qmask; } cand[16];
    int ncand = 0;
    long neutralSum = 0;
    int neutralCnt = 0;

    // Scan densely across top 480px (Retina Ribbon + Document tabs) and bottom 300px (Dock tabs),
    // and moderately (yStep=6, xStep=2) across the middle so even 2px tab/dock spacings anywhere
    // on a 3x Retina screen are caught.
    size_t topH = h < 480 ? h : 480;
    size_t botStart = (h > 300) ? (h - 300) : topH;
    for (size_t y = 0; y < h; ) {
        size_t rowOff = y * bpr;
        if (rowOff + w * 4 > len) break;
        const uint8_t *row = bytes + rowOff;
        const uint8_t *nextRow = (y + 1 < h && (y + 1) * bpr + w * 4 <= len) ? (bytes + (y + 1) * bpr) : NULL;
        for (size_t x = 0; x + 1 < w; x += 2) {
            const uint8_t *p = row + x * 4;
            if (checkAlpha && p[ao] < 200) continue;
            uint8_t r = p[ro], g = p[go], b = p[bo];
            uint8_t mx = r > g ? (r > b ? r : b) : (g > b ? g : b);
            uint8_t mn = r < g ? (r < b ? r : b) : (g < b ? g : b);
            if ((mx - mn) < 20) {
                neutralSum += ((int)r + (int)g + (int)b) / 3;
                neutralCnt++;
                continue;
            }
            if (!is_debug_bg_rgb8(r, g, b)) continue;
            // Require at least 1 flat neighbor (horizontal or vertical within +-2) to filter icons/text
            // while still catching narrow 1-2px tab/dock spacings.
            const uint8_t *ph = row + (x + 1) * 4;
            bool flatH = (abs((int)ph[ro] - (int)r) <= 2 && abs((int)ph[go] - (int)g) <= 2 && abs((int)ph[bo] - (int)b) <= 2);
            bool flatV = false;
            if (!flatH && nextRow) {
                const uint8_t *pv = nextRow + x * 4;
                flatV = (abs((int)pv[ro] - (int)r) <= 2 && abs((int)pv[go] - (int)g) <= 2 && abs((int)pv[bo] - (int)b) <= 2);
            }
            if (!flatH && !flatV) continue;

            int bucket = (int)((x * 16) / w);
            if (bucket > 15) bucket = 15;
            uint8_t qbit = (uint8_t)(1u << ((x >= w / 2 ? 1 : 0) | (y >= h / 2 ? 2 : 0)));
            int found = -1;
            for (int c = 0; c < ncand; c++) {
                if (abs((int)cand[c].r - (int)r) <= 4 &&
                    abs((int)cand[c].g - (int)g) <= 4 &&
                    abs((int)cand[c].b - (int)b) <= 4) {
                    found = c;
                    break;
                }
            }
            if (found >= 0) {
                cand[found].hits++;
                cand[found].xmask |= (1u << bucket);
                cand[found].qmask |= qbit;
            } else if (ncand < 16) {
                cand[ncand].r = r; cand[ncand].g = g; cand[ncand].b = b;
                cand[ncand].hits = 1;
                cand[ncand].xmask = (1u << bucket);
                cand[ncand].qmask = qbit;
                ncand++;
            }
        }
        if (y < topH || y >= botStart) y += 2;
        else y += 6;
    }
    CFRelease(data);

    int bestIdx = -1;
    int bestScore = 0;
    for (int c = 0; c < ncand; c++) {
        int xregs = __builtin_popcount(cand[c].xmask);
        int quads = __builtin_popcount(cand[c].qmask);
        // Require broad spatial spread so small colored UI icons/buttons cannot poison the cache.
        bool ok = (xregs >= 3 && cand[c].hits >= 30) || (quads >= 3 && cand[c].hits >= 40);
        if (ok && cand[c].hits > bestScore) {
            bestScore = cand[c].hits;
            bestIdx = c;
        }
    }
    if (bestIdx < 0) return false;
    *outR = cand[bestIdx].r;
    *outG = cand[bestIdx].g;
    *outB = cand[bestIdx].b;
    *outDarkTheme = (neutralCnt > 20 && (neutralSum / neutralCnt) < 110);
    *outHits = cand[bestIdx].hits;
    *outRegions = __builtin_popcount(cand[bestIdx].xmask);
    return true;
}
static CGImageRef remap_debug_bg_cgimage(CGImageRef img, bool allowDetect) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    if (w == 0 || h == 0) return NULL;
    static CGColorSpaceRef cs;
    static dispatch_once_t csOnce;
    dispatch_once(&csOnce, ^{ cs = CGColorSpaceCreateDeviceRGB(); });
    const CGBitmapInfo bi = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);

    uint32_t cached = atomic_load(&g_cached_debug_rgb);
    uint8_t tr = 0, tg = 0, tb = 0;
    bool darkTheme = false;
    bool justDetected = false;

    if (cached != 0) {
        tr = (uint8_t)((cached >> 16) & 0xFF);
        tg = (uint8_t)((cached >> 8) & 0xFF);
        tb = (uint8_t)(cached & 0xFF);
        darkTheme = ((cached & 0x02000000u) != 0);
        if (cgimage_has_rgb_fast(img, (int)tr, (int)tg, (int)tb)) {
            atomic_store(&g_cached_debug_misses, 0);
        } else {
            // If cached color disappears across many large frames (e.g. Start Page -> Editor),
            // clear cache so the real Editor debug color can be detected.
            if (allowDetect && atomic_fetch_add(&g_cached_debug_misses, 1) >= 30) {
                atomic_store(&g_cached_debug_rgb, 0);
                atomic_store(&g_cached_debug_misses, 0);
                cached = 0;
            } else {
                return NULL;
            }
        }
    }

    if (cached == 0) {
        if (!allowDetect) return NULL;
        int hits = 0, regions = 0;
        if (!detect_debug_bg_raw(img, &tr, &tg, &tb, &darkTheme, &hits, &regions)) return NULL;
        uint32_t packed = 0x01000000u | (darkTheme ? 0x02000000u : 0u) |
                          ((uint32_t)tr << 16) | ((uint32_t)tg << 8) | (uint32_t)tb;
        atomic_store(&g_cached_debug_rgb, packed);
        atomic_store(&g_cached_debug_misses, 0);
        justDetected = true;
        shim_log("red-ui: cached launch debug bg rgb(%u,%u,%u) (hits=%d regions=%d theme=%s) in %zux%zu CGImage",
                 tr, tg, tb, hits, regions, darkTheme ? "dark" : "light", w, h);
    }

    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs, bi);
    if (!ctx) return NULL;
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img);
    uint32_t *px = (uint32_t *)CGBitmapContextGetData(ctx);
    if (!px) { CGContextRelease(ctx); return NULL; }
    const uint32_t replRgb = darkTheme ? 0x002E2E2Eu : 0x00ECEDF0u;
    const size_t total = w * h;
    bool changed = justDetected;
    for (size_t i = 0; i < total; i++) {
        uint32_t v = px[i];
        int b = (int)(v & 0xFF);
        int g = (int)((v >> 8) & 0xFF);
        int r = (int)((v >> 16) & 0xFF);
        if (abs(r - (int)tr) <= 6 && abs(g - (int)tg) <= 6 && abs(b - (int)tb) <= 6) {
            px[i] = (v & 0xFF000000u) | replRgb;
            changed = true;
        }
    }
    if (!changed) {
        CGContextRelease(ctx);
        return NULL;
    }
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return out;
}
// Remap tiny stretched CGImages (1x1, 2x1, 4x2, 8x4, etc.) set as contents on large CALayers.
// Observed on device: Studio/Qt sets 1x1..8x4 CGImages containing uninitialized heap-pointer
// pixels (which blink different random colors while loading and settle on one solid color)
// stretched across large Qt layers. Replace every saturated pixel with neutral #ECEDF0 without
// locking a single cached color so changing/blinking colors are all cleaned.
static CGImageRef remap_tiny_stretched_cgimage(CGImageRef img, id layer, CGRect lb) {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    if (w == 0 || h == 0 || w > 16 || h > 16) return NULL;
    static CGColorSpaceRef cs;
    static dispatch_once_t csOnce;
    dispatch_once(&csOnce, ^{ cs = CGColorSpaceCreateDeviceRGB(); });
    const CGBitmapInfo bi = (CGBitmapInfo)(kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs, bi);
    if (!ctx) return NULL;
    CGContextSetBlendMode(ctx, kCGBlendModeCopy);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img);
    uint32_t *px = (uint32_t *)CGBitmapContextGetData(ctx);
    if (!px) { CGContextRelease(ctx); return NULL; }
    size_t total = w * h;
    bool changed = false;
    uint8_t sampleR = 0, sampleG = 0, sampleB = 0;
    for (size_t i = 0; i < total; i++) {
        uint32_t v = px[i];
        uint8_t a = (uint8_t)((v >> 24) & 0xFF);
        if (a < 32) continue;
        uint8_t b = (uint8_t)(v & 0xFF);
        uint8_t g = (uint8_t)((v >> 8) & 0xFF);
        uint8_t r = (uint8_t)((v >> 16) & 0xFF);
        if (is_debug_bg_rgb8(r, g, b)) {
            if (!changed) { sampleR = r; sampleG = g; sampleB = b; }
            px[i] = (v & 0xFF000000u) | 0x00ECEDF0u;
            changed = true;
        }
    }
    if (!changed) {
        CGContextRelease(ctx);
        return NULL;
    }
    static int tiny_log = 0;
    if (tiny_log++ < 10) {
        id del = ((id (*)(id, SEL))objc_msgSend)(layer, sel_registerName("delegate"));
        shim_log("red-ui: remapped tiny %zux%zu CGImage rgb(%u,%u,%u) -> #ECEDF0 on layer(%.0fx%.0f del=%s)",
                 w, h, sampleR, sampleG, sampleB, lb.size.width, lb.size.height,
                 del ? object_getClassName(del) : "nil");
    }
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return out;
}
static void shim_layer_setcontents(id self, SEL _cmd, id contents) {
    if (contents) {
        bool isCG = (CFGetTypeID((__bridge CFTypeRef)contents) == CGImageGetTypeID());
        if (isCG) {
            size_t w = CGImageGetWidth((__bridge CGImageRef)contents);
            size_t h = CGImageGetHeight((__bridge CGImageRef)contents);
            CGRect lb = ((CGRect (*)(id, SEL))objc_msgSend)(self, sel_registerName("bounds"));
            if (w <= 16 && h <= 16 && lb.size.width >= 64.0 && lb.size.height >= 16.0) {
                CGImageRef fixed = remap_tiny_stretched_cgimage((__bridge CGImageRef)contents, self, lb);
                if (fixed) {
                    ((void (*)(id, SEL, id))g_orig_layer_setcontents)(self, _cmd, (__bridge id)fixed);
                    CGImageRelease(fixed);
                    return;
                }
            }
            bool hasCached = (atomic_load(&g_cached_debug_rgb) != 0);
            bool detectLayer = (w >= 200 && h >= 16) || (lb.size.width >= 200.0 && lb.size.height >= 16.0);
            if ((hasCached && w >= 16 && h >= 8) || (detectLayer && w >= 16 && h >= 8)) {
                CGImageRef fixed = remap_debug_bg_cgimage((__bridge CGImageRef)contents, detectLayer);
                if (fixed) {
                    ((void (*)(id, SEL, id))g_orig_layer_setcontents)(self, _cmd, (__bridge id)fixed);
                    CGImageRelease(fixed);
                    return;
                }
            }
        }
    }
    ((void (*)(id, SEL, id))g_orig_layer_setcontents)(self, _cmd, contents);
}
static int g_layer_diag_lines = 0;
static void dump_layer_tree_once(id layer, int depth) {
    if (!layer || depth > 8 || g_layer_diag_lines >= 35) return;
    CGRect f = ((CGRect (*)(id, SEL))objc_msgSend)(layer, sel_registerName("frame"));
    if (f.size.width < 4 || f.size.height < 4) return;
    CGColorRef bg = ((CGColorRef (*)(id, SEL))objc_msgSend)(layer, sel_registerName("backgroundColor"));
    id contents = ((id (*)(id, SEL))objc_msgSend)(layer, sel_registerName("contents"));
    id del = ((id (*)(id, SEL))objc_msgSend)(layer, sel_registerName("delegate"));
    if ((f.size.width >= 150 && f.size.height >= 20) && (bg || contents)) {
        char bgbuf[64] = "none";
        if (bg && CGColorGetNumberOfComponents(bg) >= 3) {
            const CGFloat *c = CGColorGetComponents(bg);
            snprintf(bgbuf, sizeof bgbuf, "rgb(%.0f,%.0f,%.0f)", c[0]*255, c[1]*255, c[2]*255);
        }
        char cbuf[96] = "no";
        if (contents) {
            if (CFGetTypeID((__bridge CFTypeRef)contents) == CGImageGetTypeID()) {
                CGImageRef ci = (__bridge CGImageRef)contents;
                snprintf(cbuf, sizeof cbuf, "CGImage(%zux%zu bpp=%zu)",
                         CGImageGetWidth(ci), CGImageGetHeight(ci), CGImageGetBitsPerPixel(ci));
            } else {
                snprintf(cbuf, sizeof cbuf, "%s", object_getClassName(contents));
            }
        }
        g_layer_diag_lines++;
        shim_log("layer[%d] %s del=%s frame=(%.0f,%.0f %.0fx%.0f) bg=%s contents=%s",
                 depth, object_getClassName(layer), del ? object_getClassName(del) : "nil",
                 f.origin.x, f.origin.y, f.size.width, f.size.height, bgbuf, cbuf);
    }
    NSArray *subs = ((NSArray *(*)(id, SEL))objc_msgSend)(layer, sel_registerName("sublayers"));
    for (id s in subs) dump_layer_tree_once(s, depth + 1);
}
static void schedule_layer_diag(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            Class appCls = NSClassFromString(@"UIApplication");
            if (!appCls) return;
            id app = ((id (*)(Class, SEL))objc_msgSend)(appCls, sel_registerName("sharedApplication"));
            NSArray *wins = app ? ((NSArray *(*)(id, SEL))objc_msgSend)(app, sel_registerName("windows")) : nil;
            for (id w in wins) {
                id lyr = ((id (*)(id, SEL))objc_msgSend)(w, sel_registerName("layer"));
                dump_layer_tree_once(lyr, 0);
            }
        });
    });
}
static void view_set_wants_layer(id self, SEL _cmd, BOOL on) {}
static BOOL view_wants_layer(id self, SEL _cmd) { return YES; }
static double view_backing_scale(id self, SEL _cmd) {
    id screen = ((id (*)(Class, SEL))objc_msgSend)(objc_getClass("UIScreen"), sel_registerName("mainScreen"));
    return ((double (*)(id, SEL))objc_msgSend)(screen, sel_registerName("scale"));
}
static CGRect view_visible_rect(id self, SEL _cmd) {
    return ((CGRect (*)(id, SEL))objc_msgSend)(self, sel_registerName("bounds"));
}
static double view_alpha_value(id self, SEL _cmd) {
    return ((double (*)(id, SEL))objc_msgSend)(self, sel_registerName("alpha"));
}
static CGPoint win_mouse_loc(id self, SEL _cmd) {
    return read_virtual_cursor();
}
static CGPoint win_pass_point(id self, SEL _cmd, CGPoint pt) { return pt; }
static CGRect win_pass_rect(id self, SEL _cmd, CGRect r) { return r; }
// AppKit's -[NSView addSubview:positioned:relativeTo:] (NSWindowAbove=1, NSWindowBelow=-1).
static void view_add_subview_positioned(id self, SEL _cmd, id view, long place, id other) {
    Class uiview = objc_getClass("UIView");
    if (!view || (uiview && ![view isKindOfClass:uiview])) return;
    if (other && uiview && ![other isKindOfClass:uiview]) other = nil;
    if (other && place == 1) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(self, sel_registerName("insertSubview:aboveSubview:"), view, other);
    } else if (other && place == -1) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(self, sel_registerName("insertSubview:belowSubview:"), view, other);
    } else {
        ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("addSubview:"), view);
    }
}
// WebKit on iOS rejects macOS-only preference keys (backspaceKeyNavigationEnabled, ...) with
// NSUnknownKeyException; ignore them.
static void wk_set_undefined(id self, SEL _cmd, id value, NSString *key) {
    shim_log("ignored %s.%s", object_getClassName(self), key.UTF8String);
}
static id wk_get_undefined(id self, SEL _cmd, NSString *key) { return nil; }
static void hook_appkit_views(void) {
    static bool views_done;
    static unsigned wk_mask;
    Class v = objc_getClass("UIView");
    if (v && !views_done) {
        views_done = true;
        class_addMethod(v, sel_registerName("setLayer:"), (IMP)view_set_layer, "v@:@");
        class_addMethod(v, sel_registerName("setWantsLayer:"), (IMP)view_set_wants_layer, "v@:c");
        class_addMethod(v, sel_registerName("wantsLayer"), (IMP)view_wants_layer, "c@:");
        class_addMethod(v, sel_registerName("backingScaleFactor"), (IMP)view_backing_scale, "d@:");
        class_addMethod(v, sel_registerName("visibleRect"), (IMP)view_visible_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
        class_addMethod(v, sel_registerName("alphaValue"), (IMP)view_alpha_value, "d@:");
        class_addMethod(v, sel_registerName("addSubview:positioned:relativeTo:"), (IMP)view_add_subview_positioned, "v@:@q@");
        Class winCls = objc_getClass("UIWindow");
        if (winCls) {
            class_addMethod(winCls, sel_registerName("mouseLocationOutsideOfEventStream"), (IMP)win_mouse_loc, "{CGPoint=dd}@:");
            class_addMethod(winCls, sel_registerName("convertPointFromScreen:"), (IMP)win_pass_point, "{CGPoint=dd}@:{CGPoint=dd}");
            class_addMethod(winCls, sel_registerName("convertPointToScreen:"), (IMP)win_pass_point, "{CGPoint=dd}@:{CGPoint=dd}");
            class_addMethod(winCls, sel_registerName("convertRectFromScreen:"), (IMP)win_pass_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:{CGRect={CGPoint=dd}{CGSize=dd}}");
            class_addMethod(winCls, sel_registerName("convertRectToScreen:"), (IMP)win_pass_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:{CGRect={CGPoint=dd}{CGSize=dd}}");
        }
        Method mvbg = class_getInstanceMethod(v, sel_registerName("setBackgroundColor:"));
        if (mvbg) {
            g_orig_view_setbg = method_getImplementation(mvbg);
            class_replaceMethod(v, sel_registerName("setBackgroundColor:"), (IMP)shim_view_setbg, method_getTypeEncoding(mvbg));
        }
        Class cal = objc_getClass("CALayer");
        if (cal) {
            // CALayer's @dynamic properties are resolved lazily via +resolveInstanceMethod:;
            // touch them on a throwaway layer so class_getInstanceMethod finds them.
            id tmp = [[cal alloc] init];
            if (tmp) {
                ((void (*)(id, SEL, id))objc_msgSend)(tmp, sel_registerName("setContents:"), nil);
                ((void (*)(id, SEL, CGColorRef))objc_msgSend)(tmp, sel_registerName("setBackgroundColor:"), NULL);
            }
            Method mlbg = class_getInstanceMethod(cal, sel_registerName("setBackgroundColor:"));
            if (mlbg) {
                g_orig_layer_setbg = method_getImplementation(mlbg);
                class_replaceMethod(cal, sel_registerName("setBackgroundColor:"), (IMP)shim_layer_setbg, method_getTypeEncoding(mlbg));
            }
            Method mlc = class_getInstanceMethod(cal, sel_registerName("setContents:"));
            if (mlc) {
                g_orig_layer_setcontents = method_getImplementation(mlc);
                class_replaceMethod(cal, sel_registerName("setContents:"), (IMP)shim_layer_setcontents, method_getTypeEncoding(mlc));
            }
            if (getenv("RBXPORT_SYNTH_AUTH")) {
                shim_log("red-ui: hooked CALayer mlbg=%p mlc=%p", (void *)mlbg, (void *)mlc);
            }
        }
        schedule_layer_diag();
    }
    static const char *const wk_classes[] = { "WKPreferences", "WKWebView", "WKWebViewConfiguration" };
    for (int i = 0; i < 3; i++) {
        if (wk_mask & (1u << i)) continue;
        Class wk = objc_getClass(wk_classes[i]);
        if (!wk) continue;
        wk_mask |= (1u << i);
        class_replaceMethod(wk, sel_registerName("setValue:forUndefinedKey:"), (IMP)wk_set_undefined, "v@:@@");
        class_replaceMethod(wk, sel_registerName("valueForUndefinedKey:"), (IMP)wk_get_undefined, "@@:@");
    }
}
static void appkit_views_image_added(const struct mach_header *mh, intptr_t slide) { hook_appkit_views(); }
__attribute__((constructor)) static void rbxport_hook_appkit_views(void) {
    _dyld_register_func_for_add_image(appkit_views_image_added);
}

// ---- BC (DXT) textures on GPUs without BC support ----
// Studio probes for BC support by creating a BC1 texture and checking for nil (macOS Metal returns
// nil); iOS Metal asserts instead. Return nil for BC formats when the device lacks BC support, so
// Studio takes its non-BC texture path.
static IMP g_newtex_orig;
static bool is_bc_format(NSUInteger f) { return (f >= 130 && f <= 143) || (f >= 150 && f <= 153); }
// macOS-only MTLStorageModeManaged (1) asserts in iOS Metal. Remap: shared for CPU-visible
// resources, private for depth/stencil and multisample textures (iOS forbids shared ones).
static bool g_dev_has_bc;
static bool is_depth_format(NSUInteger f) { return f == 250 || f == 252 || f == 253 || f == 255 || (f >= 260 && f <= 262); }
static void fix_tex_desc(id desc) {
    SEL gsm = sel_registerName("storageMode");
    if (((NSUInteger (*)(id, SEL))objc_msgSend)(desc, gsm) != 1) return;
    NSUInteger pf = ((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sel_registerName("pixelFormat"));
    NSUInteger tt = ((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sel_registerName("textureType"));
    NSUInteger mode = (is_depth_format(pf) || tt == 4 || tt == 8) ? 2 : 0;
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(desc, sel_registerName("setStorageMode:"), mode);
    static int logged;
    if (logged++ < 3) shim_log("texture storageMode managed -> %s", mode ? "private" : "shared");
}
static NSUInteger fix_res_opts(NSUInteger o) {
    if (((o >> 4) & 0xf) == 1) {
        static int logged;
        if (logged++ < 3) shim_log("buffer storageMode managed -> shared");
        o &= ~(NSUInteger)0xf0;
    }
    return o;
}
static id shim_newtex(id self, SEL _cmd, id desc) {
    NSUInteger pf = ((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sel_registerName("pixelFormat"));
    if (!g_dev_has_bc && is_bc_format(pf)) {
        static int logged;
        if (logged++ < 3) shim_log("newTextureWithDescriptor: BC pixelFormat %lu unsupported -> nil", (unsigned long)pf);
        return nil;
    }
    fix_tex_desc(desc);
    return ((id (*)(id, SEL, id))g_newtex_orig)(self, _cmd, desc);
}
static IMP g_newbuf_len, g_newbuf_bytes, g_newbuf_nocopy, g_newheap, g_buftex, g_newtex_ios;
static id shim_newbuf_len(id self, SEL _cmd, NSUInteger len, NSUInteger o) {
    return ((id (*)(id, SEL, NSUInteger, NSUInteger))g_newbuf_len)(self, _cmd, len, fix_res_opts(o));
}
static id shim_newbuf_bytes(id self, SEL _cmd, const void *b, NSUInteger len, NSUInteger o) {
    return ((id (*)(id, SEL, const void *, NSUInteger, NSUInteger))g_newbuf_bytes)(self, _cmd, b, len, fix_res_opts(o));
}
static id shim_newbuf_nocopy(id self, SEL _cmd, void *b, NSUInteger len, NSUInteger o, id dealloc) {
    return ((id (*)(id, SEL, void *, NSUInteger, NSUInteger, id))g_newbuf_nocopy)(self, _cmd, b, len, fix_res_opts(o), dealloc);
}
// Heaps, texture views and size queries validate the pixel format too: keep BC formats away.
static IMP g_heap_newtex, g_heap_newtex_off, g_heap_sizealign, g_tex_view, g_tex_view5;
static bool desc_is_bc(id desc) {
    return !g_dev_has_bc && desc && is_bc_format(((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sel_registerName("pixelFormat")));
}
static id shim_heap_newtex(id self, SEL _cmd, id desc) {
    if (desc_is_bc(desc)) { shim_log("heap newTextureWithDescriptor: BC -> nil"); return nil; }
    return ((id (*)(id, SEL, id))g_heap_newtex)(self, _cmd, desc);
}
static id shim_heap_newtex_off(id self, SEL _cmd, id desc, NSUInteger off) {
    if (desc_is_bc(desc)) { shim_log("heap newTextureWithDescriptor:offset: BC -> nil"); return nil; }
    return ((id (*)(id, SEL, id, NSUInteger))g_heap_newtex_off)(self, _cmd, desc, off);
}
typedef struct { NSUInteger size, align; } shim_size_align;
static shim_size_align shim_heap_sizealign(id self, SEL _cmd, id desc) {
    if (desc_is_bc(desc)) { shim_log("heapTextureSizeAndAlign: BC -> 0"); return (shim_size_align){0, 0}; }
    return ((shim_size_align (*)(id, SEL, id))g_heap_sizealign)(self, _cmd, desc);
}
static id shim_tex_view(id self, SEL _cmd, NSUInteger pf) {
    if (!g_dev_has_bc && is_bc_format(pf)) { shim_log("newTextureViewWithPixelFormat: BC -> nil"); return nil; }
    return ((id (*)(id, SEL, NSUInteger))g_tex_view)(self, _cmd, pf);
}
static id shim_tex_view5(id self, SEL _cmd, NSUInteger pf, NSUInteger tt, NSRange l, NSRange s) {
    if (!g_dev_has_bc && is_bc_format(pf)) { shim_log("newTextureViewWithPixelFormat:...: BC -> nil"); return nil; }
    return ((id (*)(id, SEL, NSUInteger, NSUInteger, NSRange, NSRange))g_tex_view5)(self, _cmd, pf, tt, l, s);
}
// iOS Metal asserts in -[MTLTextureDescriptor setPixelFormat:] for BC formats. Keep a valid
// placeholder in the descriptor and remember the real format, so the getter still reports BC
// and the hooks above can return nil the way macOS does.
static IMP g_desc_setpf, g_desc_getpf;
static char g_desc_bc_key;
static void shim_desc_setpf(id self, SEL _cmd, NSUInteger pf) {
    if (!g_dev_has_bc && is_bc_format(pf)) {
        static int logged;
        if (logged++ < 3) shim_log("texture descriptor: BC pixelFormat %lu kept aside", (unsigned long)pf);
        objc_setAssociatedObject(self, &g_desc_bc_key, @(pf), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ((void (*)(id, SEL, NSUInteger))g_desc_setpf)(self, _cmd, 70);
        return;
    }
    objc_setAssociatedObject(self, &g_desc_bc_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, NSUInteger))g_desc_setpf)(self, _cmd, pf);
}
static NSUInteger shim_desc_getpf(id self, SEL _cmd) {
    NSNumber *bc = objc_getAssociatedObject(self, &g_desc_bc_key);
    if (bc) return bc.unsignedIntegerValue;
    return ((NSUInteger (*)(id, SEL))g_desc_getpf)(self, _cmd);
}
static id shim_newheap(id self, SEL _cmd, id desc) {
    SEL gsm = sel_registerName("storageMode");
    if (((NSUInteger (*)(id, SEL))objc_msgSend)(desc, gsm) == 1)
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(desc, sel_registerName("setStorageMode:"), 2);
    return ((id (*)(id, SEL, id))g_newheap)(self, _cmd, desc);
}
static id shim_buftex(id self, SEL _cmd, id desc, NSUInteger off, NSUInteger bpr) {
    if (((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sel_registerName("storageMode")) == 1)
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(desc, sel_registerName("setStorageMode:"), 0);
    return ((id (*)(id, SEL, id, NSUInteger, NSUInteger))g_buftex)(self, _cmd, desc, off, bpr);
}
static id shim_newtex_ios(id self, SEL _cmd, id desc, void *surf, NSUInteger plane) {
    if (((NSUInteger (*)(id, SEL))objc_msgSend)(desc, sel_registerName("storageMode")) == 1)
        ((void (*)(id, SEL, NSUInteger))objc_msgSend)(desc, sel_registerName("setStorageMode:"), 0);
    return ((id (*)(id, SEL, id, void *, NSUInteger))g_newtex_ios)(self, _cmd, desc, surf, plane);
}
// Managed-resource sync calls that iOS objects lack: shared memory is coherent, so no-ops.
static void shim_noop_1(id self, SEL _cmd, NSRange r) {}
static void shim_noop_obj(id self, SEL _cmd, id o) {}
static void shim_noop_tex(id self, SEL _cmd, id t, NSUInteger slice, NSUInteger level) {}
static void shim_noop_uint(id self, SEL _cmd, NSUInteger v) {}
static BOOL shim_no_bool(id self, SEL _cmd) { return NO; }
static void add_noop(Class c, const char *sel, IMP imp, const char *types) {
    if (c && !class_getInstanceMethod(c, sel_registerName(sel))) class_addMethod(c, sel_registerName(sel), imp, types);
}
static IMP swizzle_dev(Class cls, const char *sel, IMP repl) {
    Method m = class_getInstanceMethod(cls, sel_registerName(sel));
    if (!m) return NULL;
    IMP orig = method_getImplementation(m);
    class_replaceMethod(cls, sel_registerName(sel), repl, method_getTypeEncoding(m));
    return orig;
}
// Studio's shader pack holds macOS metallibs (header platform 0x8001). Clear the macOS bit so iOS
// Metal accepts the container; the AIR inside is compiled by the device's GPU compiler.
static IMP g_newlib_orig;
static bool g_metal_sim;
// The AIR bitcode inside each metallib carries an LLVM target triple ("air64-apple-macosx10.11.0"),
// written as an unabbreviated MODULE_CODE_TRIPLE record: one vbr6 per character. iOS Metal refuses
// pipelines whose functions target another OS, so rewrite the characters in place to an iOS triple
// of the same length (bitstream layout unchanged).
static unsigned bc_get(const uint8_t *b, size_t bit, int n) {
    unsigned v = 0;
    for (int i = 0; i < n; i++, bit++) v |= ((b[bit >> 3] >> (bit & 7)) & 1u) << i;
    return v;
}
static void bc_put(uint8_t *b, size_t bit, int n, unsigned v) {
    for (int i = 0; i < n; i++, bit++) {
        if ((v >> i) & 1) b[bit >> 3] |= (uint8_t)(1u << (bit & 7));
        else b[bit >> 3] &= (uint8_t)~(1u << (bit & 7));
    }
}
static int bc_char(const uint8_t *b, size_t bit) { // one vbr6-encoded char (>= 32 -> two chunks), or -1
    unsigned lo = bc_get(b, bit, 6), hi = bc_get(b, bit + 6, 6);
    if (!(lo & 32) || (hi & 32)) return -1;
    return (int)((lo & 31) | (hi << 5));
}
static int retarget_triples_ex(uint8_t *m, size_t n, bool sim, const char *ver_major, bool three_part) {
    static const char pfx[] = "air64-apple-macosx";
    const size_t pl = sizeof(pfx) - 1;
    int done = 0;
    for (size_t i = 0; i + 4 <= n; i++) {
        if (memcmp(m + i, "BC\xc0\xde", 4)) continue;
        const uint8_t *bc = m + i;
        size_t avail = n - i, limit = (avail < 16384 ? avail : 16384) * 8;
        for (size_t bit = 32; bit + (pl + 1) * 12 + 6 < limit; bit++) {
            size_t k = 0;
            for (; k < pl; k++) if (bc_char(bc, bit + k * 12) != pfx[k]) break;
            if (k < pl) continue;
            unsigned len = bc_get(bc, bit - 6, 6); // numops (single vbr6 chunk for < 32)
            if (len < pl || len >= 32 || bit + len * 12 > limit) break;
            char ios[40];
            const char *suf = sim ? "-simulator" : "";
            int fill = (int)len - 15 - (int)strlen(suf);
            if (fill < 0) break;
            char ver[32] = "";
            if (fill >= 2) {
                const char *vm = (ver_major && strlen(ver_major) == 2) ? ver_major : "12";
                if (three_part && fill >= 6) {
                    snprintf(ver, sizeof ver, "%s.0.", vm);
                    for (int f = 5; f < fill; f++) strcat(ver, "0");
                } else {
                    strcpy(ver, vm);
                    for (int f = 2; f < fill; f++) strcat(ver, f == 2 ? "." : "0");
                }
            } else if (fill == 1) {
                strcpy(ver, "9");
            }
            snprintf(ios, sizeof ios, "air64-apple-ios%s%s", ver, suf);
            if (strlen(ios) != len) break;
            for (unsigned c = 0; c < len; c++) {
                bc_put((uint8_t *)bc, bit + c * 12, 6, ((unsigned)ios[c] & 31) | 32);
                bc_put((uint8_t *)bc, bit + c * 12 + 6, 6, (unsigned)ios[c] >> 5);
            }
            static int logged;
            if (logged++ < 4) shim_log("metallib: AIR triple -> %s", ios);
            done++;
            break;
        }
    }
    return done;
}
// Each function entry in a metallib's function list carries a HASH tag: SHA-256 of that function's
// bitcode module (MDSZ bytes at bitcodeOffset + OFFT[2]). Metal's compiler request rejects the
// library as "Corrupted" when it no longer matches, so recompute it after patching the bitcode.
static uint64_t rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }
static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static uint16_t rd16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static int rehash_functions(uint8_t *m, size_t n, int *stale_before) {
    if (n < 88) return -1;
    uint64_t fl = rd64(m + 24), fls = rd64(m + 32), bco = rd64(m + 72), bcs = rd64(m + 80);
    if (fl + 4 > n || fls > n - fl - 4 || bco > n || bcs > n - bco) return -1;
    uint32_t cnt = rd32(m + fl);
    size_t pos = fl + 4, end = fl + 4 + fls; // the header size excludes the u32 count
    int fixed = 0;
    for (uint32_t i = 0; i < cnt && pos + 4 <= end; i++) {
        uint32_t esz = rd32(m + pos);
        if (esz < 4 || esz > end - pos) return -2;
        size_t t = pos + 4, te = pos + esz;
        uint8_t *hash = NULL; uint64_t mdsz = 0, boff = UINT64_MAX;
        while (t + 4 <= te) {
            if (!memcmp(m + t, "ENDT", 4)) break;
            if (t + 6 > te) break;
            uint16_t len = rd16(m + t + 4);
            const uint8_t *d = m + t + 6;
            if (t + 6 + len > te) break;
            if (!memcmp(m + t, "HASH", 4) && len == 32) hash = (uint8_t *)d;
            else if (!memcmp(m + t, "MDSZ", 4) && len == 8) mdsz = rd64(d);
            else if (!memcmp(m + t, "OFFT", 4) && len == 24) boff = rd64(d + 16);
            t += 6 + len;
        }
        if (hash && boff != UINT64_MAX && mdsz && boff <= bcs && mdsz <= bcs - boff) {
            uint8_t h[32];
            CC_SHA256(m + bco + boff, (CC_LONG)mdsz, h);
            if (memcmp(h, hash, 32)) { memcpy(hash, h, 32); fixed++; }
        }
        pos += esz;
    }
    (void)stale_before;
    return fixed;
}
static int g_mtlb_mode = -1;
static id try_newlib_mode(id self, SEL _cmd, const void *p, size_t n, dispatch_data_t orig_data, int mode, NSError **err) {
    if (mode == 5) {
        return ((id (*)(id, SEL, dispatch_data_t, NSError **))g_newlib_orig)(self, _cmd, orig_data, err);
    }
    void *copy = malloc(n);
    if (!copy) return nil;
    memcpy(copy, p, n);
    uint8_t *b = (uint8_t *)copy;
    b[5] &= 0x7f;
    if (g_metal_sim) {
        b[11] = 0x87;
        int rt = retarget_triples_ex(b, n, true, "12", false);
        int rh = rehash_functions(b, n, NULL);
        static int lh;
        if (lh++ < 6) shim_log("metallib %zu bytes: %d triples retargeted, %d hashes updated", n, rt, rh);
    } else {
        int rt = 0;
        if (mode == 0) {
            b[11] = 0x82; b[12] = 12; b[13] = 0; b[14] = 0; b[15] = 0;
            rt = retarget_triples_ex(b, n, false, "12", true);
        } else if (mode == 1) {
            b[11] = 0x82;
            rt = retarget_triples_ex(b, n, false, "12", false);
        } else if (mode == 2) {
            b[11] = 0x00; b[12] = 0; b[13] = 0; b[14] = 0; b[15] = 0;
            rt = retarget_triples_ex(b, n, false, "12", true);
        } else if (mode == 3) {
            b[11] = 0x82; b[12] = 16; b[13] = 0; b[14] = 0; b[15] = 0;
            rt = retarget_triples_ex(b, n, false, "16", true);
        } else if (mode == 4) {
            b[11] = 0x82; b[12] = 12; b[13] = 0; b[14] = 0; b[15] = 0;
        } else if (mode == 6) {
            b[8] = 6; b[11] = 0x82; b[12] = 12; b[13] = 0; b[14] = 0; b[15] = 0;
            rt = retarget_triples_ex(b, n, false, "12", true);
        } else if (mode == 7) {
            b[11] = 0x00; b[12] = 0; b[13] = 0; b[14] = 0; b[15] = 0;
        }
        int rh = rehash_functions(b, n, NULL);
        static int lh;
        if (lh++ < 8) shim_log("metallib mode %d (%zu bytes): %d triples, %d hashes", mode, n, rt, rh);
    }
    dispatch_data_t patched = dispatch_data_create(copy, n, NULL, DISPATCH_DATA_DESTRUCTOR_FREE);
    return ((id (*)(id, SEL, dispatch_data_t, NSError **))g_newlib_orig)(self, _cmd, patched, err);
}
static id shim_newlib(id self, SEL _cmd, dispatch_data_t data, NSError **err) {
    const void *p = NULL; size_t n = 0;
    dispatch_data_t map = dispatch_data_create_map(data, &p, &n);
    id r = nil;
    bool mtlb = n > 16 && memcmp(p, "MTLB", 4) == 0;
    if (mtlb && !(((const uint8_t *)p)[5] & 0x80)) {
        static int nl;
        const uint8_t *h = p;
        if (nl++ < 8) shim_log("newLibraryWithData: non-macOS metallib (%zu bytes) hdr %02x%02x %02x%02x os %02x", n, h[4], h[5], h[6], h[7], h[11]);
    }
    uint8_t want_os = g_metal_sim ? 0x87 : 0x82;
    if (mtlb && n > 16 && ((((const uint8_t *)p)[5] & 0x80) || ((const uint8_t *)p)[11] != want_os)) {
        if (g_metal_sim || g_mtlb_mode >= 0) {
            r = try_newlib_mode(self, _cmd, p, n, data, g_metal_sim ? 0 : g_mtlb_mode, err);
        } else {
            NSError *last_err = nil;
            for (int m = 0; m <= 7; m++) {
                NSError *me = nil;
                r = try_newlib_mode(self, _cmd, p, n, data, m, &me);
                if (r) {
                    g_mtlb_mode = m;
                    shim_log("newLibraryWithData: device metallib mode %d succeeded (%zu bytes)", m, n);
                    break;
                }
                last_err = me;
                shim_log("newLibraryWithData: device metallib mode %d FAILED: %s", m,
                         me ? me.localizedDescription.UTF8String : "(no error)");
            }
            if (!r && err) *err = last_err;
        }
        static int logged;
        if (logged++ < 3)
            shim_log("newLibraryWithData: macOS metallib (%zu bytes) retargeted -> %s%s", n, r ? "ok" : "FAILED ",
                     (!r && err && *err) ? (*err).localizedDescription.UTF8String : "");
    } else {
        r = ((id (*)(id, SEL, dispatch_data_t, NSError **))g_newlib_orig)(self, _cmd, data, err);
    }
    (void)map;
    return r;
}
// Diagnostics: which pipelines fail and which libraries are compiled from source at runtime.
static IMP g_newrps, g_newlibsrc;
static id shim_newrps(id self, SEL _cmd, id desc, NSError **err) {
    id r = ((id (*)(id, SEL, id, NSError **))g_newrps)(self, _cmd, desc, err);
    if (!r) {
        id vf = ((id (*)(id, SEL))objc_msgSend)(desc, sel_registerName("vertexFunction"));
        id ff = ((id (*)(id, SEL))objc_msgSend)(desc, sel_registerName("fragmentFunction"));
        id vn = vf ? ((id (*)(id, SEL))objc_msgSend)(vf, sel_registerName("name")) : nil;
        id fn = ff ? ((id (*)(id, SEL))objc_msgSend)(ff, sel_registerName("name")) : nil;
        shim_log("render pipeline FAILED vs=%s (%s) fs=%s (%s): %s", vn ? [vn UTF8String] : "-", vf ? class_getName(object_getClass(vf)) : "",
                 fn ? [fn UTF8String] : "-", ff ? class_getName(object_getClass(ff)) : "",
                 (err && *err) ? [[*err localizedDescription] UTF8String] : "");
    }
    return r;
}
static id shim_newlibsrc(id self, SEL _cmd, NSString *src, id opts, NSError **err) {
    id r = ((id (*)(id, SEL, id, id, NSError **))g_newlibsrc)(self, _cmd, src, opts, err);
    static int n;
    if (n++ < 10)
        shim_log("newLibraryWithSource (%lu chars) -> %s %s | %.300s", (unsigned long)src.length, r ? "ok" : "FAILED",
                 (!r && err && *err) ? [[*err localizedDescription] UTF8String] : "", src.UTF8String);
    return r;
}
// Diagnostics: Studio's main thread waits for GPU frame completions; log whether they happen.
static IMP g_cb_commit, g_cb_addcompleted, g_cb_render_encoder;
static _Atomic long g_commits, g_completions;
static _Atomic int g_app_in_background;
static _Atomic int g_bg_err_logged;
static void shim_cb_commit(id self, SEL _cmd) {
    long n = ++g_commits;
    if (n <= 5 || n % 300 == 0 || (n > 320 && n < 380)) shim_log("cb commit #%ld (completed %ld)", n, (long)g_completions);
    ((void (*)(id, SEL))g_cb_commit)(self, _cmd);
}
static os_unfair_lock g_seen_tex_lock = OS_UNFAIR_LOCK_INIT;
static uintptr_t g_seen_tex[512];
static size_t g_seen_tex_idx;
static bool tex_mark_seen(id tex) {
    uintptr_t p = (uintptr_t)tex;
    bool found = false;
    os_unfair_lock_lock(&g_seen_tex_lock);
    for (size_t i = 0; i < 512; i++) {
        if (g_seen_tex[i] == p) { found = true; break; }
    }
    if (!found) {
        g_seen_tex[g_seen_tex_idx++ & 511] = p;
    }
    os_unfair_lock_unlock(&g_seen_tex_lock);
    return found;
}
static id shim_cb_render_encoder(id self, SEL _cmd, id desc) {
    if (desc) {
        id cas = ((id (*)(id, SEL))objc_msgSend)(desc, sel_registerName("colorAttachments"));
        if (cas) {
            SEL idxSel = sel_registerName("objectAtIndexedSubscript:");
            SEL texSel = sel_registerName("texture");
            SEL laSel = sel_registerName("loadAction");
            SEL setLaSel = sel_registerName("setLoadAction:");
            for (NSUInteger i = 0; i < 4; i++) {
                id ca = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(cas, idxSel, i);
                if (!ca) continue;
                id tex = ((id (*)(id, SEL))objc_msgSend)(ca, texSel);
                if (!tex) continue;
                bool wasSeen = tex_mark_seen(tex);
                NSUInteger la = ((NSUInteger (*)(id, SEL))objc_msgSend)(ca, laSel);
                if (la == 0 || (la == 1 && !wasSeen)) { // Avoid uninitialized TBDR tile / VRAM noise
                    SHIM_ONCE(la == 0 ? "metal: converted MTLLoadActionDontCare -> MTLLoadActionClear"
                                      : "metal: converted unseen MTLLoadActionLoad -> MTLLoadActionClear");
                    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(ca, setLaSel, 2);
                    typedef struct { double red, green, blue, alpha; } RbxMTLClearColor;
                    RbxMTLClearColor cc = { 0.0, 0.0, 0.0, 0.0 };
                    ((void (*)(id, SEL, RbxMTLClearColor))objc_msgSend)(ca, sel_registerName("setClearColor:"), cc);
                }
            }
        }
    }
    return ((id (*)(id, SEL, id))g_cb_render_encoder)(self, _cmd, desc);
}
static void shim_cb_addcompleted(id self, SEL _cmd, void (^handler)(id)) {
    void (^wrapped)(id) = ^(id cb) {
        long n = ++g_completions;
        long st = ((long (*)(id, SEL))objc_msgSend)(cb, sel_registerName("status"));
        if (st == 5 && atomic_load(&g_app_in_background)) {
            if (atomic_exchange(&g_bg_err_logged, 1) == 0) {
                id e = ((id (*)(id, SEL))objc_msgSend)(cb, sel_registerName("error"));
                shim_log("cb completed #%ld status 5 (background, further bg errors suppressed) %s",
                         n, e ? [[e description] UTF8String] : "");
            }
        } else if (n <= 5 || n % 300 == 0 || st == 5 || (n > 320 && n < 380)) {
            id e = ((id (*)(id, SEL))objc_msgSend)(cb, sel_registerName("error"));
            shim_log("cb completed #%ld status %ld %s", n, st, e ? [[e description] UTF8String] : "");
        }
        if (handler) handler(cb);
    };
    ((void (*)(id, SEL, id))g_cb_addcompleted)(self, _cmd, wrapped);
}
// Studio's macOS renderer requires a Mac GPU family / macOS feature set and otherwise reports
// "graphics card does not meet minimum requirements". Apple-silicon iPhones have the same GPU
// generation as M-series Macs (BC formats are handled separately), so answer yes for those.
static IMP g_supfam, g_supfs;
static BOOL shim_supfam(id self, SEL _cmd, NSInteger fam) {
    BOOL r = g_supfam ? ((BOOL (*)(id, SEL, NSInteger))g_supfam)(self, _cmd, fam) : NO;
    BOOL mac = fam == 2001 || fam == 2002 || fam == 4001 || fam == 4002;
    static int n;
    if (n++ < 24) shim_log("supportsFamily:%ld -> %d%s", (long)fam, r, (!r && mac) ? " (spoofed yes)" : "");
    return r || mac;
}
static BOOL shim_supfs(id self, SEL _cmd, NSUInteger fs) {
    BOOL r = g_supfs ? ((BOOL (*)(id, SEL, NSUInteger))g_supfs)(self, _cmd, fs) : NO;
    BOOL mac = fs >= 10000 && fs <= 10005;
    static int n;
    if (n++ < 24) shim_log("supportsFeatureSet:%lu -> %d%s", (unsigned long)fs, r, (!r && mac) ? " (spoofed yes)" : "");
    return r || mac;
}
static id g_diag_win;
static _Atomic int g_diag_shown;
static _Atomic int g_studio_started;
static void schedule_device_diag(void);
void rbxport_notify_studio_started(void) {
    atomic_store(&g_studio_started, 1);
    schedule_device_diag();
}
static void dismiss_diag_win(void) {
    if (!g_diag_win) return;
    id diag = g_diag_win;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(diag, sel_registerName("setHidden:"), YES);
    g_diag_win = nil;
    Class appCls = NSClassFromString(@"UIApplication");
    id app = appCls ? ((id (*)(Class, SEL))objc_msgSend)(appCls, sel_registerName("sharedApplication")) : nil;
    NSArray *wins = app ? ((NSArray *(*)(id, SEL))objc_msgSend)(app, sel_registerName("windows")) : nil;
    id fallback = nil;
    for (id w in wins) {
        if (w == diag) continue;
        BOOL hidden = ((BOOL (*)(id, SEL))objc_msgSend)(w, sel_registerName("isHidden"));
        if (hidden) continue;
        const char *cname = class_getName(object_getClass(w));
        if (strcmp(cname, "RbxMobileControlsWindow") == 0) continue;
        if (strstr(cname, "QUIWindow")) {
            ((void (*)(id, SEL))objc_msgSend)(w, sel_registerName("makeKeyWindow"));
            return;
        }
        fallback = w;
    }
    if (fallback) ((void (*)(id, SEL))objc_msgSend)(fallback, sel_registerName("makeKeyWindow"));
}
static void show_device_diag_now(const char *trigger) {
    if (g_metal_sim || getenv("RBXPORT_SYNTH_AUTH")) return;
    if (!atomic_load(&g_studio_started)) return;
    if (g_commits > 0) return;
    if (atomic_exchange(&g_diag_shown, 1) != 0) return;
    NSString *trig = trigger ? [NSString stringWithUTF8String:trigger] : @"timeout";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_commits > 0) { atomic_store(&g_diag_shown, 0); return; }
        NSMutableString *msg = [NSMutableString stringWithFormat:@"[%@] commits=%ld\n", trig, (long)g_commits];
        int hc = atomic_load(&g_diag_head_count);
        if (hc > 8) hc = 8;
        for (int i = 0; i < hc; i++) [msg appendFormat:@"%s\n", g_diag_head[i]];
        int tc = atomic_load(&g_diag_tail_count);
        int start = tc > 16 ? tc - 16 : 0;
        if (start > 0) [msg appendFormat:@"... (%d omitted) ...\n", start];
        for (int i = start; i < tc; i++) [msg appendFormat:@"%s\n", g_diag_tail[i & 15]];
        if (hc == 0 && tc == 0) [msg appendString:@"(no Metal/throw logs captured)"];

        Class appCls = NSClassFromString(@"UIApplication");
        Class winCls = NSClassFromString(@"UIWindow");
        Class vcCls = NSClassFromString(@"UIViewController");
        Class acCls = NSClassFromString(@"UIAlertController");
        Class aaCls = NSClassFromString(@"UIAlertAction");
        Class scrCls = NSClassFromString(@"UIScreen");
        if (!appCls || !winCls || !vcCls || !acCls || !aaCls || !scrCls) {
            atomic_store(&g_diag_shown, 0);
            return;
        }
        id app = ((id (*)(Class, SEL))objc_msgSend)(appCls, sel_registerName("sharedApplication"));
        id scene = nil;
        if (app && [app respondsToSelector:sel_registerName("connectedScenes")]) {
            NSSet *scenes = ((NSSet *(*)(id, SEL))objc_msgSend)(app, sel_registerName("connectedScenes"));
            Class wsCls = NSClassFromString(@"UIWindowScene");
            for (id s in scenes) {
                if (wsCls && [s isKindOfClass:wsCls]) { scene = s; break; }
            }
        }
        id win = nil;
        if (scene) {
            win = ((id (*)(id, SEL, id))objc_msgSend)([winCls alloc], sel_registerName("initWithWindowScene:"), scene);
        } else {
            id scr = ((id (*)(Class, SEL))objc_msgSend)(scrCls, sel_registerName("mainScreen"));
            CGRect b = scr ? ((CGRect (*)(id, SEL))objc_msgSend)(scr, sel_registerName("bounds")) : (CGRect){{0, 0}, {390, 844}};
            win = ((id (*)(id, SEL, CGRect))objc_msgSend)([winCls alloc], sel_registerName("initWithFrame:"), b);
        }
        if (!win) { atomic_store(&g_diag_shown, 0); return; }
        id vc = [[vcCls alloc] init];
        ((void (*)(id, SEL, double))objc_msgSend)(win, sel_registerName("setWindowLevel:"), 1000000.0);
        ((void (*)(id, SEL, id))objc_msgSend)(win, sel_registerName("setRootViewController:"), vc);
        ((void (*)(id, SEL))objc_msgSend)(win, sel_registerName("makeKeyAndVisible"));
        g_diag_win = win;

        id ac = ((id (*)(Class, SEL, id, id, NSInteger))objc_msgSend)(
            acCls, sel_registerName("alertControllerWithTitle:message:preferredStyle:"),
            @"RbxPort Metal Diag", msg, 1);
        id copyAct = ((id (*)(Class, SEL, id, NSInteger, void (^)(id)))objc_msgSend)(
            aaCls, sel_registerName("actionWithTitle:style:handler:"),
            @"Copy", 0, ^(id a) {
                (void)a;
                Class pbCls = NSClassFromString(@"UIPasteboard");
                id pb = pbCls ? ((id (*)(Class, SEL))objc_msgSend)(pbCls, sel_registerName("generalPasteboard")) : nil;
                if (pb) ((void (*)(id, SEL, id))objc_msgSend)(pb, sel_registerName("setString:"), msg);
                dismiss_diag_win();
            });
        id okAct = ((id (*)(Class, SEL, id, NSInteger, void (^)(id)))objc_msgSend)(
            aaCls, sel_registerName("actionWithTitle:style:handler:"),
            @"Close", 1, ^(id a) {
                (void)a;
                dismiss_diag_win();
            });
        ((void (*)(id, SEL, id))objc_msgSend)(ac, sel_registerName("addAction:"), copyAct);
        ((void (*)(id, SEL, id))objc_msgSend)(ac, sel_registerName("addAction:"), okAct);
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
            vc, sel_registerName("presentViewController:animated:completion:"), ac, YES, nil);
    });
}
void rbxport_on_throw(const char *type, const char *what) {
    (void)type;
    if (g_metal_sim || getenv("RBXPORT_SYNTH_AUTH") || !atomic_load(&g_studio_started) || g_commits > 0 || !what) return;
    if (strstr(what, "Metal") || strstr(what, "metal") || strstr(what, "View is not") ||
        strstr(what, "shader") || strstr(what, "Shader") || strstr(what, "OpenGL") ||
        strstr(what, "graphics") || strstr(what, "Graphics") || strstr(what, "framebuffer") ||
        strstr(what, "Render")) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            show_device_diag_now("gfx-throw");
        });
    }
}
static void schedule_device_diag(void) {
    if (!atomic_load(&g_studio_started)) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (g_metal_sim || getenv("RBXPORT_SYNTH_AUTH")) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            show_device_diag_now("45s-0frames");
        });
    });
}

static void patch_device(id dev) {
    if (!dev) return;
    @synchronized ([NSObject class]) {
        Class cls = object_getClass(dev);
        // MTLSim* normally, but MTLDebugDevice wraps it under API validation: also check the sim env.
        g_metal_sim = strncmp(class_getName(cls), "MTLSim", 6) == 0 || getenv("SIMULATOR_UDID") || getenv("SIMULATOR_DEVICE_NAME");
        if (!g_newlib_orig) {
            SEL ls = sel_registerName("newLibraryWithData:error:");
            Method lm = class_getInstanceMethod(cls, ls);
            if (lm) {
                g_newlib_orig = method_getImplementation(lm);
                class_replaceMethod(cls, ls, (IMP)shim_newlib, method_getTypeEncoding(lm));
            }
        }
        if (g_newtex_orig) return;
        add_noop(cls, "isLowPower", (IMP)shim_no_bool, "B@:");
        add_noop(cls, "isRemovable", (IMP)shim_no_bool, "B@:");
        add_noop(cls, "isHeadless", (IMP)shim_no_bool, "B@:");
        add_noop(cls, "isDepth24Stencil8PixelFormatSupported", (IMP)shim_no_bool, "B@:");
        add_noop(cls, "isBCTextureCompressionSupported", (IMP)shim_no_bool, "B@:");
        Class ml = NSClassFromString(@"CAMetalLayer");
        if (ml) {
            add_noop(ml, "displaySyncEnabled", (IMP)shim_no_bool, "B@:");
            add_noop(ml, "setDisplaySyncEnabled:", (IMP)shim_noop_uint, "v@:B");
        }
        schedule_device_diag();
        g_newrps = swizzle_dev(cls, "newRenderPipelineStateWithDescriptor:error:", (IMP)shim_newrps);
        g_newlibsrc = swizzle_dev(cls, "newLibraryWithSource:options:error:", (IMP)shim_newlibsrc);
        SEL bcq = sel_registerName("supportsBCTextureCompression");
        g_dev_has_bc = [dev respondsToSelector:bcq] && ((BOOL (*)(id, SEL))objc_msgSend)(dev, bcq);
        g_newtex_orig = swizzle_dev(cls, "newTextureWithDescriptor:", (IMP)shim_newtex);
        g_newtex_ios = swizzle_dev(cls, "newTextureWithDescriptor:iosurface:plane:", (IMP)shim_newtex_ios);
        g_newbuf_len = swizzle_dev(cls, "newBufferWithLength:options:", (IMP)shim_newbuf_len);
        g_newbuf_bytes = swizzle_dev(cls, "newBufferWithBytes:length:options:", (IMP)shim_newbuf_bytes);
        g_newbuf_nocopy = swizzle_dev(cls, "newBufferWithBytesNoCopy:length:options:deallocator:", (IMP)shim_newbuf_nocopy);
        g_newheap = swizzle_dev(cls, "newHeapWithDescriptor:", (IMP)shim_newheap);
        g_supfam = swizzle_dev(cls, "supportsFamily:", (IMP)shim_supfam);
        g_supfs = swizzle_dev(cls, "supportsFeatureSet:", (IMP)shim_supfs);
        shim_log("device %s: BC %s; managed storage remapped", class_getName(cls), g_dev_has_bc ? "yes" : "no (BC textures disabled)");
        // Find the concrete buffer and blit-encoder classes and give them the macOS sync calls.
        void *buf = ((void *(*)(id, SEL, NSUInteger, NSUInteger))objc_msgSend)(dev, sel_registerName("newBufferWithLength:options:"), 16, 0);
        if (buf) {
            Class bc = object_getClass((__bridge id)buf);
            add_noop(bc, "didModifyRange:", (IMP)shim_noop_1, "v@:{_NSRange=QQ}");
            g_buftex = swizzle_dev(bc, "newTextureWithDescriptor:offset:bytesPerRow:", (IMP)shim_buftex);
            CFRelease(buf);
        }
        if (!g_dev_has_bc) {
            id dd = [[NSClassFromString(@"MTLTextureDescriptor") alloc] init];
            if (dd) {
                Class dc = object_getClass(dd);
                g_desc_setpf = swizzle_dev(dc, "setPixelFormat:", (IMP)shim_desc_setpf);
                g_desc_getpf = swizzle_dev(dc, "pixelFormat", (IMP)shim_desc_getpf);
                shim_log("texture descriptor %s: BC formats kept aside", class_getName(dc));
            }
            g_heap_sizealign = swizzle_dev(cls, "heapTextureSizeAndAlignWithDescriptor:", (IMP)shim_heap_sizealign);
            id hd = [[NSClassFromString(@"MTLHeapDescriptor") alloc] init];
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(hd, sel_registerName("setSize:"), 1u << 16);
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(hd, sel_registerName("setStorageMode:"), 2);
            void *heap = hd ? ((void *(*)(id, SEL, id))objc_msgSend)(dev, sel_registerName("newHeapWithDescriptor:"), hd) : NULL;
            if (heap) {
                Class hc = object_getClass((__bridge id)heap);
                g_heap_newtex = swizzle_dev(hc, "newTextureWithDescriptor:", (IMP)shim_heap_newtex);
                g_heap_newtex_off = swizzle_dev(hc, "newTextureWithDescriptor:offset:", (IMP)shim_heap_newtex_off);
                shim_log("heap %s: BC textures -> nil", class_getName(hc));
                CFRelease(heap);
            }
            id td = ((id (*)(id, SEL, NSUInteger, NSUInteger, NSUInteger, BOOL))objc_msgSend)(
                NSClassFromString(@"MTLTextureDescriptor"),
                sel_registerName("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"), 70, 4, 4, NO);
            void *tex = td ? ((void *(*)(id, SEL, id))objc_msgSend)(dev, sel_registerName("newTextureWithDescriptor:"), td) : NULL;
            if (tex) {
                Class tc = object_getClass((__bridge id)tex);
                g_tex_view = swizzle_dev(tc, "newTextureViewWithPixelFormat:", (IMP)shim_tex_view);
                g_tex_view5 = swizzle_dev(tc, "newTextureViewWithPixelFormat:textureType:levels:slices:", (IMP)shim_tex_view5);
                shim_log("texture %s: BC views -> nil", class_getName(tc));
                CFRelease(tex);
            }
        }
        void *q = ((void *(*)(id, SEL))objc_msgSend)(dev, sel_registerName("newCommandQueue"));
        id cb = q ? ((id (*)(id, SEL))objc_msgSend)((__bridge id)q, sel_registerName("commandBuffer")) : nil;
        if (cb) {
            Class cbc = object_getClass(cb);
            g_cb_commit = swizzle_dev(cbc, "commit", (IMP)shim_cb_commit);
            g_cb_addcompleted = swizzle_dev(cbc, "addCompletedHandler:", (IMP)shim_cb_addcompleted);
            g_cb_render_encoder = swizzle_dev(cbc, "renderCommandEncoderWithDescriptor:", (IMP)shim_cb_render_encoder);
            shim_log("command buffer %s: commit/completion/clear-dontcare logging on", class_getName(cbc));
            static dispatch_once_t bgOnce;
            dispatch_once(&bgOnce, ^{
                NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
                [nc addObserverForName:@"UIApplicationDidEnterBackgroundNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
                    (void)n;
                    atomic_store(&g_app_in_background, 1);
                    atomic_store(&g_bg_err_logged, 0);
                }];
                [nc addObserverForName:@"UIApplicationWillEnterForegroundNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
                    (void)n;
                    atomic_store(&g_app_in_background, 0);
                }];
                [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification" object:nil queue:nil usingBlock:^(NSNotification *n) {
                    (void)n;
                    atomic_store(&g_app_in_background, 0);
                }];
            });
        }
        id enc = cb ? ((id (*)(id, SEL))objc_msgSend)(cb, sel_registerName("blitCommandEncoder")) : nil;
        if (enc) {
            Class ec = object_getClass(enc);
            add_noop(ec, "synchronizeResource:", (IMP)shim_noop_obj, "v@:@");
            add_noop(ec, "synchronizeTexture:slice:level:", (IMP)shim_noop_tex, "v@:@QQ");
            ((void (*)(id, SEL))objc_msgSend)(enc, sel_registerName("endEncoding"));
            shim_log("blit encoder %s: managed sync calls are no-ops", class_getName(ec));
        }
        if (cb) {
            id rpd0 = [[NSClassFromString(@"MTLRenderPassDescriptor") alloc] init];
            if (rpd0) {
                id ca = ((id (*)(id, SEL))objc_msgSend)(rpd0, sel_registerName("colorAttachments"));
                id ca0 = ca ? ((id (*)(id, SEL, NSUInteger))objc_msgSend)(ca, sel_registerName("objectAtIndexedSubscript:"), 0) : nil;
                if (ca0) {
                    static IMP g_orig_setclear;
                    if (!g_orig_setclear) {
                        typedef struct { double r, g, b, a; } rbx_clear_t;
                        Class cac = object_getClass(ca0);
                        Method m = class_getInstanceMethod(cac, sel_registerName("setClearColor:"));
                        if (m) {
                            g_orig_setclear = method_getImplementation(m);
                            IMP repl = imp_implementationWithBlock(^(id self_, rbx_clear_t cc) {
                                if (is_crimson_rgbf(cc.r, cc.g, cc.b)) {
                                    SHIM_ONCE("red-ui: remapped #CF1748 in MTL setClearColor:");
                                    cc.r = 0.925; cc.g = 0.929; cc.b = 0.941;
                                }
                                ((void (*)(id, SEL, rbx_clear_t))g_orig_setclear)(self_, sel_registerName("setClearColor:"), cc);
                            });
                            class_replaceMethod(cac, sel_registerName("setClearColor:"), repl, method_getTypeEncoding(m));
                        }
                    }
                }
            }
        }
        if (g_metal_sim && cb) {
            id rpd = [[NSClassFromString(@"MTLRenderPassDescriptor") alloc] init];
            id td = ((id (*)(id, SEL, NSUInteger, NSUInteger, NSUInteger, BOOL))objc_msgSend)(
                NSClassFromString(@"MTLTextureDescriptor"),
                sel_registerName("texture2DDescriptorWithPixelFormat:width:height:mipmapped:"), 70, 4, 4, NO);
            void *tex = td ? ((void *(*)(id, SEL, id))objc_msgSend)(dev, sel_registerName("newTextureWithDescriptor:"), td) : NULL;
            if (rpd && tex) {
                id ca = ((id (*)(id, SEL))objc_msgSend)(rpd, sel_registerName("colorAttachments"));
                id ca0 = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(ca, sel_registerName("objectAtIndexedSubscript:"), 0);
                ((void (*)(id, SEL, id))objc_msgSend)(ca0, sel_registerName("setTexture:"), (__bridge id)tex);
                id renc = ((id (*)(id, SEL, id))objc_msgSend)(cb, sel_registerName("renderCommandEncoderWithDescriptor:"), rpd);
                if (renc) {
                    Class rc = object_getClass(renc);
                    swizzle_dev(rc, "setDepthClipMode:", (IMP)shim_noop_uint);
                    ((void (*)(id, SEL))objc_msgSend)(renc, sel_registerName("endEncoding"));
                    shim_log("render encoder %s: setDepthClipMode: -> no-op (sim)", class_getName(rc));
                }
            }
            if (tex) CFRelease(tex);
        }
        if (q) CFRelease(q);
    }
}
// Export MTLCreateSystemDefaultDevice directly from RbxShimCore (re-exported by ShimMetal before
// Metal) instead of relying on __DATA,__interpose across dlopen() on real iOS devices.
id MTLCreateSystemDefaultDevice(void) __attribute__((ns_returns_retained));
id MTLCreateSystemDefaultDevice(void) {
    void *metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_NOLOAD);
    if (!metal) metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY);
    CFTypeRef (*real)(void) = metal ? (CFTypeRef (*)(void))dlsym(metal, "MTLCreateSystemDefaultDevice") : NULL;
    if (!real || (void *)real == (void *)MTLCreateSystemDefaultDevice) {
        real = (CFTypeRef (*)(void))dlsym(RTLD_NEXT, "MTLCreateSystemDefaultDevice");
    }
    id d = (real && (void *)real != (void *)MTLCreateSystemDefaultDevice) ? CFBridgingRelease(real()) : nil;
    static int logged = 0;
    if (!d || !logged) {
        logged = 1;
        shim_log("MTLCreateSystemDefaultDevice: metal=%p real=%p self=%p dev=%p",
                 metal, (void *)real, (void *)MTLCreateSystemDefaultDevice, (__bridge void *)d);
    }
    patch_device(d);
    return d;
}
// MTLCopyAllDevices only exists from iOS 18; iOS 16 dyld refuses to load anything that binds it.
// The port routes Studio's import here (it is missing from the iOS 16.2 runtime), so look the real
// one up at run time and fall back to the single system device.
NSArray *shim_MTLCopyAllDevices(void) __asm__("_MTLCopyAllDevices") __attribute__((ns_returns_retained));
NSArray *shim_MTLCopyAllDevices(void) {
    void *metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_NOLOAD);
    CFArrayRef (*real)(void) = metal ? (CFArrayRef (*)(void))dlsym(metal, "MTLCopyAllDevices") : NULL;
    if (real && (void *)real != (void *)shim_MTLCopyAllDevices) {
        NSArray *a = CFBridgingRelease(real());
        for (id d in a) patch_device(d);
        return a;
    }
    id d = MTLCreateSystemDefaultDevice();
    return d ? @[ d ] : @[];
}
// Proactively patch the system MTLDevice class at launch so AGX*Device is swizzled even if a
// caller reaches Metal.framework directly without going through ShimMetal.
__attribute__((constructor)) static void rbxport_patch_metal_early(void) {
    id d = MTLCreateSystemDefaultDevice();
    (void)d;
}

// ---- Carbon Text Input Sources (keyboard layout) ----
// Studio copies the current layout's 'uchr' data (CFDataCreateCopy on the property) and translates
// key codes with UCKeyTranslate. iOS has neither; hand back an empty layout and an identity-free
// translator (no characters), which Studio treats like a layout without a mapping for the key.
long shim_TISCopyCurrentKeyboardLayoutInputSource(void) __asm__("_TISCopyCurrentKeyboardLayoutInputSource");
long shim_TISCopyCurrentKeyboardLayoutInputSource(void) {
    return (long)CFBridgingRetain(@{ @"TISPropertyInputSourceID": @"com.apple.keylayout.US" });
}
long shim_TISCopyCurrentKeyboardInputSource(void) __asm__("_TISCopyCurrentKeyboardInputSource");
long shim_TISCopyCurrentKeyboardInputSource(void) { return shim_TISCopyCurrentKeyboardLayoutInputSource(); }
long shim_TISCopyCurrentASCIICapableKeyboardLayoutInputSource(void) __asm__("_TISCopyCurrentASCIICapableKeyboardLayoutInputSource");
long shim_TISCopyCurrentASCIICapableKeyboardLayoutInputSource(void) { return shim_TISCopyCurrentKeyboardLayoutInputSource(); }
const void *shim_TISGetInputSourceProperty(const void *src, CFStringRef key) __asm__("_TISGetInputSourceProperty");
const void *shim_TISGetInputSourceProperty(const void *src, CFStringRef key) {
    static CFDataRef empty;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ empty = CFDataCreate(NULL, NULL, 0); });
    if (src && key && CFGetTypeID(src) == CFDictionaryGetTypeID()) {
        const void *v = CFDictionaryGetValue((CFDictionaryRef)src, key);
        if (v) return v;
    }
    SHIM_ONCE("TISGetInputSourceProperty -> empty data");
    return empty;
}
int shim_UCKeyTranslate(const void *layout, uint16_t code, uint16_t action, uint32_t mods, uint32_t kbd,
                        uint32_t opts, uint32_t *dead, unsigned long max, unsigned long *len, uint16_t *out)
    __asm__("_UCKeyTranslate");
int shim_UCKeyTranslate(const void *layout, uint16_t code, uint16_t action, uint32_t mods, uint32_t kbd,
                        uint32_t opts, uint32_t *dead, unsigned long max, unsigned long *len, uint16_t *out) {
    if (dead) *dead = 0;
    if (len) *len = 0;
    return 0;
}

// ---- Quartz Event Services / macOS Cursor & Display (used by Studio 3D viewport look) ----
// Studio calls CGEventCreate(NULL) -> CGEventGetLocation(ev) -> CFRelease(ev) during mouse drag.
// Returning NULL from CGEventCreate causes CFRelease(NULL) -> SIGTRAP (CFRelease.cold.1).
// Use pure CFDataRef so calls from C++ threads without an autorelease pool never leak.
const void *shim_CGEventCreate(const void *source) __asm__("_CGEventCreate");
const void *shim_CGEventCreate(const void *source) {
    (void)source;
    CGPoint pt = read_virtual_cursor();
    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&pt, sizeof(pt));
}

CGPoint shim_CGEventGetLocation(const void *event) __asm__("_CGEventGetLocation");
CGPoint shim_CGEventGetLocation(const void *event) {
    CGPoint out;
    if (event && CFGetTypeID(event) == CFDataGetTypeID() &&
        CFDataGetLength((CFDataRef)event) == (CFIndex)sizeof(CGPoint)) {
        CFDataGetBytes((CFDataRef)event, CFRangeMake(0, sizeof(out)), (UInt8 *)&out);
    } else {
        out = read_virtual_cursor();
    }
    static int logged = 0;
    if (logged++ < 6) shim_log("CGEventGetLocation -> (%.1f, %.1f)", out.x, out.y);
    return out;
}

const void *shim_CGEventCreateMouseEvent(const void *source, uint32_t mouseType, CGPoint mouseCursorPosition, uint32_t mouseButton)
    __asm__("_CGEventCreateMouseEvent");
const void *shim_CGEventCreateMouseEvent(const void *source, uint32_t mouseType, CGPoint mouseCursorPosition, uint32_t mouseButton) {
    (void)source; (void)mouseType; (void)mouseButton;
    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&mouseCursorPosition, sizeof(mouseCursorPosition));
}

int64_t shim_CGEventGetIntegerValueField(const void *event, uint32_t field) __asm__("_CGEventGetIntegerValueField");
int64_t shim_CGEventGetIntegerValueField(const void *event, uint32_t field) {
    (void)event;
    int64_t v = 0;
    if (field == 4 || field == 5) { // kCGMouseEventDeltaX / kCGMouseEventDeltaY
        os_unfair_lock_lock(&g_cursor_lock);
        v = (int64_t)llround(field == 4 ? g_rbx_last_step_dx : g_rbx_last_step_dy);
        os_unfair_lock_unlock(&g_cursor_lock);
    } else if (field == 3) { // kCGMouseEventButtonNumber
        os_unfair_lock_lock(&g_cursor_lock);
        v = g_rbx_last_button_number;
        os_unfair_lock_unlock(&g_cursor_lock);
    } else if (field == 1) { // kCGMouseEventClickState
        v = 1;
    }
    static int logged = 0;
    if (logged++ < 8) shim_log("CGEventGetIntegerValueField(field=%u) -> %lld", field, (long long)v);
    return v;
}

double shim_CGEventGetDoubleValueField(const void *event, uint32_t field) __asm__("_CGEventGetDoubleValueField");
double shim_CGEventGetDoubleValueField(const void *event, uint32_t field) {
    (void)event;
    if (field == 4 || field == 5) { // kCGMouseEventDeltaX / kCGMouseEventDeltaY
        os_unfair_lock_lock(&g_cursor_lock);
        double v = (field == 4) ? g_rbx_last_step_dx : g_rbx_last_step_dy;
        os_unfair_lock_unlock(&g_cursor_lock);
        return v;
    }
    return 0.0;
}

bool shim_CGEventSourceButtonState(int32_t stateID, uint32_t button) __asm__("_CGEventSourceButtonState");
bool shim_CGEventSourceButtonState(int32_t stateID, uint32_t button) {
    (void)stateID;
    os_unfair_lock_lock(&g_cursor_lock);
    uint32_t mask = g_rbx_pressed_mouse_buttons;
    os_unfair_lock_unlock(&g_cursor_lock);
    bool down = (button < 32) && ((mask & (1u << button)) != 0);
    static int logged = 0;
    if (logged++ < 8) shim_log("CGEventSourceButtonState(btn=%u) -> %d (mask=0x%x)", button, down ? 1 : 0, mask);
    return down;
}

uint64_t shim_CGEventSourceFlagsState(int32_t stateID) __asm__("_CGEventSourceFlagsState");
uint64_t shim_CGEventSourceFlagsState(int32_t stateID) {
    (void)stateID;
    os_unfair_lock_lock(&g_cursor_lock);
    uint64_t m = g_rbx_modifier_flags;
    os_unfair_lock_unlock(&g_cursor_lock);
    return m;
}

uint32_t shim_GetCurrentButtonState(void) __asm__("_GetCurrentButtonState");
uint32_t shim_GetCurrentButtonState(void) {
    os_unfair_lock_lock(&g_cursor_lock);
    uint32_t mask = g_rbx_pressed_mouse_buttons;
    os_unfair_lock_unlock(&g_cursor_lock);
    return mask;
}

uint32_t shim_GetCurrentEventButtonState(void) __asm__("_GetCurrentEventButtonState");
uint32_t shim_GetCurrentEventButtonState(void) {
    return shim_GetCurrentButtonState();
}

bool shim_CGEventSourceKeyState(int32_t stateID, uint16_t key) __asm__("_CGEventSourceKeyState");
bool shim_CGEventSourceKeyState(int32_t stateID, uint16_t key) {
    (void)stateID; (void)key;
    return false;
}

int32_t shim_CGWarpMouseCursorPosition(CGPoint newCursorPosition) __asm__("_CGWarpMouseCursorPosition");
int32_t shim_CGWarpMouseCursorPosition(CGPoint newCursorPosition) {
    static int logged = 0;
    if (logged++ < 6) shim_log("CGWarpMouseCursorPosition(%.1f, %.1f)", newCursorPosition.x, newCursorPosition.y);
    os_unfair_lock_lock(&g_cursor_lock);
    g_rbx_virtual_cursor = newCursorPosition;
    g_rbx_cursor_warped = true;
    g_rbx_warp_target = newCursorPosition;
    os_unfair_lock_unlock(&g_cursor_lock);
    return 0;
}

int32_t shim_CGDisplayMoveCursorToPoint(uint32_t display, CGPoint point) __asm__("_CGDisplayMoveCursorToPoint");
int32_t shim_CGDisplayMoveCursorToPoint(uint32_t display, CGPoint point) {
    (void)display;
    SHIM_ONCE("CGDisplayMoveCursorToPoint");
    os_unfair_lock_lock(&g_cursor_lock);
    g_rbx_virtual_cursor = point;
    g_rbx_cursor_warped = true;
    g_rbx_warp_target = point;
    os_unfair_lock_unlock(&g_cursor_lock);
    return 0;
}

int32_t shim_CGAssociateMouseAndMouseCursorPosition(bool connected) __asm__("_CGAssociateMouseAndMouseCursorPosition");
int32_t shim_CGAssociateMouseAndMouseCursorPosition(bool connected) {
    static int logged = 0;
    if (logged++ < 6) shim_log("CGAssociateMouseAndMouseCursorPosition(%d)", connected ? 1 : 0);
    return 0;
}

void shim_CGGetLastMouseDelta(int32_t *deltaX, int32_t *deltaY) __asm__("_CGGetLastMouseDelta");
void shim_CGGetLastMouseDelta(int32_t *deltaX, int32_t *deltaY) {
    os_unfair_lock_lock(&g_cursor_lock);
    int32_t dx = (int32_t)llround(g_rbx_mouse_delta_x);
    int32_t dy = (int32_t)llround(g_rbx_mouse_delta_y);
    g_rbx_mouse_delta_x = 0.0;
    g_rbx_mouse_delta_y = 0.0;
    os_unfair_lock_unlock(&g_cursor_lock);
    static int logged = 0;
    if ((dx != 0 || dy != 0) && logged++ < 8) {
        shim_log("CGGetLastMouseDelta -> (%d, %d)", dx, dy);
    }
    if (deltaX) *deltaX = dx;
    if (deltaY) *deltaY = dy;
}

uint32_t shim_CGMainDisplayID(void) __asm__("_CGMainDisplayID");
uint32_t shim_CGMainDisplayID(void) {
    SHIM_ONCE("CGMainDisplayID");
    return 1;
}

uint32_t shim_CGDisplayIDToOpenGLDisplayMask(uint32_t display) __asm__("_CGDisplayIDToOpenGLDisplayMask");
uint32_t shim_CGDisplayIDToOpenGLDisplayMask(uint32_t display) {
    (void)display;
    return 1;
}

CGRect shim_CGDisplayBounds(uint32_t display) __asm__("_CGDisplayBounds");
CGRect shim_CGDisplayBounds(uint32_t display) {
    (void)display;
    SHIM_ONCE("CGDisplayBounds");
    CGRect b = CGRectMake(0.0, 0.0, 1024.0, 768.0);
    Class scrCls = objc_getClass("UIScreen");
    if (scrCls) {
        id scr = ((id (*)(Class, SEL))objc_msgSend)(scrCls, sel_registerName("mainScreen"));
        if (scr) {
            b = ((CGRect (*)(id, SEL))objc_msgSend)(scr, sel_registerName("bounds"));
        }
    }
    const char *sf = getenv("QT_SCALE_FACTOR");
    double scale = sf ? atof(sf) : 1.0;
    if (scale >= 0.25 && scale <= 4.0 && b.size.width > 0.0 && b.size.height > 0.0) {
        b.size.width /= scale;
        b.size.height /= scale;
    }
    return b;
}

CGSize shim_CGDisplayScreenSize(uint32_t display) __asm__("_CGDisplayScreenSize");
CGSize shim_CGDisplayScreenSize(uint32_t display) {
    (void)display;
    SHIM_ONCE("CGDisplayScreenSize");
    return CGSizeMake(160.0, 80.0);
}

int32_t shim_CGGetOnlineDisplayList(uint32_t maxDisplays, uint32_t *onlineDisplays, uint32_t *displayCount)
    __asm__("_CGGetOnlineDisplayList");
int32_t shim_CGGetOnlineDisplayList(uint32_t maxDisplays, uint32_t *onlineDisplays, uint32_t *displayCount) {
    SHIM_ONCE("CGGetOnlineDisplayList");
    if (onlineDisplays && maxDisplays >= 1) onlineDisplays[0] = 1;
    if (displayCount) *displayCount = (!onlineDisplays || maxDisplays >= 1) ? 1 : 0;
    return 0;
}

int32_t shim_IORegistryEntryCreateCFProperties(uint32_t entry, CFMutableDictionaryRef *properties,
                                             CFAllocatorRef allocator, uint32_t options)
    __asm__("_IORegistryEntryCreateCFProperties");
int32_t shim_IORegistryEntryCreateCFProperties(uint32_t entry, CFMutableDictionaryRef *properties,
                                             CFAllocatorRef allocator, uint32_t options) {
    (void)entry; (void)options;
    SHIM_ONCE("IORegistryEntryCreateCFProperties");
    if (properties) {
        *properties = CFDictionaryCreateMutable(allocator ? allocator : kCFAllocatorDefault,
                                                0, &kCFTypeDictionaryKeyCallBacks,
                                                &kCFTypeDictionaryValueCallBacks);
        if (!*properties) return -536870211;
    }
    return 0;
}

// ---- -[NSView displayLinkWithTarget:selector:] (macOS 14) -> CADisplayLink ----
static id view_display_link(id self, SEL _cmd, id target, SEL action) {
    return ((id (*)(Class, SEL, id, SEL))objc_msgSend)(objc_getClass("CADisplayLink"),
                                                      sel_registerName("displayLinkWithTarget:selector:"), target, action);
}
static void display_link_image_added(const struct mach_header *mh, intptr_t slide) {
    static bool done;
    Class v = objc_getClass("UIView");
    if (done || !v || !objc_getClass("CADisplayLink")) return;
    done = true;
    class_addMethod(v, sel_registerName("displayLinkWithTarget:selector:"), (IMP)view_display_link, "@@:@:");
}
__attribute__((constructor)) static void rbxport_hook_display_link(void) {
    _dyld_register_func_for_add_image(display_link_image_added);
}

// ---- Seed synthetic RobloxStudioAuth cookies in NSHTTPCookieStorage (when RBXPORT_SYNTH_AUTH=1) ----
static IMP g_orig_cookies_for_url;
static IMP g_orig_cookies;
static NSHTTPCookie *make_auth_cookie(NSString *name, NSString *val) {
    return [NSHTTPCookie cookieWithProperties:@{
        NSHTTPCookieOriginURL: @"https://www.roblox.com/RobloxStudioAuth",
        NSHTTPCookieDomain: @"www.roblox.com",
        NSHTTPCookiePath: @"/RobloxStudioAuth",
        NSHTTPCookieName: name,
        NSHTTPCookieValue: val,
        NSHTTPCookieSecure: @"TRUE",
        NSHTTPCookieExpires: [NSDate dateWithTimeIntervalSinceNow:86400.0 * 365.0],
    }];
}
static NSArray<NSHTTPCookie *> *auth_cookies_dict(NSString *key) {
    NSString *val = nil;
    if ([key isEqualToString:@"userid"]) val = @"12345678";
    else if ([key isEqualToString:@".ROBLOSECURITY"] || [key isEqualToString:@".ROBLOSECURITY12345678"]) val = @"_|WARNING:-DO-NOT-SHARE-THIS.--Sharing-this-will-allow-someone-to-log-in-as-you-and-to-steal-your-ROBUX-and-items.|_DUMMY";
    else if ([key isEqualToString:@"oauth2RefreshToken"] || [key isEqualToString:@"oauth2RefreshToken12345678"]) val = @"dummy_refresh_token";
    else if ([key isEqualToString:@"accessToken"] || [key isEqualToString:@"accessToken12345678"]) val = @"dummy_access_token";
    else if ([key isEqualToString:@"expiresAtSecSinceEpoch"] || [key isEqualToString:@"expiresAtSecSinceEpoch12345678"]) val = @"4102444800";
    else if ([key isEqualToString:@"Cookies"]) val = @".ROBLOSECURITY";
    if (!val) return nil;
    NSMutableArray<NSHTTPCookie *> *out = [NSMutableArray arrayWithCapacity:3];
    for (NSString *n in @[key,
                          [@"/RobloxStudioAuth/" stringByAppendingString:key],
                          [@"https://www.roblox.com/RobloxStudioAuth/" stringByAppendingString:key]]) {
        NSHTTPCookie *c = make_auth_cookie(n, val);
        if (c) [out addObject:c];
    }
    return out;
}
static NSArray<NSHTTPCookie *> *all_auth_cookies(void) {
    NSArray<NSString *> *keys = @[
        @"userid", @".ROBLOSECURITY", @"oauth2RefreshToken", @"accessToken", @"expiresAtSecSinceEpoch", @"Cookies",
        @".ROBLOSECURITY12345678", @"oauth2RefreshToken12345678", @"accessToken12345678", @"expiresAtSecSinceEpoch12345678",
    ];
    NSMutableArray<NSHTTPCookie *> *arr = [NSMutableArray arrayWithCapacity:keys.count * 3];
    for (NSString *k in keys) {
        NSArray<NSHTTPCookie *> *c = auth_cookies_dict(k);
        if (c) [arr addObjectsFromArray:c];
    }
    return arr;
}
static NSArray<NSHTTPCookie *> *shim_cookies_for_url(id self, SEL _cmd, NSURL *url) {
    NSArray<NSHTTPCookie *> *orig = ((NSArray<NSHTTPCookie *> *(*)(id, SEL, NSURL *))g_orig_cookies_for_url)(self, _cmd, url);
    NSString *abs = url.absoluteString ?: @"";
    if ([abs containsString:@"RobloxStudioAuth"]) {
        shim_log("cookiesForURL: %s -> orig=%lu", abs.UTF8String, (unsigned long)orig.count);
        if (orig.count == 0) {
            NSString *last = url.lastPathComponent ?: @"";
            if ([last isEqualToString:@"RobloxStudioAuth"] || last.length == 0) {
                return all_auth_cookies();
            }
            NSArray<NSHTTPCookie *> *synth = auth_cookies_dict(last);
            if (synth) return synth;
        }
    }
    return orig;
}
static NSArray<NSHTTPCookie *> *shim_cookies(id self, SEL _cmd) {
    NSArray<NSHTTPCookie *> *orig = ((NSArray<NSHTTPCookie *> *(*)(id, SEL))g_orig_cookies)(self, _cmd);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shim_log("NSHTTPCookieStorage -cookies called (count=%lu)", (unsigned long)orig.count); });
    return orig;
}
static NSString *synth_auth_json_for_url(NSURL *url) {
    NSString *abs = url.absoluteString ?: @"";
    if ([abs hasPrefix:@"https://apis.roblox.com/oauth/v1/userinfo"]) {
        return @"{\"sub\":\"12345678\",\"name\":\"TestUser\",\"nickname\":\"TestUser\",\"preferred_username\":\"TestUser\",\"created_at\":1600000000,\"profile\":\"https://www.roblox.com/users/12345678/profile\"}";
    }
    if ([abs hasPrefix:@"https://users.roblox.com/v1/users/authenticated"]) {
        return @"{\"id\":12345678,\"name\":\"TestUser\",\"displayName\":\"TestUser\"}";
    }
    if ([abs hasPrefix:@"https://apis.roblox.com/oauth/v1/token"]) {
        return @"{\"access_token\":\"dummy_access_token\",\"refresh_token\":\"dummy_refresh_token\",\"token_type\":\"Bearer\",\"expires_in\":86400}";
    }
    return nil;
}
@interface RbxSynthAuthURLProtocol : NSURLProtocol
@end
@implementation RbxSynthAuthURLProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    return synth_auth_json_for_url(request.URL) != nil;
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}
- (void)startLoading {
    NSString *json = synth_auth_json_for_url(self.request.URL) ?: @"{}";
    NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *hdrs = @{@"Content-Type": @"application/json",
                           @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)data.length]};
    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
                                                          statusCode:200
                                                         HTTPVersion:@"HTTP/1.1"
                                                        headerFields:hdrs];
    shim_log("synth HTTP 200 for %s", self.request.URL.absoluteString.UTF8String);
    [self.client URLProtocol:self didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:data];
    [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading {}
@end
static IMP g_orig_protocol_classes;
static IMP g_orig_nscf_protocol_classes;
static NSArray<Class> *wrap_protocol_classes(id self, SEL _cmd, IMP orig) {
    NSArray<Class> *arr = orig ? ((NSArray<Class> *(*)(id, SEL))orig)(self, _cmd) : nil;
    Class p = [RbxSynthAuthURLProtocol class];
    if ([arr containsObject:p]) return arr;
    NSMutableArray<Class> *m = [NSMutableArray arrayWithObject:p];
    if (arr) [m addObjectsFromArray:arr];
    return m;
}
static NSArray<Class> *shim_protocol_classes(id self, SEL _cmd) {
    return wrap_protocol_classes(self, _cmd, g_orig_protocol_classes);
}
static NSArray<Class> *shim_nscf_protocol_classes(id self, SEL _cmd) {
    return wrap_protocol_classes(self, _cmd, g_orig_nscf_protocol_classes);
}
__attribute__((constructor)) static void rbxport_hook_cookies(void) {
    const char *synth = getenv("RBXPORT_SYNTH_AUTH");
    if (!synth || *synth != '1') return;
    NSHTTPCookieStorage *st = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    for (NSHTTPCookie *c in all_auth_cookies()) [st setCookie:c];
    shim_log("seeded %lu cookies in sharedHTTPCookieStorage", (unsigned long)st.cookies.count);
    Class cls = [NSHTTPCookieStorage class];
    Method m = class_getInstanceMethod(cls, @selector(cookiesForURL:));
    if (m) g_orig_cookies_for_url = method_setImplementation(m, (IMP)shim_cookies_for_url);
    Method m2 = class_getInstanceMethod(cls, @selector(cookies));
    if (m2) g_orig_cookies = method_setImplementation(m2, (IMP)shim_cookies);
    [NSURLProtocol registerClass:[RbxSynthAuthURLProtocol class]];
    Method mp = class_getInstanceMethod([NSURLSessionConfiguration class], @selector(protocolClasses));
    if (mp) g_orig_protocol_classes = method_setImplementation(mp, (IMP)shim_protocol_classes);
    Class nscf = NSClassFromString(@"__NSCFURLSessionConfiguration");
    if (nscf && nscf != [NSURLSessionConfiguration class]) {
        Method mp2 = class_getInstanceMethod(nscf, @selector(protocolClasses));
        if (mp2 && (!mp || method_getImplementation(mp2) != (IMP)shim_protocol_classes)) {
            g_orig_nscf_protocol_classes = method_setImplementation(mp2, (IMP)shim_nscf_protocol_classes);
        }
    }
    shim_log("registered RbxSynthAuthURLProtocol");
}

// ---- Keychain fallback when kSecAttrAccessGroup / entitlements are missing (-34018) ----
#import <Security/Security.h>
static NSMutableDictionary<NSString *, NSData *> *kc_fallback_store(void) {
    static NSMutableDictionary<NSString *, NSData *> *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [NSMutableDictionary new]; });
    return store;
}
static NSString *kc_key(CFDictionaryRef q) {
    if (!q) return nil;
    NSDictionary *d = (__bridge NSDictionary *)q;
    id svc = d[(__bridge id)kSecAttrService] ?: @"";
    id acct = d[(__bridge id)kSecAttrAccount] ?: @"";
    id srv = d[(__bridge id)kSecAttrServer] ?: @"";
    return [NSString stringWithFormat:@"%@|%@|%@", svc, acct, srv];
}
static CFDictionaryRef kc_strip_group(CFDictionaryRef q) {
    if (!q) return NULL;
    NSMutableDictionary *m = [(__bridge NSDictionary *)q mutableCopy];
    [m removeObjectForKey:(__bridge id)kSecAttrAccessGroup];
    return (__bridge_retained CFDictionaryRef)m;
}
static OSStatus shim_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    CFDictionaryRef q2 = kc_strip_group(query);
    OSStatus st = SecItemCopyMatching(q2 ? q2 : query, result);
    if (q2) CFRelease(q2);
    if (st == errSecMissingEntitlement) {
        NSMutableDictionary *store = kc_fallback_store();
        NSString *k = kc_key(query);
        NSData *v = nil;
        @synchronized (store) { v = k ? store[k] : nil; }
        if (!v) return errSecItemNotFound;
        if (result) *result = CFBridgingRetain([v copy]);
        return errSecSuccess;
    }
    return st;
}
static OSStatus shim_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    CFDictionaryRef a2 = kc_strip_group(attributes);
    OSStatus st = SecItemAdd(a2 ? a2 : attributes, result);
    if (a2) CFRelease(a2);
    if (st == errSecMissingEntitlement) {
        NSMutableDictionary *store = kc_fallback_store();
        NSString *k = kc_key(attributes);
        NSData *v = ((__bridge NSDictionary *)attributes)[(__bridge id)kSecValueData];
        if (k && [v isKindOfClass:[NSData class]]) {
            @synchronized (store) { store[k] = [v copy]; }
            return errSecSuccess;
        }
    }
    return st;
}
static OSStatus shim_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attrsToUpdate) {
    CFDictionaryRef q2 = kc_strip_group(query), a2 = kc_strip_group(attrsToUpdate);
    OSStatus st = SecItemUpdate(q2 ? q2 : query, a2 ? a2 : attrsToUpdate);
    if (q2) CFRelease(q2);
    if (a2) CFRelease(a2);
    if (st == errSecMissingEntitlement) {
        NSMutableDictionary *store = kc_fallback_store();
        NSString *k = kc_key(query);
        NSData *v = ((__bridge NSDictionary *)attrsToUpdate)[(__bridge id)kSecValueData];
        if (k && [v isKindOfClass:[NSData class]]) {
            @synchronized (store) { store[k] = [v copy]; }
            return errSecSuccess;
        }
    }
    return st;
}
static OSStatus shim_SecItemDelete(CFDictionaryRef query) {
    CFDictionaryRef q2 = kc_strip_group(query);
    OSStatus st = SecItemDelete(q2 ? q2 : query);
    if (q2) CFRelease(q2);
    if (st == errSecMissingEntitlement) {
        NSMutableDictionary *store = kc_fallback_store();
        NSString *k = kc_key(query);
        if (k) @synchronized (store) { [store removeObjectForKey:k]; }
        return errSecSuccess;
    }
    return st;
}
SHIM_INTERPOSE(shim_SecItemCopyMatching, SecItemCopyMatching)
SHIM_INTERPOSE(shim_SecItemAdd, SecItemAdd)
SHIM_INTERPOSE(shim_SecItemUpdate, SecItemUpdate)
SHIM_INTERPOSE(shim_SecItemDelete, SecItemDelete)

// ---- Test-only (RBXPORT_SYNTH_AUTH=1) TLS/HTTP redirect for libcurl auth endpoints ----
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>

static int rbxport_synth_port(void) {
    const char *synth = getenv("RBXPORT_SYNTH_AUTH");
    if (!synth || *synth != '1') return 0;
    const char *ps = getenv("RBXPORT_SYNTH_PORT");
    int p = ps ? atoi(ps) : 0;
    return (p > 0 && p < 65536) ? p : 0;
}

static int shim_getaddrinfo(const char *node, const char *service,
                            const struct addrinfo *hints, struct addrinfo **res) {
    if (rbxport_synth_port() > 0 && node &&
        (!strcmp(node, "apis.roblox.com") || !strcmp(node, "users.roblox.com"))) {
        struct addrinfo h;
        if (hints) h = *hints; else memset(&h, 0, sizeof(h));
        h.ai_family = AF_INET;
        return getaddrinfo("127.0.0.1", service, &h, res);
    }
    return getaddrinfo(node, service, hints, res);
}

static int shim_connect(int fd, const struct sockaddr *addr, socklen_t len) {
    int p = rbxport_synth_port();
    if (p > 0 && addr) {
        if (addr->sa_family == AF_INET && len >= sizeof(struct sockaddr_in)) {
            const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
            if (ntohs(sin->sin_port) == 443) {
                struct sockaddr_in local = *sin;
                local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                local.sin_port = htons((uint16_t)p);
                return connect(fd, (const struct sockaddr *)&local, sizeof(local));
            }
        } else if (addr->sa_family == AF_INET6 && len >= sizeof(struct sockaddr_in6)) {
            const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)addr;
            if (ntohs(sin6->sin6_port) == 443) {
                struct sockaddr_in6 local6 = *sin6;
                memset(&local6.sin6_addr, 0, sizeof(local6.sin6_addr));
                local6.sin6_addr.s6_addr[15] = 1;
                local6.sin6_port = htons((uint16_t)p);
                return connect(fd, (const struct sockaddr *)&local6, sizeof(local6));
            }
        }
    }
    return connect(fd, addr, len);
}

static bool shim_SecTrustEvaluateWithError(SecTrustRef trust, CFErrorRef *error) {
    if (rbxport_synth_port() > 0) {
        if (error) *error = NULL;
        return true;
    }
    return SecTrustEvaluateWithError(trust, error);
}

SHIM_INTERPOSE(shim_getaddrinfo, getaddrinfo)
SHIM_INTERPOSE(shim_connect, connect)
SHIM_INTERPOSE(shim_SecTrustEvaluateWithError, SecTrustEvaluateWithError)

// ---- NSOpenPanel -> UIDocumentPickerViewController (for in-Studio file open/import) ----
@interface RbxOpenPanelDelegate : NSObject
@property (nonatomic, copy) NSArray<NSURL *> *pickedURLs;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, copy) void (^onDone)(NSArray<NSURL *> *urls, BOOL cancelled);
@end

@implementation RbxOpenPanelDelegate
- (void)handleURLs:(NSArray<NSURL *> *)urls {
    NSMutableArray<NSURL *> *out = [NSMutableArray array];
    NSArray<NSURL *> *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask];
    NSURL *docsDir = docs.firstObject ?: [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents"] isDirectory:YES];
    NSURL *impDir = [docsDir URLByAppendingPathComponent:@"ImportedPlaces" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:impDir withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSURL *src in urls) {
        BOOL accessing = [src startAccessingSecurityScopedResource];
        NSString *name = src.lastPathComponent.length > 0 ? src.lastPathComponent : @"ImportedFile";
        NSURL *dst = [impDir URLByAppendingPathComponent:name];
        [NSFileManager.defaultManager removeItemAtURL:dst error:nil];
        BOOL ok = [NSFileManager.defaultManager copyItemAtURL:src toURL:dst error:nil];
        if (accessing) [src stopAccessingSecurityScopedResource];
        [out addObject:(ok ? dst : src)];
    }
    self.pickedURLs = out;
    self.cancelled = (out.count == 0);
    self.finished = YES;
    if (self.onDone) self.onDone(out, self.cancelled);
}
- (void)documentPicker:(id)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    [self handleURLs:urls];
}
- (void)documentPicker:(id)controller didPickDocumentAtURL:(NSURL *)url {
    (void)controller;
    [self handleURLs:(url ? @[url] : @[])];
}
- (void)documentPickerWasCancelled:(id)controller {
    (void)controller;
    self.pickedURLs = @[];
    self.cancelled = YES;
    self.finished = YES;
    if (self.onDone) self.onDone(@[], YES);
}
@end

static const char kOpenPanelURLs = 0;
static const char kOpenPanelMulti = 0;

static id openpanel_create(id self, SEL _cmd) {
    (void)_cmd;
    return [[self alloc] init];
}
static void openpanel_set_multi(id self, SEL _cmd, BOOL allow) {
    (void)_cmd;
    objc_setAssociatedObject(self, &kOpenPanelMulti, @(allow), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static NSArray<NSURL *> *openpanel_urls(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, &kOpenPanelURLs) ?: @[];
}
static NSURL *openpanel_url(id self, SEL _cmd) {
    return openpanel_urls(self, _cmd).firstObject;
}
static NSArray<NSString *> *openpanel_filenames(id self, SEL _cmd) {
    NSArray<NSURL *> *urls = openpanel_urls(self, _cmd);
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) {
        if (u.path) [paths addObject:u.path];
    }
    return paths;
}
static NSString *openpanel_filename(id self, SEL _cmd) {
    return openpanel_url(self, _cmd).path;
}
static id find_presenting_vc(void) {
    Class appCls = NSClassFromString(@"UIApplication");
    if (!appCls) return nil;
    id app = ((id (*)(Class, SEL))objc_msgSend)(appCls, sel_registerName("sharedApplication"));
    NSArray *wins = app ? ((NSArray *(*)(id, SEL))objc_msgSend)(app, sel_registerName("windows")) : nil;
    id bestWin = nil, fallbackWin = nil;
    for (id w in wins) {
        BOOL hidden = ((BOOL (*)(id, SEL))objc_msgSend)(w, sel_registerName("isHidden"));
        id rvc = ((id (*)(id, SEL))objc_msgSend)(w, sel_registerName("rootViewController"));
        if (!hidden && rvc) {
            const char *cname = class_getName(object_getClass(w));
            if (strcmp(cname, "RbxMobileControlsWindow") == 0) {
                if (!fallbackWin) fallbackWin = w;
                continue;
            }
            BOOL isKey = ((BOOL (*)(id, SEL))objc_msgSend)(w, sel_registerName("isKeyWindow"));
            if (isKey) { bestWin = w; break; }
            if (!bestWin) bestWin = w;
        }
    }
    if (!bestWin) bestWin = fallbackWin;
    id vc = bestWin ? ((id (*)(id, SEL))objc_msgSend)(bestWin, sel_registerName("rootViewController")) : nil;
    while (vc) {
        id presented = ((id (*)(id, SEL))objc_msgSend)(vc, sel_registerName("presentedViewController"));
        if (!presented) break;
        vc = presented;
    }
    return vc;
}
static void openpanel_present(id panel, void (^completion)(NSInteger result)) {
    Class pickerCls = NSClassFromString(@"UIDocumentPickerViewController");
    id vc = find_presenting_vc();
    if (!pickerCls || !vc) {
        if (completion) completion(0);
        return;
    }
    id picker = nil;
    Class utCls = NSClassFromString(@"UTType");
    if (utCls && [pickerCls instancesRespondToSelector:sel_registerName("initForOpeningContentTypes:asCopy:")]) {
        id itemType = ((id (*)(Class, SEL, id))objc_msgSend)(utCls, sel_registerName("typeWithIdentifier:"), @"public.item");
        NSArray *types = itemType ? @[itemType] : @[];
        picker = ((id (*)(id, SEL, id, BOOL))objc_msgSend)([pickerCls alloc], sel_registerName("initForOpeningContentTypes:asCopy:"), types, YES);
    } else {
        picker = ((id (*)(id, SEL, id, NSUInteger))objc_msgSend)([pickerCls alloc], sel_registerName("initWithDocumentTypes:inMode:"), @[@"public.item", @"public.data"], 0);
    }
    if (!picker) {
        if (completion) completion(0);
        return;
    }
    BOOL multi = [objc_getAssociatedObject(panel, &kOpenPanelMulti) boolValue];
    if ([picker respondsToSelector:sel_registerName("setAllowsMultipleSelection:")]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(picker, sel_registerName("setAllowsMultipleSelection:"), multi);
    }
    RbxOpenPanelDelegate *del = [[RbxOpenPanelDelegate alloc] init];
    del.onDone = ^(NSArray<NSURL *> *urls, BOOL cancelled) {
        objc_setAssociatedObject(panel, &kOpenPanelURLs, urls, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(picker, &kOpenPanelURLs, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (completion) completion(cancelled ? 0 : 1);
    };
    objc_setAssociatedObject(picker, &kOpenPanelURLs, del, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ((void (*)(id, SEL, id))objc_msgSend)(picker, sel_registerName("setDelegate:"), del);
    ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(vc, sel_registerName("presentViewController:animated:completion:"), picker, YES, nil);
}
static NSInteger openpanel_run_modal(id self, SEL _cmd) {
    (void)_cmd;
    __block BOOL done = NO;
    __block NSInteger res = 0;
    if ([NSThread isMainThread]) {
        openpanel_present(self, ^(NSInteger r) {
            res = r;
            done = YES;
        });
        while (!done) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, true);
        }
    } else {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_main_queue(), ^{
            openpanel_present(self, ^(NSInteger r) {
                res = r;
                dispatch_semaphore_signal(sem);
            });
        });
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    }
    return res;
}
static void openpanel_begin(id self, SEL _cmd, void (^handler)(NSInteger)) {
    (void)_cmd;
    if ([NSThread isMainThread]) openpanel_present(self, handler);
    else dispatch_async(dispatch_get_main_queue(), ^{ openpanel_present(self, handler); });
}
static void openpanel_begin_sheet(id self, SEL _cmd, id win, void (^handler)(NSInteger)) {
    (void)_cmd; (void)win;
    if ([NSThread isMainThread]) openpanel_present(self, handler);
    else dispatch_async(dispatch_get_main_queue(), ^{ openpanel_present(self, handler); });
}
__attribute__((constructor)) static void rbxport_hook_open_panel(void) {
    unsigned int count = 0;
    Class *list = objc_copyClassList(&count);
    if (!list) return;
    for (unsigned int i = 0; i < count; i++) {
        if (strcmp(class_getName(list[i]), "NSOpenPanel") == 0) {
            Class c = list[i];
            Class meta = object_getClass((id)c);
            class_replaceMethod(meta, sel_registerName("openPanel"), (IMP)openpanel_create, "@@:");
            class_replaceMethod(c, sel_registerName("setAllowsMultipleSelection:"), (IMP)openpanel_set_multi, "v@:B");
            class_replaceMethod(c, sel_registerName("URLs"), (IMP)openpanel_urls, "@@:");
            class_replaceMethod(c, sel_registerName("URL"), (IMP)openpanel_url, "@@:");
            class_replaceMethod(c, sel_registerName("filenames"), (IMP)openpanel_filenames, "@@:");
            class_replaceMethod(c, sel_registerName("filename"), (IMP)openpanel_filename, "@@:");
            class_replaceMethod(c, sel_registerName("runModal"), (IMP)openpanel_run_modal, "q@:");
            class_replaceMethod(c, sel_registerName("beginWithCompletionHandler:"), (IMP)openpanel_begin, "v@:@?");
            class_replaceMethod(c, sel_registerName("beginSheetModalForWindow:completionHandler:"), (IMP)openpanel_begin_sheet, "v@:@@?");
        }
    }
    free(list);
}
