import Accelerate
import CoreAudio
@preconcurrency import CoreML
import Darwin
import FluidAudio
import Foundation
import os

private struct SpeechEnhanceJob: Sendable {
    let mic: [Float]
    let referenceWindow: [Float]
    let needsReset: Bool
    let onOutput: @Sendable ([Float]) -> Void
}

/// Optional, strictly opt-in (default OFF) neural acoustic echo cancellation (AEC) & noise suppression
/// wrapping `FluidAudio.LocalVqeManager` (`v1.3`, `.realtime16ms`, `.cpuOnly`, 256-sample hop at 16 kHz)
/// paired with `SystemAudioLoopback` (macOS 14.2+ Core Audio Process Tap).
///
/// - `LocalVqeManager` is NOT gated behind any FluidAudio SwiftPM trait in 0.18.7, so it compiles directly
///   under `Package.swift`'s `traits: []`.
/// - Zero silent downloads and 0% CPU when disabled, unloaded, headphones are active, or far-end speaker
///   loopback RMS is below `0.002`.
/// - Because `LocalVqeStream.enhance` is `async`, real-time audio callers should use
///   `enqueueAndEnhance(_:onOutput:)` so the CoreAudio tap thread never blocks or reorders chunks.
@MainActor
public final class SpeechEnhancerController {
    public static let shared = SpeechEnhancerController()

    public nonisolated static let sampleRate: Int = LocalVqeManager.sampleRate // 16_000
    public nonisolated static let hopSize: Int = LocalVqeManager.hopSize       // 256 (16 ms)
    public nonisolated static let minReferenceRMS: Float = 0.002
    public nonisolated static let defaultMinLag: Int = 160                     // 10 ms at 16 kHz
    public nonisolated static let defaultMaxLag: Int = 1120                    // 70 ms at 16 kHz
    private nonisolated static let idleResetGapSeconds: CFAbsoluteTime = 1.0
    private nonisolated static let delayReestimateIntervalSeconds: CFAbsoluteTime = 1.0
    private nonisolated static let delayWindowSamples: Int = 4_096             // 256 ms

    public nonisolated static let defaultConfig = LocalVqeConfig(
        variant: .v13,
        chunk: .realtime16ms,
        computeUnits: .cpuOnly
    )

    private struct AudioPathState: Sendable {
        var enabled: Bool = false
        var isReady: Bool = false
        var headphonesActive: Bool = false
        var lastActiveTime: CFAbsoluteTime = 0
        var pendingReset: Bool = false
        var continuation: AsyncStream<SpeechEnhanceJob>.Continuation?
    }

    private nonisolated let audioState = OSAllocatedUnfairLock(initialState: AudioPathState())
    private nonisolated let loopback: SystemAudioLoopback
    private nonisolated let routeMonitor = AudioOutputRouteMonitor()
    private nonisolated let worker = SpeechEnhancerWorker(config: SpeechEnhancerController.defaultConfig)

    private var activeDownloadTask: Task<Bool, Never>?
    private var loadTask: Task<Void, Never>?

    public private(set) var isModelInstalled: Bool = false
    public private(set) var isDownloading: Bool = false
    public private(set) var statusNote: String = ""
    public var onStateChanged: (@MainActor () -> Void)?

    /// Opt-in toggle (default `false`). Lock-backed for safe non-main reads.
    public nonisolated var isEnabled: Bool {
        get { audioState.withLock { $0.enabled } }
        set {
            let changed = audioState.withLock { s -> Bool in
                guard s.enabled != newValue else { return false }
                s.enabled = newValue
                return true
            }
            if changed {
                Task { @MainActor [weak self] in
                    self?.applyEnabledTransition(newValue)
                }
            }
        }
    }

    /// `true` when the LocalVQE model & streaming pipeline are loaded and ready.
    public nonisolated var isReady: Bool {
        audioState.withLock { $0.isReady }
    }

