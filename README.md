# Wisp

A simple, fully-local macOS screen recorder. Capture your screen (or a single
window) with an optional webcam bubble, microphone narration, and system audio,
then get a clean, compressed MP4 out. Nothing touches the cloud — recordings are
written straight to a folder you choose.

Think of it as a lightweight, local-first alternative to Screen Studio for demos
and screen recordings, with Screen Studio-style backgrounds and padding.

---

## Requirements

| Tool | Version | Notes |
|------|---------|-------|
| macOS | **15.0+** | Developed and tested on macOS 26 (Tahoe). Liquid Glass toolbar chrome only appears on macOS 26+. |
| Xcode | **26+** | Ships the Swift toolchain and the macOS SDK used by this project. |
| [XcodeGen](https://github.com/yonaskolb/XcodeGen) | latest | The `.xcodeproj` is **generated** from `project.yml`, not hand-edited. |
| [FFmpeg](https://ffmpeg.org/) | latest | Optional for the Debug build's extra compression control. Release builds use native HEVC. |
| An Apple Developer account | — | Any free or paid team works; you'll set your own signing team (see below). |

Install the CLI dependencies with Homebrew:

```bash
brew install xcodegen
```

The Release build records and optimizes with Apple's native HEVC encoder.
Debug builds can optionally use FFmpeg for an extra compression control; if
installed, it is discovered from `/opt/homebrew/bin/ffmpeg`,
`/usr/local/bin/ffmpeg`, or `$PATH`.

---

## Setup & run

```bash
git clone <this-repo>
cd Wisp/WispApp

# 1. Point signing at YOUR team (see "Code signing" below), then:
xcodegen generate        # produces Wisp.xcodeproj from project.yml
open Wisp.xcodeproj

# 2. In Xcode: select the "Wisp" scheme and Build & Run (⌘R)
```

Or build entirely from the command line:

```bash
cd WispApp
xcodegen generate
xcodebuild -project Wisp.xcodeproj -scheme Wisp -configuration Debug build
# The .app is under ~/Library/Developer/Xcode/DerivedData/Wisp-*/Build/Products/Debug/
```

The app has **no main window** — its controls appear at the top of the display.

### Sharing a ZIP with colleagues

The current Debug build is for development: it uses an Apple Development
signature, and the built binary on this Mac is Apple Silicon only. A ZIP of that
`Wisp.app` is **not** a reliable install package for other Macs. macOS may block
it, and work-managed Macs may not permit an override.

For a shareable app, use Xcode's distribution flow:

1. In Xcode, select the **Wisp** scheme and **Product → Archive** using the
   Release configuration.
2. In **Window → Organizer**, select the archive and choose **Distribute App →
   Developer ID → Upload** to have Apple notarize it. Wait for notarization to
   finish, then export the archive again so the app includes the stapled ticket.
   This requires a **Developer ID Application** certificate. This Mac's local
   keychain has only Apple Development, but Xcode can use the team's
   cloud-managed Developer ID identity for export.
3. Verify the exported app, replacing the path below with its actual location:

   ```bash
   codesign --verify --deep --strict --verbose=2 /path/to/Wisp.app
   spctl --assess --type execute --verbose=4 /path/to/Wisp.app
   xcrun stapler validate /path/to/Wisp.app
   file /path/to/Wisp.app/Contents/MacOS/Wisp
   ```

4. Zip the **exported** app and test the ZIP on another Mac:

   ```bash
   ditto -c -k --sequesterRsrc --keepParent /path/to/Wisp.app Wisp.zip
   ```

Your colleagues can unzip it in Finder, move **Wisp.app** to **Applications**,
and open it. Wisp needs macOS 15 or later. The current Debug build supports
Apple Silicon; check the `file` output above before claiming Intel support for
an exported build. Release builds need no FFmpeg installation.

For a quick internal test with the current development build, a colleague may
be able to open it through **System Settings → Privacy & Security → Open
Anyway** after the first blocked launch, provided they trust the file and
their work Mac allows that option. This is not the distribution path above.

On first use, allow **Screen & System Audio Recording** in System Settings →
Privacy & Security, then quit and reopen Wisp. Camera and Microphone access
are optional and requested when those features are used. If you share the
source ZIP instead, each colleague should follow **Setup & run** above with
their own Apple Development signing team.

### Code signing

`project.yml` pins a specific signing team so that macOS privacy grants persist
across rebuilds:

```yaml
DEVELOPMENT_TEAM: "Z9F537W27X"   # <-- change this to YOUR team ID
CODE_SIGN_STYLE: Manual
CODE_SIGN_IDENTITY: "Apple Development"
```

Before generating the project, replace `DEVELOPMENT_TEAM` with your own team ID
(Xcode → Settings → Accounts, or `security find-identity -v -p codesigning`),
then re-run `xcodegen generate`.

> **Why a stable identity matters:** ad-hoc signing changes the binary's cdhash
> on every rebuild, which silently invalidates the Screen Recording / Camera /
> Mic TCC grants — the toggle shows "on" in System Settings but
> `CGPreflightScreenCaptureAccess()` returns false. A stable Apple Development
> identity keeps the grants sticking across rebuilds.

### First-run permissions

On first launch, grant these in **System Settings → Privacy & Security**:

- **Screen Recording** (required)
- **Camera** (only if you use the webcam bubble)
- **Microphone** (only if you record narration)

macOS reads the Screen Recording grant **at launch only** — after granting,
quit and relaunch the app.

If permissions get stuck, reset them and relaunch:

```bash
tccutil reset ScreenCapture com.mercury.Mercury
tccutil reset Camera        com.mercury.Mercury
tccutil reset Microphone    com.mercury.Mercury
```

---

## How it works

| Concern | Implementation |
|---------|----------------|
| Screen + system audio + mic | ScreenCaptureKit — a single `SCStream` delivers `.screen`, `.audio`, and `.microphone` |
| Window selection | Native `SCContentSharingPicker` (`WindowPicker.swift`); the picker grants access to the chosen window |
| Webcam | AVFoundation `AVCaptureSession` |
| Compositing | CoreImage — each screen frame is placed on a canvas sized for the source and selected background layout, with optional rounded corners, shadow, and webcam overlay (`VideoCompositor.swift`) |
| Encoding | `AVAssetWriter` → HEVC (H.265) / AAC `.mp4` (`MovieWriter.swift`) |
| Post-compression | Native HEVC in Release; optional FFmpeg (`libx265`) control in Debug (`NativeCompressor.swift`, `FFmpegCompressor.swift`) |
| Toolbar UI | SwiftUI in a borderless floating `NSPanel`; Liquid Glass chrome on macOS 26 (`ToolbarView.swift`, `FloatingPanel.swift`, `Glass.swift`) |
| Project definition | XcodeGen (`project.yml`) |

Output dimensions follow the captured source and selected background layout.

### Source layout (`WispApp/Sources/`)

```
WispApp.swift        App entry point + AppDelegate; creates the floating panel
FloatingPanel.swift       Borderless always-on-top NSPanel + auto-sizing hosting view
ToolbarView.swift         The notch toolbar UI (record, source, camera, mic, bg, settings)
ContentView.swift         Settings popover UI
RecordingController.swift Orchestrates capture → compositing → writing → compression
ScreenCaptureManager.swift SCStream setup and frame/audio delivery
CameraCaptureManager.swift Webcam AVCaptureSession
CameraPreviewController.swift Live webcam preview
VideoCompositor.swift     CoreImage compositing onto the output canvas
MovieWriter.swift         AVAssetWriter (HEVC/AAC) wrapper
AudioMixer.swift          Mixes mic + system audio
NativeCompressor.swift    Release post-recording HEVC compression
FFmpegCompressor.swift    Optional Debug post-recording libx265 compression
Background.swift          Bundled and custom background images
Permissions.swift         TCC permission helpers
CountdownController.swift  3-2-1 countdown before capture
StatusController.swift / TooltipController.swift  Floating status + tooltip panels
WindowPicker.swift        SCContentSharingPicker wrapper
Glass.swift               Liquid Glass / material background helper
AppLog.swift              Lightweight file logger (~/Library/Logs/Wisp/Wisp.log)
../../Backgrounds/        Bundled background images
```

### Logs

Runtime logs are written to `~/Library/Logs/Wisp/Wisp.log` — useful for
diagnosing capture, compositing, and compression issues.

---

## Privacy

Everything is local. Recordings are written to a folder you choose on disk. There
is no network or cloud component.

### App identity

Debug builds retain the legacy bundle identifier `com.mercury.Mercury` to
preserve local development permissions. Release builds use `com.joeli.wisp`,
so macOS asks for recording permissions again on first launch.
