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

// QThreadData::current() is internal to QtCore (not exported by Studio's build), but the iOS event
// dispatcher calls it. Linking the iOS QtCore's copy would give the plugin a second, separate set of
// per-thread data, so it would never see the events Studio posts. Instead, read the thread data Studio's
// QtCore assigns: a QObject constructed in this thread is given exactly that.
#include <QtCore/qobject.h>
#include <QtCore/private/qobject_p.h>
#include <QtCore/private/qthread_p.h>
#include <type_traits>

QT_BEGIN_NAMESPACE
template <class T> static QThreadData *rbx_load(const T &p) {
    if constexpr (std::is_pointer_v<T>) return p;
    else return p.loadRelaxed();
}

QThreadData *QThreadData::current(bool) {
    static thread_local QThreadData *cached;
    if (!cached) {
        QObject probe;
        cached = rbx_load(QObjectPrivate::get(&probe)->threadData);
    }
    return cached;
}
QT_END_NAMESPACE
