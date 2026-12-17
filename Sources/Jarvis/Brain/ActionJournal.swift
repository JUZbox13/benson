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

// MARK: - Opt-In Local Voice Shortcuts & Routines (`shortcuts.md`)

public enum ShortcutVoiceCommand: Equatable, Sendable {
    case save(trigger: String, action: String)
    case delete(trigger: String)
}

public struct VoiceShortcut: Equatable, Sendable {
    public let trigger: String
    public let action: String
    public var steps: [String]

    public init(trigger: String, action: String, steps: [String]? = nil) {
        self.trigger = trigger
        self.action = action
        self.steps = steps ?? action
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Zero-overhead opt-in local voice shortcut store at `~/Library/Application Support/Jarvis/shortcuts.md`:
/// - Line format: `- morning setup => open Slack; open Calendar; tile left`
/// - `mtime`/inode/size-keyed in-memory cache so an absent file = 0 file reads & 0 RAM
/// - Every saved trigger/action is passed through `PrivacyRedactor.redactText(...)`
/// - Written atomically with `0600` permissions (owner-only).
public final class JarvisShortcutStore: @unchecked Sendable {
    public static let shared = JarvisShortcutStore()

    private struct FileStamp: Equatable {
        let sec: Int
        let nsec: Int
        let size: Int64
        let ino: UInt64
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var cachedStamp: FileStamp?
    private var cachedOrdered: [VoiceShortcut] = []
    private var cachedByTrigger: [String: VoiceShortcut] = [:]
    private var diskReadCount: Int = 0

    internal var debugDiskReadCount: Int {
        lock.withLock { diskReadCount }
    }

    private static let reservedTriggers: Set<String> = [
        "stop", "abort", "halt", "cancel", "confirm",
        "sleep", "go to sleep", "stop listening",
        "undo", "undo that", "undo all of that",
        "jarvis", "benson"
    ]

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("Jarvis", isDirectory: true)
                .appendingPathComponent("shortcuts.md")
        }
    }

    public var url: URL { fileURL }

    public static func normalizeTrigger(_ raw: String) -> String {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        return raw
            .trimmingCharacters(in: trimChars)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    public static func isReservedTrigger(_ trigger: String, wakeWord: String = "benson") -> Bool {
        let norm = normalizeTrigger(trigger)
        if norm.isEmpty { return true }
        if reservedTriggers.contains(norm) { return true }
        let normWake = normalizeTrigger(wakeWord)
        if !normWake.isEmpty {
            if norm == normWake { return true }
            if normWake.hasPrefix("hey ") {
                let bare = String(normWake.dropFirst(4))
                if !bare.isEmpty && norm == bare { return true }
            } else if norm == "hey \(normWake)" {
                return true
            }
        }
        return false
    }

    public static func parseVoiceCommand(_ raw: String) -> ShortcutVoiceCommand? {
        let outerTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?;:"))
        let trigTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?;:\"'"))
        let cleaned = raw.trimmingCharacters(in: outerTrim)
        guard !cleaned.isEmpty else { return nil }

        for prefix in ["delete shortcut ", "remove shortcut "] {
            if let r = cleaned.range(of: prefix, options: [.caseInsensitive, .anchored]) {
                let trig = String(cleaned[r.upperBound...]).trimmingCharacters(in: trigTrim)
                return trig.isEmpty ? nil : .delete(trigger: trig)
            }
        }

        if let r = cleaned.range(of: "when i say ", options: [.caseInsensitive, .anchored]) {
            let rest = String(cleaned[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            for sep in [", then ", ", ", " then ", ","] {
                if let sr = rest.range(of: sep, options: .caseInsensitive) {
                    let trig = String(rest[..<sr.lowerBound]).trimmingCharacters(in: trigTrim)
                    let act = String(rest[sr.upperBound...])
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
                    if !trig.isEmpty && !act.isEmpty {
                        return .save(trigger: trig, action: act)
                    }
                }
            }
        }

        if let r = cleaned.range(of: "shortcut ", options: [.caseInsensitive, .anchored]) {
            let rest = String(cleaned[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let sr = rest.range(of: " to ", options: .caseInsensitive) {
                let trig = String(rest[..<sr.lowerBound]).trimmingCharacters(in: trigTrim)
                let act = String(rest[sr.upperBound...])
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
                if !trig.isEmpty && !act.isEmpty {
                    return .save(trigger: trig, action: act)
                }
            }
        }

        return nil
    }

    private static func fileStamp(at path: String) -> FileStamp? {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return nil }
        return FileStamp(
            sec: Int(st.st_mtimespec.tv_sec),
            nsec: Int(st.st_mtimespec.tv_nsec),
            size: Int64(st.st_size),
            ino: UInt64(st.st_ino)
        )
    }

    private static func writeAtomic0600(_ content: String, to destination: URL) {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let tempURL = dir.appendingPathComponent(".shortcuts-\(UUID().uuidString).tmp")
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

    private static func sanitizeSingleLine(_ raw: String) -> String {
        PrivacyRedactor.redactText(raw)
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func reloadUnlockedIfNeeded() {
        guard let stamp = Self.fileStamp(at: fileURL.path) else {
            if cachedStamp != nil || !cachedOrdered.isEmpty {
                cachedStamp = nil
                cachedOrdered = []
                cachedByTrigger = [:]
            }
            return
        }
        if cachedStamp == stamp { return }
        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
            cachedStamp = nil
            cachedOrdered = []
            cachedByTrigger = [:]
            return
        }
        diskReadCount += 1

        var ordered: [VoiceShortcut] = []
        var byTrigger: [String: VoiceShortcut] = [:]
        var indexByTrigger: [String: Int] = [:]

        for rawLine in raw.split(whereSeparator: \.isNewline) {
            var line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("- ") || line.hasPrefix("* ") {
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let sepRange = line.range(of: "=>") else { continue }
            let trig = Self.sanitizeSingleLine(String(line[..<sepRange.lowerBound]))
                .replacingOccurrences(of: "=>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let act = Self.sanitizeSingleLine(String(line[sepRange.upperBound...]))
            let norm = Self.normalizeTrigger(trig)
            guard !norm.isEmpty, !act.isEmpty else { continue }
            let shortcut = VoiceShortcut(trigger: trig, action: act)
            guard !shortcut.steps.isEmpty else { continue }
            if let existingIdx = indexByTrigger[norm] {
                ordered[existingIdx] = shortcut
            } else {
                indexByTrigger[norm] = ordered.count
                ordered.append(shortcut)
            }
            byTrigger[norm] = shortcut
        }

        cachedStamp = stamp
        cachedOrdered = ordered
        cachedByTrigger = byTrigger
    }

    private func persistUnlocked() {
        let content = cachedOrdered.isEmpty
            ? ""
            : cachedOrdered.map { "- \($0.trigger) => \($0.action)" }.joined(separator: "\n") + "\n"
        Self.writeAtomic0600(content, to: fileURL)
        cachedStamp = Self.fileStamp(at: fileURL.path)
    }

    public func allShortcuts() -> [VoiceShortcut] {
        lock.withLock {
            reloadUnlockedIfNeeded()
            return cachedOrdered
        }
    }

    public func lookup(command: String) -> VoiceShortcut? {
        let norm = Self.normalizeTrigger(command)
        guard !norm.isEmpty else { return nil }
        return lock.withLock {
            reloadUnlockedIfNeeded()
            return cachedByTrigger[norm]
        }
    }

    @discardableResult
    public func save(trigger: String, action: String, wakeWord: String = "benson") -> VoiceShortcut? {
        let cleanTrigger = Self.sanitizeSingleLine(trigger)
            .replacingOccurrences(of: "=>", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?;:\"'")))
        let cleanAction = Self.sanitizeSingleLine(action)
        let norm = Self.normalizeTrigger(cleanTrigger)
        guard !Self.isReservedTrigger(cleanTrigger, wakeWord: wakeWord),
              !norm.isEmpty,
              !cleanAction.isEmpty else {
            return nil
        }
        let shortcut = VoiceShortcut(trigger: cleanTrigger, action: cleanAction)
        guard !shortcut.steps.isEmpty else { return nil }

        return lock.withLock {
            reloadUnlockedIfNeeded()
            if let idx = cachedOrdered.firstIndex(where: { Self.normalizeTrigger($0.trigger) == norm }) {
                cachedOrdered[idx] = shortcut
            } else {
                cachedOrdered.append(shortcut)
            }
            if cachedOrdered.count > 100 {
                cachedOrdered = Array(cachedOrdered.suffix(100))
            }
            cachedByTrigger = Dictionary(
                cachedOrdered.map { (Self.normalizeTrigger($0.trigger), $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            persistUnlocked()
            return shortcut
        }
    }

    @discardableResult
    public func delete(trigger: String) -> Bool {
        let norm = Self.normalizeTrigger(trigger)
        guard !norm.isEmpty else { return false }
        return lock.withLock {
            reloadUnlockedIfNeeded()
            let before = cachedOrdered.count
            cachedOrdered.removeAll { Self.normalizeTrigger($0.trigger) == norm }
            guard cachedOrdered.count != before else { return false }
            cachedByTrigger.removeValue(forKey: norm)
            if cachedOrdered.isEmpty {
                try? FileManager.default.removeItem(at: fileURL)
                cachedStamp = nil
            } else {
                persistUnlocked()
            }
            return true
        }
    }

    public func clear() {
        lock.withLock {
            try? FileManager.default.removeItem(at: fileURL)
            cachedStamp = nil
            cachedOrdered = []
            cachedByTrigger = [:]
        }
    }

    @MainActor
    public func openInDefaultEditor() {
        lock.withLock {
            if Self.fileStamp(at: fileURL.path) == nil {
                Self.writeAtomic0600("", to: fileURL)
                cachedStamp = Self.fileStamp(at: fileURL.path)
            }
        }
        NSWorkspace.shared.open(fileURL)
    }
}
