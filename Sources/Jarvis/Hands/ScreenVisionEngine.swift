import AppKit
import AudioToolbox
import CoreGraphics
@preconcurrency import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import VideoToolbox
import Vision

/// C2: Lightweight Set-of-Mark (SoM) target tag rendered onto screenshots so the model can see exact numbered
/// AX/DOM controls (`[1]`, `[2]`...) and press them via `ax_press(id)` or exact coords without guessing.
public struct SoMBadge: Sendable, Equatable {
    public let id: Int
    /// Global macOS top-left logical bounding rect of the element.
    public let logicalRect: CGRect

    public init(id: Int, logicalRect: CGRect) {
        self.id = id
        self.logicalRect = logicalRect
    }
}

/// C9: Opt-in RAM-only 16 kHz mono Int16 circular buffer for macOS system audio (zero disk writes, purged on sleep/disable).
private final class SystemAudioCircularBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Int16] = []
    private var capacity: Int = 0
    private var writeIndex: Int = 0
    private var validCount: Int = 0

    func configure(seconds: Int) {
        let clamped = max(30, min(180, seconds))
        let targetCap = clamped * 16_000
        lock.withLock {
            if capacity != targetCap {
                capacity = targetCap
                storage = [Int16](repeating: 0, count: targetCap)
                writeIndex = 0
                validCount = 0
            }
        }
    }

    func append(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        lock.withLock {
            guard capacity > 0, !storage.isEmpty else { return }
            let count = samples.count
            if count >= capacity {
                let tail = samples.suffix(capacity)
                storage = Array(tail)
                writeIndex = 0
                validCount = capacity
                return
            }
            let firstPart = min(count, capacity - writeIndex)
            for i in 0..<firstPart {
                storage[writeIndex + i] = samples[i]
            }
            let secondPart = count - firstPart
            if secondPart > 0 {
                for i in 0..<secondPart {
                    storage[i] = samples[firstPart + i]
                }
            }
            writeIndex = (writeIndex + count) % capacity
            validCount = min(capacity, validCount + count)
        }
    }

    func snapshot(lastSeconds: Int? = nil) -> [Int16] {
        lock.withLock {
            guard capacity > 0, validCount > 0 else { return [] }
            let wanted = lastSeconds.map { min(validCount, max(1, $0) * 16_000) } ?? validCount
            var out = [Int16](repeating: 0, count: wanted)
            let start = (writeIndex - wanted + capacity) % capacity
            let firstPart = min(wanted, capacity - start)
            for i in 0..<firstPart {
                out[i] = storage[start + i]
            }
            let secondPart = wanted - firstPart
            if secondPart > 0 {
                for i in 0..<secondPart {
                    out[firstPart + i] = storage[i]
                }
            }
            return out
        }
    }

    func purge() {
        lock.withLock {
            if !storage.isEmpty {
                for i in 0..<storage.count { storage[i] = 0 }
                storage.removeAll(keepingCapacity: false)
            }
            capacity = 0
            writeIndex = 0
            validCount = 0
        }
    }
}

public struct CapturedFrame: Sendable {
    public let jpegData: Data
    /// Exact global macOS top-left logical bounds represented by this image (handles Monitor 2,
    /// non-native Retina scaling, active-window crops, AND 1:1 Retina cursor/retry crops with one formula).
    public let logicalBounds: CGRect
    public let encodedSize: CGSize
    public let dHash: UInt64
    public let captureMs: Int
    public let isWindowCrop: Bool
    public let redactedCount: Int
    /// Live cursor location mapped into this image's pixel space (if inside `logicalBounds`).
    public let cursorInImage: CGPoint?
    /// Previous click point marked with a red crosshair on retry frames so the LLM can self-correct misses.
    public let retryMarkerInImage: CGPoint?

    public init(
        jpegData: Data,
        logicalBounds: CGRect,
        encodedSize: CGSize,
        dHash: UInt64,
        captureMs: Int,
        isWindowCrop: Bool,
        redactedCount: Int,
        cursorInImage: CGPoint?,
        retryMarkerInImage: CGPoint? = nil
    ) {
        self.jpegData = jpegData
        self.logicalBounds = logicalBounds
        self.encodedSize = encodedSize
        self.dHash = dHash
        self.captureMs = captureMs
        self.isWindowCrop = isWindowCrop
        self.redactedCount = redactedCount
        self.cursorInImage = cursorInImage
        self.retryMarkerInImage = retryMarkerInImage
    }

    public func toLogicalPoint(imageX: Double, imageY: Double) -> CGPoint {
        guard encodedSize.width > 0, encodedSize.height > 0 else {
            return CGPoint(x: logicalBounds.origin.x + CGFloat(imageX), y: logicalBounds.origin.y + CGFloat(imageY))
        }
        let sx = logicalBounds.width / encodedSize.width
        let sy = logicalBounds.height / encodedSize.height
        return CGPoint(
            x: logicalBounds.origin.x + CGFloat(imageX) * sx,
            y: logicalBounds.origin.y + CGFloat(imageY) * sy
        )
    }

    public func toImagePoint(logicalPoint: CGPoint) -> CGPoint? {
        guard logicalBounds.width > 0, logicalBounds.height > 0,
              encodedSize.width > 0, encodedSize.height > 0,
              logicalBounds.contains(logicalPoint) else {
            return nil
        }
        let sx = encodedSize.width / logicalBounds.width
        let sy = encodedSize.height / logicalBounds.height
        return CGPoint(
            x: (logicalPoint.x - logicalBounds.origin.x) * sx,
            y: (logicalPoint.y - logicalBounds.origin.y) * sy
        )
    }

    public func scaleFactors() -> (sx: Double, sy: Double) {
        guard encodedSize.width > 0, encodedSize.height > 0 else { return (1, 1) }
        return (
            Double(logicalBounds.width / encodedSize.width),
            Double(logicalBounds.height / encodedSize.height)
        )
    }
}

public struct OCRHit: Sendable {
    public let text: String
    /// Center in global macOS top-left logical points (ready for CGEvent click).
    public let center: CGPoint
    public let frame: CGRect
    public let confidence: Float

    public init(text: String, center: CGPoint, frame: CGRect, confidence: Float) {
        self.text = text
        self.center = center
        self.frame = frame
        self.confidence = confidence
    }
}

/// Zero-copy `CVPixelBuffer` wrapper for passing live `SCStream` frames across isolation boundaries.
private struct PixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

/// Zero-copy `CMSampleBuffer` wrapper for passing live `SCStream` `.audio` buffers across isolation boundaries.
private struct SampleBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

/// Zero-copy latest raw frame held by the live `SCStream` ring buffer (zero idle `CGImage`/OCR/JPEG work!).
private struct RawBufferedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let logicalBounds: CGRect
    let dHash: UInt64
    let capturedAt: CFAbsoluteTime
    let excludedAppsKey: String
    let rawFrameSeq: UInt64
}

/// Lazily materialized redacted `CGImage`, JPEG, and Vision OCR observations cached per `rawFrameSeq`.
private struct MaterializedFrame: @unchecked Sendable {
    let cgImage: CGImage
    let jpegData: Data?
    let jpegQuality: CGFloat
    let ocrObservations: [VNRecognizedTextObservation]?
    let logicalBounds: CGRect
    let encodedSize: CGSize
    let dHash: UInt64
    let redactedCount: Int
    let capturedAt: CFAbsoluteTime
    let privacyEnabled: Bool
    let excludedAppsKey: String
    let rawFrameSeq: UInt64
}

/// Cached base redacted `CGImage` from the most recent cold/window/Retina capture so `applyMasksAndReencode`
/// can add AX secure-field masks in ~5 ms instead of triggering a ~150 ms double capture.
private struct CachedCaptureImage: @unchecked Sendable {
    let cgImage: CGImage
    let logicalBounds: CGRect
    let encodedSize: CGSize
    let dHash: UInt64
    let redactedCount: Int
    let ocrObservations: [VNRecognizedTextObservation]?
}

/// Nonisolated `SCStreamOutput` bridge receiving GPU-scaled `CVPixelBuffer` frames and optional `.audio` PCM
/// sample buffers on dedicated background queues.
private final class LiveRingStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let onFrame: @Sendable (PixelBufferBox) -> Void
    let onAudio: (@Sendable (SampleBufferBox) -> Void)?
    let onStopped: @Sendable () -> Void

    init(
        onFrame: @escaping @Sendable (PixelBufferBox) -> Void,
        onAudio: (@Sendable (SampleBufferBox) -> Void)? = nil,
        onStopped: @escaping @Sendable () -> Void
    ) {
        self.onFrame = onFrame
        self.onAudio = onAudio
        self.onStopped = onStopped
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        if type == .audio {
            onAudio?(SampleBufferBox(buffer: sampleBuffer))
            return
        }
        guard type == .screen else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame(PixelBufferBox(buffer: pixelBuffer))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStopped()
    }
}

/// Fast multi-monitor ScreenCaptureKit engine with:
/// - Persistent zero-copy `CVPixelBuffer` `SCStream` ring buffer (2 FPS awake idle -> dynamic 12 FPS boost during acting/settle)
/// - Lazy on-demand Privacy Shield redaction + Vision OCR observation reuse + sRGB `1024px / 0.65` JPEG
/// - Crisp 1:1 Retina local crop (`640x640`) on click retries or cursor-aware `"this"` queries
/// - Fast ~5 ms in-memory mask/crosshair overlay (`applyMasksAndReencode`) + zero-IPC ring-buffer `waitForScreenSettle`
public final class ScreenVisionEngine: @unchecked Sendable {
    public static let shared = ScreenVisionEngine()

    private let lock = NSLock()
    private var lastHash: UInt64 = 0

    // Persistent dynamic-FPS zero-copy ring buffer state (2 FPS idle -> 12 FPS acting/settle)
    private let streamQueue = DispatchQueue(label: "com.jarvis.scstream.ring", qos: .userInitiated)
    private let audioStreamQueue = DispatchQueue(label: "com.jarvis.scstream.audio", qos: .utility)
    private let systemAudioBuffer = SystemAudioCircularBuffer()
    private var liveStream: SCStream?
    private var liveOutput: LiveRingStreamOutput?
    private var liveDisplayBounds: CGRect = .zero
    private var livePrivacyEnabled: Bool = true
    private var liveExcludedApps: Set<String> = []
    private var liveExcludedKey: String = ""
    private var liveCaptureSystemAudio: Bool = false
    private var liveAudioBufferSeconds: Int = 90
    private var currentStreamCapturesAudio: Bool = false
    private var isBufferStarting = false
    private var isRetargetingDisplay = false
    private var isActingHighFPS = false
    private var settleHighFPSCount = 0
    private var currentStreamHighFPS = false
    private var latestRaw: RawBufferedFrame?
    private var latestMaterialized: MaterializedFrame?
    private var lastCapturedCache: CachedCaptureImage?
    private var latestRawHash: UInt64 = 0
    private var rawFrameSeq: UInt64 = 0
    private var minValidFrameTime: CFAbsoluteTime = 0
    private var workspaceObservers: [NSObjectProtocol] = []

