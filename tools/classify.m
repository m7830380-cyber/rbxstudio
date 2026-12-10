// Runs on the macOS build host. Reads "libpath<TAB>symbol" lines and prints one JSON object per
// line describing what the symbol is on macOS, so the shim generator can emit the right kind of stub.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <mach-o/loader.h>
#include <string.h>

// Find the segment protection and section name containing addr. Returns -1 if not in any image.
static int locate(const void *addr, char *sect, size_t sectlen) {
    Dl_info info;
    if (!dladdr(addr, &info) || !info.dli_fbase) return -1;
    const struct mach_header_64 *h = info.dli_fbase;
    if (h->magic != MH_MAGIC_64) return -1;
    intptr_t slide = 0;
    const uint8_t *p = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const void *)p;
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, "__TEXT")) {
            slide = (intptr_t)h - (intptr_t)((const struct segment_command_64 *)lc)->vmaddr;
            break;
        }
        p += lc->cmdsize;
    }
    uintptr_t a = (uintptr_t)addr;
    p = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const void *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *s = (const void *)lc;
            uintptr_t lo = s->vmaddr + slide;
            if (a >= lo && a < lo + s->vmsize) {
                const struct section_64 *sc = (const void *)(s + 1);
                if (sect) sect[0] = 0;
                for (uint32_t j = 0; j < s->nsects; j++) {
                    uintptr_t slo = sc[j].addr + slide;
                    if (a >= slo && a < slo + sc[j].size && sect) {
                        strlcpy(sect, sc[j].sectname, sectlen < 17 ? sectlen : 17);
                    }
                }
                return s->initprot;
            }
        }
        p += lc->cmdsize;
    }
    return -1;
}

static void emit(NSDictionary *d) {
    NSData *j = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    fwrite(j.bytes, 1, j.length, stdout);
    fputc('\n', stdout);
}

int main(void) {
    @autoreleasepool {
        char line[4096];
        NSMutableDictionary<NSString *, NSValue *> *handles = [NSMutableDictionary new];
        while (fgets(line, sizeof line, stdin)) {
            line[strcspn(line, "\r\n")] = 0;
            char *tab = strchr(line, '\t');
            if (!tab) continue;
            *tab = 0;
            NSString *lib = @(line), *sym = @(tab + 1);
            void *h = handles[lib].pointerValue;
            if (!h) { h = dlopen(line, RTLD_LAZY | RTLD_GLOBAL); if (h) handles[lib] = [NSValue valueWithPointer:h]; }
            NSMutableDictionary *out = [@{ @"lib": lib, @"sym": sym } mutableCopy];
            const char *s = tab + 1;
            const char *cls = NULL;
            if (!strncmp(s, "_OBJC_CLASS_$_", 14)) cls = s + 14;
            else if (!strncmp(s, "_OBJC_METACLASS_$_", 18)) cls = s + 18;
            if (cls) {
                out[@"kind"] = @"class";
                Class c = objc_getClass(cls);
                Class sup = c ? class_getSuperclass(c) : Nil;
                if (sup) out[@"super"] = @(class_getName(sup));
            } else if (!strncmp(s, "_OBJC_IVAR_$_", 13)) {
                out[@"kind"] = @"ivar";
            } else if (!strncmp(s, "_OBJC_EHTYPE_$_", 15)) {
                out[@"kind"] = @"ehtype";
            } else {
                void *addr = dlsym(h ? h : RTLD_DEFAULT, s[0] == '_' ? s + 1 : s);
                char sect[17] = {0};
                int prot = addr ? locate(addr, sect, sizeof sect) : -1;
                if (prot < 0) out[@"kind"] = @"unknown";
                else if (prot & 4 /* VM_PROT_EXECUTE */) out[@"kind"] = @"func";
                else {
                    out[@"kind"] = @"data";
                    void *v = *(void **)addr;
                    char vs[17] = {0};
                    if (v && locate(v, vs, sizeof vs) >= 0 && !strcmp(vs, "__cfstring")) {
                        out[@"kind"] = @"nsstring";
                        out[@"value"] = (__bridge NSString *)v;
                    }
                }
            }
            emit(out);
        }
    }
    return 0;
}
