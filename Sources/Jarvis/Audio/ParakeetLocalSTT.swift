import Accelerate
import Darwin
import FluidAudio
import Foundation
import os

/// Selectable local Parakeet TDT 0.6B model variant (both run on-device via FluidAudio CoreML ANE).
public enum ParakeetModelChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    /// English-only `parakeet-tdt-0.6b-v2` (cannot jump to other languages on casual English speech).
    case englishV2 = "v2"
    /// Multilingual 25-language `parakeet-tdt-0.6b-ultra` (moondream post-trained v3, int8 ANE encoder).
    case multilingualUltra = "ultra"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .englishV2: return "English (v2)"
        case .multilingualUltra: return "Multilingual (Ultra)"
        }
    }

    public var shortName: String {
        switch self {
        case .englishV2: return "Parakeet v2"
        case .multilingualUltra: return "Parakeet Ultra"
        }
    }
}

/// Serialized actor owning the CoreML / Apple Neural Engine `AsrManager` lifecycle so:
/// - Concurrent warm-loads and transcriptions share a single load task (never double-allocating ~600 MB).
/// - Calling `unload()` immediately frees all CoreML models & ANE buffers via `cleanup()`, dropping idle RAM back to ~45 MB.
private actor ParakeetModelWorker {
    private var manager: AsrManager?
    private var loadedVersion: AsrModelVersion?
    private var activeLoadTask: Task<AsrManager, Error>?
    private var activeLoadVersion: AsrModelVersion?
    private var loadGeneration: UInt64 = 0
    private var activeTranscriptions: Int = 0
    private var pendingUnload: Bool = false
    private var appliedVocabularyKey: String = ""

    func isLoaded(version: AsrModelVersion) -> Bool {
        manager != nil && loadedVersion == version && !pendingUnload
    }

    func adopt(_ newManager: AsrManager, version: AsrModelVersion) async {
        loadGeneration &+= 1
        pendingUnload = false
        activeLoadTask?.cancel()
        activeLoadTask = nil
        activeLoadVersion = nil
        if let old = manager {
            manager = nil
            loadedVersion = nil
            await old.cleanup()
        }
        manager = newManager
        loadedVersion = version
        appliedVocabularyKey = ""
    }

    func warmLoadIfInstalled(version: AsrModelVersion) async throws -> Bool {
        pendingUnload = false
        if manager != nil && loadedVersion == version { return true }
        if manager != nil && loadedVersion != version && activeTranscriptions == 0 {
            await performUnloadNow()
        }
        let cacheDir = AsrModels.defaultCacheDirectory(for: version)
        guard AsrModels.modelsExist(at: cacheDir, version: version) else {
            return false
        }
        _ = try await loadFromLocalCache(version: version)
        return true
    }

    func transcribePCM16(
        _ pcm16k: [Int16],
        version: AsrModelVersion,
        vocabulary: [CustomVocabularyTerm] = [],
        vocabularyKey: String = ""
    ) async throws -> String? {
        let samples = ParakeetLocalSTT.pcm16ToFloat(pcm16k)
        return try await transcribe(
            samples,
            version: version,
            vocabulary: vocabulary,
            vocabularyKey: vocabularyKey
        )
    }

    /// Returns `nil` when the model is not cached/available on disk, or the raw transcript string
    /// (possibly empty) when CoreML inference actually executed.
    func transcribe(
        _ samples: [Float],
        version: AsrModelVersion,
        vocabulary: [CustomVocabularyTerm] = [],
        vocabularyKey: String = ""
    ) async throws -> String? {
        pendingUnload = false
        let mgr: AsrManager
        if let existing = manager, loadedVersion == version {
            mgr = existing
        } else {
            if manager != nil && activeTranscriptions == 0 {
                await performUnloadNow()
            }
            let cacheDir = AsrModels.defaultCacheDirectory(for: version)
            guard AsrModels.modelsExist(at: cacheDir, version: version) else {
                return nil
            }
            mgr = try await loadFromLocalCache(version: version)
        }

        if version.isV3Family && activeTranscriptions == 0 && vocabularyKey != appliedVocabularyKey {
            await mgr.setCustomVocabulary(vocabulary)
            appliedVocabularyKey = vocabularyKey
        }

        activeTranscriptions += 1
        do {
            var decoderState = try TdtDecoderState(decoderLayers: version.decoderLayers)
            let result = try await mgr.transcribe(samples, decoderState: &decoderState)
            activeTranscriptions = max(0, activeTranscriptions - 1)
            if pendingUnload && activeTranscriptions == 0 {
                await performUnloadNow()
            }
            return result.text
        } catch {
            activeTranscriptions = max(0, activeTranscriptions - 1)
            if pendingUnload && activeTranscriptions == 0 {
                await performUnloadNow()
            }
            throw error
        }
    }

    func unload() async {
        loadGeneration &+= 1
        activeLoadTask?.cancel()
        activeLoadTask = nil
        activeLoadVersion = nil
        if activeTranscriptions > 0 {
            // Defer CoreML `cleanup()` until the active inference finishes so we never tear down mid-prediction!
            pendingUnload = true
            return
        }
        await performUnloadNow()
    }

    private func performUnloadNow() async {
        pendingUnload = false
        if let existing = manager {
            manager = nil
            loadedVersion = nil
            appliedVocabularyKey = ""
            await existing.cleanup()
        }
    }

    private func loadFromLocalCache(version: AsrModelVersion) async throws -> AsrManager {
        if let existing = manager, loadedVersion == version { return existing }
        if let inFlight = activeLoadTask, activeLoadVersion == version {
            return try await inFlight.value
        }
        activeLoadTask?.cancel()
        activeLoadTask = nil
        activeLoadVersion = nil

        let gen = loadGeneration
        let task = Task<AsrManager, Error> {
            let models = try await AsrModels.loadFromCache(version: version)
            return AsrManager(config: .default, models: models)
        }
        activeLoadTask = task
        activeLoadVersion = version

        do {
            let loaded = try await task.value
            // If `unload()` ran while the model was loading, release immediately instead of leaking RAM.
            guard loadGeneration == gen else {
                await loaded.cleanup()
                throw CancellationError()
            }
            if let old = manager {
                manager = nil
                loadedVersion = nil
                await old.cleanup()
            }
            activeLoadTask = nil
            activeLoadVersion = nil
            manager = loaded
            loadedVersion = version
            appliedVocabularyKey = ""
            return loaded
        } catch {
            if loadGeneration == gen {
                activeLoadTask = nil
                activeLoadVersion = nil
            }
            throw error
        }
    }
}

