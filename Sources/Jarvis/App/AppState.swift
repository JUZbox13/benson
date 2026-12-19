import AppKit
import Combine
import Darwin
import Foundation
import os

public enum LLMProviderChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "auto"
    case anthropic = "anthropic"
    case openAI = "openai"
    case chatGPT = "chatgpt"
    case gemini = "gemini"
    case openRouter = "openrouter"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .anthropic: return "Anthropic"
        case .openAI: return "OpenAI"
        case .chatGPT: return "ChatGPT"
        case .gemini: return "Gemini"
        case .openRouter: return "OpenRouter"
        case .custom: return "Custom"
        }
    }
}

public enum JarvisPhase: String, Sendable, Equatable {
    case sleeping
    case listening
    case thinking
    case acting
    case confirming
    case error
}

/// On-screen Skydive-style drawing item rendered directly over the desktop.
public struct HUDDrawing: Identifiable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case circle
        case box
        case arrow
        case line
        case highlight
        case label
        case ripple
        case underline
    }

    public let id: UUID
    public let kind: Kind
    /// Global macOS screen coordinates (top-left origin).
    public let x: Double
    public let y: Double
    public let endX: Double?
    public let endY: Double?
    public let width: Double
    public let height: Double
    public let label: String?
    public let colorHex: String?
    public let persist: Bool

    public init(
        id: UUID = UUID(),
        kind: Kind,
        x: Double,
        y: Double,
        endX: Double? = nil,
        endY: Double? = nil,
        width: Double = 48,
        height: Double = 48,
        label: String? = nil,
        colorHex: String? = nil,
        persist: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.x = x
        self.y = y
        self.endX = endX
        self.endY = endY
        self.width = width
        self.height = height
        self.label = label
        self.colorHex = colorHex
        self.persist = persist
    }
}

public enum PushToTalkTrigger: String, CaseIterable, Identifiable, Codable, Sendable {
    case off = "off"
    case rightCmdOption = "rightCmdOption"
    case rightOption = "rightOption"
    case fnKey = "fnKey"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .rightCmdOption: return "Right ⌘+⌥"
        case .rightOption: return "Right ⌥"
        case .fnKey: return "Fn / Globe"
        }
    }
}

public enum PushToTalkMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case command = "command"
    case smartDictation = "smartDictation"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .command: return "Voice Command"
        case .smartDictation: return "Smart Dictation"
        }
    }
}

public enum NotchBarHotkey: String, CaseIterable, Identifiable, Codable, Sendable {
    case optionSpace = "optionSpace"
    case cmdShiftSpace = "cmdShiftSpace"
    case ctrlSpace = "ctrlSpace"
    case optionJ = "optionJ"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .optionSpace: return "Option + Space"
        case .cmdShiftSpace: return "Cmd + Shift + Space"
        case .ctrlSpace: return "Control + Space"
        case .optionJ: return "Option + J"
        }
    }
}

public enum AbortHotkey: String, CaseIterable, Identifiable, Codable, Sendable {
    case optionEsc = "optionEsc"
    case ctrlEsc = "ctrlEsc"
    case doubleEscOnly = "doubleEscOnly"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .optionEsc: return "Option + Esc / Esc×2"
        case .ctrlEsc: return "Control + Esc / Esc×2"
        case .doubleEscOnly: return "Esc×2 only"
        }
    }
}

public struct PendingConfirmation: Sendable, Equatable {
    public let summary: String
    public let reason: String
    public let commandPreview: String
    /// Optional global macOS top-left rect highlighted by the pulsing amber Pre-Flight Spotlight (C11a).
    public let targetRect: CGRect?
    public let allowSessionRemember: Bool

    public init(
        summary: String,
        reason: String,
        commandPreview: String,
        targetRect: CGRect? = nil,
        allowSessionRemember: Bool = true
    ) {
        self.summary = summary
        self.reason = reason
        self.commandPreview = commandPreview
        self.targetRect = targetRect
        self.allowSessionRemember = allowSessionRemember
    }
}

public struct PermissionStatus: Sendable, Equatable {
    public var microphone: Bool = false
    public var speechRecognition: Bool = false
    public var accessibility: Bool = false
    public var screenRecording: Bool = false
}

public struct TokenUsageStats: Codable, Sendable, Equatable {
    public var totalInputTokens: Int = 0
    public var totalCachedReadTokens: Int = 0
    public var totalOutputTokens: Int = 0
    public var totalEstimatedUSD: Double = 0

    public init(
        totalInputTokens: Int = 0,
        totalCachedReadTokens: Int = 0,
        totalOutputTokens: Int = 0,
        totalEstimatedUSD: Double = 0
    ) {
        self.totalInputTokens = totalInputTokens
        self.totalCachedReadTokens = totalCachedReadTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalEstimatedUSD = totalEstimatedUSD
    }

    public var cacheHitPercent: Int {
        let denom = totalInputTokens + totalCachedReadTokens
        guard denom > 0 else { return 0 }
        return Int((Double(totalCachedReadTokens) / Double(denom) * 100.0).rounded())
    }

    public var formattedCost: String {
        if totalEstimatedUSD < 0.001 && totalEstimatedUSD > 0 {
            return String(format: "$%.4f", totalEstimatedUSD)
        }
        return String(format: "$%.3f", totalEstimatedUSD)
    }
}

public struct DailyUsageBucket: Codable, Sendable, Equatable {
    public let dayKey: String
    public var stats: TokenUsageStats

    public init(dayKey: String, stats: TokenUsageStats) {
        self.dayKey = dayKey
        self.stats = stats
    }
}

/// Pure, privacy-safe rolling 30-day spend ledger (stores ONLY daily token/USD totals, zero prompts or transcripts).
public enum RollingUsageLedger {
    public static func dayKey(for date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 2026
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    public static func cutoffDayKey(now: Date = Date(), maxDays: Int = 30) -> String {
        let clamped = max(1, maxDays)
        let cutoff = Calendar.current.date(byAdding: .day, value: -(clamped - 1), to: now) ?? now
        return dayKey(for: cutoff)
    }

    public static func pruned(_ buckets: [DailyUsageBucket], now: Date = Date(), maxDays: Int = 30) -> [DailyUsageBucket] {
        let cutoff = cutoffDayKey(now: now, maxDays: maxDays)
        return buckets
            .filter { $0.dayKey >= cutoff }
            .sorted { $0.dayKey < $1.dayKey }
    }

    public static func record(
        into buckets: [DailyUsageBucket],
        inputTokens: Int,
        cachedReadTokens: Int,
        outputTokens: Int,
        estimatedUSD: Double,
        now: Date = Date(),
        maxDays: Int = 30
    ) -> [DailyUsageBucket] {
        var next = pruned(buckets, now: now, maxDays: maxDays)
        let today = dayKey(for: now)
        if let idx = next.firstIndex(where: { $0.dayKey == today }) {
            next[idx].stats.totalInputTokens += inputTokens
            next[idx].stats.totalCachedReadTokens += cachedReadTokens
            next[idx].stats.totalOutputTokens += outputTokens
            next[idx].stats.totalEstimatedUSD += estimatedUSD
        } else {
            next.append(DailyUsageBucket(
                dayKey: today,
                stats: TokenUsageStats(
                    totalInputTokens: inputTokens,
                    totalCachedReadTokens: cachedReadTokens,
                    totalOutputTokens: outputTokens,
                    totalEstimatedUSD: estimatedUSD
                )
            ))
        }
        return next
    }

    public static func aggregate(_ buckets: [DailyUsageBucket], now: Date = Date(), maxDays: Int = 30) -> TokenUsageStats {
        var total = TokenUsageStats()
        for bucket in pruned(buckets, now: now, maxDays: maxDays) {
            total.totalInputTokens += bucket.stats.totalInputTokens
            total.totalCachedReadTokens += bucket.stats.totalCachedReadTokens
            total.totalOutputTokens += bucket.stats.totalOutputTokens
            total.totalEstimatedUSD += bucket.stats.totalEstimatedUSD
        }
        return total
    }
}

/// Isolated high-frequency popover metrics (`micLevel`, `lastHeardPreview`, `memoryMB`) updated ONLY while
/// the menu-bar popover / Settings view is actually visible — eliminates 24/7 idle SwiftUI invalidations.
@MainActor
public final class PopoverMetricsState: ObservableObject {
    public static let shared = PopoverMetricsState()