    /// Invalidate cached ring-buffer frames right after a mutating UI/navigation action so Turn 2+ or `ocr_click`
    /// NEVER reads a stale pre-click screenshot!
    public func invalidateBufferedFrame() {
        lock.withLock {
            latestRaw = nil
            latestMaterialized = nil
            lastCapturedCache = nil
            minValidFrameTime = CFAbsoluteTimeGetCurrent()
        }
    }

    private init() {}

    public func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    // MARK: - Persistent 3 FPS SCStream Ring Buffer (~8 MB RAM while awake -> ~1 ms grab!)

    public func startLiveBuffer(
        privacyShieldEnabled: Bool,
        excludedAppNames: Set<String>,
        captureSystemAudio: Bool = false,
        audioBufferSeconds: Int = 90
    ) {
        guard hasScreenRecordingPermission() else { return }
        let key = excludedAppNames.sorted().joined(separator: ",")
        let clampedAudioSecs = max(30, min(180, audioBufferSeconds))
        if captureSystemAudio {
            systemAudioBuffer.configure(seconds: clampedAudioSecs)
        } else {
            systemAudioBuffer.purge()
        }

        let action: String = lock.withLock {
            livePrivacyEnabled = privacyShieldEnabled
            liveExcludedApps = excludedAppNames
            let audioChanged = (liveCaptureSystemAudio != captureSystemAudio)
            liveCaptureSystemAudio = captureSystemAudio
            liveAudioBufferSeconds = clampedAudioSecs
            if liveStream != nil {
                if audioChanged {
                    return "restart"
                }
                if liveExcludedKey != key {
                    liveExcludedKey = key
                    return "refresh"
                }
                return "noop"
            }
            if isBufferStarting { return "noop" }
            isBufferStarting = true
            liveExcludedKey = key
            return "start"
        }

        if action == "restart" {
            stopLiveBuffer()
            startLiveBuffer(
                privacyShieldEnabled: privacyShieldEnabled,
                excludedAppNames: excludedAppNames,
                captureSystemAudio: captureSystemAudio,
                audioBufferSeconds: clampedAudioSecs
            )
            return
        }
        if action == "refresh" {
            Task.detached(priority: .utility) { [weak self] in
                await self?.refreshLiveFilter()
            }
            return
        }
        guard action == "start" else { return }

        installWorkspaceFilterObserversIfNeeded()

        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.launchLiveStream()
        }
    }

    public func stopLiveBuffer() {
        systemAudioBuffer.purge()
        let streamToStop: SCStream? = lock.withLock {
            let s = liveStream
            liveStream = nil
            liveOutput = nil
            latestRaw = nil
            latestMaterialized = nil
            lastCapturedCache = nil
            latestRawHash = 0
            isBufferStarting = false
            isActingHighFPS = false
            settleHighFPSCount = 0
            currentStreamHighFPS = false
            currentStreamCapturesAudio = false
            return s
        }
        if let s = streamToStop {
            Task.detached(priority: .utility) {
                try? await s.stopCapture()
            }
        }
    }

    /// C9: Read RAM-only 16 kHz mono Int16 Mac system audio circular buffer strictly on explicit user request.
    public func snapshotSystemAudio(lastSeconds: Int? = nil) -> [Int16] {
        systemAudioBuffer.snapshot(lastSeconds: lastSeconds)
    }

    /// C9: Immediately zero & release the RAM-only system audio buffer.
    public func purgeSystemAudioBuffer() {
        systemAudioBuffer.purge()
    }

    /// Dynamically boosts the live `SCStream` from 2 FPS (awake idle) to 12 FPS while Jarvis is `.acting`
    /// so visual settle and Turn 2+ captures see compositor changes with minimal idle battery impact.
    public func setActingHighFPS(_ active: Bool) {
        let shouldUpdate: Bool = lock.withLock {
            isActingHighFPS = active
            let desired = isActingHighFPS || settleHighFPSCount > 0
            return liveStream != nil && desired != currentStreamHighFPS
        }
        if shouldUpdate {
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.applyStreamFrameRateIfNeeded()
            }
        }
    }

    private func beginSettleHighFPS() {
        let shouldUpdate: Bool = lock.withLock {
            settleHighFPSCount += 1
            let desired = isActingHighFPS || settleHighFPSCount > 0
            return liveStream != nil && desired != currentStreamHighFPS
        }
        if shouldUpdate {
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.applyStreamFrameRateIfNeeded()
            }
        }
    }

    private func endSettleHighFPS() {
        let shouldUpdate: Bool = lock.withLock {
            settleHighFPSCount = max(0, settleHighFPSCount - 1)
            let desired = isActingHighFPS || settleHighFPSCount > 0
            return liveStream != nil && desired != currentStreamHighFPS
        }
        if shouldUpdate {
            Task.detached(priority: .utility) { [weak self] in
                await self?.applyStreamFrameRateIfNeeded()
            }
        }
    }

    private static func makeLiveStreamConfiguration(bounds: CGRect, highFPS: Bool, captureAudio: Bool = false) -> SCStreamConfiguration {
        let scale = min(1.0, CGFloat(1280) / max(bounds.width, 1))
        let config = SCStreamConfiguration()
        config.width = max(320, Int((bounds.width * scale).rounded()))
        config.height = max(200, Int((bounds.height * scale).rounded()))
        config.minimumFrameInterval = highFPS ? CMTime(value: 1, timescale: 12) : CMTime(value: 1, timescale: 2)
        config.queueDepth = 3
        config.showsCursor = true
        config.scalesToFit = true
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.capturesAudio = captureAudio
        if captureAudio {
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 16_000
            config.channelCount = 1
        }
        return config
    }

    private func applyStreamFrameRateIfNeeded() async {
        let snap: (stream: SCStream?, bounds: CGRect, desiredHighFPS: Bool, currentHighFPS: Bool, capAudio: Bool) = lock.withLock {
            (liveStream, liveDisplayBounds, isActingHighFPS || settleHighFPSCount > 0, currentStreamHighFPS, currentStreamCapturesAudio)
        }
        guard let stream = snap.stream, !snap.bounds.isEmpty, snap.desiredHighFPS != snap.currentHighFPS else {
            return
        }
        let config = Self.makeLiveStreamConfiguration(bounds: snap.bounds, highFPS: snap.desiredHighFPS, captureAudio: snap.capAudio)
        do {
            try await stream.updateConfiguration(config)
            lock.withLock {
                if self.liveStream === stream {
                    self.currentStreamHighFPS = snap.desiredHighFPS
                }
            }
        } catch {
            // Keep existing FPS if stream stopped mid-update
        }
    }

    private func installWorkspaceFilterObserversIfNeeded() {
        let needInstall = lock.withLock { workspaceObservers.isEmpty }
        guard needInstall else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification
        ]
        var created: [NSObjectProtocol] = []
        for name in names {
            let obs = nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let self else { return }
                let (hasStream, privacyOn, excluded, prevBounds) = self.lock.withLock {
                    (self.liveStream != nil, self.livePrivacyEnabled, self.liveExcludedApps, self.liveDisplayBounds)
                }
                guard hasStream else { return }

                let eventApp = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let appName = eventApp?.localizedName ?? ""
                let bundleID = eventApp?.bundleIdentifier ?? ""
                let isSensitiveApp = PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID)
                    || (privacyOn && PrivacyAppPolicy.isPrivacyBlocked(
                        appName: appName,
                        bundleID: bundleID,
                        userExcludedApps: excluded
                    ))

                var winFrame: CGRect? = nil
                var cursorPt: CGPoint? = nil
                var monitorChanged = false

                if note.name == NSWorkspace.didActivateApplicationNotification {
                    let frontPID = eventApp?.processIdentifier ?? (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
                    let wf = AccessibilityEngine.shared.focusedWindowHint(for: frontPID)?.frame
                    let cp = InputInjector.shared.currentMouseLocation()
                    winFrame = wf
                    cursorPt = cp
                    if !prevBounds.isEmpty {
                        if let wf, wf.width > 0, wf.height > 0 {
                            monitorChanged = !prevBounds.contains(CGPoint(x: wf.midX, y: wf.midY))
                        } else {
                            monitorChanged = !prevBounds.contains(cp)
                        }
                    }
                }

                // B10: Skip expensive SCShareableContent refresh on ordinary same-monitor app switches.
                guard isSensitiveApp || monitorChanged else { return }

                let capturedWinFrame = winFrame
                let capturedCursorPt = cursorPt
                Task.detached(priority: .utility) {
                    await self.refreshLiveFilter(preferredWindowFrame: capturedWinFrame, cursorGlobalPoint: capturedCursorPt)
                }
            }
            created.append(obs)
        }
        lock.withLock {
            if workspaceObservers.isEmpty {
                workspaceObservers = created
            } else {
                for o in created { nc.removeObserver(o) }
            }
        }
    }

    /// Selects the display index containing `windowFrame`'s center (or largest intersection),
    /// falling back to `cursorPoint`, then primary display `0`.
    public static func selectDisplayIndex(
        displayFrames: [CGRect],
        windowFrame: CGRect?,
        cursorPoint: CGPoint?
    ) -> Int {
        guard !displayFrames.isEmpty else { return 0 }
        if let wf = windowFrame, wf.width > 0, wf.height > 0 {
            let center = CGPoint(x: wf.midX, y: wf.midY)
            if let idx = displayFrames.firstIndex(where: { $0.contains(center) }) {
                return idx
            }
            var bestIdx: Int?
            var bestArea: CGFloat = 0
            for (idx, df) in displayFrames.enumerated() {
                let inter = df.intersection(wf)
                if !inter.isNull {
                    let area = inter.width * inter.height
                    if area > bestArea {
                        bestArea = area
                        bestIdx = idx
                    }
                }
            }
            if let bestIdx { return bestIdx }
        }
        if let cursor = cursorPoint, let idx = displayFrames.firstIndex(where: { $0.contains(cursor) }) {
            return idx
        }
        return 0
    }

    /// Selects the best single-window index matching `preferredFrame` (from AX focused window)
    /// and/or `preferredTitle`, instead of blindly picking `.first`.
    public static func pickBestWindowIndex(
        candidates: [(frame: CGRect, title: String)],
        preferredFrame: CGRect?,
        preferredTitle: String?
    ) -> Int? {
        guard !candidates.isEmpty else { return nil }
        let cleanTitle = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        if let pf = preferredFrame, pf.width > 0, pf.height > 0 {
            var bestIdx: Int?
            var bestScore: CGFloat = .greatestFiniteMagnitude
            for (idx, cand) in candidates.enumerated() {
                let f = cand.frame
                let delta = abs(f.minX - pf.minX) + abs(f.minY - pf.minY) + abs(f.width - pf.width) + abs(f.height - pf.height)
                var score = delta
                if !cleanTitle.isEmpty {
                    let ct = cand.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !ct.isEmpty && ct == cleanTitle {
                        score -= 40
                    } else if !ct.isEmpty && (ct.contains(cleanTitle) || cleanTitle.contains(ct)) {
                        score -= 15
                    }
                }
                if delta <= 140 && score < bestScore {
                    bestScore = score
                    bestIdx = idx
                }
            }
            if let bestIdx { return bestIdx }
        }

        if !cleanTitle.isEmpty {
            if let exact = candidates.firstIndex(where: { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == cleanTitle }) {
                return exact
            }
            if let partial = candidates.firstIndex(where: {
                let ct = $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !ct.isEmpty && (ct.contains(cleanTitle) || cleanTitle.contains(ct))
            }) {
                return partial
            }
        }
        return 0
    }

    /// Dynamically retargets the live `SCStream` to whichever display holds the active window / cursor.
    public func retargetLiveDisplayIfNeeded(windowFrame: CGRect? = nil, cursorGlobalPoint: CGPoint? = nil) {
        let targetPoint: CGPoint? = {
            if let wf = windowFrame, wf.width > 0, wf.height > 0 {
                return CGPoint(x: wf.midX, y: wf.midY)
            }
            return cursorGlobalPoint
        }()
        let shouldRetarget: Bool = lock.withLock {
            guard liveStream != nil, !isRetargetingDisplay else { return false }
            guard let pt = targetPoint else { return false }
            if !liveDisplayBounds.isEmpty && liveDisplayBounds.contains(pt) {
                return false
            }
            isRetargetingDisplay = true
            return true
        }
        guard shouldRetarget else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.isRetargetingDisplay = false } }
            await self.refreshLiveFilter(preferredWindowFrame: windowFrame, cursorGlobalPoint: cursorGlobalPoint)
        }
    }

    private func launchLiveStream() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !content.displays.isEmpty else {
                lock.withLock { isBufferStarting = false }
                return
            }
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            let winFrame = AccessibilityEngine.shared.focusedWindowHint(for: frontPID)?.frame
            let cursorPt = InputInjector.shared.currentMouseLocation()
            let displayIdx = Self.selectDisplayIndex(
                displayFrames: content.displays.map(\.frame),
                windowFrame: winFrame,
                cursorPoint: cursorPt
            )
            let display = content.displays[displayIdx]

            let (privacyOn, excluded, highFPS, capAudio, audioSecs) = lock.withLock {
                (livePrivacyEnabled, liveExcludedApps, isActingHighFPS || settleHighFPSCount > 0, liveCaptureSystemAudio, liveAudioBufferSeconds)
            }
            if capAudio {
                systemAudioBuffer.configure(seconds: audioSecs)
            }
            let blockedApps = Self.computeBlockedApplications(
                from: content.applications,
                privacyShieldEnabled: privacyOn,
                excludedAppNames: excluded
            )
            let filter = SCContentFilter(display: display, excludingApplications: blockedApps, exceptingWindows: [])
            let bounds = display.frame
            let config = Self.makeLiveStreamConfiguration(bounds: bounds, highFPS: highFPS, captureAudio: capAudio)

            var audioHandler: (@Sendable (SampleBufferBox) -> Void)? = nil
            if capAudio {
                audioHandler = { [weak self] (sampleBox: SampleBufferBox) in
                    self?.handleLiveAudioSample(sampleBox.buffer)
                }
            }
            let output = LiveRingStreamOutput(
                onFrame: { [weak self] pixelBox in
                    self?.handleLiveStreamFrame(pixelBox)
                },
                onAudio: audioHandler,
                onStopped: { [weak self] in
                    guard let self else { return }
                    self.systemAudioBuffer.purge()
                    self.lock.withLock {
                        self.liveStream = nil
                        self.liveOutput = nil
                        self.latestRaw = nil
                        self.latestMaterialized = nil
                        self.isBufferStarting = false
                        self.currentStreamHighFPS = false
                        self.currentStreamCapturesAudio = false
                    }
                }
            )
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            try stream.addStreamOutput(output, type: SCStreamOutputType.screen, sampleHandlerQueue: streamQueue)
            if capAudio {
                try? stream.addStreamOutput(output, type: SCStreamOutputType.audio, sampleHandlerQueue: audioStreamQueue)
            }
            try await stream.startCapture()

            let needsFPSResync: Bool = lock.withLock {
                liveStream = stream
                liveOutput = output
                liveDisplayBounds = bounds
                currentStreamHighFPS = highFPS
                currentStreamCapturesAudio = capAudio
                isBufferStarting = false
                let desiredNow = isActingHighFPS || settleHighFPSCount > 0
                return desiredNow != highFPS
            }
            if needsFPSResync {
                await applyStreamFrameRateIfNeeded()
            }
        } catch {
            lock.withLock { isBufferStarting = false }
        }
    }

    private func handleLiveAudioSample(_ sampleBuffer: CMSampleBuffer) {
        let pcm16 = Self.extract16kMonoInt16(from: sampleBuffer)
        if !pcm16.isEmpty {
            systemAudioBuffer.append(pcm16)
        }
    }

    /// Downsample an incoming `SCStream` `.audio` `CMSampleBuffer` (Float32 or Int16, mono or multi-channel, any rate)
    /// into compact 16 kHz mono Int16 samples purely in RAM.
    private static func extract16kMonoInt16(from sampleBuffer: CMSampleBuffer) -> [Int16] {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return []
        }
        let asbd = asbdPtr.pointee
        let sampleRate = max(1.0, asbd.mSampleRate)
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return [] }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))

        var blockBuffer: CMBlockBuffer?
        let listSize = MemoryLayout<AudioBufferList>.size + max(0, channels - 1) * MemoryLayout<AudioBuffer>.size
        let rawListPtr = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawListPtr.deallocate() }
        let ablPtr = rawListPtr.assumingMemoryBound(to: AudioBufferList.self)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return [] }

        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !abl.isEmpty, let firstData = abl[0].mData else { return [] }

        // Mix down to mono Float32 first
        var mono = [Float](repeating: 0, count: numFrames)
        if isFloat {
            if isNonInterleaved {
                let activeCh = min(channels, abl.count)
                let invCh = 1.0 / Float(max(1, activeCh))
                for c in 0..<activeCh {
                    guard let ptr = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let avail = min(numFrames, Int(abl[c].mDataByteSize) / MemoryLayout<Float>.size)
                    for i in 0..<avail {
                        mono[i] += ptr[i] * invCh
                    }
                }
            } else {
                let ptr = firstData.assumingMemoryBound(to: Float.self)
                let totalFloats = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
                let availFrames = min(numFrames, totalFloats / channels)
                let invCh = 1.0 / Float(channels)
                for i in 0..<availFrames {
                    var sum: Float = 0
                    let base = i * channels
                    for c in 0..<channels { sum += ptr[base + c] }
                    mono[i] = sum * invCh
                }
            }
        } else if asbd.mBitsPerChannel == 16 {
            let ptr = firstData.assumingMemoryBound(to: Int16.self)
            let totalSamples = Int(abl[0].mDataByteSize) / MemoryLayout<Int16>.size
            let availFrames = min(numFrames, totalSamples / channels)
            let invScale: Float = 1.0 / (32768.0 * Float(channels))
            for i in 0..<availFrames {
                var sum: Float = 0
                let base = i * channels
                for c in 0..<channels { sum += Float(ptr[base + c]) }
                mono[i] = sum * invScale
            }
        } else {
            return []
        }

        // Linear-interpolated resample to 16 kHz Int16
        let ratio = sampleRate / 16_000.0
        let outCount = max(1, Int((Double(numFrames) / ratio).rounded(.down)))
        var out = [Int16](repeating: 0, count: outCount)
        if abs(ratio - 1.0) < 0.01 {
            let n = min(outCount, mono.count)
            for i in 0..<n {
                let clamped = max(-1.0, min(1.0, mono[i]))
                out[i] = Int16(max(-32768.0, min(32767.0, (clamped * 32767.0).rounded())))
            }
        } else {
            let maxIdx = mono.count - 1
            for i in 0..<outCount {
                let srcPos = Double(i) * ratio
                let idx0 = min(maxIdx, Int(srcPos))
                let idx1 = min(maxIdx, idx0 + 1)
                let frac = Float(srcPos - Double(idx0))
                let v = mono[idx0] * (1.0 - frac) + mono[idx1] * frac
                let clamped = max(-1.0, min(1.0, v))
                out[i] = Int16(max(-32768.0, min(32767.0, (clamped * 32767.0).rounded())))
            }
        }
        return out
    }

    private func refreshLiveFilter(preferredWindowFrame: CGRect? = nil, cursorGlobalPoint: CGPoint? = nil) async {
        let (stream, privacyOn, excluded, prevBounds, highFPS, capAudio): (SCStream?, Bool, Set<String>, CGRect, Bool, Bool) = lock.withLock {
            (liveStream, livePrivacyEnabled, liveExcludedApps, liveDisplayBounds, isActingHighFPS || settleHighFPSCount > 0, currentStreamCapturesAudio)
        }
        guard let stream else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              !content.displays.isEmpty else { return }
        let displayIdx = Self.selectDisplayIndex(
            displayFrames: content.displays.map(\.frame),
            windowFrame: preferredWindowFrame,
            cursorPoint: cursorGlobalPoint
        )
        let display = content.displays[displayIdx]
        let blockedApps = Self.computeBlockedApplications(
            from: content.applications,
            privacyShieldEnabled: privacyOn,
            excludedAppNames: excluded
        )
        let filter = SCContentFilter(display: display, excludingApplications: blockedApps, exceptingWindows: [])
        try? await stream.updateContentFilter(filter)
        if display.frame != prevBounds {
            let config = Self.makeLiveStreamConfiguration(bounds: display.frame, highFPS: highFPS, captureAudio: capAudio)
            try? await stream.updateConfiguration(config)
        }
        lock.withLock {
            liveDisplayBounds = display.frame
            latestRaw = nil
            latestMaterialized = nil
            if display.frame != prevBounds {
                latestRawHash = 0
                currentStreamHighFPS = highFPS
            }
        }
    }

    /// Zero-copy ring-buffer ingestion: computes a ~15 µs strided luma dHash directly on `CVPixelBuffer`
    /// with ZERO `CGImage`, ZERO `CGContext`, ZERO Vision OCR, and ZERO JPEG work on idle frames!
    private func handleLiveStreamFrame(_ pixelBox: PixelBufferBox) {
        let hash = Self.computeDHash(pixelBuffer: pixelBox.buffer)
        let capturedAt = CFAbsoluteTimeGetCurrent()

        lock.withLock {
            latestRawHash = hash
            rawFrameSeq &+= 1
            let seq = rawFrameSeq
            guard capturedAt >= minValidFrameTime else { return }
            latestRaw = RawBufferedFrame(
                pixelBuffer: pixelBox.buffer,
                logicalBounds: liveDisplayBounds,
                dHash: hash,
                capturedAt: capturedAt,
                excludedAppsKey: liveExcludedKey,
                rawFrameSeq: seq
            )
        }
    }

    // MARK: - Capture Context (Lazy Zero-Copy Ring-Buffer Fast-Path + 1:1 Retina Crop + Cold Fallback)

    /// Capture either the active display (lazy zero-copy ring-buffer hit when warm!), an active window crop,
    /// OR a crisp 1:1 Retina crop around `retinaCropCenter` (on retries / explicit `zoom` / cursor `"this"` queries).
    public func captureActiveContext(
        preferActiveWindow: Bool = false,
        frontmostPID: pid_t? = nil,
        preferredWindowFrame: CGRect? = nil,
        preferredWindowTitle: String? = nil,
        cursorGlobalPoint: CGPoint? = nil,
        retryClickGlobalPoint: CGPoint? = nil,
        retinaCropCenter: CGPoint? = nil,
        retinaCropSize: CGSize? = nil,
        somBadges: [SoMBadge] = [],
        privacyShieldEnabled: Bool = true,
        excludedAppNames: Set<String> = [],
        secureFieldGlobalRects: [CGRect] = [],
        maxWidth: Int = 1280,
        jpegQuality: CGFloat = 0.65
    ) async throws -> CapturedFrame {
        let clock = ContinuousClock()
        let start = clock.now
        let excludedKey = excludedAppNames.sorted().joined(separator: ",")
        let targetMonitorPoint: CGPoint? = {
            if let wf = preferredWindowFrame, wf.width > 0, wf.height > 0 {
                return CGPoint(x: wf.midX, y: wf.midY)
            }
            return cursorGlobalPoint
        }()

        // Fast-Path: Lazy on-demand materialization from zero-copy CVPixelBuffer ring buffer (reusing cached
        // materialized CGImage/JPEG/OCR observations strictly when `rawFrameSeq` matches and the frame is fresh).
        if !preferActiveWindow, retinaCropCenter == nil {
            let snapshot: (raw: RawBufferedFrame?, mat: MaterializedFrame?, minTime: CFAbsoluteTime) = lock.withLock {
                (latestRaw, latestMaterialized, minValidFrameTime)
            }
            if let raw = snapshot.raw,
               raw.capturedAt >= snapshot.minTime,
               raw.excludedAppsKey == excludedKey,
               !raw.logicalBounds.isEmpty,
               (CFAbsoluteTimeGetCurrent() - raw.capturedAt) < 1.6,
               (targetMonitorPoint == nil || raw.logicalBounds.contains(targetMonitorPoint!)) {

                let matReusable: MaterializedFrame? = {
                    guard let m = snapshot.mat,
                          m.capturedAt >= snapshot.minTime,
                          (CFAbsoluteTimeGetCurrent() - m.capturedAt) < 1.6,
                          m.privacyEnabled == privacyShieldEnabled,
                          m.excludedAppsKey == excludedKey,
                          m.logicalBounds == raw.logicalBounds,
                          m.rawFrameSeq == raw.rawFrameSeq else {
                        return nil
                    }
                    return m
                }()

                let baseImage: CGImage?
                let baseRedactedCount: Int
                let baseEncodedSize: CGSize
                let baseDHash: UInt64
                var cachedJPEG: Data? = nil
                var observations: [VNRecognizedTextObservation]? = nil
                let wasCacheHit: Bool

                if let m = matReusable {
                    baseImage = m.cgImage
                    baseRedactedCount = m.redactedCount
                    baseEncodedSize = m.encodedSize
                    baseDHash = m.dHash
                    if abs(m.jpegQuality - jpegQuality) < 0.01 {
                        cachedJPEG = m.jpegData
                    }
                    observations = m.ocrObservations
                    wasCacheHit = true
                } else {
                    var cgOut: CGImage?
                    if VTCreateCGImageFromCVPixelBuffer(raw.pixelBuffer, options: nil, imageOut: &cgOut) == noErr,
                       let rawCG = cgOut {
                        if privacyShieldEnabled {
                            let res = PrivacyRedactor.redactImageWithObservations(rawCG)
                            baseImage = res.image
                            baseRedactedCount = res.redactedCount
                            observations = res.observations
                        } else {
                            baseImage = rawCG
                            baseRedactedCount = 0
                            observations = nil
                        }
                        baseEncodedSize = CGSize(width: rawCG.width, height: rawCG.height)
                        baseDHash = raw.dHash
                        wasCacheHit = false
                    } else {
                        baseImage = nil
                        baseRedactedCount = 0
                        baseEncodedSize = .zero
                        baseDHash = raw.dHash
                        wasCacheHit = false
                    }
                }

                if let baseCG = baseImage {
                    // Keep the cached ring-buffer image at native 1280px (so OCR & crisp 1280px turns stay sharp),
                    // while downscaling on demand when a routine turn requests a smaller `maxWidth` (e.g. 1024px).
                    let needsDownscale = maxWidth >= 320 && Int(baseEncodedSize.width) > maxWidth
                    let encodeBaseCG = needsDownscale ? Self.downscaleImage(baseCG, maxWidth: maxWidth) : baseCG
                    let targetEncodedSize = needsDownscale
                        ? CGSize(width: encodeBaseCG.width, height: encodeBaseCG.height)
                        : baseEncodedSize

                    let extraBoxes: [CGRect] = privacyShieldEnabled && !secureFieldGlobalRects.isEmpty
                        ? Self.mapGlobalRectsToBottomLeftImagePixels(
                            secureFieldGlobalRects,
                            logicalBounds: raw.logicalBounds,
                            encodedSize: targetEncodedSize
                        )
                        : []

                    var retryMarkerInImage: CGPoint? = nil
                    if let retryPt = retryClickGlobalPoint,
                       raw.logicalBounds.contains(retryPt),
                       raw.logicalBounds.width > 0,
                       raw.logicalBounds.height > 0 {
                        let rx = (retryPt.x - raw.logicalBounds.origin.x) * (targetEncodedSize.width / raw.logicalBounds.width)
                        let ry = (retryPt.y - raw.logicalBounds.origin.y) * (targetEncodedSize.height / raw.logicalBounds.height)
                        retryMarkerInImage = CGPoint(x: rx, y: ry)
                    }

                    let mappedBadges = Self.mapSoMBadgesToImageTopLeft(
                        somBadges,
                        logicalBounds: raw.logicalBounds,
                        encodedSize: targetEncodedSize
                    )
                    let hasOverlays = !extraBoxes.isEmpty || retryMarkerInImage != nil || !mappedBadges.isEmpty
                    let finalRedacted = baseRedactedCount + extraBoxes.count
                    let finalJPEG: Data?

                    if hasOverlays {
                        // Single-pass merged CGContext for privacy masks, Set-of-Mark badges, and retry crosshair
                        let overlaid = Self.renderOverlays(
                            on: encodeBaseCG,
                            blockedRects: extraBoxes,
                            retryCrosshairTopLeft: retryMarkerInImage,
                            somBadgesTopLeft: mappedBadges
                        )
                        finalJPEG = Self.encodeJPEG(overlaid, quality: jpegQuality)
                    } else if needsDownscale {
                        finalJPEG = Self.encodeJPEG(encodeBaseCG, quality: jpegQuality)
                    } else if let hitJPEG = cachedJPEG {
                        finalJPEG = hitJPEG
                    } else {
                        let freshJPEG = Self.encodeJPEG(baseCG, quality: jpegQuality)
                        cachedJPEG = freshJPEG
                        finalJPEG = freshJPEG
                    }

                    if let finalJPEG {
                        if !wasCacheHit || (!hasOverlays && !needsDownscale && matReusable?.jpegData == nil) {
                            let mat = MaterializedFrame(
                                cgImage: baseCG,
                                jpegData: cachedJPEG,
                                jpegQuality: jpegQuality,
                                ocrObservations: observations,
                                logicalBounds: raw.logicalBounds,
                                encodedSize: baseEncodedSize,
                                dHash: baseDHash,
                                redactedCount: baseRedactedCount,
                                capturedAt: raw.capturedAt,
                                privacyEnabled: privacyShieldEnabled,
                                excludedAppsKey: raw.excludedAppsKey,
                                rawFrameSeq: raw.rawFrameSeq
                            )
                            lock.withLock {
                                if mat.capturedAt >= minValidFrameTime {
                                    latestMaterialized = mat
                                }
                            }
                        }

                        var cursorInImage: CGPoint? = nil
                        if let cursor = cursorGlobalPoint,
                           raw.logicalBounds.contains(cursor),
                           raw.logicalBounds.width > 0,
                           raw.logicalBounds.height > 0 {
                            let ix = (cursor.x - raw.logicalBounds.origin.x) * (targetEncodedSize.width / raw.logicalBounds.width)
                            let iy = (cursor.y - raw.logicalBounds.origin.y) * (targetEncodedSize.height / raw.logicalBounds.height)
                            cursorInImage = CGPoint(x: ix, y: iy)
                        }

                        lock.withLock { lastHash = baseDHash }
                        let elapsed = start.duration(to: clock.now)
                        let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
                        return CapturedFrame(
                            jpegData: finalJPEG,
                            logicalBounds: raw.logicalBounds,
                            encodedSize: targetEncodedSize,
                            dHash: baseDHash,
                            captureMs: ms,
                            isWindowCrop: false,
                            redactedCount: finalRedacted,
                            cursorInImage: cursorInImage,
                            retryMarkerInImage: retryMarkerInImage
                        )
                    }
                }
            }
        }

        // Standard / Active-Window / 1:1 Retina Crop / Monitor-2 capture path
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw VisionError.noDisplay
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let blockedApps = Self.computeBlockedApplications(
            from: content.applications,
            privacyShieldEnabled: privacyShieldEnabled,
            excludedAppNames: excludedAppNames
        )
        let blockedWindows = Self.computeBlockedWindows(
            from: content.windows,
            privacyShieldEnabled: privacyShieldEnabled,
            excludedAppNames: excludedAppNames
        )
        let blockedWindowIDs = Set(blockedWindows.map(\.windowID))

        var selectedFilter: SCContentFilter?
        var logicalBounds: CGRect = .zero
        var isWindowCrop = false
        var isSingleWindowCapture = false
        var sourceRectInDisplay: CGRect? = nil

        // Crisp 1:1 Retina local crop (default 640x640, or custom `zoom` width/height) when explicitly requested
        if let center = retinaCropCenter {
            let targetDisplay = content.displays.first(where: { $0.frame.contains(center) }) ?? content.displays[0]
            let df = targetDisplay.frame
            let reqW = retinaCropSize.map { min(max($0.width, 200), 1200) } ?? 640.0
            let reqH = retinaCropSize.map { min(max($0.height, 160), 900) } ?? 640.0
            let cropW = min(reqW, df.width)
            let cropH = min(reqH, df.height)
            let originX = min(max(df.minX, center.x - cropW / 2.0), df.maxX - cropW)
            let originY = min(max(df.minY, center.y - cropH / 2.0), df.maxY - cropH)
            let globalCrop = CGRect(x: originX, y: originY, width: cropW, height: cropH)
            selectedFilter = SCContentFilter(display: targetDisplay, excludingApplications: blockedApps, exceptingWindows: [])
            logicalBounds = globalCrop
            sourceRectInDisplay = CGRect(
                x: globalCrop.origin.x - df.origin.x,
                y: globalCrop.origin.y - df.origin.y,
                width: globalCrop.width,
                height: globalCrop.height
            )
            isWindowCrop = true
        }

        if selectedFilter == nil, preferActiveWindow, let pid = frontmostPID, pid != selfPID {
            let candidates = content.windows.filter { win in
                win.owningApplication?.processID == pid &&
                win.isOnScreen &&
                win.windowLayer == 0 &&
                win.frame.width >= 260 &&
                win.frame.height >= 180 &&
                !blockedWindowIDs.contains(win.windowID)
            }
            let winPairs = candidates.map { (frame: $0.frame, title: $0.title ?? "") }
            if let pickedIdx = Self.pickBestWindowIndex(
                candidates: winPairs,
                preferredFrame: preferredWindowFrame,
                preferredTitle: preferredWindowTitle
            ) {
                let targetWin = candidates[pickedIdx]
                let appName = targetWin.owningApplication?.applicationName ?? ""
                let bundleID = targetWin.owningApplication?.bundleIdentifier ?? ""
                if !(privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames)) {
                    selectedFilter = SCContentFilter(desktopIndependentWindow: targetWin)
                    logicalBounds = targetWin.frame
                    isWindowCrop = true
                    isSingleWindowCapture = true
                }
            }
        }

        if selectedFilter == nil {
            let displayIdx = Self.selectDisplayIndex(
                displayFrames: content.displays.map(\.frame),
                windowFrame: preferredWindowFrame,
                cursorPoint: cursorGlobalPoint
            )
            let targetDisplay = content.displays[displayIdx]
            selectedFilter = SCContentFilter(display: targetDisplay, excludingApplications: blockedApps, exceptingWindows: [])
            logicalBounds = targetDisplay.frame
            isWindowCrop = false
            retargetLiveDisplayIfNeeded(windowFrame: preferredWindowFrame, cursorGlobalPoint: cursorGlobalPoint)
        }

        guard let filter = selectedFilter else {
            throw VisionError.noDisplay
        }

        let config = SCStreamConfiguration()
        if let srcRect = sourceRectInDisplay {
            // Crisp 1:1 pixel density on local Retina crop
            config.sourceRect = srcRect
            config.width = max(320, Int(srcRect.width.rounded()))
            config.height = max(240, Int(srcRect.height.rounded()))
        } else {
            let scale = min(1.0, CGFloat(maxWidth) / max(logicalBounds.width, 1))
            config.width = max(320, Int((logicalBounds.width * scale).rounded()))
            config.height = max(200, Int((logicalBounds.height * scale).rounded()))
        }
        if isSingleWindowCapture {
            if #available(macOS 14.2, *) {
                config.ignoreShadowsSingleWindow = true
            }
        }
        config.showsCursor = true
        config.scalesToFit = true
        config.colorSpaceName = CGColorSpace.sRGB

        var cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let encodedSize = CGSize(width: cgImage.width, height: cgImage.height)

        var baseRedactedCount = 0
        var coldObservations: [VNRecognizedTextObservation]? = nil
        if privacyShieldEnabled {
            let redacted = PrivacyRedactor.redactImageWithObservations(cgImage)
            cgImage = redacted.image
            baseRedactedCount = redacted.redactedCount
            coldObservations = redacted.observations
        }
        let baseRedactedImage = cgImage
        let hash = Self.computeDHash(baseRedactedImage)

        let extraBoxes: [CGRect] = privacyShieldEnabled && !secureFieldGlobalRects.isEmpty
            ? Self.mapGlobalRectsToBottomLeftImagePixels(
                secureFieldGlobalRects,
                logicalBounds: logicalBounds,
                encodedSize: encodedSize
            )
            : []

        var retryMarkerInImage: CGPoint? = nil
        if let retryPt = retryClickGlobalPoint, logicalBounds.contains(retryPt), logicalBounds.width > 0, logicalBounds.height > 0 {
            let rx = (retryPt.x - logicalBounds.origin.x) * (encodedSize.width / logicalBounds.width)
            let ry = (retryPt.y - logicalBounds.origin.y) * (encodedSize.height / logicalBounds.height)
            retryMarkerInImage = CGPoint(x: rx, y: ry)
        }

        let mappedBadges = Self.mapSoMBadgesToImageTopLeft(
            somBadges,
            logicalBounds: logicalBounds,
            encodedSize: encodedSize
        )
        let finalImage: CGImage
        if !extraBoxes.isEmpty || retryMarkerInImage != nil || !mappedBadges.isEmpty {
            finalImage = Self.renderOverlays(
                on: baseRedactedImage,
                blockedRects: extraBoxes,
                retryCrosshairTopLeft: retryMarkerInImage,
                somBadgesTopLeft: mappedBadges
            )
        } else {
            finalImage = baseRedactedImage
        }
        let redactedCount = baseRedactedCount + extraBoxes.count

        guard let jpeg = Self.encodeJPEG(finalImage, quality: jpegQuality) else {
            throw VisionError.encodeFailed
        }

        lock.withLock {
            lastHash = hash
            lastCapturedCache = CachedCaptureImage(
                cgImage: baseRedactedImage,
                logicalBounds: logicalBounds,
                encodedSize: encodedSize,
                dHash: hash,
                redactedCount: baseRedactedCount,
                ocrObservations: coldObservations
            )
        }

        var cursorInImage: CGPoint? = nil
        if let cursor = cursorGlobalPoint, logicalBounds.contains(cursor), logicalBounds.width > 0, logicalBounds.height > 0 {
            let ix = (cursor.x - logicalBounds.origin.x) * (encodedSize.width / logicalBounds.width)
            let iy = (cursor.y - logicalBounds.origin.y) * (encodedSize.height / logicalBounds.height)
            cursorInImage = CGPoint(x: ix, y: iy)
        }

        let elapsed = start.duration(to: clock.now)
        let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)

        return CapturedFrame(
            jpegData: jpeg,
            logicalBounds: logicalBounds,
            encodedSize: encodedSize,
            dHash: hash,
            captureMs: ms,
            isWindowCrop: isWindowCrop,
            redactedCount: redactedCount,
            cursorInImage: cursorInImage,
            retryMarkerInImage: retryMarkerInImage
        )
    }

    /// Fast ~5 ms post-capture privacy-mask + Set-of-Mark badges + optional crosshair overlay directly on the cached redacted `CGImage`
    /// (eliminates ~150 ms double `SCScreenshotManager` capture when parallel AX discovers password/secure fields or SoM targets).
    public func applyMasksAndReencode(
        to frame: CapturedFrame,
        secureFieldGlobalRects: [CGRect],
        retryClickGlobalPoint: CGPoint? = nil,
        somBadges: [SoMBadge] = [],
        jpegQuality: CGFloat = 0.65
    ) -> CapturedFrame? {
        let extraBoxes = Self.mapGlobalRectsToBottomLeftImagePixels(
            secureFieldGlobalRects,
            logicalBounds: frame.logicalBounds,
            encodedSize: frame.encodedSize
        )
        let mappedBadges = Self.mapSoMBadgesToImageTopLeft(
            somBadges,
            logicalBounds: frame.logicalBounds,
            encodedSize: frame.encodedSize
        )
        var retryMarker = frame.retryMarkerInImage
        if let retryPt = retryClickGlobalPoint,
           frame.logicalBounds.contains(retryPt),
           frame.logicalBounds.width > 0,
           frame.logicalBounds.height > 0 {
            let rx = (retryPt.x - frame.logicalBounds.origin.x) * (frame.encodedSize.width / frame.logicalBounds.width)
            let ry = (retryPt.y - frame.logicalBounds.origin.y) * (frame.encodedSize.height / frame.logicalBounds.height)
            retryMarker = CGPoint(x: rx, y: ry)
        }
        guard !extraBoxes.isEmpty || !mappedBadges.isEmpty || (retryClickGlobalPoint != nil && retryMarker != nil) else {
            return frame
        }

        let cached: (cgImage: CGImage, baseRedactedCount: Int)? = lock.withLock {
            if let m = latestMaterialized,
               m.dHash == frame.dHash,
               m.logicalBounds == frame.logicalBounds,
               m.encodedSize.width >= frame.encodedSize.width {
                return (m.cgImage, m.redactedCount)
            }
            if let c = lastCapturedCache,
               c.dHash == frame.dHash,
               c.logicalBounds == frame.logicalBounds,
               c.encodedSize.width >= frame.encodedSize.width {
                return (c.cgImage, c.redactedCount)
            }
            return nil
        }
        guard let cached else { return nil }
        let matchedBase = (CGFloat(cached.cgImage.width) > frame.encodedSize.width + 0.5)
            ? Self.downscaleImage(cached.cgImage, maxWidth: Int(frame.encodedSize.width.rounded()))
            : cached.cgImage

        let overlaid = Self.renderOverlays(
            on: matchedBase,
            blockedRects: extraBoxes,
            retryCrosshairTopLeft: retryMarker,
            somBadgesTopLeft: mappedBadges
        )
        guard let jpeg = Self.encodeJPEG(overlaid, quality: jpegQuality) else {
            return nil
        }
        return CapturedFrame(
            jpegData: jpeg,
            logicalBounds: frame.logicalBounds,
            encodedSize: frame.encodedSize,
            dHash: frame.dHash,
            captureMs: frame.captureMs,
            isWindowCrop: frame.isWindowCrop,
            redactedCount: max(frame.redactedCount, cached.baseRedactedCount + extraBoxes.count),
            cursorInImage: frame.cursorInImage,
            retryMarkerInImage: retryMarker
        )
    }

    /// Frame-sequence-aware screen visual-settle wait:
    /// - Dynamically boosts live ring-buffer FPS to 12 FPS strictly during settle wait, then restores 2 FPS idle
    /// - Only watches the live ring buffer when target display matches `liveDisplayBounds`
    /// - Caps settle wait cleanly when live video / CSS animations keep changing every frame
    public func waitForScreenSettle(
        windowFrame: CGRect? = nil,
        cursorGlobalPoint: CGPoint? = nil,
        preActionHash: UInt64? = nil,
        initialDelayMs: UInt64 = 180,
        pollIntervalMs: UInt64 = 80,
        maxWaitMs: UInt64 = 1500,
        idleSettleMs: UInt64 = 160
    ) async {
        let targetPoint: CGPoint? = {
            if let wf = windowFrame, wf.width > 0, wf.height > 0 {
                return CGPoint(x: wf.midX, y: wf.midY)
            }
            return cursorGlobalPoint
        }()
        let initial: (hasRing: Bool, bounds: CGRect, rawHash: UInt64, seq: UInt64) = lock.withLock {
            (liveStream != nil, liveDisplayBounds, latestRawHash, rawFrameSeq)
        }
        let ringMatchesDisplay = initial.hasRing
            && !initial.bounds.isEmpty
            && (targetPoint == nil || initial.bounds.contains(targetPoint!))

        if ringMatchesDisplay {
            beginSettleHighFPS()
            defer { endSettleHighFPS() }

            let effectivePollMs = min(pollIntervalMs, 50)
            let baselineHash = (preActionHash != nil && preActionHash != 0) ? preActionHash! : initial.rawHash
            var lastSeq = initial.seq
            var elapsed: UInt64 = 0
            var idleMs: UInt64 = 0
            let alreadyChanged = baselineHash != 0 && initial.rawHash != 0 && (initial.rawHash ^ baselineHash).nonzeroBitCount > 2
            var sawChange = alreadyChanged
            var stableHash: UInt64 = alreadyChanged ? initial.rawHash : baselineHash
            var consecutiveStableFrames = 0
            var continuousMotionFrames = 0

            while elapsed < maxWaitMs && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: effectivePollMs * 1_000_000)
                elapsed += effectivePollMs
                let snap: (hash: UInt64, seq: UInt64) = lock.withLock { (latestRawHash, rawFrameSeq) }
                // Only advance stability counter when an ACTUAL new compositor frame arrived
                guard snap.seq != lastSeq else {
                    idleMs += effectivePollMs
                    if sawChange && idleMs >= idleSettleMs { return }
                    if !sawChange && elapsed >= 650 { return }
                    continue
                }
                idleMs = 0
                lastSeq = snap.seq
                if !sawChange {
                    if baselineHash != 0 && (snap.hash ^ baselineHash).nonzeroBitCount > 2 {
                        sawChange = true
                        stableHash = snap.hash
                        consecutiveStableFrames = 0
                        continuousMotionFrames = 0
                    } else if elapsed >= 650 {
                        return
                    }
                } else {
                    if (snap.hash ^ stableHash).nonzeroBitCount <= 2 {
                        consecutiveStableFrames += 1
                        if consecutiveStableFrames >= 1 {
                            return
                        }
                    } else {
                        stableHash = snap.hash
                        consecutiveStableFrames = 0
                        continuousMotionFrames += 1
                        // Cap cleanly when live video / animations mutate every compositor frame
                        if continuousMotionFrames >= 4 {
                            return
                        }
                    }
                }
            }
            return
        }

        if initial.hasRing && !ringMatchesDisplay {
            retargetLiveDisplayIfNeeded(windowFrame: windowFrame, cursorGlobalPoint: cursorGlobalPoint)
        }

        // Cold fallback when ring buffer is inactive or tracking another monitor
        try? await Task.sleep(nanoseconds: max(initialDelayMs, 260) * 1_000_000)
        guard !Task.isCancelled else { return }

        var elapsed = max(initialDelayMs, 260)
        var prevHash: UInt64? = await quickDisplayHash(windowFrame: windowFrame, cursorGlobalPoint: cursorGlobalPoint)
        var changingPolls = 0
        while elapsed + 220 <= maxWaitMs && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 220_000_000)
            elapsed += 220
            let currHash = await quickDisplayHash(windowFrame: windowFrame, cursorGlobalPoint: cursorGlobalPoint)
            if let p = prevHash, let c = currHash {
                if (p ^ c).nonzeroBitCount <= 2 {
                    return
                }
                changingPolls += 1
                if changingPolls >= 3 {
                    return
                }
            }
            prevHash = currHash
        }
    }

    /// Brief post-scroll settle wait so macOS smooth-scroll momentum finishes before grabbing a screenshot
    /// (does NOT require seeing a new change first, so already-still screens return quickly).
    public func waitForScrollSettle(
        windowFrame: CGRect? = nil,
        cursorGlobalPoint: CGPoint? = nil,
        maxWaitMs: UInt64 = 380
    ) async {
        let targetPoint: CGPoint? = {
            if let wf = windowFrame, wf.width > 0, wf.height > 0 {
                return CGPoint(x: wf.midX, y: wf.midY)
            }
            return cursorGlobalPoint
        }()
        let initial: (hasRing: Bool, bounds: CGRect) = lock.withLock {
            (liveStream != nil, liveDisplayBounds)
        }
        let ringMatches = initial.hasRing
            && !initial.bounds.isEmpty
            && (targetPoint == nil || initial.bounds.contains(targetPoint!))

        guard ringMatches else {
            try? await Task.sleep(nanoseconds: min(140, maxWaitMs) * 1_000_000)
            return
        }

        beginSettleHighFPS()
        defer { endSettleHighFPS() }

        let initialDelay: UInt64 = min(100, maxWaitMs)
        try? await Task.sleep(nanoseconds: initialDelay * 1_000_000)
        guard !Task.isCancelled else { return }

        var elapsed = initialDelay
        var snap: (hash: UInt64, seq: UInt64) = lock.withLock { (latestRawHash, rawFrameSeq) }
        var lastSeq = snap.seq
        var stableHash = snap.hash
        var idleMs: UInt64 = 0
        let pollMs: UInt64 = 50

        while elapsed < maxWaitMs && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: pollMs * 1_000_000)
            elapsed += pollMs
            snap = lock.withLock { (latestRawHash, rawFrameSeq) }
            if snap.seq == lastSeq {
                // ScreenCaptureKit stops delivering frames once the display stops scrolling
                idleMs += pollMs
                if idleMs >= 140 {
                    return
                }
                continue
            }
            idleMs = 0
            lastSeq = snap.seq
            if stableHash != 0 && (snap.hash ^ stableHash).nonzeroBitCount <= 2 {
                return
            }
            stableHash = snap.hash
        }
    }

    /// Returns global top-left logical OCR text-line boxes for `frame` by reusing cached Vision observations
    /// (~0.2 ms when Privacy Shield already ran OCR on that exact frame, or one fast ANE pass otherwise).
    /// Returns `[]` if the cached image no longer matches `frame` (never snaps against a mismatched live frame).
    public func textLineRects(for frame: CapturedFrame, privacyShieldEnabled: Bool = true) -> [OCRHit] {
        guard frame.logicalBounds.width > 0, frame.logicalBounds.height > 0 else { return [] }
        let matched: (cgImage: CGImage, observations: [VNRecognizedTextObservation]?)? = lock.withLock {
            if let m = latestMaterialized,
               m.dHash == frame.dHash,
               m.logicalBounds == frame.logicalBounds {
                return (m.cgImage, m.ocrObservations)
            }
            if let c = lastCapturedCache,
               c.dHash == frame.dHash,
               c.logicalBounds == frame.logicalBounds {
                return (c.cgImage, c.ocrObservations)
            }
            return nil
        }
        guard let matched else { return [] }

        let observations: [VNRecognizedTextObservation]
        if let cachedObs = matched.observations {
            observations = cachedObs
        } else {
            var fresh: [VNRecognizedTextObservation] = []
            let req = VNRecognizeTextRequest { request, _ in
                if let results = request.results as? [VNRecognizedTextObservation] {
                    fresh = results
                }
            }
            req.recognitionLevel = .fast
            req.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: matched.cgImage, options: [:])
            try? handler.perform([req])
            observations = fresh
        }
        guard !observations.isEmpty else { return [] }

        var hits: [OCRHit] = []
        hits.reserveCapacity(observations.count)
        let bounds = frame.logicalBounds
        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if privacyShieldEnabled && PrivacyRedactor.containsSecret(text) { continue }
            let bb = obs.boundingBox
            let x = bounds.origin.x + bb.origin.x * bounds.width
            let y = bounds.origin.y + (1.0 - bb.origin.y - bb.height) * bounds.height
            let w = bb.width * bounds.width
            let h = bb.height * bounds.height
            guard w >= 6, h >= 6 else { continue }
            let rect = CGRect(x: x, y: y, width: w, height: h)
            hits.append(OCRHit(text: text, center: CGPoint(x: rect.midX, y: rect.midY), frame: rect, confidence: top.confidence))
        }
        return hits
    }

    private static func downscaleImage(_ image: CGImage, maxWidth: Int) -> CGImage {
        guard maxWidth >= 320, image.width > maxWidth else { return image }
        let scale = CGFloat(maxWidth) / CGFloat(image.width)
        let newW = max(320, Int((CGFloat(image.width) * scale).rounded()))
        let newH = max(200, Int((CGFloat(image.height) * scale).rounded()))
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let fallbackCS = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) ?? CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackCS,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let ctx else { return image }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }

    public func currentRingHash() -> UInt64 {
        lock.withLock { latestRawHash }
    }

    private func quickDisplayHash(windowFrame: CGRect? = nil, cursorGlobalPoint: CGPoint?) async -> UInt64? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              !content.displays.isEmpty else { return nil }
        let displayIdx = Self.selectDisplayIndex(
            displayFrames: content.displays.map(\.frame),
            windowFrame: windowFrame,
            cursorPoint: cursorGlobalPoint
        )
        let display = content.displays[displayIdx]
        let selfOnly = Self.computeBlockedApplications(
            from: content.applications,
            privacyShieldEnabled: false,
            excludedAppNames: []
        )
        let filter = SCContentFilter(display: display, excludingApplications: selfOnly, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 160
        config.height = 100
        config.showsCursor = false
        guard let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
            return nil
        }
        return Self.computeDHash(img)
    }

    /// Application-level exclusion guarantees ALL current and future windows of Jarvis itself
    /// (including dynamically shown/hidden StatusPill, HUD overlay, Notch Bar) and Privacy Shield apps
    /// are NEVER captured in live `SCStream` frames or screenshots!
    public static func computeBlockedApplications(
        from applications: [SCRunningApplication],
        privacyShieldEnabled: Bool,
        excludedAppNames: Set<String>
    ) -> [SCRunningApplication] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return applications.filter { app in
            if app.processID == selfPID { return true }
            if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: app.bundleIdentifier) { return true }
            if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(
                appName: app.applicationName,
                bundleID: app.bundleIdentifier,
                userExcludedApps: excludedAppNames
            ) {
                return true
            }
            return false
        }
    }

    private static func computeBlockedWindows(
        from windows: [SCWindow],
        privacyShieldEnabled: Bool,
        excludedAppNames: Set<String>
    ) -> [SCWindow] {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return windows.filter { win in
            if win.owningApplication?.processID == selfPID { return true }
            let appName = win.owningApplication?.applicationName ?? ""
            let bundleID = win.owningApplication?.bundleIdentifier ?? ""
            if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) { return true }
            if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames) {
                return true
            }
            return false
        }
    }

    private struct MappedSoMBadge {
        let id: Int
        let topLeftOrigin: CGPoint
    }

    private static func mapSoMBadgesToImageTopLeft(
        _ badges: [SoMBadge],
        logicalBounds: CGRect,
        encodedSize: CGSize
    ) -> [MappedSoMBadge] {
        guard !badges.isEmpty, logicalBounds.width > 0, logicalBounds.height > 0, encodedSize.width > 0, encodedSize.height > 0 else {
            return []
        }
        let sx = encodedSize.width / logicalBounds.width
        let sy = encodedSize.height / logicalBounds.height
        var placed: [CGPoint] = []
        var result: [MappedSoMBadge] = []
        result.reserveCapacity(min(30, badges.count))

        for b in badges {
            guard result.count < 30 else { break }
            let center = CGPoint(x: b.logicalRect.midX, y: b.logicalRect.midY)
            guard logicalBounds.contains(center) else { continue }
            let px = min(max(2, (b.logicalRect.minX - logicalBounds.origin.x) * sx), encodedSize.width - 24)
            let py = min(max(2, (b.logicalRect.minY - logicalBounds.origin.y) * sy), encodedSize.height - 16)
            let pt = CGPoint(x: px, y: py)
            // Keep badges clean and non-overlapping so UI text stays completely readable
            if placed.contains(where: { abs($0.x - pt.x) < 22 && abs($0.y - pt.y) < 15 }) {
                continue
            }
            placed.append(pt)
            result.append(MappedSoMBadge(id: b.id, topLeftOrigin: pt))
        }
        return result
    }

    /// Single `CGContext` pass drawing opaque privacy-redaction rectangles (bottom-left pixel coords),
    /// crisp Set-of-Mark numbered badges `[id]` (top-left pixel coords), and an optional red retry crosshair.
    private static func renderOverlays(
        on image: CGImage,
        blockedRects: [CGRect],
        retryCrosshairTopLeft pt: CGPoint?,
        somBadgesTopLeft badges: [MappedSoMBadge] = []
    ) -> CGImage {
        guard !blockedRects.isEmpty || pt != nil || !badges.isEmpty else { return image }
        let w = image.width
        let h = image.height
        let preferredCS = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let fallbackCS = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredCS,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) ?? CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackCS,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        guard let ctx else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        if !blockedRects.isEmpty {
            ctx.setFillColor(CGColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1.0))
            for box in blockedRects {
                ctx.fill(box)
            }
        }
        if !badges.isEmpty {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 10.0, nil)
            let whiteColor = CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            let pillFill = CGColor(red: 0.06, green: 0.08, blue: 0.14, alpha: 0.84)
            let pillStroke = CGColor(red: 0.39, green: 0.70, blue: 1.0, alpha: 0.92)
            let textAttrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): whiteColor
            ]
            for badge in badges {
                let text = "\(badge.id)"
                let attrStr = NSAttributedString(string: text, attributes: textAttrs)
                let line = CTLineCreateWithAttributedString(attrStr)
                let textBounds = CTLineGetBoundsWithOptions(line, [])
                let pillW = max(16.0, ceil(textBounds.width) + 8.0)
                let pillH: CGFloat = 14.0
                let blX = min(max(1.0, badge.topLeftOrigin.x), CGFloat(w) - pillW - 1.0)
                let blY = min(max(1.0, CGFloat(h) - badge.topLeftOrigin.y - pillH), CGFloat(h) - pillH - 1.0)
                let pillRect = CGRect(x: blX, y: blY, width: pillW, height: pillH)
                let path = CGPath(roundedRect: pillRect, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
                ctx.saveGState()
                ctx.addPath(path)
                ctx.setFillColor(pillFill)
                ctx.fillPath()
                ctx.addPath(path)
                ctx.setStrokeColor(pillStroke)
                ctx.setLineWidth(1.0)
                ctx.strokePath()
                ctx.textMatrix = .identity
                let tx = pillRect.minX + (pillW - textBounds.width) * 0.5 - textBounds.minX
                let ty = pillRect.minY + (pillH - textBounds.height) * 0.5 - textBounds.minY + 0.5
                ctx.textPosition = CGPoint(x: tx, y: ty)
                CTLineDraw(line, ctx)
                ctx.restoreGState()
            }
        }
        if let pt {
            let cx = pt.x
            let cy = CGFloat(h) - pt.y
            ctx.setStrokeColor(CGColor(red: 1.0, green: 0.18, blue: 0.18, alpha: 0.95))
            ctx.setLineWidth(2.5)
            ctx.strokeEllipse(in: CGRect(x: cx - 14, y: cy - 14, width: 28, height: 28))
            ctx.move(to: CGPoint(x: cx - 20, y: cy))
            ctx.addLine(to: CGPoint(x: cx + 20, y: cy))
            ctx.move(to: CGPoint(x: cx, y: cy - 20))
            ctx.addLine(to: CGPoint(x: cx, y: cy + 20))
            ctx.strokePath()
        }
        return ctx.makeImage() ?? image
    }

    /// Backwards-compatible helper capturing the active display.
    public func captureMainDisplay(maxWidth: Int = 1280, jpegQuality: CGFloat = 0.65) async throws -> CapturedFrame {
        try await captureActiveContext(preferActiveWindow: false, maxWidth: maxWidth, jpegQuality: jpegQuality)
    }

    public func hammingDistanceFromLast(_ newHash: UInt64) -> Int {
        let prev = lock.withLock { lastHash }
        return (prev ^ newHash).nonzeroBitCount
    }

    /// Single-pass on-device Apple Neural Engine OCR (~0.2 ms when reusing cached Vision observations from the latest
    /// materialized ring-buffer frame; ~20–35 ms on lazy ring OCR), matching exact substrings nearest to `cursor`
    /// and automatically falling back to full-res `.accurate` OCR on miss!
    public func findTextOnScreen(
        _ query: String,
        nearPoint cursor: CGPoint? = nil,
        windowFrame: CGRect? = nil,
        privacyShieldEnabled: Bool = true,
        excludedAppNames: Set<String> = []
    ) async throws -> OCRHit? {
        let excludedKey = excludedAppNames.sorted().joined(separator: ",")
        let targetMonitorPoint: CGPoint? = {
            if let wf = windowFrame, wf.width > 0, wf.height > 0 {
                return CGPoint(x: wf.midX, y: wf.midY)
            }
            return cursor
        }()
        let snap: (raw: RawBufferedFrame?, mat: MaterializedFrame?, minTime: CFAbsoluteTime, rawSeq: UInt64) = lock.withLock {
            (latestRaw, latestMaterialized, minValidFrameTime, rawFrameSeq)
        }
        let now = CFAbsoluteTimeGetCurrent()
        var triedFastRing = false

        if let m = snap.mat,
           m.capturedAt >= snap.minTime,
           m.rawFrameSeq == snap.rawSeq,
           m.privacyEnabled == privacyShieldEnabled,
           m.excludedAppsKey == excludedKey,
           (now - m.capturedAt) < 0.8,
           (targetMonitorPoint == nil || m.logicalBounds.contains(targetMonitorPoint!)) {
            triedFastRing = true
            if let cachedObs = m.ocrObservations {
                if let hit = PrivacyRedactor.searchObservations(
                    cachedObs,
                    query: query,
                    logicalBounds: m.logicalBounds,
                    privacyShieldEnabled: privacyShieldEnabled,
                    nearPoint: cursor
                ) {
                    return hit
                }
            } else if let hit = try PrivacyRedactor.findNonSecretText(
                query,
                in: m.cgImage,
                logicalBounds: m.logicalBounds,
                privacyShieldEnabled: privacyShieldEnabled,
                nearPoint: cursor,
                recognitionLevel: .fast
            ) {
                return hit
            }
        } else if let raw = snap.raw,
                  raw.capturedAt >= snap.minTime,
                  raw.excludedAppsKey == excludedKey,
                  !raw.logicalBounds.isEmpty,
                  (now - raw.capturedAt) < 0.8,
                  (targetMonitorPoint == nil || raw.logicalBounds.contains(targetMonitorPoint!)) {
            var cgOut: CGImage?
            if VTCreateCGImageFromCVPixelBuffer(raw.pixelBuffer, options: nil, imageOut: &cgOut) == noErr,
               let rawCG = cgOut {
                triedFastRing = true
                if let hit = try PrivacyRedactor.findNonSecretText(
                    query,
                    in: rawCG,
                    logicalBounds: raw.logicalBounds,
                    privacyShieldEnabled: privacyShieldEnabled,
                    nearPoint: cursor,
                    recognitionLevel: .fast
                ) {
                    return hit
                }
            }
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else { return nil }
        let displayIdx = Self.selectDisplayIndex(
            displayFrames: content.displays.map(\.frame),
            windowFrame: windowFrame,
            cursorPoint: cursor
        )
        let display = content.displays[displayIdx]
        let blockedApps = Self.computeBlockedApplications(
            from: content.applications,
            privacyShieldEnabled: privacyShieldEnabled,
            excludedAppNames: excludedAppNames
        )
        let bounds = display.frame
        let filter = SCContentFilter(display: display, excludingApplications: blockedApps, exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = Int(bounds.width)
        config.height = Int(bounds.height)
        config.showsCursor = false
        config.colorSpaceName = CGColorSpace.sRGB

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        if !triedFastRing {
            if let fastHit = try PrivacyRedactor.findNonSecretText(
                query,
                in: cgImage,
                logicalBounds: bounds,
                privacyShieldEnabled: privacyShieldEnabled,
                nearPoint: cursor,
                recognitionLevel: .fast
            ) {
                return fastHit
            }
        }
        return try PrivacyRedactor.findNonSecretText(
            query,
            in: cgImage,
            logicalBounds: bounds,
            privacyShieldEnabled: privacyShieldEnabled,
            nearPoint: cursor,
            recognitionLevel: .accurate
        )
    }

    public func findText(_ query: String, in image: CGImage, logicalBounds: CGRect, nearPoint: CGPoint? = nil) throws -> OCRHit? {
        try PrivacyRedactor.findNonSecretText(
            query,
            in: image,
            logicalBounds: logicalBounds,
            privacyShieldEnabled: false,
            nearPoint: nearPoint
        )
    }

    private static func mapGlobalRectsToBottomLeftImagePixels(
        _ rects: [CGRect],
        logicalBounds: CGRect,
        encodedSize: CGSize
    ) -> [CGRect] {
        guard logicalBounds.width > 0, logicalBounds.height > 0 else { return [] }
        let sx = encodedSize.width / logicalBounds.width
        let sy = encodedSize.height / logicalBounds.height
        return rects.compactMap { r in
            let clipped = r.intersection(logicalBounds)
            guard !clipped.isNull, clipped.width > 2, clipped.height > 2 else { return nil }
            let pxX = (clipped.origin.x - logicalBounds.origin.x) * sx
            let topY = (clipped.origin.y - logicalBounds.origin.y) * sy
            let pxW = clipped.width * sx
            let pxH = clipped.height * sy
            let bottomLeftY = encodedSize.height - topY - pxH
            return CGRect(x: pxX, y: bottomLeftY, width: pxW, height: pxH)
        }
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImageDestinationOptimizeColorForSharing: true
        ]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// ~15 µs strided BGRA luma 9×8 dHash directly on a locked `CVPixelBuffer` (zero heap allocation, zero `CGContext`).
    public static func computeDHash(pixelBuffer: CVPixelBuffer) -> UInt64 {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return 0
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 9, height >= 8 else { return 0 }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return 0
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 0 }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard bytesPerRow >= width * 4 else { return 0 }
        let bytes = baseAddr.assumingMemoryBound(to: UInt8.self)

        let gw = 9
        let gh = 8
        var hash: UInt64 = 0
        var bit: UInt64 = 1

        for gy in 0..<gh {
            let y0 = ((gy * 4 + 1) * height) / (gh * 4)
            let y1 = min(height - 1, ((gy * 4 + 3) * height) / (gh * 4))
            let row0 = y0 * bytesPerRow
            let row1 = y1 * bytesPerRow

            var prevLuma: UInt32 = 0
            for gx in 0..<gw {
                let x0 = ((gx * 4 + 1) * width) / (gw * 4)
                let x1 = min(width - 1, ((gx * 4 + 3) * width) / (gw * 4))
                let o00 = row0 + x0 * 4
                let o01 = row0 + x1 * 4
                let o10 = row1 + x0 * 4
                let o11 = row1 + x1 * 4
                // 32BGRA byte order: [0]=B, [1]=G, [2]=R
                let l00 = (29 &* UInt32(bytes[o00]) &+ 150 &* UInt32(bytes[o00 &+ 1]) &+ 77 &* UInt32(bytes[o00 &+ 2])) >> 8
                let l01 = (29 &* UInt32(bytes[o01]) &+ 150 &* UInt32(bytes[o01 &+ 1]) &+ 77 &* UInt32(bytes[o01 &+ 2])) >> 8
                let l10 = (29 &* UInt32(bytes[o10]) &+ 150 &* UInt32(bytes[o10 &+ 1]) &+ 77 &* UInt32(bytes[o10 &+ 2])) >> 8
                let l11 = (29 &* UInt32(bytes[o11]) &+ 150 &* UInt32(bytes[o11 &+ 1]) &+ 77 &* UInt32(bytes[o11 &+ 2])) >> 8
                let currLuma = (l00 &+ l01 &+ l10 &+ l11) >> 2
                if gx > 0 {
                    if prevLuma > currLuma {
                        hash |= bit
                    }
                    bit &<<= 1
                }
                prevLuma = currLuma
            }
        }
        return hash
    }

    public static func computeDHash(_ image: CGImage) -> UInt64 {
        let w = 9, h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var hash: UInt64 = 0
        var bit: UInt64 = 1
        for y in 0..<h {
            for x in 0..<(w - 1) {
                if pixels[y * w + x] > pixels[y * w + x + 1] {
                    hash |= bit
                }
                bit <<= 1
            }
        }
        return hash
    }

    /// C4: Fast local 160×160 ROI dHash directly on a `CVPixelBuffer` around a top-left pixel center (zero allocation).
    public static func computeROIDHash(
        pixelBuffer: CVPixelBuffer,
        centerPixelTopLeft: CGPoint,
        roiPixelSize: CGSize
    ) -> UInt64 {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return 0 }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 16, height >= 16 else { return 0 }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return 0 }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 0 }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard bytesPerRow >= width * 4 else { return 0 }
        let bytes = baseAddr.assumingMemoryBound(to: UInt8.self)

        let rw = min(width, max(16, Int(roiPixelSize.width.rounded())))
        let rh = min(height, max(16, Int(roiPixelSize.height.rounded())))
        let xStart = min(max(0, Int(centerPixelTopLeft.x.rounded()) - rw / 2), width - rw)
        let yStart = min(max(0, Int(centerPixelTopLeft.y.rounded()) - rh / 2), height - rh)

        let gw = 9
        let gh = 8
        var hash: UInt64 = 0
        var bit: UInt64 = 1

        for gy in 0..<gh {
            let py = min(height - 1, yStart + ((gy * 2 + 1) * rh) / (gh * 2))
            let row = py * bytesPerRow
            var prevLuma: UInt32 = 0
            for gx in 0..<gw {
                let px = min(width - 1, xStart + ((gx * 2 + 1) * rw) / (gw * 2))
                let off = row + px * 4
                let currLuma = (29 &* UInt32(bytes[off]) &+ 150 &* UInt32(bytes[off &+ 1]) &+ 77 &* UInt32(bytes[off &+ 2])) >> 8
                if gx > 0 {
                    if prevLuma > currLuma { hash |= bit }
                    bit &<<= 1
                }
                prevLuma = currLuma
            }
        }
        return hash
    }

    /// C4: Local ROI dHash on a `CGImage` centered at `centerTopLeft` (image pixel coords, default 160×160).
    public static func computeROIDHash(_ image: CGImage, centerTopLeft: CGPoint, roiSize: CGFloat = 160) -> UInt64 {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        guard imgW >= 16, imgH >= 16 else { return computeDHash(image) }
        let rw = min(imgW, max(16, roiSize))
        let rh = min(imgH, max(16, roiSize))
        let x = min(max(0, centerTopLeft.x - rw / 2.0), imgW - rw)
        let y = min(max(0, centerTopLeft.y - rh / 2.0), imgH - rh)
        // `CGImage.cropping(to:)` uses top-left pixel coordinates!
        let cropRect = CGRect(x: x.rounded(), y: y.rounded(), width: rw.rounded(), height: rh.rounded())
        guard let cropped = image.cropping(to: cropRect) else { return computeDHash(image) }
        return computeDHash(cropped)
    }

    /// C4: Instant (<20 µs) local 160×160 ROI dHash around a global top-left point using the live `SCStream` ring buffer.
    public func currentROIDHash(at globalPoint: CGPoint, roiLogicalSize: CGFloat = 160) -> UInt64? {
        let snap: (raw: RawBufferedFrame?, cache: CachedCaptureImage?) = lock.withLock {
            (latestRaw, lastCapturedCache)
        }
        if let raw = snap.raw, !raw.logicalBounds.isEmpty, raw.logicalBounds.contains(globalPoint) {
            let pw = CGFloat(CVPixelBufferGetWidth(raw.pixelBuffer))
            let ph = CGFloat(CVPixelBufferGetHeight(raw.pixelBuffer))
            let sx = pw / raw.logicalBounds.width
            let sy = ph / raw.logicalBounds.height
            let centerPx = CGPoint(
                x: (globalPoint.x - raw.logicalBounds.origin.x) * sx,
                y: (globalPoint.y - raw.logicalBounds.origin.y) * sy
            )
            let roiPx = CGSize(width: roiLogicalSize * sx, height: roiLogicalSize * sy)
            return Self.computeROIDHash(pixelBuffer: raw.pixelBuffer, centerPixelTopLeft: centerPx, roiPixelSize: roiPx)
        }
        if let cache = snap.cache, !cache.logicalBounds.isEmpty, cache.logicalBounds.contains(globalPoint) {
            let sx = cache.encodedSize.width / cache.logicalBounds.width
            let sy = cache.encodedSize.height / cache.logicalBounds.height
            let centerPx = CGPoint(
                x: (globalPoint.x - cache.logicalBounds.origin.x) * sx,
                y: (globalPoint.y - cache.logicalBounds.origin.y) * sy
            )
            return Self.computeROIDHash(cache.cgImage, centerTopLeft: centerPx, roiSize: roiLogicalSize * max(sx, sy))
        }
        return nil
    }

    /// Fast (<15 µs) average perceptual luminance (`0.0` = pure black ... `1.0` = pure white) inside a normalized
    /// `[0, 1] × [0, 1]` top-left sub-rect of a 32BGRA `CVPixelBuffer` (samples an 8×8 grid, zero allocations).
    public static func computeRegionLuminance(
        pixelBuffer: CVPixelBuffer,
        normalizedRect: CGRect
    ) -> Double? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 8, height >= 8 else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard bytesPerRow >= width * 4 else { return nil }
        let bytes = baseAddr.assumingMemoryBound(to: UInt8.self)

        let nx0 = min(max(0.0, normalizedRect.minX), 0.99)
        let ny0 = min(max(0.0, normalizedRect.minY), 0.99)
        let nx1 = min(max(nx0 + 0.01, normalizedRect.maxX), 1.0)
        let ny1 = min(max(ny0 + 0.01, normalizedRect.maxY), 1.0)

        let xStart = Int((nx0 * CGFloat(width)).rounded(.down))
        let yStart = Int((ny0 * CGFloat(height)).rounded(.down))
        let rw = max(1, min(width - xStart, Int(((nx1 - nx0) * CGFloat(width)).rounded())))
        let rh = max(1, min(height - yStart, Int(((ny1 - ny0) * CGFloat(height)).rounded())))

        let grid = 8
        var lumaSum: UInt64 = 0
        for gy in 0..<grid {
            let py = min(height - 1, yStart + ((gy * 2 + 1) * rh) / (grid * 2))
            let row = py * bytesPerRow
            for gx in 0..<grid {
                let px = min(width - 1, xStart + ((gx * 2 + 1) * rw) / (grid * 2))
                let off = row + px * 4
                // Rec. 709 integer luma on BGRA bytes: (29*B + 150*G + 77*R) >> 8
                let luma = (29 &* UInt32(bytes[off]) &+ 150 &* UInt32(bytes[off &+ 1]) &+ 77 &* UInt32(bytes[off &+ 2])) >> 8
                lumaSum &+= UInt64(luma)
            }
        }
        return Double(lumaSum) / (Double(grid * grid) * 255.0)
    }

    /// Average perceptual luminance (`0.0` dark ... `1.0` light) directly behind a global top-left screen rect,
    /// sampled in <20 µs from the Jarvis-excluded live ring buffer (fallback: last cached screenshot).
    public func regionLuminance(in globalRect: CGRect) -> Double? {
        guard globalRect.width >= 4, globalRect.height >= 4 else { return nil }
        let snap: (raw: RawBufferedFrame?, cache: CachedCaptureImage?) = lock.withLock {
            (latestRaw, lastCapturedCache)
        }
        if let raw = snap.raw, !raw.logicalBounds.isEmpty {
            let inter = raw.logicalBounds.intersection(globalRect)
            if !inter.isNull, inter.width >= 4, inter.height >= 4 {
                let norm = CGRect(
                    x: (inter.minX - raw.logicalBounds.minX) / raw.logicalBounds.width,
                    y: (inter.minY - raw.logicalBounds.minY) / raw.logicalBounds.height,
                    width: inter.width / raw.logicalBounds.width,
                    height: inter.height / raw.logicalBounds.height
                )
                return Self.computeRegionLuminance(pixelBuffer: raw.pixelBuffer, normalizedRect: norm)
            }
        }
        if let cache = snap.cache, !cache.logicalBounds.isEmpty {
            let inter = cache.logicalBounds.intersection(globalRect)
            if !inter.isNull, inter.width >= 4, inter.height >= 4 {
                let sx = cache.encodedSize.width / cache.logicalBounds.width
                let sy = cache.encodedSize.height / cache.logicalBounds.height
                let crop = CGRect(
                    x: max(0, (inter.minX - cache.logicalBounds.minX) * sx).rounded(),
                    y: max(0, (inter.minY - cache.logicalBounds.minY) * sy).rounded(),
                    width: max(4, inter.width * sx).rounded(),
                    height: max(4, inter.height * sy).rounded()
                )
                if let cropped = cache.cgImage.cropping(to: crop) {
                    var pixels = [UInt8](repeating: 0, count: 64)
                    if let ctx = CGContext(
                        data: &pixels,
                        width: 8,
                        height: 8,
                        bitsPerComponent: 8,
                        bytesPerRow: 8,
                        space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGImageAlphaInfo.none.rawValue
                    ) {
                        ctx.interpolationQuality = .low
                        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 8, height: 8))
                        let sum = pixels.reduce(0) { $0 + Int($1) }
                        return Double(sum) / (64.0 * 255.0)
                    }
                }
            }
        }
        return nil
    }

    public enum VisionError: Error, LocalizedError {
        case noDisplay
        case encodeFailed

        public var errorDescription: String? {
            switch self {
            case .noDisplay: return "No active display found"
            case .encodeFailed: return "Failed to encode screenshot JPEG"
            }
        }
    }
}
