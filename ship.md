# Wisp — Mac App Store ship checklist

Status: **not submittable yet.** Three hard blockers, all in the app itself, not
in the store paperwork. Work them in order — Phase 1 is the fork in the road.

Guideline numbers below refer to the App Store Review Guidelines.

---

## The honest read before you start

Wisp's three most distinctive things each collide with the Mac App Store:

| Feature | Problem | Guideline |
|---|---|---|
| iPhone USB capture | Relies on `kCMIOHardwarePropertyAllowScreenCaptureDevices`, which is in the CoreMediaIO headers but effectively undocumented. Sandbox behaviour unverified. | 2.5.1 (public APIs only) |
| FFmpeg "extra compression" | Shells out to a Homebrew binary outside the bundle. Impossible under sandbox, and separately banned. | 2.4.5(ii)(iv) |
| Sparkle-style updates / licence keys | Not allowed — MAS updates only, IAP only. | 2.4.5(vi)(vii), 3.1.1 |
| Bundled background images | Apple's macOS Tahoe and Golden Gate wallpapers ship inside the app. Not yours to redistribute. | 5.2.1, 5.2.5 |

Sandboxing is mandatory (2.4.5(i)) and the project currently ships
`ENABLE_APP_SANDBOX: NO`.

Your own benchmark already showed hardware constant-quality beating x265 at
every point, so **dropping FFmpeg costs almost nothing**. iPhone capture is the
real question, and it is a spike, not a guess — see Phase 1.

Worth weighing: Developer ID + notarisation keeps all three features, ships
this week, takes no 30% cut, and lets you update on your own cadence. Screen
Studio, CleanShot X and Loom all distribute that way. The App Store buys you
discovery and trust, and costs you the iPhone feature (maybe) plus the
flexibility (definitely). Doing Developer ID first and MAS later as a reduced
SKU is a legitimate order of operations.

---

## Phase 1 — Prove sandbox viability (do this before anything else)

- [ ] Branch `mas`. Set `ENABLE_APP_SANDBOX: YES` in `project.yml`, flip
      `com.apple.security.app-sandbox` to `<true/>`.
- [ ] Add entitlements: `com.apple.security.device.camera`,
      `com.apple.security.device.audio-input`,
      `com.apple.security.files.user-selected.read-write`,
      `com.apple.security.assets.movies.read-write`.
- [ ] **Spike: does the iPhone still appear?** Build sandboxed, plug in phone,
      check `PhoneCaptureManager.availablePhones()` returns a device and frames
      arrive. This is the go/no-go for the whole feature on MAS.
      - Works → keep it, accept the 2.5.1 review risk, have a written
        justification ready for App Review notes.
      - Fails → cut iPhone capture from the MAS SKU (hide the source row, don't
        ship a dead menu item) and keep it in the direct-download build.
- [ ] Confirm ScreenCaptureKit still captures display + window + system audio
      sandboxed. Expected to work; verify anyway.
- [ ] Confirm webcam + mic still work sandboxed.
- [ ] Confirm writing to `~/Movies` works with the movies entitlement.

## Phase 2 — Make it sandbox-legal and legally clean

- [ ] **Remove Apple's wallpapers from `Backgrounds/`.** `26-Tahoe-Dark.jpeg`,
      `26-Tahoe-Light.jpeg`, `27-Golden-Gate.png` and `27-Golden-Gate-Dark.png`
      are Apple's macOS wallpapers. Shipping them in a paid product is a
      copyright problem and an easy rejection — and it applies to a direct
      build too, not just MAS. (The Wise tapestries are gone, good.)
- [ ] **Record provenance for `image-1…15.jpg`.** Wherever they came from,
      write the source and licence into `Backgrounds/LICENSE.md`. If they are
      AI-generated, note the tool and date — you may be asked.
- [ ] **Remove FFmpeg entirely from the MAS target.** Delete
      `FFmpegCompressor.swift` from the `mas` build, remove the "Extra
      compression" section from `ContentView`, drop `compressOutput` and
      `ffmpegAvailable` from `RecordingController`. Gate by compile flag if you
      want one codebase.
- [ ] **Security-scoped bookmarks for the output folder.** `chooseOutputFolder`
      currently keeps a raw `URL`; sandboxed, that access dies on relaunch.
      Store `url.bookmarkData(options: .withSecurityScope)` in `UserDefaults`,
      resolve on launch, wrap writes in
      `startAccessingSecurityScopedResource()` / `stopAccessing…`.
- [ ] Re-test `NSWorkspace.activateFileViewerSelecting` (reveal in Finder)
      under sandbox.

## Phase 3 — Product gaps that will get you rejected or 1-starred

- [ ] **Persist settings.** Nothing is saved today — quality, resolution,
      layout, background, source, mic/system-audio toggles all reset every
      launch. `@AppStorage` for the lot.