    /// Lock-backed ~4 ns fast-path gate for the audio capture thread (`false` when off, not ready, or on headphones).
    public nonisolated var isActiveForAudioPath: Bool {
        audioState.withLock { $0.enabled && $0.isReady && !$0.headphonesActive }
    }

    private convenience init() {
        self.init(loopback: SystemAudioLoopback.shared)
    }

    internal init(loopback: SystemAudioLoopback) {
        self.loopback = loopback
        self.isModelInstalled = Self.isModelCachedOnDisk()
    }

    // MARK: - Paths & Cache Inspection

    public nonisolated static func cachedModelDirectory() -> URL {
        MLModelConfigurationUtils.defaultModelsDirectory(for: .localVqe)
    }

    public nonisolated static func cachedModelFileName() -> String {
        ModelNames.LocalVQE.modelFile(variant: defaultConfig.variant, chunk: defaultConfig.chunk)
    }

    public nonisolated static func cachedModelURL() -> URL {
        cachedModelDirectory().appendingPathComponent(cachedModelFileName(), isDirectory: true)
    }

    public nonisolated static func isModelCachedOnDisk() -> Bool {
        let dir = cachedModelURL()
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent("coremldata.bin").path) else {
            return false
        }
        return !containsPartialFile(in: dir)
    }

    private nonisolated static func containsPartialFile(in directory: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        for case let url as URL in enumerator {
            if url.pathExtension == "partial" {
                return true
            }
        }
        return false
    }

    // MARK: - Lifecycle & Download

    /// Starts/stops `SystemAudioLoopback` and loads/unloads `LocalVqeManager` lazily (never silently downloads).
    public func setEnabled(_ enabled: Bool) {
        let effective = enabled && SystemAudioLoopback.isSupported
        audioState.withLock { $0.enabled = effective }
        if enabled && !SystemAudioLoopback.isSupported {
            statusNote = "System audio echo cancellation requires macOS 14.2 or later."
        }
        applyEnabledTransition(effective)
    }

    private func applyEnabledTransition(_ enabled: Bool) {
        loadTask?.cancel()
        loadTask = nil

        if enabled {
            isModelInstalled = Self.isModelCachedOnDisk()
            guard isModelInstalled else {
                onStateChanged?()
                return
            }
            let modelDir = Self.cachedModelDirectory()
            loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = await self.worker.loadFromLocalDirectory(modelDir)
                guard !Task.isCancelled else { return }
                guard loaded, self.isEnabled else {
                    if loaded {
                        await self.worker.unload()
                    }
                    self.audioState.withLock { $0.isReady = false }
                    self.onStateChanged?()
                    return
                }
                await self.activateRuntimePipeline()
            }
        } else {
            routeMonitor.stop()
            loopback.stop()
            let prevCont: AsyncStream<SpeechEnhanceJob>.Continuation? = audioState.withLock { s in
                let old = s.continuation
                s.continuation = nil
                s.isReady = false
                s.lastActiveTime = 0
                s.pendingReset = false
                return old
            }
            prevCont?.finish()
            let w = worker
            Task.detached(priority: .utility) {
                await w.unload()
            }
            onStateChanged?()
        }
    }

    private func activateRuntimePipeline() async {
        let headphones = AudioOutputRouteMonitor.detectHeadphonesActive()
        audioState.withLock { $0.headphonesActive = headphones }
        routeMonitor.start { [weak self] in
            self?.resetDelayAndState()
        }

        let started = loopback.start { [weak self] message in
            Task { @MainActor in
                self?.statusNote = message
                self?.onStateChanged?()
            }
        }
        guard started else {
            routeMonitor.stop()
            await worker.unload()
            audioState.withLock { $0.isReady = false }
            onStateChanged?()
            return
        }

        let (stream, cont) = AsyncStream<SpeechEnhanceJob>.makeStream(bufferingPolicy: .bufferingNewest(16))
        let prevCont: AsyncStream<SpeechEnhanceJob>.Continuation? = audioState.withLock { s in
            guard s.enabled else { return nil }
            let old = s.continuation
            s.continuation = cont
            s.isReady = true
            s.lastActiveTime = 0
            s.pendingReset = true
            return old
        }
        prevCont?.finish()

        if audioState.withLock({ !$0.enabled }) {
            cont.finish()
            loopback.stop()
            routeMonitor.stop()
            await worker.unload()
            onStateChanged?()
            return
        }

        await worker.startConsuming(stream: stream)
        statusNote = ""
        onStateChanged?()
    }

    /// Explicitly downloads and compiles `localvqe-v1.3-4.8M-16ms.mlmodelc` (~19 MB) via `LocalVqeManager`.
    public func downloadModelIfNeeded(progress: (@MainActor (String) -> Void)? = nil) async -> Bool {
        if let existing = activeDownloadTask {
            return await existing.value
        }

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            self.isDownloading = true
            self.statusNote = "Preparing echo cancellation model…"
            progress?(self.statusNote)
            self.onStateChanged?()

            defer {
                self.isDownloading = false
                self.activeDownloadTask = nil
                self.isModelInstalled = Self.isModelCachedOnDisk()
                self.onStateChanged?()
            }

            let fileName = Self.cachedModelFileName()
            let resolvedURL = try? ModelRegistry.resolveModel(
                Repo.localVqe.remotePath,
                fileName,
                revision: Repo.localVqe.revision
            )
            guard SmartTurnController.isTrustedDownloadURL(resolvedURL) else {
                let msg = "Blocked untrusted model registry URL."
                self.statusNote = msg
                progress?(msg)
                return false
            }

            let handler: ProgressHandler = { [weak self] snap in
                let label = Self.formatProgress(snap)
                Task { @MainActor in
                    self?.statusNote = label
                    progress?(label)
                }
            }

            let ok = await self.worker.downloadAndLoad(progressHandler: handler)
            guard ok else {
                let msg = "Failed to download echo cancellation model."
                self.statusNote = msg
                progress?(msg)
                self.audioState.withLock { $0.isReady = false }
                return false
            }

            if self.isEnabled && SystemAudioLoopback.isSupported {
                await self.activateRuntimePipeline()
            } else {
                // Keep 0 MB RAM while disabled; `setEnabled(true)` reloads lazily from disk.
                await self.worker.unload()
                self.audioState.withLock { $0.isReady = false }
                self.statusNote = ""
            }
            progress?("Echo cancellation model ready.")
            return true
        }

        activeDownloadTask = task
        return await task.value
    }

    private nonisolated static func formatProgress(_ progress: DownloadProgress) -> String {
        switch progress.phase {
        case .listing:
            return "Checking LocalVQE files…"
        case .downloading(let completedFiles, let totalFiles):
            let pct = Int(min(100.0, max(0.0, (progress.fractionCompleted * 100.0).rounded())))
            if totalFiles > 0 {
                return "Downloading LocalVQE (\(pct)%, \(completedFiles)/\(totalFiles))…"
            }
            return "Downloading LocalVQE (\(pct)%)…"
        case .compiling(let modelName):
            return "Compiling \(modelName)…"
        }
    }

    // MARK: - Audio Path

    /// Resets acoustic delay estimate, refreshes headphone-route detection, and clears `LocalVqeStream` state.
    /// Call on audio route changes or capture/playback discontinuities.
    public nonisolated func resetDelayAndState() {
        let headphones = AudioOutputRouteMonitor.detectHeadphonesActive()
        let isReadyNow = audioState.withLock { s -> Bool in
            s.headphonesActive = headphones
            s.pendingReset = true
            s.lastActiveTime = 0
            return s.isReady
        }
        if isReadyNow {
            Task.detached(priority: .utility) { [weak self] in
                await self?.worker.resetState()
            }
        }
    }

    /// Synchronous, non-blocking fast-path check for 16 kHz mono Float32 mic frames.
    /// Returns `mic16k` untouched in ~10 ns when disabled, not ready, on headphones, or when loopback
    /// RMS is `< 0.002`. Because `LocalVqeStream.enhance` is `async`, callers wanting the neural-enhanced
    /// waveform should invoke `enqueueAndEnhance(_:onOutput:)` (or `enhanceAsync(_:)`).
    public nonisolated func enhanceIfActive(_ mic16k: [Float]) -> [Float] {
        guard !mic16k.isEmpty,
              isActiveForAudioPath,
              loopback.latestRMSIfFresh() >= Self.minReferenceRMS else {
            return mic16k
        }
        // Keep the caller's real-time thread completely non-blocking by returning `mic16k` immediately;
        // feed the serialized background stream only via `enqueueAndEnhance(_:onOutput:)`.
        return mic16k
    }

    /// Non-blocking entry point safe to invoke from a CoreAudio input tap.
    /// Passes `mic16k` directly to `onOutput` with 0% neural CPU when off, not ready, headphones are active,
    /// or far-end speaker RMS `< 0.002`. Otherwise enqueues onto the single serialized `LocalVqeStream` consumer.
    public nonisolated func enqueueAndEnhance(
        _ mic16k: [Float],
        onOutput: @escaping @Sendable ([Float]) -> Void
    ) {
        guard !mic16k.isEmpty else { return }

        let now = CFAbsoluteTimeGetCurrent()
        let gate: (cont: AsyncStream<SpeechEnhanceJob>.Continuation, needsReset: Bool)? = audioState.withLock { s in
            guard s.enabled, s.isReady, !s.headphonesActive, let c = s.continuation else {
                return nil
            }
            return (c, s.pendingReset)
        }
        let latestRMS = loopback.latestRMSIfFresh()
        guard let gate, latestRMS >= Self.minReferenceRMS else {
            onOutput(mic16k)
            return
        }

        let neededRef = max(Self.delayWindowSamples, mic16k.count) + Self.defaultMaxLag + 256
        let refSnap = loopback.readRecent(count: neededRef)
        guard max(refSnap.rms, latestRMS) >= Self.minReferenceRMS, !refSnap.samples.isEmpty else {
            onOutput(mic16k)
            return
        }

        let shouldReset: Bool = audioState.withLock { s in
            let gapReset = s.lastActiveTime > 0 && (now - s.lastActiveTime) > Self.idleResetGapSeconds
            let flag = s.pendingReset || gapReset || gate.needsReset
            s.pendingReset = false
            s.lastActiveTime = now
            return flag
        }

        gate.cont.yield(SpeechEnhanceJob(
            mic: mic16k,
            referenceWindow: refSnap.samples,
            needsReset: shouldReset,
            onOutput: onOutput
        ))
    }

    // MARK: - Pure Delay Estimation & Reference Alignment

    /// Estimates the acoustic loudspeaker-to-microphone delay (in 16 kHz samples, within `minLag...maxLag`)
    /// using normalized cross-correlation with `O(1)` prefix-sum energy normalization.
    ///
    /// Both `mic` and `reference` are assumed to end at the same wall-clock instant ("now"), such that
    /// `mic[m] ≈ reference[(reference.count - mic.count) + m - lag]`.
    public nonisolated static func estimateDelaySamples(
        mic: [Float],
        reference: [Float],
        minLag: Int = 160,
        maxLag: Int = 1120
    ) -> Int {
        let lo = max(0, min(minLag, maxLag))
        let hi = max(lo, maxLag)
        guard !mic.isEmpty, !reference.isEmpty else { return lo }

        // Cap correlation window to the most recent 4,096 samples (256 ms) for bounded latency.
        let micSlice: [Float]
        let refSlice: [Float]
        if mic.count > delayWindowSamples {
            let mStart = mic.count - delayWindowSamples
            micSlice = Array(mic[mStart...])
            let keepRef = min(reference.count, delayWindowSamples + hi)
            refSlice = Array(reference[(reference.count - keepRef)...])
        } else {
            micSlice = mic
            let keepRef = min(reference.count, mic.count + hi)
            refSlice = Array(reference[(reference.count - keepRef)...])
        }

        let mCount = micSlice.count
        let rCount = refSlice.count
        let minOverlap = min(64, mCount)
        guard minOverlap > 0 else { return lo }

        var micPrefix = [Double](repeating: 0, count: mCount + 1)
        for i in 0..<mCount {
            let v = Double(micSlice[i])
            micPrefix[i + 1] = micPrefix[i] + v * v
        }
        var refPrefix = [Double](repeating: 0, count: rCount + 1)
        for i in 0..<rCount {
            let v = Double(refSlice[i])
            refPrefix[i + 1] = refPrefix[i] + v * v
        }

        func correlation(at lag: Int, micPtr: UnsafePointer<Float>, refPtr: UnsafePointer<Float>) -> Double {
            let shift = rCount - mCount - lag
            let mStart = max(0, -shift)
            let mEnd = min(mCount, rCount - shift)
            let overlap = mEnd - mStart
            guard overlap >= minOverlap else { return -.infinity }
            let rStart = mStart + shift
            let rEnd = mEnd + shift
            let eMic = micPrefix[mEnd] - micPrefix[mStart]
            let eRef = refPrefix[rEnd] - refPrefix[rStart]
            guard eMic > 1e-12 && eRef > 1e-12 else { return -.infinity }
            var dot: Float = 0
            vDSP_dotpr(micPtr.advanced(by: mStart), 1, refPtr.advanced(by: rStart), 1, &dot, vDSP_Length(overlap))
            return Double(dot) / sqrt(eMic * eRef)
        }

        var bestLag = lo
        var bestScore = -Double.infinity

        micSlice.withUnsafeBufferPointer { mBuf in
            refSlice.withUnsafeBufferPointer { rBuf in
                guard let mPtr = mBuf.baseAddress, let rPtr = rBuf.baseAddress else { return }
                let lagSpan = hi - lo + 1
                // Use unit lag step for typical 10-70 ms spans (exact even for narrow impulses);
                // fall back to coarse-to-fine stride 4 only for unusually wide search ranges.
                if lagSpan <= 1200 {
                    for lag in lo...hi {
                        let score = correlation(at: lag, micPtr: mPtr, refPtr: rPtr)
                        if score > bestScore {
                            bestScore = score
                            bestLag = lag
                        }
                    }
                } else {
                    var coarseLag = lo
                    var coarseScore = -Double.infinity
                    var lag = lo
                    while lag <= hi {
                        let score = correlation(at: lag, micPtr: mPtr, refPtr: rPtr)
                        if score > coarseScore {
                            coarseScore = score
                            coarseLag = lag
                        }
                        lag += 4
                    }
                    let refineLo = max(lo, coarseLag - 4)
                    let refineHi = min(hi, coarseLag + 4)
                    for rLag in refineLo...refineHi {
                        let score = correlation(at: rLag, micPtr: mPtr, refPtr: rPtr)
                        if score > bestScore {
                            bestScore = score
                            bestLag = rLag
                        }
                    }
                }
            }
        }

        return bestScore > 1e-6 ? bestLag : lo
    }

    /// Slices `count` samples from `reference` shifted back by `delaySamples` relative to the end of
    /// `reference`, zero-padding on the left when `reference` does not extend far enough back.
    public nonisolated static func alignedReference(
        reference: [Float],
        delaySamples: Int,
        count: Int
    ) -> [Float] {
        guard count > 0 else { return [] }
        let delay = max(0, delaySamples)
        var out = [Float](repeating: 0, count: count)
        let start = reference.count - count - delay
        let dstStart = max(0, -start)
        let srcStart = start + dstStart
        let copyCount = min(count - dstStart, reference.count - srcStart)
        if copyCount > 0 {
            out.withUnsafeMutableBufferPointer { dstBuf in
                reference.withUnsafeBufferPointer { srcBuf in
                    guard let dst = dstBuf.baseAddress, let src = srcBuf.baseAddress else { return }
                    _ = memcpy(
                        dst.advanced(by: dstStart),
                        src.advanced(by: srcStart),
                        copyCount * MemoryLayout<Float>.stride
                    )
                }
            }
        }
        return out
    }

}

