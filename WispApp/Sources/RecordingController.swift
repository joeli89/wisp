import SwiftUI
@preconcurrency import ScreenCaptureKit
import AVFoundation
import AppKit
import UniformTypeIdentifiers

enum CaptureSource: String, CaseIterable, Identifiable {
    case display = "Display"
    case window = "Window"
    case phone = "iPhone"
    var id: String { rawValue }
}

/// How the recording sits in the frame when a background is on.
/// Full width: a fixed 16:9 presentation frame with the content centred.
/// Hug: the frame wraps the content with a small margin.
/// (With no background both are the same: the content is the whole video.)
enum FrameLayout: String, CaseIterable, Identifiable {
    case fullWidth = "Full width"
    case hug = "Hug"
    var id: String { rawValue }
}

/// Recording quality presets — the only encoder knob users see.
/// Balanced is tuned against the local screen-recording reference at 30 fps.
enum RecordingQuality: String, CaseIterable, Identifiable {
    case small = "Small"
    case balanced = "Balanced"
    case high = "High"
    var id: String { rawValue }

    /// Hardware constant-quality value (0…1).
    var quality: Double {
        switch self {
        case .small:    return 0.55
        case .balanced: return 0.65
        case .high:     return 0.70
        }
    }
    var fps: Int { self == .high ? 60 : 30 }
    /// Encoder bitrate target; actual size varies with the scene.
    var maxBitrate: Int {
        switch self {
        case .small:    return 4_000_000
        case .balanced: return 12_000_000
        case .high:     return 24_000_000
        }
    }
    var summary: String {
        switch self {
        case .small:    return "Smallest files. Fine for Slack and email."
        case .balanced: return "Sharp text, small files. Recommended."
        case .high:     return "More detail and smoother motion at 60 fps. Larger files."
        }
    }
}

/// Display capture density; output follows the captured pixels without a background.
enum CaptureScale: String, CaseIterable, Identifiable {
    case hd  = "Standard"
    case uhd = "Retina"

    var id: String { rawValue }
    var factor: CGFloat {
        switch self {
        case .hd:  return 1.0
        case .uhd: return 2.0
        }
    }
    var summary: String {
        switch self {
        case .hd:  return "Fewer captured pixels for smaller files."
        case .uhd: return "Preserves fine text. File size depends on content and motion."
        }
    }
}

@MainActor
final class RecordingController: ObservableObject {
    // Device / config state
    @Published var displays: [SCDisplay] = []
    @Published var cameras: [AVCaptureDevice] = []
    @Published var microphones: [AVCaptureDevice] = []
    /// USB-connected iPhones/iPads (exposed via CoreMediaIO, see PhoneCaptureManager).
    @Published var phones: [AVCaptureDevice] = []
    @Published var selectedPhoneID: String? { didSet { if selectedPhoneID != oldValue { Task { await syncPhonePreview() } } } }

    @Published var captureSource: CaptureSource = .display { didSet { if captureSource != oldValue { Task { await syncPhonePreview() } } } }
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published var selectedCameraID: String? { didSet { if selectedCameraID != oldValue { Task { await syncCameraPreview() } } } }
    @Published var selectedMicID: String?

    // Window selection (via the native system picker).
    private var pickedWindowFilter: SCContentFilter?
    @Published var pickedWindowName: String?
    @Published var pickedWindowID: CGWindowID?

    /// Camera is off by default — turning it on shows a live self-view so the
    /// user can see they're being filmed (Loom-style).
    @Published var enableCamera = false { didSet { if enableCamera != oldValue { Task { await syncCameraPreview() } } } }
    @Published var enableSystemAudio = true
    @Published var enableMicrophone = true
    /// Fraction of the frame width used for the camera bubble (0.10 = S, 0.13 = M, 0.20 = L).
    @Published var cameraWidthFraction: CGFloat = 0.13

    @Published var autoZoom = UserDefaults.standard.bool(forKey: "autoZoom") {
        didSet { UserDefaults.standard.set(autoZoom, forKey: "autoZoom") }
    }
    private var zoomMonitor: Any?

    @Published var recordingQuality: RecordingQuality = .balanced
    var fps: Int { recordingQuality.fps }
    @Published var captureScale: CaptureScale = .uhd