    @Published public var micLevel: Float = 0
    @Published public var lastHeardPreview: String = ""
    @Published public var memoryMB: Int = 0

    private nonisolated static let visibilityLock = OSAllocatedUnfairLock(initialState: false)
    private nonisolated static let popoverFrameLock = OSAllocatedUnfairLock<CGRect?>(initialState: nil)
    private var visibleRefCount: Int = 0
    private var bufferedHeardPreview: String = ""

    /// Callback wired by `JarvisAppDelegate` to dismiss the Settings popover and yield focus back to the user's app.
    public var onRequestCloseSettingsPopover: (() -> Void)?
    /// Callback wired by `JarvisAppDelegate` to open the Settings popover (e.g. from a reply-card "Add Key" chip).
    public var onRequestOpenSettingsPopover: (() -> Void)?

    private init() {}

    /// Thread-safe ~4 ns visibility check for the real-time CoreAudio input tap thread (avoids idle `@MainActor` tasks).
    public nonisolated static var isVisibleForAudioTap: Bool {
        visibilityLock.withLock { $0 }
    }

    /// Thread-safe ~6 ns geometric check for Accessibility hit-testing: returns `true` ONLY when Benson's Settings
    /// popover is genuinely open AND `point` falls inside it (or frame is not yet known).
    public nonisolated static func isPointInsideOpenSettingsPopover(_ point: CGPoint, padding: CGFloat = 12) -> Bool {
        guard visibilityLock.withLock({ $0 }) else { return false }
        guard let rect = popoverFrameLock.withLock({ $0 }) else { return true }
        return rect.insetBy(dx: -padding, dy: -padding).contains(point)
    }

    public var isVisible: Bool {
        visibleRefCount > 0
    }

    public var currentHeardPreview: String {
        bufferedHeardPreview
    }

    /// Authoritative popover open/close state update (immune to SwiftUI `.onDisappear` non-firing on reused NSPopover views).
    public func setPopoverVisible(_ visible: Bool, cgFrame: CGRect? = nil) {
        visibleRefCount = visible ? 1 : 0
        Self.visibilityLock.withLock { $0 = visible }
        Self.popoverFrameLock.withLock { $0 = visible ? cgFrame : nil }
        if visible {
            if lastHeardPreview != bufferedHeardPreview {
                lastHeardPreview = bufferedHeardPreview
            }
        } else if micLevel != 0 {
            micLevel = 0
        }
    }

    public func retainVisibility() {
        visibleRefCount += 1
        Self.visibilityLock.withLock { $0 = true }
        if lastHeardPreview != bufferedHeardPreview {
            lastHeardPreview = bufferedHeardPreview
        }
    }

    public func releaseVisibility() {
        visibleRefCount = max(0, visibleRefCount - 1)
        if visibleRefCount == 0 {
            Self.visibilityLock.withLock { $0 = false }
            Self.popoverFrameLock.withLock { $0 = nil }
            if micLevel != 0 {
                micLevel = 0
            }
        }
    }

    public func updateMicLevelIfVisible(_ level: Float) {
        guard isVisible else { return }
        if abs(micLevel - level) > 0.002 || (level == 0 && micLevel != 0) {
            micLevel = level
        }
    }

    public func updateHeardPreviewIfVisible(_ preview: String) {
        bufferedHeardPreview = preview
        guard isVisible else { return }
        if lastHeardPreview != preview {
            lastHeardPreview = preview
        }
    }
}

/// Isolated high-frequency cursor overlay state so 60 Hz cursor glides redraw ONLY the tiny cursor layer,
/// never invalidating `AppState` (SettingsView, StatusPill, HUD drawings, or reply pills).
@MainActor
public final class CursorOverlayState: ObservableObject {
    public static let shared = CursorOverlayState()

    @Published public var agentCursorPoint: CGPoint? = nil
    @Published public var agentCursorClickTick: Int = 0

    private init() {}
}

/// Isolated ~20 Hz listening voice-level state so orb audio reactivity redraws ONLY the tiny orb subview
/// while `phase == .listening` (0% idle cost when sleeping, thinking, or acting).
@MainActor
public final class VoiceMeterState: ObservableObject {
    public static let shared = VoiceMeterState()

    @Published public var level: Float = 0

    private init() {}

    public func update(_ raw: Float) {
        let clamped: Float = raw.isFinite ? min(1, max(0, raw)) : 0
        if abs(level - clamped) > 0.002 || (clamped == 0 && level != 0) || (clamped == 1 && level != 1) {
            level = clamped
        }
    }
}

@MainActor
public final class AppState: ObservableObject {
    public static let shared = AppState()

    // Live runtime state
    @Published public var phase: JarvisPhase = .sleeping
    @Published public var isSessionAwake: Bool = false
    @Published public var isWakeListeningEnabled: Bool = true

    /// Backwards-compatible accessors routed to isolated `PopoverMetricsState` (zero `AppState` invalidations!).
    public var lastHeardPreview: String {
        get { PopoverMetricsState.shared.currentHeardPreview }
        set { PopoverMetricsState.shared.updateHeardPreviewIfVisible(newValue) }
    }
    public var micLevel: Float {
        get { PopoverMetricsState.shared.micLevel }
        set { PopoverMetricsState.shared.updateMicLevelIfVisible(newValue) }
    }

    /// Shown ONLY when Jarvis asks a clarifying question, answers a factual question, explains a drawing, or hits an error.
    @Published public var replyText: String? = nil
    /// Optional global macOS top-left coordinate to anchor the reply card beside a drawing or target.
    @Published public var replyAnchorPoint: CGPoint? = nil
    /// Optional global macOS top-left rect (focused input, modal, or last target) the unanchored reply card should avoid covering.
    @Published public var replyAvoidRect: CGRect? = nil
    /// True when the screen region behind the reply card is dark (inverts to crisp white card with black text).
    @Published public var replyUseLightSurface: Bool = false
    /// True while `replyText` is actively receiving live SSE deltas (prevents resetting the typewriter reveal).
    @Published public var isReplyStreaming: Bool = false
    /// Optional compact single-action button shown inside the reply card (e.g. "Show", "Focus", "Add Key").
    @Published public var replyActionLabel: String? = nil
    public var replyAction: (@MainActor () -> Void)? = nil
    /// RAM-only copy of the most recent reply for quick recall/copy from the menu bar (never written to disk).
    @Published public var lastReplyText: String? = nil
    @Published public var drawings: [HUDDrawing] = []
    private var drawingsOwnerPID: pid_t? = nil

    /// Backwards-compatible accessors routed to isolated `CursorOverlayState` (60 Hz glides never invalidate `AppState`!).
    public var agentCursorPoint: CGPoint? {
        get { CursorOverlayState.shared.agentCursorPoint }
        set { CursorOverlayState.shared.agentCursorPoint = newValue }
    }
    public var agentCursorClickTick: Int {
        get { CursorOverlayState.shared.agentCursorClickTick }
        set { CursorOverlayState.shared.agentCursorClickTick = newValue }
    }