// MARK: - Serialized Worker

private actor SpeechEnhancerWorker {
    private let config: LocalVqeConfig
    private var manager: LocalVqeManager?
    private var stream: LocalVqeStream?
    private var consumerTask: Task<Void, Never>?

    private var micHistory: [Float] = []
    private var estimatedDelaySamples: Int = 480 // ~30 ms initial estimate
    private var lastDelayEstimateTime: CFAbsoluteTime = 0

    init(config: LocalVqeConfig) {
        self.config = config
    }

    func loadFromLocalDirectory(_ directory: URL) async -> Bool {
        if manager != nil && stream != nil { return true }
        do {
            let mgr = try LocalVqeManager(config: config, modelDirectory: directory)
            let st = try await mgr.makeStream()
            self.manager = mgr
            self.stream = st
            return true
        } catch {
            self.manager = nil
            self.stream = nil
            return false
        }
    }

    func downloadAndLoad(progressHandler: ProgressHandler?) async -> Bool {
        if manager != nil && stream != nil { return true }
        do {
            let mgr = try await LocalVqeManager(config: config, progressHandler: progressHandler)
            let st = try await mgr.makeStream()
            self.manager = mgr
            self.stream = st
            return true
        } catch {
            self.manager = nil
            self.stream = nil
            return false
        }
    }

    func startConsuming(stream jobStream: AsyncStream<SpeechEnhanceJob>) {
        consumerTask?.cancel()
        consumerTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await job in jobStream {
                if Task.isCancelled { break }
                guard let self else { break }
                await self.process(job)
            }
        }
    }

    func resetState() async {
        micHistory.removeAll(keepingCapacity: true)
        estimatedDelaySamples = 480
        lastDelayEstimateTime = 0
        if let stream {
            try? await stream.reset()
        }
    }

    func unload() {
        consumerTask?.cancel()
        consumerTask = nil
        stream = nil
        manager = nil
        micHistory.removeAll(keepingCapacity: false)
        estimatedDelaySamples = 480
        lastDelayEstimateTime = 0
    }

    private func process(_ job: SpeechEnhanceJob) async {
        guard let stream else {
            job.onOutput(job.mic)
            return
        }

        if job.needsReset {
            micHistory.removeAll(keepingCapacity: true)
            lastDelayEstimateTime = 0
            try? await stream.reset()
        }

        micHistory.append(contentsOf: job.mic)
        let cap = 4_096
        if micHistory.count > cap {
            micHistory.removeFirst(micHistory.count - cap)
        }

        let now = CFAbsoluteTimeGetCurrent()
        if micHistory.count >= 512,
           (lastDelayEstimateTime == 0 || (now - lastDelayEstimateTime) >= 1.0) {
            estimatedDelaySamples = SpeechEnhancerController.estimateDelaySamples(
                mic: micHistory,
                reference: job.referenceWindow,
                minLag: SpeechEnhancerController.defaultMinLag,
                maxLag: SpeechEnhancerController.defaultMaxLag
            )
            lastDelayEstimateTime = now
        }

        let alignedRef = SpeechEnhancerController.alignedReference(
            reference: job.referenceWindow,
            delaySamples: estimatedDelaySamples,
            count: job.mic.count
        )

        do {
            let enhanced = try await stream.enhance(mic: job.mic, reference: alignedRef)
            if !enhanced.isEmpty {
                job.onOutput(enhanced)
            }
        } catch {
            // Fail open to unmodified mic audio on transient inference error.
            lastDelayEstimateTime = 0
            job.onOutput(job.mic)
        }
    }
}

