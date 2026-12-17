import AVFoundation
import Foundation

/// Selectable local Darian voice models (MIT-licensed standalone C++17 binaries, 24 kHz mono, 0 MB RAM when idle).
public enum DarianVoiceChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "off"
    case pico = "pico"
    case nano = "nano"
    case clear = "clear"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .pico: return "Pico"
        case .nano: return "Nano"
        case .clear: return "Clear"
        }
    }

    public var helperBinaryName: String? {
        switch self {
        case .off: return nil
        case .pico: return "darian-pico"
        case .nano: return "darian-nano"
        case .clear: return "darian-clear"
        }
    }
}

/// Bridges `AVAudioPlayerDelegate` completion cleanly without `@MainActor` isolation traps.
private final class AudioFinishBridge: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    let onFinished: @Sendable () -> Void

    init(onFinished: @escaping @Sendable () -> Void) {
        self.onFinished = onFinished
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinished()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        onFinished()
    }
}

/// Thread-safe, Sendable handle for terminating an active Darian synthesis subprocess on abort.
private final class ActiveProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var proc: Process?
    private var cancelled = false

    func attach(_ p: Process) {
        let shouldKill: Bool = lock.withLock {
            if cancelled { return true }
            proc = p
            return false
        }
        if shouldKill && p.isRunning {
            p.terminate()
        }
    }

    func clear() {
        lock.withLock { proc = nil }
    }

    func terminate() {
        let p: Process? = lock.withLock {
            cancelled = true
            let current = proc
            proc = nil
            return current
        }
        if let p, p.isRunning {
            p.terminate()
        }
    }
}

/// Zero-idle-RAM, ultra-low-latency (~6–20 ms) native local TTS powered by MIT-licensed Darian C++17 binaries:
/// - Streams `--raw` 24 kHz mono PCM from bundled `Jarvis.app/Contents/Helpers/darian-{pico,nano,clear}`
/// - Wraps PCM in an in-memory 44-byte RIFF/WAVE header (zero temp files on disk!) and plays via `AVAudioPlayer`
/// - Automatically gates `WakeAndSTTManager` mic capture during playback (+220 ms reverb tail) so Jarvis never hears itself
@MainActor
public final class DarianTTSPlayer {
    public static let shared = DarianTTSPlayer()

    private var activeSynthTask: Task<Void, Never>?
    private var unmuteTask: Task<Void, Never>?
    private var activeProcessBox: ActiveProcessBox?
    private var player: AVAudioPlayer?
    private var finishBridge: AudioFinishBridge?
    private var generation: Int = 0
    private var usingBargeInAEC: Bool = false

    public var isSpeaking: Bool {
        (player?.isPlaying ?? false) || activeSynthTask != nil
    }

    private init() {}