    @Published public var pendingConfirmation: PendingConfirmation?
    /// C16a: Deterministic single-line status narration shown inside the top pill (0 extra tokens).
    @Published public var liveStatusText: String = ""
    /// Brief (~1 s) emerald stroke flash on the status pill acknowledging a live steering note.
    @Published public var steeringNotedFlash: Bool = false
    /// C13: Compact clickable Mini-PiP preview of background CDP browser actions.
    @Published public var backgroundPiPThumbnail: Data? = nil
    @Published public var backgroundPiPTabID: String? = nil
    @Published public var backgroundPiPTabTitle: String = ""
    /// C11b: Brief 4s `↩ Undo` chip shown right after completing reversible actions.
    @Published public var canUndoLastTask: Bool = false
    @Published public var lastTaskUndoSummary: String = ""
    @Published public var undoChipDuration: Double = 4.2
    @Published public var undoChipStartedAt: Date? = nil
    @Published public var isUndoHoverPaused: Bool = false
    /// C15: Active zero-token local screen watcher summary (nil when none active).
    @Published public var activeWatcherSummary: String? = nil
    /// Voice screen recording state + optional countdown seconds.
    @Published public var isScreenRecording: Bool = false
    @Published public var screenRecordingCountdown: Int? = nil
    @Published public var recentLog: [String] = []
    @Published public var permissions = PermissionStatus()

    public var memoryMB: Int {
        get { PopoverMetricsState.shared.memoryMB }
        set { PopoverMetricsState.shared.memoryMB = newValue }
    }
    @Published public var lastLatencyMs: Int = 0
    @Published public var sessionTurnCount: Int = 0
    @Published public var usageStats = TokenUsageStats()
    @Published public var monthlyUsageStats = TokenUsageStats()
    @Published public var lastRedactionCount: Int = 0
    @Published public var jevCallsCount: Int = 0
    @Published public var geminiDecisionCallsCount: Int = 0
    @Published public var isParakeetInstalled: Bool = false
    @Published public var isParakeetDownloading: Bool = false
    @Published public var isParakeetLoadedInRAM: Bool = false
    @Published public var parakeetStatusNote: String = ""
    @Published public var isEarlybirdAvailable: Bool = false
    @Published public var isEarlybirdLoadedInRAM: Bool = false
    @Published public var isSileroVADInstalled: Bool = false
    @Published public var isSileroVADLoaded: Bool = false
    @Published public var isSileroVADDownloading: Bool = false
    @Published public var isSmartTurnInstalled: Bool = false
    @Published public var isSmartTurnLoaded: Bool = false
    @Published public var isSmartTurnDownloading: Bool = false
    @Published public var smartTurnStatusNote: String = ""
    @Published public var isSpeakerModelInstalled: Bool = false
    @Published public var isSpeakerEnrolled: Bool = false
    @Published public var isSpeakerDownloading: Bool = false
    @Published public var speakerStatusNote: String = ""
    @Published public var speakerEnrollProgress: Int = 0
    @Published public var isSpeakerEnrollingPhrase: Bool = false
    @Published public var isEnhancerModelInstalled: Bool = false
    @Published public var isEnhancerDownloading: Bool = false
    @Published public var enhancerStatusNote: String = ""
    /// Newer stable GitHub release tag (e.g. "v0.6") when available; nil when up to date or unchecked.
    @Published public var availableUpdateTag: String? = nil

