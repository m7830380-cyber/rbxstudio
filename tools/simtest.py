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
import http.client
import re
import json
import os
import plistlib
import select
import shutil
import socket
import ssl
import subprocess
import sys
import threading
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
    (dst / "test_scene.rbxlx").write_text(
        '<roblox xmlns:xmime="http://www.w3.org/2005/05/xmlmime" '
        'xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
        'xsi:noNamespaceSchemaLocation="http://www.roblox.com/roblox.xsd" version="4">\n'
        '  <External>null</External>\n  <External>nil</External>\n'
        '  <Item class="Workspace" referent="RBX0">\n'
        '    <Properties><string name="Name">Workspace</string><Ref name="CurrentCamera">RBX1</Ref></Properties>\n'
        '    <Item class="Camera" referent="RBX1">\n'
        '      <Properties><string name="Name">Camera</string>\n'
        '        <CoordinateFrame name="CFrame"><X>0</X><Y>12</Y><Z>24</Z>'
        '<R00>1</R00><R01>0</R01><R02>0</R02>'
        '<R10>0</R10><R11>0.9284767</R11><R12>0.3713907</R12>'
        '<R20>0</R20><R21>-0.3713907</R21><R22>0.9284767</R22></CoordinateFrame>\n'
        '        <float name="FieldOfView">70</float></Properties>\n'
        '    </Item>\n'
        '    <Item class="Part" referent="RBX2">\n'
        '      <Properties><string name="Name">Baseplate</string><bool name="Anchored">true</bool>\n'
        '        <Color3uint8 name="Color3uint8">4284703846</Color3uint8>\n'
        '        <CoordinateFrame name="CFrame"><X>0</X><Y>-10</Y><Z>0</Z>'
        '<R00>1</R00><R01>0</R01><R02>0</R02><R10>0</R10><R11>1</R11><R12>0</R12>'
        '<R20>0</R20><R21>0</R21><R22>1</R22></CoordinateFrame>\n'
        '        <Vector3 name="size"><X>512</X><Y>20</Y><Z>512</Z></Vector3></Properties>\n'
        '    </Item>\n'
        '    <Item class="Part" referent="RBX3">\n'
        '      <Properties><string name="Name">ShowcasePart</string><bool name="Anchored">true</bool>\n'
        '        <Color3uint8 name="Color3uint8">4294926336</Color3uint8>\n'
        '        <CoordinateFrame name="CFrame"><X>0</X><Y>4</Y><Z>0</Z>'
        '<R00>1</R00><R01>0</R01><R02>0</R02><R10>0</R10><R11>1</R11><R12>0</R12>'
        '<R20>0</R20><R21>0</R21><R22>1</R22></CoordinateFrame>\n'
        '        <Vector3 name="size"><X>8</X><Y>8</Y><Z>8</Z></Vector3></Properties>\n'
        '    </Item>\n'
        '  </Item>\n'
        '  <Item class="Lighting" referent="RBX4">\n'
        '    <Properties><string name="Name">Lighting</string><float name="Brightness">2</float><token name="Technology">1</token></Properties>\n'
        '  </Item>\n'
        '</roblox>\n'
    )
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


def _parse_tls_sni(data: bytes) -> str:
    if len(data) < 5 or data[0] != 0x16:
        return ""
    rec_len = int.from_bytes(data[3:5], "big")
    end = min(len(data), 5 + rec_len)
    pos = 5
    if pos + 4 > end or data[pos] != 0x01:
        return ""
    pos += 4 + 2 + 32  # handshake hdr + client_version + random
    if pos >= end:
        return ""
    pos += 1 + data[pos]  # session_id
    if pos + 2 > end:
        return ""
    cs_len = int.from_bytes(data[pos:pos + 2], "big")
    pos += 2 + cs_len
    if pos >= end:
        return ""
    pos += 1 + data[pos]  # compression_methods
    if pos + 2 > end:
        return ""
    ext_len = int.from_bytes(data[pos:pos + 2], "big")
    pos += 2
    ext_end = min(end, pos + ext_len)
    while pos + 4 <= ext_end:
        etype = int.from_bytes(data[pos:pos + 2], "big")
        elen = int.from_bytes(data[pos + 2:pos + 4], "big")
        pos += 4
        if etype == 0x0000 and pos + 5 <= ext_end:
            nlen = int.from_bytes(data[pos + 3:pos + 5], "big")
            if pos + 5 + nlen <= ext_end:
                return data[pos + 5:pos + 5 + nlen].decode("ascii", "ignore")
        pos += elen
    return ""