/// Optional 100% offline CoreML Apple Neural Engine transcription engine powered by FluidAudio (`Parakeet Ultra`):
/// - Runs purely post-VAD on the 16 kHz PCM ring buffer (~80–110 ms on M-series ANE, 2.13% WER, 25 languages).
/// - User-initiated one-click download in Settings (never downloads ~600 MB silently on launch).
/// - Automatically warms from disk cache on wake (`isSessionAwake`) and unloads completely on 60s sleep (`~45 MB` idle RAM).
@MainActor
public final class ParakeetLocalSTT {
    public static let shared = ParakeetLocalSTT()

    private nonisolated static let choiceLock = OSAllocatedUnfairLock<ParakeetModelChoice>(initialState: .englishV2)
    private nonisolated static let downloadedCache = OSAllocatedUnfairLock<[ParakeetModelChoice: Bool]>(initialState: [:])

    public nonisolated static var activeChoice: ParakeetModelChoice {
        choiceLock.withLock { $0 }
    }

    public nonisolated static func setActiveChoice(_ choice: ParakeetModelChoice) {
        choiceLock.withLock { $0 = choice }
    }

    public nonisolated static func asrVersion(for choice: ParakeetModelChoice) -> AsrModelVersion {
        switch choice {
        case .englishV2: return .v2
        case .multilingualUltra: return .ultra
        }
    }

    public nonisolated static var modelVersion: AsrModelVersion {
        asrVersion(for: activeChoice)
    }

