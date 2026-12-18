import Accelerate
@preconcurrency import CoreML
import Darwin
import FluidAudio
import Foundation
import os

/// Off-MainActor CoreML Silero VAD wrapper built on `FluidAudio.VadManager`:
/// - Strictly loads ONLY from already-cached local `.mlmodelc` on launch (zero silent downloads!)
/// - Offers explicit 1-click download from Settings (`downloadAndLoad()`)
/// - Exposes lock-free `OSAllocatedUnfairLock` speech state (`isReadyForAudioTap`, `latestSnapshot`)
///   so CoreAudio's realtime input tap NEVER blocks or touches `@MainActor`
/// - Falls back seamlessly to Jarvis's capped hysteresis RMS VAD whenever disabled or uncached.
public final class SileroVADController: @unchecked Sendable {
    public static let shared = SileroVADController()

    public struct Snapshot: Sendable, Equatable {
        public let isReady: Bool
        public let isVoiceActive: Bool
        public let probability: Float
        public let updatedAt: CFAbsoluteTime
        public let lastSpeechAt: CFAbsoluteTime

        public init(
            isReady: Bool,
            isVoiceActive: Bool,
            probability: Float,
            updatedAt: CFAbsoluteTime,
            lastSpeechAt: CFAbsoluteTime = 0
        ) {
            self.isReady = isReady
            self.isVoiceActive = isVoiceActive
            self.probability = probability
            self.updatedAt = updatedAt
            self.lastSpeechAt = lastSpeechAt
        }
    }

    /// Completed 4096-sample VAD chunks ready to yield *after* the caller releases any outer audio-tap lock.
    public struct PendingChunkBatch: Sendable {
        fileprivate let continuation: AsyncStream<[Float]>.Continuation?
        fileprivate let first: [Float]?
        fileprivate let overflow: [[Float]]

        public static let empty = PendingChunkBatch(continuation: nil, first: nil, overflow: [])

        public var isEmpty: Bool {
            first == nil
        }

        public func yield() {
            guard let continuation else { return }
            if let first {
                continuation.yield(first)
            }
            for chunk in overflow {
                continuation.yield(chunk)
            }
        }
    }

    private struct SendableFloatBuffer: @unchecked Sendable {
        let base: UnsafeBufferPointer<Float>
    }

    private struct TapState: Sendable {
        var enabled: Bool = true
        var isReady: Bool = false
        var isVoiceActive: Bool = false
        var probability: Float = 0
        var updatedAt: CFAbsoluteTime = 0
        var lastSpeechAt: CFAbsoluteTime = 0
        var continuation: AsyncStream<[Float]>.Continuation?
        var ring: [Float] = []
        var ringRead: Int = 0
        var ringWrite: Int = 0
        var ringCount: Int = 0

        mutating func resetRingCursors() {
            ringRead = 0
            ringWrite = 0
            ringCount = 0
        }
    }

    private let tapState = OSAllocatedUnfairLock(initialState: TapState())
    private let worker = SileroVADWorker()

    private init() {}

