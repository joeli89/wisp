import ScreenCaptureKit
import AVFoundation

/// Drives a single SCStream that delivers screen video, system audio, and the
/// microphone, forwarding each to the supplied callbacks.
final class ScreenCaptureManager: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private var audioCounts: [SCStreamOutputType: Int] = [:]
    private let videoQueue = DispatchQueue(label: "com.wisp.capture.video")
    private let audioQueue = DispatchQueue(label: "com.wisp.capture.audio")

    var repeatVideoFrames = false
    private var frameTimer: DispatchSourceTimer?
    private var latestFrame: CMSampleBuffer?
    private var frameClockOffset: CMTime?

    var onVideo: ((CMSampleBuffer) -> Void)?
    var onSystemAudio: ((CMSampleBuffer) -> Void)?
    var onMic: ((CMSampleBuffer) -> Void)?
    var onStopped: ((Error) -> Void)?

    static func availableDisplays() async throws -> [SCDisplay] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        return content.displays
    }

    func start(display: SCDisplay,
               width: Int,
               height: Int,
               fps: Int,
               captureSystemAudio: Bool,
               captureMic: Bool,
               micDeviceID: String?) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let wispApps = content.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier ||
            $0.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        // Exclude the app, so panels opened after capture starts are excluded too.
        let filter = SCContentFilter(display: display, excludingApplications: wispApps, exceptingWindows: [])
        AppLog.log("Capture:       excluded \(wispApps.count) Wisp application(s)")
        try await startCapture(filter: filter, width: width, height: height, fps: fps,
                               captureSystemAudio: captureSystemAudio, captureMic: captureMic,
                               micDeviceID: micDeviceID)
    }

    /// Start capture from a filter produced by the system content picker
    /// (`SCContentSharingPicker`), e.g. a single window the user clicked.
    func start(filter: SCContentFilter,
               width: Int,
               height: Int,
               fps: Int,
               captureSystemAudio: Bool,
               captureMic: Bool,
               micDeviceID: String?) async throws {
        try await startCapture(filter: filter, width: width, height: height, fps: fps,
                               captureSystemAudio: captureSystemAudio, captureMic: captureMic,
                               micDeviceID: micDeviceID)
    }

    private func startCapture(filter: SCContentFilter,
                              width: Int,
                              height: Int,
                              fps: Int,
                              captureSystemAudio: Bool,
                              captureMic: Bool,
                              micDeviceID: String?) async throws {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 6
        config.showsCursor = true

        if captureSystemAudio {
            config.capturesAudio = true
            config.sampleRate = 48000
            config.channelCount = 2
        }

        if captureMic {
            config.captureMicrophone = true
            config.microphoneCaptureDeviceID = micDeviceID
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if captureSystemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        if captureMic {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue)
        }
        self.stream = stream
        try await stream.startCapture()
        if repeatVideoFrames {
            let timer = DispatchSource.makeTimerSource(queue: videoQueue)
            timer.schedule(deadline: .now(), repeating: 1.0 / Double(fps))
            timer.setEventHandler { [weak self] in
                guard let self, let frame = self.latestFrame, let offset = self.frameClockOffset else { return }
                let pts = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), offset)
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
                                               presentationTimeStamp: pts, decodeTimeStamp: .invalid)
                var copy: CMSampleBuffer?
                if CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                    sampleBuffer: frame, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                    sampleBufferOut: &copy) == noErr, let copy {
                    self.onVideo?(copy)
                }
            }
            frameTimer = timer
            timer.resume()
        }

    }

    func stop() async {
        guard let stream else { return }
        frameTimer?.cancel()
        frameTimer = nil
        try? await stream.stopCapture()
        videoQueue.sync {
            latestFrame = nil
            frameClockOffset = nil
        }
        self.stream = nil
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        if type == .audio || type == .microphone {
            let count = (audioCounts[type] ?? 0) + 1
            audioCounts[type] = count
            if count == 1, let description = CMSampleBufferGetFormatDescription(sampleBuffer) {
                let format = AVAudioFormat(cmAudioFormatDescription: description)
                AppLog.log("Audio input: \(type == .microphone ? "microphone" : "system") \(format), samples=\(CMSampleBufferGetNumSamples(sampleBuffer))")
            }
        }
        switch type {
        case .screen:
            guard CMSampleBufferGetImageBuffer(sampleBuffer) != nil, isComplete(sampleBuffer) else { return }
            if repeatVideoFrames {
                latestFrame = sampleBuffer
                if frameClockOffset == nil {
                    frameClockOffset = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                                      CMClockGetTime(CMClockGetHostTimeClock()))
                }
            } else {
                onVideo?(sampleBuffer)
            }
        case .audio:
            onSystemAudio?(sampleBuffer)
        case .microphone:
            onMic?(sampleBuffer)
        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStopped?(error)
    }

    private func isComplete(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: raw) else { return true }
        return status == .complete
    }
}
