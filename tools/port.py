#!/usr/bin/env python3
"""Port the macOS arm64 Roblox Studio bundle to an iOS (TrollStore) app.

No CPU translation is involved: the Mac build is already arm64. The job is to make dyld on iOS
accept and bind it:

  prepare   unpack the Mac zip and flatten Contents/ into an iOS-style .app
  analyze   find every system library and symbol the binaries import that iOS lacks
  shims     generate + compile RbxShimCore (stubs) and one Shim<Lib>.framework per missing lib
  patch     retag the Mach-Os as iOS, rewrite load commands to iOS paths or shims, fix rpaths
  uikit     link Qt's UIKit platform plugin against Studio's Qt, turn the Studio executable into
            RobloxStudioCore.dylib and put a launcher in front so UIApplicationMain owns startup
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
# Qt plugins that are Cocoa front-ends. The uikit step adds Qt's iOS platform plugin instead.
DROP_PLUGINS = {"platforms/libqcocoa.dylib", "styles/libqmacstyle.dylib"}

# macOS-only libraries -> iOS libraries whose exports stand in for them (the shim re-exports them).
ALIASES = {
    "AppKit": ["UIKit"],
    "AudioUnit": ["AudioToolbox"],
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
        real = runtime_exports(install_name)
        if real is not None:                       # drop symbols newer than the target iOS
            out &= real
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


# The SDK's .tbd files list every symbol up to the newest iOS. The phone runs an older iOS
# (IOS_RUNTIME_ROOT: an iOS simulator runtime's RuntimeRoot of that version), so a symbol only
# counts as present if that runtime's binary really exports it; otherwise dyld aborts at launch.
_RT_CACHE: dict[str, set | None] = {}
_RT_CACHE_LOADED = False


def _load_rt_cache():
    global _RT_CACHE_LOADED
    if _RT_CACHE_LOADED:
        return
    _RT_CACHE_LOADED = True
    cf = os.environ.get("IOS_RUNTIME_CACHE_FILE")
    if cf and Path(cf).is_file():
        data = json.loads(Path(cf).read_text())
        for k, v in data.items():
            _RT_CACHE[k] = None if v is None else set(v)
        log(f"runtime cache: loaded {len(_RT_CACHE)} libraries from {cf}")


def runtime_exports(install_name: str) -> set | None:
    _load_rt_cache()
    if install_name in _RT_CACHE:
        return _RT_CACHE[install_name]
    root = os.environ.get("IOS_RUNTIME_ROOT")
    if not root:
        return None
    f = Path(root) / install_name.lstrip("/")
    res = None
    if f.is_file():
        r = subprocess.run(["nm", "-gUj", "-arch", "arm64", str(f)], capture_output=True, text=True)
        if r.returncode != 0:
            r = subprocess.run(["nm", "-gUj", str(f)], capture_output=True, text=True)
        if r.returncode == 0:
            res = {x.strip() for x in r.stdout.splitlines() if x.strip() and not x.endswith(":")}
    _RT_CACHE[install_name] = res  # set before recursing so re-export cycles terminate
    if res is not None:
        # nm lists only what the binary defines itself; add what it re-exports (libc++ re-exports
        # libc++abi's operator new / __cxa_*, libSystem its libsystem_* parts, umbrellas their subs).
        r = subprocess.run(["otool", "-l", "-arch", "arm64", str(f)], capture_output=True, text=True)
        if r.returncode != 0:
            r = subprocess.run(["otool", "-l", str(f)], capture_output=True, text=True)
        lines = r.stdout.splitlines()
        for i, ln in enumerate(lines):
            if ln.strip() == "cmd LC_REEXPORT_DYLIB":
                for nl in lines[i + 1:i + 4]:
                    nl = nl.strip()
                    if nl.startswith("name "):
                        sub = runtime_exports(nl[5:].split(" (offset")[0].strip())
                        if sub:
                            res |= sub
                        break
    if res is None:
        log(f"runtime: no binary for {install_name} under {root}; trusting the SDK")
    _RT_CACHE[install_name] = res
    return res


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
    # Rbx* keys are read by Studio itself: RbxBaseUrl is the fallback for its BaseUrl when there is no
    # RobloxStudioInstaller.app next to the executable (we drop it); without it every URL is "https:".
    p = {k: v for k, v in mac.items() if k in keep or k.startswith("Rbx")}
    p.setdefault("RbxBaseUrl", "https://www.roblox.com/")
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
    # Studio resolves its content as <executable dir>/../Resources. The shim reports the executable
    # as <app>/Studio/bin/<name>, so the content lives in <app>/Studio/Resources. A top-level
    # Resources (or MacOS) directory would make iOS read the app as an old-style macOS bundle.
    copy_tree_contents(contents / "Resources", app / "Studio" / "Resources")
    (app / "Studio" / "bin").mkdir()
    # Placeholder for the reported executable: Qt's applicationFilePath() keeps the path only if the
    # file exists. Plain text, so codesign does not treat it as code.
    (app / "Studio" / "bin" / Path(APP).stem).write_text("Studio reports its executable here; see shim_common.m\n")
    # AppSettings.xml is written by the Mac installer, not shipped in the package. Studio throws
    # "'AppSettings.xml' not found" without it; put one next to the reported executable and in
    # Resources (whichever it reads), reusing the package's copy if there is one.
    found = sorted(src.rglob("AppSettings.xml"))
    log("AppSettings.xml in package:", [str(f.relative_to(src)) for f in found] or "none")
    settings = found[0].read_bytes() if found else (
        b'<?xml version="1.0" encoding="UTF-8"?>\n<Settings>\n\t<ContentFolder>content</ContentFolder>\n'
        b'\t<BaseUrl>https://www.roblox.com</BaseUrl>\n</Settings>\n')
    # Studio reads its CA bundle from applicationDirPath()/ssl/cacert.pem and .../cacert.pem
    # (applicationDirPath() is the real <app>); without it every HTTPS request fails.
    pem = app / "Studio" / "Resources" / "ssl" / "cacert.pem"
    if pem.exists():
        (app / "ssl").mkdir(exist_ok=True)
        shutil.copy2(pem, app / "ssl" / "cacert.pem")
        shutil.copy2(pem, app / "cacert.pem")
    else:
        log("warning: Resources/ssl/cacert.pem not in package")
    # Studio checks QCoreApplication::applicationDirPath() (the real <app>) and <that>/../Resources.
    for d in (app, app / "Studio" / "bin", app / "Studio" / "Resources"):
        if not (d / "AppSettings.xml").exists():
            (d / "AppSettings.xml").write_bytes(settings)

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

    if os.environ.get("IOS_RUNTIME_ROOT"):
        checked = sum(1 for v in _RT_CACHE.values() if v is not None)
        log(f"runtime check: {checked}/{len(_RT_CACHE)} libraries read from {os.environ['IOS_RUNTIME_ROOT']}")
        cf = os.environ.get("IOS_RUNTIME_CACHE_FILE")
        if cf and _RT_CACHE:
            Path(cf).parent.mkdir(parents=True, exist_ok=True)
            Path(cf).write_text(json.dumps({k: None if v is None else sorted(v) for k, v in _RT_CACHE.items()}))
            log(f"runtime cache: saved {len(_RT_CACHE)} libraries to {cf}")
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

    # symbols hand-implemented in shim_common.m (via __asm__("_name")) are not generated
    manual = set(re.findall(r'__asm__\("(_\w+)"\)', (REPO / "shim" / "shim_common.m").read_text()))
    funcs = [f for f in funcs if f not in manual]
    datas = [d for d in datas if d not in manual]
    strings = {k: v for k, v in strings.items() if k not in manual}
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
    cxx_obj = sdir / "src" / "shim_cxx.o"
    run(["xcrun", "--sdk", "iphoneos", "clang++", "-target", f"arm64-apple-ios{IOS_MIN}", "-isysroot", sdk,
         "-c", "-O1", "-std=c++17", REPO / "shim" / "shim_cxx.cpp", "-o", cxx_obj])

    cc = ["xcrun", "--sdk", "iphoneos", "clang", "-target", f"arm64-apple-ios{IOS_MIN}", "-isysroot", sdk,
          "-dynamiclib", "-fobjc-arc", "-O1", "-Wno-incompatible-library-redeclaration",
          "-Wno-builtin-requires-header", "-Wl,-headerpad_max_install_names",
          "-Wl,-rpath,@loader_path/..", "-Wl,-rpath,@executable_path/Frameworks"]
    fwdir = app / "Frameworks"

    core = fwdir / "RbxShimCore.framework"
    core.mkdir(parents=True, exist_ok=True)
    run(cc + ["-install_name", "@rpath/RbxShimCore.framework/RbxShimCore", "-framework", "Foundation",
              "-framework", "Security",
              "-framework", "Metal",
              "-framework", "CoreGraphics",
              "-framework", "QuartzCore",
              "-framework", "UniformTypeIdentifiers",
              "-I", sdir / "src", sdir / "src" / "shim_common.m", sdir / "src" / "RbxShimCore.m",
              cxx_obj, "-lc++", "-o", core / "RbxShimCore"])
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
# uikit: Qt's iOS platform plugin + a launcher that lets it own process startup

CORE = "RobloxStudioCore"
LC_SEGMENT_64, LC_MAIN, LC_LOAD_DYLINKER, LC_DYLD_ENVIRONMENT = 0x19, 0x80000028, 0xE, 0x27
# Main-thread stack Qt sets aside for Studio's main() (iOS main thread stack is 1 MB).
QT_USER_STACK = 640 * 1024
QPA_CLASSES = ["20QPlatformIntegration", "14QPlatformTheme", "15QPlatformWindow", "15QPlatformScreen",
               "21QPlatformBackingStore", "21QPlatformInputContext", "17QPlatformServices",
               "24QPlatformNativeInterface", "22QPlatformOpenGLContext", "17QPlatformClipboard",
               "15QPlatformCursor", "13QPlatformMenu", "16QPlatformMenuBar", "17QPlatformMenuItem"]


def exe_to_dylib(p: Path, install_name: str) -> int:
    """Turn an MH_EXECUTE into an MH_DYLIB that dlopen accepts. Returns the entry point offset.

    Segment indices must not change (rebase/fixup info refers to segments by index), so
    __PAGEZERO stays as an empty, renamed segment. LC_MAIN and LC_LOAD_DYLINKER are dropped and an
    LC_ID_DYLIB is added in the header padding."""
    d = bytearray(p.read_bytes())
    magic, _cpu, _sub, ftype, ncmds, sizeofcmds, flags, _r = struct.unpack_from("<8I", d)
    if magic != 0xFEEDFACF or ftype != 2:
        raise SystemExit(f"{p}: not a thin 64-bit executable (filetype {ftype})")
    o, cmds, text_vm, first_sect, entry = 32, [], None, None, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", d, o)
        raw = bytearray(d[o:o + size])
        if cmd == LC_SEGMENT_64:
            seg = raw[8:24].rstrip(b"\0")
            vmaddr = struct.unpack_from("<Q", raw, 24)[0]
            nsects = struct.unpack_from("<I", raw, 64)[0]
            if seg == b"__TEXT":
                text_vm = vmaddr
            for s in range(nsects):
                off = struct.unpack_from("<I", raw, 72 + s * 80 + 48)[0]
                if off and (first_sect is None or off < first_sect):
                    first_sect = off
        if cmd == LC_MAIN:
            entry = struct.unpack_from("<Q", raw, 8)[0]
        elif cmd in (LC_LOAD_DYLINKER, LC_DYLD_ENVIRONMENT):
            pass
        else:
            cmds.append(raw)
        o += size
    if entry is None or text_vm is None or first_sect is None:
        raise SystemExit(f"{p}: no LC_MAIN/__TEXT")
    for raw in cmds:
        if struct.unpack_from("<I", raw)[0] == LC_SEGMENT_64 and raw[8:24].rstrip(b"\0") == b"__PAGEZERO":
            raw[8:24] = b"__RBXNULL".ljust(16, b"\0")
            struct.pack_into("<4Q2I", raw, 24, text_vm, 0, 0, 0, 0, 0)
    name = install_name.encode() + b"\0"
    name += b"\0" * (-(24 + len(name)) % 8)
    cmds.append(bytearray(struct.pack("<6I", LC_ID_DYLIB, 24 + len(name), 24, 1, 0x10000, 0x10000) + name))
    blob = b"".join(cmds)
    if 32 + len(blob) > first_sect:
        raise SystemExit(f"{p}: header padding too small for LC_ID_DYLIB ({32 + len(blob)} > {first_sect})")
    flags &= ~0x200000                                          # MH_PIE is for executables only
    struct.pack_into("<I", d, 12, 6)                            # MH_DYLIB
    struct.pack_into("<III", d, 16, len(cmds), len(blob), flags)
    end = 32 + max(sizeofcmds, len(blob))
    d[32:end] = blob + b"\0" * (end - 32 - len(blob))
    p.write_bytes(bytes(d))
    return entry


def macho_sections(d: bytes) -> list[tuple[str, str, int, int, int]]:
    """[(segment, section, vmaddr, size, fileoff)] of a thin 64-bit Mach-O."""
    ncmds = struct.unpack_from("<I", d, 16)[0]
    o, out = 32, []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", d, o)
        if cmd == LC_SEGMENT_64:
            for s in range(struct.unpack_from("<I", d, o + 64)[0]):
                so = o + 72 + s * 80
                sect = d[so:so + 16].rstrip(b"\0").decode()
                seg = d[so + 16:so + 32].rstrip(b"\0").decode()
                addr, sz = struct.unpack_from("<QQ", d, so + 32)
                off = struct.unpack_from("<I", d, so + 48)[0]
                out.append((seg, sect, addr, sz, off))
        o += size
    return out


def _sx(v: int, bits: int) -> int:
    return v - (1 << bits) if v & (1 << (bits - 1)) else v


def patch_crash_reporter(p: Path, text_vm: int) -> dict:
    """Studio keeps the crash reporter its setupCrashHandler made in a global and calls through it
    without null checks. Crashpad cannot start on iOS (no RobloxCrashHandler helper), so the global
    stays null and the first crash annotation faults. Patch the store away and take the 'failed to
    start' branch; the launcher puts a no-op reporter in the global (Info.plist RbxCrashSlot)."""
    d = bytearray(p.read_bytes())
    secs = macho_sections(d)
    text = next(s for s in secs if s[:2] == ("__TEXT", "__text"))
    cstr = next(s for s in secs if s[:2] == ("__TEXT", "__cstring"))
    msg = b"[FLog::Output] {} : started crashpad handler for {}\0"
    i = d.find(msg, cstr[4], cstr[4] + cstr[3])
    if i < 0:
        return {"error": "crashpad message not found"}
    s_vm = cstr[2] + (i - cstr[4])
    t0, t1 = text[4], text[4] + text[3]
    ins = lambda fo: struct.unpack_from("<I", d, fo)[0]
    vm = lambda fo: text[2] + (fo - t0)

    def adrp(fo):
        w = ins(fo)
        if w & 0x9F000000 != 0x90000000:
            return None
        imm = _sx((((w >> 5) & 0x7FFFF) << 2) | ((w >> 29) & 3), 21) << 12
        return w & 31, (vm(fo) & ~0xFFF) + imm

    def add_imm(fo):
        w = ins(fo)
        if w & 0xFFC00000 != 0x91000000:
            return None
        return w & 31, (w >> 5) & 31, (w >> 10) & 0xFFF

    refs = []
    for r in range(31):
        pat = struct.pack("<I", 0x91000000 | ((s_vm & 0xFFF) << 10) | (r << 5) | r)
        j = d.find(pat, t0, t1)
        while j >= 0:
            if j % 4 == 0 and j - 4 >= t0:
                a = adrp(j - 4)
                if a and a[0] == r and a[1] + (s_vm & 0xFFF) == s_vm:
                    refs.append(j - 4)
            j = d.find(pat, j + 1, t1)
    if len(refs) != 1:
        return {"error": f"{len(refs)} references to the crashpad message"}
    ref = refs[0]
    # adrp xG / add xG, xG, #lo / str x0, [xG]   (within 0x200 bytes before the message)
    store = None
    for fo in range(ref - 8, max(t0, ref - 0x200), -4):
        a, b = adrp(fo - 4), add_imm(fo)
        w = ins(fo + 4)
        if a and b and b[0] == b[1] == a[0] and w & 0xFFFFFC00 == 0xF9000000 and (w >> 5) & 31 == a[0] \
                and w & 31 == 0:
            store, reg, glob = fo + 4, a[0], a[1] + b[2]
            break
    if store is None:
        return {"error": "reporter store not found"}
    cbz = loaded = None
    for fo in range(store + 4, ref, 4):
        w = ins(fo)
        if loaded is None and w & 0xFFFFFC00 == 0xF9400000 and (w >> 5) & 31 == reg:
            loaded = w & 31                                        # ldr xR, [xG]
        elif loaded is not None and w & 0xFF00001F == 0xB4000000 | loaded:
            cbz = fo                                               # cbz xR, failed
            break
    if cbz is None:
        return {"error": "reporter null check not found"}
    target = vm(cbz) + _sx((ins(cbz) >> 5) & 0x7FFFF, 19) * 4
    struct.pack_into("<I", d, store, 0xD503201F)                  # nop
    struct.pack_into("<I", d, cbz, 0x14000000 | (((target - vm(cbz)) >> 2) & 0x3FFFFFF))
    p.write_bytes(bytes(d))
    return {"slot": glob - text_vm, "store": hex(vm(store)), "branch": hex(vm(cbz)), "to": hex(target)}