    /// Picks the best default Parakeet variant without forcing existing Ultra upgraders to re-download.
    public nonisolated static func resolveDefaultChoice(
        savedRaw: String?,
        hasV2Cached: Bool,
        hasUltraCached: Bool,
        preferredLanguage: String?
    ) -> ParakeetModelChoice {
        if let savedRaw, let saved = ParakeetModelChoice(rawValue: savedRaw) {
            return saved
        }
        if hasUltraCached && !hasV2Cached {
            return .multilingualUltra
        }
        if hasV2Cached {
            return .englishV2
        }
        if let lang = preferredLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !lang.isEmpty,
           !lang.hasPrefix("en") {
            return .multilingualUltra
        }
        return .englishV2
    }

    private let worker = ParakeetModelWorker()
    private var downloadTask: Task<Void, Never>?
    private var warmLoadTask: Task<Void, Never>?

    private init() {}

    public nonisolated static func cacheDirectory(for choice: ParakeetModelChoice = activeChoice) -> URL {
        AsrModels.defaultCacheDirectory(for: asrVersion(for: choice))
    }

    public nonisolated static func isModelDownloaded(_ choice: ParakeetModelChoice = activeChoice) -> Bool {
        if let cached = downloadedCache.withLock({ $0[choice] }) {
            return cached
        }
        let exists = AsrModels.modelsExist(at: cacheDirectory(for: choice), version: asrVersion(for: choice))
        downloadedCache.withLock { $0[choice] = exists }
        return exists
    }

    private nonisolated static func refreshDownloadedCache(for choice: ParakeetModelChoice = activeChoice) -> Bool {
        let exists = AsrModels.modelsExist(at: cacheDirectory(for: choice), version: asrVersion(for: choice))
        downloadedCache.withLock { $0[choice] = exists }
        return exists
    }

    private nonisolated static func setDownloadedCache(_ value: Bool, for choice: ParakeetModelChoice = activeChoice) {
        downloadedCache.withLock { $0[choice] = value }
    }

    public func refreshInstallState() {
        let choice = Self.activeChoice
        let version = Self.asrVersion(for: choice)
        let installed = Self.refreshDownloadedCache(for: choice)
        AppState.shared.isParakeetInstalled = installed
        Task { @MainActor [weak self] in
            guard let self else { return }
            let loaded = await self.worker.isLoaded(version: version)
            if Self.activeChoice == choice {
                AppState.shared.isParakeetLoadedInRAM = loaded
            }
        }
    }

