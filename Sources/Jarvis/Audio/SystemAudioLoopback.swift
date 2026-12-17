import Accelerate
@preconcurrency import AVFoundation
import CoreAudio
import Darwin
import Foundation
import os

private final class LoopbackOnceFlag: @unchecked Sendable {
    var provided = false
}

/// Optional, driverless macOS 14.2+ far-end system-audio loopback using a Core Audio Process Tap
/// (`CATapDescription(stereoGlobalTapButExcludeProcesses:)` + private aggregate device + IOProc).
///
/// - Captures the 16 kHz mono Float32 laptop-speaker mix into an `OSAllocatedUnfairLock`-backed
///   power-of-2 ring buffer (`16_384` samples ≈ 1.024 s), resampling via `AVAudioConverter` whenever
///   the tap runs at a different native rate/channel layout (typically 48 kHz stereo).
/// - Runs strictly on a dedicated serial `DispatchQueue` so it never blocks the HAL real-time thread
///   or touches `@MainActor`.
/// - Gracefully returns `false` on macOS 14.0–14.1 or when system audio capture fails / is denied.
/// - Note: Requires `NSAudioCaptureUsageDescription` in the host app bundle's `Info.plist`.
public final class SystemAudioLoopback: @unchecked Sendable {
    public static let shared = SystemAudioLoopback()

    public static let targetSampleRate: Double = 16_000
    public static let ringCapacity: Int = 16_384 // 2^14 (~1.024 s at 16 kHz)
    private static let ringMask: Int = ringCapacity - 1
    private static let staleWindowSeconds: CFAbsoluteTime = 0.5