def patch_dxt_cap(p: Path) -> dict:
    """The Metal device setup sets caps.DXT = 1 unconditionally (every Mac GPU has BC), then probes
    a BC1 texture (mov w2,#0x82 = MTLPixelFormatBC1_RGBA) into the next byte. iOS GPUs without BC
    then get BC textures that cannot be created -> 'OutOfMemoryGraphics'. Drop the constant store
    and store the probe result as a halfword over both bytes (DXT = probe, next byte = 0)."""
    d = bytearray(p.read_bytes())
    text = next(s for s in macho_sections(d) if s[:2] == ("__TEXT", "__text"))
    t0, t1 = text[4], text[4] + text[3]
    ins = lambda fo: struct.unpack_from("<I", d, fo)[0]
    is_strb_sp_w8 = lambda w: w & 0xFFC003FF == 0x390003E8
    hits = []
    j = d.find(struct.pack("<I", 0x52801042), t0, t1)              # mov w2, #0x82
    while j >= 0:
        if j % 4 == 0:
            for fo in range(j, min(t1, j + 0x100), 4):
                w = ins(fo)
                if is_strb_sp_w8(w) and ins(fo - 4) == 0x1A9F07E8:   # cset w8, ne; strb w8,[sp,#k]
                    k = (w >> 10) & 0xFFF
                    for bo in range(j, max(t0, j - 0x100), -4):
                        if ins(bo) == 0x390003E8 | ((k - 1) << 10):
                            hits.append((bo, fo, k))
                            break
                    break
        j = d.find(struct.pack("<I", 0x52801042), j + 1, t1)
    if len(hits) != 1 or hits[0][2] % 2 != 1:
        return {"error": f"{len(hits)} DXT probe sites"}
    bo, fo, k = hits[0]
    struct.pack_into("<I", d, bo, 0xD503201F)                      # nop (caps.DXT = 1)
    struct.pack_into("<I", d, fo, 0x790003E8 | (((k - 1) // 2) << 10))  # strh w8, [sp, #k-1]
    p.write_bytes(bytes(d))
    return {"const_store": hex(text[2] + bo - t0), "probe_store": hex(text[2] + fo - t0)}


def patch_gpu_frame_max(p: Path) -> dict:
    """The Metal command-buffer completion block stores its frame number into the device's
    'completed frame' counter with a plain stlr. When completions arrive out of order (seen in the
    simulator), the counter goes backwards and the main thread waits forever for a frame that
    already finished. Make the store an atomic unsigned max (stumaxl x20, [x8])."""
    d = bytearray(p.read_bytes())
    text = next(s for s in macho_sections(d) if s[:2] == ("__TEXT", "__text"))
    t0, t1 = text[4], text[4] + text[3]
    # add x8, x19, #0x240 ; stlr x20, [x8] ; add x0, x19, #0x258
    pat = struct.pack("<3I", 0x91090268, 0xC89FFD14, 0x91096260)
    hits, i = [], d.find(pat, t0, t1)
    while i >= 0:
        if i % 4 == 0:
            hits.append(i)
        i = d.find(pat, i + 1, t1)
    if len(hits) != 1:
        return {"error": f"{len(hits)} completion-store sites"}
    fo = hits[0] + 4
    struct.pack_into("<I", d, fo, 0xF874611F)                      # stumaxl x20, [x8]
    p.write_bytes(bytes(d))
    return {"site": hex(text[2] + fo - t0)}


def prl_libs(prl: Path, qt: Path) -> list[str]:
    if not prl.exists():
        return []
    m = re.search(r"^QMAKE_PRL_LIBS\s*=\s*(.*)$", prl.read_text(), re.M)
    if not m:
        return []
    s = m.group(1)
    for k, v in (("$$[QT_INSTALL_LIBS]", qt / "lib"), ("$$[QT_INSTALL_PLUGINS]", qt / "plugins"),
                 ("$$[QT_INSTALL_PREFIX]", qt)):
        s = s.replace(k, str(v))
    toks, out = s.split(), []
    i = 0
    while i < len(toks):
        t = toks[i]
        if t in ("-framework", "-weak_framework") and i + 1 < len(toks):
            out.append(f"{t} {toks[i + 1]}")
            i += 2
            continue
        out.append(t)
        i += 1
    return out


def ld_undefined(text: str) -> list[str]:
    return sorted(set(re.findall(r'^\s+"(.+)", referenced from:', text, re.M)))


def symbol_set(paths) -> set:
    out = set()
    for p in paths:
        r = run(["nm", "-gUj", p], check=False, quiet=True)
        out |= {s for s in r.stdout.split() if s.startswith("_")}
    return out


def patch_login_gate(p: Path) -> dict:
    """Bypass LoginController::handleNoLocalCredentials branch so Studio proceeds without stored cookies."""
    d = bytearray(p.read_bytes())
    sec = next((s for s in macho_sections(bytes(d)) if s[:2] == ("__TEXT", "__text")), None)
    if sec is None:
        return {"error": "no __TEXT,__text"}
    _, _, _, sz, off = sec
    # orr w23, w20, w21; tbz w23, #0x0, +0xc; mov w21, #0x1; b +0x398
    pat = b"\x97\x02\x15\x2a\x77\x00\x00\x36\x35\x00\x80\x52\xe6\x00\x00\x14"
    text = d[off:off + sz]
    hits = [i for i in range(0, len(text) - len(pat) + 1, 4) if text[i:i + len(pat)] == pat]
    if len(hits) != 1:
        return {"error": f"pattern count={len(hits)}"}
    patch_off = off + hits[0] + 4
    d[patch_off:patch_off + 4] = b"\x1f\x20\x03\xd5"  # nop
    p.write_bytes(bytes(d))
    return {"patched": hex(patch_off)}


def patch_login_page_gate(p: Path) -> dict:
    """Bypass early unauthenticated LoginPage gate (0x1029aaed4 / 0x1029aafc8) so Studio skips LoginPage."""
    d = bytearray(p.read_bytes())
    sec = next((s for s in macho_sections(bytes(d)) if s[:2] == ("__TEXT", "__text")), None)
    if sec is None:
        return {"error": "no __TEXT,__text"}
    _, _, _, sz, off = sec
    text = d[off:off + sz]
    # str wzr, [x0, #0x20]; strb w3, [x0, #0x24]; stp x1, x2, [x0, #0x28]; mov x20, x0
    pat1 = b"\x1f\x20\x00\xb9\x03\x90\x00\x39\x01\x88\x02\xa9\xf4\x03\x00\xaa"
    hits1 = [i for i in range(0, len(text) - len(pat1) + 1, 4) if text[i:i + len(pat1)] == pat1]
    if len(hits1) != 1:
        return {"error": f"pat1 count={len(hits1)}"}
    # +0x24 is tbnz w3, #0x0, +0x24 -> b +0x24
    p1 = off + hits1[0] + 0x24
    if d[p1:p1 + 4] != b"\x23\x01\x00\x37":
        return {"error": f"unexpected insn at p1: {d[p1:p1 + 4].hex()}"}
    d[p1:p1 + 4] = b"\x09\x00\x00\x14"
    # ldrb w8, [x0, #0x24]; tbnz w8, #0x0, +0x34; mov x19, x0 -> b +0x34
    pat2 = b"\x08\x90\x40\x39\xa8\x01\x00\x37\xf3\x03\x00\xaa"
    hits2 = [i for i in range(0, len(text) - len(pat2) + 1, 4) if text[i:i + len(pat2)] == pat2]
    patched = [hex(p1)]
    if len(hits2) == 1:
        p2 = off + hits2[0] + 4
        d[p2:p2 + 4] = b"\x0d\x00\x00\x14"
        patched.append(hex(p2))
    p.write_bytes(bytes(d))
    return {"patched": patched}


def cmd_uikit(a):
    work = Path(a.work)
    app = w_app(work)
    man = json.loads((work / "manifest.json").read_text())
    if not a.qt_ios:
        log("uikit: no --qt-ios given, keeping the headless layout")
        return
    if man.get("core"):
        raise SystemExit("uikit already ran on this work dir")
    qt = Path(a.qt_ios).resolve()
    plug = qt / "plugins" / "platforms" / "libqios.a"
    if not plug.exists():
        raise SystemExit(f"{plug} missing: build Qt for iOS first (tools/build_qt_ios.sh)")
    qd = work / "qios"
    if qd.exists():
        shutil.rmtree(qd)
    qd.mkdir()
    sdk = sdk_path()
    cxx = ["xcrun", "--sdk", "iphoneos", "clang++", "-target", f"arm64-apple-ios{IOS_MIN}", "-isysroot", sdk]
    info: dict = {"qt": str(qt)}

    # iOS builds of the QtCore pieces whose Mac builds would do the wrong thing for the plugin
    # (qt_apple_sharedApplication asks NSApplication; the CF event dispatcher lacks UIKit hooks).
    core_a = qt / "lib" / "libQt5Core.a"
    members = run(["ar", "-t", core_a]).stdout.split()
    forced = []
    for want in ("qcore_mac.o", "qeventdispatcher_cf.o"):
        if want in members:
            subprocess.run(["ar", "-x", str(core_a), want], cwd=qd, check=True)
            forced.append(qd / want)
    info["forced_objects"] = [f.name for f in forced]
    glue = qd / "qios_glue.o"
    mobctrl = qd / "mobile_controls.o"
    qinc = qt / "include"
    vdir = next(d for d in sorted((qinc / "QtCore").iterdir()) if d.is_dir() and re.match(r"\d+\.\d+\.\d+$", d.name))
    incs = [y for d in (qinc, qinc / "QtCore", qinc / "QtGui", vdir, vdir / "QtCore",
                        qinc / "QtGui" / vdir.name, qt / "mkspecs" / "macx-ios-clang") for y in ("-I", d)]
    run(cxx + ["-c", "-O1", "-std=c++17", "-DQT_NO_DEBUG", *incs, REPO / "shim" / "qios_glue.cpp", "-o", glue])
    run(cxx + ["-c", "-O1", "-std=c++17", "-fobjc-arc", "-DQT_NO_DEBUG", *incs, REPO / "shim" / "mobile_controls.mm", "-o", mobctrl])

    libs = []
    for prl in [plug.with_suffix(".prl")] + sorted((qt / "lib").glob("libQt5*Support.prl")):
        libs += prl_libs(prl, qt)
    fallback_names = ("Qt5Core", "Qt5Gui")
    normal, fallback = [], []
    for t in libs:
        (fallback if any(f"-l{n}" == t or f"lib{n}.a" in t for n in fallback_names) else normal).append(t)
    for t in prl_libs(qt / "lib" / "libQt5Gui.prl", qt) + prl_libs(core_a.with_suffix(".prl"), qt):
        fallback.append(t)
    dedup = lambda xs: [x for i, x in enumerate(xs) if x not in xs[:i]]
    normal, fallback = dedup(normal), dedup(fallback)
    sysfw = ["UIKit", "Foundation", "QuartzCore", "CoreText", "CoreGraphics", "CoreFoundation", "OpenGLES",
             "AudioToolbox", "MobileCoreServices", "ImageIO", "AssetsLibrary", "Photos", "Metal",
             "UniformTypeIdentifiers"]
    out = app / "Frameworks" / "libqios.dylib"
    base = cxx + ["-dynamiclib", "-install_name", "@rpath/libqios.dylib", "-Wl,-headerpad_max_install_names",
                  "-Wl,-rpath,@loader_path", "-Wl,-rpath,@executable_path/Frameworks",
                  "-Wl,-unexported_symbol,_main", "-F", app / "Frameworks", "-framework", "QtGui",
                  "-framework", "QtCore", f"-Wl,-force_load,{plug}", glue, mobctrl, *forced,
                  "-L", qt / "lib", "-L", qt / "plugins" / "platforms"]
    split = lambda xs: [y for x in xs for y in x.split(" ", 1)]
    tail = [y for f in sysfw for y in ("-framework", f)] + ["-lz", "-lc++", "-o", out]

    # 1: only Studio's Qt for QtCore/QtGui. 2: let the iOS archives fill gaps (logged).
    # 3: stub what is still missing.
    r = run(base + split(normal) + tail, check=False)
    info["undefined_strict"] = ld_undefined(r.stderr + r.stdout)
    info["pass"] = 1
    if r.returncode != 0:
        info["pass"] = 2
        cmd2 = base + split(normal) + split(fallback) + ["-Wl,-why_load"] + tail
        r = run(cmd2, check=False)
        if r.returncode != 0 and "why_load" in r.stderr:
            cmd2.remove("-Wl,-why_load")
            r = run(cmd2, check=False)
        txt = r.stdout + r.stderr
        info["pulled_from_ios_qt"] = sorted(set(re.findall(r"(libQt5(?:Core|Gui)\.a\([^)]+\))", txt)))
        info["undefined_pass2"] = ld_undefined(txt)
        if r.returncode != 0:
            info["pass"] = 3
            und = set(info["undefined_pass2"])
            inputs = [plug, glue, *forced] + sorted((qt / "lib").glob("libQt5*Support.a"))
            mangled = set()
            for p in inputs:
                rr = run(["nm", "-uj", p], check=False, quiet=True)
                mangled |= {s for s in rr.stdout.split() if s.startswith("_")}
            ml = sorted(mangled)
            dem = subprocess.run(["xcrun", "c++filt"], input="\n".join(ml), capture_output=True,
                                 text=True).stdout.splitlines()
            pick = {}
            for m_, d_ in zip(ml, dem):
                pick.setdefault(m_, m_)
                pick.setdefault(d_.strip(), m_)
            stubs, src = [], ['#include <stdio.h>']
            for i, u in enumerate(sorted(und)):
                m_ = pick.get(u)
                if not m_:
                    continue
                stubs.append(m_)
                if u.startswith(("vtable for", "typeinfo")) or "staticMetaObject" in u:
                    src.append(f'__attribute__((used, aligned(16))) char rbx_qd{i}[512] __asm__("{m_}");')
                else:
                    src.append(f'long rbx_qs{i}(void) __asm__("{m_}");\nlong rbx_qs{i}(void) {{ static int once; '
                               f'if (!once++) fprintf(stderr, "libqios stub called: %s\\n", "{objc_str(u)}"); return 0; }}')
            (qd / "stubs.c").write_text("\n".join(src) + "\n")
            run(["xcrun", "--sdk", "iphoneos", "clang", "-target", f"arm64-apple-ios{IOS_MIN}", "-isysroot", sdk,
                 "-c", qd / "stubs.c", "-o", qd / "stubs.o"])
            info["stubbed"] = stubs
            r = run(base + [qd / "stubs.o"] + split(normal) + split(fallback) + tail, check=False)
            if r.returncode != 0:
                info["error"] = (r.stdout + r.stderr)[-6000:]
                (work / "qios.json").write_text(json.dumps(info, indent=1))
                sys.stderr.write(info["error"])
                raise SystemExit("libqios.dylib did not link")

    # Anything libqios defines that Studio's Qt also exports is a second copy of Studio's Qt code
    # (only the forced objects are meant to be). Two-level binding makes libqios use its own copy.
    mine = {x for x in run(["nm", "-gUj", out], quiet=True).stdout.split()}
    meant = set()
    for f in forced + [glue, mobctrl]:
        meant |= set(run(["nm", "-gUj", f], quiet=True).stdout.split())
    studio_qt = set()
    for fw in ("QtCore", "QtGui"):
        studio_qt |= exports_of_file(app / "Frameworks" / f"{fw}.framework" / fw)
    info["duplicates_of_studio_qt"] = sorted((mine & studio_qt) - meant)

    # QPA classes must have the same virtuals on both sides; differing method sets point at a
    # feature mismatch between Studio's Qt and the iOS build.
    mac_gui = exports_of_file(app / "Frameworks" / "QtGui.framework" / "QtGui")
    ios_gui = symbol_set([qt / "lib" / "libQt5Gui.a"])
    qpa = lambda ss: {s for s in ss if any(c in s for c in QPA_CLASSES) and s.startswith("__ZN")}
    mq, iq = qpa(mac_gui), qpa(ios_gui)
    info["qpa_mac_only"] = sorted(mq - iq)
    info["qpa_ios_only"] = sorted(iq - mq)

    # Studio executable -> RobloxStudioCore; the launcher takes its place as CFBundleExecutable.
    main_rel = man["main"]
    exe = app / main_rel
    core = app / CORE
    os.replace(exe, core)
    entry = exe_to_dylib(core, f"@executable_path/{CORE}")
    info["entryoff"] = entry
    text_vm = next(s[2] - s[4] for s in macho_sections(core.read_bytes()) if s[:2] == ("__TEXT", "__text"))
    info["crash_reporter"] = patch_crash_reporter(core, text_vm)
    info["dxt_cap"] = patch_dxt_cap(core)
    info["gpu_frame_max"] = patch_gpu_frame_max(core)
    info["login_gate"] = patch_login_gate(core)
    info["login_page_gate"] = patch_login_page_gate(core)
    log(f"uikit: login_gate={info['login_gate']} login_page_gate={info['login_page_gate']}")
    # Studio's allocator is mimalloc, which replaces malloc/free through __interpose. In the Mac
    # build it is a launch-time dependency of the executable; now that Studio is dlopened, the
    # launcher must link it so its interposes cover every image (else Qt frees mi_malloc memory).
    mimalloc = sorted(str(f) for f in app.rglob("*mimalloc*") if f.is_file() and is_macho(f))
    info["mimalloc"] = [os.path.relpath(f, app) for f in mimalloc]
    run(["xcrun", "--sdk", "iphoneos", "clang", "-target", f"arm64-apple-ios{IOS_MIN}", "-isysroot", sdk,
         "-fobjc-arc", "-O1", "-framework", "Foundation", "-framework", "UIKit", "-framework", "CoreGraphics",
         "-framework", "UniformTypeIdentifiers",
         "-Wl,-rpath,@executable_path/Frameworks",
         "-Wl,-rpath,@executable_path", REPO / "shim" / "launcher.m", REPO / "shim" / "launcher_ui.m",
         # Linked (not dlopened) so RbxShimCore loads at launch: dyld only honours __interpose
         # tuples from launch-time images.
         "-F", app / "Frameworks", "-framework", "RbxShimCore", *mimalloc, "-o", exe])

    plist = plistlib.loads((app / "Info.plist").read_bytes())
    plist.update({"RbxEntryOffset": entry, "QtRunLoopIntegrationStackSize": QT_USER_STACK})
    if "slot" in info["crash_reporter"]:
        plist["RbxCrashSlot"] = info["crash_reporter"]["slot"]
    else:
        log("uikit: crash reporter patch skipped:", info["crash_reporter"].get("error"))
    (app / "Info.plist").write_bytes(plistlib.dumps(plist))

    man["machos"] = [CORE if m == main_rel else m for m in man["machos"]] + [main_rel, "Frameworks/libqios.dylib"]
    man["core"] = CORE
    (work / "manifest.json").write_text(json.dumps(man, indent=1))
    (work / "qios.json").write_text(json.dumps(info, indent=1))
    log(f"uikit: libqios.dylib linked in pass {info['pass']} ({len(info['undefined_strict'])} symbols missing "
        f"from Studio's Qt, {len(info.get('stubbed', []))} stubbed), QPA mismatch "
        f"{len(info['qpa_mac_only'])}/{len(info['qpa_ios_only'])}, Studio entry at 0x{entry:x}, "
        f"launcher links {info['mimalloc'] or 'no mimalloc (not found)'}")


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
    qi = json.loads((work / "qios.json").read_text()) if (work / "qios.json").exists() else None
    if qi:
        L += ["", "## UIKit layer (libqios.dylib)", "",
              f"Linked in pass {qi.get('pass')} (1 = only Studio's Qt, 2 = iOS Qt archives filled gaps, "
              f"3 = stubs). Studio entry offset: `{hex(qi['entryoff']) if 'entryoff' in qi else '?'}`.", "",
              f"- symbols Studio's Qt lacks: {len(qi.get('undefined_strict', []))}",
              f"- iOS Qt objects pulled in: {len(qi.get('pulled_from_ios_qt', []))} (forced: "
              f"{', '.join(qi.get('forced_objects', [])) or 'none'})",
              f"- stubbed: {len(qi.get('stubbed', []))}",
              f"- duplicates of Studio's Qt code: {len(qi.get('duplicates_of_studio_qt', []))}",
              f"- QPA methods only in Studio's Qt / only in iOS Qt: {len(qi.get('qpa_mac_only', []))} / "
              f"{len(qi.get('qpa_ios_only', []))}"]
        for key in ("undefined_strict", "pulled_from_ios_qt", "duplicates_of_studio_qt", "stubbed", "qpa_mac_only", "qpa_ios_only"):
            if qi.get(key):
                L += ["", f"<details><summary>{key}</summary>", "", "```"] + qi[key][:150] + ["```", "</details>"]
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
    cmd_uikit(a)
    cmd_verify(a)
    cmd_sign(a)
    cmd_package(a)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("step", choices=["prepare", "analyze", "shims", "patch", "uikit", "verify", "sign", "package",
                                         "all"])
    ap.add_argument("--work", default="build/work")
    ap.add_argument("--zip", help="Mac Studio zip (prepare/all)")
    ap.add_argument("--out", default="build/RobloxStudio.tipa")
    ap.add_argument("--keep-cocoa", action="store_true", help="keep libqcocoa/libqmacstyle in the bundle")
    ap.add_argument("--qt-ios", help="static Qt for iOS (tools/build_qt_ios.sh prefix) for the UIKit layer")
    ap.add_argument("--strict", action="store_true", help="fail if verify finds unresolved imports")
    a = ap.parse_args()
    if a.step in ("prepare", "all") and not a.zip:
        ap.error("--zip is required")
    {"prepare": cmd_prepare, "analyze": cmd_analyze, "shims": cmd_shims, "patch": cmd_patch, "uikit": cmd_uikit,
     "verify": cmd_verify, "sign": cmd_sign, "package": cmd_package, "all": cmd_all}[a.step](a)


if __name__ == "__main__":
    main()
