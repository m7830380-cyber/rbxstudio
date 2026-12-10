#!/usr/bin/env python3
"""Read the Qt that ships inside the Mac Studio zip and print a matching configure line for the
iOS Qt build. The iOS platform plugin is linked against Studio's own QtCore/QtGui, so anything
that changes class layouts or vtables (namespace, optional virtuals) has to agree.

Prints GitHub step outputs on stdout:  version=  flags=  key=
"""
import hashlib
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from port import export_trie  # noqa: E402

DEFAULT_VERSION = "5.15.9"

# (feature, class, method): the method is declared only when the feature is on.
FEATURES = [
    ("clipboard", "QPlatformIntegration", "9clipboardEv"),
    ("draganddrop", "QPlatformIntegration", "4dragEv"),
    ("accessibility", "QPlatformIntegration", "13accessibilityEv"),
    ("sessionmanager", "QPlatformIntegration", "createPlatformSessionManager"),
    ("vulkan", "QPlatformIntegration", "createPlatformVulkanInstance"),
    ("systemtrayicon", "QPlatformTheme", "createPlatformSystemTrayIcon"),
    ("shortcut", "QPlatformTheme", "keyBindings"),
]


def member(z: zipfile.ZipFile, name: str, leaf: str) -> str:
    pat = re.compile(rf"(^|/)Contents/Frameworks/{name}\.framework/Versions/(?!Current/)[^/]+/{leaf}$")
    for n in z.namelist():
        if pat.search(n):
            return n
    raise SystemExit(f"{name}.framework/{leaf} not in zip")


def exports(z, name, tmp) -> set:
    p = os.path.join(tmp, name)
    with open(p, "wb") as f:
        f.write(z.read(member(z, name, name)))
    with open(p, "rb") as f:
        fat = f.read(4) == b"\xca\xfe\xba\xbe"
    if fat:
        subprocess.run(["lipo", p, "-thin", "arm64", "-output", p], check=True)
    r = subprocess.run(["nm", "-gUj", p], capture_output=True, text=True)
    return set(r.stdout.split()) | export_trie(p)


def main():
    z = zipfile.ZipFile(sys.argv[1])
    with tempfile.TemporaryDirectory() as tmp:
        core = exports(z, "QtCore", tmp)
        gui = exports(z, "QtGui", tmp)

    version = DEFAULT_VERSION
    try:
        info = plistlib.loads(z.read(member(z, "QtCore", "Resources/Info.plist")))
        v = str(info.get("CFBundleVersion", ""))
        if re.fullmatch(r"5\.15\.\d+", v):
            version = v
    except (SystemExit, KeyError, plistlib.InvalidFileException):
        pass

    flags, notes = [], []
    ns = ""
    for s in core:
        m = re.match(r"^__ZN(\w*?)7QObject16staticMetaObjectE$", s)
        if m:
            pre = m.group(1)
            if pre:
                d = re.match(r"(\d+)", pre)
                ns = pre[len(d.group(1)):len(d.group(1)) + int(d.group(1))]
            break
    else:
        notes.append("QObject::staticMetaObject not found in QtCore exports")
    if ns:
        flags += ["-qtnamespace", ns]
    notes.append(f"namespace: {ns or '(none)'}")

    for feat, cls, meth in FEATURES:
        on = any(f"{len(cls)}{cls}" in s and meth in s for s in gui)
        flags.append(("-feature-" if on else "-no-feature-") + feat)
        notes.append(f"{feat}: {'on' if on else 'off'}")
    gl = any("20QPlatformIntegration" in s and "createPlatformOpenGLContext" in s for s in gui)
    if not gl:
        flags.append("-no-opengl")
    notes.append(f"opengl: {'on (iOS build uses es2)' if gl else 'off'}")

    sys.stderr.write("Mac Qt " + version + ": " + "; ".join(notes) + "\n")
    line = " ".join(flags)
    print(f"version={version}")
    print(f"flags={line}")
    print(f"key={hashlib.sha1(line.encode()).hexdigest()[:12]}")


if __name__ == "__main__":
    main()
