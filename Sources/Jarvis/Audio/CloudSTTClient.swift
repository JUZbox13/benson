import Foundation

/// Selectable speech-to-text mode:
/// - `appleLocal`: macOS 26+ on-device `SpeechAnalyzer` (with automatic macOS 14–15 fallback), $0
/// - `earlybird`: Bundled native Swift + Accelerate `Earlybird-29M` (−90 ms predictive streaming + Parakeet Ultra refine when installed), $0
/// - `parakeet`: Earlybird streaming trigger + 100% offline CoreML ANE `Parakeet Ultra` (~80–110ms, auto-unloads on 60s sleep), $0
/// - `openAI`: Hybrid cloud refine via OpenAI `gpt-4o-mini-transcribe` (reuses saved OpenAI key)
/// - `groq`: Fast hybrid cloud refine via Groq `whisper-large-v3-turbo` (~150–300 ms, requires Groq key)
public enum STTProviderMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleLocal = "apple"
    case earlybird = "earlybird"
    case parakeet = "parakeet"
    case openAI = "openai"
    case groq = "groq"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .appleLocal: return "Apple"
        case .earlybird: return "Earlybird"
        case .parakeet: return "Parakeet"
        case .openAI: return "OpenAI"
        case .groq: return "Groq"
        }
    }

    public var isCloud: Bool {
        self == .openAI || self == .groq
    }

    /// True for modes that can use bundled Earlybird-29M as the live streaming wake/partial trigger
    /// (avoiding Apple Speech Recognition permission prompts when Earlybird weights are on disk).
    public var usesEarlybirdTriggerWhenAvailable: Bool {
        self != .appleLocal
    }

    public var modelID: String? {
        switch self {
        case .appleLocal, .earlybird, .parakeet: return nil
        case .openAI: return "gpt-4o-mini-transcribe"
        case .groq: return "whisper-large-v3-turbo"
        }
    }

    public var endpointURL: URL? {
        switch self {
        case .appleLocal, .earlybird, .parakeet: return nil
        case .openAI: return URL(string: "https://api.openai.com/v1/audio/transcriptions")
        case .groq: return URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")
        }
    }
}

/// Tri-state outcome for post-VAD STT refinement so callers distinguish genuine silence / filtered
/// Whisper hallucinations from backend unavailability, missing keys, non-2xx responses, or errors.
public enum TranscriptionOutcome: Sendable, Equatable {
    case text(String, latencyMs: Int)
    case emptySilence(latencyMs: Int)
    case unavailable
}

/// Hardened, zero-RAM hybrid cloud transcription client for OpenAI (`gpt-4o-mini-transcribe`):
/// - Local Apple Speech + VAD handles wake-word detection and endpointing; ONLY the short 2–6s command
///   clip is uploaded for ultra-accurate proper-noun transcription (e.g. names, brands, accents).
/// - Uses ephemeral no-redirect TLS 1.2+ session + zero-cost TLS pre-warming on speech onset.
/// - Tight 4.5s timeout guarantees automatic seamless fallback to the local Apple Speech transcript on offline/timeout.
public final class CloudSTTClient: @unchecked Sendable {
    public static let shared = CloudSTTClient()

    private let session: URLSession = LLMNetworking.makeHardenedSession(requestTimeout: 4.5, resourceTimeout: 6.0)

    private init() {}

    public func prewarm(mode: STTProviderMode) {
        guard let url = mode.endpointURL else { return }
        LLMNetworking.prewarm(url: url, session: session)
    }

