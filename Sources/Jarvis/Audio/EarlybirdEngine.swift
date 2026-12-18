import Accelerate
import Foundation

// MARK: - Public Value Types

/// A decoded word from Earlybird-29M along with its exact model probability (product of its subword token probabilities).
public struct EarlybirdWord: Equatable, Sendable {
    public let text: String
    public let confidence: Float

    public init(text: String, confidence: Float) {
        self.text = text
        self.confidence = confidence
    }
}

/// Snapshot emitted after each 80 ms (1,280-sample) incremental audio step or utterance finish.
public struct EarlybirdUpdate: Equatable, Sendable {
    public let time: Double
    public let text: String
    public let words: [EarlybirdWord]
    public let guess: [EarlybirdWord]

    public init(time: Double, text: String, words: [EarlybirdWord], guess: [EarlybirdWord]) {
        self.time = time
        self.text = text
        self.words = words
        self.guess = guess
    }

    /// Minimum word confidence across all words in this update (1.0 when empty).
    public var minWordConfidence: Float {
        words.map(\.confidence).min() ?? 1.0
    }

    /// Returns ONLY the command words (stripping any leading wake word like "Jarvis" or custom phonetic wake variants like "Elinor").
    public func commandWords(wakeWord: String, capturedViaWakeWord: Bool) -> [EarlybirdWord] {
        guard !words.isEmpty else { return [] }
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var slice = ArraySlice(words)
        let wakeTail = wakeWord.split(whereSeparator: { $0.isWhitespace }).last.map(String.init) ?? wakeWord

        if capturedViaWakeWord, let wakeIdx = words.lastIndex(where: {
            let norm = $0.text.lowercased().trimmingCharacters(in: trimChars)
            return WakeAndSTTManager.matchesWakeToken(norm, wakeWord: wakeTail, includeNearMisses: true)
        }) {
            let nextIdx = words.index(after: wakeIdx)
            if nextIdx < words.endIndex {
                slice = words[nextIdx...]
            }
        } else if let first = words.first {
            let norm = first.text.lowercased().trimmingCharacters(in: trimChars)
            if WakeAndSTTManager.matchesWakeToken(norm, wakeWord: wakeTail, includeNearMisses: false), words.count > 1 {
                slice = words.dropFirst()
            }
        }

        return slice.filter { !$0.text.trimmingCharacters(in: trimChars).isEmpty }
    }

    /// Minimum confidence across ONLY the command words (skipping any leading wake word like "Jarvis"
    /// so a lower-probability wake token doesn't needlessly trigger a Parakeet fallback on a crystal-clear command).
    public func minCommandWordConfidence(wakeWord: String, capturedViaWakeWord: Bool) -> Float {
        let meaningful = commandWords(wakeWord: wakeWord, capturedViaWakeWord: capturedViaWakeWord)
        return meaningful.map(\.confidence).min() ?? 1.0
    }
}

public enum EarlybirdError: Error, LocalizedError, Sendable {
    case assetsNotFound
    case invalidSafetensors(String)
    case missingTensor(String)
    case invalidTokenizer(String)

    public var errorDescription: String? {
        switch self {
        case .assetsNotFound:
            return "Earlybird-29M assets not found in Resources/Earlybird."
        case .invalidSafetensors(let detail):
            return "Invalid earlybird.safetensors: \(detail)"
        case .missingTensor(let name):
            return "Missing Earlybird tensor: \(name)"
        case .invalidTokenizer(let detail):
            return "Invalid Earlybird tokenizer.json: \(detail)"
        }
    }
}

// MARK: - SentencePiece BPE Tokenizer (Pure Swift Decoder)

public final class EarlybirdTokenizer: @unchecked Sendable {
    public let idToToken: [String]
    public let isWordStart: [Bool]
    public let vocabSize: Int

    public init(tokenizerJSONURL: URL) throws {
        let data = try Data(contentsOf: tokenizerJSONURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Any] else {
            throw EarlybirdError.invalidTokenizer("missing model.vocab dictionary")
        }

        var maxID = -1
        for (_, v) in vocab {
            if let id = v as? Int, id > maxID {
                maxID = id
            }
        }
        guard maxID >= 2 else {
            throw EarlybirdError.invalidTokenizer("empty vocab")
        }

        var tokens = [String](repeating: "", count: maxID + 1)
        var starts = [Bool](repeating: false, count: maxID + 1)
        for (piece, v) in vocab {
            if let id = v as? Int, id >= 0 && id <= maxID {
                tokens[id] = piece
                starts[id] = piece.hasPrefix("▁")
            }
        }
        self.idToToken = tokens
        self.isWordStart = starts
        self.vocabSize = maxID + 1
    }

    /// Initializer for unit testing without disk I/O.
    public init(idToToken: [String]) {
        self.idToToken = idToToken
        self.isWordStart = idToToken.map { $0.hasPrefix("▁") }
        self.vocabSize = idToToken.count
    }

    @inline(__always)
    public func isStart(_ tokenID: Int) -> Bool {
        guard tokenID >= 0 && tokenID < isWordStart.count else { return false }
        return isWordStart[tokenID]
    }

    /// Decode Moonshine/Earlybird SentencePiece BPE token IDs (skips special IDs 0/1/2, replaces `▁` with space,
    /// decodes `<0xHH>` UTF-8 byte fallback tokens, and trims outer whitespace).
    public func decode(_ tokenIDs: [Int]) -> String {
        guard !tokenIDs.isEmpty else { return "" }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(tokenIDs.count * 4)

        for id in tokenIDs {
            guard id > 2 && id < idToToken.count else { continue }
            let piece = idToToken[id]
            if piece.count == 6,
               piece.hasPrefix("<0x"),
               piece.hasSuffix(">"),
               let byteVal = UInt8(piece.dropFirst(3).dropLast(1), radix: 16) {
                bytes.append(byteVal)
            } else {
                let replaced = piece.replacingOccurrences(of: "▁", with: " ")
                bytes.append(contentsOf: replaced.utf8)
            }
        }

        return String(decoding: bytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Encodes a short wake-word phrase into target SentencePiece BPE token IDs for lightweight dormant-only
    /// logit biasing. Matches lowercase, title-case, and original-case `▁word` greedy longest-prefix pieces,
    /// skipping special tokens (`<= 2`), `<0xHH>` byte fallback tokens, and single-character pieces.
    public func wakeBiasTokenIDs(for phrase: String) -> [Int] {
        let trimmed = phrase.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !trimmed.isEmpty, idToToken.count > 3 else { return [] }
        let words = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init).filter { $0.count >= 2 }
        guard !words.isEmpty else { return [] }

        var pieceToID: [String: Int] = [:]
        pieceToID.reserveCapacity(idToToken.count)
        for id in 3..<idToToken.count {
            let piece = idToToken[id]
            guard !piece.isEmpty,
                  !(piece.count == 6 && piece.hasPrefix("<0x") && piece.hasSuffix(">")) else {
                continue
            }
            if pieceToID[piece] == nil {
                pieceToID[piece] = id
            }
        }

        func greedyEncode(_ target: String) -> [Int] {
            var ids: [Int] = []
            var idx = target.startIndex
            let maxPieceChars = 24
            while idx < target.endIndex {
                var matchedID: Int?
                var matchedEnd = idx
                let remaining = target.distance(from: idx, to: target.endIndex)
                var len = min(remaining, maxPieceChars)
                while len >= 1 {
                    let end = target.index(idx, offsetBy: len)
                    let sub = String(target[idx..<end])
                    if let id = pieceToID[sub] {
                        matchedID = id
                        matchedEnd = end
                        break
                    }
                    len -= 1
                }
                if let id = matchedID {
                    ids.append(id)
                    idx = matchedEnd
                } else {
                    idx = target.index(after: idx)
                }
            }
            return ids
        }

        var seen: Set<Int> = []
        var result: [Int] = []
        for word in words {
            let lower = word.lowercased()
            let titled = lower.prefix(1).uppercased() + lower.dropFirst()
            var forms: [String] = ["▁" + lower]
            if titled != lower {
                forms.append("▁" + titled)
            }
            if word != lower && word != titled {
                forms.append("▁" + word)
            }
            for form in forms {
                for id in greedyEncode(form) {
                    let stripped = idToToken[id].replacingOccurrences(of: "▁", with: "")
                    guard stripped.count >= 2 else { continue }
                    if seen.insert(id).inserted {
                        result.append(id)
                    }
                }
            }
        }
        return result
    }
}

// MARK: - Packed Quantized Weight Matrix (Group-128 Q4/Q8 + Fused NEON GEMV & L2-Tiled GEMM)

/// Compact quantized weight matrix kept packed in RAM (~17.5 MB total for Earlybird-29M vs ~116 MB FP32):
/// - Preserves exact group-128 `Float(code) * scale + zero` dequantization math
/// - Fused ARM64 NEON SIMD8 GEMV for `rows <= 4` (zero FP32 unpack allocation, 8× lower memory bandwidth)
/// - Reusable L2-tiled dequant buffer feeding `cblas_sgemm` for larger `rows`
public struct EarlybirdPackedMatrix: Sendable {
    public enum Storage: Sendable {
        case q4(qBytes: [UInt8], scales: [Float], zeros: [Float], qRows: Int, qN: Int, numGroups: Int, groupSize: Int, totalCodes: Int)
        case q8(qBytes: [UInt8], scales: [Float], zeros: [Float], qRows: Int, qN: Int, numGroups: Int, groupSize: Int, totalCodes: Int)
        case fp32([Float])
    }

    public let rows: Int    // outDim
    public let cols: Int    // inDim
    public let storage: Storage

    public var count: Int { rows * cols }

    public init(rows: Int, cols: Int, storage: Storage) {
        self.rows = rows
        self.cols = cols
        self.storage = storage
    }

    /// Dequantize a single row `r` (`0..<rows`) into `dst[dstOffset ..< dstOffset + cols]`.
    public func dequantizeRow(_ r: Int, into dst: inout [Float], dstOffset: Int) {
        guard r >= 0 && r < rows else { return }
        dst.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress?.advanced(by: dstOffset) else { return }
            dequantizeRows(r..<(r + 1), into: dstBase)
        }
    }

