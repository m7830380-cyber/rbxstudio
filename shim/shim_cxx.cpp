// C++ exception tracing for the ported Studio: logs every throw (type, what(), thrower), so a catch
// that turns an iOS incompatibility into a generic dialog ("files are missing or corrupted") still
// leaves the real reason in the port log.
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <dlfcn.h>
#include <exception>
#include <execinfo.h>
#include <typeinfo>

extern "C" void shim_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
extern "C" void rbxport_on_throw(const char *type, const char *what);
extern "C" __attribute__((noreturn)) void __cxa_throw(void *obj, std::type_info *tinfo, void (*dest)(void *));

namespace {

struct si_ti { void *vt; const char *name; const std::type_info *base; };
struct vmi_base { const std::type_info *base; long offset_flags; };
struct vmi_ti { void *vt; const char *name; unsigned flags, count; vmi_base bases[1]; };

void *vptr_of(const char *sym) {
    void *v = dlsym(RTLD_DEFAULT, sym);
    return v ? (char *)v + 16 : nullptr;
}

// Byte offset of the std::exception base inside an object of type t, or -1 when t does not derive from it.
long exception_offset(const std::type_info *t, int depth = 0) {
    if (!t || depth > 16) return -1;
    if (!strcmp(t->name(), typeid(std::exception).name())) return 0;
    static void *si = vptr_of("_ZTVN10__cxxabiv120__si_class_type_infoE");
    static void *vmi = vptr_of("_ZTVN10__cxxabiv121__vmi_class_type_infoE");
    void *vt = *(void *const *)t;
    if (vt == si) return exception_offset(((const si_ti *)t)->base, depth + 1);
    if (vt == vmi) {
        const vmi_ti *v = (const vmi_ti *)t;
        for (unsigned i = 0; i < v->count && i < 64; i++) {
            long of = v->bases[i].offset_flags;
            if (!(of & 2) || (of & 1)) continue;  // only public, non-virtual bases
            long r = exception_offset(v->bases[i].base, depth + 1);
            if (r >= 0) return r + (of >> 8);
        }
    }
    return -1;
}

void frame(char *out, size_t n, void *a) {
    Dl_info di;
    if (dladdr(a, &di) && di.dli_fname) {
        const char *b = strrchr(di.dli_fname, '/');
        snprintf(out, n, "%s+0x%lx", b ? b + 1 : di.dli_fname, (unsigned long)((uintptr_t)a - (uintptr_t)di.dli_fbase));
    } else snprintf(out, n, "0x%lx", (unsigned long)(uintptr_t)a);
}

std::atomic<int> g_throws{0};

}  // namespace

extern "C" __attribute__((noreturn)) void shim_cxa_throw(void *obj, std::type_info *tinfo, void (*dest)(void *)) {
    if (g_throws.fetch_add(1, std::memory_order_relaxed) < 400) {
        const char *what = "";
        long off = exception_offset(tinfo);
        if (off >= 0) what = ((const std::exception *)((char *)obj + off))->what();
        void *bt[6];
        int c = backtrace(bt, 6);
        char f[4][160] = {};
        for (int i = 1; i < c && i < 5; i++) frame(f[i - 1], sizeof f[0], bt[i]);
        shim_log("throw %s: %s | %s < %s < %s < %s", tinfo ? tinfo->name() : "?", what ? what : "", f[0], f[1], f[2], f[3]);
        rbxport_on_throw(tinfo ? tinfo->name() : "?", what ? what : "");
    }
    __cxa_throw(obj, tinfo, dest);
}

__attribute__((used)) static const struct { const void *r, *o; } interpose_cxa_throw
    __attribute__((section("__DATA,__interpose"))) = { (const void *)shim_cxa_throw, (const void *)__cxa_throw };