    /// `true` on macOS 14.2+ where Core Audio Process Taps are supported.
    public nonisolated static var isSupported: Bool {
        if #available(macOS 14.2, *) {
            return true
        }
        return false
    }

    private struct RingState: Sendable {
        var buffer: [Float] = [Float](repeating: 0, count: SystemAudioLoopback.ringCapacity)
        var writeIndex: Int = 0
        var validCount: Int = 0
        var latestRMS: Float = 0
        var lastWriteTime: CFAbsoluteTime = 0

        mutating func write(_ src: UnsafePointer<Float>, count: Int) {
            guard count > 0 else { return }
            let cap = SystemAudioLoopback.ringCapacity
            let mask = SystemAudioLoopback.ringMask
            let effectiveSrc: UnsafePointer<Float>
            let effectiveCount: Int
            if count >= cap {
                effectiveSrc = src.advanced(by: count - cap)
                effectiveCount = cap
                writeIndex = 0
                validCount = 0
            } else {
                effectiveSrc = src
                effectiveCount = count
            }

            let first = min(effectiveCount, cap - writeIndex)
            let second = effectiveCount - first
            let stride = MemoryLayout<Float>.stride
            buffer.withUnsafeMutableBufferPointer { dst in
                guard let base = dst.baseAddress else { return }
                _ = memcpy(base.advanced(by: writeIndex), effectiveSrc, first * stride)
                if second > 0 {
                    _ = memcpy(base, effectiveSrc.advanced(by: first), second * stride)
                }
            }
            writeIndex = (writeIndex + effectiveCount) & mask
            validCount = min(cap, validCount + effectiveCount)

            var sumSq: Float = 0
            vDSP_svesq(effectiveSrc, 1, &sumSq, vDSP_Length(effectiveCount))
            latestRMS = sqrtf(max(0, sumSq / Float(effectiveCount)))
            lastWriteTime = CFAbsoluteTimeGetCurrent()
        }

        mutating func reset() {
            writeIndex = 0
            validCount = 0
            latestRMS = 0
            lastWriteTime = 0
        }
    }

    private struct SendableFloatPtr: @unchecked Sendable {
        let ptr: UnsafePointer<Float>
    }

    /// Converter and scratch buffers owned exclusively by the serial IOProc dispatch queue.
    private final class TapConverterContext: @unchecked Sendable {
        let inputASBD: AudioStreamBasicDescription
        let inputFormat: AVAudioFormat
        let outputFormat: AVAudioFormat
        let converter: AVAudioConverter?
        var inputScratch: AVAudioPCMBuffer
        var outputScratch: AVAudioPCMBuffer?
        let onceFlag = LoopbackOnceFlag()
        let ringLock: OSAllocatedUnfairLock<RingState>

        init?(asbd: AudioStreamBasicDescription, ringLock: OSAllocatedUnfairLock<RingState>) {
            var mutableASBD = asbd
            let resolvedInput: AVAudioFormat?
            if let direct = withUnsafePointer(to: &mutableASBD, { AVAudioFormat(streamDescription: $0) }) {
                resolvedInput = direct
            } else if asbd.mChannelsPerFrame > 0,
                      let layout = AVAudioChannelLayout(
                        layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | asbd.mChannelsPerFrame
                      ) {
                resolvedInput = withUnsafePointer(to: &mutableASBD) {
                    AVAudioFormat(streamDescription: $0, channelLayout: layout)
                }
            } else {
                resolvedInput = nil
            }
            guard let inFmt = resolvedInput,
                  let outFmt = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: SystemAudioLoopback.targetSampleRate,
                    channels: 1,
                    interleaved: false
                  ),
                  let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: 4096) else {
                return nil
            }

            self.inputASBD = asbd
            self.inputFormat = inFmt
            self.outputFormat = outFmt
            self.inputScratch = inBuf
            self.ringLock = ringLock

            let needsConvert = !(
                inFmt.sampleRate == outFmt.sampleRate
                && inFmt.channelCount == 1
                && inFmt.commonFormat == .pcmFormatFloat32
                && !inFmt.isInterleaved
            )
            if needsConvert {
                guard let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
                    return nil
                }
                let ratio = outFmt.sampleRate / max(1.0, inFmt.sampleRate)
                let outCap = max(2048, AVAudioFrameCount(ceil(4096.0 * ratio)) + 64)
                guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCap) else {
                    return nil
                }
                self.converter = conv
                self.outputScratch = outBuf
            } else {
                self.converter = nil
                self.outputScratch = nil
            }
        }

        func ingest(_ inInputData: UnsafePointer<AudioBufferList>) {
            let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let firstSrc = srcList.first, firstSrc.mData != nil, firstSrc.mDataByteSize > 0 else {
                return
            }
            let bytesPerFrame = max(1, Int(inputASBD.mBytesPerFrame))
            let frameCount = Int(firstSrc.mDataByteSize) / bytesPerFrame
            guard frameCount > 0 else { return }

            if AVAudioFrameCount(frameCount) > inputScratch.frameCapacity {
                guard let grown = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
                    return
                }
                inputScratch = grown
            }
            inputScratch.frameLength = AVAudioFrameCount(frameCount)

            let dstList = UnsafeMutableAudioBufferListPointer(inputScratch.mutableAudioBufferList)
            let count = min(srcList.count, dstList.count)
            for i in 0..<count {
                guard let s = srcList[i].mData, let d = dstList[i].mData else { continue }
                let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
                if bytes > 0 {
                    _ = memcpy(d, s, bytes)
                }
            }

            if let converter {
                let ratio = outputFormat.sampleRate / max(1.0, inputFormat.sampleRate)
                let neededOut = max(1024, AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 64)
                if outputScratch == nil || (outputScratch?.frameCapacity ?? 0) < neededOut {
                    outputScratch = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: neededOut)
                }
                guard let outBuf = outputScratch else { return }
                outBuf.frameLength = outBuf.frameCapacity
                let once = onceFlag
                once.provided = false
                nonisolated(unsafe) let inBuf = inputScratch
                var err: NSError?
                let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
                    if once.provided {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    once.provided = true
                    outStatus.pointee = .haveData
                    return inBuf
                }
                guard status != .error, err == nil,
                      outBuf.frameLength > 0,
                      let monoPtr = outBuf.floatChannelData?[0] else {
                    return
                }
                let outCount = Int(outBuf.frameLength)
                let box = SendableFloatPtr(ptr: monoPtr)
                ringLock.withLock { $0.write(box.ptr, count: outCount) }
            } else if let monoPtr = inputScratch.floatChannelData?[0] {
                let box = SendableFloatPtr(ptr: monoPtr)
                ringLock.withLock { $0.write(box.ptr, count: frameCount) }
            }
        }
    }

    private let ringLock = OSAllocatedUnfairLock(initialState: RingState())
    private let lifecycleLock = NSLock()
    private let callbackQueue = DispatchQueue(label: "com.kenveroworks.benson.systemaudio.loopback", qos: .userInteractive)

    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var running: Bool = false

    public init() {}

    deinit {
        stop()
    }

    public var isRunning: Bool {
        lifecycleLock.withLock { running }
    }

    /// Starts capturing the global system-audio mix into the 16 kHz mono ring buffer.
    /// Returns `false` on macOS 14.0–14.1 or when tap/device initialization fails.
    @discardableResult
    public func start(onError: (@Sendable (String) -> Void)? = nil) -> Bool {
        guard #available(macOS 14.2, *) else {
            onError?("System audio loopback requires macOS 14.2 or later.")
            return false
        }
        return startMacOS14_2(onError: onError)
    }

    /// Stops capture and destroys the IOProc, private aggregate device, and process tap cleanly.
    public func stop() {
        let handles: (agg: AudioObjectID, tap: AudioObjectID, proc: AudioDeviceIOProcID?, wasRunning: Bool) =
            lifecycleLock.withLock {
                let h = (aggregateDeviceID, tapID, ioProcID, running)
                aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
                tapID = AudioObjectID(kAudioObjectUnknown)
                ioProcID = nil
                running = false
                return h
            }

        if handles.wasRunning, handles.agg != AudioObjectID(kAudioObjectUnknown) {
            if let proc = handles.proc {
                _ = AudioDeviceStop(handles.agg, proc)
            }
        }
        if let proc = handles.proc, handles.agg != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioDeviceDestroyIOProcID(handles.agg, proc)
        }
        if handles.agg != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyAggregateDevice(handles.agg)
        }
        if #available(macOS 14.2, *), handles.tap != AudioObjectID(kAudioObjectUnknown) {
            _ = AudioHardwareDestroyProcessTap(handles.tap)
        }
        ringLock.withLock { $0.reset() }
    }

    /// Returns up to `count` most-recent 16 kHz mono Float32 far-end samples together with their RMS.
    /// Returns `([], 0)` when stopped, empty, or when buffered audio is stale (> 0.5 s).
    public func readRecent(count: Int) -> (samples: [Float], rms: Float) {
        guard count > 0 else { return ([], 0) }
        let now = CFAbsoluteTimeGetCurrent()
        let samples: [Float] = ringLock.withLock { s in
            guard s.validCount > 0, (now - s.lastWriteTime) <= Self.staleWindowSeconds else {
                return []
            }
            let n = min(count, s.validCount)
            let cap = Self.ringCapacity
            let mask = Self.ringMask
            let start = (s.writeIndex - n) & mask
            let first = min(n, cap - start)
            let second = n - first
            let stride = MemoryLayout<Float>.stride
            return [Float](unsafeUninitializedCapacity: n) { outBuf, initCount in
                guard let outBase = outBuf.baseAddress else {
                    initCount = 0
                    return
                }
                s.buffer.withUnsafeBufferPointer { srcBuf in
                    guard let srcBase = srcBuf.baseAddress else {
                        initCount = 0
                        return
                    }
                    _ = memcpy(outBase, srcBase.advanced(by: start), first * stride)
                    if second > 0 {
                        _ = memcpy(outBase.advanced(by: first), srcBase, second * stride)
                    }
                    initCount = n
                }
            }
        }
        guard !samples.isEmpty else { return ([], 0) }
        var sumSq: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            vDSP_svesq(ptr, 1, &sumSq, vDSP_Length(buf.count))
        }
        return (samples, sqrtf(max(0, sumSq / Float(samples.count))))
    }

    /// Zero-allocation ~4 ns RMS probe of the most recent far-end write (returns `0` when idle or stale).
    internal func latestRMSIfFresh() -> Float {
        let now = CFAbsoluteTimeGetCurrent()
        return ringLock.withLock { s in
            guard s.validCount > 0, (now - s.lastWriteTime) <= Self.staleWindowSeconds else {
                return 0
            }
            return s.latestRMS
        }
    }

    /// Test seam to exercise the ring buffer & RMS calculation without touching CoreAudio hardware.
    internal func _testWriteSamples(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let count = buf.count
            let box = SendableFloatPtr(ptr: base)
            ringLock.withLock { $0.write(box.ptr, count: count) }
        }
    }

    @available(macOS 14.2, *)
    private func startMacOS14_2(onError: (@Sendable (String) -> Void)?) -> Bool {
        let alreadyRunning = lifecycleLock.withLock { running }
        if alreadyRunning { return true }

        // Capture full stereo speaker mix (including Benson's own TTS when playing so AEC can cancel it).
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "Benson System Audio Loopback"
        tapDesc.uuid = UUID()
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var createdTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &createdTap)
        guard tapStatus == noErr, createdTap != AudioObjectID(kAudioObjectUnknown) else {
            onError?("Failed to create Core Audio process tap (OSStatus \(tapStatus)).")
            return false
        }

        func fail(_ message: String, agg: AudioObjectID = AudioObjectID(kAudioObjectUnknown), proc: AudioDeviceIOProcID? = nil) -> Bool {
            if let proc, agg != AudioObjectID(kAudioObjectUnknown) {
                _ = AudioDeviceDestroyIOProcID(agg, proc)
            }
            if agg != AudioObjectID(kAudioObjectUnknown) {
                _ = AudioHardwareDestroyAggregateDevice(agg)
            }
            _ = AudioHardwareDestroyProcessTap(createdTap)
            onError?(message)
            return false
        }

        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(createdTap, &fmtAddr, 0, nil, &asbdSize, &asbd)
        guard fmtStatus == noErr, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else {
            return fail("Failed to read process tap stream format (OSStatus \(fmtStatus)).")
        }

        guard let converterCtx = TapConverterContext(asbd: asbd, ringLock: ringLock) else {
            return fail("Failed to initialize AVAudioConverter for process tap (\(asbd.mSampleRate) Hz).")
        }

        let tapUID = tapDesc.uuid.uuidString
        let tapOnlyDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Benson Loopback Aggregate",
            kAudioAggregateDeviceUIDKey: "com.kenveroworks.benson.loopback.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true
                ]
            ]
        ]

        var createdAgg = AudioObjectID(kAudioObjectUnknown)
        var aggStatus: OSStatus = -1

        // Attach the default output device as clock master only when it has zero input channels
        // (e.g. built-in speakers), guaranteeing `inInputData` delivers solely the process tap stream.
        if let outputUID = Self.defaultOutputOnlyDeviceUID() {
            var clockedDict = tapOnlyDict
            clockedDict[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            clockedDict[kAudioAggregateDeviceSubDeviceListKey] = [
                [kAudioSubDeviceUIDKey: outputUID]
            ]
            aggStatus = AudioHardwareCreateAggregateDevice(clockedDict as CFDictionary, &createdAgg)
        }
        if aggStatus != noErr || createdAgg == AudioObjectID(kAudioObjectUnknown) {
            createdAgg = AudioObjectID(kAudioObjectUnknown)
            aggStatus = AudioHardwareCreateAggregateDevice(tapOnlyDict as CFDictionary, &createdAgg)
        }
        guard aggStatus == noErr, createdAgg != AudioObjectID(kAudioObjectUnknown) else {
            return fail("Failed to create private aggregate device (OSStatus \(aggStatus)).")
        }

        var createdProc: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&createdProc, createdAgg, callbackQueue) { _, inInputData, _, _, _ in
            converterCtx.ingest(inInputData)
        }
        guard procStatus == noErr, let proc = createdProc else {
            return fail("Failed to attach Core Audio IOProc (OSStatus \(procStatus)).", agg: createdAgg)
        }

        ringLock.withLock { $0.reset() }
        let startStatus = AudioDeviceStart(createdAgg, proc)
        guard startStatus == noErr else {
            return fail("Failed to start Core Audio loopback device (OSStatus \(startStatus)).", agg: createdAgg, proc: proc)
        }

        let committed = lifecycleLock.withLock { () -> Bool in
            if running { return false }
            tapID = createdTap
            aggregateDeviceID = createdAgg
            ioProcID = proc
            running = true
            return true
        }
        if !committed {
            _ = AudioDeviceStop(createdAgg, proc)
            _ = AudioDeviceDestroyIOProcID(createdAgg, proc)
            _ = AudioHardwareDestroyAggregateDevice(createdAgg)
            _ = AudioHardwareDestroyProcessTap(createdTap)
            return true
        }
        return true
    }

    private nonisolated static func defaultOutputOnlyDeviceUID() -> String? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        guard inputChannelCount(of: deviceID) == 0 else {
            return nil
        }

        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &uid) == noErr,
              let retained = uid?.takeRetainedValue() else {
            return nil
        }
        let s = (retained as String).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private nonisolated static func inputChannelCount(of deviceID: AudioObjectID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let buffers = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