    /// Default FluidAudio cache location for Silero VAD CoreML bundle.
    public static func cachedModelURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(Repo.vad.folderName, isDirectory: true)
            .appendingPathComponent(ModelNames.VAD.sileroVadFile, isDirectory: true)
    }

    public static func isModelCachedOnDisk() -> Bool {
        guard let url = cachedModelURL() else { return false }
        let coremlData = url.appendingPathComponent("coremldata.bin")
        return FileManager.default.fileExists(atPath: coremlData.path)
    }

    /// Thread-safe ~4 ns readiness check safe on the real-time CoreAudio input tap thread.
    public var isReadyForAudioTap: Bool {
        tapState.withLock { $0.enabled && $0.isReady }
    }

    /// Thread-safe ~4 ns snapshot of the latest CoreML Silero neural VAD verdict.
    public var latestSnapshot: Snapshot {
        tapState.withLock { s in
            Snapshot(
                isReady: s.enabled && s.isReady,
                isVoiceActive: s.isVoiceActive,
                probability: s.probability,
                updatedAt: s.updatedAt,
                lastSpeechAt: s.lastSpeechAt
            )
        }
    }

    public func setEnabled(_ enabled: Bool) {
        tapState.withLock { s in
            s.enabled = enabled
            if !enabled {
                s.isVoiceActive = false
                s.probability = 0
                s.lastSpeechAt = 0
                s.resetRingCursors()
            }
        }
        if enabled {
            warmLoadIfCached()
        } else {
            Task.detached(priority: .utility) { [weak self] in
                await self?.stopWorker()
            }
        }
    }

    /// Gently normalizes quiet speech chunks without amplifying dead silence.
    /// Retained for compatibility/tests; the live Silero VAD feed passes raw high-pass-filtered samples directly
    /// so FluidAudio's Silero model receives natural amplitude information.
    public nonisolated static func normalizedChunkForVAD(_ chunk: [Float]) -> [Float] {
        guard !chunk.isEmpty else { return chunk }
        let n = vDSP_Length(chunk.count)
        var sumSq: Float = 0
        var maxAbs: Float = 0
        chunk.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_svesq(ptr, 1, &sumSq, n)
            vDSP_maxmgv(ptr, 1, &maxAbs, n)
        }
        let rms = sqrt(sumSq / Float(chunk.count))
        guard rms > 0.002 && rms < 0.08 && maxAbs > 0.002 else { return chunk }
        var gain = max(1.0, min(6.0, min(0.08 / rms, 0.90 / maxAbs)))
        guard gain > 1.05 else { return chunk }
        var out = [Float](repeating: 0, count: chunk.count)
        var lo: Float = -1.0
        var hi: Float = 1.0
        chunk.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                vDSP_vsmul(sp, 1, &gain, dp, 1, n)
                vDSP_vclip(dp, 1, &lo, &hi, dp, 1, n)
            }
        }
        return out
    }

    /// Copy 16 kHz mono Float32 samples into the pre-allocated fixed circular buffer (zero heap allocations
    /// until a full 4096-sample chunk completes) and return any ready chunks so callers holding an outer lock
    /// can call `.yield()` strictly after unlocking.
    public func enqueueAudioFloat16k(_ samples: UnsafeBufferPointer<Float>) -> PendingChunkBatch {
        guard !samples.isEmpty else { return .empty }
        let chunkSize = VadManager.chunkSize // 4096 samples (256 ms)
        let box = SendableFloatBuffer(base: samples)
        let sampleStride = MemoryLayout<Float>.stride

        return tapState.withLock { s -> PendingChunkBatch in
            guard s.enabled, s.isReady, let c = s.continuation,
                  s.ring.count >= chunkSize,
                  let srcBase = box.base.baseAddress else {
                return .empty
            }

            let cap = s.ring.count
            let incomingCount = box.base.count
            let srcPtr: UnsafePointer<Float>
            let writeCount: Int
            if incomingCount >= cap {
                srcPtr = srcBase.advanced(by: incomingCount - cap)
                writeCount = cap
                s.resetRingCursors()
            } else {
                srcPtr = srcBase
                writeCount = incomingCount
                let overflowCount = (s.ringCount + writeCount) - cap
                if overflowCount > 0 {
                    s.ringRead = (s.ringRead + overflowCount) % cap
                    s.ringCount -= overflowCount
                }
            }

            let writeStart = s.ringWrite
            let firstPart = min(writeCount, cap - writeStart)
            let secondPart = writeCount - firstPart
            s.ring.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                _ = memcpy(dstBase.advanced(by: writeStart), srcPtr, firstPart * sampleStride)
                if secondPart > 0 {
                    _ = memcpy(dstBase, srcPtr.advanced(by: firstPart), secondPart * sampleStride)
                }
            }
            s.ringWrite = (writeStart + writeCount) % cap
            s.ringCount += writeCount

            guard s.ringCount >= chunkSize else { return .empty }

            var firstChunk: [Float]?
            var overflowChunks: [[Float]] = []
            while s.ringCount >= chunkSize {
                let readStart = s.ringRead
                let part1 = min(chunkSize, cap - readStart)
                let part2 = chunkSize - part1
                let chunk = [Float](unsafeUninitializedCapacity: chunkSize) { outBuf, initCount in
                    guard let outBase = outBuf.baseAddress else {
                        initCount = 0
                        return
                    }
                    s.ring.withUnsafeBufferPointer { ringBuf in
                        guard let ringBase = ringBuf.baseAddress else {
                            initCount = 0
                            return
                        }
                        _ = memcpy(outBase, ringBase.advanced(by: readStart), part1 * sampleStride)
                        if part2 > 0 {
                            _ = memcpy(outBase.advanced(by: part1), ringBase, part2 * sampleStride)
                        }
                        initCount = chunkSize
                    }
                }
                s.ringRead = (readStart + chunkSize) % cap
                s.ringCount -= chunkSize
                if firstChunk == nil {
                    firstChunk = chunk
                } else {
                    overflowChunks.append(chunk)
                }
            }
            return PendingChunkBatch(continuation: c, first: firstChunk, overflow: overflowChunks)
        }
    }

    /// Feed converted 16 kHz mono Float32 samples from the real-time audio tap (yields strictly outside the lock).
    public func pushAudioFloat16k(_ samples: UnsafeBufferPointer<Float>) {
        enqueueAudioFloat16k(samples).yield()
    }

    /// Reset LSTM hidden/cell state cleanly (e.g. after TTS mute or recognition session recycle).
    public func resetStreamState() {
        tapState.withLock { s in
            s.isVoiceActive = false
            s.probability = 0
            s.lastSpeechAt = 0
            s.resetRingCursors()
        }
        Task.detached(priority: .utility) { [weak self] in
            await self?.worker.resetState()
        }
    }

    /// Load Silero VAD from local disk cache ONLY (never downloads silently). Safe to call on launch/wake.
    public func warmLoadIfCached() {
        let shouldLoad = tapState.withLock { $0.enabled && !$0.isReady }
        guard shouldLoad, Self.isModelCachedOnDisk(), let modelURL = Self.cachedModelURL() else {
            Task { @MainActor in
                AppState.shared.isSileroVADInstalled = Self.isModelCachedOnDisk()
            }
            return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let loaded = await self.worker.loadFromCachedURL(modelURL)
            if loaded {
                await self.startConsumerPipeline()
            }
            await MainActor.run {
                AppState.shared.isSileroVADInstalled = Self.isModelCachedOnDisk()
                AppState.shared.isSileroVADLoaded = loaded
                if loaded {
                    AppState.shared.appendLog("Silero CoreML VAD active (CPU neural speech detector)")
                }
            }
        }
    }

    /// Explicit user-triggered download from Settings (~2 MB CoreML Silero VAD weights).
    public func downloadAndLoad() {
        Task { @MainActor in
            guard !AppState.shared.isSileroVADDownloading else { return }
            AppState.shared.isSileroVADDownloading = true
            AppState.shared.appendLog("Silero VAD: downloading CoreML weights (~2 MB)…")
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let loaded = await self.worker.downloadAndLoad()
            if loaded {
                await self.startConsumerPipeline()
            }
            await MainActor.run {
                AppState.shared.isSileroVADDownloading = false
                AppState.shared.isSileroVADInstalled = Self.isModelCachedOnDisk()
                AppState.shared.isSileroVADLoaded = loaded
                if loaded {
                    AppState.shared.appendLog("Silero CoreML VAD ready")
                } else {
                    AppState.shared.appendLog("Silero VAD unavailable — using local RMS VAD fallback")
                }
            }
        }
    }

    public func unload() {
        Task.detached(priority: .utility) { [weak self] in
            await self?.stopWorker()
        }
    }

    private func startConsumerPipeline() async {
        let (stream, cont) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(4))
        let ringCapacity = VadManager.chunkSize * 4
        let prevCont: AsyncStream<[Float]>.Continuation? = tapState.withLock { s in
            let old = s.continuation
            s.continuation = cont
            s.isReady = true
            s.lastSpeechAt = 0
            if s.ring.count != ringCapacity {
                s.ring = [Float](repeating: 0, count: ringCapacity)
            }
            s.resetRingCursors()
            return old
        }
        prevCont?.finish()

        await worker.startConsuming(stream: stream) { [weak self] prob, active in
            let now = CFAbsoluteTimeGetCurrent()
            self?.tapState.withLock { s in
                s.probability = prob
                s.isVoiceActive = active
                s.updatedAt = now
                if active {
                    s.lastSpeechAt = now
                }
            }
        }
    }

    private func stopWorker() async {
        let prevCont: AsyncStream<[Float]>.Continuation? = tapState.withLock { s in
            let old = s.continuation
            s.continuation = nil
            s.isReady = false
            s.isVoiceActive = false
            s.probability = 0
            s.lastSpeechAt = 0
            s.resetRingCursors()
            s.ring.removeAll(keepingCapacity: false)
            return old
        }
        prevCont?.finish()
        await worker.unload()
        await MainActor.run {
            AppState.shared.isSileroVADLoaded = false
        }
    }
}

