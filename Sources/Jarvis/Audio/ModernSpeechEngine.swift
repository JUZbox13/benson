@preconcurrency import AVFoundation
import CoreMedia
import Foundation
@preconcurrency import Speech

private final class ModernConverterOnceFlag: @unchecked Sendable {
    var provided = false
}

/// Lock-protected real-time audio converter bridging CoreAudio's native tap format (e.g. 48 kHz Float32)
/// to `SpeechAnalyzer`'s optimal format without ever touching `@MainActor`, while tracking exact audio clock time.
@available(macOS 26.0, *)
private final class ModernAudioFeedBox: @unchecked Sendable {
    private let lock = NSLock()
    private let converterOnce = ModernConverterOnceFlag()
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var totalTargetFrames: Int64 = 0
    private var targetSampleRate: Double = 16_000

    func configure(
        nativeFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) -> Bool {
        guard let conv = AVAudioConverter(from: nativeFormat, to: targetFormat) else {
            return false
        }
        lock.withLock {
            self.converter = conv
            self.targetFormat = targetFormat
            self.continuation = continuation
            self.totalTargetFrames = 0
            self.targetSampleRate = max(1.0, targetFormat.sampleRate)
        }
        return true
    }

    func currentAudioTime() -> CMTime {
        lock.withLock {
            let rate = Int32(max(1, Int(targetSampleRate.rounded())))
            return CMTime(value: totalTargetFrames, timescale: rate)
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        let bufFmt = buffer.format
        let (conv, dstFormat, cont): (AVAudioConverter?, AVAudioFormat?, AsyncStream<AnalyzerInput>.Continuation?) = lock.withLock {
            guard let dst = targetFormat, let c = continuation else { return (nil, nil, nil) }
            // Rebuild converter on the fly when CoreAudio changes the tap format (e.g. AEC toggles or Bluetooth HFP switches).
            if buffer.frameLength > 0, !bufFmt.isEqual(dst) {
                let needsRebuild = converter == nil
                    || converter?.inputFormat.sampleRate != bufFmt.sampleRate
                    || converter?.inputFormat.channelCount != bufFmt.channelCount
                    || converter?.inputFormat.commonFormat != bufFmt.commonFormat
                    || converter?.inputFormat.isInterleaved != bufFmt.isInterleaved
                if needsRebuild {
                    converter = AVAudioConverter(from: bufFmt, to: dst)
                }
            }
            return (converter, dst, c)
        }
        guard let dstFormat, let cont else { return }

        // Zero-copy pass-through when native mic format already matches SpeechAnalyzer's optimal format
        if bufFmt.isEqual(dstFormat), buffer.frameLength > 0 {
            let frames = Int64(buffer.frameLength)
            lock.withLock {
                totalTargetFrames += frames
            }
            cont.yield(AnalyzerInput(buffer: buffer))
            return
        }

        guard let conv else { return }
        let srcRate = bufFmt.sampleRate
        guard srcRate > 0 else { return }
        let ratio = dstFormat.sampleRate / srcRate
        let capacity = max(16, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16)
        guard let converted = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: capacity) else { return }

        let once = converterOnce
        once.provided = false
        var err: NSError?
        let status = conv.convert(to: converted, error: &err) { _, outStatus in
            if once.provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            once.provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status != .error, err == nil, converted.frameLength > 0 {
            let frames = Int64(converted.frameLength)
            lock.withLock {
                totalTargetFrames += frames
            }
            cont.yield(AnalyzerInput(buffer: converted))
        }
    }

    func stop() {
        let cont: AsyncStream<AnalyzerInput>.Continuation? = lock.withLock {
            let c = continuation
            continuation = nil
            converter = nil
            targetFormat = nil
            totalTargetFrames = 0
            return c
        }
        cont?.finish()
    }
}

/// Native macOS 26+ on-device `SpeechAnalyzer` + `SpeechTranscriber` streaming engine:
/// - Runs Apple's full-accuracy on-device transformer model (omits `.fastResults` to preserve proper nouns like names)
/// - Uses `CMTime` audio-timeline cutoffs + `cancelAnalysis(before:)` on reset so prior utterance tails NEVER leak into new commands
/// - Drops punctuation-only segments and supports instant `finalize(through: currentAudioTime)` VAD flushing
@available(macOS 26.0, *)
@MainActor
public final class ModernSpeechEngine {
    private let feedBox = ModernAudioFeedBox()
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var resultsTask: Task<Void, Never>?
    private var committedPrefix: String = ""
    private var discardBeforeTime: CMTime = .zero
    private var lastResultEndTime: CMTime = .zero
    private var isActive: Bool = false

    public init() {}

    /// Thread-safe audio callback passed straight into `AudioRequestBox` for zero-hop CoreAudio feeding.
    public nonisolated func makeAudioFeedHandler() -> @Sendable (AVAudioPCMBuffer) -> Void {
        let box = feedBox
        return { buffer in
            box.feed(buffer)
        }
    }

    /// Start macOS 26 `SpeechAnalyzer` + `SpeechTranscriber`. Returns `false` if unavailable so caller
    /// can fall back seamlessly to legacy `SFSpeechRecognizer`.
    public func start(
        nativeFormat: AVAudioFormat,
        contextualStrings: [String],
        onTranscript: @escaping @MainActor (String, Bool) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) async -> Bool {
        await stop()

        guard SpeechTranscriber.isAvailable else { return false }
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            return false
        }

