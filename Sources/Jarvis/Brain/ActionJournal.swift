import AppKit
import Darwin
import Foundation

// MARK: - C11b: Multi-Step Rewind (ActionJournal)

/// Tracks reversible side effects executed during a task so the user can say
/// `"undo all of that"` / `"rewind that"` or tap the brief `↩ Undo` chip on completion.
@MainActor
public final class ActionJournal {
    public static let shared = ActionJournal()

    public enum ReversibleEntry: Sendable, Equatable {
        case switchedFromApp(bundleID: String, appName: String)
        case openedURL(url: String)
        case typedText(charCount: Int, bundleID: String? = nil)
        case replacedSelection(charCount: Int, bundleID: String? = nil)
        case modifiedClipboard(previousText: String?)
    }

    public struct TaskSnapshot: Sendable, Equatable {
        public let command: String
        public let entries: [ReversibleEntry]
        public let finishedAt: Date

        public init(command: String, entries: [ReversibleEntry], finishedAt: Date = Date()) {
            self.command = command
            self.entries = entries
            self.finishedAt = finishedAt
        }
    }

    private var currentCommand: String?
    private var currentEntries: [ReversibleEntry] = []
    public private(set) var lastCompletedTask: TaskSnapshot?

    private init() {}

    public func beginTask(command: String, priorFrontmostBundleID: String?, priorFrontmostName: String?) {
        currentCommand = command
        currentEntries = []
        if let bid = priorFrontmostBundleID, !bid.isEmpty,
           !PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid) {
            currentEntries.append(.switchedFromApp(bundleID: bid, appName: priorFrontmostName ?? ""))
        }
    }

    public func record(_ entry: ReversibleEntry) {
        guard currentCommand != nil else { return }
        // Avoid recording duplicate app-switch anchors
        if case .switchedFromApp = entry,
           currentEntries.contains(where: { if case .switchedFromApp = $0 { return true }; return false }) {
            return
        }
        currentEntries.append(entry)
    }

    /// Finalize the active task; returns a concise summary if at least one mutating reversible action occurred.
    @discardableResult
    public func finishTask() -> String? {
        defer {
            currentCommand = nil
            currentEntries = []
        }
        guard let cmd = currentCommand else { return nil }
        let hasMutating = currentEntries.contains { entry in
            switch entry {
            case .switchedFromApp: return false
            default: return true
            }
        }
        guard hasMutating else { return nil }
        let snap = TaskSnapshot(command: cmd, entries: currentEntries, finishedAt: Date())
        lastCompletedTask = snap
        return Self.summarize(entries: snap.entries)
    }

    public func clear() {
        currentCommand = nil
        currentEntries = []
        lastCompletedTask = nil
    }

    /// Pure summary of recorded reversible entries (testable without UI).
    public nonisolated static func summarize(entries: [ReversibleEntry]) -> String {
        var parts: [String] = []
        let urls = entries.filter { if case .openedURL = $0 { return true }; return false }.count
        let typed = entries.reduce(0) { acc, e in
            switch e {
            case .typedText(let n, _), .replacedSelection(let n, _): return acc + n
            default: return acc
            }
        }
        let clipChanged = entries.contains { if case .modifiedClipboard = $0 { return true }; return false }
        if urls > 0 { parts.append("\(urls) tab\(urls == 1 ? "" : "s")") }
        if typed > 0 { parts.append("typed text") }
        if clipChanged { parts.append("clipboard") }
        return parts.isEmpty ? "last action" : parts.joined(separator: ", ")
    }

    /// Pure planner returning ordered rewind actions (reverse chronological) for unit testing & execution.
    public nonisolated static func rewindPlan(for entries: [ReversibleEntry]) -> [String] {
        var steps: [String] = []
        var priorAppToRestore: String? = nil
        var restoredClipboard = false

        for entry in entries.reversed() {
            switch entry {
            case .openedURL(let url):
                steps.append("close_tab:\(url)")
            case .typedText, .replacedSelection:
                steps.append("cmd_z")
            case .modifiedClipboard(let prev):
                if !restoredClipboard {
                    restoredClipboard = true
                    steps.append("restore_clipboard:\(prev ?? "")")
                }
            case .switchedFromApp(let bundleID, _):
                priorAppToRestore = bundleID
            }
        }
        if let bid = priorAppToRestore {
            steps.append("activate_app:\(bid)")
        }
        return steps
    }

    /// Execute rewind for the last completed task cleanly.
    public func rewindLastTask(allowAppleScript: Bool, cdpPort: Int?) async -> String {
        guard let snap = lastCompletedTask else {
            return "Nothing recent to undo."
        }
        lastCompletedTask = nil
        AppState.shared.canUndoLastTask = false

        var undoneParts: [String] = []
        var priorBundleToRestore: String? = nil
        var restoredClipboard = false

        for entry in snap.entries.reversed() {
            switch entry {
            case .openedURL(let url):
                let res = await SystemToolsEngine.shared.closeBrowserTab(
                    matchingURL: url,
                    allowAppleScript: allowAppleScript,
                    cdpPort: cdpPort
                )
                if res.ok {
                    undoneParts.append("closed tab")
                }
            case .typedText(_, let bundleID), .replacedSelection(_, let bundleID):
                if let bid = bundleID, !bid.isEmpty {
                    guard !PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid) else { continue }
                    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier != bid {
                        guard let targetApp = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first else {
                            continue
                        }
                        _ = targetApp.activate(options: [])
                        try? await Task.sleep(nanoseconds: 80_000_000)
                    }
                }
                _ = await Task.detached(priority: .high) {
                    InputInjector.shared.pressHotkey(["cmd", "z"])
                }.value
                try? await Task.sleep(nanoseconds: 60_000_000)
                undoneParts.append("reverted typing")
            case .modifiedClipboard(let previous):
                if !restoredClipboard {
                    restoredClipboard = true
                    if let previous {
                        _ = SystemToolsEngine.shared.setClipboard(previous)
                        undoneParts.append("restored clipboard")
                    }
                }
            case .switchedFromApp(let bundleID, _):
                priorBundleToRestore = bundleID
            }
        }

        if let bid = priorBundleToRestore,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
            _ = app.activate(options: [])
            undoneParts.append("restored \(app.localizedName ?? "previous app")")
        }

        if undoneParts.isEmpty {
            return "Rewound previous step."
        }
        let unique = Array(NSOrderedSet(array: undoneParts)) as? [String] ?? undoneParts
        return "Undid: " + unique.joined(separator: ", ") + "."
    }
}

