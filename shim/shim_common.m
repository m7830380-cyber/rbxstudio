// Logging, message-absorbing stub classes and process boot for the ported Studio.
#import <Foundation/Foundation.h>
#import "shim_common.h"
#include <execinfo.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/utsname.h>

static int g_logfd = -1;

void shim_log(const char *fmt, ...) {
    char buf[2048];
    va_list ap; va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf - 2, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if (n > (int)sizeof buf - 2) n = sizeof buf - 2;
    buf[n++] = '\n';
    if (g_logfd >= 0) write(g_logfd, buf, n);
    if (g_logfd != STDERR_FILENO) write(STDERR_FILENO, buf, n);
}

static id shim_nil_imp(id self, SEL _cmd, ...) { return nil; }

BOOL shim_resolve(Class cls, SEL sel, BOOL meta) {
    Class target = meta ? object_getClass((id)cls) : cls;
    class_addMethod(target, sel, (IMP)shim_nil_imp, "@@:");
    shim_log("stub msg %c[%s %s]", meta ? '+' : '-', class_getName(cls), sel_getName(sel));
    return YES;
}

static void crash_handler(int sig) {
    char hdr[64];
    int n = snprintf(hdr, sizeof hdr, "\n=== fatal signal %d ===\n", sig);
    void *frames[128];
    int count = backtrace(frames, 128);
    if (g_logfd >= 0) { write(g_logfd, hdr, n); backtrace_symbols_fd(frames, count, g_logfd); }
    write(STDERR_FILENO, hdr, n); backtrace_symbols_fd(frames, count, STDERR_FILENO);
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

__attribute__((constructor)) static void rbxport_boot(void) {
    const char *logpath = getenv("RBXPORT_LOG");
    if (!logpath) logpath = "/var/mobile/Documents/RobloxStudioPort.log";
    g_logfd = open(logpath, O_WRONLY | O_CREAT | O_APPEND, 0644);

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
    setenv("QT_QPA_PLATFORM", "offscreen", 0);  // the cocoa plugin is not shipped; see README stage 3
    setenv("QT_LOGGING_TO_CONSOLE", "1", 0);
    load_env_file("/var/mobile/Documents/rbxport.env");

    int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP, SIGFPE };
    for (size_t i = 0; i < sizeof sigs / sizeof *sigs; i++) signal(sigs[i], crash_handler);
    NSSetUncaughtExceptionHandler(exception_handler);
}
