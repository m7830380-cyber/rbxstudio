# rbxstudio-ios

A GitHub Actions pipeline that takes the **real macOS arm64 Roblox Studio** and patches it into a
TrollStore `.tipa` for a jailbroken iPhone (built for iPhone 14 Pro Max, iOS 16.2, TrollStore + Dopamine).

There is no emulation. The Mac build is already arm64 code. Getting it running on iOS is
an *API* problem, not a CPU problem: dyld must accept the binaries, and every macOS-only framework
call needs an iOS stand-in.

> Keep this repository **private**. The workflow refuses to run otherwise. Roblox binaries are
> downloaded at build time and never committed. The `.tipa` artifact expires after 3 days and is meant for
> your own device only.

## Running it

Go to Actions → **build-ipa** → *Run workflow*. Leave the inputs blank for the current LIVE build. When
the run finishes:

* the job summary shows the porting report (missing libraries and symbols, bind check)
* `RobloxStudio-<version>` is the `.tipa`. Install it with TrollStore.
* `report-<version>` holds the JSON reports and the generated stub sources

## What the pipeline does (`tools/port.py`)

| step | what it does |
|---|---|
| prepare | unzips with `ditto`, flattens `Contents/` into an iOS bundle: `MacOS/*` and `Resources/*` go to the root, Qt frameworks are flattened out of `Versions/5`, Qt plugins go to `qtplugins/`. Writes an iOS `Info.plist` (bundle id `com.rbxport.studio`). Drops the crash handler, the installer and the Cocoa Qt plugins. |
| analyze | for every Mach-O, reads the two-level-namespace imports (`nm -m`) and checks each against the iOS SDK `.tbd` exports, following re-exports. A macOS-only library (AppKit, Carbon, OpenGL, …) is checked against its iOS stand-ins (UIKit, OpenGLES, …). `classify.m` then loads the real macOS libraries on the runner to tell functions, data, `NSString` constants and ObjC classes (with their superclass) apart. |
| shims | generates `RbxShimCore.framework`, which holds the stub functions, data, string constants and message-absorbing ObjC classes, plus the boot code. It also builds a `Shim<Lib>.framework` for each library that has to be replaced, which re-exports the core and the real iOS library or its stand-ins. |
| patch | `vtool` retags every binary as iOS 16 and `install_name_tool` repoints load commands at the iOS paths, the shims or the flattened Qt frameworks, adding `@executable_path/Frameworks` to the rpaths. |
| verify | simulates dyld binding of the patched bundle and lists every import that would fail. This is your to-do list. |
| sign / package | `ldid` fake-signs everything (the main binary gets `tools/entitlements.plist`) and zips `Payload/` into the `.tipa`. |

## Stages, and where this is today

1. **Loads and binds.** This is what the pipeline produces now. With every import satisfied, dyld will start the process.
   Stubbed AppKit calls do nothing and return 0 or nil, and each first use is logged.
2. **Runs headless.** Qt uses the bundled `offscreen` platform plugin, which is set by default in the boot code. Expect
   crashes wherever Studio relies on a stubbed call doing real work. Each crash log points to the next
   stub that needs a real implementation (in `shim/`, mapped onto UIKit).
3. **Has a UI.** Build a UIKit QPA plugin for Qt **5.15.9** (the version Studio ships) against Qt's
   `qios` sources, and link it against Studio's own retagged QtGui and QtCore. Run `UIApplicationMain` so that
   SpringBoard's watchdog doesn't kill the app, and drive Qt's event loop from it (as `qioseventdispatcher` does).
4. **Renders.** Studio's renderer uses Metal, which exists on iOS. The remaining work is the CAMetalLayer and NSView glue
   that currently comes from the Cocoa plugin and AppKit.

Expect stage 1 to need a few CI iterations, and stages 2–4 to take real reverse-engineering work. The report and log
tell you where to look next.

## Debug loop on the phone

The app writes everything to `/var/mobile/Documents/RobloxStudioPort.log`: its boot line, stub hits (`stub fn`,
`stub msg -[NSWindow …]`), Qt's output, uncaught exceptions and fatal-signal backtraces.

Launching from SpringBoard gets the app killed by the watchdog, because it never starts a UIKit scene. Run it
from a shell instead (SSH or NewTerm, as `mobile`):

```sh
cd /var/containers/Bundle/Application/*/RobloxStudio.app && ./RobloxStudio
tail -f /var/mobile/Documents/RobloxStudioPort.log
```

To override environment variables at launch, create `/var/mobile/Documents/rbxport.env` with one `KEY=VALUE` per line, for example:

```
QT_QPA_PLATFORM=minimal
QT_DEBUG_PLUGINS=1
```

Paste the log, or `report.md` from the run, back to Claude to get the next round of patches.

## Local use (on a Mac)

```sh
tools/fetch_studio.sh download "$(tools/fetch_studio.sh resolve)" build/studio.zip
python3 tools/port.py all --zip build/studio.zip
```