// MARK: - C17c: Opt-In Local Personal Memory (`memory.md`)

/// Zero-overhead opt-in local personal memory file at `~/Library/Application Support/Jarvis/memory.md`:
/// - Empty or absent file = 0 prompt tokens injected!
/// - Every appended bullet is strictly passed through `PrivacyRedactor.redactText(...)`
/// - Written atomically with `0600` permissions (owner-only).
public final class JarvisMemoryStore: @unchecked Sendable {
    public static let shared = JarvisMemoryStore()

    private let lock = NSLock()
    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("Jarvis", isDirectory: true)
                .appendingPathComponent("memory.md")
        }
    }

    public var url: URL { fileURL }

    private static func writeAtomic0600(_ content: String, to destination: URL) {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let tempURL = dir.appendingPathComponent(".memory-\(UUID().uuidString).tmp")
        let data = Data(content.utf8)
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if fd >= 0 {
            data.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress {
                    _ = Darwin.write(fd, base, rawBuf.count)
                }
            }
            _ = Darwin.close(fd)
            _ = Darwin.rename(tempURL.path, destination.path)
        }
    }

    /// Returns trimmed memory markdown if non-empty (capped to 1800 chars for prompt-cache compactness), else `nil` (0 tokens).
    public func loadPromptSnippet() -> String? {
        lock.withLock {
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return String(PrivacyRedactor.redactText(trimmed).prefix(1800))
        }
    }

    public func hasMemory() -> Bool {
        loadPromptSnippet() != nil
    }

    /// Append a Privacy-Shield-redacted fact bullet to `memory.md`.
    @discardableResult
    public func appendBullet(_ rawFact: String) -> String? {
        let cleaned = PrivacyRedactor.redactText(rawFact)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        return lock.withLock {
            var lines: [String] = []
            if let existing = try? String(contentsOf: fileURL, encoding: .utf8) {
                lines = existing
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            let bullet = cleaned.hasPrefix("- ") ? cleaned : "- \(cleaned)"
            if !lines.contains(where: { $0.caseInsensitiveCompare(bullet) == .orderedSame }) {
                lines.append(bullet)
            }
            if lines.count > 40 {
                lines = Array(lines.suffix(40))
            }
            let content = lines.joined(separator: "\n") + "\n"
            Self.writeAtomic0600(content, to: fileURL)
            return bullet
        }
    }

    public func clear() {
        lock.withLock {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// Ensure file exists before revealing in Finder/TextEdit from Settings.
    @MainActor
    public func openInDefaultEditor() {
        lock.withLock {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                Self.writeAtomic0600("", to: fileURL)
            }
        }
        NSWorkspace.shared.open(fileURL)
    }

    /// Parse explicit voice memory commands ("remember that ...", "remember I ...", "forget my memory").
    public enum MemoryCommand: Equatable, Sendable {
        case remember(String)
        case forgetAll
    }

    public static func parseVoiceCommand(_ raw: String) -> MemoryCommand? {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let cleaned = raw.trimmingCharacters(in: trimChars)
        let low = cleaned.lowercased()

        let forgetPhrases: Set<String> = [
            "forget my memory", "clear my memory", "wipe my memory",
            "erase my memory", "delete my memory", "reset my memory"
        ]
        if forgetPhrases.contains(low) {
            return .forgetAll
        }

        let rememberPrefixes = [
            "remember that ",
            "remember i ",
            "remember my ",
            "remember to always ",
            "save to memory that ",
            "save to memory "
        ]
        for prefix in rememberPrefixes where low.hasPrefix(prefix) {
            let fact: String
            if prefix == "remember i " || prefix == "remember my " {
                fact = String(cleaned.dropFirst("remember ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                fact = String(cleaned.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if fact.count >= 3 {
                return .remember(fact)
            }
        }
        return nil
    }
}