    /// Locate the compiled Darian helper binary inside `Benson.app/Contents/Helpers/` (plus repo dev path in DEBUG builds).
    public nonisolated static func helperURL(for voice: DarianVoiceChoice) -> URL? {
        guard let binName = voice.helperBinaryName else { return nil }
        let fm = FileManager.default
        var candidates: [URL] = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(binName)"),
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Darian/\(binName)")
        ]
        #if DEBUG
        candidates.append(
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Resources/Darian/\(binName)")
        )
        #endif
        for url in candidates {
            if fm.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    public nonisolated static func isInstalled(_ voice: DarianVoiceChoice) -> Bool {
        voice == .off || helperURL(for: voice) != nil
    }

    /// Speak a concise reply in the chosen Darian voice (interrupts any prior speech cleanly).
    public func speak(_ text: String, voice: DarianVoiceChoice) {
        guard voice != .off else { return }
        let cleaned = Self.sanitizeForSpeech(text)
        guard !cleaned.isEmpty else { return }
        guard let binaryURL = Self.helperURL(for: voice) else {
            AppState.shared.appendLog("Darian \(voice.displayName) binary not installed in Helpers")
            return
        }

        stop(unmuteImmediately: false)
        generation += 1
        let gen = generation

        // C17d: Optional VoiceProcessingIO AEC barge-in (lets user speak over Jarvis),
        // otherwise hard-mute mic capture so Jarvis never hears its own voice.
        if AppState.shared.enableTTSBargeIn, WakeAndSTTManager.shared.setTTSBargeInActive(true) {
            usingBargeInAEC = true
        } else {
            usingBargeInAEC = false
            WakeAndSTTManager.shared.setOutputSpeechMuted(true)
        }

        let procBox = ActiveProcessBox()
        activeProcessBox = procBox

        activeSynthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == gen {
                    self.activeSynthTask = nil
                }
            }
            let pcmData = await Self.synthesizeRawPCM(binaryURL: binaryURL, text: cleaned, processBox: procBox)
            guard !Task.isCancelled, self.generation == gen else { return }
            self.activeProcessBox = nil

            guard let pcmData, !pcmData.isEmpty else {
                self.scheduleUnmute(expectedGen: gen, delayMs: 0)
                return
            }

            let wavData = Self.wrapPCM24kMonoInWAV(pcmData)
            do {
                let avPlayer = try AVAudioPlayer(data: wavData)
                let bridge = AudioFinishBridge {
                    Task { @MainActor in
                        DarianTTSPlayer.shared.handlePlaybackFinished(expectedGen: gen)
                    }
                }
                avPlayer.delegate = bridge
                avPlayer.volume = 0.92
                avPlayer.prepareToPlay()
                self.finishBridge = bridge
                self.player = avPlayer
                if !avPlayer.play() {
                    self.handlePlaybackFinished(expectedGen: gen)
                }
            } catch {
                self.scheduleUnmute(expectedGen: gen, delayMs: 0)
            }
        }
    }

    public func stop(unmuteImmediately: Bool = true) {
        let wasAudiblyPlaying = player?.isPlaying ?? false
        generation += 1
        let gen = generation
        activeSynthTask?.cancel()
        activeSynthTask = nil
        unmuteTask?.cancel()
        unmuteTask = nil
        activeProcessBox?.terminate()
        activeProcessBox = nil
        player?.stop()
        player = nil
        finishBridge = nil
        if unmuteImmediately {
            // If we cut off active speaker audio without AEC barge-in, keep a tiny 140 ms tail gate so room echo doesn't trigger open-session STT.
            let tailDelay: UInt64 = (wasAudiblyPlaying && !usingBargeInAEC) ? 140 : 0
            scheduleUnmute(expectedGen: gen, delayMs: tailDelay)
        }
    }

    private func handlePlaybackFinished(expectedGen: Int) {
        guard generation == expectedGen else { return }
        activeSynthTask = nil
        player = nil
        finishBridge = nil
        // Keep mic gated 360ms after audio finishes so speaker reverb dissipates cleanly without self-echo
        scheduleUnmute(expectedGen: expectedGen, delayMs: 360)
    }

    private func scheduleUnmute(expectedGen: Int, delayMs: UInt64) {
        unmuteTask?.cancel()
        if delayMs == 0 {
            if usingBargeInAEC {
                usingBargeInAEC = false
                _ = WakeAndSTTManager.shared.setTTSBargeInActive(false)
            } else {
                WakeAndSTTManager.shared.setOutputSpeechMuted(false)
            }
            return
        }
        unmuteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            guard !Task.isCancelled, let self, self.generation == expectedGen else { return }
            if self.usingBargeInAEC {
                self.usingBargeInAEC = false
                _ = WakeAndSTTManager.shared.setTTSBargeInActive(false)
            } else {
                WakeAndSTTManager.shared.setOutputSpeechMuted(false)
            }
        }
    }

    // MARK: - Pure Helpers (Tested)

    private struct TTSRegex: @unchecked Sendable {
        let regex: NSRegularExpression
    }

    private nonisolated static let urlRegex: TTSRegex? = (try? NSRegularExpression(pattern: #"https?://\S+"#)).map(TTSRegex.init)

    /// Clean markdown, URLs, and raw error payloads so spoken output sounds natural and concise.
    public nonisolated static func sanitizeForSpeech(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }

        // Never read raw HTTP JSON error dumps aloud
        if s.lowercased().hasPrefix("api error:") {
            return "API error. Check your settings."
        }
        // Strip raw URLs
        if let rx = Self.urlRegex?.regex {
            s = rx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        }
        // Strip markdown emphasis / code ticks / bullet symbols
        for token in ["**", "__", "`", "```", "•", "·"] {
            s = s.replacingOccurrences(of: token, with: " ")
        }
        s = s.replacingOccurrences(of: "\n", with: ". ")
        s = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")

        // Keep spoken replies crisp (<= 360 chars) so Jarvis stays snappy
        if s.count > 360 {
            let cut = String(s.prefix(350))
            if let lastPeriod = cut.lastIndex(of: ".") {
                s = String(cut[...lastPeriod])
            } else {
                s = cut + "."
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Prepend a standard 44-byte RIFF/WAVE header for 24 kHz mono 16-bit signed little-endian PCM.
    public nonisolated static func wrapPCM24kMonoInWAV(_ pcm: Data) -> Data {
        let sampleRate: UInt32 = 24_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataSize = UInt32(min(pcm.count, Int(UInt32.max - 44)))
        let riffSize = dataSize + 36

        var header = Data(capacity: 44 + pcm.count)
        header.append(contentsOf: "RIFF".utf8)
        header.appendLE(riffSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.appendLE(UInt32(16))        // PCM subchunk size
        header.appendLE(UInt16(1))         // AudioFormat = PCM
        header.appendLE(channels)
        header.appendLE(sampleRate)
        header.appendLE(byteRate)
        header.appendLE(blockAlign)
        header.appendLE(bitsPerSample)
        header.append(contentsOf: "data".utf8)
        header.appendLE(dataSize)
        header.append(pcm.prefix(Int(dataSize)))
        return header
    }

    private nonisolated static func synthesizeRawPCM(
        binaryURL: URL,
        text: String,
        processBox: ActiveProcessBox
    ) async -> Data? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = binaryURL
                // Pass text strictly after `--` (never via shell) to eliminate flag/command injection
                proc.arguments = ["--raw", "--", text]

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                // Drain stderr asynchronously so it can never block pipe buffers
                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty { handle.readabilityHandler = nil }
                }

                do {
                    try proc.run()
                    processBox.attach(proc)
                } catch {
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    cont.resume(returning: nil)
                    return
                }

                // Guard against hangs with an independent 8s watchdog (strictly Sendable via `processBox`)
                let watchdog = DispatchWorkItem {
                    processBox.terminate()
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8.0, execute: watchdog)

                // Synchronous ordered read loop (eliminates readabilityHandler + readDataToEndOfFile chunk-reordering race!)
                let maxBytes = 2_880_000
                var collected = Data()
                collected.reserveCapacity(65_536)
                let outHandle = outPipe.fileHandleForReading
                while true {
                    let chunk = outHandle.availableData
                    if chunk.isEmpty { break }
                    let remaining = maxBytes - collected.count
                    if remaining > 0 {
                        collected.append(chunk.prefix(remaining))
                    }
                }

                proc.waitUntilExit()
                watchdog.cancel()
                processBox.clear()
                errPipe.fileHandleForReading.readabilityHandler = nil

                guard proc.terminationStatus == 0, !collected.isEmpty else {
                    cont.resume(returning: nil)
                    return
                }
                cont.resume(returning: collected)
            }
        }
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