        // Omit `.fastResults` so Apple's transformer keeps maximum accuracy on names/proper nouns;
        // `.volatileResults` still streams live partials in real time, and `.audioTimeRange` enables exact CMTime slicing on reset!
        let module = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: [.audioTimeRange]
        )

        do {
            let reserved = await AssetInventory.reservedLocales
            if !reserved.contains(where: { $0.identifier == locale.identifier }) {
                _ = try? await AssetInventory.reserve(locale: locale)
            }
            if let installReq = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                AppState.shared.appendLog("Downloading macOS 26 on-device speech model...")
                try await installReq.downloadAndInstall()
            }

            guard let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [module],
                considering: nativeFormat
            ) else {
                return false
            }

            let (inputStream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            guard feedBox.configure(nativeFormat: nativeFormat, targetFormat: bestFormat, continuation: continuation) else {
                continuation.finish()
                return false
            }

            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = contextualStrings

            let opts = SpeechAnalyzer.Options(priority: .high, modelRetention: .whileInUse)
            let newAnalyzer = SpeechAnalyzer(modules: [module], options: opts)
            try await newAnalyzer.setContext(ctx)
            try await newAnalyzer.prepareToAnalyze(in: bestFormat)

            self.transcriber = module
            self.analyzer = newAnalyzer
            self.committedPrefix = ""
            self.discardBeforeTime = .zero
            self.lastResultEndTime = .zero
            self.isActive = true

            resultsTask = Task { @MainActor [weak self] in
                do {
                    for try await result in module.results {
                        guard !Task.isCancelled, let self, self.isActive else { break }

                        if result.range.end.isValid && result.range.end.isNumeric {
                            self.lastResultEndTime = CMTimeMaximum(self.lastResultEndTime, result.range.end)
                        }

                        // Drop any in-flight or late-finalized result completely before our latest reset cutoff!
                        if self.discardBeforeTime.isValid && self.discardBeforeTime.isNumeric,
                           result.range.end.isValid && result.range.end.isNumeric,
                           CMTimeCompare(result.range.end, self.discardBeforeTime) <= 0 {
                            continue
                        }

                        // If a result straddles the reset cutoff, slice ONLY the tokens spoken AFTER `discardBeforeTime`
                        let extractedText: String
                        if self.discardBeforeTime.isValid && self.discardBeforeTime.isNumeric,
                           result.range.start.isValid && result.range.start.isNumeric,
                           CMTimeCompare(result.range.start, self.discardBeforeTime) < 0 {
                            let validWindow = CMTimeRange(start: self.discardBeforeTime, duration: .positiveInfinity)
                            if let sliceRange = result.text.rangeOfAudioTimeRangeAttributes(intersecting: validWindow) {
                                extractedText = String(result.text[sliceRange].characters)
                            } else {
                                continue
                            }
                        } else {
                            extractedText = String(result.text.characters)
                        }

                        let segment = extractedText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !segment.isEmpty,
                              !segment.allSatisfy({ $0.isPunctuation || $0.isWhitespace }) else {
                            continue
                        }

                        if result.isFinal {
                            let full = Self.joinSegments(self.committedPrefix, segment)
                            self.committedPrefix = Self.capOnWordBoundary(full, maxChars: 360)
                            onTranscript(full, true)
                        } else {
                            let full = Self.joinSegments(self.committedPrefix, segment)
                            onTranscript(full, false)
                        }
                    }
                } catch is CancellationError {
                    // Clean shutdown
                } catch {
                    onError(error.localizedDescription)
                }
            }

            try await newAnalyzer.start(inputSequence: inputStream)
            return true
        } catch {
            AppState.shared.appendLog("SpeechAnalyzer fallback (\(error.localizedDescription))")
            await stop()
            return false
        }
    }

    /// Flush volatile tokens up to the exact current audio clock time (never swallowing new speech after a pause!).
    public func flushCurrentUtterance() {
        guard isActive, let analyzer else { return }
        let cutoff = feedBox.currentAudioTime()
        Task {
            try? await analyzer.finalize(through: cutoff)
        }
    }

    /// Instant O(1) transcript reset between commands with audio-timeline cutoff so prior utterance tails NEVER leak.
    public func resetTranscriptBuffer() {
        committedPrefix = ""
        let nowAudio = feedBox.currentAudioTime()
        let cutoff = CMTimeMaximum(nowAudio, lastResultEndTime)
        discardBeforeTime = cutoff
        if let analyzer, cutoff.isValid && cutoff.isNumeric {
            Task {
                await analyzer.cancelAnalysis(before: cutoff)
            }
        }
    }

    public func stop() async {
        isActive = false
        committedPrefix = ""
        discardBeforeTime = .zero
        lastResultEndTime = .zero
        feedBox.stop()
        resultsTask?.cancel()
        resultsTask = nil
        if let analyzer {
            await analyzer.cancelAndFinishNow()
        }
        self.analyzer = nil
        self.transcriber = nil
    }

    private static func joinSegments(_ prefix: String, _ suffix: String) -> String {
        if prefix.isEmpty { return suffix }
        if suffix.isEmpty { return prefix }
        return prefix + " " + suffix
    }

    private static func capOnWordBoundary(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let tail = String(text.suffix(maxChars / 2))
        if let spaceIdx = tail.firstIndex(of: " ") {
            return String(tail[tail.index(after: spaceIdx)...])
        }
        return tail
    }
}