    /// Transcribe a 16 kHz mono 16-bit PCM speech clip via Groq or OpenAI, distinguishing
    /// `.emptySilence` (model ran and returned empty text or a filtered hallucination) from `.unavailable`.
    public func transcribeOutcome(
        pcm16k: [Int16],
        mode: STTProviderMode,
        apiKey: String,
        wakeWord: String = "benson",
        contextPrompt: String? = nil
    ) async -> TranscriptionOutcome {
        guard let url = mode.endpointURL,
              let model = mode.modelID,
              !apiKey.isEmpty,
              pcm16k.count >= 3_200 else { // at least 200 ms of audio
            return .unavailable
        }

        let clock = ContinuousClock()
        let start = clock.now

        let normalizedPCM = Self.normalizePCM16kForSTT(pcm16k)
        let wavData = Self.wrapPCM16kMonoInWAV(normalizedPCM)
        let boundary = "JarvisBoundary-\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let trimmedPrompt = contextPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let promptHint = trimmedPrompt.isEmpty
            ? "Voice command for \(wakeWord) macOS assistant."
            : String(trimmedPrompt.prefix(480))
        let body = Self.buildMultipartBody(
            wavData: wavData,
            model: model,
            language: "en",
            prompt: promptHint,
            boundary: boundary
        )

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = true
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        do {
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                return .unavailable
            }
            let elapsed = start.duration(to: clock.now)
            let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
            return Self.parseTranscriptionOutcome(data, latencyMs: ms)
        } catch {
            return .unavailable
        }
    }

    /// Transcribe a 16 kHz mono 16-bit PCM speech clip via Groq or OpenAI. Returns `nil` on error/timeout
    /// or empty silence so legacy callers keep their existing optional contract.
    public func transcribe(
        pcm16k: [Int16],
        mode: STTProviderMode,
        apiKey: String,
        wakeWord: String = "benson",
        contextPrompt: String? = nil
    ) async -> (text: String, latencyMs: Int)? {
        if case .text(let text, let latencyMs) = await transcribeOutcome(
            pcm16k: pcm16k,
            mode: mode,
            apiKey: apiKey,
            wakeWord: wakeWord,
            contextPrompt: contextPrompt
        ) {
            return (text, latencyMs)
        }
        return nil
    }

    // MARK: - Pure Helpers (Tested)

    /// Builds a compact, privacy-safe conditioning prompt for cloud STT (`gpt-4o-mini-transcribe` / Groq Whisper)
    /// using the wake word, active non-blocked app, and redacted proper nouns from personal memory.
    public static func buildContextPrompt(
        wakeWord: String,
        memorySnippet: String?,
        frontmostApp: String?,
        extraTerms: [String] = [],
        windowTitle: String? = nil
    ) -> String {
        let cleanWake = wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = ["Voice command for \(cleanWake.isEmpty ? "Benson" : cleanWake), a macOS assistant."]
        if let app = frontmostApp?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            parts.append("Active app: \(app).")
        }
        var seen: Set<String> = []
        var terms: [String] = []
        let candidates = ParakeetLocalSTT.extractVocabularyStrings(
            wakeWord: cleanWake,
            memorySnippet: memorySnippet,
            frontmostApp: frontmostApp,
            maxTerms: 28,
            windowTitle: windowTitle,
            extraTerms: extraTerms
        ) + extraTerms
        for raw in candidates {
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count >= 3 else { continue }
            let key = t.lowercased()
            if seen.insert(key).inserted {
                terms.append(t)
                if terms.count >= 28 { break }
            }
        }
        if !terms.isEmpty {
            parts.append("Terms: \(terms.joined(separator: ", ")).")
        }
        return String(parts.joined(separator: " ").prefix(460))
    }

    /// Percentile-based Automatic Gain Normalization with soft clipping for quiet/relaxed voice clips
    /// (targets ~-18 dBFS RMS, max +21.6 dB boost, ignores single-sample clicks/pops, never amplifies silence).
    public static func normalizePCM16kForSTT(_ samples: [Int16]) -> [Int16] {
        guard !samples.isEmpty else { return [] }
        let scale: Float = 1.0 / 32768.0
        let bins = 1024
        var histogram = [Int](repeating: 0, count: bins)
        var activeSqSum: Double = 0
        var activeCount = 0
        var maxAbs: Float = 0
        for s in samples {
            let v = max(-1.0, min(1.0, Float(s) * scale))
            let a = abs(v)
            if a > maxAbs { maxAbs = a }
            if a > 0.0015 {
                activeSqSum += Double(v) * Double(v)
                activeCount += 1
                let b = min(bins - 1, Int(a * Float(bins)))
                histogram[b] += 1
            }
        }
        guard activeCount > 0 && maxAbs > 0.0015 else { return samples }
        let activeRMS = Float(sqrt(activeSqSum / Double(activeCount)))
        let gain = ParakeetLocalSTT.computeRobustGain(
            activeRMS: activeRMS,
            histogram: histogram,
            activeCount: activeCount
        )
        guard gain > 1.02 else { return samples }
        return samples.map { s in
            let shaped = ParakeetLocalSTT.softClip(Float(s) * scale * gain)
            let boosted = max(-32768.0, min(32767.0, (shaped * 32768.0).rounded()))
            return Int16(boosted)
        }
    }

    /// Wrap 16 kHz mono Int16 PCM samples into a compact RIFF/WAVE buffer (~32 KB/s).
    public static func wrapPCM16kMonoInWAV(_ samples: [Int16]) -> Data {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let pcmByteCount = samples.count * MemoryLayout<Int16>.size
        let dataSize = UInt32(min(pcmByteCount, Int(UInt32.max - 44)))
        let riffSize = dataSize + 36

        var out = Data(capacity: 44 + pcmByteCount)
        out.append(contentsOf: "RIFF".utf8)
        out.appendLittleEndian(riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        out.appendLittleEndian(UInt32(16))
        out.appendLittleEndian(UInt16(1))
        out.appendLittleEndian(channels)
        out.appendLittleEndian(sampleRate)
        out.appendLittleEndian(byteRate)
        out.appendLittleEndian(blockAlign)
        out.appendLittleEndian(bitsPerSample)
        out.append(contentsOf: "data".utf8)
        out.appendLittleEndian(dataSize)
        samples.withUnsafeBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                out.append(base.assumingMemoryBound(to: UInt8.self), count: Int(dataSize))
            }
        }
        return out
    }

    public static func buildMultipartBody(
        wavData: Data,
        model: String,
        language: String,
        prompt: String,
        boundary: String
    ) -> Data {
        var body = Data(capacity: wavData.count + 512)
        let crlf = "\r\n"

        func appendField(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\(crlf)".utf8)
            body.append(contentsOf: "Content-Disposition: form-data; name=\"\(name)\"\(crlf)\(crlf)".utf8)
            body.append(contentsOf: "\(value)\(crlf)".utf8)
        }

        appendField("model", model)
        appendField("language", language)
        appendField("response_format", "json")
        appendField("temperature", "0")
        if !prompt.isEmpty {
            appendField("prompt", prompt)
        }

        body.append(contentsOf: "--\(boundary)\(crlf)".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"command.wav\"\(crlf)".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\(crlf)\(crlf)".utf8)
        body.append(wavData)
        body.append(contentsOf: "\(crlf)--\(boundary)--\(crlf)".utf8)
        return body
    }

    /// Parses a 2xx transcription JSON body into `.text`, `.emptySilence` (empty text or classic
    /// Whisper silence hallucination like `"Thank you."`), or `.unavailable` (malformed JSON / missing `"text"`).
    public static func parseTranscriptionOutcome(_ data: Data, latencyMs: Int = 0) -> TranscriptionOutcome {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["text"] as? String else {
            return .unavailable
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Filter classic Whisper silence hallucinations ("Thank you.", "Thanks for watching.", ".")
        let low = trimmed.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        let hallucinations: Set<String> = ["", "you", "thank you", "thanks for watching", "bye", "mbc"]
        if hallucinations.contains(low) {
            return .emptySilence(latencyMs: latencyMs)
        }
        return .text(trimmed, latencyMs: latencyMs)
    }

    public static func parseTranscriptionResponse(_ data: Data) -> String? {
        if case .text(let trimmed, _) = parseTranscriptionOutcome(data, latencyMs: 0) {
            return trimmed
        }
        return nil
    }

    /// Cleanly strip wake word & leading/trailing punctuation from a refined (OpenAI / Parakeet) transcript.
    public static func cleanCloudTranscript(
        _ cloudText: String,
        wakeWord: String,
        capturedViaWakeWord: Bool
    ) -> String {
        var out = cloudText.trimmingCharacters(in: .whitespacesAndNewlines)
        if capturedViaWakeWord {
            // Single-utterance refinement clips: strip a leading wake word first so a wake word
            // mentioned later in the same command (e.g. "Benson, message Dad saying Hi, this is Benson")
            // never discards the command text before it.
            if let afterLeading = WakeAndSTTManager.stripLeadingWakeWord(in: out, wakeWord: wakeWord) {
                out = afterLeading
            } else if let afterWake = WakeAndSTTManager.extractAfterWakeWord(
                in: out,
                wakeWord: wakeWord,
                requireDirectAddress: true
            ), (!afterWake.isEmpty || out.split(whereSeparator: { $0.isWhitespace }).count <= 2) {
                out = afterWake
            } else {
                // When Apple Speech / Earlybird already confirmed the wake word, strip common fast-speech phonetic near-misses at start
                for nearMiss in WakeAndSTTManager.phoneticWakeNearMisses(for: wakeWord) {
                    if let range = out.range(of: nearMiss, options: [.caseInsensitive, .anchored]) {
                        let rightOK = range.upperBound == out.endIndex || !out[range.upperBound].isLetter
                        if rightOK {
                            out = String(out[range.upperBound...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                            break
                        }
                    }
                }
            }
        } else if !WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(out),
                  let afterWake = WakeAndSTTManager.extractAfterWakeWord(in: out, wakeWord: wakeWord, requireDirectAddress: true),
                  !afterWake.isEmpty {
            // Open-session phone-call / room chatter trim: strip leading chatter right before a direct "Jarvis, ..." address!
            out = afterWake
        } else if let afterLeading = WakeAndSTTManager.stripLeadingWakeWord(in: out, wakeWord: wakeWord) {
            // Even in open-session (or if Apple misheard "Jarvis" as "Java's"), strip a leading wake word cleanly!
            out = afterLeading
        }
        return out.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ",")))
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