    #if DEBUG
    @Published var compressOutput = false
    let ffmpegAvailable = FFmpegCompressor.isAvailable
    @Published var compressionQuality: FFmpegCompressor.Quality = .medium
    #endif
    @Published var isCompressing = false
    @Published var compressionProgress: Double = 0

    // Background compositing (Screen Studio-style)
    @Published var layout: FrameLayout = .fullWidth
    @Published var savedBackgrounds: [BackgroundOption] = BackgroundOption.savedImages()
    @Published var background: BackgroundOption = .none {
        didSet { UserDefaults.standard.set(background.id, forKey: "selectedBackgroundID") }
    }
    @Published var outputFolder: URL = FileManager.default
        .urls(for: .moviesDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser
    private var scopedOutputFolder: URL?
    private static let outputFolderBookmarkKey = "outputFolderBookmark"

    // Runtime state
    @Published var isRecording = false
    @Published var microphoneLevel: Float = 0
    @Published var elapsed: TimeInterval = 0
    @Published var status = "Ready."
    @Published var lastOutputURL: URL?

    private var screen: ScreenCaptureManager?
    /// Persistent camera session — runs whenever the camera is enabled (for the
    /// live preview) and also feeds the compositor while recording.
    private let cameraManager = CameraCaptureManager()
    /// USB iPhone screen capture (only runs while recording in iPhone mode).
    private let phoneManager = PhoneCaptureManager()
    /// Floating self-view preview (set by AppDelegate).
    weak var cameraPreview: CameraPreviewController?
    /// Floating live view of the iPhone screen (set by AppDelegate).
    weak var phonePreview: PhonePreviewController?
    private var compositor: VideoCompositor?
    private var mixer: AudioMixer?
    private var writer: MovieWriter?
    private var timer: Timer?
    private var startDate: Date?
    #if DEBUG
    private var activeCompressor: FFmpegCompressor?
    #endif
    /// Where the finished file should end up (compression may route through temp).
    private var pendingFinalURL: URL?
    private let countdown = CountdownController()

    /// True while the 3-2-1 countdown is showing (before capture begins).
    @Published var isCountingDown = false

    init() {
        if let bookmark = UserDefaults.standard.data(forKey: Self.outputFolderBookmarkKey) {
            var stale = false
            if let folder = try? URL(resolvingBookmarkData: bookmark,
                                     options: .withSecurityScope,
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &stale),
               folder.startAccessingSecurityScopedResource() {
                outputFolder = folder
                scopedOutputFolder = folder
                if stale, let refreshed = try? folder.bookmarkData(options: .withSecurityScope,
                                                                    includingResourceValuesForKeys: nil,
                                                                    relativeTo: nil) {
                    UserDefaults.standard.set(refreshed, forKey: Self.outputFolderBookmarkKey)
                }
            }
        }
        let selectedID = UserDefaults.standard.string(forKey: "selectedBackgroundID")
        background = (BackgroundOption.presets + savedBackgrounds)
            .first { $0.id == selectedID } ?? .none
        phoneManager.onDevicesChanged = { [weak self] in
            Task { @MainActor in self?.refreshPhones() }
        }
        phoneManager.onDisconnected = { [weak self] in
            Task { @MainActor in
                self?.handleUnexpectedStop(NSError(domain: "Wisp", code: -22,
                    userInfo: [NSLocalizedDescriptionKey: "iPhone was disconnected."]))
            }
        }
    }

    var selectedPhone: AVCaptureDevice? {
        phones.first { $0.uniqueID == selectedPhoneID }
    }


    // MARK: - Device discovery

    func refreshDevices() async {
        Permissions.ensureScreenRecording()
        _ = await Permissions.ensureCamera()
        _ = await Permissions.ensureMicrophone()

        cameras = CameraCaptureManager.availableCameras()
        microphones = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio, position: .unspecified).devices

        if selectedCameraID == nil { selectedCameraID = cameras.first?.uniqueID }
        if selectedMicID == nil { selectedMicID = microphones.first?.uniqueID }

        PhoneCaptureManager.enableScreenCaptureDevices()
        refreshPhones()
        // Phones take a few seconds to show up after the CoreMediaIO opt-in.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.refreshPhones()
        }

