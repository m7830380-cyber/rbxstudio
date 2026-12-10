#!/usr/bin/env python3
"""Smoke-test the built iOS app in the iOS Simulator on the (Apple silicon) CI runner.

The device build is arm64 iOS code, which is exactly what an Apple silicon simulator runs; only the
platform tag differs. This copies Payload/RobloxStudio.app, retags every Mach-O as iOS Simulator,
signs it ad hoc, installs it in a fresh simulator, launches it and records what happens:

  OUT/port.log        the launcher's log (RBXPORT_LOG)
  OUT/stdout.txt      the app's stdout / stderr
  OUT/stderr.txt
  OUT/shot-*.png      screenshots during the run
  OUT/crash/*.ips     crash reports of the app
  OUT/syslog.txt      the simulator's unified log for the app (and launch failures)
  OUT/simtest.json    summary; OUT/simtest.md the same for the job summary

It never fails the job: the result is data for the next fix.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from port import APP, BUNDLE_ID, IOS_MIN, is_macho, load_commands, sdk_version  # noqa: E402


def sh(cmd, check=False, **kw):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, **kw)
    if check and r.returncode != 0:
        raise SystemExit(f"{' '.join(map(str, cmd))} failed:\n{r.stdout}{r.stderr}")
    return r


def make_sim_app(src: Path, dst: Path) -> dict:
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(src, dst, symlinks=True)
    sdkv = sdk_version()
    machos = [f for f in sorted(dst.rglob("*")) if is_macho(f)]
    problems = []
    for f in machos:
        tmp = f.with_name(f.name + ".vt")
        r = sh(["xcrun", "vtool", "-set-build-version", "iossim", IOS_MIN, sdkv, "-replace", "-output", tmp, f])
        if r.returncode != 0:
            sh(["codesign", "--remove-signature", f])
            r = sh(["xcrun", "vtool", "-set-build-version", "iossim", IOS_MIN, sdkv, "-replace", "-output", tmp, f])
        if r.returncode != 0:
            problems.append(f"vtool {f.relative_to(dst)}: {r.stderr.strip()}")
            continue
        os.replace(tmp, f)
    pl = plistlib.loads((dst / "Info.plist").read_bytes())
    pl["CFBundleSupportedPlatforms"] = ["iPhoneSimulator"]
    pl["DTPlatformName"] = "iphonesimulator"
    (dst / "Info.plist").write_bytes(plistlib.dumps(pl))
    exe = dst / pl["CFBundleExecutable"]
    # nested code first, the main executable last (as part of the bundle signature)
    for f in machos:
        if f == exe:
            continue
        r = sh(["codesign", "-f", "-s", "-", "--timestamp=none", f])
        if r.returncode != 0:
            problems.append(f"codesign {f.relative_to(dst)}: {r.stderr.strip()}")
    for fw in sorted(dst.glob("Frameworks/*.framework")):
        sh(["codesign", "-f", "-s", "-", "--timestamp=none", fw])
    r = sh(["codesign", "-f", "-s", "-", "--timestamp=none", dst])
    if r.returncode != 0:
        problems.append(f"codesign app: {r.stderr.strip()}")
    return {"machos": len(machos), "problems": problems, "executable": pl["CFBundleExecutable"]}


def pick_device() -> tuple[str, str]:
    rt = json.loads(sh(["xcrun", "simctl", "list", "runtimes", "-j"], check=True).stdout)["runtimes"]
    ios = [r for r in rt if r.get("isAvailable") and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS")]
    if not ios:
        raise SystemExit("no iOS simulator runtime on this runner")
    ios.sort(key=lambda r: [int(x) for x in r["version"].split(".")])
    # Match the target phone (iOS 16.2) when that runtime is installed; otherwise the
    # oldest runtime >= 16, so the test stays as close to the device as the runner allows.
    want = os.environ.get("SIM_IOS", "16.2")
    exact = [r for r in ios if r["version"] == want or r["version"].startswith(want + ".")]
    old16 = [r for r in ios if int(r["version"].split(".")[0]) >= 16]
    runtime = (exact or old16 or ios)[0]
    types = [t["identifier"] for t in runtime.get("supportedDeviceTypes", []) if t.get("productFamily") == "iPhone"]
    if not types:
        types = [t["identifier"] for t in json.loads(sh(["xcrun", "simctl", "list", "devicetypes", "-j"]).stdout)
                 ["devicetypes"] if "iPhone" in t["name"]]
    pref = [t for t in types if t.endswith("iPhone-14-Pro-Max")] or [t for t in types if "Pro-Max" in t] or types
    return runtime["identifier"], pref[-1]


def app_pids(exe_name: str) -> list[int]:
    r = sh(["pgrep", "-f", f"{APP}/{exe_name}"])
    return [int(x) for x in r.stdout.split()]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", default="build/work")
    ap.add_argument("--out", default="build/simtest")
    ap.add_argument("--seconds", type=int, default=150)
    ap.add_argument("--env", default="", help="extra KEY=VALUE pairs for the app, space separated")
    a = ap.parse_args()
    work, out = Path(a.work).resolve(), Path(a.out).resolve()
    if out.exists():
        shutil.rmtree(out)
    (out / "crash").mkdir(parents=True)
    res: dict = {}

    def finish():
        (out / "simtest.json").write_text(json.dumps(res, indent=1))
        md = ["## Simulator test", "", f"- result: **{res.get('result', '?')}**"]
        for k in ("runtime", "device", "alive_after_s", "exit_note", "crashes"):
            if k in res:
                md.append(f"- {k}: `{res[k]}`")
        for name in ("disasm.txt", "port.log", "stderr.txt"):
            p = out / name
            if p.exists():
                md += ["", f"<details><summary>{name} (tail)</summary>", "", "```",
                       p.read_text(errors="replace")[-6000:], "```", "</details>"]
        (out / "simtest.md").write_text("\n".join(md) + "\n")
        print("\n".join(md))

    src = work / "Payload" / APP
    if not src.exists():
        res["result"] = "no app built"
        return finish()
    t0 = time.time()
    res["prepare"] = make_sim_app(src, work / "sim" / APP)
    res["prepare_s"] = round(time.time() - t0)
    exe = res["prepare"]["executable"]

    runtime, devtype = pick_device()
    res["runtime"], res["device"] = runtime, devtype
    udid = sh(["xcrun", "simctl", "create", "rbxtest", devtype, runtime], check=True).stdout.strip()
    sh(["xcrun", "simctl", "boot", udid], check=True)
    sh(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True)
    r = sh(["xcrun", "simctl", "install", udid, work / "sim" / APP])
    if r.returncode != 0:
        res["result"] = "install failed"
        res["install_error"] = (r.stdout + r.stderr)[-4000:]
        return finish()

    env = dict(os.environ)
    child = {"RBXPORT_LOG": str(out / "port.log"), "QT_DEBUG_PLUGINS": "1", "QT_FORCE_STDERR_LOGGING": "1",
             # Metal API validation, logging instead of asserting: names the misuse behind GPU aborts.
             "MTL_DEBUG_LAYER": "1", "MTL_DEBUG_LAYER_ERROR_MODE": "nslog", "MTL_DEBUG_LAYER_WARNING_MODE": "nslog"}
    for kv in a.env.split():
        k, _, v = kv.partition("=")
        child[k] = v
    for k, v in child.items():
        env["SIMCTL_CHILD_" + k] = v
    res["env"] = child
    start = time.time()
    r = sh(["xcrun", "simctl", "launch", "--terminate-running-process", f"--stdout={out / 'stdout.txt'}",
            f"--stderr={out / 'stderr.txt'}", udid, BUNDLE_ID], env=env)
    res["launch"] = (r.stdout + r.stderr).strip()[-2000:]
    shots = [3, 10, 25, 45, 70, 100, 140]
    alive_until = 0.0
    while True:
        el = time.time() - start
        if app_pids(exe):
            alive_until = el
        elif el > 3:
            break
        if shots and el >= shots[0]:
            sh(["xcrun", "simctl", "io", udid, "screenshot", out / f"shot-{shots.pop(0):03d}.png"])
        if el > a.seconds:
            break
        time.sleep(1)
    alive = bool(app_pids(exe))
    res["alive_after_s"] = round(alive_until)
    if alive:
        sh(["xcrun", "simctl", "io", udid, "screenshot", out / "shot-final.png"])
        # a sample of where the main thread is, to tell a hang from a working UI
        for pid in app_pids(exe)[:1]:
            sh(["sample", pid, "3", "-file", out / "sample.txt"])
        res["result"] = f"running after {a.seconds}s"
        sh(["xcrun", "simctl", "terminate", udid, BUNDLE_ID])
    else:
        res["result"] = f"exited after ~{round(alive_until)}s"
    time.sleep(5)

    crashes = []
    for d in (Path.home() / "Library/Logs/DiagnosticReports",):
        for f in sorted(d.glob("*")) if d.exists() else []:
            if f.stat().st_mtime >= start - 5 and ("Roblox" in f.name or exe in f.name):
                shutil.copy2(f, out / "crash" / f.name)
                crashes.append(f.name)
    res["crashes"] = crashes
    pred = (f'process BEGINSWITH "{exe}" OR eventMessage CONTAINS "{BUNDLE_ID}" '
            f'OR eventMessage CONTAINS "{exe}"')
    r = sh(["xcrun", "simctl", "spawn", udid, "log", "show", "--style", "compact", "--info", "--debug",
            "--start", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(start - 5)), "--predicate", pred])
    (out / "syslog.txt").write_text((r.stdout + r.stderr)[-3_000_000:])
    for f in out.glob("*.txt"):
        if f.stat().st_size > 3_000_000:
            f.write_text(f.read_text(errors="replace")[-3_000_000:])
    sh(["xcrun", "simctl", "shutdown", udid])
    sh(["xcrun", "simctl", "delete", udid])
    try:
        disasm_crash(work / "sim" / APP, out)
    except Exception as e:  # never fail the test over the post-mortem
        res["disasm_error"] = repr(e)
    finish()


def disasm_crash(app: Path, out: Path):
    """Disassemble around each address in the crash output that falls in one of the app's images."""
    import re
    log = (out / "port.log").read_text(errors="replace") if (out / "port.log").exists() else ""
    seen, want = set(), []
    for m in re.finditer(r"(?:(\w+)=0x[0-9a-f]+ )?(\S+)\+0x([0-9a-f]+)", log):
        want.append((m.group(1) or "", m.group(2), int(m.group(3), 16)))
    images = {f.name: f for f in app.rglob("*") if f.is_file() and not f.is_symlink()}
    lines = []
    for tag, img, off in want:
        if (img, off) in seen or img not in images or len(seen) > 40:
            continue
        seen.add((img, off))
        f = images[img]
        lc = sh(["otool", "-l", f]).stdout
        m = re.search(r"segname __TEXT\s+vmaddr 0x([0-9a-f]+)", lc)
        base = int(m.group(1), 16) if m else 0
        va = base + off
        lines.append(f"### {tag} {img}+0x{off:x} (vm 0x{va:x})")
        r = sh(["xcrun", "llvm-objdump", "-d", "--no-show-raw-insn", f"--start-address=0x{va - 0x80:x}",
                f"--stop-address=0x{va + 0x20:x}", f])
        body = [l for l in r.stdout.splitlines() if re.match(r"\s*[0-9a-f]+:", l)]
        lines += [("=> " if l.strip().startswith(f"{va:x}:") else "   ") + l for l in body] or [r.stderr[-500:]]
        lines.append("")
    # Allocator definitions in Studio's image (operator new/delete overrides, custom mallocs).
    core = app / "RobloxStudioCore"
    if core.exists():
        syms = sh(["nm", "-m", core]).stdout
        pat = re.compile(r"__Zn[wa]m|__Zd[la]Pv|\b_(malloc|free|realloc|calloc|posix_memalign|malloc_size)\b"
                         r"|mi_malloc|mi_free|je_malloc|tc_malloc|rpmalloc|snmalloc")
        hits = [l for l in syms.splitlines() if pat.search(l)]
        lines += ["### allocator symbols in RobloxStudioCore", *hits[:200]]
    (out / "disasm.txt").write_text("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
