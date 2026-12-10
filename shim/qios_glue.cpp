// Linked into libqios.dylib next to Qt's static UIKit platform plugin.
//
// Qt's plugin owns the process entry on iOS: qt_main_wrapper() runs UIApplicationMain and, once
// the app has finished launching, calls the program's main() on a separate stack. Here "main" is
// this file's forwarder (not exported), which calls whatever the launcher registered: Studio's
// real entry point inside RobloxStudioCore.
#include <stdio.h>

extern "C" int qt_main_wrapper(int argc, char *argv[]);

typedef int (*rbx_main_fn)(int, char **);
static rbx_main_fn g_user_main;

extern "C" __attribute__((visibility("default"))) void rbx_qios_set_user_main(rbx_main_fn f) {
    g_user_main = f;
}

extern "C" __attribute__((visibility("default"))) int rbx_qios_run(int argc, char **argv) {
    return qt_main_wrapper(argc, argv);
}

extern "C" int main(int argc, char *argv[]) {
    if (!g_user_main) {
        fprintf(stderr, "libqios: no user main registered\n");
        return 70;
    }
    return g_user_main(argc, argv);
}