    // Persisted preferences (non-secret)
    @Published public var providerChoice: LLMProviderChoice {
        didSet { UserDefaults.standard.set(providerChoice.rawValue, forKey: "jarvis.providerChoice") }
    }
    @Published public var reasoningEffort: ReasoningEffortLevel {
        didSet { UserDefaults.standard.set(reasoningEffort.rawValue, forKey: "jarvis.reasoningEffort") }
    }
    @Published public var wakeWord: String {
        didSet { UserDefaults.standard.set(wakeWord, forKey: "jarvis.wakeWord") }
    }
    @Published public var enableChimes: Bool {
        didSet { UserDefaults.standard.set(enableChimes, forKey: "jarvis.enableChimes") }
    }
    /// Optional local Darian voice replies (Off / Pico / Nano / Clear — 0 MB RAM when Off or idle).
    @Published public var voiceReplyChoice: DarianVoiceChoice {
        didSet {
            UserDefaults.standard.set(voiceReplyChoice.rawValue, forKey: "jarvis.voiceReplyChoice")
            if voiceReplyChoice == .off {
                DarianTTSPlayer.shared.stop()
            }
        }
    }
    /// Speech-to-text mode: Apple on-device (default), optional CoreML ANE Parakeet Ultra, or OpenAI gpt-4o-mini-transcribe.
    @Published public var sttMode: STTProviderMode {
        didSet { UserDefaults.standard.set(sttMode.rawValue, forKey: "jarvis.sttMode") }
    }
    @Published public var parakeetModelChoice: ParakeetModelChoice {
        didSet { UserDefaults.standard.set(parakeetModelChoice.rawValue, forKey: "jarvis.parakeetModelChoice") }
    }
    @Published public var screenshotHistoryTurns: Int {
        didSet { UserDefaults.standard.set(screenshotHistoryTurns, forKey: "jarvis.screenshotHistoryTurns") }
    }
    /// Optional active-window capture mode (faster + ~40% cheaper vision tokens; off = full screen for max context).
    @Published public var preferActiveWindowCrop: Bool {
        didSet { UserDefaults.standard.set(preferActiveWindowCrop, forKey: "jarvis.preferActiveWindowCrop") }
    }
    /// Background Mode: prefer non-hijacking Accessibility / AppleScript / CDP actions and snap cursor back if a raw click is unavoidable.
    @Published public var backgroundModeEnabled: Bool {
        didSet { UserDefaults.standard.set(backgroundModeEnabled, forKey: "jarvis.backgroundMode") }
    }
    /// Local Privacy Shield: excludes blocked apps at compositor level + locally redacts keys, cards & password boxes before upload.
    @Published public var enablePrivacyShield: Bool {
        didSet { UserDefaults.standard.set(enablePrivacyShield, forKey: "jarvis.enablePrivacyShield") }
    }
    @Published public var excludedPrivacyApps: String {
        didSet { UserDefaults.standard.set(excludedPrivacyApps, forKey: "jarvis.excludedPrivacyApps") }
    }
    @Published public var enableShellAndAppleScript: Bool {
        didSet { UserDefaults.standard.set(enableShellAndAppleScript, forKey: "jarvis.enableShell") }
    }
    @Published public var enableBrowserCDP: Bool {
        didSet { UserDefaults.standard.set(enableBrowserCDP, forKey: "jarvis.enableCDP") }
    }
    @Published public var cdpPort: Int {
        didSet { UserDefaults.standard.set(cdpPort, forKey: "jarvis.cdpPort") }
    }
    @Published public var requireVoiceConfirmation: Bool {
        didSet { UserDefaults.standard.set(requireVoiceConfirmation, forKey: "jarvis.confirmDestructive") }
    }
    /// C1: CoreML neural Silero VAD (default ON with automatic silent fallback to local RMS VAD if weights not cached).
    @Published public var useSileroVAD: Bool {
        didSet { UserDefaults.standard.set(useSileroVAD, forKey: "jarvis.useSileroVAD") }
    }
    /// Optional CoreML Smart Turn v3.2 prosodic end-of-turn detector (strictly OFF by default, ~16 MB opt-in download).
    @Published public var useSmartTurn: Bool {
        didSet { UserDefaults.standard.set(useSmartTurn, forKey: "jarvis.useSmartTurn") }
    }
    /// Opt-in escalation to deep models (Sonnet 5.5 / Sol) on hard or stuck turns (default OFF: fast-only).
    @Published public var useDeepEscalation: Bool {
        didSet { UserDefaults.standard.set(useDeepEscalation, forKey: "jarvis.useDeepEscalation") }
    }
    /// Tracks whether the user has finished the first-run setup / voice-pack window.
    @Published public var hasCompletedOnboarding: Bool {
        didSet { UserDefaults.standard.set(hasCompletedOnboarding, forKey: "jarvis.hasCompletedOnboarding") }
    }
    /// Opt-in speculative buffered LLM stream overlapped with open-mic triage (default OFF).
    @Published public var useSpeculativeTriageOverlap: Bool {
        didSet { UserDefaults.standard.set(useSpeculativeTriageOverlap, forKey: "jarvis.useSpeculativeTriageOverlap") }
    }
    /// Opt-in OpenAI Responses API Fast Mode (`service_tier: "fast"`, ~2x token cost; default OFF).
    @Published public var useOpenAIFastMode: Bool {
        didSet { UserDefaults.standard.set(useOpenAIFastMode, forKey: "jarvis.useOpenAIFastMode") }
    }
    /// Opt-in OpenAI Responses API persistent WebSocket mode with `store: false` (default OFF; auto-falls back to REST).
    @Published public var useOpenAIWebSocket: Bool {
        didSet { UserDefaults.standard.set(useOpenAIWebSocket, forKey: "jarvis.useOpenAIWebSocket") }
    }
    /// Opt-in on-device CoreML `wespeaker_v2` speaker verification (macOS 15+, default OFF).
    @Published public var useSpeakerVerification: Bool {
        didSet { UserDefaults.standard.set(useSpeakerVerification, forKey: "jarvis.useSpeakerVerification") }
    }
    /// Opt-in on-device CoreML `LocalVQE` acoustic echo cancellation via Core Audio Process Tap (macOS 14.2+, default OFF).
    @Published public var useSpeechEnhancement: Bool {
        didSet { UserDefaults.standard.set(useSpeechEnhancement, forKey: "jarvis.useSpeechEnhancement") }
    }
    /// C8: Hold-to-Talk push-to-talk trigger (strictly OFF by default so existing Right Option scripts are untouched).
    @Published public var pushToTalkTrigger: PushToTalkTrigger {
        didSet { UserDefaults.standard.set(pushToTalkTrigger.rawValue, forKey: "jarvis.pushToTalkTrigger") }
    }
    @Published public var pushToTalkMode: PushToTalkMode {
        didSet { UserDefaults.standard.set(pushToTalkMode.rawValue, forKey: "jarvis.pushToTalkMode") }
    }
    /// C9: Opt-in on-device RAM-only system audio ear (default OFF; never written to disk, never auto-sent).
    @Published public var enableSystemAudioEar: Bool {
        didSet { UserDefaults.standard.set(enableSystemAudioEar, forKey: "jarvis.enableSystemAudioEar") }
    }
    @Published public var systemAudioBufferSeconds: Int {
        didSet { UserDefaults.standard.set(systemAudioBufferSeconds, forKey: "jarvis.systemAudioBufferSeconds") }
    }
    /// C17a: Hide Jarvis status pill & HUD overlay from Zoom/Meet/Discord screen shares (`sharingType = .none`).
    @Published public var stealthOnScreenShare: Bool {
        didSet { UserDefaults.standard.set(stealthOnScreenShare, forKey: "jarvis.stealthOnScreenShare") }
    }
    /// C17b: Configurable Notch Command Bar & Emergency Abort hotkeys.
    @Published public var notchBarHotkey: NotchBarHotkey {
        didSet { UserDefaults.standard.set(notchBarHotkey.rawValue, forKey: "jarvis.notchBarHotkey") }
    }
    @Published public var abortHotkey: AbortHotkey {
        didSet { UserDefaults.standard.set(abortHotkey.rawValue, forKey: "jarvis.abortHotkey") }
    }
    /// C17d: Optional hardware VoiceProcessingIO AEC barge-in during Darian TTS playback (default OFF).
    @Published public var enableTTSBargeIn: Bool {
        didSet { UserDefaults.standard.set(enableTTSBargeIn, forKey: "jarvis.enableTTSBargeIn") }
    }
    /// Allow safe 1-turn reasoning effort bump (.lowest/.low -> .medium) when repetition breaker fires (default ON).
    @Published public var autoEffortBump: Bool {
        didSet { UserDefaults.standard.set(autoEffortBump, forKey: "jarvis.autoEffortBump") }
    }

    // Verified Dec 2026 model IDs + Custom OpenAI-compatible provider (OpenRouter, Gemini, Groq, Ollama/MLX)
    @Published public var openAIFastModel: String {
        didSet { UserDefaults.standard.set(openAIFastModel, forKey: "jarvis.openai.fast") }
    }
    @Published public var openAIVisionModel: String {
        didSet { UserDefaults.standard.set(openAIVisionModel, forKey: "jarvis.openai.vision") }
    }
    @Published public var openAIDeepModel: String {
        didSet { UserDefaults.standard.set(openAIDeepModel, forKey: "jarvis.openai.deep") }
    }
    @Published public var anthropicFastModel: String {
        didSet { UserDefaults.standard.set(anthropicFastModel, forKey: "jarvis.anthropic.fast") }
    }
    @Published public var anthropicDeepModel: String {
        didSet { UserDefaults.standard.set(anthropicDeepModel, forKey: "jarvis.anthropic.deep") }
    }
    @Published public var openRouterModelID: String {
        didSet { UserDefaults.standard.set(openRouterModelID, forKey: "jarvis.openRouter.modelID") }
    }
    @Published public var geminiModelID: String {
        didSet { UserDefaults.standard.set(geminiModelID, forKey: "jarvis.gemini.modelID") }
    }
    @Published public var chatGPTModelID: String {
        didSet { UserDefaults.standard.set(chatGPTModelID, forKey: "jarvis.chatgpt.modelID") }
    }
    @Published public var customBaseURL: String {
        didSet { UserDefaults.standard.set(customBaseURL, forKey: "jarvis.custom.baseURL") }
    }
    @Published public var customModelID: String {
        didSet { UserDefaults.standard.set(customModelID, forKey: "jarvis.custom.modelID") }
    }
    @Published public var customCoordinateSpace: ModelCoordinateSpace {
        didSet { UserDefaults.standard.set(customCoordinateSpace.rawValue, forKey: "jarvis.custom.coordinateSpace") }
    }

    // Keychain presence flags (actual secrets stay strictly in Keychain)
    @Published public var hasOpenAIKey: Bool = false
    @Published public var hasAnthropicKey: Bool = false
    @Published public var hasCustomKey: Bool = false
    @Published public var hasOpenRouterKey: Bool = false
    @Published public var hasGeminiKey: Bool = false
    /// Signed in with ChatGPT and plan usage granted.
    @Published public var chatGPTSignedIn: Bool = false
    @Published public var chatGPTAccountLabel: String = ""
    @Published public var chatGPTPlanEnabled: Bool = false
    @Published public var hasJevKey: Bool = false
    @Published public var hasGeminiDecisionKey: Bool = false
    @Published public var hasGroqKey: Bool = false