- [ ] **Fix the empty Settings scene.** `WispApp.swift` declares
      `Settings { EmptyView() }`, so ⌘, opens a blank window. Either point it at
      the real `ContentView` or remove the scene and delete the menu item.
- [ ] **Menu bar.** Add About, Preferences (⌘,), Quit, and a Help item.
      Reviewers check basic Mac conventions.
- [ ] **Recording indicator.** 2.5.14 requires a clear visual indication while
      recording. The pill's red dot probably satisfies this — make sure it is
      unambiguous and visible even when the toolbar is dragged to an edge.
- [ ] **First-run permission flow.** Right now a missing TCC grant produces a
      failure. Add an onboarding pass that explains Screen Recording, Camera and
      Microphone and deep-links to System Settings.
- [ ] **Empty/error states.** "No iPhone connected", denied permissions, disk
      full, save failure — all need human-readable copy, not error codes.
- [ ] Decide what happens on quit mid-recording (finalise the file, don't lose it).

## Phase 4 — Identity and build config

- [ ] **Bundle ID.** `com.mercury.Mercury` is a placeholder on a domain you
      don't own. Pick the real one now — it is permanent after first submission.
      Register it in the Developer portal.
- [ ] `MARKETING_VERSION` → `1.0.0`, `CURRENT_PROJECT_VERSION` → `1`.
- [ ] `LSApplicationCategoryType` in Info.plist — required for App Store.
      Likely `public.app-category.video` or `…productivity`.
- [ ] `ITSAppUsesNonExemptEncryption` = `false` in Info.plist (Wisp has no
      network code) — saves a compliance question on every upload.
- [ ] `NSHumanReadableCopyright` → a real copyright line, not "Local-only
      screen recorder."
- [ ] Tighten usage strings. Current camera/mic strings are fine; make sure they
      describe use, not just the feature.
- [ ] Switch signing for the MAS build: `CODE_SIGN_IDENTITY: "Apple
      Distribution"`, Mac App Store provisioning profile, team `Z9F537W27X`.
      Keep hardened runtime on.
- [ ] Verify the app icon renders at every size (16–1024) with the macOS
      rounded-rect mask. Current `AppIcon.appiconset` has the sizes; check
      1024 has no alpha channel.

## Phase 5 — App Store Connect

- [ ] Create the app record; reserve the name **Wisp**. Check it is free —
      "Wisp" is heavily used and may be taken. Have a fallback
      (e.g. "Wisp Recorder").
- [ ] Subtitle (30 chars), promo text, description, keywords (100 chars).
- [ ] Screenshots: at least one, 2880×1800 or 2560×1600. Show the floating
      toolbar over real content, the background/layout picker, and an output
      frame. No device frames around Mac screenshots.
- [ ] App preview video (optional, high leverage for a recorder — record it
      with Wisp).
- [ ] Support URL and marketing URL (both required).
- [ ] **Privacy policy URL** — required by 5.1.1(i), and must be reachable in
      the app too. Wisp collects nothing; say that plainly.
- [ ] Privacy "nutrition label": Data Not Collected.
- [ ] Age rating questionnaire.
- [ ] Pricing. If paid, decide upfront vs free-with-IAP — no trials except the
      Price-Tier-0 "XX-day Trial" non-consumable pattern (3.1.1).
- [ ] App Review notes: explain the floating toolbar, how to grant Screen
      Recording, and — if you kept it — exactly how to test iPhone capture
      (cable, unlock, Trust). Reviewers will not figure this out unaided.

## Phase 6 — Ship it

- [ ] Archive from the `mas` branch, validate, upload via Xcode Organizer or
      `xcrun altool`/`notarytool`.
- [ ] TestFlight for macOS — get it onto at least one machine that is not yours
      and has never had the app, to catch first-run and TCC bugs.
- [ ] Test on a clean macOS 15 VM (deployment target is 15.0, you develop on 26).
- [ ] Submit. Expect one rejection round; budget a week.

---

## Rejection risks, ranked

1. **iPhone capture via undocumented CMIO property** (2.5.1). Highest risk.
   Mitigation: spike first, be ready to ship without it.
2. **Unsandboxed behaviour left in** — any `Process()` call, any write outside
   the container.
3. **Thin/placeholder feel** — empty Settings window, settings not persisting,
   raw error codes. Cheap to fix, common cause of rejection.
4. **Permissions dead-end** — reviewer denies Screen Recording, app does
   nothing useful, rejected as broken.
5. **Third-party artwork in the bundle** — see Phase 2. Apple's own wallpapers
   are the most obvious version of this.
6. **Name collision** on "Wisp".

## Not required for v1

Auto-zoom, cursor smoothing, editing timeline, adaptive frame rate, 20fps
option. Ship the recorder.
