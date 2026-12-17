import AppKit
@preconcurrency import AVFoundation
import CoreGraphics
@preconcurrency import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit

/// Parsed voice screen-recording command (Tier-0 instant, $0).
public enum ScreenRecordingCommand: Equatable, Sendable {
    case start(countdownSeconds: Int)
    case stop
}

private struct RecorderSampleBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

private final class ScreenRecorderStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let onVideoSample: @Sendable (RecorderSampleBufferBox) -> Void
    let onStopped: @Sendable () -> Void

    init(
        onVideoSample: @escaping @Sendable (RecorderSampleBufferBox) -> Void,
        onStopped: @escaping @Sendable () -> Void
    ) {
        self.onVideoSample = onVideoSample
        self.onStopped = onStopped
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        onVideoSample(RecorderSampleBufferBox(buffer: sampleBuffer))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStopped()
    }
}

/// Thread-safe H.264 `.mp4` writer consuming `CMSampleBuffer` video frames off MainActor.
private final class RecorderWriterSession: @unchecked Sendable {
    private let lock = NSLock()
    let outputURL: URL
    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private var startedSession = false
    private var isFinishing = false

    init(outputURL: URL, width: Int, height: Int) throws {
        self.outputURL = outputURL
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: max(2, width & ~1),
            AVVideoHeightKey: max(2, height & ~1),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 5_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw NSError(domain: "JarvisScreenRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add H.264 video input"])
        }
        writer.add(input)
        self.assetWriter = writer
        self.videoInput = input
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !isFinishing else { return }
        if !startedSession {
            guard assetWriter.startWriting() else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            assetWriter.startSession(atSourceTime: pts)
            startedSession = true
        }
        if assetWriter.status == .writing, videoInput.isReadyForMoreMediaData {
            videoInput.append(sampleBuffer)
        }
    }

    func finish() async -> URL? {
        let shouldFinish: Bool = lock.withLock {
            if isFinishing { return false }
            isFinishing = true
            return startedSession
        }
        guard shouldFinish else {
            try? FileManager.default.removeItem(at: outputURL)
            return nil
        }
        videoInput.markAsFinished()
        return await withCheckedContinuation { cont in
            assetWriter.finishWriting {
                if self.assetWriter.status == .completed {
                    cont.resume(returning: self.outputURL)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
    }
}

/// Native `SCStream` + `AVAssetWriter` H.264 `.mp4` screen recorder with optional 1–60s countdown.
/// Saves directly to `~/Desktop/Jarvis-Recording-yyyyMMdd-HHmmss.mp4` at $0 LLM cost.
@MainActor
public final class ScreenRecorderEngine {
    public static let shared = ScreenRecorderEngine()

    private let writerQueue = DispatchQueue(label: "com.jarvis.screenrecorder", qos: .userInitiated)
    private var stream: SCStream?
    private var streamOutput: ScreenRecorderStreamOutput?
    private var writerSession: RecorderWriterSession?
    private var countdownTask: Task<Void, Never>?

    public var isRecordingOrCountingDown: Bool {
        stream != nil || countdownTask != nil
    }

    private init() {}

    // MARK: - Pure Voice Command Parser (Tested)

    private nonisolated static let numberWords: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "fifteen": 15, "twenty": 20, "thirty": 30, "forty": 40,
        "forty-five": 45, "sixty": 60
    ]

    private struct RecorderRegex: @unchecked Sendable {
        let regex: NSRegularExpression
    }

    private nonisolated static let countdownDigitRegex: RecorderRegex? = (try? NSRegularExpression(
        pattern: #"(?:in|with a|after|wait)\s+(\d{1,2})\s*(?:s|sec|secs|second|seconds)\b"#
    )).map(RecorderRegex.init)
    private nonisolated static let countdownWordRegex: RecorderRegex? = (try? NSRegularExpression(
        pattern: #"(?:in|with a|after|wait)\s+([a-z\-]+)\s*(?:sec|secs|second|seconds)\b"#
    )).map(RecorderRegex.init)
    private nonisolated static let countdownSuffixDigitRegex: RecorderRegex? = (try? NSRegularExpression(
        pattern: #"(\d{1,2})\s*(?:second|sec)\s+(?:wait|delay|countdown|timer)"#
    )).map(RecorderRegex.init)
    private nonisolated static let countdownSuffixWordRegex: RecorderRegex? = (try? NSRegularExpression(
        pattern: #"([a-z\-]+)\s+(?:second|sec)\s+(?:wait|delay|countdown|timer)"#
    )).map(RecorderRegex.init)

    public nonisolated static func parseCommand(_ raw: String) -> ScreenRecordingCommand? {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = raw.lowercased().trimmingCharacters(in: trimChars)
        guard !low.isEmpty, !WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(low) else { return nil }

        // Stop screen recording
        let stopPhrases = [
            "stop screen recording", "stop the screen recording", "stop recording",
            "stop recording my screen", "stop recording the screen",
            "end screen recording", "end the screen recording", "end recording",
            "finish screen recording", "save screen recording"
        ]
        if stopPhrases.contains(low) {
            return .stop
        }

        // Start screen recording (with optional 1...60s countdown)
        let mentionsRecording = low.contains("screen recording")
            || low.contains("record my screen")
            || low.contains("record the screen")
            || low.contains("recording my screen")
            || low.contains("recording the screen")
        guard mentionsRecording else { return nil }

        let hasStartIntent = low.contains("start") || low.contains("begin") || low.contains("record my screen") || low.contains("record the screen")
        guard hasStartIntent else { return nil }

        // Parse explicit countdown seconds if present (clamped 1...60)
        let nsLow = low as NSString
        let range = NSRange(location: 0, length: nsLow.length)
        if let rx = countdownDigitRegex?.regex,
           let m = rx.firstMatch(in: low, range: range),
           m.numberOfRanges >= 2,
           let secs = Int(nsLow.substring(with: m.range(at: 1))),
           secs >= 1 {
            return .start(countdownSeconds: min(60, secs))
        }
        if let rx = countdownWordRegex?.regex,
           let m = rx.firstMatch(in: low, range: range),
           m.numberOfRanges >= 2 {
            let word = nsLow.substring(with: m.range(at: 1))
            if let secs = numberWords[word] {
                return .start(countdownSeconds: min(60, max(1, secs)))
            }
        }
        // Handle "5 second countdown" / "5 second wait" / "5 second delay"
        if let rx = countdownSuffixDigitRegex?.regex,
           let m = rx.firstMatch(in: low, range: range),
           m.numberOfRanges >= 2,
           let secs = Int(nsLow.substring(with: m.range(at: 1))),
           secs >= 1 {
            return .start(countdownSeconds: min(60, secs))
        }
        if let rx = countdownSuffixWordRegex?.regex,
           let m = rx.firstMatch(in: low, range: range),
           m.numberOfRanges >= 2,
           let secs = numberWords[nsLow.substring(with: m.range(at: 1))] {
            return .start(countdownSeconds: min(60, max(1, secs)))
        }

        return .start(countdownSeconds: 0)
    }

    // MARK: - Start / Countdown / Stop Lifecycle

    public func startRecording(countdownSeconds: Int) {
        let clampedCountdown = max(0, min(60, countdownSeconds))
        guard ScreenVisionEngine.shared.hasScreenRecordingPermission() else {
            AppState.shared.showReply("Grant Screen Recording permission in Jarvis menu to record your screen.", autoHideAfter: 4.5)
            return
        }

        if isRecordingOrCountingDown {
            AppState.shared.showReply("Screen recording is already running.", autoHideAfter: 2.5)
            return
        }

        if clampedCountdown == 0 {
            Task { @MainActor [weak self] in
                await self?.beginActualCapture()
            }
            return
        }

        AppState.shared.screenRecordingCountdown = clampedCountdown
        AppState.shared.liveStatusText = "Recording in \(clampedCountdown)…"
        StatusPillController.shared.syncNow(appState: AppState.shared)

        countdownTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for remaining in stride(from: clampedCountdown, through: 1, by: -1) {
                guard !Task.isCancelled else { return }
                AppState.shared.screenRecordingCountdown = remaining
                AppState.shared.liveStatusText = "Recording in \(remaining)…"
                if remaining <= 3 {
                    SoundCuePlayer.shared.play(.tick)
                }
                StatusPillController.shared.syncNow(appState: AppState.shared)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled else { return }
            self.countdownTask = nil
            AppState.shared.screenRecordingCountdown = nil
            await self.beginActualCapture()
        }
    }

    public func stopRecording(silent: Bool = false) async {
        if let cd = countdownTask {
            cd.cancel()
            countdownTask = nil
            AppState.shared.screenRecordingCountdown = nil
            AppState.shared.isScreenRecording = false
            AppState.shared.liveStatusText = ""
            StatusPillController.shared.syncNow(appState: AppState.shared)
            if !silent {
                SoundCuePlayer.shared.play(.abort)
                AppState.shared.showReply("Canceled screen recording.", autoHideAfter: 2.0)
            }
            return
        }

        guard let activeStream = stream else {
            AppState.shared.isScreenRecording = false
            AppState.shared.screenRecordingCountdown = nil
            return
        }

        let activeWriter = writerSession
        stream = nil
        streamOutput = nil
        writerSession = nil

        try? await activeStream.stopCapture()
        let savedURL = await activeWriter?.finish()

        AppState.shared.isScreenRecording = false
        AppState.shared.screenRecordingCountdown = nil
        if AppState.shared.liveStatusText == "Recording" || AppState.shared.liveStatusText.hasPrefix("Recording in ") {
            AppState.shared.liveStatusText = ""
        }
        StatusPillController.shared.syncNow(appState: AppState.shared)

        if !silent {
            SoundCuePlayer.shared.play(.done)
            if let savedURL {
                AppState.shared.appendLog("Saved screen recording: \(savedURL.lastPathComponent)")
                AppState.shared.showReply(
                    "Saved recording to Desktop",
                    autoHideAfter: 3.5,
                    actionLabel: "Show",
                    action: {
                        NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                    }
                )
            } else {
                AppState.shared.showReply("Stopped screen recording.", autoHideAfter: 2.5)
            }
        }
    }

    private func beginActualCapture() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !content.displays.isEmpty else {
                AppState.shared.showReply("No display available for recording.", autoHideAfter: 3.0)
                return
            }

            let cursor = InputInjector.shared.currentMouseLocation()
            let idx = ScreenVisionEngine.selectDisplayIndex(
                displayFrames: content.displays.map(\.frame),
                windowFrame: nil,
                cursorPoint: cursor
            )
            let display = content.displays[idx]
            let privacyOn = AppState.shared.enablePrivacyShield
            let excludedNames = privacyOn ? AppState.shared.excludedAppNameSet() : Set<String>()
            let blockedApps = ScreenVisionEngine.computeBlockedApplications(
                from: content.applications,
                privacyShieldEnabled: privacyOn,
                excludedAppNames: excludedNames
            )

            let filter = SCContentFilter(display: display, excludingApplications: blockedApps, exceptingWindows: [])
            let targetWidth = min(1920, max(640, Int(display.width) & ~1))
            let scale = Double(targetWidth) / max(1.0, Double(display.width))
            let targetHeight = max(360, Int((Double(display.height) * scale).rounded()) & ~1)

            let cfg = SCStreamConfiguration()
            cfg.width = targetWidth
            cfg.height = targetHeight
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.queueDepth = 4
            cfg.showsCursor = true
            cfg.scalesToFit = true
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.colorSpaceName = CGColorSpace.sRGB

            let desktopURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
            let stamp = Self.filenameDateFormatter.string(from: Date())
            let outputURL = desktopURL.appendingPathComponent("Jarvis-Recording-\(stamp).mp4")

            let writer = try RecorderWriterSession(outputURL: outputURL, width: targetWidth, height: targetHeight)
            let output = ScreenRecorderStreamOutput(
                onVideoSample: { sampleBox in
                    writer.append(sampleBox.buffer)
                },
                onStopped: {
                    Task { @MainActor in
                        await ScreenRecorderEngine.shared.stopRecording(silent: true)
                    }
                }
            )

            let scStream = SCStream(filter: filter, configuration: cfg, delegate: output)
            try scStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: writerQueue)
            try await scStream.startCapture()

            self.writerSession = writer
            self.streamOutput = output
            self.stream = scStream

            AppState.shared.isScreenRecording = true
            AppState.shared.screenRecordingCountdown = nil
            AppState.shared.liveStatusText = "Recording"
            StatusPillController.shared.syncNow(appState: AppState.shared)
            SoundCuePlayer.shared.play(.wake)
            AppState.shared.appendLog("Screen recording started -> \(outputURL.lastPathComponent)")
        } catch {
            AppState.shared.isScreenRecording = false
            AppState.shared.screenRecordingCountdown = nil
            AppState.shared.liveStatusText = ""
            StatusPillController.shared.syncNow(appState: AppState.shared)
            AppState.shared.showReply("Could not start recording: \(error.localizedDescription.prefix(80))", autoHideAfter: 4.0)
        }
    }

    private static let filenameDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        return df
    }()
}