    private var replyHideTask: Task<Void, Never>?
    private var drawingFadeTask: Task<Void, Never>?
    private var cursorHideTask: Task<Void, Never>?
    private var undoChipHideTask: Task<Void, Never>?
    private var undoChipRemainingSeconds: Double = 4.2
    private var steeringNotedTask: Task<Void, Never>?
    private var logFlushTask: Task<Void, Never>?
    private var hasPendingLogFlush: Bool = false
    private var monthlyUsageBuckets: [DailyUsageBucket] = []
    private static let monthlyUsageKey = "jarvis.monthlyUsageBuckets"

    private init() {
        let defaults = UserDefaults.standard
        let savedProvider = LLMProviderChoice(rawValue: defaults.string(forKey: "jarvis.providerChoice") ?? "")
        self.providerChoice = (savedProvider == nil || savedProvider == .auto) ? .anthropic : savedProvider!
        self.reasoningEffort = ReasoningEffortLevel(rawValue: defaults.string(forKey: "jarvis.reasoningEffort") ?? "") ?? .lowest
        self.wakeWord = defaults.string(forKey: "jarvis.wakeWord") ?? "benson"
        self.enableChimes = defaults.object(forKey: "jarvis.enableChimes") as? Bool ?? true
        self.voiceReplyChoice = DarianVoiceChoice(rawValue: defaults.string(forKey: "jarvis.voiceReplyChoice") ?? "") ?? .off
        let earlybirdAvail = EarlybirdLocalSTT.isAvailableOnDisk()
        self.isEarlybirdAvailable = earlybirdAvail
        let savedSTT = STTProviderMode(rawValue: defaults.string(forKey: "jarvis.sttMode") ?? "")
        self.sttMode = savedSTT ?? (earlybirdAvail ? .earlybird : .appleLocal)
        let savedShots = defaults.integer(forKey: "jarvis.screenshotHistoryTurns")
        self.screenshotHistoryTurns = savedShots >= 1 ? min(savedShots, 10) : 3
        self.preferActiveWindowCrop = defaults.object(forKey: "jarvis.preferActiveWindowCrop") as? Bool ?? false
        self.backgroundModeEnabled = defaults.object(forKey: "jarvis.backgroundMode") as? Bool ?? false
        self.enablePrivacyShield = defaults.object(forKey: "jarvis.enablePrivacyShield") as? Bool ?? true
        self.excludedPrivacyApps = defaults.string(forKey: "jarvis.excludedPrivacyApps") ?? "1Password, Passwords, Keychain Access, Bitwarden, Signal"
        self.enableShellAndAppleScript = defaults.object(forKey: "jarvis.enableShell") as? Bool ?? true
        // Default CDP off (opt-in) so open browser tab titles/URLs aren't polled automatically unless requested.
        self.enableBrowserCDP = defaults.object(forKey: "jarvis.enableCDP") as? Bool ?? false
        let savedPort = defaults.integer(forKey: "jarvis.cdpPort")
        self.cdpPort = savedPort > 0 ? savedPort : 9222
        self.requireVoiceConfirmation = defaults.object(forKey: "jarvis.confirmDestructive") as? Bool ?? true
        self.useSileroVAD = defaults.object(forKey: "jarvis.useSileroVAD") as? Bool ?? true
        self.useSmartTurn = defaults.object(forKey: "jarvis.useSmartTurn") as? Bool ?? false
        self.hasCompletedOnboarding = defaults.object(forKey: "jarvis.hasCompletedOnboarding") as? Bool ?? false
        self.useDeepEscalation = defaults.object(forKey: "jarvis.useDeepEscalation") as? Bool ?? false
        self.useSpeculativeTriageOverlap = defaults.object(forKey: "jarvis.useSpeculativeTriageOverlap") as? Bool ?? false
        self.useOpenAIFastMode = defaults.object(forKey: "jarvis.useOpenAIFastMode") as? Bool ?? false
        self.useOpenAIWebSocket = defaults.object(forKey: "jarvis.useOpenAIWebSocket") as? Bool ?? false
        self.useSpeakerVerification = defaults.object(forKey: "jarvis.useSpeakerVerification") as? Bool ?? false
        self.useSpeechEnhancement = defaults.object(forKey: "jarvis.useSpeechEnhancement") as? Bool ?? false
        self.pushToTalkTrigger = PushToTalkTrigger(rawValue: defaults.string(forKey: "jarvis.pushToTalkTrigger") ?? "") ?? .off
        self.pushToTalkMode = PushToTalkMode(rawValue: defaults.string(forKey: "jarvis.pushToTalkMode") ?? "") ?? .command
        self.enableSystemAudioEar = defaults.object(forKey: "jarvis.enableSystemAudioEar") as? Bool ?? false
        let savedAudioBuf = defaults.integer(forKey: "jarvis.systemAudioBufferSeconds")
        self.systemAudioBufferSeconds = [30, 60, 90, 120, 180].contains(savedAudioBuf) ? savedAudioBuf : 90
        self.stealthOnScreenShare = defaults.object(forKey: "jarvis.stealthOnScreenShare") as? Bool ?? false
        self.notchBarHotkey = NotchBarHotkey(rawValue: defaults.string(forKey: "jarvis.notchBarHotkey") ?? "") ?? .optionSpace
        self.abortHotkey = AbortHotkey(rawValue: defaults.string(forKey: "jarvis.abortHotkey") ?? "") ?? .optionEsc
        self.enableTTSBargeIn = defaults.object(forKey: "jarvis.enableTTSBargeIn") as? Bool ?? false
        self.autoEffortBump = defaults.object(forKey: "jarvis.autoEffortBump") as? Bool ?? true

        self.openAIFastModel = "gpt-6-luna"
        self.openAIVisionModel = "gpt-6-luna"
        self.openAIDeepModel = "gpt-6-luna"
        self.anthropicFastModel = "claude-haiku-5-5"
        self.anthropicDeepModel = "claude-haiku-5-5"
        self.openRouterModelID = defaults.string(forKey: "jarvis.openRouter.modelID") ?? OpenRouterCatalog.defaultModel
        self.geminiModelID = defaults.string(forKey: "jarvis.gemini.modelID") ?? GeminiCatalog.defaultModel
        self.chatGPTModelID = defaults.string(forKey: "jarvis.chatgpt.modelID") ?? "gpt-6-luna"
        self.customBaseURL = defaults.string(forKey: "jarvis.custom.baseURL") ?? "https://openrouter.ai/api/v1"
        self.customModelID = defaults.string(forKey: "jarvis.custom.modelID") ?? "anthropic/claude-haiku-5-5"
        self.customCoordinateSpace = ModelCoordinateSpace(rawValue: defaults.string(forKey: "jarvis.custom.coordinateSpace") ?? "") ?? .auto

        let hasV2 = ParakeetLocalSTT.isModelDownloaded(.englishV2)
        let hasUltra = ParakeetLocalSTT.isModelDownloaded(.multilingualUltra)
        let resolvedParakeet = ParakeetLocalSTT.resolveDefaultChoice(
            savedRaw: defaults.string(forKey: "jarvis.parakeetModelChoice"),
            hasV2Cached: hasV2,
            hasUltraCached: hasUltra,
            preferredLanguage: Locale.preferredLanguages.first
        )
        ParakeetLocalSTT.setActiveChoice(resolvedParakeet)
        self.parakeetModelChoice = resolvedParakeet

        refreshKeychainStatus()
        NotificationCenter.default.addObserver(
            forName: .bensonChatGPTSessionChanged,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { AppState.shared.refreshKeychainStatus() }
        }
        self.isParakeetInstalled = ParakeetLocalSTT.isModelDownloaded(resolvedParakeet)
        self.isSileroVADInstalled = SileroVADController.isModelCachedOnDisk()
        self.isSmartTurnInstalled = SmartTurnController.isModelCachedOnDisk()
        self.isSpeakerModelInstalled = SpeakerVerifierController.isModelCachedOnDisk()
        self.isSpeakerEnrolled = SpeakerVerifierController.shared.isEnrolled
        self.isEnhancerModelInstalled = SpeechEnhancerController.isModelCachedOnDisk()
        if let raw = defaults.data(forKey: Self.monthlyUsageKey),
           let decoded = try? JSONDecoder().decode([DailyUsageBucket].self, from: raw) {
            let pruned = RollingUsageLedger.pruned(decoded)
            self.monthlyUsageBuckets = pruned
            self.monthlyUsageStats = RollingUsageLedger.aggregate(pruned)
        }
    }

