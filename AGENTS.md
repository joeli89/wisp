# AGENTS.md

Instructions for AI coding agents working in this repository. Keep these rules
in mind for every change. See `README.md` for the human-oriented overview.

## What this is

Wisp is a fully-local macOS screen recorder (SwiftUI + AppKit). It captures
screen/window + webcam + mic + system audio, composites onto a canvas sized for
the chosen source, and writes a compressed HEVC `.mp4`. No network/cloud component.

- Language: Swift 5 (toolchain from Xcode 26)
- UI: SwiftUI hosted in a borderless floating `NSPanel`
- Deployment target: macOS 15.0 (developed on macOS 26)
- App Sandbox is enabled (`ENABLE_APP_SANDBOX: YES`)

## Project structure

- App target lives in `WispApp/`
- Swift sources in `WispApp/Sources/` (all `.swift` files are flat here)
- Bundled background images in `Backgrounds/`
- `WispApp/project.yml` is the source of truth for the Xcode project

## Build & verify

Run all commands from `WispApp/`.

```bash
# Regenerate the Xcode project (required after editing project.yml or adding files)
xcodegen generate

# Build (this is the primary verification step — treat build success as the gate)
xcodebuild -project Wisp.xcodeproj -scheme Wisp -configuration Debug build

# Built app path:
# ~/Library/Developer/Xcode/DerivedData/Wisp-*/Build/Products/Debug/Wisp.app

# Launch the built app:
open ~/Library/Developer/Xcode/DerivedData/Wisp-*/Build/Products/Debug/Wisp.app

# Kill a running instance before relaunching:
pkill -x Wisp
```

There is **no automated test suite**. Verify changes by (1) a clean build and
(2) launching and exercising the affected flow. Runtime logs go to
`~/Library/Logs/Wisp/Wisp.log` (via `AppLog.swift`) — grep it to
confirm capture/compositing/compression behavior.

## Prerequisites (already installed on the dev machine)

- Xcode 26+ and `xcodegen` on `PATH`. FFmpeg is optional in Debug builds.
- Release builds use native HEVC compression and do not include FFmpeg code.

## Sharing Wisp with colleagues

- Do not present `DerivedData/.../Debug/Wisp.app` as a ready-to-share app. It is
  signed with Apple Development for this Mac, and the current Debug binary is
  arm64 only. Zipping it does not make it a trusted distribution build.
- For a ZIP colleagues can install normally, archive the Release scheme in
  Xcode, then use Organizer → Distribute App → Developer ID → Upload to notarize.
  Wait for notarization to finish, then export the archive again so the app
  includes the stapled ticket. This requires a Developer ID Application certificate and
  an Apple Developer Program account. Do not change `project.yml`'s development
  signing settings just to make this work; Xcode's distribution flow re-signs
  the export. This Mac has only an Apple Development identity in its local
  keychain; Xcode can use the team's cloud-managed Developer ID identity.
- Verify the exported app with `codesign --verify --deep --strict --verbose=2
  /path/to/Wisp.app`, `spctl --assess --type execute --verbose=4
  /path/to/Wisp.app`, and `xcrun stapler validate /path/to/Wisp.app`. Package
  the verified app with `ditto -c -k --sequesterRsrc --keepParent
  /path/to/Wisp.app Wisp.zip`. Test the ZIP on a different Mac before sharing.
- Recipients unzip in Finder, move Wisp.app to Applications, open it, grant
  Screen & System Audio Recording access, then quit and reopen Wisp. Camera
  and Microphone access are requested when used. The app needs macOS 15+;
  verify the exported binary's architectures before promising Intel support.
- If sharing source code instead, colleagues need Xcode 26+, XcodeGen, and
  their own Apple Development team. See `README.md` for build steps.

## Rules & conventions

- **Never hand-edit `Wisp.xcodeproj`.** It is generated. Edit `project.yml`
  and run `xcodegen generate`.
- **After adding/removing/renaming a source file, run `xcodegen generate`** so
  it's picked up by the target.
- Do not change code signing to work around build issues. `DEVELOPMENT_TEAM`,
  `CODE_SIGN_STYLE: Manual`, and `CODE_SIGN_IDENTITY: "Apple Development"` are
  deliberate — a stable identity keeps Screen Recording / Camera / Mic TCC
  grants alive across rebuilds. A different developer sets their own team ID.
- Match existing code style: compact Swift, SwiftUI-first, no new dependencies
  without discussion.
- Do not add comments unless they add real value; preserve existing ones.
- Keep everything local — never introduce network calls, telemetry, or cloud
  uploads.

## Gotchas

- iPhone capture: `kCMIOHardwarePropertyAllowScreenCaptureDevices` must be set
  once (never repeatedly — that stops devices appearing); phones take a few
  seconds to show up and only after a first `DiscoverySession` enumeration.
  The device must be unlocked and trusted. Capture is gated by the Camera
  permission, not Screen Recording.

- macOS reads the Screen Recording grant **at launch only**. After granting,
  quit and relaunch. Reset stuck grants with
  `tccutil reset ScreenCapture com.mercury.Mercury` (also `Camera`, `Microphone`).
- The output canvas is sized from the captured source and selected background
  layout (`VideoCompositor.canvasSize`).
- For window capture, capture at the window's **1× logical** size — requesting
  non-native (e.g. Retina-scaled) dimensions can make SCStream leave empty
  padding in the buffer, throwing off centering.
- The toolbar is a borderless `NSPanel` with no main window. It is positioned
  at the top of the preferred screen. Resize the window asynchronously (never
  during a CoreAnimation commit — that crashes on macOS 26).
- Liquid Glass (`Glass.swift`) uses no forced tint; foreground content uses
  adaptive `.primary`/`.secondary` colors so icons stay legible on any backdrop.

## Key files

- `WispApp/Sources/RecordingController.swift` — orchestrates the pipeline
- `WispApp/Sources/ScreenCaptureManager.swift` — SCStream capture
- `WispApp/Sources/PhoneCaptureManager.swift` — USB iPhone capture (CoreMediaIO opt-in + AVCaptureSession)
- `WispApp/Sources/VideoCompositor.swift` — CoreImage compositing / canvas
- `WispApp/Sources/MovieWriter.swift` — AVAssetWriter (HEVC/AAC)
- `WispApp/Sources/FFmpegCompressor.swift` — optional Debug-only libx265 post-compression
- `WispApp/Sources/WispApp.swift` — app entry + floating panel setup
- `WispApp/project.yml` — XcodeGen project definition