def start_synth_auth_server(app_dir: Path, out: Path):
    tls_dir = out / "synth_tls"
    tls_dir.mkdir(parents=True, exist_ok=True)
    ca_key, ca_crt = tls_dir / "ca.key", tls_dir / "ca.crt"
    srv_key, srv_csr, srv_crt = tls_dir / "srv.key", tls_dir / "srv.csr", tls_dir / "srv.crt"
    ext_cfg = tls_dir / "ext.cnf"
    ext_cfg.write_text("subjectAltName=DNS:apis.roblox.com,DNS:users.roblox.com,DNS:auth.roblox.com\n")
    sh(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", ca_key,
        "-out", ca_crt, "-days", "2", "-subj", "/CN=RbxSimTestCA"], check=True)
    sh(["openssl", "req", "-newkey", "rsa:2048", "-nodes", "-keyout", srv_key,
        "-out", srv_csr, "-subj", "/CN=apis.roblox.com"], check=True)
    sh(["openssl", "x509", "-req", "-in", srv_csr, "-CA", ca_crt, "-CAkey", ca_key,
        "-CAcreateserial", "-out", srv_crt, "-days", "2", "-extfile", ext_cfg], check=True)
    ca_pem = ca_crt.read_text()
    for pem in app_dir.rglob("cacert.pem"):
        pem.write_text(pem.read_text(errors="replace") + "\n" + ca_pem)
    sh(["codesign", "-f", "-s", "-", "--timestamp=none", app_dir])

    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=str(srv_crt), keyfile=str(srv_key))
    log_lock = threading.Lock()
    log_path = out / "synth_http.log"

    def log_http(msg: str):
        with log_lock:
            with log_path.open("a") as f:
                f.write(msg + "\n")

    srv = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    srv.bind(("::", 0))
    srv.listen(64)
    port = srv.getsockname()[1]
    stop_ev = threading.Event()

    def tunnel(a: socket.socket, b: socket.socket):
        try:
            while not stop_ev.is_set():
                r, _, _ = select.select([a, b], [], [], 1.0)
                if not r:
                    continue
                for s in r:
                    d = s.recv(16384)
                    if not d:
                        return
                    (b if s is a else a).sendall(d)
        except Exception:
            pass
        finally:
            for s in (a, b):
                try:
                    s.close()
                except Exception:
                    pass

    def handle_tls(conn: socket.socket, sni: str):
        try:
            ss = ctx.wrap_socket(conn, server_side=True)
        except Exception as e:
            log_http(f"TLS wrap failed for {sni}: {e!r}")
            conn.close()
            return
        try:
            buf = b""
            while not stop_ev.is_set():
                while b"\r\n\r\n" not in buf:
                    chunk = ss.recv(8192)
                    if not chunk:
                        return
                    buf += chunk
                hdr_end = buf.index(b"\r\n\r\n") + 4
                hdr_bytes = buf[:hdr_end]
                rest = buf[hdr_end:]
                lines = hdr_bytes.decode("latin1", "replace").split("\r\n")
                parts = lines[0].split(" ")
                method = parts[0] if parts else "GET"
                path = parts[1] if len(parts) > 1 else "/"
                clen = 0
                for l in lines[1:]:
                    if l.lower().startswith("content-length:"):
                        clen = int(l.split(":", 1)[1].strip() or "0")
                while len(rest) < clen:
                    chunk = ss.recv(8192)
                    if not chunk:
                        break
                    rest += chunk
                body = rest[:clen]
                buf = rest[clen:]

                mock_body = None
                if sni == "apis.roblox.com" and path.startswith("/oauth/v1/userinfo"):
                    mock_body = json.dumps({
                        "sub": "12345678", "name": "TestUser", "nickname": "TestUser",
                        "preferred_username": "TestUser", "created_at": 1600000000,
                        "profile": "https://www.roblox.com/users/12345678/profile",
                        "picture": "https://tr.rbxcdn.com/03dc2a9abe7b1aacaaf93ea46d5c0646/150/150/AvatarHeadshot/Png",
                        "age_bracket": "Age13OrOver", "preferred_age_bracket": "Age13OrOver",
                        "ageBracket": "Age13OrOver", "preferredAgeBracket": "Age13OrOver",
                        "roles": [], "preferred_roles": [], "preferredRoles": [],
                        "is_internal_user": False, "internal_user": False,
                        "isInternalUser": False, "internalUser": False,
                    }).encode()
                elif sni == "users.roblox.com" and path.startswith("/v1/users/authenticated"):
                    mock_body = json.dumps({"id": 12345678, "name": "TestUser", "displayName": "TestUser"}).encode()
                elif sni == "apis.roblox.com" and path.startswith("/oauth/v1/token"):
                    mock_body = json.dumps({
                        "access_token": "dummy_access_token", "refresh_token": "dummy_refresh_token",
                        "token_type": "Bearer", "expires_in": 86400,
                    }).encode()

                if mock_body is not None:
                    resp = (f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                            f"Content-Length: {len(mock_body)}\r\nConnection: keep-alive\r\n\r\n").encode() + mock_body
                    ss.sendall(resp)
                    log_http(f"MOCK 200 {method} https://{sni}{path}")
                else:
                    # Proxy non-auth paths on apis/users.roblox.com to real upstream, or fallback to 200 {}
                    try:
                        conn_up = http.client.HTTPSConnection(sni, 443, timeout=10)
                        req_hdrs = {}
                        for l in lines[1:]:
                            if ":" in l:
                                k, v = l.split(":", 1)
                                if k.strip().lower() not in ("host", "content-length", "connection"):
                                    req_hdrs[k.strip()] = v.strip()
                        conn_up.request(method, path, body=body if body else None, headers=req_hdrs)
                        uresp = conn_up.getresponse()
                        ubody = uresp.read()
                        conn_up.close()
                        out_hdrs = [f"HTTP/1.1 {uresp.status} {uresp.reason}"]
                        for k, v in uresp.getheaders():
                            if k.lower() not in ("transfer-encoding", "content-length", "connection"):
                                out_hdrs.append(f"{k}: {v}")
                        out_hdrs.append(f"Content-Length: {len(ubody)}")
                        out_hdrs.append("Connection: keep-alive")
                        ss.sendall(("\r\n".join(out_hdrs) + "\r\n\r\n").encode("latin1") + ubody)
                        log_http(f"PROXY {uresp.status} {method} https://{sni}{path} ({len(ubody)}b)")
                        continue
                    except Exception as e:
                        log_http(f"PROXYERR {method} https://{sni}{path}: {e!r}")
                    fb = b"{}"
                    ss.sendall(f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {len(fb)}\r\nConnection: keep-alive\r\n\r\n".encode() + fb)
        except Exception as e:
            log_http(f"HTTP err {sni}: {e!r}")
        finally:
            try:
                ss.close()
            except Exception:
                pass

    def handle_conn(conn: socket.socket):
        sni = ""
        try:
            conn.settimeout(2.0)
            for _ in range(25):
                peek = conn.recv(4096, socket.MSG_PEEK)
                if not peek:
                    conn.close()
                    return
                sni = _parse_tls_sni(peek)
                if sni or len(peek) >= 512:
                    break
                time.sleep(0.01)
            conn.settimeout(None)
        except Exception:
            pass
        if sni in ("apis.roblox.com", "users.roblox.com"):
            handle_tls(conn, sni)
        elif sni:
            try:
                up = socket.create_connection((sni, 443), timeout=10)
                tunnel(conn, up)
            except Exception:
                conn.close()
        else:
            conn.close()

    def serve():
        srv.settimeout(0.5)
        while not stop_ev.is_set():
            try:
                c, _ = srv.accept()
                threading.Thread(target=handle_conn, args=(c,), daemon=True).start()
            except socket.timeout:
                continue
            except Exception:
                break

    threading.Thread(target=serve, daemon=True).start()
    log_http(f"Synth auth TLS/SNI server listening on port {port}")

    def stop():
        stop_ev.set()
        try:
            srv.close()
        except Exception:
            pass

    return port, stop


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
        for name, limit, from_head in (
            ("screens.txt", 6000, True),
            ("port_summary.txt", 16000, True),
            ("sample.txt", 5000, True),
            ("disasm.txt", 32000, False),
            ("xrefs.txt", 64000, True),
            ("roblox_clean.log", 16000, True),
            ("synth_http.log", 8000, True),
            ("port.log", 4000, False),
            ("stdout.txt", 3000, False),
            ("stderr.txt", 3000, False),
        ):
            p = out / name
            if p.exists() and p.stat().st_size > 0:
                txt = p.read_text(errors="replace")
                chunk = txt[:limit] if from_head else txt[-limit:]
                label = "head" if from_head else "tail"
                md += ["", f"<details><summary>{name} ({label})</summary>", "", "```",
                       chunk, "```", "</details>"]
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

    synth_port, stop_synth = start_synth_auth_server(work / "sim" / APP, out)
    res["synth_port"] = synth_port

    runtime, devtype = pick_device()
    res["runtime"], res["device"] = runtime, devtype
    udid = sh(["xcrun", "simctl", "create", "rbxtest", devtype, runtime], check=True).stdout.strip()
    sh(["xcrun", "simctl", "boot", udid], check=True)
    sh(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True)
    r = sh(["xcrun", "simctl", "install", udid, work / "sim" / APP])
    if r.returncode != 0:
        stop_synth()
        res["result"] = "install failed"
        res["install_error"] = (r.stdout + r.stderr)[-4000:]
        return finish()

    env = dict(os.environ)
    child = {"RBXPORT_LOG": str(out / "port.log"), "RBXPORT_SYNTH_AUTH": "1",
             "RBXPORT_SYNTH_PORT": str(synth_port),
             "RBXPORT_LAUNCHER_AUTOLAUNCH_S": "6",
             "RBXPORT_AUTOTEST_PLAY_S": "80",
             "QT_DEBUG_PLUGINS": "1", "QT_FORCE_STDERR_LOGGING": "1",
             # Metal API validation errors (warnings disabled so redundant-set spam does not drown the log).
             "MTL_DEBUG_LAYER": "1", "MTL_DEBUG_LAYER_ERROR_MODE": "nslog", "MTL_DEBUG_LAYER_WARNING_MODE": "ignore"}
    for kv in a.env.split():
        k, _, v = kv.partition("=")
        child[k] = v
    for k, v in child.items():
        env["SIMCTL_CHILD_" + k] = v
    res["env"] = child
    installed_app = sh(["xcrun", "simctl", "get_app_container", udid, BUNDLE_ID, "app"]).stdout.strip()
    data_dir = Path(sh(["xcrun", "simctl", "get_app_container", udid, BUNDLE_ID, "data"]).stdout.strip())
    cs_dir = data_dir / "Library" / "Roblox" / "ClientSettings"
    cs_dir.mkdir(parents=True, exist_ok=True)
    (cs_dir / "ClientAppSettings.json").write_text(json.dumps({
        "FLogLoginController": "7",
        "FLogUserContextController": "7",
        "FLogLoginPageExperiment": "7",
        "FLogLoginPageStateMachine": "7",
        "FLogPageWidgetsManager": "7",
        "FLogPlaceSessionConfiguration": "7",
        "FLogPlaceSessionTaskRegister": "7",
        "FLogPlaceOpener": "7",
        "FLogPlaceManager": "7",
        "FLogStudioMain": "7",
        "FLogClientSettings": "7",
        "FIntStudioLoginPageRolloutPercent": "0",
        "FFlagLoginDialogExecDisallowed": "True",
    }, indent=2))
    launch_args = ["-localPlaceFile", f"{installed_app}/test_scene.rbxlx"]
    start = time.time()
    r = sh(["xcrun", "simctl", "launch", "--terminate-running-process", f"--stdout={out / 'stdout.txt'}",
            f"--stderr={out / 'stderr.txt'}", udid, BUNDLE_ID, *launch_args], env=env)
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
    try:
        data_dir = Path(sh(["xcrun", "simctl", "get_app_container", udid, BUNDLE_ID, "data"]).stdout.strip())
        rbx_logs = sorted((data_dir / "Library" / "Logs" / "Roblox").glob("*.log"),
                          key=lambda p: p.stat().st_mtime) if (data_dir / "Library" / "Logs" / "Roblox").exists() else []
        if rbx_logs:
            raw = rbx_logs[-1].read_text(errors="replace")
            (out / "roblox.log").write_text(raw[:24000])
            skip = ("Redundant Flag ID:", "mi_option_", "PlaceManager in histogram map",
                    "No Logging CategoryFilter", "No Telemetry CategoryFilter")
            clean = [l for l in raw.splitlines() if not any(s in l for s in skip)]
            flow_re = re.compile(r"Login|PageWidgets|KeyValueStorage|PlaceSession|StudioMain|EditFile|DataModel|StartPage|Cookie|UserId|Auth|Account|OpenPlace", re.I)
            flow = [l for l in raw.splitlines() if flow_re.search(l) and "Redundant Flag ID:" not in l]
            plog = (out / "port.log").read_text(errors="replace") if (out / "port.log").exists() else ""
            shim_auth = [l for l in plog.splitlines() if "cookie" in l.lower() or "auth" in l.lower()]
            (out / "roblox_clean.log").write_text(
                "=== SHIM AUTH ===\n" + "\n".join(shim_auth[:50]) + "\n=== FLOW ===\n" + "\n".join(flow[:200]) + "\n=== CLEAN ===\n" + "\n".join(clean[:300]) + "\n"
            )
    except Exception as e:
        (out / "roblox_clean.log").write_text(f"roblox_clean error: {e!r}\n")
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
    stop_synth()
    sh(["xcrun", "simctl", "shutdown", udid])
    sh(["xcrun", "simctl", "delete", udid])
    try:
        disasm_crash(work / "sim" / APP, out)
    except Exception as e:  # never fail the test over the post-mortem
        res["disasm_error"] = repr(e)
    try:
        summarize_port_log(out)
    except Exception as e:
        res["port_summary_error"] = repr(e)
    try:
        inspect_screenshots(out)
    except Exception as e:
        res["screens_error"] = repr(e)
    finish()


def summarize_port_log(out: Path):
    p = out / "port.log"
    if not p.exists():
        return
    lines = p.read_text(errors="replace").splitlines()
    keep = []
    seen = set()
    import re
    pat = re.compile(r"^(====|launcher:|launcher_ui:|ime_guard:|mobile_ctrl:|autotest:|alloc |malloc zone|"
                     r"stub |throw |NSAlert|metallib|newLibraryWith|CGWarp|CGAssociate|"
                     r"render pipeline|render encoder|cb commit|cb completed|supportsFamily|supportsFeatureSet|setLayer:|"
                     r"device |texture |heap |blit encoder|command buffer|=== fatal|uncaught |ignored |open )")
    for l in lines:
        if pat.search(l):
            key = l[:140]
            if key not in seen:
                seen.add(key)
                keep.append(l)
    out_lines = [f"total lines: {len(lines)}, unique key lines: {len(keep)}", "--- KEY LINES ---"]
    out_lines += keep[:200]
    out_lines += ["--- HEAD (first 15 lines) ---"]
    out_lines += lines[:15]
    (out / "port_summary.txt").write_text("\n".join(out_lines) + "\n")


def inspect_screenshots(out: Path):
    shots = sorted(out.glob("shot-*.png"))
    if not shots:
        return
    swift_src = r'''
import Foundation
import AppKit
import Vision

for path in CommandLine.arguments.dropFirst() {
    guard let img = NSImage(contentsOfFile: path),
          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        print("\(URL(fileURLWithPath: path).lastPathComponent): failed to load")
        continue
    }
    let w = cg.width, h = cg.height
    var avg = "?", std = "?"
    let rep = NSBitmapImageRep(cgImage: cg)
    if let data = rep.bitmapData {
        let bpp = max(1, rep.bitsPerPixel / 8), bpr = rep.bytesPerRow
        var sr = 0.0, sg = 0.0, sb = 0.0, sr2 = 0.0, n = 0.0
        for y in stride(from: 0, to: h, by: 8) {
            for x in stride(from: 0, to: w, by: 8) {
                let p = data + y * bpr + x * bpp
                let r = Double(p[0]), g = Double(p[1]), b = Double(p[2])
                sr += r; sg += g; sb += b
                let lum = 0.299*r + 0.587*g + 0.114*b
                sr2 += lum * lum; n += 1
            }
        }
        if n > 0 {
            let mr = sr/n, mg = sg/n, mb = sb/n
            let ml = 0.299*mr + 0.587*mg + 0.114*mb
            avg = String(format: "%.0f,%.0f,%.0f", mr, mg, mb)
            std = String(format: "%.1f", sqrt(max(0.0, sr2/n - ml*ml)))
        }
    }
    var texts: [String] = []
    let req = VNRecognizeTextRequest { r, _ in
        if let obs = r.results as? [VNRecognizedTextObservation] {
            for o in obs { if let top = o.topCandidates(1).first { texts.append(top.string) } }
        }
    }
    req.recognitionLevel = .accurate
    try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
    print("\(URL(fileURLWithPath: path).lastPathComponent) \(w)x\(h) rgb=(\(avg)) lum_std=\(std) text=\(texts)")
}
'''
    script = out / "_ocr.swift"
    script.write_text(swift_src)
    r = sh(["xcrun", "swift", script, *[str(s) for s in shots]])
    script.unlink(missing_ok=True)
    (out / "screens.txt").write_text((r.stdout + r.stderr).strip() + "\n")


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
        spat = re.compile(r"LoginPage|StartPage|CommandLine|localPlaceFile|openPlace|ClientAppSettings", re.I)
        shits = [l for l in syms.splitlines() if spat.search(l)]
        if shits:
            import subprocess
            cf = subprocess.run(["xcrun", "c++filt"], input="\n".join(shits[:150]), text=True, capture_output=True)
            lines += ["### Studio symbols (Login/StartPage/CLI)", *(cf.stdout.splitlines() if cf.returncode == 0 else shits[:150])]
        strs = sh(["strings", "-n", "3", core]).stdout.splitlines()
        lpat = re.compile(r"(Login|Auth|StartPage|PlaceSession|AllowGuest|Offline|SkipLogin|BypassLogin)"
                          r".*(Flag|Enable|Disable|Skip|Bypass|Force|Require|Allow|Rollout|Percent|Gate|Cookie)", re.I)
        lhits = [l for l in strs if lpat.search(l) and len(l) < 120]
        lines += ["### Auth/Login/StartPage gate strings", *sorted(set(lhits))[:150]]
        cpat = re.compile(r"ClientAppSettings|ClientSettings|LoginPageWidget|LoginController|showStartPage|showLogin", re.I)
        chits = [l for l in strs if cpat.search(l) and len(l) < 160]
        lines += ["### ClientSettings/Login strings", *sorted(set(chits))[:150]]
        opt_pat = re.compile(r"^-[a-z][a-zA-Z]{4,35}$")
        ohits = [l for l in strs if opt_pat.match(l) and not re.match(r"^-[a-z][a-zA-Z]{3}$", l)]
        lines += ["### Real CLI flags", *sorted(set(ohits))[:200]]
        try:
            import struct
            data = core.read_bytes()
            lc = sh(["otool", "-l", core]).stdout
            m_txt = re.search(r"sectname __text\s+segname __TEXT\s+addr 0x([0-9a-f]+)\s+size 0x([0-9a-f]+)\s+offset (\d+)", lc)
            m_str = re.search(r"sectname __cstring\s+segname __TEXT\s+addr 0x([0-9a-f]+)\s+size 0x([0-9a-f]+)\s+offset (\d+)", lc)
            if m_txt and m_str:
                t_va, t_sz, t_off = int(m_txt.group(1), 16), int(m_txt.group(2), 16), int(m_txt.group(3))
                s_va, s_sz, s_off = int(m_str.group(1), 16), int(m_str.group(2), 16), int(m_str.group(3))
                targets = {}
                xref_lines = []
                # Search all Mach-O files in app for graphics/requirements strings (case-insensitive & UTF-16LE)
                gfx_pats = [
                    b"norenderbackend",
                    b"failed to init graphics mode",
                    b"renderbackend",
                    b"supportsfamily",
                    b"supportsfeatureset",
                    b"cookiekeyvaluestorage: reading from key",
                    b"failed to fetch user info",
                    b"invalid user info model",
                    b"authenticated : ",
                    b"cacert.pem",
                ]
                targets[0x10ba1a28e] = "Studio.App.RenderScheduler.NoRenderBackend"
                bundle_hits = []
                for fpath in sorted(app.rglob("*")):
                    if not fpath.is_file():
                        continue
                    try:
                        b = fpath.read_bytes()
                    except Exception:
                        continue
                    low = b.lower()
                    for pat in gfx_pats:
                        idx = low.find(pat)
                        if idx != -1:
                            cs = max(0, b.rfind(b"\x00", max(0, idx - 200), idx) + 1)
                            ce = b.find(b"\x00", idx, min(len(b), idx + 200))
                            if ce == -1:
                                ce = min(len(b), idx + 120)
                            snip = b[cs:ce].decode("utf-8", "replace").replace("\n", "\\n")
                            bundle_hits.append(f"  {fpath.relative_to(app)} @0x{idx:x}: {snip[:140]}")
                        pat16 = pat.decode().encode("utf-16-le")
                        idx16 = b.lower().find(pat16) if False else b.find(pat16)
                        if idx16 != -1:
                            bundle_hits.append(f"  {fpath.relative_to(app)} (utf16) @0x{idx16:x}: {pat.decode()}")
                xref_lines.append(f"### Bundle graphics/requirements hits ({len(bundle_hits)})")
                xref_lines.extend(bundle_hits[:80])

                # Also search RobloxStudioCore across __cstring, __const, __objc_methname
                all_sects = []
                for sm in re.finditer(r"sectname (__cstring|__const|__objc_methname|__ustring)\s+segname __TEXT\s+addr 0x([0-9a-f]+)\s+size 0x([0-9a-f]+)\s+offset (\d+)", lc):
                    all_sects.append((sm.group(1), int(sm.group(2), 16), int(sm.group(3), 16), int(sm.group(4))))
                core_low = data.lower()
                for sname, sva, ssz, soff in all_sects:
                    for pat in gfx_pats:
                        pos = soff
                        while True:
                            idx = core_low.find(pat, pos, soff + ssz)
                            if idx == -1:
                                break
                            cstart = data.rfind(b"\x00", soff, idx)
                            cstart = (cstart + 1) if cstart != -1 else soff
                            cend = data.find(b"\x00", idx, soff + ssz)
                            if cend == -1:
                                cend = min(soff + ssz, idx + 120)
                            va = sva + (cstart - soff)
                            targets[va] = f"[{sname}] " + data[cstart:cend].decode("utf-8", "replace")[:100]
                            pos = cend + 1
                xref_lines.append(f"### Core graphics targets ({len(targets)})")
                for va, s in sorted(targets.items())[:80]:
                    xref_lines.append(f"  str 0x{va:x}: {s}")

                # Also find __objc_selrefs / __objc_stubs pointing to supportsFamily: / supportsFeatureSet:
                sel_vas = {va for va, s in targets.items() if "supportsFamily" in s or "supportsFeatureSet" in s}
                selref_vas = {}
                m_sr = re.search(r"sectname __objc_selrefs\s+segname __DATA_CONST\s+addr 0x([0-9a-f]+)\s+size 0x([0-9a-f]+)\s+offset (\d+)", lc)
                if m_sr and sel_vas:
                    sr_va, sr_sz, sr_off = int(m_sr.group(1), 16), int(m_sr.group(2), 16), int(m_sr.group(3))
                    for off in range(0, sr_sz, 8):
                        ptr = struct.unpack_from("<Q", data, sr_off + off)[0] & 0xffffffffffff
                        if ptr in sel_vas:
                            selref_vas[sr_va + off] = targets[ptr]
                            xref_lines.append(f"  selref 0x{sr_va + off:x} -> {targets[ptr]}")
                # Find objc_msgSend stubs in __objc_stubs or __stubs via nm/otool
                nm_out = sh(["nm", "-m", core]).stdout
                stub_targets = {}
                for line in nm_out.splitlines():
                    if "supportsFamily" in line or "supportsFeatureSet" in line or "curl" in line.lower() or "sectrust" in line.lower():
                        xref_lines.append(f"  nm: {line.strip()}")
                auth_flags = sorted(set(m.decode("ascii", "ignore") for m in re.findall(rb"(?:F(?:Flag|Int|String)|DF(?:Flag|Int|String))[A-Za-z0-9_]*(?:Login|Auth|Skip|Bypass|Offline|LocalPlace)[A-Za-z0-9_]*", data)))
                xref_lines.append(f"### Auth/Login flags ({len(auth_flags)})")
                for fl in auth_flags[:120]:
                    xref_lines.append(f"  flag: {fl}")
                pem_files = [str(p.relative_to(app)) for p in sorted(app.rglob("*")) if p.is_file() and p.suffix.lower() in (".pem", ".crt", ".cer")]
                xref_lines.append(f"### Cert files: {pem_files[:30]}")
                if targets or selref_vas:
                    all_target_vas = {**targets, **selref_vas}
                    pages = {va & ~0xfff for va in all_target_vas}
                    text_bytes = data[t_off:t_off + t_sz]
                    insns = struct.unpack(f"<{len(text_bytes)//4}I", text_bytes)
                    hits = []
                    for i, w in enumerate(insns):
                        if (w & 0x9f000000) == 0x90000000:  # ADRP
                            rd = w & 0x1f
                            immlo = (w >> 29) & 0x3
                            immhi = (w >> 5) & 0x7ffff
                            imm = (immhi << 2) | immlo
                            if imm & 0x100000:
                                imm -= 0x200000
                            pc = t_va + i * 4
                            page = (pc & ~0xfff) + (imm << 12)
                            if page in pages:
                                for j in range(1, min(16, len(insns) - i)):
                                    w2 = insns[i + j]
                                    if (w2 & 0xffc00000) == 0x91000000 and ((w2 >> 5) & 0x1f) == rd:
                                        off12 = (w2 >> 10) & 0xfff
                                        target_va = page + off12
                                        if target_va in all_target_vas:
                                            hits.append((pc, all_target_vas[target_va]))
                                            break
                                    elif (w2 & 0xffc00000) == 0xf9400000 and ((w2 >> 5) & 0x1f) == rd:
                                        off12 = ((w2 >> 10) & 0xfff) * 8
                                        target_va = page + off12
                                        if target_va in all_target_vas:
                                            hits.append((pc, all_target_vas[target_va]))
                                            break
                    xref_lines.append(f"hits={len(hits)}")
                    # Dump targeted disassembly first so it is never truncated in simtest.md
                    def disasm_range(title: str, start: int, stop: int):
                        xref_lines.append(f"--- {title} 0x{start:x}..0x{stop:x}")
                        r = sh(["xcrun", "llvm-objdump", "-d", "--no-show-raw-insn",
                                f"--start-address=0x{start:x}", f"--stop-address=0x{stop:x}", core])
                        pending = {}
                        for l in r.stdout.splitlines():
                            m = re.match(r"\s*([0-9a-f]+):\s+(.*)", l)
                            if not m:
                                continue
                            pc_val = int(m.group(1), 16)
                            idx_i = (pc_val - t_va) // 4
                            note = ""
                            if 0 <= idx_i < len(insns):
                                w = insns[idx_i]
                                if (w & 0x9f000000) == 0x90000000:
                                    rd = w & 0x1f
                                    immhi = (w >> 5) & 0x7ffff
                                    immlo = (w >> 29) & 0x3
                                    imm = (immhi << 2) | immlo
                                    if imm & 0x100000:
                                        imm -= 0x200000
                                    pending[rd] = (pc_val & ~0xfff) + (imm << 12)
                                elif (w & 0x7f800000) == 0x11000000:
                                    rd = w & 0x1f
                                    rn = (w >> 5) & 0x1f
                                    imm12 = (w >> 10) & 0xfff
                                    if (w >> 22) & 1:
                                        imm12 <<= 12
                                    if rn in pending:
                                        tgt = pending[rn] + imm12
                                        if s_va <= tgt < s_va + s_sz:
                                            off = s_off + (tgt - s_va)
                                            end = data.find(b"\x00", off, off + 120)
                                            if end != -1:
                                                s = data[off:end].decode("utf-8", "replace")
                                                note = f"  ; {s!r}"
                                        pending[rd] = tgt
                                else:
                                    pending.pop(w & 0x1f, None)
                            xref_lines.append(l + note)

                    # Dump targeted disassembly for graphics requirement checks
                    disasm_range("CreateGraphicsEngine_modes 0x108305bd4", 0x108305bd4, 0x108305e50)
                    disasm_range("createDeviceMetal_fn 0x103af1b90", 0x103af1b90, 0x103af1e00)
                    # Inspect first metallib header in shader pack
                    import glob as _glob
                    for sp in sorted(_glob.glob(os.path.join(str(app), "**/*metal*"), recursive=True))[:10]:
                        if os.path.isfile(sp):
                            with open(sp, "rb") as _sf:
                                _sd = _sf.read(65536)
                            _idx = _sd.find(b"MTLB")
                            xref_lines.append(f"shader_file: {os.path.relpath(sp, str(app))} size={os.path.getsize(sp)} MTLB@{_idx} hdr={_sd[_idx:_idx+16].hex() if _idx>=0 else 'none'}")
                    for i, w in enumerate(insns):
                        if (w & 0xfc000000) == 0x94000000:
                            imm26 = w & 0x03ffffff
                            if imm26 & 0x02000000:
                                imm26 -= 0x04000000
                            if (t_va + i * 4) + (imm26 << 2) == 0x108305ad8:
                                cpc = t_va + i * 4
                                disasm_range(f"CreateGraphicsEngine_caller 0x{cpc:x}", max(t_va, cpc - 0x120), min(t_va + t_sz, cpc + 0x120))
                    seen_gfx = set()
                    for pc, label in hits:
                        if pc in seen_gfx:
                            continue
                        seen_gfx.add(pc)
                        disasm_range(f"gfx xref: {label} @ 0x{pc:x}", max(t_va, pc - 0x280), min(t_va + t_sz, pc + 0x280))
                    seen_fns = set()
                    for pc, label in hits:
                        if any(k in label for k in ("Authenticated : ", "Is Studio Configured", "login (automatic)", "RobloxStudioAuth/userid", "enterUserScope", "openPlaceWithFilename")):
                            f_idx = (pc - t_va) // 4
                            while f_idx > 0 and insns[f_idx - 1] != 0xd65f03c0:
                                f_idx -= 1
                            fn_va = t_va + f_idx * 4
                            if fn_va in seen_fns:
                                continue
                            seen_fns.add(fn_va)
                            xref_lines.append(f"--- {label} fn=0x{fn_va:x} callers:")
                            callers = []
                            for i, w in enumerate(insns):
                                if (w & 0xfc000000) == 0x94000000:
                                    imm26 = w & 0x03ffffff
                                    if imm26 & 0x02000000:
                                        imm26 -= 0x04000000
                                    if (t_va + i * 4) + (imm26 << 2) == fn_va:
                                        callers.append(t_va + i * 4)
                            xref_lines.append(f"caller_count={len(callers)}")
                            for cpc in callers[:5]:
                                xref_lines.append(f"--- caller 0x{cpc:x} -> {label}")
                                r = sh(["xcrun", "llvm-objdump", "-d", "--no-show-raw-insn",
                                        f"--start-address=0x{cpc - 0x60:x}", f"--stop-address=0x{cpc + 0x40:x}", core])
                                xref_lines += [l for l in r.stdout.splitlines() if re.match(r"\s*[0-9a-f]+:", l)]
                    for pc, label in hits[:16]:
                        disasm_range(f"xref 0x{pc:x} -> {label}", max(t_va, pc - 0x80), min(t_va + t_sz, pc + 0x80))
                (out / "xrefs.txt").write_text("\n".join(xref_lines) + "\n")
        except Exception as e:
            lines.append(f"xref error: {e}")
    rbxls = [str(p.relative_to(app)) for p in sorted(app.rglob("*.rbxl*")) if p.is_file()]
    if rbxls:
        lines += ["### bundled rbxl files", *rbxls[:40]]
    (out / "disasm.txt").write_text("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