    public func excludedAppNameSet() -> Set<String> {
        Set(
            excludedPrivacyApps
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
    }

    public func excludedAppNamesList() -> [String] {
        excludedPrivacyApps
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public func addExcludedApp(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = excludedAppNamesList()
        if !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            list.append(trimmed)
            excludedPrivacyApps = list.joined(separator: ", ")
        }
    }

    public func removeExcludedApp(_ name: String) {
        let list = excludedAppNamesList().filter { $0.caseInsensitiveCompare(name) != .orderedSame }
        excludedPrivacyApps = list.joined(separator: ", ")
    }

    public func refreshKeychainStatus() {
        hasOpenAIKey = KeychainStore.exists(.openAI)
        hasAnthropicKey = KeychainStore.exists(.anthropic)
        hasCustomKey = KeychainStore.exists(.custom)
        hasOpenRouterKey = KeychainStore.exists(.openRouter)
        hasGeminiKey = KeychainStore.exists(.gemini)
        let chatGPT = ChatGPTAuth.loadSession()
        chatGPTSignedIn = chatGPT != nil
        chatGPTAccountLabel = chatGPT?.displayLabel ?? ""
        chatGPTPlanEnabled = chatGPT?.planUsageEnabled ?? false
        hasJevKey = KeychainStore.exists(.jev)
        hasGeminiDecisionKey = KeychainStore.exists(.geminiDecision)
        hasGroqKey = KeychainStore.exists(.groq)
    }

    public func recordUsage(inputTokens: Int, cachedReadTokens: Int, outputTokens: Int, estimatedUSD: Double) {
        usageStats.totalInputTokens += inputTokens
        usageStats.totalCachedReadTokens += cachedReadTokens
        usageStats.totalOutputTokens += outputTokens
        usageStats.totalEstimatedUSD += estimatedUSD

        monthlyUsageBuckets = RollingUsageLedger.record(
            into: monthlyUsageBuckets,
            inputTokens: inputTokens,
            cachedReadTokens: cachedReadTokens,
            outputTokens: outputTokens,
            estimatedUSD: estimatedUSD
        )
        monthlyUsageStats = RollingUsageLedger.aggregate(monthlyUsageBuckets)
        if let encoded = try? JSONEncoder().encode(monthlyUsageBuckets) {
            UserDefaults.standard.set(encoded, forKey: Self.monthlyUsageKey)
        }
    }

    public func resetMonthlyUsage() {
        monthlyUsageBuckets.removeAll()
        monthlyUsageStats = TokenUsageStats()
        UserDefaults.standard.removeObject(forKey: Self.monthlyUsageKey)
    }

    private static let logWriteQueue = DispatchQueue(label: "com.kenveroworks.benson.eventlog", qos: .utility)

    private nonisolated static func writeLogSnapshotToDisk(_ snapshot: String) {
        let fm = FileManager.default
        let logDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Benson", isDirectory: true)
        try? fm.createDirectory(at: logDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logDir.path)

        let logURL = logDir.appendingPathComponent("events.log")
        let tempURL = logDir.appendingPathComponent(".events-\(UUID().uuidString).tmp")
        let data = Data(snapshot.utf8)

        // Create strictly 0600 file atomically via POSIX O_EXCL | O_NOFOLLOW (zero 0644 TOCTOU window).
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            data.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    _ = Darwin.write(fd, base, rawBuf.count)
                }
            }
            _ = Darwin.close(fd)
            _ = Darwin.rename(tempURL.path, logURL.path)
        }
    }

    public func appendLog(_ entry: String) {
        let safeEntry = PrivacyRedactor.redactText(entry)
        let ts = Self.timeFormatter.string(from: Date())
        recentLog.append("[\(ts)] \(safeEntry)")
        if recentLog.count > 80 {
            recentLog.removeFirst(recentLog.count - 80)
        }
        hasPendingLogFlush = true
        // Coalesce disk writes every 250 ms so bursty agent logs perform 1 atomic write instead of N!
        if logFlushTask == nil {
            logFlushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled, let self else { return }
                self.flushLogsAsync()
            }
        }
    }

    private func flushLogsAsync() {
        logFlushTask = nil
        guard hasPendingLogFlush else { return }
        hasPendingLogFlush = false
        let snapshot = recentLog.joined(separator: "\n")
        Self.logWriteQueue.async {
            Self.writeLogSnapshotToDisk(snapshot)
        }
    }

    /// Synchronously flushes any coalesced log lines to disk (called on clean app quit).
    public func flushLogsNow() {
        logFlushTask?.cancel()
        logFlushTask = nil
        guard hasPendingLogFlush else { return }
        hasPendingLogFlush = false
        let snapshot = recentLog.joined(separator: "\n")
        Self.logWriteQueue.sync {
            Self.writeLogSnapshotToDisk(snapshot)
        }
    }

    /// Clears the in-memory activity log and truncates `~/Library/Logs/Benson/events.log`.
    public func clearLogs() {
        logFlushTask?.cancel()
        logFlushTask = nil
        hasPendingLogFlush = false
        recentLog.removeAll()
        Self.logWriteQueue.async {
            Self.writeLogSnapshotToDisk("")
        }
    }

    /// Pure contrast threshold: invert to a crisp light card with black text whenever the underlying region is dark.
    public nonisolated static func shouldUseLightReplyCard(backgroundLuminance: Double) -> Bool {
        backgroundLuminance < 0.44
    }

    private static func replySamplingRect(for anchor: CGPoint?) -> CGRect? {
        guard let primary = NSScreen.screens.first ?? NSScreen.main else { return nil }
        let primaryH = primary.frame.height
        if let anchor {
            // Find the display containing `anchor` (in CG global top-left coordinates)
            let match = NSScreen.screens.first { s in
                let cg = CGRect(
                    x: s.frame.origin.x,
                    y: primaryH - s.frame.origin.y - s.frame.height,
                    width: s.frame.width,
                    height: s.frame.height
                )
                return cg.contains(anchor)
            } ?? primary
            let cg = CGRect(
                x: match.frame.origin.x,
                y: primaryH - match.frame.origin.y - match.frame.height,
                width: match.frame.width,
                height: match.frame.height
            )
            let localX = anchor.x - cg.minX
            let preferredCenterX = localX < cg.width * 0.5 ? (anchor.x + 195) : (anchor.x - 195)
            let cx = min(max(preferredCenterX, cg.minX + 160), max(cg.minX + 160, cg.maxX - 160))
            let cy = min(max(anchor.y, cg.minY + 120), max(cg.minY + 120, cg.maxY - 110))
            return CGRect(x: cx - 150, y: cy - 55, width: 300, height: 110)
        }
        let notchH = max(primary.safeAreaInsets.top, 24)
        return CGRect(
            x: primary.frame.width * 0.5 - 160,
            y: notchH + 92,
            width: 320,
            height: 110
        )
    }

    /// Incrementally update the reply card while SSE tokens stream in (no TTS, no auto-hide until finalized).
    public func updateStreamingReply(_ text: String, anchor: CGPoint? = nil, avoidRect: CGRect? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if replyText == nil || !isReplyStreaming {
            if let rect = Self.replySamplingRect(for: anchor),
               let luma = ScreenVisionEngine.shared.regionLuminance(in: rect) {
                self.replyUseLightSurface = Self.shouldUseLightReplyCard(backgroundLuminance: luma)
            } else {
                self.replyUseLightSurface = (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
            }
            self.replyAvoidRect = avoidRect
        } else if let avoidRect {
            self.replyAvoidRect = avoidRect
        }
        replyHideTask?.cancel()
        replyHideTask = nil
        self.replyAnchorPoint = anchor
        self.replyActionLabel = nil
        self.replyAction = nil
        self.isReplyStreaming = true
        if self.replyText != trimmed {
            self.replyText = trimmed
        }
    }

    private var isReplyHoverPaused: Bool = false
    private var lastReplyReadTime: Double = 6.0
    private var demoTourTask: Task<Void, Never>?
    private var demoDrawingIDs: Set<UUID> = []

    /// Re-sample dark/light reply-card polarity directly behind the card's actual rendered rect
    /// (called by `HUDOverlayController` after repositioning outside drawings).
    public func refreshReplySurfaceLuminance(in globalRect: CGRect) {
        guard globalRect.width >= 8, globalRect.height >= 8 else { return }
        if let luma = ScreenVisionEngine.shared.regionLuminance(in: globalRect) {
            let useLight = Self.shouldUseLightReplyCard(backgroundLuminance: luma)
            if self.replyUseLightSurface != useLight {
                self.replyUseLightSurface = useLight
            }
        }
    }

    /// Pause or resume the reply card's auto-hide timer while the user hovers over it to read, scroll, or copy.
    public func setReplyHoverPaused(_ paused: Bool) {
        guard isReplyHoverPaused != paused else { return }
        isReplyHoverPaused = paused
        if paused {
            replyHideTask?.cancel()
            replyHideTask = nil
        } else if !isReplyStreaming, replyText != nil {
            scheduleReplyAutoHide(after: max(3.5, min(6.0, lastReplyReadTime * 0.5)))
        }
    }

    private func scheduleReplyAutoHide(after seconds: Double) {
        replyHideTask?.cancel()
        replyHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1.0, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if self.pendingConfirmation == nil && !self.isReplyHoverPaused {
                self.replyText = nil
                self.replyAnchorPoint = nil
                self.replyAvoidRect = nil
                self.replyActionLabel = nil
                self.replyAction = nil
            }
        }
    }

    public func stopOfflineDemoTour() {
        let wasRunning = (demoTourTask != nil)
        demoTourTask?.cancel()
        demoTourTask = nil
        guard wasRunning else { return }
        hideAgentCursor()
        if !demoDrawingIDs.isEmpty {
            let ids = demoDrawingIDs
            demoDrawingIDs.removeAll()
            drawings.removeAll { ids.contains($0.id) }
        }
        VoiceMeterState.shared.update(0)
        if liveStatusText == "Working" {
            liveStatusText = ""
        }
    }

    /// Keyless, zero-permission offline visual tour showcasing Benson's orb, cursor arc, hand-drawn overlay, and reply card.
    public func playOfflineDemoTour() {
        guard phase == .sleeping, pendingConfirmation == nil else { return }
        demoTourTask?.cancel()
        demoTourTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.demoTourTask = nil
                VoiceMeterState.shared.update(0)
            }
            let primary = NSScreen.screens.first ?? NSScreen.main
            let w = Double(primary?.frame.width ?? 1440)
            let h = Double(primary?.frame.height ?? 900)

            // Clamp safely for 13" displays while leaving open right-hand space for the adaptive reply card.
            let boxW = min(300.0, max(190.0, w * 0.23))
            let boxH = min(92.0, max(68.0, h * 0.11))
            let boxLeft = min(max(170.0, w * 0.28 - boxW * 0.5), max(170.0, w - boxW - 40.0))
            let boxTop = min(max(190.0, h * 0.42 - boxH * 0.5), max(190.0, h - boxH - 180.0))
            let boxCenter = CGPoint(x: boxLeft + boxW * 0.5, y: boxTop + boxH * 0.5)
            let circleCX = max(64.0, boxLeft - 96.0)
            let circleCY = min(max(190.0, Double(boxCenter.y) - 10.0), max(190.0, h - 160.0))

            self.liveStatusText = ""
            self.phase = .listening
            SoundCuePlayer.shared.play(.wake)
            let demoLevels: [Float] = [0.22, 0.48, 0.66, 0.38, 0.58, 0.30, 0.12, 0.0]
            for lvl in demoLevels {
                guard !Task.isCancelled, self.phase == .listening else { return }
                VoiceMeterState.shared.update(lvl)
                try? await Task.sleep(nanoseconds: 110_000_000)
            }
            guard !Task.isCancelled, self.phase == .listening else { return }

            self.phase = .thinking
            SoundCuePlayer.shared.play(.noted)
            try? await Task.sleep(nanoseconds: 680_000_000)
            guard !Task.isCancelled, self.phase == .thinking else { return }

            self.liveStatusText = "Working"
            self.phase = .acting
            let startPt = CGPoint(x: circleCX, y: circleCY)
            let ctrlPt = CGPoint(x: (startPt.x + boxCenter.x) * 0.5, y: min(startPt.y, boxCenter.y) - 48)
            let steps = 16
            for i in 1...steps {
                guard !Task.isCancelled, self.phase == .acting else { return }
                let t = CGFloat(i) / CGFloat(steps)
                let ease = t * t * (3 - 2 * t)
                let inv = 1 - ease
                let px = inv * inv * startPt.x + 2 * inv * ease * ctrlPt.x + ease * ease * boxCenter.x
                let py = inv * inv * startPt.y + 2 * inv * ease * ctrlPt.y + ease * ease * boxCenter.y
                self.moveAgentCursor(
                    to: CGPoint(x: px, y: py),
                    clicked: i == steps,
                    autoHideAfter: i == steps ? 0.9 : 0.4
                )
                try? await Task.sleep(nanoseconds: 22_000_000)
            }
            guard !Task.isCancelled, self.phase == .acting else { return }

            let arrowStartX = circleCX + 32.0
            let arrowEndX = max(arrowStartX + 24.0, boxLeft - 10.0)
            let circle = HUDDrawing(
                kind: .circle,
                x: circleCX,
                y: circleCY,
                width: 48,
                height: 48,
                label: "Start",
                colorHex: "green",
                persist: false
            )
            let arrow = HUDDrawing(
                kind: .arrow,
                x: arrowStartX,
                y: circleCY,
                endX: arrowEndX,
                endY: Double(boxCenter.y),
                colorHex: "amber",
                persist: false
            )
            let box = HUDDrawing(
                kind: .box,
                x: boxLeft,
                y: boxTop,
                width: boxW,
                height: boxH,
                label: "Hand-drawn highlight",
                colorHex: "blue",
                persist: false
            )
            let demoItems = [circle, arrow, box]
            self.demoDrawingIDs = Set(demoItems.map(\.id))
            self.addDrawings(demoItems, defaultFadeSeconds: 6.5)

            SoundCuePlayer.shared.play(.done)
            self.phase = .sleeping
            self.liveStatusText = ""
            self.showReply(
                "Offline Demo\nBenson listens **100% locally**, draws right over your screen, and pauses this card while you hover to copy or scroll. Add an API key (or local Ollama) whenever you're ready!",
                autoHideAfter: 6.0,
                speak: false,
                anchor: boxCenter
            )
        }
    }

    public func showReply(
        _ text: String,
        autoHideAfter seconds: Double? = 6.0,
        speak: Bool = true,
        anchor: CGPoint? = nil,
        avoidRect: CGRect? = nil,
        actionLabel: String? = nil,
        action: (@MainActor () -> Void)? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let rect = Self.replySamplingRect(for: anchor),
           let luma = ScreenVisionEngine.shared.regionLuminance(in: rect) {
            self.replyUseLightSurface = Self.shouldUseLightReplyCard(backgroundLuminance: luma)
        } else {
            self.replyUseLightSurface = (NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        }
        let cleanedActionLabel = actionLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasValidAction = (cleanedActionLabel?.isEmpty == false) && action != nil
        self.replyAnchorPoint = anchor
        self.replyAvoidRect = avoidRect
        self.replyActionLabel = hasValidAction ? cleanedActionLabel : nil
        self.replyAction = hasValidAction ? action : nil
        self.isReplyStreaming = false
        self.replyText = trimmed
        self.lastReplyText = trimmed
        if speak && voiceReplyChoice != .off {
            DarianTTSPlayer.shared.speak(trimmed, voice: voiceReplyChoice)
        }
        replyHideTask?.cancel()
        if let seconds {
            let readTime = max(seconds, min(14.0, Double(trimmed.count) * 0.045 + 2.5))
            self.lastReplyReadTime = readTime
            // Keep any active non-persistent annotations visible for the full duration of the reply card
            if drawings.contains(where: { !$0.persist }) {
                scheduleEphemeralDrawingFade(after: readTime + 1.0)
            }
            if !isReplyHoverPaused {
                scheduleReplyAutoHide(after: readTime)
            }
        }
    }

    public func clearLastReply() {
        lastReplyText = nil
    }

    public func recallLastReply() {
        guard let last = lastReplyText, !last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        showReply(last, speak: false)
    }

    public func dismissReply() {
        replyHideTask?.cancel()
        isReplyHoverPaused = false
        isReplyStreaming = false
        replyText = nil
        replyAnchorPoint = nil
        replyAvoidRect = nil
        replyActionLabel = nil
        replyAction = nil
        DarianTTSPlayer.shared.stop()
    }

    public func addDrawings(_ items: [HUDDrawing], defaultFadeSeconds: Double = 8.0, ownerPID: pid_t? = nil) {
        guard !items.isEmpty else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let resolvedOwner = ownerPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
        if let resolvedOwner, resolvedOwner != ownPID {
            drawingsOwnerPID = resolvedOwner
        }
        drawings.append(contentsOf: items)
        if items.contains(where: { !$0.persist }) {
            scheduleEphemeralDrawingFade(after: defaultFadeSeconds)
        }
    }

    private func scheduleEphemeralDrawingFade(after seconds: Double) {
        drawingFadeTask?.cancel()
        drawingFadeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1.0, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.drawings.removeAll { !$0.persist }
            if self.drawings.isEmpty { self.drawingsOwnerPID = nil }
        }
    }

    public func clearDrawings() {
        drawingFadeTask?.cancel()
        drawingFadeTask = nil
        drawingsOwnerPID = nil
        drawings.removeAll()
    }

    public func clearEphemeralDrawings() {
        drawingFadeTask?.cancel()
        drawingFadeTask = nil
        drawings.removeAll { !$0.persist }
        if drawings.isEmpty { drawingsOwnerPID = nil }
    }

    /// Auto-clears on-screen annotations when the app they were drawn on quits or loses focus (ignoring Benson itself).
    public func handleWorkspaceAppChanged(
        activePID: pid_t? = nil,
        terminatedPID: pid_t? = nil,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        guard !drawings.isEmpty, let owner = drawingsOwnerPID else { return }
        if let terminatedPID, terminatedPID == owner {
            clearDrawings()
            return
        }
        if let activePID, activePID != ownPID, activePID != owner {
            clearDrawings()
        }
    }

    public func moveAgentCursor(to point: CGPoint, clicked: Bool = false, autoHideAfter seconds: Double = 0.55) {
        agentCursorPoint = point
        if clicked {
            agentCursorClickTick += 1
        }
        cursorHideTask?.cancel()
        cursorHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.agentCursorPoint = nil
        }
    }

    public func hideAgentCursor() {
        cursorHideTask?.cancel()
        agentCursorPoint = nil
    }

    /// Briefly acknowledge a live steering note on the status pill with an emerald rim flash and `"Noted"` label.
    public func flashSteeringNoted() {
        steeringNotedTask?.cancel()
        steeringNotedFlash = true
        liveStatusText = "Noted"
        steeringNotedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.steeringNotedFlash = false
            if self.liveStatusText == "Noted" {
                self.liveStatusText = ""
            }
            self.steeringNotedTask = nil
        }
    }

    public func showUndoChip(summary: String, durationSeconds: Double = 4.2) {
        let dur = max(0.5, durationSeconds)
        undoChipHideTask?.cancel()
        undoChipHideTask = nil
        lastTaskUndoSummary = summary
        undoChipDuration = dur
        undoChipRemainingSeconds = dur
        isUndoHoverPaused = false
        undoChipStartedAt = Date()
        canUndoLastTask = true
        StatusPillController.shared.syncNow(appState: self)
        scheduleUndoChipAutoHide(after: dur)
    }

    private func scheduleUndoChipAutoHide(after seconds: Double) {
        undoChipHideTask?.cancel()
        let clamped = max(0.25, seconds)
        undoChipHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.isUndoHoverPaused else { return }
            self.undoChipHideTask = nil
            self.canUndoLastTask = false
            self.lastTaskUndoSummary = ""
            self.undoChipStartedAt = nil
            StatusPillController.shared.syncNow(appState: self)
        }
    }

    public func setUndoHoverPaused(_ paused: Bool) {
        guard isUndoHoverPaused != paused else { return }
        isUndoHoverPaused = paused
        if paused {
            undoChipHideTask?.cancel()
            undoChipHideTask = nil
            if let started = undoChipStartedAt {
                let elapsed = max(0, Date().timeIntervalSince(started))
                undoChipRemainingSeconds = max(0.8, undoChipDuration - elapsed)
            }
        } else if canUndoLastTask {
            let resumed = min(undoChipDuration, max(1.2, undoChipRemainingSeconds))
            undoChipRemainingSeconds = resumed
            undoChipStartedAt = Date().addingTimeInterval(-(undoChipDuration - resumed))
            scheduleUndoChipAutoHide(after: resumed)
        }
    }

    public func hideUndoChip() {
        undoChipHideTask?.cancel()
        undoChipHideTask = nil
        canUndoLastTask = false
        lastTaskUndoSummary = ""
        undoChipStartedAt = nil
        isUndoHoverPaused = false
    }

    public func updateBackgroundPiP(jpegData: Data, tabID: String, tabTitle: String) {
        backgroundPiPThumbnail = jpegData
        backgroundPiPTabID = tabID
        backgroundPiPTabTitle = tabTitle
        StatusPillController.shared.syncNow(appState: self)
    }

    public func clearBackgroundPiP() {
        backgroundPiPThumbnail = nil
        backgroundPiPTabID = nil
        backgroundPiPTabTitle = ""
    }

    public func refreshMemoryUsage() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if kerr == KERN_SUCCESS {
            self.memoryMB = Int(info.phys_footprint / (1024 * 1024))
        }
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()
}
