import AppKit
import AudioToolbox
import CoreGraphics
@preconcurrency import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import os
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
    public let id: UUID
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
        retryMarkerInImage: CGPoint? = nil,
        id: UUID = UUID()
    ) {
        self.id = id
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

    public func toLogicalPoint(modelX: Double, modelY: Double, space: ModelCoordinateSpace) -> CGPoint {
        guard encodedSize.width > 0, encodedSize.height > 0 else {
            return toLogicalPoint(imageX: modelX, imageY: modelY)
        }
        switch space {
        case .normalized1000:
            return toLogicalPoint(
                imageX: (modelX / 1000.0) * Double(encodedSize.width),
                imageY: (modelY / 1000.0) * Double(encodedSize.height)
            )
        case .normalized1:
            return toLogicalPoint(
                imageX: modelX * Double(encodedSize.width),
                imageY: modelY * Double(encodedSize.height)
            )
        case .auto, .pixels:
            return toLogicalPoint(imageX: modelX, imageY: modelY)
        }
    }

    public func toModelPoint(imagePoint: CGPoint, space: ModelCoordinateSpace) -> CGPoint {
        guard encodedSize.width > 0, encodedSize.height > 0 else { return imagePoint }
        switch space {
        case .normalized1000:
            return CGPoint(
                x: (imagePoint.x / encodedSize.width) * 1000.0,
                y: (imagePoint.y / encodedSize.height) * 1000.0
            )
        case .normalized1:
            return CGPoint(
                x: imagePoint.x / encodedSize.width,
                y: imagePoint.y / encodedSize.height
            )
        case .auto, .pixels:
            return imagePoint
        }
    }

    public func modelScaleFactors(space: ModelCoordinateSpace) -> (sx: Double, sy: Double) {
        switch space {
        case .normalized1000:
            return (Double(logicalBounds.width) / 1000.0, Double(logicalBounds.height) / 1000.0)
        case .normalized1:
            return (Double(logicalBounds.width), Double(logicalBounds.height))
        case .auto, .pixels:
            return scaleFactors()
        }
    }

    public func promptCoordinateSize(space: ModelCoordinateSpace) -> CGSize {
        switch space {
        case .normalized1000: return CGSize(width: 1000, height: 1000)
        case .normalized1: return CGSize(width: 1, height: 1)
        case .auto, .pixels: return encodedSize
        }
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

/// Zero-copy `CMSampleBuffer` wrapper for passing live `SCStream` `.audio` buffers across isolation boundaries.
private struct SampleBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

/// Live `SCStream` screen-output event delivered from `LiveRingStreamOutput`.
private enum LiveStreamEvent: @unchecked Sendable {
    /// Complete frame with optional normalized top-left dirty-rect union (`nil` forces full-frame OCR).
    case complete(CVPixelBuffer, dirtyNormalizedTopLeft: CGRect?)
    /// Compositor confirmed no pixel changes since the prior frame.
    case idle
    /// Stream temporarily/permanently has no valid frame (`.suspended`, `.stopped`, `.blank`).
    case inactive(SCFrameStatus)
}

/// Zero-copy latest raw frame held by the live `SCStream` ring buffer (zero idle `CGImage`/OCR/JPEG work!).
private struct RawBufferedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let logicalBounds: CGRect
    let dHash: UInt64
    var capturedAt: CFAbsoluteTime
    let excludedAppsKey: String
    let rawFrameSeq: UInt64
}

/// Lazily materialized redacted `CGImage`, JPEG (native + 1 downscaled `(maxWidth, jpegData)` slot),
/// and Vision OCR observations cached per `rawFrameSeq`.
private struct MaterializedFrame: @unchecked Sendable {
    let cgImage: CGImage
    var jpegData: Data?
    var jpegQuality: CGFloat
    var scaledJPEG: (maxWidth: Int, quality: CGFloat, data: Data)?
    let ocrObservations: [VNRecognizedTextObservation]?
    let logicalBounds: CGRect
    let encodedSize: CGSize
    let dHash: UInt64
    let redactedCount: Int
    var capturedAt: CFAbsoluteTime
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

/// Frame-ID-keyed OCR snapshot cache (last 2 entries), intentionally separate from `invalidateBufferedFrame()`
/// so `textLineRects(for:)` and annotation helpers still succeed right after a mutating action invalidates the live ring buffer.
private struct CachedOCRSnapshot: @unchecked Sendable {
    let frameID: UUID
    let cgImage: CGImage
    let logicalBounds: CGRect
    var observations: [VNRecognizedTextObservation]?
    let dHash: UInt64
}

/// Nonisolated `SCStreamOutput` bridge receiving GPU-scaled `CVPixelBuffer` frames and optional `.audio` PCM
/// sample buffers on dedicated background queues.
private final class LiveRingStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let onEvent: @Sendable (LiveStreamEvent) -> Void
    let onAudio: (@Sendable (SampleBufferBox) -> Void)?
    let onStopped: @Sendable () -> Void

    init(
        onEvent: @escaping @Sendable (LiveStreamEvent) -> Void,
        onAudio: (@Sendable (SampleBufferBox) -> Void)? = nil,
        onStopped: @escaping @Sendable () -> Void
    ) {
        self.onEvent = onEvent
        self.onAudio = onAudio
        self.onStopped = onStopped
    }

    private static func decodeCGRect(_ raw: Any?) -> CGRect? {
        guard let raw else { return nil }
        let obj = raw as AnyObject
        guard CFGetTypeID(obj) == CFDictionaryGetTypeID() else { return nil }
        return CGRect(dictionaryRepresentation: obj as! CFDictionary)
    }

    private static func extractNormalizedDirtyRect(
        from attachment: [SCStreamFrameInfo: Any]?,
        pixelBuffer: CVPixelBuffer
    ) -> CGRect? {
        guard let rawRects = attachment?[.dirtyRects] as? [Any], !rawRects.isEmpty else {
            return nil
        }
        let pbW = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let pbH = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        guard pbW >= 8, pbH >= 8 else { return nil }

        let contentRect = decodeCGRect(attachment?[.contentRect])
        let scaleFactor = CGFloat((attachment?[.scaleFactor] as? NSNumber)?.doubleValue ?? 0)
        var union = CGRect.null
        var sawNonEmpty = false

        for item in rawRects {
            guard let r = decodeCGRect(item),
                  r.origin.x.isFinite, r.origin.y.isFinite, r.width.isFinite, r.height.isFinite else {
                return nil
            }
            guard r.width > 0, r.height > 0 else { continue }
            sawNonEmpty = true
            if r.minX >= -2 && r.minY >= -2 && r.maxX <= pbW + 2 && r.maxY <= pbH + 2 {
                let normPB = CGRect(x: r.minX / pbW, y: r.minY / pbH, width: r.width / pbW, height: r.height / pbH)
                union = union.isNull ? normPB : union.union(normPB)
                if let cr = contentRect, cr.width > 8, cr.height > 8,
                   r.maxX <= cr.width + 2, r.maxY <= cr.height + 2 {
                    let normCR = CGRect(x: r.minX / cr.width, y: r.minY / cr.height, width: r.width / cr.width, height: r.height / cr.height)
                    union = union.union(normCR)
                }
            } else if let cr = contentRect, scaleFactor > 1.0, cr.width > 8, cr.height > 8,
                      r.minX >= -4, r.minY >= -4,
                      r.maxX <= cr.width * scaleFactor + 4, r.maxY <= cr.height * scaleFactor + 4 {
                let bw = cr.width * scaleFactor
                let bh = cr.height * scaleFactor
                let normBacking = CGRect(x: r.minX / bw, y: r.minY / bh, width: r.width / bw, height: r.height / bh)
                union = union.isNull ? normBacking : union.union(normBacking)
            } else {
                return nil
            }
        }
        guard sawNonEmpty, !union.isNull else { return nil }
        let clamped = union.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
        return clamped
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        if type == .audio {
            onAudio?(SampleBufferBox(buffer: sampleBuffer))
            return
        }
        guard type == .screen else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        let firstAttachment = attachments?.first
        if let statusRaw = firstAttachment?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw) {
            switch status {
            case .complete:
                break
            case .idle:
                onEvent(.idle)
                return
            case .suspended, .stopped, .blank:
                onEvent(.inactive(status))
                return
            case .started:
                return
            @unknown default:
                return
            }
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let dirty = Self.extractNormalizedDirtyRect(from: firstAttachment, pixelBuffer: pixelBuffer)
        onEvent(.complete(pixelBuffer, dirtyNormalizedTopLeft: dirty))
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
    private var isStreamSuspended = false
    private var isActingHighFPS = false
    private var settleHighFPSCount = 0
    private var currentStreamHighFPS = false
    private var latestRaw: RawBufferedFrame?
    private var latestMaterialized: MaterializedFrame?
    private var lastCapturedCache: CachedCaptureImage?
    private var ocrSnapshotCache: [CachedOCRSnapshot] = []
    private var latestRawHash: UInt64 = 0
    private var rawFrameSeq: UInt64 = 0
    private var idleEventSeq: UInt64 = 0
    private var minValidFrameTime: CFAbsoluteTime = 0
    private var awaitingPostActionSince: CFAbsoluteTime? = nil
    private var lastFrameConfirmedUnchanged: Bool = false
    private var pendingDirtyNormalizedTopLeft: CGRect? = nil
    private var pendingDirtyRequiresFullOCR: Bool = false
    private var frameWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []

    private static func excludedAppsCacheKey(privacyShieldEnabled: Bool, excludedAppNames: Set<String>) -> String {
        "\(privacyShieldEnabled ? 1 : 0)|" + excludedAppNames.sorted().joined(separator: ",")
    }

    /// True when the most recent live `SCStream` event confirmed no pixel changes (`.idle`) on a healthy stream.
    public var wasLastFrameConfirmedUnchanged: Bool {
        lock.withLock {
            liveStream != nil
                && !isStreamSuspended
                && !isRetargetingDisplay
                && awaitingPostActionSince == nil
                && lastFrameConfirmedUnchanged
        }
    }

    /// True when the live stream is healthy, matches `hash`, and has confirmed via `.idle` that no pixel change
    /// occurred since `hash` was captured (safe for tail-safe duplicate-frame skipping).
    public func isScreenConfirmedUnchanged(since hash: UInt64) -> Bool {
        guard hash != 0 else { return false }
        return lock.withLock {
            liveStream != nil
                && !isStreamSuspended
                && !isRetargetingDisplay
                && awaitingPostActionSince == nil
                && lastFrameConfirmedUnchanged
                && latestRawHash == hash
        }
    }

    /// Computes aspect-preserving integer output pixel dimensions so `SCStreamConfiguration.scalesToFit = true`
    /// never injects letterbox or pillarbox padding that would shift `CapturedFrame.toLogicalPoint`.
    public static func aspectPreservingPixelSize(
        logicalSize: CGSize,
        pointPixelScale: CGFloat = 1.0,
        maxWidth: CGFloat? = nil,
        maxLongEdge: CGFloat = 1280
    ) -> (width: Int, height: Int) {
        let lw = max(1, logicalSize.width.isFinite ? logicalSize.width : 1)
        let lh = max(1, logicalSize.height.isFinite ? logicalSize.height : 1)
        let scale = max(1.0, pointPixelScale.isFinite ? pointPixelScale : 1.0)
        var w = lw * scale
        var h = lh * scale
        let longCap = max(64, maxLongEdge)
        let currentLong = max(w, h)
        if currentLong > longCap {
            let factor = longCap / currentLong
            w *= factor
            h *= factor
        }
        if let maxWidth, maxWidth >= 64, w > maxWidth {
            let factor = maxWidth / w
            w *= factor
            h *= factor
        }
        return (max(2, Int(w.rounded())), max(2, Int(h.rounded())))
    }

    /// Gate cached ring-buffer frames behind `awaitingPostActionSince` right after a mutating UI/navigation action
    /// so Turn 2+ or `ocr_click` never reads a stale pre-click screenshot — while keeping the prior frame cached so
    /// if a no-op action yields `SCFrameStatus.idle` after this timestamp, it can be reused cleanly!
    /// Leaves the 2-entry frame-ID-keyed `ocrSnapshotCache` intact so `textLineRects(for:)` still succeeds on recent frames.
    public func invalidateBufferedFrame() {
        lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            awaitingPostActionSince = now
            minValidFrameTime = now
            lastFrameConfirmedUnchanged = false
            lastCapturedCache = nil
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
        let key = Self.excludedAppsCacheKey(privacyShieldEnabled: privacyShieldEnabled, excludedAppNames: excludedAppNames)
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
            ocrSnapshotCache.removeAll(keepingCapacity: false)
            latestRawHash = 0
            isBufferStarting = false
            isStreamSuspended = false
            awaitingPostActionSince = nil
            lastFrameConfirmedUnchanged = false
            pendingDirtyNormalizedTopLeft = nil
            pendingDirtyRequiresFullOCR = false
            isActingHighFPS = false
            settleHighFPSCount = 0
            currentStreamHighFPS = false
            currentStreamCapturesAudio = false
            return s
        }
        notifyFrameWaiters()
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

    /// Awaitable variant of `setActingHighFPS(_:)` allowing callers to apply the 2 FPS -> 12 FPS boost eagerly
    /// before performing an action instead of waiting for a 500 ms idle frame interval.
    public func setActingHighFPS(_ active: Bool, awaitApply: Bool) async {
        let shouldUpdate: Bool = lock.withLock {
            isActingHighFPS = active
            let desired = isActingHighFPS || settleHighFPSCount > 0
            return liveStream != nil && desired != currentStreamHighFPS
        }
        guard shouldUpdate else { return }
        if awaitApply {
            await applyStreamFrameRateIfNeeded()
        } else {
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
        let sz = aspectPreservingPixelSize(logicalSize: bounds.size, pointPixelScale: 1.0, maxWidth: 1280, maxLongEdge: 1280)
        let config = SCStreamConfiguration()
        config.width = sz.width
        config.height = sz.height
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

    public func applyStreamFrameRateIfNeeded() async {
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

                if note.name == NSWorkspace.didActivateApplicationNotification {
                    var activeDisplayCount: UInt32 = 0
                    let isMultiMonitor = (CGGetActiveDisplayList(0, nil, &activeDisplayCount) == .success) && activeDisplayCount > 1
                    if isMultiMonitor {
                        let frontPID = eventApp?.processIdentifier ?? (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
                        Task.detached(priority: .utility) {
                            let wf = AccessibilityEngine.shared.focusedWindowHint(for: frontPID)?.frame
                            let cp = InputInjector.shared.currentMouseLocation()
                            var monitorChanged = false
                            if !prevBounds.isEmpty {
                                if let wf, wf.width > 0, wf.height > 0 {
                                    monitorChanged = !prevBounds.contains(CGPoint(x: wf.midX, y: wf.midY))
                                } else {
                                    monitorChanged = !prevBounds.contains(cp)
                                }
                            }
                            guard isSensitiveApp || monitorChanged else { return }
                            await self.refreshLiveFilter(preferredWindowFrame: wf, cursorGlobalPoint: cp)
                        }
                        return
                    }
                }

                // B10: Skip expensive SCShareableContent refresh on ordinary single-monitor app switches.
                guard isSensitiveApp else { return }
                Task.detached(priority: .utility) {
                    await self.refreshLiveFilter()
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
                onEvent: { [weak self] event in
                    self?.handleLiveStreamEvent(event)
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
                        self.lastCapturedCache = nil
                        self.ocrSnapshotCache.removeAll(keepingCapacity: false)
                        self.latestRawHash = 0
                        self.isBufferStarting = false
                        self.isStreamSuspended = false
                        self.awaitingPostActionSince = nil
                        self.lastFrameConfirmedUnchanged = false
                        self.pendingDirtyNormalizedTopLeft = nil
                        self.pendingDirtyRequiresFullOCR = false
                        self.currentStreamHighFPS = false
                        self.currentStreamCapturesAudio = false
                    }
                    self.notifyFrameWaiters()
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
                isStreamSuspended = false
                awaitingPostActionSince = nil
                lastFrameConfirmedUnchanged = false
                pendingDirtyNormalizedTopLeft = nil
                pendingDirtyRequiresFullOCR = false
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
            pendingDirtyNormalizedTopLeft = nil
            pendingDirtyRequiresFullOCR = false
            awaitingPostActionSince = nil
            lastFrameConfirmedUnchanged = false
            if display.frame != prevBounds {
                latestRawHash = 0
                currentStreamHighFPS = highFPS
            }
        }
        notifyFrameWaiters()
    }

    private func notifyFrameWaiters() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !frameWaiters.isEmpty else { return [] }
            let all = Array(frameWaiters.values)
            frameWaiters.removeAll(keepingCapacity: true)
            return all
        }
        for cont in waiters {
            cont.resume()
        }
    }

    private func resumeFrameWaiter(id: UUID) {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            frameWaiters.removeValue(forKey: id)
        }
        cont?.resume()
    }

    private struct WaiterTimeoutState: Sendable {
        var finished: Bool = false
        var task: Task<Void, Never>? = nil
    }

    private func waitForNextStreamEvent(afterSeq: UInt64, afterIdleSeq: UInt64, timeoutNs: UInt64) async {
        guard timeoutNs > 0, !Task.isCancelled else { return }
        let waiterID = UUID()
        let timeoutBox = OSAllocatedUnfairLock(initialState: WaiterTimeoutState())
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let armed: Bool = lock.withLock {
                    if Task.isCancelled
                        || liveStream == nil
                        || isStreamSuspended
                        || rawFrameSeq != afterSeq
                        || idleEventSeq != afterIdleSeq {
                        return false
                    }
                    frameWaiters[waiterID] = cont
                    return true
                }
                if !armed {
                    cont.resume()
                    return
                }
                let t = Task.detached(priority: .userInitiated) { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNs)
                    guard !Task.isCancelled else { return }
                    self?.resumeFrameWaiter(id: waiterID)
                }
                let shouldCancelImmediately = timeoutBox.withLock { slot -> Bool in
                    if slot.finished || Task.isCancelled { return true }
                    slot.task = t
                    return false
                }
                if shouldCancelImmediately {
                    t.cancel()
                }
            }
            timeoutBox.withLock { slot in
                slot.finished = true
                slot.task?.cancel()
                slot.task = nil
            }
        } onCancel: {
            timeoutBox.withLock { slot in
                slot.finished = true
                slot.task?.cancel()
                slot.task = nil
            }
            self.resumeFrameWaiter(id: waiterID)
        }
    }

    private func recordOCRSnapshot(
        frameID: UUID,
        cgImage: CGImage,
        logicalBounds: CGRect,
        observations: [VNRecognizedTextObservation]?,
        dHash: UInt64
    ) {
        lock.withLock {
            ocrSnapshotCache.removeAll { $0.frameID == frameID }
            ocrSnapshotCache.append(CachedOCRSnapshot(
                frameID: frameID,
                cgImage: cgImage,
                logicalBounds: logicalBounds,
                observations: observations,
                dHash: dHash
            ))
            if ocrSnapshotCache.count > 2 {
                ocrSnapshotCache.removeFirst(ocrSnapshotCache.count - 2)
            }
        }
    }

    private func updateOCRSnapshotObservations(frameID: UUID, observations: [VNRecognizedTextObservation]) {
        lock.withLock {
            if let idx = ocrSnapshotCache.lastIndex(where: { $0.frameID == frameID }) {
                ocrSnapshotCache[idx].observations = observations
            }
        }
    }

    /// Zero-copy ring-buffer ingestion: handles `.complete` (with dirty-rect union tracking and ~15 µs strided
    /// BGRA dHash), `.idle` (refreshes timestamps and confirms no-op actions without overwriting `latestRaw`),
    /// and `.suspended`/`.stopped`/`.blank` (clears cached buffers), waking any event-driven settle waiters.
    private func handleLiveStreamEvent(_ event: LiveStreamEvent) {
        let now = CFAbsoluteTimeGetCurrent()
        switch event {
        case .complete(let pixelBuffer, let dirtyNormalizedTopLeft):
            let hash = Self.computeDHash(pixelBuffer: pixelBuffer)
            lock.withLock {
                isStreamSuspended = false
                lastFrameConfirmedUnchanged = false
                latestRawHash = hash
                rawFrameSeq &+= 1
                let seq = rawFrameSeq
                if let since = awaitingPostActionSince, now >= since {
                    awaitingPostActionSince = nil
                }
                guard now >= minValidFrameTime else { return }
                if latestMaterialized != nil {
                    if let dirty = dirtyNormalizedTopLeft {
                        if let existing = pendingDirtyNormalizedTopLeft {
                            pendingDirtyNormalizedTopLeft = existing.union(dirty)
                        } else {
                            pendingDirtyNormalizedTopLeft = dirty
                        }
                    } else {
                        pendingDirtyRequiresFullOCR = true
                    }
                }
                latestRaw = RawBufferedFrame(
                    pixelBuffer: pixelBuffer,
                    logicalBounds: liveDisplayBounds,
                    dHash: hash,
                    capturedAt: now,
                    excludedAppsKey: liveExcludedKey,
                    rawFrameSeq: seq
                )
            }
            notifyFrameWaiters()

        case .idle:
            lock.withLock {
                isStreamSuspended = false
                lastFrameConfirmedUnchanged = true
                idleEventSeq &+= 1
                if var raw = latestRaw {
                    raw.capturedAt = now
                    latestRaw = raw
                    if var mat = latestMaterialized, mat.rawFrameSeq == raw.rawFrameSeq {
                        mat.capturedAt = now
                        latestMaterialized = mat
                    }
                }
                if let since = awaitingPostActionSince, now >= since {
                    awaitingPostActionSince = nil
                }
            }
            notifyFrameWaiters()

        case .inactive(let status):
            lock.withLock {
                isStreamSuspended = true
                lastFrameConfirmedUnchanged = false
                latestRaw = nil
                latestMaterialized = nil
                lastCapturedCache = nil
                latestRawHash = 0
                pendingDirtyNormalizedTopLeft = nil
                pendingDirtyRequiresFullOCR = false
                if status == .stopped {
                    liveStream = nil
                    liveOutput = nil
                    isBufferStarting = false
                    currentStreamHighFPS = false
                    currentStreamCapturesAudio = false
                }
            }
            notifyFrameWaiters()
        }
    }

    private static func redactImageUsingObservations(
        _ image: CGImage,
        observations: [VNRecognizedTextObservation]
    ) -> (image: CGImage, redactedCount: Int) {
        guard !observations.isEmpty else { return (image, 0) }
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        let padX: CGFloat = 6
        let padY: CGFloat = 4
        func lineRect(for bb: CGRect) -> CGRect {
            CGRect(
                x: max(0, bb.origin.x * imgW - padX),
                y: max(0, bb.origin.y * imgH - padY),
                width: min(imgW, bb.width * imgW + padX * 2),
                height: min(imgH, bb.height * imgH + padY * 2)
            )
        }
        let lines: [(obs: VNRecognizedTextObservation, text: String)] = observations.compactMap { obs in
            guard let str = obs.topCandidates(1).first?.string else { return nil }
            return (obs, str)
        }
        var boxesToMask: [CGRect] = []
        var maskedIndices: Set<Int> = []
        for (idx, line) in lines.enumerated() {
            let bb = line.obs.boundingBox
            let upper = line.text.uppercased()
            let isPEMFooter = upper.contains("-----END") && upper.contains("PRIVATE KEY-----")
            if PrivacyRedactor.containsSecret(line.text) {
                let isPEMHeader = upper.contains("BEGIN") && upper.contains("PRIVATE KEY")
                if isPEMHeader {
                    let dropHeight = min(bb.origin.y * imgH, max(160, bb.height * imgH * 14))
                    boxesToMask.append(CGRect(
                        x: max(0, bb.origin.x * imgW - padX),
                        y: max(0, bb.origin.y * imgH - dropHeight),
                        width: min(imgW, max(bb.width * imgW * 1.4, 380) + padX * 2),
                        height: dropHeight + bb.height * imgH + padY * 2
                    ))
                } else {
                    boxesToMask.append(lineRect(for: bb))
                }
                maskedIndices.insert(idx)
            } else if isPEMFooter {
                let topEdge = bb.maxY * imgH
                let riseHeight = min(max(0, imgH - topEdge), max(160, bb.height * imgH * 14))
                let rectY = max(0, bb.origin.y * imgH - padY)
                boxesToMask.append(CGRect(
                    x: max(0, bb.origin.x * imgW - padX),
                    y: rectY,
                    width: min(imgW, max(bb.width * imgW * 1.4, 380) + padX * 2),
                    height: min(max(0, imgH - rectY), riseHeight + bb.height * imgH + padY * 2)
                ))
                maskedIndices.insert(idx)
            }
        }
        // Adjacent vertically-consecutive line scan (matches `PrivacyRedactor` wrapped-secret protection).
        let sortedIndices = lines.indices.sorted { a, b in
            let ba = lines[a].obs.boundingBox
            let bb = lines[b].obs.boundingBox
            if abs(ba.midY - bb.midY) > 0.002 { return ba.midY > bb.midY }
            return ba.minX < bb.minX
        }
        if sortedIndices.count >= 2 {
            for pos in 0..<(sortedIndices.count - 1) {
                let i = sortedIndices[pos]
                let j = sortedIndices[pos + 1]
                if maskedIndices.contains(i) && maskedIndices.contains(j) { continue }
                let bi = lines[i].obs.boundingBox
                let bj = lines[j].obs.boundingBox
                let avgH = max(0.004, (bi.height + bj.height) * 0.5)
                let verticalGap = bi.midY - bj.midY
                guard verticalGap >= 0, verticalGap <= avgH * 2.2 else { continue }
                if PrivacyRedactor.containsSecret(lines[i].text + lines[j].text) {
                    if maskedIndices.insert(i).inserted { boxesToMask.append(lineRect(for: bi)) }
                    if maskedIndices.insert(j).inserted { boxesToMask.append(lineRect(for: bj)) }
                }
            }
        }
        guard !boxesToMask.isEmpty else { return (image, 0) }
        return (PrivacyRedactor.applyBlockedRects(boxesToMask, to: image), boxesToMask.count)
    }

    /// Runs `.fast` Vision OCR restricted to a vertically-padded (~2 line heights, full-width) ROI when
    /// the accumulated dirty area is `< 25%`, merges with prior observations, and redacts the full image.
    /// Returns `nil` whenever the dirty region is too large or Vision fails (caller runs full-frame OCR).
    private static func redactWithDirtyROI(
        rawCG: CGImage,
        previousObservations: [VNRecognizedTextObservation],
        dirtyTopLeft: CGRect
    ) -> (image: CGImage, redactedCount: Int, observations: [VNRecognizedTextObservation])? {
        guard dirtyTopLeft.width * dirtyTopLeft.height < 0.25 else { return nil }
        let heights = previousObservations.map { $0.boundingBox.height }.filter { $0 > 0.003 }.sorted()
        let medianLineH: CGFloat = heights.isEmpty ? 0.024 : heights[heights.count / 2]
        let clampedLineH = min(max(medianLineH, 0.015), 0.04)
        let padY = clampedLineH * 2.2

        // Convert top-left normalized dirty rect to Vision bottom-left normalized coordinates,
        // padding vertically by ~2 line heights and sweeping full line width so trailing-char edits
        // never clip a split secret.
        let visionMinY = max(0.0, (1.0 - dirtyTopLeft.maxY) - padY)
        let visionMaxY = min(1.0, (1.0 - dirtyTopLeft.minY) + padY)
        let visionH = visionMaxY - visionMinY
        guard visionH > 0.005, visionH < 0.25 else { return nil }
        let roi = CGRect(x: 0.0, y: visionMinY, width: 1.0, height: visionH)

        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        req.regionOfInterest = roi

        let handler = VNImageRequestHandler(cgImage: rawCG, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return nil
        }
        let fresh = (req.results as? [VNRecognizedTextObservation]) ?? []
        var merged = previousObservations.filter { !roi.intersects($0.boundingBox) }
        merged.append(contentsOf: fresh)
        let redacted = redactImageUsingObservations(rawCG, observations: merged)
        return (redacted.image, redacted.redactedCount, merged)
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
        let excludedKey = Self.excludedAppsCacheKey(privacyShieldEnabled: privacyShieldEnabled, excludedAppNames: excludedAppNames)
        let targetMonitorPoint: CGPoint? = {
            if let wf = preferredWindowFrame, wf.width > 0, wf.height > 0 {
                return CGPoint(x: wf.midX, y: wf.midY)
            }
            return cursorGlobalPoint
        }()

        // Fast-Path: Lazy on-demand materialization from zero-copy CVPixelBuffer ring buffer using stream-health
        // validity (instead of wall-clock TTL), dirty-rect padded ROI OCR when < 25% changed, optional in-memory
        // active-window crop (which naturally includes overlapping popovers/menus!), and a cached `(maxWidth, jpegData)` slot.
        if retinaCropCenter == nil {
            let snapshot: (
                streamHealthy: Bool,
                liveBounds: CGRect,
                raw: RawBufferedFrame?,
                mat: MaterializedFrame?,
                dirtyTopLeft: CGRect?,
                dirtyRequiresFull: Bool
            ) = lock.withLock {
                let healthy = (liveStream != nil) && !isStreamSuspended && !isRetargetingDisplay && (awaitingPostActionSince == nil)
                return (healthy, liveDisplayBounds, latestRaw, latestMaterialized, pendingDirtyNormalizedTopLeft, pendingDirtyRequiresFullOCR)
            }
            if snapshot.streamHealthy,
               let raw = snapshot.raw,
               raw.excludedAppsKey == excludedKey,
               !raw.logicalBounds.isEmpty,
               raw.logicalBounds == snapshot.liveBounds,
               (targetMonitorPoint == nil || raw.logicalBounds.contains(targetMonitorPoint!)) {

                let activeWindowCropRect: CGRect? = {
                    guard preferActiveWindow else { return nil }
                    guard let wf = preferredWindowFrame,
                          wf.width >= 200, wf.height >= 140,
                          raw.logicalBounds.insetBy(dx: -2, dy: -2).contains(wf) else {
                        return nil
                    }
                    let clipped = wf.intersection(raw.logicalBounds)
                    return (!clipped.isNull && clipped.width >= 200 && clipped.height >= 140) ? clipped : nil
                }()

                if !preferActiveWindow || activeWindowCropRect != nil {
                    let matReusable: MaterializedFrame? = {
                        guard let m = snapshot.mat,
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
                    var cachedJPEG: Data? = matReusable.flatMap { abs($0.jpegQuality - jpegQuality) < 0.01 ? $0.jpegData : nil }
                    var cachedScaledJPEG: (maxWidth: Int, quality: CGFloat, data: Data)? = matReusable?.scaledJPEG
                    var observations: [VNRecognizedTextObservation]? = nil
                    let wasCacheHit: Bool

                    if let m = matReusable {
                        baseImage = m.cgImage
                        baseRedactedCount = m.redactedCount
                        baseEncodedSize = m.encodedSize
                        baseDHash = m.dHash
                        observations = m.ocrObservations
                        wasCacheHit = true
                    } else {
                        var cgOut: CGImage?
                        if VTCreateCGImageFromCVPixelBuffer(raw.pixelBuffer, options: nil, imageOut: &cgOut) == noErr,
                           let rawCG = cgOut {
                            if privacyShieldEnabled {
                                if let prevMat = snapshot.mat,
                                   prevMat.privacyEnabled == true,
                                   prevMat.excludedAppsKey == excludedKey,
                                   prevMat.logicalBounds == raw.logicalBounds,
                                   let prevObs = prevMat.ocrObservations,
                                   !snapshot.dirtyRequiresFull,
                                   let dirty = snapshot.dirtyTopLeft,
                                   let roiRes = Self.redactWithDirtyROI(rawCG: rawCG, previousObservations: prevObs, dirtyTopLeft: dirty) {
                                    baseImage = roiRes.image
                                    baseRedactedCount = roiRes.redactedCount
                                    observations = roiRes.observations
                                } else {
                                    let res = PrivacyRedactor.redactImageWithObservations(rawCG)
                                    baseImage = res.image
                                    baseRedactedCount = res.redactedCount
                                    observations = res.observations
                                }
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
                        let frameID = UUID()
                        if let cropLogical = activeWindowCropRect {
                            // Persist the full-display materialized image so subsequent OCR / full-screen calls reuse it.
                            if !wasCacheHit {
                                let mat = MaterializedFrame(
                                    cgImage: baseCG,
                                    jpegData: nil,
                                    jpegQuality: jpegQuality,
                                    scaledJPEG: nil,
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
                                    if rawFrameSeq == raw.rawFrameSeq && awaitingPostActionSince == nil && liveExcludedKey == raw.excludedAppsKey && !isStreamSuspended {
                                        latestMaterialized = mat
                                        pendingDirtyNormalizedTopLeft = nil
                                        pendingDirtyRequiresFullOCR = false
                                    }
                                }
                            }
                            let sx = CGFloat(baseCG.width) / raw.logicalBounds.width
                            let sy = CGFloat(baseCG.height) / raw.logicalBounds.height
                            let cropX = max(0, min(baseCG.width - 1, Int(((cropLogical.minX - raw.logicalBounds.minX) * sx).rounded(.down))))
                            let cropY = max(0, min(baseCG.height - 1, Int(((cropLogical.minY - raw.logicalBounds.minY) * sy).rounded(.down))))
                            let cropW = max(1, min(baseCG.width - cropX, Int((cropLogical.width * sx).rounded())))
                            let cropH = max(1, min(baseCG.height - cropY, Int((cropLogical.height * sy).rounded())))
                            let pixelCrop = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
                            if let croppedCG = baseCG.cropping(to: pixelCrop) {
                                let exactBounds = CGRect(
                                    x: raw.logicalBounds.minX + CGFloat(cropX) / sx,
                                    y: raw.logicalBounds.minY + CGFloat(cropY) / sy,
                                    width: CGFloat(cropW) / sx,
                                    height: CGFloat(cropH) / sy
                                )
                                let needsDownscale = maxWidth >= 320 && croppedCG.width > maxWidth
                                let encodeBaseCG = needsDownscale ? Self.downscaleImage(croppedCG, maxWidth: maxWidth) : croppedCG
                                let targetEncodedSize = CGSize(width: encodeBaseCG.width, height: encodeBaseCG.height)
                                let extraBoxes: [CGRect] = privacyShieldEnabled && !secureFieldGlobalRects.isEmpty
                                    ? Self.mapGlobalRectsToBottomLeftImagePixels(
                                        secureFieldGlobalRects,
                                        logicalBounds: exactBounds,
                                        encodedSize: targetEncodedSize
                                    )
                                    : []
                                var retryMarkerInImage: CGPoint? = nil
                                if let retryPt = retryClickGlobalPoint, exactBounds.contains(retryPt), exactBounds.width > 0, exactBounds.height > 0 {
                                    retryMarkerInImage = CGPoint(
                                        x: (retryPt.x - exactBounds.origin.x) * (targetEncodedSize.width / exactBounds.width),
                                        y: (retryPt.y - exactBounds.origin.y) * (targetEncodedSize.height / exactBounds.height)
                                    )
                                }
                                let mappedBadges = Self.mapSoMBadgesToImageTopLeft(somBadges, logicalBounds: exactBounds, encodedSize: targetEncodedSize)
                                let hasOverlays = !extraBoxes.isEmpty || retryMarkerInImage != nil || !mappedBadges.isEmpty
                                let finalImage = hasOverlays
                                    ? Self.renderOverlays(on: encodeBaseCG, blockedRects: extraBoxes, retryCrosshairTopLeft: retryMarkerInImage, somBadgesTopLeft: mappedBadges)
                                    : encodeBaseCG
                                if let finalJPEG = Self.encodeJPEG(finalImage, quality: jpegQuality) {
                                    let cropDHash = Self.computeDHash(croppedCG)
                                    recordOCRSnapshot(frameID: frameID, cgImage: croppedCG, logicalBounds: exactBounds, observations: nil, dHash: cropDHash)
                                    var cursorInImage: CGPoint? = nil
                                    if let cursor = cursorGlobalPoint, exactBounds.contains(cursor), exactBounds.width > 0, exactBounds.height > 0 {
                                        cursorInImage = CGPoint(
                                            x: (cursor.x - exactBounds.origin.x) * (targetEncodedSize.width / exactBounds.width),
                                            y: (cursor.y - exactBounds.origin.y) * (targetEncodedSize.height / exactBounds.height)
                                        )
                                    }
                                    lock.withLock { lastHash = cropDHash }
                                    let elapsed = start.duration(to: clock.now)
                                    let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
                                    return CapturedFrame(
                                        jpegData: finalJPEG,
                                        logicalBounds: exactBounds,
                                        encodedSize: targetEncodedSize,
                                        dHash: cropDHash,
                                        captureMs: ms,
                                        isWindowCrop: true,
                                        redactedCount: baseRedactedCount + extraBoxes.count,
                                        cursorInImage: cursorInImage,
                                        retryMarkerInImage: retryMarkerInImage,
                                        id: frameID
                                    )
                                }
                            }
                        } else {
                            // Keep the cached ring-buffer image at native 1280px (so OCR & crisp 1280px turns stay sharp),
                            // while caching the most recent downscaled `(maxWidth, jpegData)` slot (e.g. 1280 -> 1024).
                            let needsDownscale = maxWidth >= 320 && Int(baseEncodedSize.width) > maxWidth
                            let scaledSlotHit: Data? = {
                                guard needsDownscale, let slot = cachedScaledJPEG,
                                      slot.maxWidth == maxWidth,
                                      abs(slot.quality - jpegQuality) < 0.01 else {
                                    return nil
                                }
                                return slot.data
                            }()

                            let targetEncodedSize: CGSize
                            if needsDownscale {
                                let sz = Self.aspectPreservingPixelSize(
                                    logicalSize: baseEncodedSize,
                                    pointPixelScale: 1.0,
                                    maxWidth: CGFloat(maxWidth),
                                    maxLongEdge: CGFloat(max(maxWidth, Int(baseEncodedSize.height)))
                                )
                                targetEncodedSize = CGSize(width: sz.width, height: sz.height)
                            } else {
                                targetEncodedSize = baseEncodedSize
                            }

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
                            var actualEncodedSize = targetEncodedSize
                            var didUpdateEncodedCache = false

                            if hasOverlays {
                                let encodeBaseCG = needsDownscale ? Self.downscaleImage(baseCG, maxWidth: maxWidth) : baseCG
                                actualEncodedSize = CGSize(width: encodeBaseCG.width, height: encodeBaseCG.height)
                                let overlaid = Self.renderOverlays(
                                    on: encodeBaseCG,
                                    blockedRects: extraBoxes,
                                    retryCrosshairTopLeft: retryMarkerInImage,
                                    somBadgesTopLeft: mappedBadges
                                )
                                finalJPEG = Self.encodeJPEG(overlaid, quality: jpegQuality)
                            } else if needsDownscale {
                                if let hitScaled = scaledSlotHit {
                                    finalJPEG = hitScaled
                                } else {
                                    let encodeBaseCG = Self.downscaleImage(baseCG, maxWidth: maxWidth)
                                    actualEncodedSize = CGSize(width: encodeBaseCG.width, height: encodeBaseCG.height)
                                    if let freshScaled = Self.encodeJPEG(encodeBaseCG, quality: jpegQuality) {
                                        cachedScaledJPEG = (maxWidth: maxWidth, quality: jpegQuality, data: freshScaled)
                                        didUpdateEncodedCache = true
                                        finalJPEG = freshScaled
                                    } else {
                                        finalJPEG = nil
                                    }
                                }
                            } else if let hitJPEG = cachedJPEG {
                                finalJPEG = hitJPEG
                            } else if let freshJPEG = Self.encodeJPEG(baseCG, quality: jpegQuality) {
                                cachedJPEG = freshJPEG
                                didUpdateEncodedCache = true
                                finalJPEG = freshJPEG
                            } else {
                                finalJPEG = nil
                            }

                            if let finalJPEG {
                                if !wasCacheHit || didUpdateEncodedCache {
                                    let mat = MaterializedFrame(
                                        cgImage: baseCG,
                                        jpegData: cachedJPEG ?? matReusable?.jpegData,
                                        jpegQuality: (cachedJPEG != nil) ? jpegQuality : (matReusable?.jpegQuality ?? jpegQuality),
                                        scaledJPEG: cachedScaledJPEG,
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
                                        if rawFrameSeq == raw.rawFrameSeq && awaitingPostActionSince == nil && liveExcludedKey == raw.excludedAppsKey && !isStreamSuspended {
                                            latestMaterialized = mat
                                            pendingDirtyNormalizedTopLeft = nil
                                            pendingDirtyRequiresFullOCR = false
                                        }
                                    }
                                }

                                recordOCRSnapshot(
                                    frameID: frameID,
                                    cgImage: baseCG,
                                    logicalBounds: raw.logicalBounds,
                                    observations: observations,
                                    dHash: baseDHash
                                )

                                var cursorInImage: CGPoint? = nil
                                if let cursor = cursorGlobalPoint,
                                   raw.logicalBounds.contains(cursor),
                                   raw.logicalBounds.width > 0,
                                   raw.logicalBounds.height > 0 {
                                    let ix = (cursor.x - raw.logicalBounds.origin.x) * (actualEncodedSize.width / raw.logicalBounds.width)
                                    let iy = (cursor.y - raw.logicalBounds.origin.y) * (actualEncodedSize.height / raw.logicalBounds.height)
                                    cursorInImage = CGPoint(x: ix, y: iy)
                                }

                                lock.withLock { lastHash = baseDHash }
                                let elapsed = start.duration(to: clock.now)
                                let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
                                return CapturedFrame(
                                    jpegData: finalJPEG,
                                    logicalBounds: raw.logicalBounds,
                                    encodedSize: actualEncodedSize,
                                    dHash: baseDHash,
                                    captureMs: ms,
                                    isWindowCrop: false,
                                    redactedCount: finalRedacted,
                                    cursorInImage: cursorInImage,
                                    retryMarkerInImage: retryMarkerInImage,
                                    id: frameID
                                )
                            }
                        }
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
                    let expandedFrame = targetWin.frame.insetBy(dx: -40, dy: -40)
                    let higherLayerWindows = content.windows.filter { win in
                        win.owningApplication?.processID == pid
                            && win.isOnScreen
                            && win.windowLayer > targetWin.windowLayer
                            && win.frame.width >= 16
                            && win.frame.height >= 16
                            && win.frame.intersects(expandedFrame)
                    }
                    if !higherLayerWindows.isEmpty,
                       let disp = content.displays.first(where: { $0.frame.insetBy(dx: -2, dy: -2).contains(targetWin.frame) })
                        ?? content.displays.first(where: { $0.frame.contains(CGPoint(x: targetWin.frame.midX, y: targetWin.frame.midY)) }) {
                        // Prefer display-cropped `sourceRect` when higher-layer popovers/sheets/menus overlap the window
                        // so those overlays are visible while blocked privacy apps remain excluded.
                        var unionFrame = targetWin.frame
                        for win in higherLayerWindows {
                            unionFrame = unionFrame.union(win.frame)
                        }
                        let clipped = unionFrame.intersection(disp.frame)
                        if !clipped.isNull, clipped.width >= 100, clipped.height >= 80 {
                            selectedFilter = SCContentFilter(display: disp, excludingApplications: blockedApps, exceptingWindows: [])
                            logicalBounds = clipped
                            sourceRectInDisplay = CGRect(
                                x: clipped.origin.x - disp.frame.origin.x,
                                y: clipped.origin.y - disp.frame.origin.y,
                                width: clipped.width,
                                height: clipped.height
                            )
                            isWindowCrop = true
                            isSingleWindowCapture = false
                        }
                    }
                    if selectedFilter == nil {
                        selectedFilter = SCContentFilter(desktopIndependentWindow: targetWin)
                        logicalBounds = targetWin.frame
                        isWindowCrop = true
                        isSingleWindowCapture = true
                    }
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
            // True 2x Retina pixel density for `sourceRect` crops, aspect-preserving (capped at 1280px long edge)
            // so `scalesToFit = true` never introduces letterbox/pillarbox padding that shifts `toLogicalPoint`.
            let pixelScale = CGFloat(filter.pointPixelScale)
            let sz = Self.aspectPreservingPixelSize(
                logicalSize: srcRect.size,
                pointPixelScale: pixelScale,
                maxLongEdge: 1280
            )
            config.sourceRect = srcRect
            config.width = sz.width
            config.height = sz.height
        } else {
            let sz = Self.aspectPreservingPixelSize(
                logicalSize: logicalBounds.size,
                pointPixelScale: 1.0,
                maxWidth: CGFloat(maxWidth),
                maxLongEdge: CGFloat(max(maxWidth, 1280))
            )
            config.width = sz.width
            config.height = sz.height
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

        let frameID = UUID()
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
        recordOCRSnapshot(
            frameID: frameID,
            cgImage: baseRedactedImage,
            logicalBounds: logicalBounds,
            observations: coldObservations,
            dHash: hash
        )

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
            retryMarkerInImage: retryMarkerInImage,
            id: frameID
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
            if let snap = ocrSnapshotCache.last(where: {
                $0.frameID == frame.id
                    && $0.logicalBounds == frame.logicalBounds
                    && CGFloat($0.cgImage.width) >= frame.encodedSize.width
            }) {
                return (snap.cgImage, frame.redactedCount)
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
            retryMarkerInImage: retryMarker,
            id: frame.id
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
        let initial: (hasRing: Bool, suspended: Bool, bounds: CGRect, rawHash: UInt64, seq: UInt64, idleSeq: UInt64) = lock.withLock {
            (liveStream != nil, isStreamSuspended, liveDisplayBounds, latestRawHash, rawFrameSeq, idleEventSeq)
        }
        let ringMatchesDisplay = initial.hasRing
            && !initial.suspended
            && !initial.bounds.isEmpty
            && (targetPoint == nil || initial.bounds.contains(targetPoint!))

        if ringMatchesDisplay {
            beginSettleHighFPS()
            defer { endSettleHighFPS() }

            let startTime = CFAbsoluteTimeGetCurrent()
            let maxWaitSec = Double(maxWaitMs) / 1000.0
            let idleSettleSec = Double(idleSettleMs) / 1000.0
            let noChangeCapSec = 0.65
            let deadline = startTime + maxWaitSec
            let baselineHash = (preActionHash != nil && preActionHash != 0) ? preActionHash! : initial.rawHash
            var lastSeq = initial.seq
            var lastIdleSeq = initial.idleSeq
            var lastChangeAt = startTime
            let alreadyChanged = baselineHash != 0 && initial.rawHash != 0 && (initial.rawHash ^ baselineHash).nonzeroBitCount > 2
            var sawChange = alreadyChanged
            var stableHash: UInt64 = alreadyChanged ? initial.rawHash : baselineHash
            var continuousMotionFrames = 0

            while !Task.isCancelled {
                let now = CFAbsoluteTimeGetCurrent()
                if now >= deadline { return }
                let waitUntil = sawChange
                    ? min(deadline, lastChangeAt + idleSettleSec)
                    : min(deadline, startTime + noChangeCapSec)
                if now >= waitUntil { return }
                let waitNs = UInt64(max(1_000_000, ((waitUntil - now) * 1_000_000_000.0).rounded()))
                await waitForNextStreamEvent(afterSeq: lastSeq, afterIdleSeq: lastIdleSeq, timeoutNs: waitNs)
                if Task.isCancelled { return }

                let snap: (hasRing: Bool, suspended: Bool, hash: UInt64, seq: UInt64, idleSeq: UInt64, hasDirty: Bool) = lock.withLock {
                    (liveStream != nil, isStreamSuspended, latestRawHash, rawFrameSeq, idleEventSeq, pendingDirtyNormalizedTopLeft != nil)
                }
                guard snap.hasRing && !snap.suspended else { return }

                let afterNow = CFAbsoluteTimeGetCurrent()
                if snap.seq != lastSeq {
                    lastSeq = snap.seq
                    lastIdleSeq = snap.idleSeq
                    if !sawChange {
                        let hashChanged = baselineHash != 0 && (snap.hash ^ baselineHash).nonzeroBitCount > 2
                        let dirtyChanged = snap.hasDirty && baselineHash != 0 && snap.hash != baselineHash
                        if hashChanged || dirtyChanged {
                            sawChange = true
                            stableHash = snap.hash
                            lastChangeAt = afterNow
                            continuousMotionFrames = 0
                        } else if afterNow >= startTime + noChangeCapSec {
                            return
                        }
                    } else {
                        if (snap.hash ^ stableHash).nonzeroBitCount <= 2 {
                            return
                        } else {
                            stableHash = snap.hash
                            lastChangeAt = afterNow
                            continuousMotionFrames += 1
                            // Cap cleanly when live video / animations mutate every compositor frame
                            if continuousMotionFrames >= 4 {
                                return
                            }
                        }
                    }
                } else if snap.idleSeq != lastIdleSeq {
                    lastIdleSeq = snap.idleSeq
                    // Compositor explicitly confirmed no pixel changes via `SCFrameStatus.idle`.
                    if sawChange { return }
                    let minNoOpWait = min(Double(initialDelayMs) / 1000.0, 0.18)
                    if afterNow - startTime >= minNoOpWait {
                        return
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

    private func lookupCachedImageAndObservations(
        for frame: CapturedFrame
    ) -> (cgImage: CGImage, observations: [VNRecognizedTextObservation]?)? {
        lock.withLock {
            if let snap = ocrSnapshotCache.last(where: { $0.frameID == frame.id && $0.logicalBounds == frame.logicalBounds }) {
                return (snap.cgImage, snap.observations)
            }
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
    }

    /// Returns global top-left logical OCR text-line boxes for `frame` by reusing cached Vision observations
    /// (~0.2 ms when Privacy Shield already ran OCR on that exact frame, or one fast ANE pass otherwise).
    /// Checks the frame-ID-keyed 2-entry `ocrSnapshotCache` first so it still succeeds right after
    /// `invalidateBufferedFrame()` invalidates the live ring buffer!
    public func textLineRects(for frame: CapturedFrame, privacyShieldEnabled: Bool = true) -> [OCRHit] {
        guard frame.logicalBounds.width > 0, frame.logicalBounds.height > 0 else { return [] }
        guard let matched = lookupCachedImageAndObservations(for: frame) else { return [] }

        let observations: [VNRecognizedTextObservation]
        if let cachedObs = matched.observations {
            observations = cachedObs
        } else {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .fast
            req.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: matched.cgImage, options: [:])
            try? handler.perform([req])
            let fresh = (req.results as? [VNRecognizedTextObservation]) ?? []
            observations = fresh
            if !fresh.isEmpty {
                updateOCRSnapshotObservations(frameID: frame.id, observations: fresh)
            }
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

    /// Exact substring OCR lookup for annotations on `frame` using cached observations (`PrivacyRedactor.searchObservations`)
    /// with an `.accurate` Vision fallback on miss (scoped to a local crop around `nearLogicalPoint` when provided).
    /// Returns the global top-left logical bounding rect if within `maxDistance`.
    public func findSubstringRect(
        _ query: String,
        in frame: CapturedFrame,
        nearLogicalPoint: CGPoint?,
        maxDistance: CGFloat = 160,
        privacyShieldEnabled: Bool = true,
        excludedAppNames: Set<String> = []
    ) -> CGRect? {
        _ = excludedAppNames
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, frame.logicalBounds.width > 0, frame.logicalBounds.height > 0 else { return nil }
        guard let matched = lookupCachedImageAndObservations(for: frame) else { return nil }

        func acceptIfNear(_ hit: OCRHit?) -> CGRect? {
            guard let hit else { return nil }
            if let near = nearLogicalPoint, maxDistance > 0 {
                guard hypot(hit.center.x - near.x, hit.center.y - near.y) <= maxDistance else { return nil }
            }
            return hit.frame
        }

        if let cachedObs = matched.observations {
            let hit = PrivacyRedactor.searchObservations(
                cachedObs,
                query: q,
                logicalBounds: frame.logicalBounds,
                privacyShieldEnabled: privacyShieldEnabled,
                nearPoint: nearLogicalPoint
            )
            if let rect = acceptIfNear(hit) { return rect }
        } else {
            let fastReq = VNRecognizeTextRequest()
            fastReq.recognitionLevel = .fast
            fastReq.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: matched.cgImage, options: [:])
            if (try? handler.perform([fastReq])) != nil {
                let fresh = (fastReq.results as? [VNRecognizedTextObservation]) ?? []
                if !fresh.isEmpty {
                    updateOCRSnapshotObservations(frameID: frame.id, observations: fresh)
                    let hit = PrivacyRedactor.searchObservations(
                        fresh,
                        query: q,
                        logicalBounds: frame.logicalBounds,
                        privacyShieldEnabled: privacyShieldEnabled,
                        nearPoint: nearLogicalPoint
                    )
                    if let rect = acceptIfNear(hit) { return rect }
                }
            }
        }

        // Accurate fallback on miss: crop around `nearLogicalPoint` when available for speed and local disambiguation.
        if let near = nearLogicalPoint, frame.logicalBounds.contains(near) {
            let radius = max(maxDistance + 80, 260)
            let roiLogical = CGRect(x: near.x - radius, y: near.y - radius, width: radius * 2, height: radius * 2)
                .intersection(frame.logicalBounds)
            if !roiLogical.isNull, roiLogical.width >= 32, roiLogical.height >= 24 {
                let sx = CGFloat(matched.cgImage.width) / frame.logicalBounds.width
                let sy = CGFloat(matched.cgImage.height) / frame.logicalBounds.height
                let px = max(0, min(matched.cgImage.width - 1, Int(((roiLogical.minX - frame.logicalBounds.minX) * sx).rounded(.down))))
                let py = max(0, min(matched.cgImage.height - 1, Int(((roiLogical.minY - frame.logicalBounds.minY) * sy).rounded(.down))))
                let pw = max(1, min(matched.cgImage.width - px, Int((roiLogical.width * sx).rounded())))
                let ph = max(1, min(matched.cgImage.height - py, Int((roiLogical.height * sy).rounded())))
                if let cropped = matched.cgImage.cropping(to: CGRect(x: px, y: py, width: pw, height: ph)) {
                    let exactBounds = CGRect(
                        x: frame.logicalBounds.minX + CGFloat(px) / sx,
                        y: frame.logicalBounds.minY + CGFloat(py) / sy,
                        width: CGFloat(pw) / sx,
                        height: CGFloat(ph) / sy
                    )
                    let accHit = try? PrivacyRedactor.findNonSecretText(
                        q,
                        in: cropped,
                        logicalBounds: exactBounds,
                        privacyShieldEnabled: privacyShieldEnabled,
                        nearPoint: near,
                        recognitionLevel: .accurate
                    )
                    if let rect = acceptIfNear(accHit) { return rect }
                }
            }
        }

        let fullAccHit = try? PrivacyRedactor.findNonSecretText(
            q,
            in: matched.cgImage,
            logicalBounds: frame.logicalBounds,
            privacyShieldEnabled: privacyShieldEnabled,
            nearPoint: nearLogicalPoint,
            recognitionLevel: .accurate
        )
        return acceptIfNear(fullAccHit)
    }

    /// Detects the tightest UI rectangle/card/image near `nearLogicalPoint` in `frame` using `VNDetectRectanglesRequest`
    /// (for snapping annotations onto non-text shapes). Returns global top-left logical rect.
    public func detectRectangleRect(
        nearLogicalPoint: CGPoint,
        in frame: CapturedFrame,
        maxDistance: CGFloat = 180
    ) -> CGRect? {
        let bounds = frame.logicalBounds
        guard bounds.width > 0, bounds.height > 0, bounds.contains(nearLogicalPoint) else { return nil }
        guard let matched = lookupCachedImageAndObservations(for: frame) else { return nil }

        let req = VNDetectRectanglesRequest()
        req.maximumObservations = 12
        req.minimumConfidence = 0.5
        req.minimumSize = 0.03
        req.minimumAspectRatio = 0.15
        req.quadratureTolerance = 25.0

        let handler = VNImageRequestHandler(cgImage: matched.cgImage, options: [:])
        guard (try? handler.perform([req])) != nil,
              let results = req.results as? [VNRectangleObservation],
              !results.isEmpty else {
            return nil
        }

        let frameArea = bounds.width * bounds.height
        var containing: [CGRect] = []
        var nearby: [(rect: CGRect, dist: CGFloat)] = []
        for obs in results {
            let bb = obs.boundingBox
            let rect = CGRect(
                x: bounds.origin.x + bb.origin.x * bounds.width,
                y: bounds.origin.y + (1.0 - bb.origin.y - bb.height) * bounds.height,
                width: bb.width * bounds.width,
                height: bb.height * bounds.height
            )
            guard rect.width >= 16, rect.height >= 16 else { continue }
            guard rect.width * rect.height <= frameArea * 0.90 else { continue }
            if rect.contains(nearLogicalPoint) {
                containing.append(rect)
            } else if maxDistance > 0 {
                let d = hypot(rect.midX - nearLogicalPoint.x, rect.midY - nearLogicalPoint.y)
                if d <= maxDistance {
                    nearby.append((rect, d))
                }
            }
        }
        if let tightest = containing.min(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
            return tightest
        }
        return nearby.min(by: { $0.dist < $1.dist })?.rect
    }

    private static func downscaleImage(_ image: CGImage, maxWidth: Int) -> CGImage {
        guard maxWidth >= 320, image.width > maxWidth else { return image }
        let scale = CGFloat(maxWidth) / CGFloat(image.width)
        let newW = max(2, Int((CGFloat(image.width) * scale).rounded()))
        let newH = max(2, Int((CGFloat(image.height) * scale).rounded()))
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
        excludedAppNames: Set<String> = [],
        allowAccurateFallback: Bool = true
    ) async throws -> OCRHit? {
        let excludedKey = Self.excludedAppsCacheKey(privacyShieldEnabled: privacyShieldEnabled, excludedAppNames: excludedAppNames)
        let targetMonitorPoint: CGPoint? = {
            if let wf = windowFrame, wf.width > 0, wf.height > 0 {
                return CGPoint(x: wf.midX, y: wf.midY)
            }
            return cursor
        }()
        let snap: (
            streamHealthy: Bool,
            liveBounds: CGRect,
            raw: RawBufferedFrame?,
            mat: MaterializedFrame?,
            rawSeq: UInt64
        ) = lock.withLock {
            let healthy = (liveStream != nil) && !isStreamSuspended && !isRetargetingDisplay && (awaitingPostActionSince == nil)
            return (healthy, liveDisplayBounds, latestRaw, latestMaterialized, rawFrameSeq)
        }
        var triedFastRing = false

        if snap.streamHealthy,
           let m = snap.mat,
           m.rawFrameSeq == snap.rawSeq,
           m.privacyEnabled == privacyShieldEnabled,
           m.excludedAppsKey == excludedKey,
           m.logicalBounds == snap.liveBounds,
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
        } else if snap.streamHealthy,
                  let raw = snap.raw,
                  raw.excludedAppsKey == excludedKey,
                  !raw.logicalBounds.isEmpty,
                  raw.logicalBounds == snap.liveBounds,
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

        if triedFastRing && !allowAccurateFallback {
            return nil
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
        guard allowAccurateFallback else { return nil }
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

    /// Shared top-down 32BGRA strided 9×8 luma dHash kernel (2×2 sub-samples per cell, `(29*B + 150*G + 77*R) >> 8`,
    /// bit set when `prevLuma > currLuma` -> bright-left to dark-right yields `UInt64.max`, reversed yields `0`).
    private static func computeDHash(
        bgraBytes bytes: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> UInt64 {
        guard width >= 9, height >= 8, bytesPerRow >= width * 4 else { return 0 }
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
        return computeDHash(
            bgraBytes: baseAddr.assumingMemoryBound(to: UInt8.self),
            width: width,
            height: height,
            bytesPerRow: bytesPerRow
        )
    }

    /// Unified 9×8 dHash for `CGImage` sharing the exact same strided BGRA luma kernel as `computeDHash(pixelBuffer:)`
    /// (preserving `image.colorSpace` when RGB so identical pixels yield bit-for-bit identical hashes, and cleanly
    /// honoring `CGImage.cropping(to:)` sub-image offsets).
    public static func computeDHash(_ image: CGImage) -> UInt64 {
        let srcW = image.width
        let srcH = image.height
        guard srcW >= 9, srcH >= 8 else { return 0 }

        let targetW: Int
        let targetH: Int
        let maxPixels = 4_194_304
        if srcW * srcH <= maxPixels {
            targetW = srcW
            targetH = srcH
        } else {
            let scale = sqrt(Double(maxPixels) / Double(srcW * srcH))
            targetW = max(9, Int((Double(srcW) * scale).rounded()))
            targetH = max(8, Int((Double(srcH) * scale).rounded()))
        }

        let bytesPerRow = targetW * 4
        var bgra = [UInt8](repeating: 0, count: bytesPerRow * targetH)
        let fallbackCS = CGColorSpaceCreateDeviceRGB()
        let preferredCS: CGColorSpace = {
            if let cs = image.colorSpace, cs.model == .rgb { return cs }
            return fallbackCS
        }()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue

        return bgra.withUnsafeMutableBufferPointer { buf -> UInt64 in
            guard let base = buf.baseAddress else { return 0 }
            let ctx = CGContext(
                data: base,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: preferredCS,
                bitmapInfo: bitmapInfo
            ) ?? CGContext(
                data: base,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: fallbackCS,
                bitmapInfo: bitmapInfo
            )
            guard let ctx else { return 0 }
            ctx.interpolationQuality = (targetW == srcW && targetH == srcH) ? .none : .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            return computeDHash(bgraBytes: UnsafePointer(base), width: targetW, height: targetH, bytesPerRow: bytesPerRow)
        }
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
