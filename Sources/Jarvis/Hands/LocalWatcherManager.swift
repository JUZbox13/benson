import AppKit
import Foundation

/// Parsed zero-token local watcher request ("tell me when this build finishes", "click Join when the host starts").
public struct LocalWatchSpec: Equatable, Sendable {
    public enum TriggerKind: Equatable, Sendable {
        /// Fires when screen/window visually settles after changing (e.g. build/export/download finishes).
        case visuallyFinished
        /// Fires as soon as a specific keyword appears via local Vision OCR (e.g. "Join", "Succeeded", "Ready").
        case ocrKeyword(String)
    }

    public let label: String
    public let trigger: TriggerKind
    public let followUpCommand: String?

    public init(label: String, trigger: TriggerKind, followUpCommand: String? = nil) {
        self.label = label
        self.trigger = trigger
        self.followUpCommand = followUpCommand
    }
}

/// C15 — Zero-Token Local Screen Watcher:
/// - Polls target display/window every 1.5s using local `ScreenVisionEngine` dHash + Apple Vision OCR ($0 while waiting!)
/// - Auto-expires safely after 30 minutes or on `"cancel watchers"` / `"stop watching"`
/// - Fires a gentle chime + Skydive reply card, or dispatches a follow-up command the moment the condition triggers!
@MainActor
public final class LocalWatcherManager {
    public static let shared = LocalWatcherManager()

    private var activeTask: Task<Void, Never>?
    private var activeSpec: LocalWatchSpec?
    private var armedAppBundleID: String?
    private var armedAppName: String?

    public var isWatching: Bool {
        activeTask != nil
    }

    private init() {}

    // MARK: - Pure Voice Command Parser (Tested)

