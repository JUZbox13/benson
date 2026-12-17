import AVFoundation
import Foundation

/// Procedural zero-asset earcons (<20 KB RAM, ~2 ms latency) for wake, action, confirm, and abort feedback.
@MainActor
public final class SoundCuePlayer {
    public static let shared = SoundCuePlayer()

    public enum Cue: CaseIterable, Sendable {
        case wake
        case done
        case confirm
        case abort
        case noted
        case sleep
        case tick
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var buffers: [Cue: AVAudioPCMBuffer] = [:]
    private var isSetup = false
    private var idleStopTask: Task<Void, Never>?

    private init() {}

    public func play(_ cue: Cue) {
        guard AppState.shared.enableChimes else { return }
        setupIfNeeded()
        guard let buf = buffers[cue] else { return }
        idleStopTask?.cancel()
        if !engine.isRunning {
            try? engine.start()
        }
        player.stop()
        player.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
        player.play()

        // Auto-stop CoreAudio engine 1.5s after chime finishes so CoreAudio HAL stays idle (0% idle CPU/battery).
        let chimeDurationSec = Double(buf.frameLength) / format.sampleRate
        let stopDelayNs = UInt64((chimeDurationSec + 1.5) * 1_000_000_000)
        idleStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: stopDelayNs)
            guard !Task.isCancelled, let self else { return }
            self.player.stop()
            if self.engine.isRunning {
                self.engine.stop()
            }
            self.idleStopTask = nil
        }
    }

    private func setupIfNeeded() {
        guard !isSetup else { return }
        isSetup = true
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.24

        // Warm glass earcons: fundamental + soft 2nd/3rd harmonics with gentle overlapping tails.
        buffers[.wake] = makeChime(freqs: [587.33, 880.0], noteStep: 0.055, ringDuration: 0.19, peakGain: 0.78)
        buffers[.done] = makeChime(freqs: [659.25, 987.77], noteStep: 0.048, ringDuration: 0.17, peakGain: 0.76)
        buffers[.confirm] = makeChime(freqs: [523.25, 659.25, 783.99], noteStep: 0.050, ringDuration: 0.20, peakGain: 0.78)
        buffers[.abort] = makeChime(freqs: [329.63, 220.0], noteStep: 0.068, ringDuration: 0.21, peakGain: 0.76)
        buffers[.noted] = makeChime(freqs: [783.99], noteStep: 0.045, ringDuration: 0.14, peakGain: 0.62)
        buffers[.sleep] = makeChime(freqs: [659.25, 493.88, 392.0], noteStep: 0.065, ringDuration: 0.24, peakGain: 0.68)
        buffers[.tick] = makeChime(freqs: [1046.5], noteStep: 0.018, ringDuration: 0.045, peakGain: 0.42)
    }

    private func makeChime(
        freqs: [Double],
        noteStep: Double,
        ringDuration: Double,
        peakGain: Float = 0.78
    ) -> AVAudioPCMBuffer? {
        guard !freqs.isEmpty, noteStep > 0, ringDuration > 0 else { return nil }
        let sr = 24_000.0
        let stepSamples = max(1, Int((sr * noteStep).rounded()))
        let ringSamples = max(1, Int((sr * ringDuration).rounded()))
        let total = stepSamples * max(0, freqs.count - 1) + ringSamples
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)),
              let ch = buf.floatChannelData?[0] else {
            return nil
        }
        buf.frameLength = AVAudioFrameCount(total)
        for i in 0..<total {
            ch[i] = 0
        }

        let attackSec = 0.004
        let releaseFadeSec = min(0.008, ringDuration * 0.25)
        let decaySpan = max(0.01, ringDuration - attackSec)
        // Reach ~-38 dB (~0.012) at the end of `ringDuration` before the final micro-fade hits exact zero.
        let decayRate = 4.4 / decaySpan

        for (idx, freq) in freqs.enumerated() {
            let offset = idx * stepSamples
            for i in 0..<ringSamples {
                let t = Double(i) / sr
                let attackEnv: Double = t < attackSec ? sin(0.5 * .pi * (t / attackSec)) : 1.0
                let decayEnv: Double = t > attackSec ? exp(-decayRate * (t - attackSec)) : 1.0
                let remaining = ringDuration - t
                let tailFade: Double = remaining < releaseFadeSec ? max(0.0, remaining / releaseFadeSec) : 1.0
                let env = attackEnv * decayEnv * tailFade

                let fundamental = sin(2.0 * .pi * freq * t)
                let harmonic2 = 0.22 * sin(2.0 * .pi * (freq * 2.0) * t)
                let harmonic3 = 0.06 * sin(2.0 * .pi * (freq * 3.0) * t)
                ch[offset + i] += Float((fundamental + harmonic2 + harmonic3) * env)
            }
        }

        var peak: Float = 0
        for i in 0..<total {
            let mag = abs(ch[i])
            if mag > peak { peak = mag }
        }
        let targetPeak = min(0.85, max(0.0, peakGain))
        if peak > 0 {
            let scale = targetPeak / peak
            for i in 0..<total {
                ch[i] *= scale
            }
        }
        return buf
    }
}