        await refreshDisplays()
    }

    func refreshDisplays() async {
        do {
            displays = try await ScreenCaptureManager.availableDisplays()
            if !displays.contains(where: { $0.displayID == selectedDisplayID }) {
                selectedDisplayID = displays.first?.displayID
            }
        } catch {
            status = "Could not list displays. Grant Screen Recording permission."
        }
    }

    /// Re-list connected phones and keep the selection valid.
    func refreshPhones() {
        phones = PhoneCaptureManager.availablePhones()
        if selectedPhone == nil { selectedPhoneID = phones.first?.uniqueID }
        AppLog.log("SPIKE sandbox=\(Self.isSandboxed) phones=\(phones.count) "
                   + "[\(phones.map(\.localizedName).joined(separator: ", "))]")
    }

    /// True when the process is running inside the App Sandbox. Used by the
    /// Mac App Store viability spike to label log output unambiguously.
    static let isSandboxed: Bool =
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// Source menu: record a whole display.
    func selectDisplaySource(_ displayID: CGDirectDisplayID? = nil) {
        if let displayID { selectedDisplayID = displayID }
        captureSource = .display
        status = "Ready."
    }

    /// Source menu: record a USB-connected iPhone.
    func selectPhoneSource(_ deviceID: String? = nil) {
        refreshPhones()
        if let deviceID { selectedPhoneID = deviceID }
        captureSource = .phone
        if let phone = selectedPhone {
            status = "Ready — \(phone.localizedName) selected."
        } else {
            status = "No iPhone found. Connect it with a cable, unlock it, and tap Trust."
        }
    }

    /// Short label for the current source (toolbar tooltip).
    var sourceDescription: String {
        switch captureSource {
        case .display: return displays.count > 1 ? "Display \(selectedDisplayID.map(String.init) ?? "")" : "Full Screen"
        case .window:  return pickedWindowName.map { "Window: \($0)" } ?? "Window"
        case .phone:   return selectedPhone?.localizedName ?? "iPhone"
        }
    }

    // MARK: - iPhone preview

    /// Runs the phone session (video only) and shows the floating live view
    /// whenever the iPhone source is selected; tears it down otherwise.
    /// Not called while recording — `stop()` re-syncs afterwards.
    func syncPhonePreview() async {
        guard !isRecording else { return }
        guard captureSource == .phone, let phone = selectedPhone else {
            phonePreview?.hide()
            phoneManager.stop()
            return
        }
        guard await Permissions.ensureCamera() else {
            status = "Grant Camera permission to capture the iPhone."
            return
        }
        do {
            try phoneManager.start(deviceID: phone.uniqueID, includePhoneAudio: false,
                                   includeMic: false, micDeviceID: nil)
            phonePreview?.show(manager: phoneManager)
        } catch {
            status = "iPhone error: \(error.localizedDescription)"
        }
    }

    // MARK: - Camera preview

    /// Starts/stops the persistent camera session + floating self-view to match
    /// `enableCamera`. Called whenever the toggle or selected device changes.
    func syncCameraPreview() async {
        guard enableCamera, !cameras.isEmpty else {
            cameraPreview?.hide()
            // Keep the session alive while recording even if toggled — but
            // toggling off during recording isn't allowed (UI is disabled), so
            // it's safe to stop here.
            if !isRecording { cameraManager.stop() }
            return
        }

        guard await Permissions.ensureCamera() else {
            enableCamera = false
            status = "Grant Camera permission to use the webcam."
            return
        }

        do {
            try cameraManager.start(deviceID: selectedCameraID)
            cameraPreview?.onPlacementChanged = { [weak self] frame in
                self?.compositor?.updateCameraPlacement(frame)
            }
            cameraPreview?.onShapeChanged = { [weak self] fraction in
                self?.compositor?.updateCameraShape(fraction)
            }
            cameraPreview?.onRemoveBackgroundChanged = { [weak self] enabled in
                self?.cameraManager.removeBackground = enabled
                self?.compositor?.clearCameraFrame()
            }
            cameraManager.removeBackground = cameraPreview?.removesBackground ?? false
            cameraManager.onCutoutUnavailable = { [weak self] message in
                Task { @MainActor in
                    guard let self, self.enableCamera, self.cameraPreview?.removesBackground == true else { return }
                    self.cameraPreview?.showCutoutUnavailable(message)
                    self.compositor?.clearCameraFrame()
                }
            }
            cameraManager.onCutoutFrame = { [weak self] image in
                Task { @MainActor in
                    guard let self, self.enableCamera, self.cameraPreview?.removesBackground == true else { return }
                    self.cameraPreview?.showCutout(image)
                    self.compositor?.updateCameraCutout(image)
                }
            }
            cameraPreview?.show(session: cameraManager.session)
        } catch {
            status = "Camera error: \(error.localizedDescription)"
            enableCamera = false
        }
    }

    // MARK: - Window picker

    /// Presents the native system picker so the user can click the window to
    /// record (Loom / Screen Studio-style). Returns true if a window was chosen.
    @discardableResult
    func chooseWindow() async -> Bool {
        let picker = WindowPicker()
        guard let filter = await picker.pickWindow() else { return false }
        pickedWindowFilter = filter
        pickedWindowName = WindowPicker.displayName(for: filter)
        if #available(macOS 15.2, *) { pickedWindowID = filter.includedWindows.first?.windowID }
        captureSource = .window
        status = "Ready — \(pickedWindowName ?? "window") selected."
        return true
    }

    func selectWindow(_ window: SCWindow) {
        guard !isRecording else { return }
        pickedWindowFilter = SCContentFilter(desktopIndependentWindow: window)
        pickedWindowID = window.windowID
        pickedWindowName = [window.owningApplication?.applicationName, window.title]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
        captureSource = .window
        status = "Ready — \(pickedWindowName ?? "window") selected."
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Recording

    func start() async {
        guard !isRecording, !isCountingDown, !isCompressing else { return }

        // In window mode, make sure we have a window chosen; present the native
        // picker if not (this is the click-to-select flow).
        if captureSource == .window && pickedWindowFilter == nil {
            let chose = await chooseWindow()
            guard chose else { status = "Ready."; return }
        }

        if captureSource == .phone {
            refreshPhones()
            guard selectedPhone != nil else {
                status = "No iPhone found. Connect it with a cable, unlock it, and tap Trust."
                return
            }
            // USB device capture goes through AVFoundation, which is gated by
            // the Camera permission rather than Screen Recording.
            _ = await Permissions.ensureCamera()
        } else {
            guard Permissions.ensureScreenRecording() else {
                status = "Grant Screen Recording permission, then try again."
                openScreenRecordingSettings()
                return
            }
        }

        let selectedDisplay = displays.first(where: { $0.displayID == selectedDisplayID }) ?? displays.first
        if captureSource == .display && selectedDisplay == nil {
            status = "No display available."
            return
        }

        let useCamera = enableCamera && !cameras.isEmpty
        let useMic = enableMicrophone
        let useSystemAudio = enableSystemAudio
        let hasAudio = useMic || useSystemAudio

        if useCamera { _ = await Permissions.ensureCamera() }
        if useMic, !(await Permissions.ensureMicrophone()) {
            status = "Microphone access is off. Allow Wisp in System Settings → Privacy & Security → Microphone."
            AppLog.log(status)
            return
        }

        var width: Int
        var height: Int
        switch captureSource {
        case .display:
            let scale = captureScale.factor
            let display = selectedDisplay!
            let logicalW = CGFloat(display.width)
            let logicalH = CGFloat(display.height)
            // Clamp to native pixel dimensions so we never upscale.
            let mode = CGDisplayCopyDisplayMode(display.displayID)
            let maxW = mode?.pixelWidth ?? display.width
            let maxH = mode?.pixelHeight ?? display.height
            width  = min(maxW, max(2, Int((logicalW * scale).rounded())))
            height = min(maxH, max(2, Int((logicalH * scale).rounded())))
        case .window:
            // Capture at the window's logical dimensions (1× points).
            // SCStream reliably fills the buffer at this size, regardless
            // of the display's pixel density. Asking for non-native sizes
            // (e.g. 2× on a 1× display) can leave empty padding in the
            // buffer, causing the content to appear off-center on the
            // fixed 1920×1080 canvas. Quality is excellent: a typical
            // wide window (~3400 pts) provides ~2× supersampling.
            let rect = pickedWindowFilter!.contentRect
            width  = max(2, Int(rect.width.rounded()))
            height = max(2, Int(rect.height.rounded()))
        case .phone:
            // Native phone resolution. The live view has usually delivered a
            // frame already; otherwise fall back to the device's active format.
            if let size = phoneManager.lastFrameSize {
                width = size.width; height = size.height
            } else if let phone = selectedPhone {
                let dims = CMVideoFormatDescriptionGetDimensions(phone.activeFormat.formatDescription)
                width = Int(dims.width); height = Int(dims.height)
            } else {
                width = 0; height = 0
            }
        }
        // Canvas follows the source's shape: full width with no background,
        // hugged by a fixed margin when a background is on.
        let canvas = VideoCompositor.canvasSize(forSourceWidth: width, height: height,
                                                hasBackground: !background.isNone,
                                                fullWidth: layout == .fullWidth)

        // Loom-style 3-2-1 countdown before capture begins (so it isn't
        // recorded). Bail out if the user isn't recording anymore.
        isCountingDown = true
        status = "Get ready…"
        await countdown.run(from: 3)
        isCountingDown = false

        // When compressing, record the raw file to a temp location so the
        // output folder only ever contains the finished (compressed) file.
        let filename = Self.newFilename()
        let finalURL = outputFolder.appendingPathComponent(filename)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        pendingFinalURL = finalURL

        // ── Log the recording settings ────────────────────────────────────
        let sourceDesc: String
        switch captureSource {
        case .display:
            sourceDesc = "Display \(selectedDisplay!.displayID) (\(selectedDisplay!.width)×\(selectedDisplay!.height))"
        case .window:
            sourceDesc = "Window \"\(pickedWindowName ?? "?")\""
        case .phone:
            sourceDesc = "iPhone \"\(selectedPhone?.localizedName ?? "?")\" (USB)"
        }
        let captureDesc = captureSource == .phone
            ? "\(width)×\(height) native @ device rate"
            : "\(width)×\(height) @ \(fps)fps  (scale \(captureScale.rawValue))"
        AppLog.log("""

        ════════ Wisp recording ════════
        \(AppLog.timestamp())
        File:          \(url.lastPathComponent)
        Source:        \(sourceDesc)
        Capture:       \(captureDesc)
        Quality:       \(recordingQuality.rawValue)
        Output:        \(canvas.width)×\(canvas.height) (\(background.isNone ? "content only" : layout.rawValue.lowercased()))
        Camera:        \(useCamera ? "on — \(cameras.first { $0.uniqueID == selectedCameraID }?.localizedName ?? "default") (size \(String(format: "%.2f", cameraWidthFraction)))" : "off")
        Microphone:    \(useMic ? "on" : "off")
        \(captureSource == .phone ? "iPhone audio: " : "System audio: ") \(useSystemAudio ? "on" : "off")
        Background:    \(background.name)
        Encoder:       Native HEVC
        """)

        do {
            let writer = try MovieWriter(url: url,
                                       width: canvas.width,
                                       height: canvas.height,
                                       fps: fps, hasAudio: hasAudio,
                                       quality: recordingQuality.quality,
                                       maxBitrate: recordingQuality.maxBitrate)
            AppLog.log("Encoder:       \(writer.encoderSummary)")
            writer.prepare()
            self.writer = writer

            let compositor = VideoCompositor(showCamera: useCamera,
                                             background: background,
                                             canvasWidth: canvas.width,
                                             canvasHeight: canvas.height)
            compositor.cameraWidthFraction = cameraWidthFraction
            compositor.updateCameraShape(cameraPreview?.cornerFraction ?? 0.5)
            if let placement = cameraPreview?.normalizedFrame {
                compositor.updateCameraPlacement(placement)
            }
            if captureSource == .phone { compositor.contentCornerFraction = 0.12 }
            self.compositor = compositor

            if hasAudio {
                let mixer = AudioMixer { [weak writer] sb in writer?.appendAudio(sb) }
                self.mixer = mixer
            }

            if useCamera {
                // Camera session is already running for the live preview; just
                // route its frames into the compositor for the duration.
                try cameraManager.start(deviceID: selectedCameraID)
                cameraManager.onFrame = { [weak compositor] px in
                    compositor?.updateCamera(px)
                }
            }

            var firstFrame = true
            let videoSink: (CMSampleBuffer) -> Void = { [weak self] sb in
                guard let self, let compositor = self.compositor, let writer = self.writer else { return }
                guard let src = CMSampleBufferGetImageBuffer(sb) else { return }
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                let logThis = firstFrame
                if logThis {
                    firstFrame = false
                    AppLog.log("First frame:   \(CVPixelBufferGetWidth(src))×\(CVPixelBufferGetHeight(src)) — compositing…")
                }
                let t0 = CACurrentMediaTime()
                let out = compositor.composite(src)
                if logThis {
                    AppLog.log("Composited:    \(CVPixelBufferGetWidth(out))×\(CVPixelBufferGetHeight(out)) in \(Int((CACurrentMediaTime() - t0) * 1000))ms")
                }
                writer.appendVideo(out, at: pts)
            }

            switch captureSource {
            case .display, .window:
                let screen = ScreenCaptureManager()
                screen.repeatVideoFrames = autoZoom
                screen.onVideo = videoSink
                screen.onSystemAudio = { [weak self] sb in self?.mixer?.append(sb, from: .system) }
                screen.onMic = { [weak self] sb in self?.mixer?.append(sb, from: .mic) }
                screen.onStopped = { [weak self] error in
                    Task { @MainActor in self?.handleUnexpectedStop(error) }
                }
                self.screen = screen

                if captureSource == .display {
                    try await screen.start(display: selectedDisplay!, width: width, height: height,
                                           fps: fps,
                                           captureSystemAudio: useSystemAudio,
                                           captureMic: useMic,
                                           micDeviceID: selectedMicID)
                } else {
                    try await screen.start(filter: pickedWindowFilter!, width: width, height: height,
                                           fps: fps,
                                           captureSystemAudio: useSystemAudio,
                                           captureMic: useMic,
                                           micDeviceID: selectedMicID)
                }

            case .phone:
                var loggedFormat = false
                phoneManager.onVideo = { sb in
                    if !loggedFormat, let px = CMSampleBufferGetImageBuffer(sb) {
                        loggedFormat = true
                        AppLog.log("iPhone frame:  \(CVPixelBufferGetWidth(px))×\(CVPixelBufferGetHeight(px))")
                    }
                    videoSink(sb)
                }
                phoneManager.onMic = { [weak self] sb in self?.mixer?.append(sb, from: .mic) }
                phoneManager.onAudio = { [weak self] sb in self?.mixer?.append(sb, from: .system) }
                try phoneManager.start(deviceID: selectedPhoneID,
                                       includePhoneAudio: useSystemAudio,
                                       includeMic: useMic,
                                       micDeviceID: selectedMicID)
            }

            isRecording = true
            startZoomTracking(displayID: selectedDisplay?.displayID)
            startDate = Date()
            elapsed = 0
            microphoneLevel = 0
            status = "Recording…"
            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isRecording, let start = self.startDate else { return }
                    let elapsed = floor(Date().timeIntervalSince(start))
                    if self.elapsed != elapsed { self.elapsed = elapsed }
                    let level = self.mixer?.microphoneLevel ?? 0
                    self.microphoneLevel = level > self.microphoneLevel ? level : self.microphoneLevel * 0.65
                    if self.microphoneLevel < 0.01 { self.microphoneLevel = 0 }
                }
            }
        } catch {
            status = "Failed to start: \(error.localizedDescription)"
            await teardown()
        }
    }

    /// Stop capture and discard the recording without saving or compressing.
    func cancel() async {
        guard isRecording else { return }
        isRecording = false
        microphoneLevel = 0
        timer?.invalidate(); timer = nil

        await screen?.stop()
        phoneManager.onVideo = nil
        phoneManager.onAudio = nil
        phoneManager.onMic = nil
        cameraManager.onFrame = nil
        if !enableCamera { cameraManager.stop() }
        mixer?.finish()

        // Abort the writer and delete its file (temp or output).
        await writer?.cancel()
        await teardown()

        status = "Recording discarded."
        AppLog.log("Discarded:     recording cancelled by user\n═════════════════════════════════════")
        await syncPhonePreview()
    }

    func stop() async {
        guard isRecording else { return }
        status = "Finishing…"
        isRecording = false
        microphoneLevel = 0
        timer?.invalidate(); timer = nil

        await screen?.stop()
        phoneManager.onVideo = nil
        phoneManager.onAudio = nil
        phoneManager.onMic = nil
        // Stop feeding the compositor, but keep the camera session + self-view
        // running if the camera is still enabled.
        cameraManager.onFrame = nil
        if !enableCamera { cameraManager.stop() }
        mixer?.finish()

        let result = await writer?.finish()
        await teardown()
        await syncPhonePreview()   // drop the mic from the phone session, keep the live view

        switch result {
        case .success(let url):
            let rawSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            AppLog.log("Raw file:      \(AppLog.size(rawSize)) written")
            let finalURL = pendingFinalURL ?? url
            #if DEBUG
            if compressOutput && ffmpegAvailable {
                await compressFile(url, to: finalURL, rawSize: rawSize)
            } else {
                await optimizeNativeFile(url, to: finalURL)
            }
            #else
            await optimizeNativeFile(url, to: finalURL)
            #endif
        case .failure(let error):
            status = "Save failed: \(error.localizedDescription)"
            AppLog.log("Save FAILED:    \(error.localizedDescription)\n═════════════════════════════════════")
        case .none:
            status = "Stopped."
        }
    }

    private func optimizeNativeFile(_ input: URL, to output: URL) async {
        isCompressing = true
        compressionProgress = 0
        status = "Optimizing…"
        let bitsPerPixel: Double = recordingQuality == .high ? 0.72 : (recordingQuality == .small ? 0.36 : 0.60)
        do {
            let result = try await Task.detached {
                try await NativeCompressor.compress(input, to: output, bitsPerPixel: bitsPerPixel) { [weak self] fraction in
                    Task { @MainActor in
                        self?.compressionProgress = fraction
                    }
                }
            }.value
            lastOutputURL = result
            let size = (try? FileManager.default.attributesOfItem(atPath: result.path)[.size] as? Int) ?? 0
            status = "Saved \(result.lastPathComponent) — \(AppLog.size(size))"
            AppLog.log("Native HEVC:    final \(AppLog.size(size))")
            Self.revealInFinder(result)
        } catch {
            if !FileManager.default.fileExists(atPath: output.path) {
                try? FileManager.default.moveItem(at: input, to: output)
            }
            lastOutputURL = FileManager.default.fileExists(atPath: output.path) ? output : input
            status = "Saved original — optimization unavailable."
            AppLog.log("Native HEVC:    kept original — \(error.localizedDescription)")
        }
        isCompressing = false
        compressionProgress = 0
    }

    #if DEBUG
    private func compressFile(_ input: URL, to output: URL, rawSize: Int) async {
        isCompressing = true
        compressionProgress = 0
        status = "Compressing… 0%"

        let compressor = FFmpegCompressor(quality: compressionQuality, fps: fps)
        self.activeCompressor = compressor
        compressor.onProgress = { [weak self] frac in
            Task { @MainActor in
                self?.compressionProgress = frac
                self?.status = "Compressing… \(Int(frac * 100))%"
            }
        }
        AppLog.log("Encoder:       \(compressor.settingsSummary)")

        let t0 = Date()
        do {
            let result = try await Task.detached {
                try await compressor.compress(input, to: output)
            }.value

            // Remove the temp raw file (if it was routed through temp).
            if input != output { try? FileManager.default.removeItem(at: input) }

            let encodeSeconds = Date().timeIntervalSince(t0)
            let compressedSize = (try? FileManager.default.attributesOfItem(atPath: result.path)[.size] as? Int) ?? 0
            let ratioPct = rawSize > 0 ? Double(compressedSize) / Double(rawSize) * 100 : 0
            let saved = max(0, rawSize - compressedSize)
            lastOutputURL = result
            status = "Saved \(result.lastPathComponent) — \(AppLog.size(compressedSize)) (\(String(format: "%.0f%%", ratioPct)) of original)"
            AppLog.log("""
            Compressed:    \(AppLog.size(compressedSize)) (\(String(format: "%.1f%%", ratioPct)) of raw, saved \(AppLog.size(saved)))
            Encode time:   \(String(format: "%.1fs", encodeSeconds))
            ═════════════════════════════════════
            """)
            Self.revealInFinder(result)
        } catch {
            // On failure, salvage the raw recording by moving it to the output.
            if input != output { try? FileManager.default.moveItem(at: input, to: output) }
            lastOutputURL = FileManager.default.fileExists(atPath: output.path) ? output : input
            status = "Compression failed (kept raw): \(error.localizedDescription)"
            AppLog.log("Compression FAILED: \(error.localizedDescription)\n═════════════════════════════════════")
        }

        activeCompressor = nil
        isCompressing = false
        compressionProgress = 0
    }
    #endif

    private func handleUnexpectedStop(_ error: Error) {
        guard isRecording else { return }
        status = "Capture stopped: \(error.localizedDescription)"
        Task { await stop() }
    }

    private func startZoomTracking(displayID: CGDirectDisplayID?) {
        guard autoZoom, captureSource != .phone else { return }
        let windowID = pickedWindowID
        let source = captureSource
        var lastMovement: TimeInterval = 0
        zoomMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .mouseMoved, .leftMouseDragged]) { [weak self] event in
            guard let self, self.isRecording, let point = event.cgEvent?.location else { return }
            let isClick = event.type == .leftMouseDown
            if !isClick {
                guard event.timestamp - lastMovement >= 1.0 / 30 else { return }
                lastMovement = event.timestamp
            }
            let bounds: CGRect
            if source == .display, let displayID {
                bounds = CGDisplayBounds(displayID)
            } else if source == .window, let windowID,
                      let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
                      let dictionary = windows.first?[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: dictionary) {
                bounds = rect
            } else { return }
            guard bounds.width > 0, bounds.height > 0, bounds.contains(point) else { return }
            let normalized = CGPoint(x: (point.x - bounds.minX) / bounds.width,
                                     y: 1 - (point.y - bounds.minY) / bounds.height)
            if isClick {
                self.compositor?.focusZoom(at: normalized)
            } else {
                self.compositor?.followZoomCursor(at: normalized)
            }
        }
    }

    private func teardown() async {
        if let zoomMonitor { NSEvent.removeMonitor(zoomMonitor) }
        zoomMonitor = nil
        microphoneLevel = 0
        screen = nil; compositor = nil; mixer = nil; writer = nil
        startDate = nil
    }

    // MARK: - Helpers

    /// Reveal the most recent recording in Finder (or the output folder if the
    /// file is gone / not yet recorded).
    func revealLastRecording() {
        if let url = lastOutputURL, FileManager.default.fileExists(atPath: url.path) {
            Self.revealInFinder(url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([outputFolder])
            if let finder = NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.finder").first {
                finder.activate(options: [.activateAllWindows])
            }
        }
    }

    /// Reveal a file in Finder and bring Finder to the front. `activateFileViewerSelecting`
    /// alone can leave the Finder window behind since Wisp is a
    /// non-activating panel app, so we explicitly activate Finder too.
    static func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
        if let finder = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.finder").first {
            finder.activate(options: [.activateAllWindows])
        }
    }

    static func newFilename() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Wisp-\(f.string(from: Date())).mp4"
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = outputFolder
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let bookmark = try url.bookmarkData(options: .withSecurityScope,
                                                     includingResourceValuesForKeys: nil,
                                                     relativeTo: nil)
                guard url.startAccessingSecurityScopedResource() else {
                    status = "Could not access that folder. Choose another folder."
                    return
                }
                scopedOutputFolder?.stopAccessingSecurityScopedResource()
                scopedOutputFolder = url
                outputFolder = url
                UserDefaults.standard.set(bookmark, forKey: Self.outputFolderBookmarkKey)
            } catch {
                status = "Could not save output folder: \(error.localizedDescription)"
            }
        }
    }

    func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.jpeg, .png, .heic, .heif, .tiff]
        if panel.runModal() == .OK, let url = panel.url {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let saved = try BackgroundOption.saveImage(url)
                savedBackgrounds = BackgroundOption.savedImages()
                background = saved
            } catch {
                status = "Could not save background: \(error.localizedDescription)"
                AppLog.log("Background import failed: \(error)")
            }
        }
    }

    var elapsedString: String {
        let total = Int(elapsed)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