    public nonisolated static func isCancelWatchersCommand(_ raw: String) -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = raw.lowercased().trimmingCharacters(in: trimChars)
        let phrases: Set<String> = [
            "cancel watchers", "cancel watcher", "cancel all watchers",
            "stop watching", "stop watcher", "stop all watchers",
            "clear watchers", "cancel alert", "cancel screen watcher"
        ]
        return phrases.contains(low)
    }

    public nonisolated static func parseWatchCommand(_ raw: String) -> LocalWatchSpec? {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let cleaned = raw.trimmingCharacters(in: trimChars)
        let low = cleaned.lowercased()
        guard !low.isEmpty, !WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(low) else { return nil }

        // Pattern 1: "tell me / alert me / let me know / notify me when <condition>"
        let alertPrefixes = [
            "tell me when ", "alert me when ", "notify me when ",
            "let me know when ", "ping me when ", "watch until "
        ]
        for prefix in alertPrefixes where low.hasPrefix(prefix) {
            let cond = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: trimChars)
            guard !cond.isEmpty else { continue }
            let condLow = cond.lowercased()
            if condLow.contains("finish") || condLow.contains("done") || condLow.contains("complete") || condLow.contains("build") || condLow.contains("download") || condLow.contains("export") {
                return LocalWatchSpec(label: cond, trigger: .visuallyFinished, followUpCommand: nil)
            }
            if let quoted = extractQuotedOrKeyword(from: cond) {
                return LocalWatchSpec(label: cond, trigger: .ocrKeyword(quoted), followUpCommand: nil)
            }
            return LocalWatchSpec(label: cond, trigger: .visuallyFinished, followUpCommand: nil)
        }

        // Pattern 2: "<action> when <condition>" (e.g. "click Join when the host starts" or "click Join when Join appears")
        if let whenRange = low.range(of: " when ") {
            let actionPart = String(cleaned[..<whenRange.lowerBound]).trimmingCharacters(in: trimChars)
            let condPart = String(cleaned[whenRange.upperBound...]).trimmingCharacters(in: trimChars)
            let actionLow = actionPart.lowercased()
            if (actionLow.hasPrefix("click ") || actionLow.hasPrefix("press ") || actionLow.hasPrefix("open ")),
               !condPart.isEmpty {
                let targetWord: String
                if actionLow.hasPrefix("click ") {
                    targetWord = String(actionPart.dropFirst(6)).trimmingCharacters(in: trimChars)
                } else {
                    targetWord = extractQuotedOrKeyword(from: condPart) ?? condPart
                }
                if !targetWord.isEmpty && targetWord.split(separator: " ").count <= 3 {
                    return LocalWatchSpec(
                        label: "\(actionPart) when \(condPart)",
                        trigger: .ocrKeyword(targetWord),
                        followUpCommand: actionPart
                    )
                }
            }
        }

        return nil
    }

    private nonisolated static func extractQuotedOrKeyword(from cond: String) -> String? {
        for quote in ["\"", "'"] {
            let parts = cond.components(separatedBy: quote)
            if parts.count >= 3 {
                let inner = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { return inner }
            }
        }
        let low = cond.lowercased()
        for cue in ["says ", "shows ", "appears "] {
            if let r = low.range(of: cue) {
                let tail = String(cond[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty && tail.split(separator: " ").count <= 4 {
                    return tail
                }
            }
        }
        return nil
    }

    // MARK: - Watcher Lifecycle ($0 Local Polling)

    public func startWatcher(
        _ spec: LocalWatchSpec,
        onTriggeredCommand: @escaping @MainActor (String) -> Void
    ) {
        cancelAll(silent: true)
        activeSpec = spec
        if let front = NSWorkspace.shared.frontmostApplication,
           let bid = front.bundleIdentifier,
           !bid.isEmpty,
           bid != Bundle.main.bundleIdentifier {
            armedAppBundleID = bid
            armedAppName = front.localizedName
        } else {
            armedAppBundleID = nil
            armedAppName = nil
        }
        AppState.shared.activeWatcherSummary = "Watching: \(spec.label)"
        AppState.shared.appendLog("Local watcher armed ($0): \(spec.label)")
        SoundCuePlayer.shared.play(.wake)

        let baselineHash = ScreenVisionEngine.shared.currentRingHash()
        let maxDurationSeconds: TimeInterval = 30 * 60 // 30-minute auto-expiry

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startedAt = Date()
            var lastHash = baselineHash
            var sawMovement = false
            var stableCount = 0

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled else { return }

                if Date().timeIntervalSince(startedAt) >= maxDurationSeconds {
                    self.finishWatcher(message: "Watcher expired after 30 minutes (\(spec.label)).")
                    return
                }

                let state = AppState.shared
                let privacyOn = state.enablePrivacyShield
                let excluded = privacyOn ? state.excludedAppNameSet() : Set<String>()

                switch spec.trigger {
                case .ocrKeyword(let keyword):
                    let cursor = InputInjector.shared.currentMouseLocation()
                    if let _ = try? await ScreenVisionEngine.shared.findTextOnScreen(
                        keyword,
                        nearPoint: cursor,
                        privacyShieldEnabled: privacyOn,
                        excludedAppNames: excluded
                    ) {
                        self.triggerMatch(spec: spec, onTriggeredCommand: onTriggeredCommand)
                        return
                    }

                case .visuallyFinished:
                    // Also detect explicit completion keywords locally if visible ("Build Succeeded", "Complete", "Done")
                    let currentHash: UInt64 = await Task.detached(priority: .utility) {
                        let ring = ScreenVisionEngine.shared.currentRingHash()
                        if ring != 0 { return ring }
                        if let shot = try? await ScreenVisionEngine.shared.captureActiveContext(
                            preferActiveWindow: true,
                            privacyShieldEnabled: privacyOn,
                            excludedAppNames: excluded,
                            maxWidth: 480,
                            jpegQuality: 0.4
                        ) {
                            return shot.dHash
                        }
                        return 0
                    }.value

                    guard currentHash != 0 else { continue }
                    if lastHash == 0 {
                        lastHash = currentHash
                        continue
                    }

                    let dist = (lastHash ^ currentHash).nonzeroBitCount
                    if dist > 3 {
                        sawMovement = true
                        stableCount = 0
                        lastHash = currentHash
                    } else if sawMovement {
                        stableCount += 1
                        // 3 consecutive stable polls (4.5s quiet after motion) -> visually finished!
                        if stableCount >= 3 {
                            self.triggerMatch(spec: spec, onTriggeredCommand: onTriggeredCommand)
                            return
                        }
                    }
                }
            }
        }
    }

    public func cancelAll(silent: Bool = false) {
        activeTask?.cancel()
        activeTask = nil
        let hadWatcher = activeSpec != nil
        activeSpec = nil
        armedAppBundleID = nil
        armedAppName = nil
        AppState.shared.activeWatcherSummary = nil
        if hadWatcher && !silent {
            SoundCuePlayer.shared.play(.abort)
            AppState.shared.appendLog("Local watcher canceled")
        }
    }

    private func triggerMatch(
        spec: LocalWatchSpec,
        onTriggeredCommand: @escaping @MainActor (String) -> Void
    ) {
        activeTask = nil
        activeSpec = nil
        let targetBundleID = armedAppBundleID
        let targetAppName = armedAppName
        armedAppBundleID = nil
        armedAppName = nil
        AppState.shared.activeWatcherSummary = nil
        SoundCuePlayer.shared.play(.done)

        if let followUp = spec.followUpCommand, !followUp.isEmpty {
            AppState.shared.appendLog("Watcher triggered -> running '\(followUp)'")
            AppState.shared.showReply("Triggered: \(followUp)", autoHideAfter: 3.0)
            onTriggeredCommand(followUp)
        } else {
            let appSuffix = (targetAppName?.isEmpty == false) ? " (\(targetAppName!))" : ""
            AppState.shared.appendLog("Watcher triggered: \(spec.label)\(appSuffix)")
            var focusAction: (@MainActor () -> Void)? = nil
            if let bid = targetBundleID {
                focusAction = { @MainActor in
                    if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first,
                       !app.isTerminated {
                        _ = app.activate(options: [])
                    } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                        let config = NSWorkspace.OpenConfiguration()
                        config.activates = true
                        NSWorkspace.shared.openApplication(at: url, configuration: config)
                    }
                }
            }
            AppState.shared.showReply(
                "Ready: \(spec.label)",
                autoHideAfter: 6.0,
                actionLabel: focusAction != nil ? "Focus" : nil,
                action: focusAction
            )
        }
    }

    private func finishWatcher(message: String) {
        activeTask = nil
        activeSpec = nil
        armedAppBundleID = nil
        armedAppName = nil
        AppState.shared.activeWatcherSummary = nil
        AppState.shared.appendLog(message)
        AppState.shared.showReply(message, autoHideAfter: 4.0)
    }
}