/// Lightweight CoreAudio output-route listener that detects headphone vs built-in speaker routes
/// so `SpeechEnhancerController` skips AEC completely (0% CPU) when headphones are active.
private final class AudioOutputRouteMonitor: @unchecked Sendable {
    private static let headphonesDataSource: UInt32 = 0x6864_706E // 'hdpn'

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.kenveroworks.benson.audioroute", qos: .utility)
    private var defaultDeviceBlock: AudioObjectPropertyListenerBlock?
    private var dataSourceBlock: AudioObjectPropertyListenerBlock?
    private var observedDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)

    deinit {
        stop()
    }

    func start(onChange: @escaping @Sendable () -> Void) {
        stop()

        let sysBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.reattachDataSourceListener(onChange: onChange)
            onChange()
        }
        var sysAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &sysAddr,
            queue,
            sysBlock
        ) == noErr {
            lock.withLock { defaultDeviceBlock = sysBlock }
        }
        reattachDataSourceListener(onChange: onChange)
    }

    func stop() {
        let state: (sysBlock: AudioObjectPropertyListenerBlock?, dsBlock: AudioObjectPropertyListenerBlock?, dev: AudioObjectID) =
            lock.withLock {
                let s = (defaultDeviceBlock, dataSourceBlock, observedDeviceID)
                defaultDeviceBlock = nil
                dataSourceBlock = nil
                observedDeviceID = AudioObjectID(kAudioObjectUnknown)
                return s
            }
        if let sysBlock = state.sysBlock {
            var sysAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &sysAddr,
                queue,
                sysBlock
            )
        }
        if let dsBlock = state.dsBlock, state.dev != AudioObjectID(kAudioObjectUnknown) {
            var dsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(state.dev, &dsAddr, queue, dsBlock)
        }
    }

    private func reattachDataSourceListener(onChange: @escaping @Sendable () -> Void) {
        let old: (block: AudioObjectPropertyListenerBlock?, dev: AudioObjectID) = lock.withLock {
            let o = (dataSourceBlock, observedDeviceID)
            dataSourceBlock = nil
            observedDeviceID = AudioObjectID(kAudioObjectUnknown)
            return o
        }
        if let block = old.block, old.dev != AudioObjectID(kAudioObjectUnknown) {
            var dsAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(old.dev, &dsAddr, queue, block)
        }

        let currentDev = Self.defaultOutputDeviceID()
        guard currentDev != AudioObjectID(kAudioObjectUnknown) else { return }

        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let dsBlock: AudioObjectPropertyListenerBlock = { _, _ in
            onChange()
        }
        if AudioObjectAddPropertyListenerBlock(currentDev, &dsAddr, queue, dsBlock) == noErr {
            lock.withLock {
                dataSourceBlock = dsBlock
                observedDeviceID = currentDev
            }
        }
    }

    static func detectHeadphonesActive() -> Bool {
        let deviceID = defaultOutputDeviceID()
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return false }

        var transport: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &transportAddr, 0, nil, &transportSize, &transport) == noErr {
            if transport == UInt32(kAudioDeviceTransportTypeBluetooth)
                || transport == UInt32(kAudioDeviceTransportTypeBluetoothLE) {
                return true
            }
            if transport == UInt32(kAudioDeviceTransportTypeBuiltIn) {
                var dataSource: UInt32 = 0
                var dsSize = UInt32(MemoryLayout<UInt32>.size)
                var dsAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDataSource,
                    mScope: kAudioObjectPropertyScopeOutput,
                    mElement: kAudioObjectPropertyElementMain
                )
                if AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr {
                    return dataSource == headphonesDataSource
                }
            }
        }

        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &name) == noErr,
           let cf = name?.takeRetainedValue() {
            let lower = (cf as String).lowercased()
            let tokens = ["headphone", "airpod", "earpod", "headset", "beats", "earbud", "buds"]
            if tokens.contains(where: { lower.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func defaultOutputDeviceID() -> AudioObjectID {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : AudioObjectID(kAudioObjectUnknown)
    }
}