    /// Switch the active local Parakeet model (`v2` English-only vs `ultra` multilingual) cleanly.
    public func selectModelChoice(_ choice: ParakeetModelChoice) {
        guard Self.activeChoice != choice else {
            refreshInstallState()
            return
        }
        downloadTask?.cancel()
        downloadTask = nil
        warmLoadTask?.cancel()
        warmLoadTask = nil
        Self.setActiveChoice(choice)

        let state = AppState.shared
        state.isParakeetDownloading = false
        state.parakeetStatusNote = ""
        let installed = Self.refreshDownloadedCache(for: choice)
        state.isParakeetInstalled = installed
        state.isParakeetLoadedInRAM = false
        state.appendLog("Switched Parakeet model to \(choice.shortName) (\(installed ? "cached" : "not downloaded"))")

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.worker.unload()
            guard Self.activeChoice == choice else { return }
            let s = AppState.shared
            if s.isSessionAwake && installed && (s.sttMode == .parakeet || s.sttMode == .earlybird) {
                self.warmLoadIfInstalled()
            } else {
                s.refreshMemoryUsage()
            }
        }
    }

    /// One-click download + CoreML ANE compilation triggered explicitly from Settings.
    public func downloadModel() {
        let state = AppState.shared
        guard !state.isParakeetDownloading else { return }

        let choice = Self.activeChoice
        let version = Self.asrVersion(for: choice)
        let name = choice.shortName
        state.isParakeetDownloading = true
        state.parakeetStatusNote = "Downloading & compiling \(name) (~630 MB)…"
        state.appendLog("\(name): starting one-time CoreML download & ANE compile")
        if state.useSileroVAD && !SileroVADController.isModelCachedOnDisk() {
            SileroVADController.shared.downloadAndLoad()
        }

        downloadTask?.cancel()
        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let models = try await Task.detached(priority: .userInitiated) {
                    try await AsrModels.downloadAndLoad(version: version)
                }.value

                if Task.isCancelled { return }
                Self.setDownloadedCache(true, for: choice)
                guard Self.activeChoice == choice else {
                    return
                }

                let mgr = AsrManager(config: .default, models: models)
                if AppState.shared.isSessionAwake && (AppState.shared.sttMode == .parakeet || AppState.shared.sttMode == .earlybird) {
                    await self.worker.adopt(mgr, version: version)
                    AppState.shared.isParakeetLoadedInRAM = true
                } else {
                    // Compiled & cached on disk; release RAM right away so idle stays ~45 MB until next wake!
                    await mgr.cleanup()
                    AppState.shared.isParakeetLoadedInRAM = false
                }

                AppState.shared.isParakeetInstalled = true
                AppState.shared.isParakeetDownloading = false
                AppState.shared.parakeetStatusNote = ""
                AppState.shared.appendLog("\(name) ready (auto-loads on wake, auto-unloads on sleep)")
                AppState.shared.refreshMemoryUsage()
            } catch is CancellationError {
                return
            } catch {
                guard Self.activeChoice == choice else { return }
                AppState.shared.isParakeetDownloading = false
                AppState.shared.isParakeetInstalled = Self.refreshDownloadedCache(for: choice)
                AppState.shared.parakeetStatusNote = "Download failed: \(error.localizedDescription)"
                AppState.shared.appendLog("\(name) download error: \(error.localizedDescription)")
            }
        }
    }

    /// Warm-load cached CoreML bundles onto the Neural Engine while the user starts speaking (~200–350 ms).
    public func warmLoadIfInstalled() {
        guard Self.isModelDownloaded(), !AppState.shared.isParakeetDownloading else { return }
        warmLoadTask?.cancel()
        let version = Self.modelVersion
        warmLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await self.worker.warmLoadIfInstalled(version: version)
                guard !Task.isCancelled else { return }
                AppState.shared.isParakeetLoadedInRAM = loaded
                AppState.shared.refreshMemoryUsage()
            } catch is CancellationError {
                return
            } catch {
                AppState.shared.appendLog("Parakeet warm-load notice: \(error.localizedDescription)")
            }
        }
    }

    /// Release all CoreML models & ANE arrays on 60s sleep, mode switch, or app quit (~45 MB idle RAM).
    public func unloadFromMemory() {
        warmLoadTask?.cancel()
        warmLoadTask = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.worker.unload()
            AppState.shared.isParakeetLoadedInRAM = false
            AppState.shared.refreshMemoryUsage()
        }
    }

    /// Unload from RAM and delete the cached ~600 MB Parakeet Ultra model directory from disk.
    public func removeDownloadedModel() {
        downloadTask?.cancel()
        downloadTask = nil
        warmLoadTask?.cancel()
        warmLoadTask = nil
        let choice = Self.activeChoice
        let cacheDir = Self.cacheDirectory(for: choice)
        let name = choice.shortName

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.worker.unload()
            try? FileManager.default.removeItem(at: cacheDir)
            let stillThere = Self.refreshDownloadedCache(for: choice)
            if Self.activeChoice == choice {
                AppState.shared.isParakeetDownloading = false
                AppState.shared.isParakeetInstalled = stillThere
                AppState.shared.isParakeetLoadedInRAM = false
                AppState.shared.parakeetStatusNote = ""
            }
            AppState.shared.appendLog("\(name) model removed from disk")
            AppState.shared.refreshMemoryUsage()
        }
    }

    /// Transcribe a 16 kHz mono Int16 speech clip on-device via Parakeet CoreML ANE,
    /// distinguishing `.emptySilence` (model ran and produced empty output after cleanup) from `.unavailable`.
    public func transcribeOutcome(
        pcm16k: [Int16],
        wakeWord: String,
        capturedViaWakeWord: Bool,
        memorySnippet: String? = nil,
        frontmostApp: String? = nil,
        windowTitle: String? = nil,
        extraTerms: [String] = []
    ) async -> TranscriptionOutcome {
        let choice = Self.activeChoice
        guard Self.isModelDownloaded(choice), pcm16k.count >= 3_200 else {
            return .unavailable
        }

        let clock = ContinuousClock()
        let start = clock.now
        let version = Self.asrVersion(for: choice)
        let vocab: [CustomVocabularyTerm]
        let vocabKey: String
        if version.isV3Family {
            vocab = Self.buildCustomVocabulary(
                wakeWord: wakeWord,
                memorySnippet: memorySnippet,
                frontmostApp: frontmostApp,
                windowTitle: windowTitle,
                extraTerms: extraTerms
            )
            vocabKey = vocab.map { term in
                let aliasPart = (term.aliases ?? []).joined(separator: ",")
                return "\(term.textLowercased):\(aliasPart)"
            }.joined(separator: "|")
        } else {
            vocab = []
            vocabKey = ""
        }

        do {
            // Convert PCM16 -> Float32 + AGC off @MainActor inside ParakeetModelWorker
            guard let raw = try await worker.transcribePCM16(
                pcm16k,
                version: version,
                vocabulary: vocab,
                vocabularyKey: vocabKey
            ) else {
                Self.setDownloadedCache(false, for: choice)
                return .unavailable
            }
            if Self.activeChoice == choice {
                AppState.shared.isParakeetLoadedInRAM = await worker.isLoaded(version: version)
            }
            let elapsed = start.duration(to: clock.now)
            let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
            let cleaned = CloudSTTClient.cleanCloudTranscript(
                raw,
                wakeWord: wakeWord,
                capturedViaWakeWord: capturedViaWakeWord
            )
            let low = cleaned.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
            guard !low.isEmpty else {
                return .emptySilence(latencyMs: ms)
            }
            return .text(cleaned, latencyMs: ms)
        } catch is CancellationError {
            return .unavailable
        } catch {
            AppState.shared.appendLog("Parakeet transcribe fallback: \(error.localizedDescription)")
            return .unavailable
        }
    }

    /// Transcribe a 16 kHz mono Int16 speech clip on-device via Parakeet Ultra CoreML ANE.
    /// Applies a tight curated decode-time custom vocabulary (wake word, apps, redacted memory names) by default.
    /// Returns `nil` if the model is not installed, returns empty silence, or fails.
    public func transcribe(
        pcm16k: [Int16],
        wakeWord: String,
        capturedViaWakeWord: Bool,
        memorySnippet: String? = nil,
        frontmostApp: String? = nil,
        windowTitle: String? = nil,
        extraTerms: [String] = []
    ) async -> (text: String, latencyMs: Int)? {
        if case .text(let cleaned, let ms) = await transcribeOutcome(
            pcm16k: pcm16k,
            wakeWord: wakeWord,
            capturedViaWakeWord: capturedViaWakeWord,
            memorySnippet: memorySnippet,
            frontmostApp: frontmostApp,
            windowTitle: windowTitle,
            extraTerms: extraTerms
        ) {
            return (cleaned, ms)
        }
        return nil
    }

    // MARK: - Curated Custom Vocabulary & Robust AGC Helpers (Tested)

    private nonisolated static let coreVocabularyTerms: [String] = [
        "Benson", "WhatsApp", "YouTube", "GitHub", "OpenAI", "Anthropic",
        "Claude", "ChatGPT", "Parakeet", "Earlybird", "Figma", "Notion", "Linear",
        "Spotify", "Slack", "Discord", "Telegram", "Vercel", "Ollama", "Obsidian",
        "Raycast", "Cursor", "Ghostty", "Safari", "Firefox", "LinkedIn", "Wikipedia"
    ]

    private nonisolated static let memoryStopwords: Set<String> = [
        "prefer", "always", "never", "remember", "using", "usually", "default", "please",
        "about", "after", "before", "their", "there", "these", "those", "where", "which",
        "while", "would", "could", "should", "monday", "tuesday", "wednesday", "thursday",
        "friday", "saturday", "sunday", "january", "february", "march", "april", "june",
        "july", "august", "september", "october", "november", "december", "today", "tomorrow",
        "redacted", "secret", "email", "phone", "browser", "desktop", "laptop", "window",
        "screen", "light", "dark", "mode", "mac", "macos", "apple", "user", "name", "work", "home"
    ]

    private nonisolated static let windowTitleStopwords: Set<String> = [
        "home", "inbox", "drafts", "sent", "settings", "preferences", "untitled", "document",
        "search", "results", "page", "pages", "index", "main", "master", "branch", "dashboard",
        "profile", "account", "login", "sign", "signup", "signin", "welcome", "overview",
        "notifications", "messages", "chats", "files", "folder", "downloads", "history",
        "bookmarks", "extensions", "library", "explore", "trending", "watch", "video",
        "videos", "music", "photos", "notes", "mail", "calendar", "window", "tabs", "new",
        "open", "edit", "view", "help", "file", "about", "privacy", "terms", "loading",
        "error", "private", "incognito", "browsing", "google", "brave", "chrome", "safari",
        "firefox", "cursor", "code", "visual", "studio", "terminal", "ghostty", "finder",
        "with", "from", "that", "this", "your", "have", "will", "what", "when", "where",
        "which", "their", "there", "these", "those", "into", "over", "under", "after", "before",
        "password", "passwords", "secret", "secrets", "token", "keychain", "passcode", "vault"
    ]

    /// Extracts up to `maxTerms` (default 10) sorted, deduplicated proper nouns and distinctive identifiers
    /// from an active window title. Redacts secrets first and skips stopwords, generic chrome, and short
    /// all-caps acronyms (<= 4 letters) so `vocabularyKey` stays compact and stable.
    public nonisolated static func extractWindowTitleTerms(
        from windowTitle: String?,
        maxTerms: Int = 10
    ) -> [String] {
        guard let rawTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTitle.isEmpty,
              maxTerms > 0 else {
            return []
        }
        let redacted = PrivacyRedactor.redactText(rawTitle)
        let cap = min(maxTerms, 16)
        var byLower: [String: String] = [:]

        let tokens = redacted.split { ch in
            !(ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == "'")
        }
        for tokSub in tokens {
            let trimmed = String(tokSub).trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
            guard trimmed.count <= 32 else { continue }
            let letters = trimmed.filter(\.isLetter)
            guard letters.count >= 4 else { continue }
            let isAllCaps = letters.allSatisfy(\.isUppercase)
            if isAllCaps && letters.count <= 4 { continue }

            let lower = trimmed.lowercased()
            if lower.contains("redacted") { continue }
            let hexCount = trimmed.filter { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }.count
            if trimmed.count >= 7 && hexCount == trimmed.count && trimmed.contains(where: \.isNumber) {
                continue
            }
            guard !memoryStopwords.contains(lower), !windowTitleStopwords.contains(lower) else { continue }

            let startsUpper = trimmed.first?.isUppercase == true
            let hasInternalUpper = trimmed.dropFirst().contains(where: \.isUppercase)
            let isCompoundIdent = (trimmed.contains("_") || trimmed.contains("-")) && letters.count >= 5
            guard startsUpper || hasInternalUpper || isCompoundIdent else { continue }

            if byLower[lower] == nil {
                byLower[lower] = trimmed
            }
        }

        return Array(
            byLower.values
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                .prefix(cap)
        )
    }

    /// Extracts a small, deduplicated list of distinctive terms (wake word, frontmost app, core apps,
    /// active window-title terms, and capitalized proper nouns from `memory.md`) suitable for greedy TDT biasing
    /// and cloud STT prompts. Avoids short all-caps acronyms (<= 4 letters) so greedy TDT never over-fires.
    public nonisolated static func extractVocabularyStrings(
        wakeWord: String,
        memorySnippet: String?,
        frontmostApp: String?,
        maxTerms: Int = 36,
        windowTitle: String? = nil,
        extraTerms: [String] = []
    ) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        let cap = max(1, min(maxTerms, 48))

        func isSafeTerm(_ raw: String, allowShortWake: Bool = false) -> Bool {
            let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            let letters = trimmed.filter(\.isLetter)
            guard letters.count >= (allowShortWake ? 3 : 4), trimmed.count <= 32 else { return false }
            let isAllCaps = !letters.isEmpty && letters.allSatisfy(\.isUppercase)
            if isAllCaps && letters.count <= 4 { return false }
            return true
        }

        func appendIfNew(_ raw: String, allowShortWake: Bool = false) {
            guard out.count < cap else { return }
            let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            guard isSafeTerm(trimmed, allowShortWake: allowShortWake) else { return }
            let key = trimmed.lowercased()
            guard !memoryStopwords.contains(key), seen.insert(key).inserted else { return }
            out.append(trimmed)
        }

        let cleanWake = wakeWord.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanWake.isEmpty {
            let titled = cleanWake.prefix(1).uppercased() + cleanWake.dropFirst()
            appendIfNew(titled, allowShortWake: true)
        }

        if let app = frontmostApp?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            appendIfNew(app)
        }

        // Pull up to 10 capitalized proper nouns / brand names from redacted personal memory
        if let snippet = memorySnippet, !snippet.isEmpty {
            var addedFromMemory = 0
            let tokens = snippet.split { !$0.isLetter && $0 != "'" && $0 != "-" }
            for tokSub in tokens {
                guard addedFromMemory < 10, out.count < cap else { break }
                let tok = String(tokSub)
                guard let first = tok.first, first.isUppercase else { continue }
                let before = out.count
                appendIfNew(tok)
                if out.count > before { addedFromMemory += 1 }
            }
        }

        // Pull up to 10 sorted, deduplicated proper nouns / identifiers from the active window title & callers
        let combinedWindowTerms = (extractWindowTitleTerms(from: windowTitle, maxTerms: 10) + extraTerms)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        var addedFromWindow = 0
        for term in combinedWindowTerms {
            guard addedFromWindow < 10, out.count < cap else { break }
            let before = out.count
            appendIfNew(term)
            if out.count > before { addedFromWindow += 1 }
        }

        for term in coreVocabularyTerms {
            appendIfNew(term)
        }
        return out
    }

    public nonisolated static func buildCustomVocabulary(
        wakeWord: String,
        memorySnippet: String?,
        frontmostApp: String?,
        maxTerms: Int = 36,
        windowTitle: String? = nil,
        extraTerms: [String] = []
    ) -> [CustomVocabularyTerm] {
        let strings = extractVocabularyStrings(
            wakeWord: wakeWord,
            memorySnippet: memorySnippet,
            frontmostApp: frontmostApp,
            maxTerms: maxTerms,
            windowTitle: windowTitle,
            extraTerms: extraTerms
        )
        let wakeLower = wakeWord.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return strings.map { term in
            if !wakeLower.isEmpty && term.lowercased() == wakeLower {
                let aliases = WakeAndSTTManager.wakeWordVariants(for: wakeWord)
                    .filter { $0.lowercased() != wakeLower && !$0.contains("'") && $0.count >= 4 }
                let limited = Array(aliases.prefix(4))
                return CustomVocabularyTerm(text: term, aliases: limited.isEmpty ? nil : limited)
            }
            return CustomVocabularyTerm(text: term)
        }
    }

    /// Smooth `tanh` soft-clipper above `0.85` so transient clicks/pops never hard-clip when AGC boosts quiet speech.
    public nonisolated static func softClip(_ x: Float) -> Float {
        let a = abs(x)
        let knee: Float = 0.85
        guard a > knee else { return x }
        let headroom: Float = 1.0 - knee
        return copysignf(knee + headroom * tanhf((a - knee) / headroom), x)
    }

    /// Computes AGC gain from the ~99.5th-percentile active magnitude instead of raw peak,
    /// so a single keyboard click or lip-smack never disables gain for a quiet utterance.
    public nonisolated static func computeRobustGain(
        activeRMS: Float,
        histogram: [Int],
        activeCount: Int,
        targetRMS: Float = 0.12,
        maxGain: Float = 12.0,
        targetCeiling: Float = 0.88
    ) -> Float {
        guard activeCount > 0, activeRMS > 0.0012, !histogram.isEmpty else {
            return 1.0
        }
        let bins = histogram.count
        let targetRank = max(1, Int((Double(activeCount) * 0.995).rounded(.up)))
        var cumulative = 0
        var p995: Float = 1.0
        for b in 0..<bins {
            cumulative += histogram[b]
            if cumulative >= targetRank {
                p995 = Float(b + 1) / Float(bins)
                break
            }
        }
        var robustSqSum: Double = 0
        var robustCount = 0
        for b in 0..<bins where histogram[b] > 0 {
            let mag = min(p995, (Float(b) + 0.5) / Float(bins))
            robustSqSum += Double(mag * mag) * Double(histogram[b])
            robustCount += histogram[b]
        }
        let effectiveRMS = robustCount > 0 ? Float(sqrt(robustSqSum / Double(robustCount))) : activeRMS
        guard effectiveRMS > 0.0012 && effectiveRMS < targetRMS else {
            return 1.0
        }
        let desiredGain = targetRMS / effectiveRMS
        let ceilingGain = targetCeiling / max(0.0015, p995)
        return max(1.0, min(maxGain, min(desiredGain, ceilingGain)))
    }

    /// Convert 16 kHz mono Int16 PCM into normalized `[-1, 1]` Float32 samples ready for Parakeet TDT:
    /// - Applies percentile-based Automatic Gain Normalization + soft clipping (target `-18 dBFS` RMS, max `+21.6 dB`)
    ///   so quiet / relaxed desk-distance speech reaches Parakeet cleanly even when a keyboard click spikes a sample!
    /// - Caps at 15.0s (`240_000` samples) so inference always runs in a single fast ANE pass.
    /// - Appends 100 ms trailing silence so the TDT decoder flushes final syllables cleanly.
    /// - Pads short utterances (< 1.15s) to `minSampleCount` so crisp commands ("open X") never hit `invalidAudioData`.
    public nonisolated static func pcm16ToFloat(
        _ samples: [Int16],
        minSampleCount: Int = 18_400,
        trailingSilenceSamples: Int = 1_600,
        maxSampleCount: Int = 240_000
    ) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let usableMax = max(1, maxSampleCount - max(0, trailingSilenceSamples))
        let slice: ArraySlice<Int16> = samples.count > usableMax
            ? samples[(samples.count - usableMax)...]
            : samples[...]

        let targetCount = min(maxSampleCount, max(minSampleCount, slice.count + max(0, trailingSilenceSamples)))
        var out = [Float](repeating: 0.0, count: targetCount)
        let count = slice.count
        var scale: Float = 1.0 / 32768.0
        var lo: Float = -1.0
        var hi: Float = 1.0
        var maxAbs: Float = 0

        out.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstPtr = dstBuf.baseAddress else { return }
            slice.withUnsafeBufferPointer { srcBuf in
                guard let srcPtr = srcBuf.baseAddress else { return }
                let n = vDSP_Length(count)
                vDSP_vflt16(srcPtr, 1, dstPtr, 1, n)
                vDSP_vsmul(dstPtr, 1, &scale, dstPtr, 1, n)
                vDSP_vclip(dstPtr, 1, &lo, &hi, dstPtr, 1, n)
                vDSP_maxmgv(dstPtr, 1, &maxAbs, n)
            }

            // Boost quiet speech cleanly to ~-18 dBFS (ignoring single-sample clicks; never amplifying dead silence)
            if maxAbs > 0.0015 {
                let bins = 1024
                var histogram = [Int](repeating: 0, count: bins)
                var activeSqSum: Double = 0
                var activeCount = 0
                for k in 0..<count {
                    let v = dstPtr[k]
                    let a = abs(v)
                    if a > 0.0015 {
                        activeSqSum += Double(v) * Double(v)
                        activeCount += 1
                        let b = min(bins - 1, Int(a * Float(bins)))
                        histogram[b] += 1
                    }
                }
                if activeCount > 0 {
                    let activeRMS = Float(sqrt(activeSqSum / Double(activeCount)))
                    let gain = computeRobustGain(
                        activeRMS: activeRMS,
                        histogram: histogram,
                        activeCount: activeCount
                    )
                    if gain > 1.02 {
                        for k in 0..<count {
                            dstPtr[k] = softClip(dstPtr[k] * gain)
                        }
                    }
                }
            }
        }

        return out
    }
}
