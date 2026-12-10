#!/usr/bin/env python3
"""Port the macOS arm64 Roblox Studio bundle to an iOS (TrollStore) app.

No CPU translation is involved: the Mac build is already arm64. The job is to make dyld on iOS
accept and bind it:

  prepare   unpack the Mac zip and flatten Contents/ into an iOS-style .app
  analyze   find every system library and symbol the binaries import that iOS lacks
  shims     generate + compile RbxShimCore (stubs) and one Shim<Lib>.framework per missing lib
  patch     retag the Mach-Os as iOS, rewrite load commands to iOS paths or shims, fix rpaths
  verify    simulate two-level binding against the iOS SDK and the patched bundle
  sign      fake-sign with ldid (TrollStore signs again on install)
  package   zip Payload/ into a .tipa
  all       every step in order

Runs on a macOS host with Xcode (GitHub's macos-15 runner). Work dir layout:
  W/src/                     unpacked Mac zip
  W/Payload/RobloxStudio.app the iOS bundle being built
  W/manifest.json            Mach-O files in the bundle
  W/report.json, report.md   analysis + verification results
  W/shims/                   generated stub sources and build products
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
APP = "RobloxStudio.app"
BUNDLE_ID = "com.rbxport.studio"
IOS_MIN = "16.0"

# Helper programs and nested apps that have no use on iOS.
DROP_MACOS = {"RobloxCrashHandler", "RobloxStudio.app", "RobloxStudioInstaller.app"}
# Qt plugins that are Cocoa front-ends. Replaced by offscreen now, by a UIKit QPA plugin later.
DROP_PLUGINS = {"platforms/libqcocoa.dylib", "styles/libqmacstyle.dylib"}

# macOS-only libraries -> iOS libraries whose exports stand in for them (the shim re-exports them).
ALIASES = {
    "AppKit": ["UIKit"],
    "Cocoa": ["UIKit", "Foundation", "CoreData"],
    "Carbon": [],
    "ApplicationServices": ["CoreGraphics", "CoreText", "ImageIO"],
    "OpenGL": ["OpenGLES"],
    "CoreServices": ["MobileCoreServices", "CFNetwork"],
    "DiskArbitration": [],
    "ForceFeedback": [],
    "ColorSync": ["CoreGraphics"],
    "ScreenCaptureKit": [],
}

# ---------------------------------------------------------------------------------------------
# small utilities


def log(*a):
    print("[port]", *a, flush=True)


def run(cmd, check=True, quiet=False):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True)
    if check and r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        raise SystemExit(f"command failed ({r.returncode}): {' '.join(map(str, cmd))}")
    if not quiet and r.stderr.strip() and r.returncode != 0:
        sys.stderr.write(r.stderr)
    return r


def sdk_path() -> Path:
    return Path(run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"]).stdout.strip())


def sdk_version() -> str:
    return run(["xcrun", "--sdk", "iphoneos", "--show-sdk-version"]).stdout.strip()


def leaf(path: str) -> str:
    """The library name nm prints in '(from X)'."""
    return re.sub(r"\..*$", "", os.path.basename(path))


def is_system(path: str) -> bool:
    return path.startswith("/System/") or path.startswith("/usr/lib/")


def ios_path(mac_path: str) -> str:
    """/System/Library/Frameworks/X.framework/Versions/A/X -> /System/Library/Frameworks/X.framework/X"""
    return re.sub(r"\.framework/Versions/[^/]+/", ".framework/", mac_path)


def ios_qt_path(p: str) -> str:
    return re.sub(r"^(@rpath/[^/]+\.framework)/Versions/[^/]+/", r"\1/", p)


# ---------------------------------------------------------------------------------------------
# Mach-O load commands (thin arm64 only, which is what prepare leaves behind)

LC_ID_DYLIB, LC_LOAD_DYLIB, LC_LOAD_WEAK, LC_RPATH, LC_REEXPORT, LC_LAZY, LC_UPWARD = (
    0xD, 0xC, 0x80000018, 0x8000001C, 0x8000001F, 0x20, 0x80000023)
DYLIB_CMDS = {LC_LOAD_DYLIB: "load", LC_LOAD_WEAK: "weak", LC_REEXPORT: "reexport",
              LC_LAZY: "lazy", LC_UPWARD: "upward"}


def is_macho(p: Path) -> bool:
    if p.is_symlink() or not p.is_file():
        return False
    with open(p, "rb") as f:
        m = f.read(4)
    return m in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe")


def load_commands(p: Path) -> dict:
    d = p.read_bytes()
    magic, cpu, _sub, ftype, ncmds, _sz, _fl, _r = struct.unpack_from("<8I", d)
    if magic != 0xFEEDFACF:
        raise ValueError(f"{p}: not a thin 64-bit Mach-O")
    out = {"filetype": ftype, "id": None, "deps": [], "rpaths": []}
    o = 32
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", d, o)
        if cmd in DYLIB_CMDS or cmd == LC_ID_DYLIB or cmd == LC_RPATH:
            (noff,) = struct.unpack_from("<I", d, o + 8)
            name = d[o + noff:o + size].split(b"\0")[0].decode()
            if cmd == LC_ID_DYLIB:
                out["id"] = name
            elif cmd == LC_RPATH:
                out["rpaths"].append(name)
            else:
                out["deps"].append({"kind": DYLIB_CMDS[cmd], "path": name})
        o += size
    return out


NM_UNDEF = re.compile(r"\(undefined\)(?: \[[^\]]*\])*( weak)? external (\S+) \(from ([^)]+)\)")


def imports(p: Path):
    """[(symbol, from_leaf, weak)] via two-level namespace info."""
    r = run(["nm", "-m", "-u", p], check=False, quiet=True)
    res = []
    for line in r.stdout.splitlines():
        m = NM_UNDEF.search(line)
        if m:
            res.append((m.group(2), m.group(3), bool(m.group(1))))
    return res


def export_trie(p: Path) -> set:
    """Names in the dyld export trie (what dyld actually binds against). Some bundled dylibs
    (Qtitan) are stripped so their symtab has no exports and `nm -gU` sees nothing."""
    d = Path(p).read_bytes()
    magic, _, _, _, ncmds, _, _ = struct.unpack_from("<7I", d, 0)
    if magic != 0xFEEDFACF:
        return set()
    off, trie = 32, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", d, off)
        if cmd in (0x22, 0x80000022):                       # LC_DYLD_INFO(_ONLY)
            eo, es = struct.unpack_from("<2I", d, off + 40)
            trie = (eo, es)
        elif cmd == 0x80000033:                             # LC_DYLD_EXPORTS_TRIE
            trie = struct.unpack_from("<2I", d, off + 8)
        off += size
    if not trie or not trie[1]:
        return set()
    t = d[trie[0]:trie[0] + trie[1]]

    def uleb(i):
        r = s = 0
        while True:
            b = t[i]; i += 1
            r |= (b & 0x7F) << s; s += 7
            if b < 0x80:
                return r, i

    out, stack, seen = set(), [(0, b"")], set()
    while stack:
        node, pre = stack.pop()
        if node in seen or node >= len(t):
            continue
        seen.add(node)
        ts, i = uleb(node)
        if ts:
            out.add(pre.decode("latin1"))
        i += ts
        n = t[i]; i += 1
        for _ in range(n):
            e = t.index(b"\0", i)
            lab = t[i:e]; i = e + 1
            child, i = uleb(i)
            stack.append((child, pre + lab))
    return out


def exports_of_file(p: Path) -> set:
    r = run(["nm", "-gUj", p], check=False, quiet=True)
    return set(r.stdout.split()) | export_trie(p)


# ---------------------------------------------------------------------------------------------
# iOS SDK .tbd stubs


class TBD:
    """Exported-symbol oracle for the iOS SDK, following re-exports."""

    KEYS = {"symbols", "weak-symbols", "thread-local-symbols", "objc-classes", "objc-eh-types", "objc-ivars",
            "weak-def-symbols"}

    def __init__(self, sdk: Path):
        self.sdk = sdk
        self.docs: dict[str, tuple[set, list]] = {}   # install name -> (symbols, reexported libs)
        self.loaded_files: set[Path] = set()
        self.cache: dict[str, set | None] = {}

    def tbd_file(self, install_name: str) -> Path | None:
        base = install_name
        cands = [self.sdk / (base.lstrip("/") + ".tbd")]
        if base.endswith(".dylib"):
            cands.append(self.sdk / (base[:-6].lstrip("/") + ".tbd"))
        for c in cands:
            if c.exists():
                return c
        return None

    def exists(self, install_name: str) -> bool:
        return install_name in self.docs or self.tbd_file(install_name) is not None

    @staticmethod
    def _items(text: str) -> list[str]:
        return [x.strip().strip("'\"") for x in text.replace("\n", " ").split(",") if x.strip()]

    @staticmethod
    def _norm(kind: str, name: str) -> list[str]:
        if kind == "objc-classes" or kind == "objc_class":
            n = name.lstrip("_") if not name.startswith("_OBJC") else name
            return [f"_OBJC_CLASS_$_{n}", f"_OBJC_METACLASS_$_{n}"]
        if kind in ("objc-eh-types", "objc_eh_type"):
            return [f"_OBJC_EHTYPE_$_{name.lstrip('_')}"]
        if kind in ("objc-ivars", "objc_ivar"):
            return [f"_OBJC_IVAR_$_{name.lstrip('_')}"]
        return [name]

    def _load(self, f: Path):
        if f in self.loaded_files:
            return
        self.loaded_files.add(f)
        text = f.read_text(errors="replace")
        if text.lstrip().startswith("{"):
            self._load_v5(json.loads(text))
            return
        for doc in re.split(r"^---", text, flags=re.M):
            m = re.search(r"^install-name:\s*'?([^'\n]+)'?", doc, re.M)
            if not m:
                continue
            syms, reex = set(), []
            # split into top-level sections; only export-ish sections count (not 'undefineds')
            for sec in re.split(r"^(?=[A-Za-z][\w-]*:)", doc, flags=re.M):
                head = sec.split(":", 1)[0]
                if head not in ("exports", "reexports", "reexported-libraries"):
                    continue
                for km in re.finditer(r"([\w-]+):\s*\[(.*?)\]", sec, re.S):
                    k, body = km.group(1), km.group(2)
                    if k in ("libraries", "re-exports"):
                        reex += self._items(body)
                    elif k in self.KEYS:
                        for it in self._items(body):
                            syms.update(self._norm(k, it))
            self.docs[m.group(1).strip()] = (syms, reex)

    def _load_v5(self, j: dict):
        for lib in [j.get("main_library", {})] + j.get("libraries", []):
            names = [n["name"] for n in lib.get("install_names", [])]
            if not names:
                continue
            syms, reex = set(), []
            for block in lib.get("exported_symbols", []) + lib.get("reexported_symbols", []):
                for part in ("text", "data"):
                    for k, vals in block.get(part, {}).items():
                        for v in vals:
                            syms.update(self._norm(k, v))
            for r in lib.get("reexported_libraries", []):
                reex += r.get("names", [])
            self.docs[names[0]] = (syms, reex)

    def exports(self, install_name: str, _seen=None) -> set | None:
        if install_name in self.cache:
            return self.cache[install_name]
        if install_name not in self.docs:
            f = self.tbd_file(install_name)
            if f is None:
                self.cache[install_name] = None
                return None
            self._load(f)
            if install_name not in self.docs:      # tbd whose doc names a different install name
                self.cache[install_name] = None
                return None
        seen = _seen or set()
        seen.add(install_name)
        syms, reex = self.docs[install_name]
        out = set(syms)
        for r in reex:
            if r not in seen:
                out |= self.exports(r, seen) or set()
        self.cache[install_name] = out
        return out

    def framework(self, name: str) -> str | None:
        for p in (f"/System/Library/Frameworks/{name}.framework/{name}", f"/usr/lib/{name}.dylib"):
            if self.exists(p):
                return p
        return None


# ---------------------------------------------------------------------------------------------
# prepare


def w_app(work: Path) -> Path:
    return work / "Payload" / APP


def copy_tree_contents(src: Path, dst: Path, skip=()):
    dst.mkdir(parents=True, exist_ok=True)
    for e in sorted(src.iterdir()):
        if e.name in skip:
            continue
        t = dst / e.name
        if t.exists():
            raise SystemExit(f"name clash while flattening: {t}")
        if e.is_dir() and not e.is_symlink():
            shutil.copytree(e, t, symlinks=True)
        else:
            shutil.copy2(e, t, follow_symlinks=False)


def thin_arm64(p: Path):
    with open(p, "rb") as f:
        fat = f.read(4) == b"\xca\xfe\xba\xbe"
    if fat:
        run(["lipo", p, "-thin", "arm64", "-output", p])


def ios_info_plist(mac: dict) -> dict:
    keep = {"CFBundleDevelopmentRegion", "CFBundleExecutable", "CFBundleInfoDictionaryVersion", "CFBundleName",
            "CFBundleShortVersionString", "CFBundleVersion", "CFBundleURLTypes", "NSAppTransportSecurity",
            "NSCameraUsageDescription", "NSMicrophoneUsageDescription", "CFBundleDocumentTypes",
            "UTExportedTypeDeclarations"}
    p = {k: v for k, v in mac.items() if k in keep}
    p.update({
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleDisplayName": "Studio",
        "CFBundlePackageType": "APPL",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "MinimumOSVersion": IOS_MIN,
        "DTPlatformName": "iphoneos",
        "UIDeviceFamily": [1, 2],
        "UIRequiredDeviceCapabilities": ["arm64"],
        "UIFileSharingEnabled": True,
        "LSSupportsOpeningDocumentsInPlace": True,
        "UIStatusBarHidden": True,
        "UIRequiresFullScreen": True,
        "UISupportedInterfaceOrientations": ["UIInterfaceOrientationLandscapeLeft",
                                             "UIInterfaceOrientationLandscapeRight"],
        "UILaunchScreen": {},
        "RbxPortSourceVersion": mac.get("CFBundleShortVersionString", "?"),
    })
    return p


def cmd_prepare(a):
    work = Path(a.work)
    if work.exists():
        shutil.rmtree(work)
    src = work / "src"
    src.mkdir(parents=True)
    log("unpacking", a.zip)
    run(["ditto", "-x", "-k", a.zip, src])     # ditto keeps the framework symlinks
    contents = src / APP / "Contents"
    if not contents.is_dir():
        raise SystemExit(f"{APP}/Contents not found in zip")
    app = w_app(work)
    app.mkdir(parents=True)

    copy_tree_contents(contents / "MacOS", app, skip=DROP_MACOS)
    copy_tree_contents(contents / "Resources", app)

    fwdst = app / "Frameworks"
    fwdst.mkdir()
    for fw in sorted((contents / "Frameworks").glob("*.framework")):
        name = fw.stem
        ver = (fw / "Versions" / "Current").resolve()
        out = fwdst / fw.name
        out.mkdir()
        shutil.copy2(ver / name, out / name)
        info = {}
        if (ver / "Resources" / "Info.plist").exists():
            info = plistlib.loads((ver / "Resources" / "Info.plist").read_bytes())
        info.update({"CFBundleExecutable": name, "CFBundlePackageType": "FMWK",
                     "CFBundleIdentifier": info.get("CFBundleIdentifier", f"org.qt-project.{name}"),
                     "CFBundleSupportedPlatforms": ["iPhoneOS"], "MinimumOSVersion": IOS_MIN})
        (out / "Info.plist").write_bytes(plistlib.dumps(info))

    plugsrc = contents / "Plugins" / "Qt5"
    plugdst = app / "qtplugins"
    dropped = []
    for f in sorted(plugsrc.rglob("*")):
        if f.is_dir():
            continue
        rel = f.relative_to(plugsrc).as_posix()
        if rel in DROP_PLUGINS and not a.keep_cocoa:
            dropped.append(rel)
            continue
        (plugdst / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(f, plugdst / rel)
    (app / "qt.conf").write_text("[Paths]\nPlugins = qtplugins\n")

    mac_info = plistlib.loads((contents / "Info.plist").read_bytes())
    (app / "Info.plist").write_bytes(plistlib.dumps(ios_info_plist(mac_info)))

    machos = []
    for f in sorted(app.rglob("*")):
        if is_macho(f):
            thin_arm64(f)
            machos.append(f.relative_to(app).as_posix())
    manifest = {"source_version": mac_info.get("CFBundleShortVersionString"), "machos": machos,
                "main": mac_info["CFBundleExecutable"], "dropped_plugins": dropped}
    (work / "manifest.json").write_text(json.dumps(manifest, indent=1))
    shutil.rmtree(src)
    log(f"bundle at {app}: {len(machos)} Mach-O files, dropped {dropped}")


# ---------------------------------------------------------------------------------------------
# analyze


def ios_target_for(dep: str, tbd: TBD) -> dict:
    """How a macOS system dependency will be satisfied on iOS."""
    ip = ios_path(dep)
    if tbd.exists(ip):
        return {"ios": ip, "exists": True, "reexport": [ip]}
    alias = [tbd.framework(n) for n in ALIASES.get(leaf(dep), [])]
    return {"ios": None, "exists": False, "reexport": [x for x in alias if x]}


def cmd_analyze(a):
    work = Path(a.work)
    app = w_app(work)
    man = json.loads((work / "manifest.json").read_text())
    tbd = TBD(sdk_path())
    deps_info: dict[str, dict] = {}
    missing: dict[str, dict[str, set]] = defaultdict(lambda: defaultdict(set))   # dep -> sym -> {importers}
    binaries = {}
    for rel in man["machos"]:
        p = app / rel
        lc = load_commands(p)
        by_leaf = {leaf(d["path"]): d["path"] for d in lc["deps"]}
        binaries[rel] = {"deps": [d["path"] for d in lc["deps"]], "id": lc["id"], "rpaths": lc["rpaths"]}
        for d in lc["deps"]:
            if is_system(d["path"]) and d["path"] not in deps_info:
                deps_info[d["path"]] = ios_target_for(d["path"], tbd)
        for sym, frm, weak in imports(p):
            dep = by_leaf.get(frm)
            if not dep or not is_system(dep):
                continue
            avail = set()
            for r in deps_info[dep]["reexport"]:
                avail |= tbd.exports(r) or set()
            if sym not in avail:
                missing[dep][sym].add(rel)

    # classify missing symbols with the real macOS libraries on this host
    kinds = classify([(dep, s) for dep, syms in missing.items() for s in syms], work)

    for dep, info in deps_info.items():
        info["missing"] = len(missing.get(dep, {}))
        info["shim"] = (not info["exists"]) or info["missing"] > 0
    report = {
        "source_version": man["source_version"],
        "sdk": sdk_version(),
        "binaries": binaries,
        "deps": deps_info,
        "missing": {dep: {s: {"importers": sorted(imp), **kinds.get((dep, s), {"kind": "unknown"})}
                          for s, imp in sorted(syms.items())} for dep, syms in sorted(missing.items())},
    }
    (work / "report.json").write_text(json.dumps(report, indent=1))
    total = sum(len(v) for v in missing.values())
    log(f"{len(deps_info)} system deps, {sum(1 for d in deps_info.values() if d['shim'])} need shims, "
        f"{total} missing symbols")


def classify(pairs, work: Path) -> dict:
    if not pairs:
        return {}
    exe = work / "classify"
    if not exe.exists():
        run(["clang", "-fobjc-arc", "-O1", "-framework", "Foundation", REPO / "tools" / "classify.m", "-o", exe])
    inp = "".join(f"{d}\t{s}\n" for d, s in pairs)
    r = subprocess.run([str(exe)], input=inp, capture_output=True, text=True)
    out = {}
    for line in r.stdout.splitlines():
        try:
            j = json.loads(line)
        except json.JSONDecodeError:
            continue
        out[(j.pop("lib"), j.pop("sym"))] = j
    if r.returncode != 0:
        log(f"classify exited {r.returncode} after {len(out)}/{len(pairs)} symbols; rest default to func")
    return out


# ---------------------------------------------------------------------------------------------
# shims

IDENT = re.compile(r"^[A-Za-z_]\w*$")


def objc_str(s: str) -> str:
    return s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r")


def gen_core_source(report: dict) -> tuple[str, dict]:
    funcs, datas, strings, classes, skipped = {}, {}, {}, {}, []
    flat = {}
    for dep, syms in report["missing"].items():
        for sym, info in syms.items():
            flat.setdefault(sym, info)
    for sym, info in flat.items():
            k = info.get("kind", "unknown")
            if k == "class":
                name = re.sub(r"^_OBJC_(META)?CLASS_\$_", "", sym)
                classes.setdefault(name, info.get("super"))
            elif k == "nsstring":
                strings[sym] = info.get("value", sym.lstrip("_"))
            elif k in ("data", "ivar", "ehtype"):
                datas[sym] = k
            else:
                funcs[sym] = True

    # Superclass: another stub if the macOS superclass is stubbed too, else NSObject. The generated file
    # sees only <objc/NSObject.h>, so iOS headers can never clash with a stubbed class name.
    order, seen = [], set()

    def visit(c):
        if c in seen:
            return
        seen.add(c)
        sup = classes.get(c)
        if sup in classes:
            visit(sup)
        order.append(c)

    for c in sorted(classes):
        if IDENT.match(c):
            visit(c)
        else:
            skipped.append(c)

    out = ['// Generated by tools/port.py: stand-ins for macOS-only symbols. Do not edit.',
           '#import "shim_common.h"', '#pragma clang diagnostic ignored "-Wobjc-root-class"', ""]
    for c in order:
        sup = classes.get(c)
        if sup not in classes:
            sup = "NSObject"
        out.append(f"@interface {c} : {sup} @end\n@implementation {c}\nSHIM_CLASS_BODY\n@end")
    for i, (sym, val) in enumerate(sorted(strings.items())):
        out.append(f'__attribute__((used)) NSString *const shim_s{i} __asm__("{sym}") = @"{objc_str(val)}";')
    for i, sym in enumerate(sorted(datas)):
        out.append(f'__attribute__((used, aligned(16))) char shim_d{i}[256] __asm__("{sym}");')
    for i, sym in enumerate(sorted(funcs)):
        out.append(f'long shim_f{i}(void) __asm__("{sym}");\n'
                   f'long shim_f{i}(void) {{ SHIM_ONCE("{sym}"); return 0; }}')
    stats = {"classes": len(order), "strings": len(strings), "data": len(datas), "funcs": len(funcs),
             "skipped_classes": skipped}
    return "\n".join(out) + "\n", stats


def framework_plist(name: str) -> bytes:
    return plistlib.dumps({"CFBundleExecutable": name, "CFBundleIdentifier": f"{BUNDLE_ID}.{name}",
                           "CFBundleName": name, "CFBundlePackageType": "FMWK",
                           "CFBundleInfoDictionaryVersion": "6.0", "CFBundleShortVersionString": "1.0",
                           "CFBundleVersion": "1", "CFBundleSupportedPlatforms": ["iPhoneOS"],
                           "MinimumOSVersion": IOS_MIN})


def reexport_flags(install_names: list[str]) -> list[str]:
    flags = []
    for n in install_names:
        m = re.match(r"^/System/Library/(?:Private)?Frameworks/([^/]+)\.framework/", n)
        if m:
            flags += [f"-Wl,-reexport_framework,{m.group(1)}"]
        elif n.startswith("/usr/lib/lib"):
            flags += [f"-Wl,-reexport-l{leaf(n)[3:]}"]
    return flags


def shim_name(dep: str) -> str:
    return "Shim" + re.sub(r"[^A-Za-z0-9]", "", leaf(dep).removeprefix("lib").capitalize() if dep.startswith("/usr/lib") else leaf(dep))


def cmd_shims(a):
    work = Path(a.work)
    app = w_app(work)
    report = json.loads((work / "report.json").read_text())
    sdk = sdk_path()
    sdir = work / "shims"
    if sdir.exists():
        shutil.rmtree(sdir)
    (sdir / "src").mkdir(parents=True)
    src, stats = gen_core_source(report)
    (sdir / "src" / "RbxShimCore.m").write_text(src)
    shutil.copy2(REPO / "shim" / "shim_common.m", sdir / "src")
    shutil.copy2(REPO / "shim" / "shim_common.h", sdir / "src")

    cc = ["xcrun", "--sdk", "iphoneos", "clang", "-target", f"arm64-apple-ios{IOS_MIN}", "-isysroot", sdk,
          "-dynamiclib", "-fobjc-arc", "-O1", "-Wno-incompatible-library-redeclaration",
          "-Wno-builtin-requires-header", "-Wl,-headerpad_max_install_names",
          "-Wl,-rpath,@loader_path/..", "-Wl,-rpath,@executable_path/Frameworks"]
    fwdir = app / "Frameworks"

    core = fwdir / "RbxShimCore.framework"
    core.mkdir(parents=True, exist_ok=True)
    run(cc + ["-install_name", "@rpath/RbxShimCore.framework/RbxShimCore", "-framework", "Foundation",
              "-I", sdir / "src", sdir / "src" / "shim_common.m", sdir / "src" / "RbxShimCore.m",
              "-o", core / "RbxShimCore"])
    (core / "Info.plist").write_bytes(framework_plist("RbxShimCore"))

    (sdir / "src" / "empty.c").write_text("// re-export only\n")
    redirects, used = {}, set()
    for dep, info in sorted(report["deps"].items()):
        if not info["shim"]:
            continue
        name = shim_name(dep)
        while name in used:
            name += "_"
        used.add(name)
        out = fwdir / f"{name}.framework"
        out.mkdir(exist_ok=True)
        run(cc + ["-install_name", f"@rpath/{name}.framework/{name}", sdir / "src" / "empty.c",
                  f"-Wl,-reexport_library,{core / 'RbxShimCore'}", *reexport_flags(info["reexport"]),
                  "-o", out / name])
        (out / "Info.plist").write_bytes(framework_plist(name))
        redirects[dep] = f"@rpath/{name}.framework/{name}"
    (sdir / "redirects.json").write_text(json.dumps(redirects, indent=1))
    stats["shim_frameworks"] = len(redirects)
    (sdir / "stats.json").write_text(json.dumps(stats, indent=1))
    log(f"RbxShimCore: {stats['classes']} classes, {stats['funcs']} funcs, {stats['data']} data, "
        f"{stats['strings']} strings; {len(redirects)} shim frameworks")


# ---------------------------------------------------------------------------------------------
# patch


def cmd_patch(a):
    work = Path(a.work)
    app = w_app(work)
    man = json.loads((work / "manifest.json").read_text())
    report = json.loads((work / "report.json").read_text())
    redirects = json.loads((work / "shims" / "redirects.json").read_text())
    sdkv = sdk_version()
    failures = []
    for rel in man["machos"]:
        p = app / rel
        # install_name_tool first, on the original binary: `codesign --remove-signature` leaves
        # __LINKEDIT padded in a way install_name_tool refuses. The stale signature is replaced
        # by ldid in the sign step.
        lc = load_commands(p)
        args = []
        for d in lc["deps"]:
            old = d["path"]
            if old in redirects:
                new = redirects[old]
            elif is_system(old):
                new = report["deps"][old]["ios"] or old
            else:
                new = ios_qt_path(old)
            if new != old:
                args += ["-change", old, new]
        if lc["id"] and ios_qt_path(lc["id"]) != lc["id"]:
            args += ["-id", ios_qt_path(lc["id"])]
        want = "@executable_path/Frameworks"
        if want not in lc["rpaths"]:
            args += ["-add_rpath", want]
        if args:
            r = run(["install_name_tool", *args, p], check=False)
            if r.returncode != 0:
                failures.append({"file": rel, "error": r.stderr.strip()})
                continue
        tmp = p.with_name(p.name + ".vt")
        r = run(["xcrun", "vtool", "-set-build-version", "ios", IOS_MIN, sdkv, "-replace", "-output", tmp, p],
                check=False)
        if r.returncode != 0:
            failures.append({"file": rel, "error": "vtool: " + r.stderr.strip()})
            continue
        os.replace(tmp, p)
    (work / "patch.json").write_text(json.dumps({"failures": failures}, indent=1))
    if failures:
        for f in failures:
            log("patch failed:", f["file"], f["error"])
        raise SystemExit(f"{len(failures)} binaries could not be patched")
    log(f"patched {len(man['machos'])} binaries")


# ---------------------------------------------------------------------------------------------
# verify: simulate two-level-namespace binding of the patched bundle


def cmd_verify(a):
    work = Path(a.work)
    app = w_app(work)
    man = json.loads((work / "manifest.json").read_text())
    tbd = TBD(sdk_path())
    main = app / man["main"]
    file_exports: dict[Path, set] = {}

    def resolve_rpath(path: str, rpaths: list[str], loader: Path) -> Path | None:
        subs = {"@executable_path": str(app), "@loader_path": str(loader.parent)}
        cands = [path] if not path.startswith("@rpath/") else [r + path[6:] for r in rpaths]
        for c in cands:
            for k, v in subs.items():
                c = c.replace(k, v)
            if os.path.exists(c):
                return Path(os.path.normpath(c))
        return None

    def exports(dep: str, rpaths, loader: Path, seen=None) -> set | None:
        if dep.startswith("/"):
            return tbd.exports(dep)
        f = resolve_rpath(dep, rpaths, loader)
        if f is None:
            return None
        if f not in file_exports:
            file_exports[f] = set()     # cycle guard
            lc = load_commands(f)
            s = exports_of_file(f)
            for d in lc["deps"]:
                if d["kind"] == "reexport":
                    s |= exports(d["path"], lc["rpaths"] + rpaths, f) or set()
            file_exports[f] = s
        return file_exports[f]

    main_rpaths = load_commands(main)["rpaths"]
    result = {}
    total_bad = 0
    for rel in man["machos"] + [f"Frameworks/{p.name}/{p.stem}" for p in (app / "Frameworks").glob("Shim*.framework")]:
        p = app / rel
        lc = load_commands(p)
        rp = lc["rpaths"] + (main_rpaths if p != main else [])
        by_leaf = {leaf(d["path"]): d for d in lc["deps"]}
        missing_libs = [d["path"] for d in lc["deps"] if d["kind"] != "weak" and exports(d["path"], rp, p) is None]
        unresolved, weak_unresolved = [], 0
        for sym, frm, weak in imports(p):
            if frm == "executable":
                ex = exports_of_file(main)
            else:
                d = by_leaf.get(frm)
                ex = exports(d["path"], rp, p) if d else None
            if ex is None or sym not in ex:
                if weak:
                    weak_unresolved += 1
                else:
                    unresolved.append(f"{sym} (from {frm})")
        plat = run(["xcrun", "vtool", "-show-build", p], check=False).stdout
        result[rel] = {"missing_libs": missing_libs, "unresolved": unresolved[:200],
                       "unresolved_count": len(unresolved), "weak_unresolved": weak_unresolved,
                       "ios_platform": "platform IOS" in plat}
        total_bad += len(unresolved) + len(missing_libs) + (0 if result[rel]["ios_platform"] else 1)
    (work / "verify.json").write_text(json.dumps(result, indent=1))
    write_markdown(work)
    log(f"verify: {total_bad} problems")
    if total_bad and a.strict:
        raise SystemExit("verification failed")


def write_markdown(work: Path):
    rep = json.loads((work / "report.json").read_text())
    ver = json.loads((work / "verify.json").read_text()) if (work / "verify.json").exists() else {}
    stats = json.loads((work / "shims" / "stats.json").read_text()) if (work / "shims" / "stats.json").exists() else {}
    L = [f"# Studio {rep['source_version']} -> iOS (SDK {rep['sdk']})", ""]
    if stats:
        L += [f"Stubs: **{stats['classes']}** ObjC classes, **{stats['funcs']}** functions, "
              f"**{stats['data']}** data, **{stats['strings']}** NSString constants, "
              f"**{stats['shim_frameworks']}** shim frameworks.", ""]
    L += ["## System libraries", "", "| macOS library | iOS | missing symbols |", "|---|---|---:|"]
    for dep, i in sorted(rep["deps"].items(), key=lambda kv: -kv[1]["missing"]):
        tgt = i["ios"] or ("shim -> " + ", ".join(leaf(x) for x in i["reexport"]) if i["reexport"] else "shim (stubs only)")
        L.append(f"| `{leaf(dep)}` | {tgt} | {i['missing']} |")
    if ver:
        L += ["", "## Bind check after patching", "", "| binary | iOS tag | missing libs | unresolved | weak |",
              "|---|---|---|---:|---:|"]
        for rel, v in ver.items():
            L.append(f"| `{rel}` | {'yes' if v['ios_platform'] else '**no**'} | {len(v['missing_libs'])} | "
                     f"{v['unresolved_count']} | {v['weak_unresolved']} |")
        bad = {r: v for r, v in ver.items() if v["unresolved"] or v["missing_libs"]}
        for rel, v in bad.items():
            L += ["", f"<details><summary>{rel}</summary>", "", "```"]
            L += v["missing_libs"] + v["unresolved"][:80]
            L += ["```", "</details>"]
    top = defaultdict(int)
    for dep, syms in rep["missing"].items():
        for s in syms:
            m = re.match(r"_OBJC_(?:META)?CLASS_\$_(\w+)", s)
            if m:
                top[m.group(1)] += 1
    if top:
        L += ["", "## Stubbed ObjC classes", "", ", ".join(f"`{c}`" for c in sorted(top))]
    (work / "report.md").write_text("\n".join(L) + "\n")


# ---------------------------------------------------------------------------------------------
# sign + package


def cmd_sign(a):
    work = Path(a.work)
    app = w_app(work)
    man = json.loads((work / "manifest.json").read_text())
    ent = REPO / "tools" / "entitlements.plist"
    libs, exes = [], []
    for f in sorted(app.rglob("*")):
        if is_macho(f):
            (exes if load_commands(f)["filetype"] == 2 else libs).append(f)
    for f in libs:
        run(["ldid", "-S", f])
    for f in exes:
        run(["ldid", f"-S{ent}", f])
    log(f"signed {len(libs)} libraries, {len(exes)} executables ({man['main']} with entitlements)")


def cmd_package(a):
    work = Path(a.work)
    out = Path(a.out).resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    if out.exists():
        out.unlink()
    subprocess.run(["zip", "-qry", "-X", str(out), "Payload"], cwd=work, check=True)
    log(f"wrote {out} ({out.stat().st_size / 1e6:.0f} MB)")


def cmd_all(a):
    cmd_prepare(a)
    cmd_analyze(a)
    cmd_shims(a)
    cmd_patch(a)
    cmd_verify(a)
    cmd_sign(a)
    cmd_package(a)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("step", choices=["prepare", "analyze", "shims", "patch", "verify", "sign", "package", "all"])
    ap.add_argument("--work", default="build/work")
    ap.add_argument("--zip", help="Mac Studio zip (prepare/all)")
    ap.add_argument("--out", default="build/RobloxStudio.tipa")
    ap.add_argument("--keep-cocoa", action="store_true", help="keep libqcocoa/libqmacstyle in the bundle")
    ap.add_argument("--strict", action="store_true", help="fail if verify finds unresolved imports")
    a = ap.parse_args()
    if a.step in ("prepare", "all") and not a.zip:
        ap.error("--zip is required")
    {"prepare": cmd_prepare, "analyze": cmd_analyze, "shims": cmd_shims, "patch": cmd_patch,
     "verify": cmd_verify, "sign": cmd_sign, "package": cmd_package, "all": cmd_all}[a.step](a)


if __name__ == "__main__":
    main()