private actor SileroVADWorker {
    private var vadManager: VadManager?
    private var streamState: VadStreamState = .initial()
    private var consumerTask: Task<Void, Never>?

    private let vadConfig = VadConfig(defaultThreshold: 0.32, debugMode: false, computeUnits: .cpuOnly)
    private let segConfig = VadSegmentationConfig(
        minSpeechDuration: 0.08,
        minSilenceDuration: 0.0, // WakeAndSTTManager owns endpoint silence timing; avoid stacking 768–1,024 ms of Silero hangover.
        maxSpeechDuration: 30.0,
        speechPadding: 0.08,
        silenceThresholdForSplit: 0.25,
        negativeThreshold: nil,
        negativeThresholdOffset: 0.15
    )

    func loadFromCachedURL(_ modelURL: URL) async -> Bool {
        if vadManager != nil { return true }
        do {
            let mlCfg = MLModelConfiguration()
            mlCfg.computeUnits = vadConfig.computeUnits
            let model = try MLModel(contentsOf: modelURL, configuration: mlCfg)
            let mgr = VadManager(config: vadConfig, vadModel: model)
            vadManager = mgr
            streamState = await mgr.makeStreamState()
            return true
        } catch {
            return false
        }
    }

    func downloadAndLoad() async -> Bool {
        if vadManager != nil { return true }
        do {
            let mgr = try await VadManager(config: vadConfig)
            vadManager = mgr
            streamState = await mgr.makeStreamState()
            return true
        } catch {
            return false
        }
    }

    func resetState() async {
        if let mgr = vadManager {
            streamState = await mgr.makeStreamState()
        } else {
            streamState = .initial()
        }
    }

    func startConsuming(
        stream: AsyncStream<[Float]>,
        onVerdict: @escaping @Sendable (Float, Bool) -> Void
    ) {
        consumerTask?.cancel()
        let seg = segConfig
        consumerTask = Task.detached(priority: .userInitiated) { [weak self] in
            for await chunk in stream {
                if Task.isCancelled { break }
                guard let self else { break }
                if let verdict = await self.process(chunk: chunk, config: seg) {
                    onVerdict(verdict.probability, verdict.isActive)
                }
            }
        }
    }

    private func process(chunk: [Float], config: VadSegmentationConfig) async -> (probability: Float, isActive: Bool)? {
        guard let mgr = vadManager else { return nil }
        do {
            let res = try await mgr.processStreamingChunk(chunk, state: streamState, config: config)
            streamState = res.state
            let active = res.state.triggered || res.probability >= vadConfig.defaultThreshold
            return (res.probability, active)
        } catch {
            return nil
        }
    }

    func unload() {
        consumerTask?.cancel()
        consumerTask = nil
        vadManager = nil
        streamState = .initial()
    }
}