    /// Dequantize contiguous rows `rowRange` into `dstPtr` (must have capacity `(rowRange.count) * cols`).
    public func dequantizeRows(_ rowRange: Range<Int>, into dstPtr: UnsafeMutablePointer<Float>) {
        let countR = rowRange.count
        guard countR > 0 && cols > 0 else { return }
        switch storage {
        case .fp32(let w):
            w.withUnsafeBufferPointer { wBuf in
                guard let wBase = wBuf.baseAddress else { return }
                memcpy(dstPtr, wBase.advanced(by: rowRange.lowerBound * cols), countR * cols * MemoryLayout<Float>.size)
            }

        case .q4(let qBytes, let scales, let zeros, let qRows, let qN, let numGroups, let groupSize, let totalCodes):
            qBytes.withUnsafeBufferPointer { qBuf in
                scales.withUnsafeBufferPointer { sBuf in
                    zeros.withUnsafeBufferPointer { zBuf in
                        guard let qPtr = qBuf.baseAddress,
                              let sPtr = sBuf.baseAddress,
                              let zPtr = zBuf.baseAddress else { return }
                        let aligned = (qRows == rows && qN == cols && totalCodes >= rows * cols && (cols & 1) == 0 && (groupSize & 1) == 0)
                        if aligned {
                            let rowByteStride = cols >> 1
                            for localR in 0..<countR {
                                let r = rowRange.lowerBound + localR
                                let byteBase = r * rowByteStride
                                let sRowBase = r * numGroups
                                let outRow = dstPtr.advanced(by: localR * cols)
                                for g in 0..<numGroups {
                                    let cStart = g * groupSize
                                    let cEnd = min(cols, cStart + groupSize)
                                    if cStart >= cEnd { break }
                                    let sc = sPtr[sRowBase + g]
                                    let zr = zPtr[sRowBase + g]
                                    var c = cStart
                                    while c < cEnd {
                                        let byte = qPtr[byteBase + (c >> 1)]
                                        outRow[c] = Float(byte & 0x0F) * sc + zr
                                        outRow[c + 1] = Float(byte >> 4) * sc + zr
                                        c += 2
                                    }
                                }
                            }
                        } else {
                            let qLen = qBuf.count
                            for localR in 0..<countR {
                                let r = rowRange.lowerBound + localR
                                let rowBase = r * cols
                                let outRow = dstPtr.advanced(by: localR * cols)
                                for c in 0..<cols {
                                    let idx = rowBase + c
                                    let byteIdx = idx >> 1
                                    if idx < totalCodes && byteIdx < qLen {
                                        let byte = qPtr[byteIdx]
                                        let code: UInt8 = (idx & 1) == 0 ? (byte & 0x0F) : (byte >> 4)
                                        let qr = idx / qN
                                        let qc = idx % qN
                                        let sg = qr * numGroups + (qc / groupSize)
                                        outRow[c] = Float(code) * sPtr[sg] + zPtr[sg]
                                    } else {
                                        outRow[c] = 0
                                    }
                                }
                            }
                        }
                    }
                }
            }

        case .q8(let qBytes, let scales, let zeros, let qRows, let qN, let numGroups, let groupSize, let totalCodes):
            qBytes.withUnsafeBufferPointer { qBuf in
                scales.withUnsafeBufferPointer { sBuf in
                    zeros.withUnsafeBufferPointer { zBuf in
                        guard let qPtr = qBuf.baseAddress,
                              let sPtr = sBuf.baseAddress,
                              let zPtr = zBuf.baseAddress else { return }
                        let aligned = (qRows == rows && qN == cols && totalCodes >= rows * cols)
                        if aligned {
                            for localR in 0..<countR {
                                let r = rowRange.lowerBound + localR
                                let rowBase = r * cols
                                let sRowBase = r * numGroups
                                let outRow = dstPtr.advanced(by: localR * cols)
                                for g in 0..<numGroups {
                                    let cStart = g * groupSize
                                    let cEnd = min(cols, cStart + groupSize)
                                    if cStart >= cEnd { break }
                                    let sc = sPtr[sRowBase + g]
                                    let zr = zPtr[sRowBase + g]
                                    for c in cStart..<cEnd {
                                        outRow[c] = Float(qPtr[rowBase + c]) * sc + zr
                                    }
                                }
                            }
                        } else {
                            let qLen = qBuf.count
                            for localR in 0..<countR {
                                let r = rowRange.lowerBound + localR
                                let rowBase = r * cols
                                let outRow = dstPtr.advanced(by: localR * cols)
                                for c in 0..<cols {
                                    let idx = rowBase + c
                                    if idx < totalCodes && idx < qLen {
                                        let qr = idx / qN
                                        let qc = idx % qN
                                        let sg = qr * numGroups + (qc / groupSize)
                                        outRow[c] = Float(qPtr[idx]) * sPtr[sg] + zPtr[sg]
                                    } else {
                                        outRow[c] = 0
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Reusable per-stream scratch workspace eliminating per-step allocations for fused GEMV, L2-tiled GEMM, and softmax.
public final class EarlybirdWorkspace {
    var tileBuf: [Float] = []
    var xEven: [Float] = []
    var xOdd: [Float] = []
    var xGroupSum: [Float] = []
    var scores: [Float] = []
    var expBuf: [Float] = []

    public init() {}

    @inline(__always)
    func ensureTileCapacity(_ count: Int) {
        if tileBuf.count < count {
            tileBuf = [Float](repeating: 0, count: count)
        }
    }

    @inline(__always)
    func ensureGEMVScratch(rows: Int, halfIn: Int, numGroups: Int) {
        if xEven.count < rows * halfIn {
            xEven = [Float](repeating: 0, count: rows * halfIn)
        }
        if xOdd.count < rows * halfIn {
            xOdd = [Float](repeating: 0, count: rows * halfIn)
        }
        if xGroupSum.count < rows * numGroups {
            xGroupSum = [Float](repeating: 0, count: rows * numGroups)
        }
    }

    @inline(__always)
    func ensureScoresCapacity(_ count: Int) {
        if scores.count < count {
            scores = [Float](repeating: 0, count: max(count, 256))
        }
    }

    @inline(__always)
    func ensureExpCapacity(_ count: Int) {
        if expBuf.count < count {
            expBuf = [Float](repeating: 0, count: count)
        }
    }
}

struct EarlybirdEncoderLayerWeights {
    let inputLNGammaBaked: [Float]     // [320] (unit_offset +1.0 pre-baked at load!)
    let postAttnLNGammaBaked: [Float]  // [320] (unit_offset +1.0 pre-baked at load!)
    let qProj: EarlybirdPackedMatrix   // [320, 320]
    let kProj: EarlybirdPackedMatrix   // [320, 320]
    let vProj: EarlybirdPackedMatrix   // [320, 320]
    let oProj: EarlybirdPackedMatrix   // [320, 320]
    let fc1Weight: EarlybirdPackedMatrix // [1280, 320]
    let fc1Bias: [Float]               // [1280]
    let fc2Weight: EarlybirdPackedMatrix // [320, 1280]
    let fc2Bias: [Float]               // [320]
}

struct EarlybirdDecoderLayerWeights {
    let inputLNWeight: [Float]         // [320] (no +1.0 offset)
    let postAttnLNWeight: [Float]      // [320]
    let finalLNWeight: [Float]         // [320]
    let selfQProj: EarlybirdPackedMatrix // [320, 320]
    let selfKProj: EarlybirdPackedMatrix // [320, 320]
    let selfVProj: EarlybirdPackedMatrix // [320, 320]
    let selfOProj: EarlybirdPackedMatrix // [320, 320]
    let encQProj: EarlybirdPackedMatrix  // [320, 320]
    let encKProj: EarlybirdPackedMatrix  // [320, 320]
    let encVProj: EarlybirdPackedMatrix  // [320, 320]
    let encOProj: EarlybirdPackedMatrix  // [320, 320]
    let fc1Weight: EarlybirdPackedMatrix // [2560, 320]
    let fc1Bias: [Float]               // [2560]
    let fc2Weight: EarlybirdPackedMatrix // [320, 1280]
    let fc2Bias: [Float]               // [320]
}

/// Immutable, thread-safe in-memory Earlybird-29M model weights + tokenizer (~17.5 MB packed Q4/Q8, loads in ~10 ms).
public final class EarlybirdModel: @unchecked Sendable {
    public static let sampleRate: Int = 16_000
    public static let stepSamples: Int = 1_280 // 80 ms
    public static let frameLen: Int = 80       // 5 ms
    public static let hiddenSize: Int = 320
    public static let intermediateSize: Int = 1_280
    public static let numHeads: Int = 8
    public static let headDim: Int = 40
    public static let rotaryDim: Int = 32      // partial_rotary_factor = 0.8 * 40
    public static let bosTokenID: Int = 1
    public static let eosTokenID: Int = 2
    /// Sliced to 1,024 frames (~20.48s max stream duration), saving ~3.9 MB vs full 4,096-frame table.
    public static let maxPosEmb: Int = 1_024

    public let tokenizer: EarlybirdTokenizer
    public let vocabSize: Int
    public let encoderBack: [Int]
    public let encoderAhead: [Int]

    // Audio frontend
    let compK: Float                     // exp(log_k)
    let embedLinear: EarlybirdPackedMatrix // [320, 80] (no bias)
    let conv1Weight: EarlybirdPackedMatrix // [640, 1600] ([640, 320, 5])
    let conv1Bias: [Float]               // [640]
    let conv2Weight: EarlybirdPackedMatrix // [320, 3200] ([320, 640, 5])
    let conv2Bias: [Float]               // [320]

    // Encoder
    let encoderLayers: [EarlybirdEncoderLayerWeights]
    let encoderFinalNormGammaBaked: [Float] // [320] (unit_offset +1.0 pre-baked at load!)

    // Decoder
    public let embedTokens: EarlybirdPackedMatrix // [vocabSize, 320] (also tied to proj_out.weight)
    let posEmb: [Float]                  // [posEmbFrames, 320] (<= 1024 frames)
    let posEmbFrames: Int
    let decoderLayers: [EarlybirdDecoderLayerWeights]
    let decoderNormWeight: [Float]       // [320] (no +1.0 offset)

    // Precomputed RoPE inv_freq (16 frequencies for rotaryDim = 32)
    let ropeInvFreq: [Double]

    /// Resolve the `Earlybird/` resource directory inside `Jarvis.app`, the dev workspace, or `/tmp/earlybird`.
    public static func resolveModelDirectory() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("Earlybird", isDirectory: true))
        }
        candidates.append(
            Bundle.main.bundleURL
                .appendingPathComponent("Contents", isDirectory: true)
                .appendingPathComponent("Resources", isDirectory: true)
                .appendingPathComponent("Earlybird", isDirectory: true)
        )
        #if DEBUG
        candidates.append(
            URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
                .appendingPathComponent("Resources", isDirectory: true)
                .appendingPathComponent("Earlybird", isDirectory: true)
        )
        // Repo root derived from source file path for `swift test` only (never embedded in release binaries!)
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Audio
            .deletingLastPathComponent() // Jarvis
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // repo root
        candidates.append(
            sourceRoot
                .appendingPathComponent("Resources", isDirectory: true)
                .appendingPathComponent("Earlybird", isDirectory: true)
        )
        #endif

        for dir in candidates {
            let weights = dir.appendingPathComponent("earlybird.safetensors")
            let tok = dir.appendingPathComponent("tokenizer.json")
            let cfg = dir.appendingPathComponent("config.json")
            if fm.fileExists(atPath: weights.path),
               fm.fileExists(atPath: tok.path),
               fm.fileExists(atPath: cfg.path) {
                return dir
            }
        }
        return nil
    }

    public static func loadDefault() throws -> EarlybirdModel {
        guard let dir = resolveModelDirectory() else {
            throw EarlybirdError.assetsNotFound
        }
        return try EarlybirdModel(directory: dir)
    }

    public init(directory: URL) throws {
        let tokURL = directory.appendingPathComponent("tokenizer.json")
        let cfgURL = directory.appendingPathComponent("config.json")
        let weightsURL = directory.appendingPathComponent("earlybird.safetensors")

        self.tokenizer = try EarlybirdTokenizer(tokenizerJSONURL: tokURL)
        self.vocabSize = tokenizer.vocabSize

        // Parse sliding windows & RoPE theta from config.json
        var back: [Int] = [16, 16, 16, 16, 16, 16]
        var ahead: [Int] = [3, 3, 0, 0, 3, 3]
        var ropeTheta: Double = 10_000.0
        if let cfgData = try? Data(contentsOf: cfgURL),
           let cfg = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any] {
            if let encCfg = cfg["encoder_config"] as? [String: Any],
               let windows = encCfg["sliding_windows"] as? [[Int]],
               windows.count == 6 {
                back = windows.map { $0.first ?? 16 }
                ahead = windows.map { max(0, ($0.count > 1 ? $0[1] : 0) - 1) }
            }
            if let ropeCfg = cfg["rope_parameters"] as? [String: Any],
               let theta = ropeCfg["rope_theta"] as? Double {
                ropeTheta = theta
            }
        }
        self.encoderBack = back
        self.encoderAhead = ahead

        let halfRot = Self.rotaryDim / 2 // 16
        var invFreq = [Double](repeating: 0, count: halfRot)
        for k in 0..<halfRot {
            invFreq[k] = 1.0 / pow(ropeTheta, Double(2 * k) / Double(Self.rotaryDim))
        }
        self.ropeInvFreq = invFreq

        // Load packed Q4/Q8 & compact FP16 tensors directly without unpacking to FP32 (~-98.5 MB RAM!)
        let rawTensors = try Self.loadPackedSafetensors(at: weightsURL)

        func reqVec(_ key: String) throws -> [Float] {
            guard let t = rawTensors[key] else { throw EarlybirdError.missingTensor(key) }
            switch t {
            case .fp32(let arr):
                return arr
            case .quantized(let bits, let qBytes, let scales, let zeros, let rows, let n, let numGroups, let groupSize, let totalCodes):
                return qBytes.withUnsafeBufferPointer { buf in
                    Self.unpackQuantizedGroup128(
                        qBytes: buf,
                        scales: scales,
                        zeros: zeros,
                        bits: bits,
                        rows: rows,
                        n: n,
                        numGroups: numGroups,
                        groupSize: groupSize,
                        totalCodes: totalCodes
                    )
                }
            }
        }

        func reqBakedGamma(_ key: String) throws -> [Float] {
            let raw = try reqVec(key)
            return raw.map { $0 + 1.0 }
        }

        func reqMat(_ key: String, rows: Int, cols: Int) throws -> EarlybirdPackedMatrix {
            guard let t = rawTensors[key] else { throw EarlybirdError.missingTensor(key) }
            switch t {
            case .fp32(let arr):
                return EarlybirdPackedMatrix(rows: rows, cols: cols, storage: .fp32(arr))
            case .quantized(let bits, let qBytes, let scales, let zeros, let qRows, let qN, let numGroups, let groupSize, let totalCodes):
                if bits == 4 {
                    return EarlybirdPackedMatrix(
                        rows: rows,
                        cols: cols,
                        storage: .q4(
                            qBytes: qBytes,
                            scales: scales,
                            zeros: zeros,
                            qRows: qRows,
                            qN: qN,
                            numGroups: numGroups,
                            groupSize: groupSize,
                            totalCodes: totalCodes
                        )
                    )
                }
                return EarlybirdPackedMatrix(
                    rows: rows,
                    cols: cols,
                    storage: .q8(
                        qBytes: qBytes,
                        scales: scales,
                        zeros: zeros,
                        qRows: qRows,
                        qN: qN,
                        numGroups: numGroups,
                        groupSize: groupSize,
                        totalCodes: totalCodes
                    )
                )
            }
        }

        let d = Self.hiddenSize
        let mid = Self.intermediateSize

        let logKArr = try reqVec("model.encoder.embedder.comp.log_k")
        guard let logK = logKArr.first else {
            throw EarlybirdError.missingTensor("model.encoder.embedder.comp.log_k")
        }
        self.compK = expf(logK)
        self.embedLinear = try reqMat("model.encoder.embedder.linear.weight", rows: d, cols: Self.frameLen)
        self.conv1Weight = try reqMat("model.encoder.embedder.conv1.weight", rows: 2 * d, cols: d * 5)
        self.conv1Bias = try reqVec("model.encoder.embedder.conv1.bias")
        self.conv2Weight = try reqMat("model.encoder.embedder.conv2.weight", rows: d, cols: 2 * d * 5)
        self.conv2Bias = try reqVec("model.encoder.embedder.conv2.bias")

        var encLayers: [EarlybirdEncoderLayerWeights] = []
        encLayers.reserveCapacity(6)
        for l in 0..<6 {
            let p = "model.encoder.layers.\(l)"
            encLayers.append(EarlybirdEncoderLayerWeights(
                inputLNGammaBaked: try reqBakedGamma("\(p).input_layernorm.gamma"),
                postAttnLNGammaBaked: try reqBakedGamma("\(p).post_attention_layernorm.gamma"),
                qProj: try reqMat("\(p).self_attn.q_proj.weight", rows: d, cols: d),
                kProj: try reqMat("\(p).self_attn.k_proj.weight", rows: d, cols: d),
                vProj: try reqMat("\(p).self_attn.v_proj.weight", rows: d, cols: d),
                oProj: try reqMat("\(p).self_attn.o_proj.weight", rows: d, cols: d),
                fc1Weight: try reqMat("\(p).mlp.fc1.weight", rows: mid, cols: d),
                fc1Bias: try reqVec("\(p).mlp.fc1.bias"),
                fc2Weight: try reqMat("\(p).mlp.fc2.weight", rows: d, cols: mid),
                fc2Bias: try reqVec("\(p).mlp.fc2.bias")
            ))
        }
        self.encoderLayers = encLayers
        self.encoderFinalNormGammaBaked = try reqBakedGamma("model.encoder.final_norm.gamma")

        self.embedTokens = try reqMat("model.decoder.embed_tokens.weight", rows: vocabSize, cols: d)
        let posRaw = try reqVec("model.decoder.pos_emb.weight")
        let maxElems = Self.maxPosEmb * d
        if posRaw.count > maxElems {
            self.posEmb = Array(posRaw.prefix(maxElems))
        } else {
            self.posEmb = posRaw
        }
        self.posEmbFrames = max(1, self.posEmb.count / d)
        self.decoderNormWeight = try reqVec("model.decoder.norm.weight")

        var decLayers: [EarlybirdDecoderLayerWeights] = []
        decLayers.reserveCapacity(6)
        for l in 0..<6 {
            let p = "model.decoder.layers.\(l)"
            decLayers.append(EarlybirdDecoderLayerWeights(
                inputLNWeight: try reqVec("\(p).input_layernorm.weight"),
                postAttnLNWeight: try reqVec("\(p).post_attention_layernorm.weight"),
                finalLNWeight: try reqVec("\(p).final_layernorm.weight"),
                selfQProj: try reqMat("\(p).self_attn.q_proj.weight", rows: d, cols: d),
                selfKProj: try reqMat("\(p).self_attn.k_proj.weight", rows: d, cols: d),
                selfVProj: try reqMat("\(p).self_attn.v_proj.weight", rows: d, cols: d),
                selfOProj: try reqMat("\(p).self_attn.o_proj.weight", rows: d, cols: d),
                encQProj: try reqMat("\(p).encoder_attn.q_proj.weight", rows: d, cols: d),
                encKProj: try reqMat("\(p).encoder_attn.k_proj.weight", rows: d, cols: d),
                encVProj: try reqMat("\(p).encoder_attn.v_proj.weight", rows: d, cols: d),
                encOProj: try reqMat("\(p).encoder_attn.o_proj.weight", rows: d, cols: d),
                fc1Weight: try reqMat("\(p).mlp.fc1.weight", rows: mid * 2, cols: d),
                fc1Bias: try reqVec("\(p).mlp.fc1.bias"),
                fc2Weight: try reqMat("\(p).mlp.fc2.weight", rows: d, cols: mid),
                fc2Bias: try reqVec("\(p).mlp.fc2.bias")
            ))
        }
        self.decoderLayers = decLayers
    }

    public func makeStream(guessWords: Int = 2) -> EarlybirdStream {
        EarlybirdStream(model: self, guessWords: guessWords)
    }

    /// One-shot non-streaming transcription of 16 kHz mono Float32 samples (identical output to streaming).
    public func transcribe(_ pcm16kFloat: [Float], guessWords: Int = 0) -> EarlybirdUpdate {
        let stream = makeStream(guessWords: guessWords)
        stream.stepRaw(pcm16kFloat, includeGuess: guessWords > 0)
        return stream.currentUpdate()
    }

    // MARK: - Safetensors Parser & Packed Group-128 Loader

    private struct TensorEntry {
        let dtype: String
        let shape: [Int]
        let start: Int
        let end: Int
    }

    private enum RawPackedTensor {
        case fp32([Float])
        case quantized(bits: Int, qBytes: [UInt8], scales: [Float], zeros: [Float], rows: Int, n: Int, numGroups: Int, groupSize: Int, totalCodes: Int)
    }

    private static func loadPackedSafetensors(at url: URL) throws -> [String: RawPackedTensor] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 8 else {
            throw EarlybirdError.invalidSafetensors("file shorter than 8 bytes")
        }

        // Little-endian UInt64 header length
        var headerLenU64: UInt64 = 0
        for i in 0..<8 {
            headerLenU64 |= UInt64(data[i]) << UInt64(i * 8)
        }
        let headerLen = Int(headerLenU64)
        let dataBase = 8 + headerLen
        guard headerLen > 0, dataBase <= data.count else {
            throw EarlybirdError.invalidSafetensors("invalid header length \(headerLen)")
        }

        let headerData = data.subdata(in: 8..<dataBase)
        guard let headerObj = try JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let metaDict = headerObj["__metadata__"] as? [String: Any],
              let ebMetaStr = metaDict["earlybird"] as? String,
              let ebMetaData = ebMetaStr.data(using: .utf8),
              let ebMeta = try JSONSerialization.jsonObject(with: ebMetaData) as? [String: [String: Any]] else {
            throw EarlybirdError.invalidSafetensors("missing __metadata__.earlybird")
        }

        var entries: [String: TensorEntry] = [:]
        entries.reserveCapacity(headerObj.count)
        for (key, value) in headerObj where key != "__metadata__" {
            guard let dict = value as? [String: Any],
                  let dtype = dict["dtype"] as? String,
                  let shape = dict["shape"] as? [Int],
                  let offsets = dict["data_offsets"] as? [Int],
                  offsets.count == 2,
                  offsets[0] >= 0,
                  offsets[1] >= offsets[0],
                  dataBase + offsets[1] <= data.count else {
                continue
            }
            entries[key] = TensorEntry(dtype: dtype, shape: shape, start: dataBase + offsets[0], end: dataBase + offsets[1])
        }

        var out: [String: RawPackedTensor] = [:]
        out.reserveCapacity(ebMeta.count)

        try data.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                throw EarlybirdError.invalidSafetensors("empty buffer")
            }

            func readF16(_ entry: TensorEntry, maxElements: Int? = nil) -> [Float] {
                let avail = (entry.end - entry.start) / 2
                let count = maxElements.map { min($0, avail) } ?? avail
                var arr = [Float](repeating: 0, count: count)
                var offset = entry.start
                for i in 0..<count {
                    let bits = UInt16(basePtr[offset]) | (UInt16(basePtr[offset + 1]) << 8)
                    arr[i] = Self.float16BitsToFloat32(bits)
                    offset += 2
                }
                return arr
            }

            let maxPosEmbElems = Self.maxPosEmb * Self.hiddenSize

            for (name, m) in ebMeta {
                let bits = (m["bits"] as? Int) ?? 16
                if bits == 16 {
                    guard let entry = entries[name] else {
                        throw EarlybirdError.missingTensor(name)
                    }
                    let cap: Int? = (name == "model.decoder.pos_emb.weight") ? maxPosEmbElems : nil
                    out[name] = .fp32(readF16(entry, maxElements: cap))
                    continue
                }

                guard let qEntry = entries[name + ".q"],
                      let sEntry = entries[name + ".s"],
                      let zEntry = entries[name + ".z"],
                      let n = m["n"] as? Int,
                      let group = m["group"] as? Int,
                      sEntry.shape.count == 2 else {
                    throw EarlybirdError.missingTensor(name)
                }

                let rows = sEntry.shape[0]
                let numGroups = sEntry.shape[1]
                let scales = readF16(sEntry)
                let zeros = readF16(zEntry)
                let qPtr = basePtr.advanced(by: qEntry.start)
                let qByteCount = qEntry.end - qEntry.start
                let expectedCodes = (m["codes"] as? Int) ?? (rows * n)
                let qBytes = Array(UnsafeBufferPointer(start: qPtr, count: qByteCount))

                out[name] = .quantized(
                    bits: bits,
                    qBytes: qBytes,
                    scales: scales,
                    zeros: zeros,
                    rows: rows,
                    n: n,
                    numGroups: numGroups,
                    groupSize: group,
                    totalCodes: expectedCodes
                )
            }
        }

        return out
    }

    /// Exact pure-Swift dequantizer matching `earlybird.py:_unpack` for 4-bit packed nibbles and 8-bit group-128 tensors.
    public static func unpackQuantizedGroup128(
        qBytes: UnsafeBufferPointer<UInt8>,
        scales: [Float],
        zeros: [Float],
        bits: Int,
        rows: Int,
        n: Int,
        numGroups: Int,
        groupSize: Int,
        totalCodes: Int
    ) -> [Float] {
        let count = min(rows * n, totalCodes)
        var result = [Float](repeating: 0, count: count)
        if bits == 4 {
            for r in 0..<rows {
                let rowBase = r * n
                let sRowBase = r * numGroups
                for c in 0..<n {
                    let idx = rowBase + c
                    guard idx < count else { break }
                    let byteIdx = idx >> 1
                    guard byteIdx < qBytes.count else { break }
                    let byte = qBytes[byteIdx]
                    let code: UInt8 = (idx & 1) == 0 ? (byte & 0x0F) : (byte >> 4)
                    let g = c / groupSize
                    result[idx] = Float(code) * scales[sRowBase + g] + zeros[sRowBase + g]
                }
            }
        } else {
            for r in 0..<rows {
                let rowBase = r * n
                let sRowBase = r * numGroups
                for c in 0..<n {
                    let idx = rowBase + c
                    guard idx < count, idx < qBytes.count else { break }
                    let g = c / groupSize
                    result[idx] = Float(qBytes[idx]) * scales[sRowBase + g] + zeros[sRowBase + g]
                }
            }
        }
        return result
    }

    @inline(__always)
    public static func float16BitsToFloat32(_ bits: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: bits))
        #else
        let sign = UInt32((bits & 0x8000) >> 15)
        let exp = UInt32((bits & 0x7C00) >> 10)
        let frac = UInt32(bits & 0x03FF)
        if exp == 0 {
            if frac == 0 {
                return Float(bitPattern: sign << 31)
            }
            var f = frac
            var e: Int32 = -14
            while (f & 0x0400) == 0 {
                f <<= 1
                e -= 1
            }
            f &= 0x03FF
            let bits32 = (sign << 31) | (UInt32(e + 127) << 23) | (f << 13)
            return Float(bitPattern: bits32)
        } else if exp == 31 {
            let bits32 = (sign << 31) | (0xFF << 23) | (frac << 13)
            return Float(bitPattern: bits32)
        } else {
            let bits32 = (sign << 31) | ((exp + 112) << 23) | (frac << 13)
            return Float(bitPattern: bits32)
        }
        #endif
    }
}

// MARK: - Math Primitives (Public for Unit Testing)

public enum EarlybirdMath {
    /// Per-frame CMVN matching `MoonshineStreamingEncoderEmbedder.cmvn` (`eps = 1e-6`).
    public static func applyFrameCMVN(_ frame: [Float], eps: Float = 1e-6) -> [Float] {
        let n = frame.count
        guard n > 0 else { return [] }
        var out = [Float](repeating: 0, count: n)
        frame.withUnsafeBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                let len = vDSP_Length(n)
                var mean: Float = 0
                vDSP_meanv(src, 1, &mean, len)
                var negMean = -mean
                vDSP_vsadd(src, 1, &negMean, dst, 1, len)
                var sqSum: Float = 0
                vDSP_svesq(dst, 1, &sqSum, len)
                var invRMS = 1.0 / sqrtf(sqSum / Float(n) + eps)
                vDSP_vsmul(dst, 1, &invRMS, dst, 1, len)
            }
        }
        return out
    }

    /// Row-wise LayerNorm (`eps = 1e-5`). Set `unitOffset = 1.0` for `MoonshineStreamingLayerNorm` (encoder),
    /// and `unitOffset = 0.0` for standard `nn.LayerNorm(bias=False)` (decoder) or pre-baked encoder gammas.
    public static func applyLayerNorm(
        _ x: [Float],
        rows: Int,
        dim: Int,
        weight: [Float],
        unitOffset: Float,
        eps: Float = 1e-5
    ) -> [Float] {
        guard rows > 0, dim > 0 else { return [] }
        var out = [Float](repeating: 0, count: rows * dim)
        let invDim = 1.0 / Float(dim)
        let dimLen = vDSP_Length(dim)
        x.withUnsafeBufferPointer { xBuf in
            weight.withUnsafeBufferPointer { wBuf in
                out.withUnsafeMutableBufferPointer { oBuf in
                    guard let xBase = xBuf.baseAddress,
                          let wBase = wBuf.baseAddress,
                          let oBase = oBuf.baseAddress else { return }
                    for r in 0..<rows {
                        let base = r * dim
                        let xRow = xBase.advanced(by: base)
                        let oRow = oBase.advanced(by: base)
                        var mean: Float = 0
                        vDSP_meanv(xRow, 1, &mean, dimLen)
                        var negMean = -mean
                        vDSP_vsadd(xRow, 1, &negMean, oRow, 1, dimLen)
                        var varSum: Float = 0
                        vDSP_svesq(oRow, 1, &varSum, dimLen)
                        var invStd = 1.0 / sqrtf(varSum * invDim + eps)
                        vDSP_vsmul(oRow, 1, &invStd, oRow, 1, dimLen)
                        if unitOffset == 0.0 {
                            vDSP_vmul(oRow, 1, wBase, 1, oRow, 1, dimLen)
                        } else {
                            for j in 0..<dim {
                                oRow[j] *= (wBase[j] + unitOffset)
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// Moonshine decoder gated SiLU activation (vectorized via Accelerate `vvexpf`):
    /// First half `0..<half` is `val`, second half `half..<2*half` is `gate` -> `silu(gate) * val`.
    public static func applyDecoderGatedSiLU(_ up: [Float], rows: Int, half: Int) -> [Float] {
        guard rows > 0, half > 0 else { return [] }
        let stride = half * 2
        var out = [Float](repeating: 0, count: rows * half)
        var expScratch = [Float](repeating: 0, count: half)
        var one: Float = 1.0
        let halfLen = vDSP_Length(half)
        var half32 = Int32(half)

        up.withUnsafeBufferPointer { upBuf in
            out.withUnsafeMutableBufferPointer { outBuf in
                expScratch.withUnsafeMutableBufferPointer { scrBuf in
                    guard let upBase = upBuf.baseAddress,
                          let outBase = outBuf.baseAddress,
                          let scr = scrBuf.baseAddress else { return }
                    for r in 0..<rows {
                        let valPtr = upBase.advanced(by: r * stride)
                        let gatePtr = valPtr.advanced(by: half)
                        let dstPtr = outBase.advanced(by: r * half)
                        // scr = 1 + exp(-gate)
                        vDSP_vneg(gatePtr, 1, scr, 1, halfLen)
                        vvexpf(scr, scr, &half32)
                        vDSP_vsadd(scr, 1, &one, scr, 1, halfLen)
                        // dst = val * gate / (1 + exp(-gate))
                        vDSP_vmul(valPtr, 1, gatePtr, 1, dstPtr, 1, halfLen)
                        vDSP_vdiv(scr, 1, dstPtr, 1, dstPtr, 1, halfLen)
                    }
                }
            }
        }
        return out
    }

    /// Exact GELU: `0.5 * x * (1 + erf(x / sqrt(2)))`.
    @inline(__always)
    public static func geluInPlace(_ x: inout [Float]) {
        let invSqrt2: Float = 0.7071067811865475
        x.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            let n = buf.count
            for i in 0..<n {
                let v = ptr[i]
                ptr[i] = 0.5 * v * (1.0 + erff(v * invSqrt2))
            }
        }
    }

    /// Vectorized SiLU: `x / (1 + exp(-x))` via Accelerate `vvexpf`.
    @inline(__always)
    public static func siluInPlace(_ x: inout [Float]) {
        let n = x.count
        guard n > 0 else { return }
        var denom = [Float](repeating: 0, count: n)
        var one: Float = 1.0
        var n32 = Int32(n)
        let nLen = vDSP_Length(n)
        x.withUnsafeMutableBufferPointer { xBuf in
            denom.withUnsafeMutableBufferPointer { dBuf in
                guard let xp = xBuf.baseAddress, let dp = dBuf.baseAddress else { return }
                vDSP_vneg(xp, 1, dp, 1, nLen)
                vvexpf(dp, dp, &n32)
                vDSP_vsadd(dp, 1, &one, dp, 1, nLen)
                // vDSP_vdiv computes C[i] = B[i] / A[i] (divisor FIRST!)
                vDSP_vdiv(dp, 1, xp, 1, xp, 1, nLen)
            }
        }
    }

    /// Interleaved partial RoPE (`rotaryDim = 32` of `headDim = 40`):
    /// pairs `(2k, 2k+1)` rotated by `(cos, sin)`, remaining dims `32..<40` unchanged.
    public static func applyInterleavedRoPE(
        _ vec: inout [Float],
        offset: Int,
        rotaryPairs: Int,
        cosRow: [Float],
        sinRow: [Float]
    ) {
        vec.withUnsafeMutableBufferPointer { vBuf in
            cosRow.withUnsafeBufferPointer { cBuf in
                sinRow.withUnsafeBufferPointer { sBuf in
                    guard let vp = vBuf.baseAddress?.advanced(by: offset),
                          let cp = cBuf.baseAddress,
                          let sp = sBuf.baseAddress else { return }
                    for k in 0..<rotaryPairs {
                        let i0 = 2 * k
                        let i1 = i0 + 1
                        let x0 = vp[i0]
                        let x1 = vp[i1]
                        let c = cp[k]
                        let s = sp[k]
                        vp[i0] = x0 * c - x1 * s
                        vp[i1] = x1 * c + x0 * s
                    }
                }
            }
        }
    }

    /// BLAS accelerated linear projection `Y = X @ W^T (+ bias)` where `X` is `[rows, inDim]` and `W` is `[outDim, inDim]`.
    public static func linear(
        _ x: [Float],
        rows: Int,
        inDim: Int,
        weight: [Float],
        outDim: Int,
        bias: [Float]? = nil
    ) -> [Float] {
        guard rows > 0, inDim > 0, outDim > 0 else { return [] }
        var out = [Float](repeating: 0, count: rows * outDim)
        x.withUnsafeBufferPointer { xBuf in
            weight.withUnsafeBufferPointer { wBuf in
                out.withUnsafeMutableBufferPointer { oBuf in
                    guard let xPtr = xBuf.baseAddress,
                          let wPtr = wBuf.baseAddress,
                          let oPtr = oBuf.baseAddress else { return }
                    if rows == 1 {
                        cblas_sgemv(
                            CblasRowMajor,
                            CblasNoTrans,
                            Int32(outDim),
                            Int32(inDim),
                            1.0,
                            wPtr,
                            Int32(inDim),
                            xPtr,
                            1,
                            0.0,
                            oPtr,
                            1
                        )
                    } else {
                        cblas_sgemm(
                            CblasRowMajor,
                            CblasNoTrans,
                            CblasTrans,
                            Int32(rows),
                            Int32(outDim),
                            Int32(inDim),
                            1.0,
                            xPtr,
                            Int32(inDim),
                            wPtr,
                            Int32(inDim),
                            0.0,
                            oPtr,
                            Int32(outDim)
                        )
                    }
                }
            }
        }
        if let bias {
            addBiasInPlace(&out, rows: rows, outDim: outDim, bias: bias)
        }
        return out
    }

    @inline(__always)
    private static func addBiasInPlace(_ out: inout [Float], rows: Int, outDim: Int, bias: [Float]) {
        let len = vDSP_Length(outDim)
        bias.withUnsafeBufferPointer { bBuf in
            out.withUnsafeMutableBufferPointer { oBuf in
                guard let bPtr = bBuf.baseAddress, let oPtr = oBuf.baseAddress else { return }
                for r in 0..<rows {
                    let rowPtr = oPtr.advanced(by: r * outDim)
                    vDSP_vadd(rowPtr, 1, bPtr, 1, rowPtr, 1, len)
                }
            }
        }
    }

    /// Packed-weight linear projection `Y = X @ W^T (+ bias)`:
    /// - `rows <= 4`: Fused ARM64 NEON SIMD8 group-128 dequant-GEMV (0 FP32 weight unpack, 8× lower bandwidth!)
    /// - `rows > 4`: Reusable L2-tiled dequant buffer (64 rows/tile) feeding `cblas_sgemm`!
    public static func linearPacked(
        _ x: [Float],
        rows: Int,
        inDim: Int,
        weight: EarlybirdPackedMatrix,
        bias: [Float]? = nil,
        workspace: EarlybirdWorkspace? = nil
    ) -> [Float] {
        let outDim = weight.rows
        guard rows > 0, inDim > 0, outDim > 0 else { return [] }

        switch weight.storage {
        case .fp32(let w):
            return linear(x, rows: rows, inDim: inDim, weight: w, outDim: outDim, bias: bias)

        case .q4(let qBytes, let scales, let zeros, let qRows, let qN, let numGroups, let groupSize, let totalCodes):
            let canFusedNEON = (rows <= 4)
                && qRows == outDim
                && qN == inDim
                && totalCodes >= outDim * inDim
                && (inDim & 1) == 0
                && (groupSize & 1) == 0
            if canFusedNEON {
                return fusedQ4GEMV(
                    x: x,
                    rows: rows,
                    inDim: inDim,
                    outDim: outDim,
                    qBytes: qBytes,
                    scales: scales,
                    zeros: zeros,
                    numGroups: numGroups,
                    groupSize: groupSize,
                    bias: bias,
                    workspace: workspace
                )
            }
            return tiledPackedGEMM(x: x, rows: rows, inDim: inDim, weight: weight, bias: bias, workspace: workspace)

        case .q8(let qBytes, let scales, let zeros, let qRows, let qN, let numGroups, let groupSize, let totalCodes):
            let canFusedNEON = (rows <= 4)
                && qRows == outDim
                && qN == inDim
                && totalCodes >= outDim * inDim
            if canFusedNEON {
                return fusedQ8GEMV(
                    x: x,
                    rows: rows,
                    inDim: inDim,
                    outDim: outDim,
                    qBytes: qBytes,
                    scales: scales,
                    zeros: zeros,
                    numGroups: numGroups,
                    groupSize: groupSize,
                    bias: bias,
                    workspace: workspace
                )
            }
            return tiledPackedGEMM(x: x, rows: rows, inDim: inDim, weight: weight, bias: bias, workspace: workspace)
        }
    }

    /// Fused Q4 group-128 NEON SIMD8 GEMV (`rows <= 4`):
    /// Exploits `sum_c x[c] * (code * s + z) = s * sum_c(x[c] * code) + z * sum_c(x[c])`
    /// with pre-split even/odd input vectors so 8 packed bytes (16 weights) execute in 2 NEON `SIMD8<Float>` FMAs!
    private static func fusedQ4GEMV(
        x: [Float],
        rows: Int,
        inDim: Int,
        outDim: Int,
        qBytes: [UInt8],
        scales: [Float],
        zeros: [Float],
        numGroups: Int,
        groupSize: Int,
        bias: [Float]?,
        workspace: EarlybirdWorkspace?
    ) -> [Float] {
        let halfIn = inDim >> 1
        let ws = workspace ?? EarlybirdWorkspace()
        ws.ensureGEMVScratch(rows: rows, halfIn: halfIn, numGroups: numGroups)

        // Pre-split X into even/odd columns and precompute per-group input sums ONCE for all outDim rows
        x.withUnsafeBufferPointer { xBuf in
            ws.xEven.withUnsafeMutableBufferPointer { xeBuf in
                ws.xOdd.withUnsafeMutableBufferPointer { xoBuf in
                    ws.xGroupSum.withUnsafeMutableBufferPointer { xgBuf in
                        guard let xPtr = xBuf.baseAddress,
                              let xePtr = xeBuf.baseAddress,
                              let xoPtr = xoBuf.baseAddress,
                              let xgPtr = xgBuf.baseAddress else { return }
                        for m in 0..<rows {
                            let xRow = xPtr.advanced(by: m * inDim)
                            let xeRow = xePtr.advanced(by: m * halfIn)
                            let xoRow = xoPtr.advanced(by: m * halfIn)
                            for k in 0..<halfIn {
                                xeRow[k] = xRow[k << 1]
                                xoRow[k] = xRow[(k << 1) + 1]
                            }
                            let xgRow = xgPtr.advanced(by: m * numGroups)
                            for g in 0..<numGroups {
                                let cStart = g * groupSize
                                let cEnd = min(inDim, cStart + groupSize)
                                let gLen = cEnd - cStart
                                if gLen > 0 {
                                    var s: Float = 0
                                    vDSP_sve(xRow.advanced(by: cStart), 1, &s, vDSP_Length(gLen))
                                    xgRow[g] = s
                                } else {
                                    xgRow[g] = 0
                                }
                            }
                        }
                    }
                }
            }
        }

        var out = [Float](repeating: 0, count: rows * outDim)
        let rowByteStride = halfIn

        qBytes.withUnsafeBufferPointer { qBuf in
            scales.withUnsafeBufferPointer { sBuf in
                zeros.withUnsafeBufferPointer { zBuf in
                    ws.xEven.withUnsafeBufferPointer { xeBuf in
                        ws.xOdd.withUnsafeBufferPointer { xoBuf in
                            ws.xGroupSum.withUnsafeBufferPointer { xgBuf in
                                out.withUnsafeMutableBufferPointer { oBuf in
                                    guard let qPtr = qBuf.baseAddress,
                                          let sPtr = sBuf.baseAddress,
                                          let zPtr = zBuf.baseAddress,
                                          let xePtr = xeBuf.baseAddress,
                                          let xoPtr = xoBuf.baseAddress,
                                          let xgPtr = xgBuf.baseAddress,
                                          let oPtr = oBuf.baseAddress else { return }

                                    if rows == 1 {
                                        for r in 0..<outDim {
                                            let byteBase = r * rowByteStride
                                            let sRowBase = r * numGroups
                                            var total: Float = 0
                                            for g in 0..<numGroups {
                                                let cStart = g * groupSize
                                                let cEnd = min(inDim, cStart + groupSize)
                                                let bStart = cStart >> 1
                                                let bEnd = cEnd >> 1
                                                var b = bStart
                                                var accEven = SIMD8<Float>.zero
                                                var accOdd = SIMD8<Float>.zero
                                                while b + 8 <= bEnd {
                                                    let qOff = byteBase + b
                                                    let b0 = qPtr[qOff];     let b1 = qPtr[qOff + 1]
                                                    let b2 = qPtr[qOff + 2]; let b3 = qPtr[qOff + 3]
                                                    let b4 = qPtr[qOff + 4]; let b5 = qPtr[qOff + 5]
                                                    let b6 = qPtr[qOff + 6]; let b7 = qPtr[qOff + 7]
                                                    let lo = SIMD8<Float>(
                                                        Float(b0 & 0x0F), Float(b1 & 0x0F), Float(b2 & 0x0F), Float(b3 & 0x0F),
                                                        Float(b4 & 0x0F), Float(b5 & 0x0F), Float(b6 & 0x0F), Float(b7 & 0x0F)
                                                    )
                                                    let hi = SIMD8<Float>(
                                                        Float(b0 >> 4), Float(b1 >> 4), Float(b2 >> 4), Float(b3 >> 4),
                                                        Float(b4 >> 4), Float(b5 >> 4), Float(b6 >> 4), Float(b7 >> 4)
                                                    )
                                                    let xe = SIMD8<Float>(
                                                        xePtr[b], xePtr[b + 1], xePtr[b + 2], xePtr[b + 3],
                                                        xePtr[b + 4], xePtr[b + 5], xePtr[b + 6], xePtr[b + 7]
                                                    )
                                                    let xo = SIMD8<Float>(
                                                        xoPtr[b], xoPtr[b + 1], xoPtr[b + 2], xoPtr[b + 3],
                                                        xoPtr[b + 4], xoPtr[b + 5], xoPtr[b + 6], xoPtr[b + 7]
                                                    )
                                                    accEven.addProduct(lo, xe)
                                                    accOdd.addProduct(hi, xo)
                                                    b += 8
                                                }
                                                var groupDot = (accEven + accOdd).sum()
                                                while b < bEnd {
                                                    let byte = qPtr[byteBase + b]
                                                    groupDot += Float(byte & 0x0F) * xePtr[b] + Float(byte >> 4) * xoPtr[b]
                                                    b += 1
                                                }
                                                total += groupDot * sPtr[sRowBase + g] + zPtr[sRowBase + g] * xgPtr[g]
                                            }
                                            oPtr[r] = total
                                        }
                                    } else {
                                        // Share weight nibble unpacking across M in 2...4 input rows!
                                        for r in 0..<outDim {
                                            let byteBase = r * rowByteStride
                                            let sRowBase = r * numGroups
                                            var totals = SIMD4<Float>.zero
                                            for g in 0..<numGroups {
                                                let cStart = g * groupSize
                                                let cEnd = min(inDim, cStart + groupSize)
                                                let bStart = cStart >> 1
                                                let bEnd = cEnd >> 1
                                                let sc = sPtr[sRowBase + g]
                                                let zr = zPtr[sRowBase + g]
                                                var m0e = SIMD8<Float>.zero; var m0o = SIMD8<Float>.zero
                                                var m1e = SIMD8<Float>.zero; var m1o = SIMD8<Float>.zero
                                                var m2e = SIMD8<Float>.zero; var m2o = SIMD8<Float>.zero
                                                var m3e = SIMD8<Float>.zero; var m3o = SIMD8<Float>.zero
                                                var b = bStart
                                                while b + 8 <= bEnd {
                                                    let qOff = byteBase + b
                                                    let b0 = qPtr[qOff];     let b1 = qPtr[qOff + 1]
                                                    let b2 = qPtr[qOff + 2]; let b3 = qPtr[qOff + 3]
                                                    let b4 = qPtr[qOff + 4]; let b5 = qPtr[qOff + 5]
                                                    let b6 = qPtr[qOff + 6]; let b7 = qPtr[qOff + 7]
                                                    let lo = SIMD8<Float>(
                                                        Float(b0 & 0x0F), Float(b1 & 0x0F), Float(b2 & 0x0F), Float(b3 & 0x0F),
                                                        Float(b4 & 0x0F), Float(b5 & 0x0F), Float(b6 & 0x0F), Float(b7 & 0x0F)
                                                    )
                                                    let hi = SIMD8<Float>(
                                                        Float(b0 >> 4), Float(b1 >> 4), Float(b2 >> 4), Float(b3 >> 4),
                                                        Float(b4 >> 4), Float(b5 >> 4), Float(b6 >> 4), Float(b7 >> 4)
                                                    )
                                                    m0e.addProduct(lo, SIMD8<Float>(xePtr[b], xePtr[b+1], xePtr[b+2], xePtr[b+3], xePtr[b+4], xePtr[b+5], xePtr[b+6], xePtr[b+7]))
                                                    m0o.addProduct(hi, SIMD8<Float>(xoPtr[b], xoPtr[b+1], xoPtr[b+2], xoPtr[b+3], xoPtr[b+4], xoPtr[b+5], xoPtr[b+6], xoPtr[b+7]))
                                                    let off1 = halfIn + b
                                                    m1e.addProduct(lo, SIMD8<Float>(xePtr[off1], xePtr[off1+1], xePtr[off1+2], xePtr[off1+3], xePtr[off1+4], xePtr[off1+5], xePtr[off1+6], xePtr[off1+7]))
                                                    m1o.addProduct(hi, SIMD8<Float>(xoPtr[off1], xoPtr[off1+1], xoPtr[off1+2], xoPtr[off1+3], xoPtr[off1+4], xoPtr[off1+5], xoPtr[off1+6], xoPtr[off1+7]))
                                                    if rows >= 3 {
                                                        let off2 = 2 * halfIn + b
                                                        m2e.addProduct(lo, SIMD8<Float>(xePtr[off2], xePtr[off2+1], xePtr[off2+2], xePtr[off2+3], xePtr[off2+4], xePtr[off2+5], xePtr[off2+6], xePtr[off2+7]))
                                                        m2o.addProduct(hi, SIMD8<Float>(xoPtr[off2], xoPtr[off2+1], xoPtr[off2+2], xoPtr[off2+3], xoPtr[off2+4], xoPtr[off2+5], xoPtr[off2+6], xoPtr[off2+7]))
                                                    }
                                                    if rows == 4 {
                                                        let off3 = 3 * halfIn + b
                                                        m3e.addProduct(lo, SIMD8<Float>(xePtr[off3], xePtr[off3+1], xePtr[off3+2], xePtr[off3+3], xePtr[off3+4], xePtr[off3+5], xePtr[off3+6], xePtr[off3+7]))
                                                        m3o.addProduct(hi, SIMD8<Float>(xoPtr[off3], xoPtr[off3+1], xoPtr[off3+2], xoPtr[off3+3], xoPtr[off3+4], xoPtr[off3+5], xoPtr[off3+6], xoPtr[off3+7]))
                                                    }
                                                    b += 8
                                                }
                                                var d0 = (m0e + m0o).sum()
                                                var d1 = (m1e + m1o).sum()
                                                var d2 = rows >= 3 ? (m2e + m2o).sum() : 0
                                                var d3 = rows == 4 ? (m3e + m3o).sum() : 0
                                                while b < bEnd {
                                                    let byte = qPtr[byteBase + b]
                                                    let l = Float(byte & 0x0F)
                                                    let h = Float(byte >> 4)
                                                    d0 += l * xePtr[b] + h * xoPtr[b]
                                                    d1 += l * xePtr[halfIn + b] + h * xoPtr[halfIn + b]
                                                    if rows >= 3 { d2 += l * xePtr[2 * halfIn + b] + h * xoPtr[2 * halfIn + b] }
                                                    if rows == 4 { d3 += l * xePtr[3 * halfIn + b] + h * xoPtr[3 * halfIn + b] }
                                                    b += 1
                                                }
                                                totals[0] += d0 * sc + zr * xgPtr[g]
                                                totals[1] += d1 * sc + zr * xgPtr[numGroups + g]
                                                if rows >= 3 { totals[2] += d2 * sc + zr * xgPtr[2 * numGroups + g] }
                                                if rows == 4 { totals[3] += d3 * sc + zr * xgPtr[3 * numGroups + g] }
                                            }
                                            oPtr[r] = totals[0]
                                            oPtr[outDim + r] = totals[1]
                                            if rows >= 3 { oPtr[2 * outDim + r] = totals[2] }
                                            if rows == 4 { oPtr[3 * outDim + r] = totals[3] }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        if let bias {
            addBiasInPlace(&out, rows: rows, outDim: outDim, bias: bias)
        }
        return out
    }

    /// Fused Q8 group-128 NEON SIMD8 GEMV (`rows <= 4`).
    private static func fusedQ8GEMV(
        x: [Float],
        rows: Int,
        inDim: Int,
        outDim: Int,
        qBytes: [UInt8],
        scales: [Float],
        zeros: [Float],
        numGroups: Int,
        groupSize: Int,
        bias: [Float]?,
        workspace: EarlybirdWorkspace?
    ) -> [Float] {
        let ws = workspace ?? EarlybirdWorkspace()
        ws.ensureGEMVScratch(rows: rows, halfIn: 0, numGroups: numGroups)

        x.withUnsafeBufferPointer { xBuf in
            ws.xGroupSum.withUnsafeMutableBufferPointer { xgBuf in
                guard let xPtr = xBuf.baseAddress, let xgPtr = xgBuf.baseAddress else { return }
                for m in 0..<rows {
                    let xRow = xPtr.advanced(by: m * inDim)
                    let xgRow = xgPtr.advanced(by: m * numGroups)
                    for g in 0..<numGroups {
                        let cStart = g * groupSize
                        let cEnd = min(inDim, cStart + groupSize)
                        let gLen = cEnd - cStart
                        if gLen > 0 {
                            var s: Float = 0
                            vDSP_sve(xRow.advanced(by: cStart), 1, &s, vDSP_Length(gLen))
                            xgRow[g] = s
                        } else {
                            xgRow[g] = 0
                        }
                    }
                }
            }
        }

        var out = [Float](repeating: 0, count: rows * outDim)
        x.withUnsafeBufferPointer { xBuf in
            qBytes.withUnsafeBufferPointer { qBuf in
                scales.withUnsafeBufferPointer { sBuf in
                    zeros.withUnsafeBufferPointer { zBuf in
                        ws.xGroupSum.withUnsafeBufferPointer { xgBuf in
                            out.withUnsafeMutableBufferPointer { oBuf in
                                guard let xPtr = xBuf.baseAddress,
                                      let qPtr = qBuf.baseAddress,
                                      let sPtr = sBuf.baseAddress,
                                      let zPtr = zBuf.baseAddress,
                                      let xgPtr = xgBuf.baseAddress,
                                      let oPtr = oBuf.baseAddress else { return }
                                for r in 0..<outDim {
                                    let rowBase = r * inDim
                                    let sRowBase = r * numGroups
                                    for m in 0..<rows {
                                        let xRow = xPtr.advanced(by: m * inDim)
                                        let xgRow = xgPtr.advanced(by: m * numGroups)
                                        var total: Float = 0
                                        for g in 0..<numGroups {
                                            let cStart = g * groupSize
                                            let cEnd = min(inDim, cStart + groupSize)
                                            var c = cStart
                                            var acc = SIMD8<Float>.zero
                                            while c + 8 <= cEnd {
                                                let qOff = rowBase + c
                                                let wVec = SIMD8<Float>(
                                                    Float(qPtr[qOff]), Float(qPtr[qOff+1]), Float(qPtr[qOff+2]), Float(qPtr[qOff+3]),
                                                    Float(qPtr[qOff+4]), Float(qPtr[qOff+5]), Float(qPtr[qOff+6]), Float(qPtr[qOff+7])
                                                )
                                                let xVec = SIMD8<Float>(
                                                    xRow[c], xRow[c+1], xRow[c+2], xRow[c+3],
                                                    xRow[c+4], xRow[c+5], xRow[c+6], xRow[c+7]
                                                )
                                                acc.addProduct(wVec, xVec)
                                                c += 8
                                            }
                                            var groupDot = acc.sum()
                                            while c < cEnd {
                                                groupDot += Float(qPtr[rowBase + c]) * xRow[c]
                                                c += 1
                                            }
                                            total += groupDot * sPtr[sRowBase + g] + zPtr[sRowBase + g] * xgRow[g]
                                        }
                                        oPtr[m * outDim + r] = total
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        if let bias {
            addBiasInPlace(&out, rows: rows, outDim: outDim, bias: bias)
        }
        return out
    }

    /// Reusable L2-tiled dequant buffer (64 rows/tile) feeding `cblas_sgemm` for larger batches (`rows > 4`).
    private static func tiledPackedGEMM(
        x: [Float],
        rows: Int,
        inDim: Int,
        weight: EarlybirdPackedMatrix,
        bias: [Float]?,
        workspace: EarlybirdWorkspace?
    ) -> [Float] {
        let outDim = weight.rows
        let tileRows = min(64, outDim)
        let ws = workspace ?? EarlybirdWorkspace()
        ws.ensureTileCapacity(tileRows * inDim)

        var out = [Float](repeating: 0, count: rows * outDim)
        x.withUnsafeBufferPointer { xBuf in
            ws.tileBuf.withUnsafeMutableBufferPointer { tBuf in
                out.withUnsafeMutableBufferPointer { oBuf in
                    guard let xPtr = xBuf.baseAddress,
                          let tPtr = tBuf.baseAddress,
                          let oPtr = oBuf.baseAddress else { return }
                    var r0 = 0
                    while r0 < outDim {
                        let rEnd = min(outDim, r0 + tileRows)
                        let chunkR = rEnd - r0
                        weight.dequantizeRows(r0..<rEnd, into: tPtr)
                        if rows == 1 {
                            cblas_sgemv(
                                CblasRowMajor,
                                CblasNoTrans,
                                Int32(chunkR),
                                Int32(inDim),
                                1.0,
                                tPtr,
                                Int32(inDim),
                                xPtr,
                                1,
                                0.0,
                                oPtr.advanced(by: r0),
                                1
                            )
                        } else {
                            cblas_sgemm(
                                CblasRowMajor,
                                CblasNoTrans,
                                CblasTrans,
                                Int32(rows),
                                Int32(chunkR),
                                Int32(inDim),
                                1.0,
                                xPtr,
                                Int32(inDim),
                                tPtr,
                                Int32(inDim),
                                0.0,
                                oPtr.advanced(by: r0),
                                Int32(outDim)
                            )
                        }
                        r0 = rEnd
                    }
                }
            }
        }

        if let bias {
            addBiasInPlace(&out, rows: rows, outDim: outDim, bias: bias)
        }
        return out
    }

    /// Vectorized Accelerate argmax + exact softmax probability of the winning token (`vDSP_maxvi` + `vvexpf` + `vDSP_sve`).
    public static func argmaxAndProb(
        _ logits: [Float],
        rowOffset: Int,
        vocabSize: Int,
        workspace: EarlybirdWorkspace? = nil
    ) -> (token: Int, prob: Float) {
        guard vocabSize > 0 else { return (0, 1.0) }
        let ws = workspace ?? EarlybirdWorkspace()
        ws.ensureExpCapacity(vocabSize)

        var bestIdx: vDSP_Length = 0
        var maxVal: Float = 0
        var sumExp: Float = 0
        var vCount32 = Int32(vocabSize)
        let vLen = vDSP_Length(vocabSize)

        logits.withUnsafeBufferPointer { lBuf in
            ws.expBuf.withUnsafeMutableBufferPointer { eBuf in
                guard let lPtr = lBuf.baseAddress?.advanced(by: rowOffset),
                      let ePtr = eBuf.baseAddress else { return }
                vDSP_maxvi(lPtr, 1, &maxVal, &bestIdx, vLen)
                var negMax = -maxVal
                vDSP_vsadd(lPtr, 1, &negMax, ePtr, 1, vLen)
                vvexpf(ePtr, ePtr, &vCount32)
                vDSP_sve(ePtr, 1, &sumExp, vLen)
            }
        }

        let prob = 1.0 / max(sumExp, 1e-12)
        return (Int(bestIdx), min(1.0, max(0.0, prob)))
    }
}

// MARK: - Incremental Streaming Decoder (Exact Port of `earlybird.py:Stream`)

/// Incremental streaming Earlybird-29M session:
/// - Caches causal conv buffers, finalized sliding-window encoder layers & K/V projections, and zero-CoW cross-KV across 80 ms steps.
/// - Checks prior hypothesis in one parallel BLAS pass, resumes greedy decode at the first changed token, and optionally guesses next words.
public final class EarlybirdStream {
    struct HeadKV {
        var k: [[Float]] // [8][cap * 40]
        var v: [[Float]] // [8][cap * 40]
        var len: Int

        static func empty(numHeads: Int) -> HeadKV {
            HeadKV(
                k: Array(repeating: [], count: numHeads),
                v: Array(repeating: [], count: numHeads),
                len: 0
            )
        }

        @inline(__always)
        mutating func reset(maxRetainedElementsPerHead: Int? = nil) {
            len = 0
            if let maxElems = maxRetainedElementsPerHead {
                for h in 0..<k.count {
                    if k[h].capacity > maxElems {
                        k[h].removeAll(keepingCapacity: false)
                    }
                    if v[h].capacity > maxElems {
                        v[h].removeAll(keepingCapacity: false)
                    }
                }
            }
        }

        @inline(__always)
        mutating func trim(to newLen: Int) {
            if newLen < len {
                len = newLen
            }
        }

        mutating func ensureCapacity(frames targetFrames: Int, headDim: Int) {
            let needed = targetFrames * headDim
            guard needed > 0 else { return }
            for h in 0..<k.count {
                if k[h].count < needed {
                    let nextCap = max(needed, max(64 * headDim, k[h].count * 2))
                    var nk = [Float](repeating: 0, count: nextCap)
                    var nv = [Float](repeating: 0, count: nextCap)
                    let used = len * headDim
                    if used > 0 {
                        nk.withUnsafeMutableBufferPointer { dst in
                            k[h].withUnsafeBufferPointer { src in
                                if let d = dst.baseAddress, let s = src.baseAddress {
                                    memcpy(d, s, used * MemoryLayout<Float>.size)
                                }
                            }
                        }
                        nv.withUnsafeMutableBufferPointer { dst in
                            v[h].withUnsafeBufferPointer { src in
                                if let d = dst.baseAddress, let s = src.baseAddress {
                                    memcpy(d, s, used * MemoryLayout<Float>.size)
                                }
                            }
                        }
                    }
                    k[h] = nk
                    v[h] = nv
                }
            }
        }

        mutating func appendFlatProjected(
            kFlat: [Float],
            vFlat: [Float],
            frames N: Int,
            numHeads: Int,
            headDim: Int
        ) {
            guard N > 0 else { return }
            let d = numHeads * headDim
            let startFrame = len
            ensureCapacity(frames: startFrame + N, headDim: headDim)
            let bytesPerHeadRow = headDim * MemoryLayout<Float>.size

            kFlat.withUnsafeBufferPointer { kfBuf in
                vFlat.withUnsafeBufferPointer { vfBuf in
                    guard let kfPtr = kfBuf.baseAddress, let vfPtr = vfBuf.baseAddress else { return }
                    for h in 0..<numHeads {
                        let hColOff = h * headDim
                        k[h].withUnsafeMutableBufferPointer { khBuf in
                            v[h].withUnsafeMutableBufferPointer { vhBuf in
                                guard let khPtr = khBuf.baseAddress, let vhPtr = vhBuf.baseAddress else { return }
                                for t in 0..<N {
                                    let srcOff = t * d + hColOff
                                    let dstOff = (startFrame + t) * headDim
                                    memcpy(khPtr.advanced(by: dstOff), kfPtr.advanced(by: srcOff), bytesPerHeadRow)
                                    memcpy(vhPtr.advanced(by: dstOff), vfPtr.advanced(by: srcOff), bytesPerHeadRow)
                                }
                            }
                        }
                    }
                }
            }
            len = startFrame + N
        }
    }

    public static let dormantWakeLogitBias: Float = 1.65

    private let model: EarlybirdModel
    private let nGuess: Int
    private let tokPerSecond: Double
    private let minSeconds: Double
    private let workspace = EarlybirdWorkspace()
    private var dormantWakeTokenIDs: [Int] = []
    private var dormantWakeBiasEnabled: Bool = true

    // Cached RoPE tables (grown lazily if sequence exceeds initial capacity)
    private var ropeCos: [[Float]] = []
    private var ropeSin: [[Float]] = []

    // Streaming audio & incremental model state
    private var nSamples: Int = 0
    private var buf: [Float] = []           // audio short of a whole 80 ms (1280-sample) step
    private var rem: [Float] = []           // audio short of a whole 5 ms (80-sample) frame
    private var c0: [Float] = []            // time-major [T, 320]
    private var c0Len: Int = 0
    private var c0Seen: Int = 0
    private var c1: [Float] = []            // time-major [T, 640]
    private var c1Len: Int = 0
    private var c1Seen: Int = 0
    private var fin: [[Float]] = []         // 7 buffers, each time-major [T, 320]
    private var finLen: [Int] = []
    private var encFinK: [[Float]] = []     // 6 layers, cached K projections for finalized fin[l] frames
    private var encFinV: [[Float]] = []     // 6 layers, cached V projections for finalized fin[l] frames
    private var encFinKVLen: [Int] = []
    private var cross: [HeadKV] = []        // 6 decoder layers (reused zero-CoW across steps)
    private var decCache: [HeadKV] = []     // 6 decoder layers (reused across steps)
    private var hyp: [Int] = []
    private var probs: [Float] = []
    private var guessToks: [Int] = []
    private var guessProbs: [Float] = []

    public init(model: EarlybirdModel, guessWords: Int = 2, tokPerSecond: Double = 6.5, minSeconds: Double = 0.24) {
        self.model = model
        self.nGuess = guessWords
        self.tokPerSecond = tokPerSecond
        self.minSeconds = minSeconds
        self.fin = Array(repeating: [], count: 7)
        self.finLen = Array(repeating: 0, count: 7)
        self.encFinK = Array(repeating: [], count: 6)
        self.encFinV = Array(repeating: [], count: 6)
        self.encFinKVLen = Array(repeating: 0, count: 6)
        self.cross = (0..<6).map { _ in HeadKV.empty(numHeads: EarlybirdModel.numHeads) }
        self.decCache = (0..<6).map { _ in HeadKV.empty(numHeads: EarlybirdModel.numHeads) }
        ensureRoPE(upTo: 256)
        reset()
    }

    public var durationSeconds: Double {
        Double(nSamples) / Double(EarlybirdModel.sampleRate)
    }

    /// Configures lightweight dormant-only logit bias (`+1.25`) for the given wake phrase (`nil` disables).
    public func setDormantWakeBias(phrase: String?) {
        guard let phrase, !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            dormantWakeTokenIDs = []
            return
        }
        setDormantWakeBias(tokenIDs: model.tokenizer.wakeBiasTokenIDs(for: phrase))
    }

    public func setDormantWakeBias(tokenIDs: [Int]) {
        let vocab = model.vocabSize
        dormantWakeTokenIDs = tokenIDs.filter { $0 > 2 && $0 < vocab }
    }

    func setDormantWakeBiasEnabled(_ enabled: Bool) {
        dormantWakeBiasEnabled = enabled
    }

    @inline(__always)
    private func applyDormantWakeBias(to logits: inout [Float], rowOffset: Int) {
        guard dormantWakeBiasEnabled && !dormantWakeTokenIDs.isEmpty else { return }
        let bias = Self.dormantWakeLogitBias
        let vocab = model.vocabSize
        for id in dormantWakeTokenIDs where id < vocab {
            logits[rowOffset + id] += bias
        }
    }

    /// Retain up to ~5 s (256 frames at 20 ms/frame) of warm capacity between utterances;
    /// release larger spikes (e.g. 20 s room speech) back to the OS on `reset()`.
    static let maxRetainedFrames: Int = 256

    @inline(__always)
    static func clearBuffer(_ buffer: inout [Float], maxRetainedCapacity: Int) {
        buffer.removeAll(keepingCapacity: buffer.capacity <= maxRetainedCapacity)
    }

    public func reset() {
        let maxRetainedHidden = Self.maxRetainedFrames * EarlybirdModel.hiddenSize
        let maxRetainedHead = Self.maxRetainedFrames * EarlybirdModel.headDim
        nSamples = 0
        buf.removeAll(keepingCapacity: true)
        rem.removeAll(keepingCapacity: true)
        c0.removeAll(keepingCapacity: true)
        c0Len = 0
        c0Seen = 0
        c1.removeAll(keepingCapacity: true)
        c1Len = 0
        c1Seen = 0
        for i in 0..<7 {
            Self.clearBuffer(&fin[i], maxRetainedCapacity: maxRetainedHidden)
            finLen[i] = 0
        }
        for i in 0..<6 {
            Self.clearBuffer(&encFinK[i], maxRetainedCapacity: maxRetainedHidden)
            Self.clearBuffer(&encFinV[i], maxRetainedCapacity: maxRetainedHidden)
            encFinKVLen[i] = 0
            cross[i].reset(maxRetainedElementsPerHead: maxRetainedHead)
            decCache[i].reset(maxRetainedElementsPerHead: maxRetainedHead)
        }
        hyp.removeAll(keepingCapacity: true)
        probs.removeAll(keepingCapacity: true)
        guessToks.removeAll(keepingCapacity: true)
        guessProbs.removeAll(keepingCapacity: true)
    }

    /// Feed 16 kHz mono Float32 samples; emits one `EarlybirdUpdate` per completed 80 ms step.
    public func feed(_ audio: [Float], includeGuess: Bool = true) -> [EarlybirdUpdate] {
        guard !audio.isEmpty else { return [] }
        buf.append(contentsOf: audio)
        var updates: [EarlybirdUpdate] = []
        let step = EarlybirdModel.stepSamples
        var consumed = 0
        while buf.count - consumed >= step {
            let chunk = Array(buf[consumed..<(consumed + step)])
            consumed += step
            let isLastStep = (buf.count - consumed) < step
            stepRaw(chunk, includeGuess: includeGuess && isLastStep)
            updates.append(currentUpdate())
        }
        if consumed > 0 {
            buf.removeFirst(consumed)
        }
        return updates
    }

    /// Feed a multi-step onset pre-roll burst in ONE batched encode + SINGLE decode pass (eliminates N−1 redundant decodes!).
    public func feedBatch(_ audio: [Float], includeGuess: Bool = true) -> EarlybirdUpdate? {
        guard !audio.isEmpty else { return nil }
        buf.append(contentsOf: audio)
        let step = EarlybirdModel.stepSamples
        let fullSteps = buf.count / step
        guard fullSteps > 0 else { return nil }
        let consumed = fullSteps * step
        let batchChunk = Array(buf[0..<consumed])
        buf.removeFirst(consumed)
        stepRaw(batchChunk, includeGuess: includeGuess)
        return currentUpdate()
    }

    /// Decode any remaining samples (< 80 ms) and return the final `EarlybirdUpdate` (skips guess decoding).
    public func finish() -> EarlybirdUpdate {
        if !buf.isEmpty {
            let chunk = buf
            buf.removeAll(keepingCapacity: true)
            stepRaw(chunk, includeGuess: false)
        } else {
            guessToks.removeAll(keepingCapacity: true)
            guessProbs.removeAll(keepingCapacity: true)
        }
        return currentUpdate()
    }

    public func currentUpdate() -> EarlybirdUpdate {
        let roundedTime = (Double(nSamples) / Double(EarlybirdModel.sampleRate) * 1000.0).rounded() / 1000.0
        return EarlybirdUpdate(
            time: roundedTime,
            text: model.tokenizer.decode(hyp),
            words: buildWords(tokens: hyp, probs: probs),
            guess: buildWords(tokens: guessToks, probs: guessProbs)
        )
    }

    // MARK: - Core Step

    func stepRaw(_ chunk: [Float], includeGuess: Bool = true) {
        nSamples += chunk.count
        let (embedded, embLen) = embed(chunk)
        let (nFin, prov, provLen) = encode(newFrames: embedded, newLen: embLen)
        let finAllLen = finLen[6]
        if nFin > 0 {
            let startFrame = finAllLen - nFin
            let sliceStart = startFrame * EarlybirdModel.hiddenSize
            let sliceEnd = finAllLen * EarlybirdModel.hiddenSize
            let slice = Array(fin[6][sliceStart..<sliceEnd])
            appendCrossKVInPlace(x: slice, frames: nFin, startPos: startFrame)
        }

        let t = Double(nSamples) / Double(EarlybirdModel.sampleRate)
        if t < minSeconds || (finAllLen + provLen) == 0 {
            return
        }

        // Zero-CoW provisional cross-KV: append into reusable `cross` buffers, decode, and trim logical `len` back!
        let savedCrossLen = cross[0].len
        if provLen > 0 {
            appendCrossKVInPlace(x: prov, frames: provLen, startPos: finAllLen)
        }
        defer {
            if provLen > 0 {
                for i in 0..<6 {
                    cross[i].trim(to: savedCrossLen)
                }
            }
        }
        let maxNew = Int(t * tokPerSecond) + 4
        decode(maxNew: maxNew, includeGuess: includeGuess)
    }

    // MARK: - Words

    private func buildWords(tokens: [Int], probs: [Float]) -> [EarlybirdWord] {
        guard !tokens.isEmpty else { return [] }
        var out: [EarlybirdWord] = []
        var s = 0
        for i in 1...tokens.count {
            if i == tokens.count || model.tokenizer.isStart(tokens[i]) {
                let w = model.tokenizer.decode(Array(tokens[s..<i]))
                if !w.isEmpty {
                    var prod: Float = 1.0
                    for k in s..<i {
                        prod *= probs[k]
                    }
                    out.append(EarlybirdWord(text: w, confidence: prod))
                }
                s = i
            }
        }
        return out
    }

    // MARK: - Audio Frontend (CMVN -> asinh -> linear+SiLU -> causal conv1+SiLU -> causal conv2)

    private func runCausalConv1D(
        weight: EarlybirdPackedMatrix, // [outCh, inCh * k]
        bias: [Float],                 // [outCh]
        inCh: Int,
        outCh: Int,
        kernel: Int,
        stride: Int,
        buf: [Float],
        bufLen: Int,
        nSeen: Int,
        newData: [Float],
        newLen: Int
    ) -> (nextBuf: [Float], nextBufLen: Int, nextSeen: Int, out: [Float], outLen: Int) {
        let total = nSeen + newLen
        let xLen = bufLen + newLen
        var x = [Float]()
        x.reserveCapacity(xLen * inCh)
        x.append(contentsOf: buf)
        x.append(contentsOf: newData)

        let first = total - xLen
        let i0 = (nSeen + stride - 1) / stride
        let i1 = total > 0 ? ((total - 1) / stride + 1) : 0
        if i1 <= i0 {
            return (x, xLen, total, [], 0)
        }

        let outLen = i1 - i0
        let colWidth = inCh * kernel
        var im2col = [Float](repeating: 0, count: outLen * colWidth)

        // Build im2col matching PyTorch `weight` layout `[outCh, inCh, kernel]`
        x.withUnsafeBufferPointer { xBuf in
            im2col.withUnsafeMutableBufferPointer { imBuf in
                guard let xPtr = xBuf.baseAddress, let imPtr = imBuf.baseAddress else { return }
                for m in 0..<outLen {
                    let outGlobal = i0 + m
                    let baseGlobal = stride * outGlobal - (kernel - 1)
                    let rowDst = m * colWidth
                    for tap in 0..<kernel {
                        let gIdx = baseGlobal + tap
                        if gIdx >= first && gIdx < total {
                            let xRow = (gIdx - first) * inCh
                            for ic in 0..<inCh {
                                imPtr[rowDst + ic * kernel + tap] = xPtr[xRow + ic]
                            }
                        }
                    }
                }
            }
        }

        let y = EarlybirdMath.linearPacked(
            im2col,
            rows: outLen,
            inDim: colWidth,
            weight: weight,
            bias: bias,
            workspace: workspace
        )

        let keepGlobal = stride * i1 - (kernel - 1)
        let keepRel = max(0, keepGlobal - first)
        let nextLen = max(0, xLen - keepRel)
        let nextBuf = nextLen > 0 ? Array(x[(keepRel * inCh)...]) : []
        return (nextBuf, nextLen, total, y, outLen)
    }

    private func embed(_ chunk: [Float]) -> (frames: [Float], count: Int) {
        let frameLen = EarlybirdModel.frameLen
        let d = EarlybirdModel.hiddenSize

        var x = rem
        x.append(contentsOf: chunk)
        let n = x.count / frameLen
        if n == 0 {
            rem = x
            return ([], 0)
        }
        rem = Array(x[(n * frameLen)...])

        // Vectorized per-frame CMVN + asinh(k * x)
        var feats = [Float](repeating: 0, count: n * frameLen)
        let k = model.compK
        let fLen = vDSP_Length(frameLen)
        let invF = 1.0 / Float(frameLen)
        x.withUnsafeBufferPointer { xBuf in
            feats.withUnsafeMutableBufferPointer { fBuf in
                guard let xBase = xBuf.baseAddress, let fBase = fBuf.baseAddress else { return }
                for fIdx in 0..<n {
                    let base = fIdx * frameLen
                    let xRow = xBase.advanced(by: base)
                    let fRow = fBase.advanced(by: base)
                    var mean: Float = 0
                    vDSP_meanv(xRow, 1, &mean, fLen)
                    var negMean = -mean
                    vDSP_vsadd(xRow, 1, &negMean, fRow, 1, fLen)
                    var sqSum: Float = 0
                    vDSP_svesq(fRow, 1, &sqSum, fLen)
                    var scale = k / sqrtf(sqSum * invF + 1e-6)
                    vDSP_vsmul(fRow, 1, &scale, fRow, 1, fLen)
                    for j in 0..<frameLen {
                        fRow[j] = asinhf(fRow[j])
                    }
                }
            }
        }

        // Linear [n, 80] -> [n, 320] + SiLU
        var h = EarlybirdMath.linearPacked(feats, rows: n, inDim: frameLen, weight: model.embedLinear, workspace: workspace)
        EarlybirdMath.siluInPlace(&h)

        // Causal conv1 (320 -> 640, k=5, s=2) + SiLU
        let r1 = runCausalConv1D(
            weight: model.conv1Weight,
            bias: model.conv1Bias,
            inCh: d,
            outCh: 2 * d,
            kernel: 5,
            stride: 2,
            buf: c0,
            bufLen: c0Len,
            nSeen: c0Seen,
            newData: h,
            newLen: n
        )
        c0 = r1.nextBuf
        c0Len = r1.nextBufLen
        c0Seen = r1.nextSeen
        if r1.outLen == 0 {
            return ([], 0)
        }

        var y = r1.out
        EarlybirdMath.siluInPlace(&y)

        // Causal conv2 (640 -> 320, k=5, s=2)
        let r2 = runCausalConv1D(
            weight: model.conv2Weight,
            bias: model.conv2Bias,
            inCh: 2 * d,
            outCh: d,
            kernel: 5,
            stride: 2,
            buf: c1,
            bufLen: c1Len,
            nSeen: c1Seen,
            newData: y,
            newLen: r1.outLen
        )
        c1 = r2.nextBuf
        c1Len = r2.nextBufLen
        c1Seen = r2.nextSeen
        return (r2.out, r2.outLen)
    }

    private func padFrames() -> (frames: [Float], count: Int) {
        let d = EarlybirdModel.hiddenSize
        let k1 = 5, s1 = 2
        let i0 = (c0Seen + s1 - 1) / s1
        let i1 = (c0Seen + k1 - 2) / s1 + 1
        if c0Seen == 0 || i1 <= i0 {
            return ([], 0)
        }
        let need1 = max(0, s1 * (i1 - 1) + 1 - c0Seen)
        let zeros1 = [Float](repeating: 0, count: need1 * d)
        let r1 = runCausalConv1D(
            weight: model.conv1Weight,
            bias: model.conv1Bias,
            inCh: d,
            outCh: 2 * d,
            kernel: k1,
            stride: s1,
            buf: c0,
            bufLen: c0Len,
            nSeen: c0Seen,
            newData: zeros1,
            newLen: need1
        )
        var y = r1.out
        EarlybirdMath.siluInPlace(&y)

        let k2 = 5, s2 = 2
        let n1 = c1Seen + r1.outLen
        let j1 = (n1 + k2 - 2) / s2 + 1
        let need2 = max(0, s2 * (j1 - 1) + 1 - n1)
        if need2 > 0 {
            y.append(contentsOf: repeatElement(Float(0), count: need2 * 2 * d))
        }
        let r2 = runCausalConv1D(
            weight: model.conv2Weight,
            bias: model.conv2Bias,
            inCh: 2 * d,
            outCh: d,
            kernel: k2,
            stride: s2,
            buf: c1,
            bufLen: c1Len,
            nSeen: c1Seen,
            newData: y,
            newLen: r1.outLen + need2
        )
        return (r2.out, r2.outLen)
    }

    // MARK: - Sliding-Window Streaming Encoder (Cached Finalized K/V + Baked Norm Gammas)

    private func runEncoderLayer(
        layerIndex l: Int,
        xQ: [Float],
        nq: Int,
        nFinIn: Int,
        done: Int,
        lo: Int,
        provLen: Int,
        back: Int,
        ahead: Int
    ) -> [Float] {
        guard nq > 0 else { return [] }
        let layer = model.encoderLayers[l]
        let d = EarlybirdModel.hiddenSize
        let H = EarlybirdModel.numHeads
        let hd = EarlybirdModel.headDim
        let sliceT = (nFinIn + provLen) - lo
        let q0 = done - lo

        // Only normalize the `nq` query/provisional frames (`done ..< totalT`), NOT the 15 lookback frames!
        let hQ = EarlybirdMath.applyLayerNorm(xQ, rows: nq, dim: d, weight: layer.inputLNGammaBaked, unitOffset: 0.0)
        let Q = EarlybirdMath.linearPacked(hQ, rows: nq, inDim: d, weight: layer.qProj, workspace: workspace)

        // Assemble K/V from cached finalized `encFinK[l]` / `encFinV[l]` + newly projected provisional frames only!
        var K = [Float](repeating: 0, count: sliceT * d)
        var V = [Float](repeating: 0, count: sliceT * d)
        let finCount = max(0, nFinIn - lo)
        if finCount > 0 {
            let copyBytes = finCount * d * MemoryLayout<Float>.size
            K.withUnsafeMutableBufferPointer { dst in
                encFinK[l].withUnsafeBufferPointer { src in
                    if let dp = dst.baseAddress, let sp = src.baseAddress {
                        memcpy(dp, sp.advanced(by: lo * d), copyBytes)
                    }
                }
            }
            V.withUnsafeMutableBufferPointer { dst in
                encFinV[l].withUnsafeBufferPointer { src in
                    if let dp = dst.baseAddress, let sp = src.baseAddress {
                        memcpy(dp, sp.advanced(by: lo * d), copyBytes)
                    }
                }
            }
        }
        if provLen > 0 {
            let provInHQStart = max(0, nFinIn - done) * d
            let hProv = (provInHQStart == 0) ? hQ : Array(hQ[provInHQStart...])
            let kProv = EarlybirdMath.linearPacked(hProv, rows: provLen, inDim: d, weight: layer.kProj, workspace: workspace)
            let vProv = EarlybirdMath.linearPacked(hProv, rows: provLen, inDim: d, weight: layer.vProj, workspace: workspace)
            let provBytes = provLen * d * MemoryLayout<Float>.size
            K.withUnsafeMutableBufferPointer { dst in
                kProv.withUnsafeBufferPointer { src in
                    if let dp = dst.baseAddress, let sp = src.baseAddress {
                        memcpy(dp.advanced(by: finCount * d), sp, provBytes)
                    }
                }
            }
            V.withUnsafeMutableBufferPointer { dst in
                vProv.withUnsafeBufferPointer { src in
                    if let dp = dst.baseAddress, let sp = src.baseAddress {
                        memcpy(dp.advanced(by: finCount * d), sp, provBytes)
                    }
                }
            }
        }

        let scale = 1.0 / sqrtf(Float(hd))
        var attnOut = [Float](repeating: 0, count: nq * d)
        workspace.ensureScoresCapacity(sliceT)
        let hdLen = vDSP_Length(hd)
        let hd32 = Int32(hd)

        Q.withUnsafeBufferPointer { qBuf in
            K.withUnsafeBufferPointer { kBuf in
                V.withUnsafeBufferPointer { vBuf in
                    attnOut.withUnsafeMutableBufferPointer { aBuf in
                        workspace.scores.withUnsafeMutableBufferPointer { scBuf in
                            guard let qBase = qBuf.baseAddress,
                                  let kBase = kBuf.baseAddress,
                                  let vBase = vBuf.baseAddress,
                                  let aBase = aBuf.baseAddress,
                                  let scBase = scBuf.baseAddress else { return }

                            for qi in 0..<nq {
                                let qGlobal = q0 + qi
                                let kStart = max(0, qGlobal - back + 1)
                                let kEnd = min(sliceT, qGlobal + ahead + 1)
                                let winLen = kEnd - kStart
                                guard winLen > 0 else { continue }
                                let qRow = qi * d
                                let outRow = qi * d
                                var winLen32 = Int32(winLen)
                                let winVLen = vDSP_Length(winLen)

                                for head in 0..<H {
                                    let hOff = head * hd
                                    let qPtr = qBase.advanced(by: qRow + hOff)
                                    for idx in 0..<winLen {
                                        let ki = kStart + idx
                                        var dot: Float = 0
                                        vDSP_dotpr(qPtr, 1, kBase.advanced(by: ki * d + hOff), 1, &dot, hdLen)
                                        scBase[idx] = dot * scale
                                    }
                                    var maxScore: Float = 0
                                    vDSP_maxv(scBase, 1, &maxScore, winVLen)
                                    var negMax = -maxScore
                                    vDSP_vsadd(scBase, 1, &negMax, scBase, 1, winVLen)
                                    vvexpf(scBase, scBase, &winLen32)
                                    var sumExp: Float = 0
                                    vDSP_sve(scBase, 1, &sumExp, winVLen)
                                    var invSum = 1.0 / max(sumExp, 1e-12)
                                    vDSP_vsmul(scBase, 1, &invSum, scBase, 1, winVLen)

                                    let oPtr = aBase.advanced(by: outRow + hOff)
                                    for idx in 0..<winLen {
                                        let ki = kStart + idx
                                        cblas_saxpy(hd32, scBase[idx], vBase.advanced(by: ki * d + hOff), 1, oPtr, 1)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        let proj = EarlybirdMath.linearPacked(attnOut, rows: nq, inDim: d, weight: layer.oProj, workspace: workspace)
        var y = [Float](repeating: 0, count: nq * d)
        let nElem = vDSP_Length(nq * d)
        xQ.withUnsafeBufferPointer { xBuf in
            proj.withUnsafeBufferPointer { pBuf in
                y.withUnsafeMutableBufferPointer { yBuf in
                    if let xp = xBuf.baseAddress, let pp = pBuf.baseAddress, let yp = yBuf.baseAddress {
                        vDSP_vadd(xp, 1, pp, 1, yp, 1, nElem)
                    }
                }
            }
        }

        let mlpIn = EarlybirdMath.applyLayerNorm(y, rows: nq, dim: d, weight: layer.postAttnLNGammaBaked, unitOffset: 0.0)
        var fc1 = EarlybirdMath.linearPacked(
            mlpIn,
            rows: nq,
            inDim: d,
            weight: layer.fc1Weight,
            bias: layer.fc1Bias,
            workspace: workspace
        )
        EarlybirdMath.geluInPlace(&fc1)
        let fc2 = EarlybirdMath.linearPacked(
            fc1,
            rows: nq,
            inDim: EarlybirdModel.intermediateSize,
            weight: layer.fc2Weight,
            bias: layer.fc2Bias,
            workspace: workspace
        )
        fc2.withUnsafeBufferPointer { fBuf in
            y.withUnsafeMutableBufferPointer { yBuf in
                if let fp = fBuf.baseAddress, let yp = yBuf.baseAddress {
                    vDSP_vadd(yp, 1, fp, 1, yp, 1, nElem)
                }
            }
        }
        return y
    }

    private func encode(newFrames: [Float], newLen: Int) -> (nNewFin: Int, prov: [Float], provLen: Int) {
        let d = EarlybirdModel.hiddenSize
        if newLen > 0 {
            fin[0].append(contentsOf: newFrames)
            finLen[0] += newLen
        }
        var (prov, provLen) = padFrames()
        var nNewFin = 0

        for l in 0..<6 {
            let nFinIn = finLen[l]
            // Incrementally cache finalized encoder K/V ONCE per frame as `fin[l]` grows!
            if nFinIn > encFinKVLen[l] {
                let oldKV = encFinKVLen[l]
                let addKV = nFinIn - oldKV
                let layer = model.encoderLayers[l]
                let newSlice = Array(fin[l][(oldKV * d)..<(nFinIn * d)])
                let hAdd = EarlybirdMath.applyLayerNorm(newSlice, rows: addKV, dim: d, weight: layer.inputLNGammaBaked, unitOffset: 0.0)
                let kAdd = EarlybirdMath.linearPacked(hAdd, rows: addKV, inDim: d, weight: layer.kProj, workspace: workspace)
                let vAdd = EarlybirdMath.linearPacked(hAdd, rows: addKV, inDim: d, weight: layer.vProj, workspace: workspace)
                encFinK[l].append(contentsOf: kAdd)
                encFinV[l].append(contentsOf: vAdd)
                encFinKVLen[l] = nFinIn
            }

            let done = finLen[l + 1]
            let totalT = nFinIn + provLen
            if totalT <= done {
                nNewFin = 0
                prov = []
                provLen = 0
                continue
            }

            let back = model.encoderBack[l]
            let ahead = model.encoderAhead[l]
            let lo = max(0, done - (back - 1))
            let nq = totalT - done

            // Assemble ONLY the `nq` query/provisional input frames `done ..< totalT`
            var xQ = [Float]()
            xQ.reserveCapacity(nq * d)
            if done < nFinIn {
                xQ.append(contentsOf: fin[l][(done * d)..<(nFinIn * d)])
                if provLen > 0 {
                    xQ.append(contentsOf: prov)
                }
            } else {
                let provStart = done - nFinIn
                if provStart < provLen {
                    xQ.append(contentsOf: prov[(provStart * d)...])
                }
            }

            let y = runEncoderLayer(
                layerIndex: l,
                xQ: xQ,
                nq: nq,
                nFinIn: nFinIn,
                done: done,
                lo: lo,
                provLen: provLen,
                back: back,
                ahead: ahead
            )
            let yFrames = totalT - done
            nNewFin = min(yFrames, max(0, nFinIn - ahead - done))
            if nNewFin > 0 {
                fin[l + 1].append(contentsOf: y[0..<(nNewFin * d)])
                finLen[l + 1] += nNewFin
            }
            let remFrames = yFrames - nNewFin
            if remFrames > 0 {
                prov = Array(y[(nNewFin * d)...])
                provLen = remFrames
            } else {
                prov = []
                provLen = 0
            }
        }

        return (nNewFin, prov, provLen)
    }

    // MARK: - Encoder -> Decoder Cross-KV Adapter (Zero-CoW In-Place Append)

    private func appendCrossKVInPlace(x: [Float], frames N: Int, startPos: Int) {
        guard N > 0 else { return }
        let d = EarlybirdModel.hiddenSize
        let H = EarlybirdModel.numHeads
        let hd = EarlybirdModel.headDim
        let dLen = vDSP_Length(d)

        var normed = EarlybirdMath.applyLayerNorm(x, rows: N, dim: d, weight: model.encoderFinalNormGammaBaked, unitOffset: 0.0)
        normed.withUnsafeMutableBufferPointer { nBuf in
            model.posEmb.withUnsafeBufferPointer { pBuf in
                guard let nBase = nBuf.baseAddress, let pBase = pBuf.baseAddress else { return }
                let maxIdx = model.posEmbFrames - 1
                for t in 0..<N {
                    let posIdx = min(startPos + t, maxIdx)
                    let dstPtr = nBase.advanced(by: t * d)
                    let embPtr = pBase.advanced(by: posIdx * d)
                    vDSP_vadd(dstPtr, 1, embPtr, 1, dstPtr, 1, dLen)
                }
            }
        }

        for i in 0..<6 {
            let layer = model.decoderLayers[i]
            let kFlat = EarlybirdMath.linearPacked(normed, rows: N, inDim: d, weight: layer.encKProj, workspace: workspace)
            let vFlat = EarlybirdMath.linearPacked(normed, rows: N, inDim: d, weight: layer.encVProj, workspace: workspace)
            cross[i].appendFlatProjected(kFlat: kFlat, vFlat: vFlat, frames: N, numHeads: H, headDim: hd)
        }
    }

    // MARK: - Decoder + Parallel Check Greedy Decode + Gated Next-Word Guess

    private func ensureRoPE(upTo maxPos: Int) {
        if ropeCos.count > maxPos { return }
        let target = max(maxPos + 32, ropeCos.count * 2)
        let pairs = model.ropeInvFreq.count
        ropeCos.reserveCapacity(target)
        ropeSin.reserveCapacity(target)
        for p in ropeCos.count..<target {
            var cRow = [Float](repeating: 0, count: pairs)
            var sRow = [Float](repeating: 0, count: pairs)
            let fp = Double(p)
            for k in 0..<pairs {
                let angle = fp * model.ropeInvFreq[k]
                cRow[k] = Float(cos(angle))
                sRow[k] = Float(sin(angle))
            }
            ropeCos.append(cRow)
            ropeSin.append(sRow)
        }
    }

    private func runDecoder(ids: [Int], pos0: Int) -> [Float] {
        let L = ids.count
        let d = EarlybirdModel.hiddenSize
        let H = EarlybirdModel.numHeads
        let hd = EarlybirdModel.headDim
        let hd32 = Int32(hd)
        let rotaryPairs = EarlybirdModel.rotaryDim / 2
        let scale = 1.0 / sqrtf(Float(hd))
        let ldLen = vDSP_Length(L * d)

        ensureRoPE(upTo: pos0 + L)

        // Packed token embeddings lookup (dequantizes ONLY `L` rows on the fly — saves 21 MB FP32!)
        var x = [Float](repeating: 0, count: L * d)
        for t in 0..<L {
            let id = min(max(0, ids[t]), model.vocabSize - 1)
            model.embedTokens.dequantizeRow(id, into: &x, dstOffset: t * d)
        }

        for i in 0..<6 {
            let layer = model.decoderLayers[i]

            // 1. Causal Self-Attention with Interleaved Partial RoPE
            let h1 = EarlybirdMath.applyLayerNorm(x, rows: L, dim: d, weight: layer.inputLNWeight, unitOffset: 0.0)
            var Q = EarlybirdMath.linearPacked(h1, rows: L, inDim: d, weight: layer.selfQProj, workspace: workspace)
            var K = EarlybirdMath.linearPacked(h1, rows: L, inDim: d, weight: layer.selfKProj, workspace: workspace)
            let V = EarlybirdMath.linearPacked(h1, rows: L, inDim: d, weight: layer.selfVProj, workspace: workspace)

            let pastLen = decCache[i].len
            for t in 0..<L {
                let pos = pos0 + t
                let cRow = ropeCos[pos]
                let sRow = ropeSin[pos]
                let rowOff = t * d
                for head in 0..<H {
                    let off = rowOff + head * hd
                    EarlybirdMath.applyInterleavedRoPE(&Q, offset: off, rotaryPairs: rotaryPairs, cosRow: cRow, sinRow: sRow)
                    EarlybirdMath.applyInterleavedRoPE(&K, offset: off, rotaryPairs: rotaryPairs, cosRow: cRow, sinRow: sRow)
                }
            }
            decCache[i].appendFlatProjected(kFlat: K, vFlat: V, frames: L, numHeads: H, headDim: hd)
            let totalK = decCache[i].len

            var selfOut = [Float](repeating: 0, count: L * d)
            workspace.ensureScoresCapacity(totalK)

            Q.withUnsafeBufferPointer { qBuf in
                selfOut.withUnsafeMutableBufferPointer { oBuf in
                    workspace.scores.withUnsafeMutableBufferPointer { scBuf in
                        guard let qBase = qBuf.baseAddress,
                              let oBase = oBuf.baseAddress,
                              let scBase = scBuf.baseAddress else { return }

                        for head in 0..<H {
                            let hOff = head * hd
                            decCache[i].k[head].withUnsafeBufferPointer { hkBuf in
                                decCache[i].v[head].withUnsafeBufferPointer { hvBuf in
                                    guard let hkPtr = hkBuf.baseAddress, let hvPtr = hvBuf.baseAddress else { return }
                                    for qi in 0..<L {
                                        let validK = pastLen + qi + 1
                                        var validK32 = Int32(validK)
                                        let validKVLen = vDSP_Length(validK)
                                        let qPtr = qBase.advanced(by: qi * d + hOff)
                                        cblas_sgemv(
                                            CblasRowMajor, CblasNoTrans,
                                            validK32, hd32,
                                            scale, hkPtr, hd32,
                                            qPtr, 1,
                                            0.0, scBase, 1
                                        )
                                        var maxS: Float = 0
                                        vDSP_maxv(scBase, 1, &maxS, validKVLen)
                                        var negMax = -maxS
                                        vDSP_vsadd(scBase, 1, &negMax, scBase, 1, validKVLen)
                                        vvexpf(scBase, scBase, &validK32)
                                        var sumExp: Float = 0
                                        vDSP_sve(scBase, 1, &sumExp, validKVLen)
                                        var invSum = 1.0 / max(sumExp, 1e-12)
                                        vDSP_vsmul(scBase, 1, &invSum, scBase, 1, validKVLen)

                                        cblas_sgemv(
                                            CblasRowMajor, CblasTrans,
                                            validK32, hd32,
                                            1.0, hvPtr, hd32,
                                            scBase, 1,
                                            0.0, oBase.advanced(by: qi * d + hOff), 1
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let selfProj = EarlybirdMath.linearPacked(selfOut, rows: L, inDim: d, weight: layer.selfOProj, workspace: workspace)
            selfProj.withUnsafeBufferPointer { pBuf in
                x.withUnsafeMutableBufferPointer { xBuf in
                    if let pp = pBuf.baseAddress, let xp = xBuf.baseAddress {
                        vDSP_vadd(xp, 1, pp, 1, xp, 1, ldLen)
                    }
                }
            }

            // 2. Encoder-Decoder Cross-Attention (directly over zero-CoW `cross[i]`!)
            let h2 = EarlybirdMath.applyLayerNorm(x, rows: L, dim: d, weight: layer.postAttnLNWeight, unitOffset: 0.0)
            let Qc = EarlybirdMath.linearPacked(h2, rows: L, inDim: d, weight: layer.encQProj, workspace: workspace)
            let encLen = cross[i].len
            var crossOut = [Float](repeating: 0, count: L * d)
            if encLen > 0 {
                workspace.ensureScoresCapacity(encLen)
                var encLen32 = Int32(encLen)
                let encVLen = vDSP_Length(encLen)
                Qc.withUnsafeBufferPointer { qBuf in
                    crossOut.withUnsafeMutableBufferPointer { oBuf in
                        workspace.scores.withUnsafeMutableBufferPointer { scBuf in
                            guard let qBase = qBuf.baseAddress,
                                  let oBase = oBuf.baseAddress,
                                  let scBase = scBuf.baseAddress else { return }

                            for head in 0..<H {
                                let hOff = head * hd
                                cross[i].k[head].withUnsafeBufferPointer { ekBuf in
                                    cross[i].v[head].withUnsafeBufferPointer { evBuf in
                                        guard let ekPtr = ekBuf.baseAddress, let evPtr = evBuf.baseAddress else { return }
                                        for qi in 0..<L {
                                            let qPtr = qBase.advanced(by: qi * d + hOff)
                                            cblas_sgemv(
                                                CblasRowMajor, CblasNoTrans,
                                                encLen32, hd32,
                                                scale, ekPtr, hd32,
                                                qPtr, 1,
                                                0.0, scBase, 1
                                            )
                                            var maxS: Float = 0
                                            vDSP_maxv(scBase, 1, &maxS, encVLen)
                                            var negMax = -maxS
                                            vDSP_vsadd(scBase, 1, &negMax, scBase, 1, encVLen)
                                            vvexpf(scBase, scBase, &encLen32)
                                            var sumExp: Float = 0
                                            vDSP_sve(scBase, 1, &sumExp, encVLen)
                                            var invSum = 1.0 / max(sumExp, 1e-12)
                                            vDSP_vsmul(scBase, 1, &invSum, scBase, 1, encVLen)

                                            cblas_sgemv(
                                                CblasRowMajor, CblasTrans,
                                                encLen32, hd32,
                                                1.0, evPtr, hd32,
                                                scBase, 1,
                                                0.0, oBase.advanced(by: qi * d + hOff), 1
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let crossProj = EarlybirdMath.linearPacked(crossOut, rows: L, inDim: d, weight: layer.encOProj, workspace: workspace)
            crossProj.withUnsafeBufferPointer { pBuf in
                x.withUnsafeMutableBufferPointer { xBuf in
                    if let pp = pBuf.baseAddress, let xp = xBuf.baseAddress {
                        vDSP_vadd(xp, 1, pp, 1, xp, 1, ldLen)
                    }
                }
            }

            // 3. Gated SiLU MLP (`val = 0..<1280`, `gate = 1280..<2560`, `silu(gate) * val`)
            let h3 = EarlybirdMath.applyLayerNorm(x, rows: L, dim: d, weight: layer.finalLNWeight, unitOffset: 0.0)
            let up = EarlybirdMath.linearPacked(
                h3,
                rows: L,
                inDim: d,
                weight: layer.fc1Weight,
                bias: layer.fc1Bias,
                workspace: workspace
            )
            let gated = EarlybirdMath.applyDecoderGatedSiLU(up, rows: L, half: EarlybirdModel.intermediateSize)
            let down = EarlybirdMath.linearPacked(
                gated,
                rows: L,
                inDim: EarlybirdModel.intermediateSize,
                weight: layer.fc2Weight,
                bias: layer.fc2Bias,
                workspace: workspace
            )
            down.withUnsafeBufferPointer { dBuf in
                x.withUnsafeMutableBufferPointer { xBuf in
                    if let dp = dBuf.baseAddress, let xp = xBuf.baseAddress {
                        vDSP_vadd(xp, 1, dp, 1, xp, 1, ldLen)
                    }
                }
            }
        }

        let normed = EarlybirdMath.applyLayerNorm(x, rows: L, dim: d, weight: model.decoderNormWeight, unitOffset: 0.0)
        // Tied output projection (`proj_out.weight == embed_tokens.weight`) via fused Q4/Q8 NEON GEMV!
        return EarlybirdMath.linearPacked(normed, rows: L, inDim: d, weight: model.embedTokens, workspace: workspace)
    }

    private func decode(maxNew: Int, includeGuess: Bool) {
        let prev = hyp
        let V = model.vocabSize
        for i in 0..<6 {
            decCache[i].reset()
        }

        // Check all prior hypothesis tokens in ONE batched parallel pass
        var inputIDs = [EarlybirdModel.bosTokenID]
        inputIDs.append(contentsOf: prev)
        var logits = runDecoder(ids: inputIDs, pos0: 0)

        var keep = 0
        var lastBiasedRow = -1
        var keptProbs: [Float] = []
        keptProbs.reserveCapacity(prev.count)
        while keep < prev.count && keep < maxNew {
            applyDormantWakeBias(to: &logits, rowOffset: keep * V)
            lastBiasedRow = keep
            let (bestTok, prob) = EarlybirdMath.argmaxAndProb(logits, rowOffset: keep * V, vocabSize: V, workspace: workspace)
            if bestTok != prev[keep] {
                break
            }
            keptProbs.append(prob)
            keep += 1
        }

        var toks = Array(prev[0..<keep])
        var tokProbs = keptProbs
        for i in 0..<6 {
            decCache[i].trim(to: keep + 1)
        }

        if toks.count < maxNew {
            if lastBiasedRow < keep {
                applyDormantWakeBias(to: &logits, rowOffset: keep * V)
            }
            var nextChoice = EarlybirdMath.argmaxAndProb(logits, rowOffset: keep * V, vocabSize: V, workspace: workspace)
            while toks.count < maxNew {
                let t = nextChoice.token
                if t == EarlybirdModel.eosTokenID {
                    break
                }
                toks.append(t)
                tokProbs.append(nextChoice.prob)
                if toks.count >= maxNew {
                    break
                }
                var stepLogits = runDecoder(ids: [t], pos0: toks.count)
                applyDormantWakeBias(to: &stepLogits, rowOffset: 0)
                nextChoice = EarlybirdMath.argmaxAndProb(stepLogits, rowOffset: 0, vocabSize: V, workspace: workspace)
            }
        }

        hyp = toks
        probs = tokProbs
        guessToks.removeAll(keepingCapacity: true)
        guessProbs.removeAll(keepingCapacity: true)

        if includeGuess && nGuess > 0 && toks.count < maxNew {
            decodeGuess(startPos: toks.count + 1)
        }
    }

    private func decodeGuess(startPos: Int) {
        var g: [Int] = []
        var p: [Float] = []
        var words = 0
        var t = EarlybirdModel.eosTokenID
        var pos = startPos
        let V = model.vocabSize

        for _ in 0..<(4 * nGuess + 2) {
            let stepLogits = runDecoder(ids: [t], pos0: pos)
            pos += 1
            let choice = EarlybirdMath.argmaxAndProb(stepLogits, rowOffset: 0, vocabSize: V, workspace: workspace)
            t = choice.token
            if t == EarlybirdModel.eosTokenID {
                break
            }
            if model.tokenizer.isStart(t) {
                words += 1
                if words > nGuess {
                    break
                }
            }
            g.append(t)
            p.append(choice.prob)
        }
        guessToks = g
        guessProbs = p
    }
}

// MARK: - FIFO Serial Streaming Worker & `@MainActor` Manager

private enum EarlybirdStreamEvent: Sendable {
    case samples([Float], generation: UInt64, isCommandActive: Bool, includeGuess: Bool)
    case setDormantWakeBias(String?)
    case reset(generation: UInt64)
    case finish(generation: UInt64, requestID: UUID)
    case unload(expectedLoadGen: UInt64)
}

/// Owns the single `EarlybirdModel` + `EarlybirdStream` on a dedicated FIFO consumer loop so:
/// - Realtime audio tap yields lock-free, strictly chronological `[Float]` chunks without spawning per-chunk tasks.
/// - `awaitFinish(...)` registers continuations in an actor-owned array drained on `unload()` / cancel so
///   `CheckedContinuation` can NEVER hang forever in `.thinking`.
/// - `unload()` immediately frees packed weights back to macOS.
private actor EarlybirdModelWorker {
    private var model: EarlybirdModel?
    private var stream: EarlybirdStream?
    private var loadGeneration: UInt64 = 0
    private var activeGeneration: UInt64 = 0
    private var lastReportedText: String = ""
    private var lastReportedGuess: String = ""
    private var dormantWakePhrase: String? = nil
    private var dormantWakeTokenIDs: [Int] = []
    private var pendingFinishes: [(id: UUID, generation: UInt64, continuation: CheckedContinuation<EarlybirdUpdate?, Never>)] = []

    func isLoaded() -> Bool {
        model != nil
    }

    func warmLoad() throws -> UInt64 {
        loadGeneration &+= 1
        if model == nil {
            let loaded = try EarlybirdModel.loadDefault()
            model = loaded
            let newStream = loaded.makeStream(guessWords: 2)
            if let phrase = dormantWakePhrase {
                dormantWakeTokenIDs = loaded.tokenizer.wakeBiasTokenIDs(for: phrase)
                newStream.setDormantWakeBias(tokenIDs: dormantWakeTokenIDs)
            }
            stream = newStream
        }
        return loadGeneration
    }

    func awaitFinish(
        generation: UInt64,
        yieldEvent: @Sendable (UUID) -> Bool
    ) async -> EarlybirdUpdate? {
        if Task.isCancelled { return nil }
        let reqID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                pendingFinishes.append((id: reqID, generation: generation, continuation: cont))
                if !yieldEvent(reqID) {
                    resolveFinish(id: reqID, update: nil)
                }
            }
        } onCancel: {
            Task {
                await self.resolveFinish(id: reqID, update: nil)
            }
        }
    }

    func resolveFinish(id: UUID, update: EarlybirdUpdate?) {
        guard let idx = pendingFinishes.firstIndex(where: { $0.id == id }) else { return }
        let entry = pendingFinishes.remove(at: idx)
        entry.continuation.resume(returning: update)
    }

    func drainAllPendingFinishes() {
        guard !pendingFinishes.isEmpty else { return }
        let drained = pendingFinishes
        pendingFinishes.removeAll()
        for entry in drained {
            entry.continuation.resume(returning: nil)
        }
    }

    func processEvent(
        _ event: EarlybirdStreamEvent,
        onUpdate: @escaping @Sendable (EarlybirdUpdate, UInt64) -> Void
    ) {
        switch event {
        case .samples(let samples, let gen, let isCommandActive, let includeGuess):
            guard gen == activeGeneration, let stream else { return }
            stream.setDormantWakeBiasEnabled(!isCommandActive)
            // Cap unbounded non-command background speech at 20s so encoder/decoder KV stays tiny & ~4 ms/step,
            // while NEVER wiping an active user command/dictation utterance!
            if EarlybirdLocalSTT.shouldAutoResetContext(durationSeconds: stream.durationSeconds, isCommandActive: isCommandActive) {
                stream.reset()
                lastReportedText = ""
                lastReportedGuess = ""
            }
            // Single-decode batched encode on speech-onset pre-roll bursts (>= 2 steps); incremental 80 ms otherwise.
            let latest: EarlybirdUpdate?
            if samples.count >= EarlybirdModel.stepSamples * 2 {
                latest = stream.feedBatch(samples, includeGuess: includeGuess)
            } else {
                latest = stream.feed(samples, includeGuess: includeGuess).last
            }
            if let last = latest {
                let guessKey = last.guess.map(\.text).joined(separator: " ")
                if last.text != lastReportedText || guessKey != lastReportedGuess {
                    lastReportedText = last.text
                    lastReportedGuess = guessKey
                    onUpdate(last, gen)
                }
            }

        case .setDormantWakeBias(let phrase):
            let normalized = phrase?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effective = (normalized?.isEmpty == false) ? normalized : nil
            if effective != dormantWakePhrase || (effective != nil && dormantWakeTokenIDs.isEmpty && model != nil) {
                dormantWakePhrase = effective
                if let effective, let model {
                    dormantWakeTokenIDs = model.tokenizer.wakeBiasTokenIDs(for: effective)
                } else {
                    dormantWakeTokenIDs = []
                }
            }
            stream?.setDormantWakeBias(tokenIDs: dormantWakeTokenIDs)

        case .reset(let gen):
            activeGeneration = gen
            stream?.reset()
            lastReportedText = ""
            lastReportedGuess = ""

        case .finish(let gen, let reqID):
            guard gen == activeGeneration, let stream else {
                resolveFinish(id: reqID, update: nil)
                return
            }
            let finalUpdate = stream.finish()
            resolveFinish(id: reqID, update: finalUpdate)

        case .unload(let expectedLoadGen):
            guard expectedLoadGen == loadGeneration else { return }
            activeGeneration &+= 1
            stream = nil
            model = nil
            dormantWakeTokenIDs = []
            lastReportedText = ""
            lastReportedGuess = ""
            drainAllPendingFinishes()
        }
    }
}

/// Native Swift + Apple Accelerate `Earlybird-29M` predictive streaming STT controller:
/// - Streams 80 ms chunks with `−90 ms` predictive word emissions, per-word confidence, and gated next-2-word guesses.
/// - Zero Python runtime, zero external downloads (bundled 17 MB weights kept packed in RAM -> ~17.5 MB footprint!).
/// - Confidence-gated Hybrid mode: skips Parakeet completely (0 ms wait!) when every command word has `>= 0.96` confidence,
///   and auto-refines uncertain proper nouns via Parakeet Ultra (~85 ms in parallel with Turn-1 perception).
@MainActor
public final class EarlybirdLocalSTT {
    public static let shared = EarlybirdLocalSTT()

    /// Word confidence threshold above which Earlybird's transcript is trusted without Parakeet refinement (0 ms wait!).
    /// Set strictly to 0.96 so Earlybird skips Parakeet only on near-certain words, while Parakeet Ultra (600M, 2.13% WER)
    /// refines all other LLM commands IN PARALLEL with Turn-1 perception (~0–15 ms net wait!).
    public nonisolated static let highConfidenceThreshold: Float = 0.96

    /// Automatic 20s context reset ONLY runs on idle background speech (`!isCommandActive`) so active utterances are never wiped.
    public nonisolated static func shouldAutoResetContext(durationSeconds: Double, isCommandActive: Bool) -> Bool {
        !isCommandActive && durationSeconds >= 20.0
    }

    private let worker = EarlybirdModelWorker()
    private var eventContinuation: AsyncStream<EarlybirdStreamEvent>.Continuation?
    private var consumerTask: Task<Void, Never>?
    private var warmLoadTask: Task<Void, Never>?
    private var streamGeneration: UInt64 = 0
    private var suppressedUpdateGeneration: UInt64 = 0
    private var lastLoadGeneration: UInt64 = 0
    private var currentDormantWakePhrase: String? = nil

    /// Lock-protected reference to the active FIFO continuation, generation & command-active/guess state so CoreAudio's
    /// realtime tap can push 16 kHz Float chunks directly without touching `@MainActor`.
    private final class FeedGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: AsyncStream<EarlybirdStreamEvent>.Continuation?
        private var generation: UInt64 = 0
        private var isCommandActive: Bool = false
        private var isGuessEnabled: Bool = false

        func configure(continuation: AsyncStream<EarlybirdStreamEvent>.Continuation?, generation: UInt64) {
            lock.withLock {
                self.continuation = continuation
                self.generation = generation
            }
        }

        func updateGeneration(_ generation: UInt64) {
            lock.withLock {
                self.generation = generation
            }
        }

        func setCommandActive(_ active: Bool) {
            lock.withLock {
                self.isCommandActive = active
            }
        }

        func setGuessEnabled(_ enabled: Bool) {
            lock.withLock {
                self.isGuessEnabled = enabled
            }
        }

        func pushPCM16(_ samples: [Int16]) {
            let (cont, gen, active, guessOn): (AsyncStream<EarlybirdStreamEvent>.Continuation?, UInt64, Bool, Bool) = lock.withLock {
                (continuation, generation, isCommandActive, isGuessEnabled)
            }
            guard let cont, !samples.isEmpty else { return }
            let n = samples.count
            var floats = [Float](repeating: 0, count: n)
            var scale: Float = 1.0 / 32768.0
            var low: Float = -1.0
            var high: Float = 1.0
            let len = vDSP_Length(n)
            samples.withUnsafeBufferPointer { sBuf in
                floats.withUnsafeMutableBufferPointer { fBuf in
                    guard let sp = sBuf.baseAddress, let fp = fBuf.baseAddress else { return }
                    vDSP_vflt16(sp, 1, fp, 1, len)
                    vDSP_vsmul(fp, 1, &scale, fp, 1, len)
                    vDSP_vclip(fp, 1, &low, &high, fp, 1, len)
                }
            }
            cont.yield(.samples(floats, generation: gen, isCommandActive: active, includeGuess: active && guessOn))
        }
    }

    private nonisolated let feedGate = FeedGate()

    private init() {}

    public nonisolated static func isAvailableOnDisk() -> Bool {
        EarlybirdModel.resolveModelDirectory() != nil
    }

    /// Update whether a user command/dictation utterance is currently active (guards the 20s background context reset).
    public func setCommandActive(_ active: Bool) {
        feedGate.setCommandActive(active)
    }

    /// Gate next-word guess decoding (skipped when idle, after speculative target fired, during steering or live dictation).
    public func setGuessEnabled(_ enabled: Bool) {
        feedGate.setGuessEnabled(enabled)
    }

    /// Enables or disables lightweight (+1.25) dormant-only logit biasing for `phrase` (e.g. the wake word).
    /// Pass `nil` whenever the session is awake or a command is active so dictation/commands are never biased.
    public func setDormantWakeBias(phrase: String?) {
        let normalized = phrase?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (normalized?.isEmpty == false) ? normalized : nil
        guard effective != currentDormantWakePhrase else { return }
        currentDormantWakePhrase = effective
        if let cont = eventContinuation {
            cont.yield(.setDormantWakeBias(effective))
        } else {
            let workerRef = worker
            Task {
                await workerRef.processEvent(.setDormantWakeBias(effective)) { _, _ in }
            }
        }
    }

    /// Immediately suppress any trailing partial callbacks from the current generation right as `commitCommand()` begins.
    public func suppressUpdatesForCurrentGeneration() {
        suppressedUpdateGeneration = streamGeneration
    }

    private func shouldDeliverUpdate(forGeneration eventGen: UInt64) -> Bool {
        streamGeneration == eventGen && eventGen > suppressedUpdateGeneration
    }

    /// C5: Span-aligned Hybrid Earlybird + Parakeet merge.
    /// Keeps high-confidence Earlybird words intact (so opening words are NEVER clipped even if Parakeet
    /// trimmed the pre-roll), and splices Parakeet replacement words ONLY over contiguous low-confidence
    /// Earlybird word spans (e.g. repairing misheard proper nouns like `"Alex Hall"` -> `"Alex Hormozi"`).
    public nonisolated static func mergeParakeetSpan(
        earlybirdWords: [EarlybirdWord],
        parakeetText: String,
        confidenceThreshold: Float = 0.88
    ) -> String {
        let ebWords = earlybirdWords.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let trimmedParakeet = parakeetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ebWords.isEmpty else { return trimmedParakeet }
        let ebText = ebWords.map(\.text).joined(separator: " ")
        let pkWords = trimmedParakeet.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !pkWords.isEmpty else { return ebText }

        let hasLowConf = ebWords.contains { $0.confidence < confidenceThreshold }
        guard hasLowConf else { return ebText }

        let hasHighConf = ebWords.contains { $0.confidence >= confidenceThreshold }
        if !hasHighConf {
            // Every word was uncertain — prefer Parakeet unless it severely clipped the utterance
            if ebWords.count >= 5 && Double(pkWords.count) < Double(ebWords.count) * 0.65 {
                return ebText
            }
            return pkWords.joined(separator: " ")
        }

        func norm(_ word: String) -> String {
            word.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
        }

        let ebNorm = ebWords.map { norm($0.text) }
        let pkNorm = pkWords.map(norm)

        func findSingle(_ target: String, near cursor: Int, allowGlobalFallback: Bool) -> Int? {
            guard !target.isEmpty else { return nil }
            let localStart = max(0, cursor - 2)
            let localEnd = min(pkNorm.count, cursor + 8)
            var bestIdx: Int?
            var bestDist = Int.max
            if localStart < localEnd {
                for k in localStart..<localEnd where pkNorm[k] == target {
                    let dist = abs(k - cursor)
                    if dist < bestDist {
                        bestDist = dist
                        bestIdx = k
                    }
                }
            }
            if let bestIdx { return bestIdx }
            guard allowGlobalFallback else { return nil }
            for k in 0..<pkNorm.count where pkNorm[k] == target {
                let dist = abs(k - cursor)
                if dist < bestDist {
                    bestDist = dist
                    bestIdx = k
                }
            }
            return bestIdx
        }

        func findPair(_ first: String, _ second: String, near cursor: Int, allowGlobalFallback: Bool) -> Int? {
            guard !first.isEmpty, !second.isEmpty, pkNorm.count >= 2 else { return nil }
            let localStart = max(0, cursor - 3)
            let localEnd = min(pkNorm.count - 1, cursor + 8)
            var bestIdx: Int?
            var bestDist = Int.max
            if localStart < localEnd {
                for k in localStart..<localEnd where pkNorm[k] == first && pkNorm[k + 1] == second {
                    let dist = abs(k - cursor)
                    if dist < bestDist {
                        bestDist = dist
                        bestIdx = k
                    }
                }
            }
            if let bestIdx { return bestIdx }
            guard allowGlobalFallback else { return nil }
            for k in 0..<(pkNorm.count - 1) where pkNorm[k] == first && pkNorm[k + 1] == second {
                let dist = abs(k - cursor)
                if dist < bestDist {
                    bestDist = dist
                    bestIdx = k
                }
            }
            return bestIdx
        }

        var outWords: [String] = []
        outWords.reserveCapacity(ebWords.count + 4)
        var pkCursor = 0
        var i = 0

        while i < ebWords.count {
            if ebWords[i].confidence >= confidenceThreshold {
                outWords.append(ebWords[i].text)
                let target = ebNorm[i]
                if !target.isEmpty {
                    let scanEnd = min(pkNorm.count, pkCursor + 5)
                    if pkCursor < scanEnd {
                        for k in pkCursor..<scanEnd where pkNorm[k] == target {
                            pkCursor = k + 1
                            break
                        }
                    }
                }
                i += 1
                continue
            }

            // Contiguous low-confidence span [i ..< spanEnd]
            var spanEnd = i + 1
            while spanEnd < ebWords.count && ebWords[spanEnd].confidence < confidenceThreshold {
                spanEnd += 1
            }
            let spanLen = spanEnd - i

            // Resolve left boundary in `pkWords`
            var pkStart: Int?
            if i == 0 {
                pkStart = 0
            } else {
                if i >= 2 && ebWords[i - 2].confidence >= confidenceThreshold && ebWords[i - 1].confidence >= confidenceThreshold,
                   let idx = findPair(ebNorm[i - 2], ebNorm[i - 1], near: max(0, pkCursor - 2), allowGlobalFallback: true) {
                    pkStart = idx + 2
                } else if let idx = findSingle(ebNorm[i - 1], near: max(0, pkCursor - 1), allowGlobalFallback: true) {
                    pkStart = idx + 1
                }
            }

            // Resolve right boundary in `pkWords`
            var pkEnd: Int?
            if spanEnd == ebWords.count {
                pkEnd = pkWords.count
            } else {
                let searchFrom = pkStart ?? pkCursor
                if spanEnd + 1 < ebWords.count && ebWords[spanEnd + 1].confidence >= confidenceThreshold,
                   searchFrom + 1 < pkNorm.count {
                    for k in searchFrom..<(pkNorm.count - 1) where pkNorm[k] == ebNorm[spanEnd] && pkNorm[k + 1] == ebNorm[spanEnd + 1] {
                        pkEnd = k
                        break
                    }
                }
                if pkEnd == nil, searchFrom < pkNorm.count {
                    for k in searchFrom..<pkNorm.count where pkNorm[k] == ebNorm[spanEnd] {
                        pkEnd = k
                        break
                    }
                }
            }

            if let s = pkStart, let e = pkEnd, s <= e, s >= 0, e <= pkWords.count {
                let replacement = Array(pkWords[s..<e])
                let maxAllowed = max(spanLen + 4, spanLen * 3)
                if !replacement.isEmpty && replacement.count <= maxAllowed {
                    outWords.append(contentsOf: replacement)
                    pkCursor = e
                } else {
                    outWords.append(contentsOf: ebWords[i..<spanEnd].map(\.text))
                }
            } else {
                outWords.append(contentsOf: ebWords[i..<spanEnd].map(\.text))
            }

            i = spanEnd
        }

        return outWords.joined(separator: " ")
    }

    /// Handoff rule for Hybrid Earlybird + Parakeet:
    /// - When `alwaysRefineNonTrivial` is `true` (default), refines every non-trivial command via Parakeet Ultra
    ///   (which overlaps Turn-1 perception warmup for ~0-15 ms net wait) so confident 4-bit mishearings still get fixed.
    /// - Skips trivial single-step commands ONLY when Earlybird is near-certain (`>= 0.98`), so a mumbled command
    ///   misheard as "close tab" at low confidence still gets refined.
    public nonisolated static func shouldRefineWithParakeet(
        update: EarlybirdUpdate?,
        commandText: String,
        wakeWord: String,
        capturedViaWakeWord: Bool,
        threshold: Float = highConfidenceThreshold,
        alwaysRefineNonTrivial: Bool = true
    ) -> Bool {
        let minConf = update?.minCommandWordConfidence(
            wakeWord: wakeWord,
            capturedViaWakeWord: capturedViaWakeWord
        ) ?? 0.0
        if WakeAndSTTManager.shouldSkipCloudRefine(for: commandText) {
            return minConf < 0.98
        }
        if alwaysRefineNonTrivial {
            return true
        }
        guard let update, !update.words.isEmpty else {
            return true
        }
        return minConf < threshold
    }

    /// Load weights into RAM on a background thread (~45 ms) and start the FIFO streaming loop.
    public func startStreaming(onUpdate: @escaping @MainActor @Sendable (EarlybirdUpdate) -> Void) async -> Bool {
        guard Self.isAvailableOnDisk() else { return false }

        do {
            let loadGen = try await worker.warmLoad()
            lastLoadGeneration = loadGen
            AppState.shared.isEarlybirdLoadedInRAM = true
            AppState.shared.refreshMemoryUsage()
        } catch {
            AppState.shared.appendLog("Earlybird load error: \(error.localizedDescription)")
            AppState.shared.isEarlybirdLoadedInRAM = false
            return false
        }

        // Tear down any previous consumer cleanly and drain any pending finish continuations before starting a fresh FIFO stream
        eventContinuation?.finish()
        consumerTask?.cancel()
        await worker.drainAllPendingFinishes()

        streamGeneration &+= 1
        suppressedUpdateGeneration = 0
        let gen = streamGeneration
        let (stream, cont) = AsyncStream<EarlybirdStreamEvent>.makeStream(bufferingPolicy: .unbounded)
        self.eventContinuation = cont
        self.feedGate.configure(continuation: cont, generation: gen)
        cont.yield(.reset(generation: gen))
        cont.yield(.setDormantWakeBias(currentDormantWakePhrase))

        let workerRef = worker
        let gateRef = self
        consumerTask = Task.detached(priority: .high) {
            defer {
                Task { await workerRef.drainAllPendingFinishes() }
            }
            for await event in stream {
                if Task.isCancelled {
                    await workerRef.drainAllPendingFinishes()
                    break
                }
                await workerRef.processEvent(event) { update, eventGen in
                    Task { @MainActor in
                        guard gateRef.shouldDeliverUpdate(forGeneration: eventGen) else { return }
                        onUpdate(update)
                    }
                }
            }
        }
        return true
    }

    /// Returns a lock-free `@Sendable` audio sink suitable for CoreAudio's realtime tap.
    public nonisolated func makeAudioFeedHandler() -> @Sendable ([Int16]) -> Void {
        let gate = feedGate
        return { samples in
            gate.pushPCM16(samples)
        }
    }

    /// Reset encoder/decoder streaming state cleanly in O(1) for the next utterance.
    public func resetStream() {
        streamGeneration &+= 1
        let gen = streamGeneration
        feedGate.updateGeneration(gen)
        eventContinuation?.yield(.reset(generation: gen))
    }

    /// Flush any queued audio samples (< 80 ms tail) and return the final `EarlybirdUpdate` (typically ~3–5 ms).
    /// Immediately advances `streamGeneration` so trailing partials cannot re-enter capture, and guarantees
    /// continuation completion even if `unloadFromMemory()` or Task cancellation happens mid-flight.
    public func finishCurrentUtterance() async -> EarlybirdUpdate? {
        guard let cont = eventContinuation else { return nil }
        let finishGen = streamGeneration
        streamGeneration &+= 1
        let nextGen = streamGeneration
        suppressedUpdateGeneration = finishGen
        feedGate.updateGeneration(nextGen)

        let finalUpdate = await worker.awaitFinish(generation: finishGen) { reqID in
            let result = cont.yield(.finish(generation: finishGen, requestID: reqID))
            if case .terminated = result {
                return false
            }
            return true
        }
        if streamGeneration == nextGen {
            eventContinuation?.yield(.reset(generation: nextGen))
        }
        return finalUpdate
    }

    /// Warm-load Earlybird weights in the background without starting a stream yet.
    public func warmLoadIfAvailable() {
        guard Self.isAvailableOnDisk() else { return }
        warmLoadTask?.cancel()
        warmLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loadGen = try await self.worker.warmLoad()
                guard !Task.isCancelled else { return }
                self.lastLoadGeneration = loadGen
                AppState.shared.isEarlybirdLoadedInRAM = true
                AppState.shared.refreshMemoryUsage()
            } catch {
                AppState.shared.appendLog("Earlybird warm-load notice: \(error.localizedDescription)")
            }
        }
    }

    /// Stop streaming and unload all Earlybird weights from RAM (~0 MB idle), draining any pending finish continuations.
    public func unloadFromMemory() {
        warmLoadTask?.cancel()
        warmLoadTask = nil
        let targetLoadGen = lastLoadGeneration
        streamGeneration &+= 1
        suppressedUpdateGeneration = streamGeneration
        feedGate.setCommandActive(false)
        feedGate.setGuessEnabled(false)
        feedGate.configure(continuation: nil, generation: streamGeneration)
        eventContinuation?.yield(.unload(expectedLoadGen: targetLoadGen))
        eventContinuation?.finish()
        eventContinuation = nil
        consumerTask?.cancel()
        consumerTask = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Ensure unload & pending-finish drain execute even if consumerTask cancelled right before popping `.unload`
            await self.worker.drainAllPendingFinishes()
            await self.worker.processEvent(.unload(expectedLoadGen: targetLoadGen)) { _, _ in }
            if self.lastLoadGeneration == targetLoadGen {
                AppState.shared.isEarlybirdLoadedInRAM = false
                AppState.shared.refreshMemoryUsage()
            }
        }
    }
}
