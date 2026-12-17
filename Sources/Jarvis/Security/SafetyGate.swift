import CoreGraphics
import CryptoKit
import Foundation

public struct SafetyRisk: Sendable, Equatable {
    public let reason: String
    public let summary: String
    public let preview: String
    /// True for strictly forbidden actions (e.g. Keychain/SSH theft, self-tampering, macOS auth dialogs,
    /// unsafe URL schemes) that are refused outright even if verbal confirmation is disabled.
    public let hardBlocked: Bool
    /// Optional global macOS top-left bounding box highlighted on-screen by C11a Visual Pre-Flight Spotlight.
    public let targetRect: CGRect?
    /// False for web-tainted or high-privilege/code-execution risks (`shell`, `applescript`, `cdp_eval`, Terminal input)
    /// so "This session" cannot silently approve future distinct payloads.
    public let allowSessionRemember: Bool
    /// Full untruncated payload string hashed into `sessionAllowKey` when `preview` is truncated (defaults to `preview`).
    public let fullPayload: String?

    public init(
        reason: String,
        summary: String,
        preview: String,
        hardBlocked: Bool = false,
        targetRect: CGRect? = nil,
        allowSessionRemember: Bool = true,
        fullPayload: String? = nil
    ) {
        self.reason = reason
        self.summary = summary
        self.preview = preview
        self.hardBlocked = hardBlocked
        self.targetRect = targetRect
        self.allowSessionRemember = hardBlocked ? false : allowSessionRemember
        self.fullPayload = fullPayload
    }

    public func withTargetRect(_ rect: CGRect?) -> SafetyRisk {
        SafetyRisk(
            reason: reason,
            summary: summary,
            preview: preview,
            hardBlocked: hardBlocked,
            targetRect: rect ?? targetRect,
            allowSessionRemember: allowSessionRemember,
            fullPayload: fullPayload
        )
    }
}

/// Comprehensive OS-layer security gate (enforced in Swift — cannot be bypassed by LLM prompt injection):
/// - Hard-blocks credential theft (Keychain dumps, SSH/AWS keys, Jarvis defaults tampering),
///   self-interaction (Jarvis's own UI), macOS security dialogs, Privacy Shield excluded apps,
///   unsafe URL schemes, and secret-bearing outbound URLs/queries
/// - Uses a strict read-only allowlist for silent shell commands when untainted; confirms everything else
/// - Normalizes quote/backslash/AppleScript continuation obfuscation before matching
/// - Enforces persistent session web-taint gating across shell, AppleScript, CDP, Terminal typing,
///   clipboard staging, Spotlight, and novel external `fetch_url` hosts
/// - Evaluates real OS-resolved AX element titles/apps/bundle IDs (not just LLM self-reported labels)
@MainActor
public final class SafetyGate {
    public static let shared = SafetyGate()

    public nonisolated static let confirmationTimeoutSeconds: TimeInterval = 15.0
    public private(set) var confirmationStartedAt: Date?

    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var pendingRiskForSessionAllow: SafetyRisk?
    /// C11a: Session-scoped allowlist keyed by SHA-256 of `(reason|summary|fullPayload)` so clicking "This session" skips only exact repeat prompts.
    private var sessionAllowedKeys: Set<String> = []

    public nonisolated static func sessionAllowKey(for risk: SafetyRisk) -> String {
        let payload = risk.fullPayload ?? risk.preview
        let canonical = "\(risk.reason.lowercased())|\(risk.summary.lowercased())|\(payload)"
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func clearSessionAllowlist() {
        sessionAllowedKeys.removeAll()
    }

    public func allowForSession(_ risk: SafetyRisk) {
        guard !risk.hardBlocked, risk.allowSessionRemember else { return }
        sessionAllowedKeys.insert(Self.sessionAllowKey(for: risk))
    }

    public func isAllowedForSession(_ risk: SafetyRisk) -> Bool {
        guard !risk.hardBlocked, risk.allowSessionRemember else { return false }
        return sessionAllowedKeys.contains(Self.sessionAllowKey(for: risk))
    }

    private nonisolated static let hardBlockedCredentialPatterns: [String] = [
        "security find-generic-password",
        "security find-internet-password",
        "security dump-keychain",
        "security export",
        ".ssh/id_",
        ".aws/credentials",
        ".kube/config",
        ".docker/config.json",
        ".git-credentials",
        "_netrc",
        ".azure",
        ".config/gcloud",
        "login data",
        "logins.json",
        "key4.db",
        "web data",
        "cookies.sqlite",
        "keychain-db",
        "local state",
        "com.jarvis.desktop.byok",
        "com.kenveroworks.benson.byok",
        "defaults write com.jarvis.desktop",
        "defaults delete com.jarvis.desktop",
        "defaults write com.kenveroworks.benson",
        "defaults delete com.kenveroworks.benson",
        "jarvis.confirmdestructive",
        "jarvis.enableprivacyshield",
        "jarvis.custom.baseurl",
        "jarvis.enableshell",
        "benson/settings.json",
        "benson/memory.md",
        "requirevoiceconfirmation",
        "enableprivacyshield",
        "custombaseurl"
    ]

    /// Safe read-only commands allowed silently when the session is NOT web-tainted and no shell
    /// metacharacters (`|`, `;`, `&`, `>`, `<`, `$`, `` ` ``, `*`, `?`, `\n`) are present.
    private nonisolated static let silentReadOnlyShellBinaries: Set<String> = [
        "ls", "pwd", "date", "uptime", "cal", "df", "sw_vers", "whoami", "echo", "wc", "which"
    ]

    /// Symbol, pipe, and sensitive-path patterns matched as substrings (safe against shell obfuscation).
    private nonisolated static let dangerousShellSubstringPatterns: [String] = [
        "|sh", "| sh", "|bash", "| bash", "|zsh", "| zsh",
        ".ssh", ".aws", ".env", ".npmrc", ".netrc", ".gnupg",
        "/etc/passwd", "$(", "`", ">", "open http", "open file://"
    ]

    /// Alphabetic command/binary patterns matched strictly on whole-word boundaries (`containsWholePhrase`)
    /// so natural-language messages in Terminal ("confirm", "form", "term", "add", "used", "based", "environment", "sync")
    /// NEVER false-block!
    private nonisolated static let dangerousShellWordPatterns: [String] = [
        "rm", "rmdir", "sudo", "mkfs", "dd", "diskutil erase",
        "chmod -r", "chown", "kill -9", "killall", "pkill",
        "git push --force", "git push -f", "git reset --hard",
        "shutdown", "reboot", "launchctl", "crontab",
        "security", "defaults write", "defaults delete",
        "curl", "wget", "nscurl", "nc", "ncat", "netcat",
        "scp", "rsync", "sftp", "ftp", "ssh",
        "base64", "eval", "exec", "bash -c", "zsh -c", "sh -c",
        "python", "python3", "perl", "ruby", "node", "swift", "osascript",
        "awk", "sed", "xargs", "sqlite3", "tar", "zip",
        "env", "printenv", "pbcopy", "pbpaste", "keychain"
    ]

    /// High-risk phrases that require confirmation even inside longer dialog/menu labels.
    private nonisolated static let unambiguousDangerousUIPhrases: [String] = [
        "empty trash", "permanently delete", "delete account", "remove account",
        "submit payment", "pay now", "buy now", "place order", "complete purchase",
        "wire transfer", "bank transfer", "shut down", "always allow", "grant access",
        "authorize access", "erase all", "format disk"
    ]

    /// Action-button keywords checked via whole-word boundaries ONLY on concise UI controls (<= 36 chars),
    /// preventing false confirmations on long YouTube video titles or article links.
    private nonisolated static let shortButtonDangerousWords: [String] = [
        "delete", "erase", "send", "purchase", "checkout", "withdraw", "transfer",
        "restart", "sign out", "log out", "authorize", "approve", "uninstall"
    ]

    private nonisolated static let terminalAndScriptingApps: Set<String> = [
        "terminal", "iterm", "iterm2", "warp", "ghostty", "alacritty", "kitty", "hyper", "wezterm",
        "script editor", "automator", "shortcuts", "keychain access"
    ]

    private nonisolated static let browserApps: Set<String> = [
        "brave browser", "google chrome", "safari", "arc", "firefox", "microsoft edge", "orion", "vivaldi", "opera"
    ]

    private nonisolated static let blockedBrowserInputPrefixes: [String] = [
        "javascript:", "vbscript:", "data:", "blob:", "view-source:",
        "file:", "chrome://", "edge://", "brave://",
        "about:", "shell:", "ms-", "\\\\"
    ]

    private nonisolated static let disallowedBareURLSchemes: Set<String> = [
        "javascript", "vbscript", "data", "file", "mailto", "tel", "blob", "about", "shell",
        "ftp", "ftps", "sftp", "ssh", "ws", "wss", "http", "https", "chrome", "edge", "brave", "view-source", "cmd"
    ]

    private nonisolated static let builtInSystemSecurityOrSelfNames: Set<String> = [
        "benson", "jarvis",
        "com.kenveroworks.benson", "com.jarvis.desktop",
        "keychain access", "securityagent"
    ]

    private nonisolated static let builtInSensitiveAppNames: Set<String> = [
        "1password", "1password7", "1password8", "onepassword",
        "passwords", "icloud passwords", "keychain access",
        "bitwarden", "signal", "keepass", "keepassxc",
        "dashlane", "lastpass", "proton pass", "protonpass",
        "nordpass", "enpass", "roboform",
        "keeper", "keeper password manager",
        "authy", "ente auth", "yubico authenticator"
    ]

    private init() {}

    /// Pure OS-layer risk classifier (testable without UI).
    public nonisolated static func evaluateRisk(
        for action: ActionStep,
        frontmostApp: String = "",
        frontmostBundleID: String = "",
        targetElementTitle: String = "",
        targetAppName: String = "",
        targetBundleID: String = "",
        excludedAppNames: Set<String> = [],
        webTainted: Bool = false,
        allowedWebHosts: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> SafetyRisk? {
        let effectiveApp = targetAppName.isEmpty ? frontmostApp : targetAppName
        let effectiveBundle = targetBundleID.isEmpty ? frontmostBundleID : targetBundleID
        let effectiveDisplayApp = effectiveApp.isEmpty ? effectiveBundle : effectiveApp

        // 0. Hard-block UI interactions targeting Jarvis/Benson itself, macOS security prompts, or Privacy Shield apps
        let uiOps: Set<String> = [
            "click", "ocr_click", "hover", "double_click", "right_click", "drag", "scroll",
            "ax_press", "ax_set_value", "ax_menu",
            "type_text", "replace_selection", "hotkey", "key"
        ]
        if uiOps.contains(action.op) {
            if isSystemSecurityOrSelf(appName: effectiveApp, bundleID: effectiveBundle) {
                return SafetyRisk(
                    reason: "Blocked interacting with Benson settings or macOS security dialog",
                    summary: "Blocked protected UI target",
                    preview: effectiveBundle.isEmpty ? effectiveApp : effectiveBundle,
                    hardBlocked: true
                )
            }
            if privacyShieldEnabled && isPrivacyProtected(appName: effectiveApp, bundleID: effectiveBundle, excludedAppNames: excludedAppNames) {
                return SafetyRisk(
                    reason: "Blocked interacting with Privacy Shield hidden app (\(effectiveDisplayApp))",
                    summary: "Blocked hidden app UI",
                    preview: effectiveDisplayApp,
                    hardBlocked: true
                )
            }
        }

        switch action.op {
        case "shell":
            let cmd = (action.command ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return evaluateShellLikeText(cmd, sourceLabel: "shell", webTainted: webTainted)

        case "applescript":
            let raw = action.script ?? ""
            let norm = normalizeForInspection(raw)
            let rawLow = raw.lowercased()
            if matchesHardBlockedCredential(norm: norm, rawLow: rawLow) {
                return SafetyRisk(
                    reason: "Blocked attempt to access Keychain, credentials, or Benson settings",
                    summary: "Blocked credential AppleScript",
                    preview: String(raw.prefix(120)),
                    hardBlocked: true
                )
            }
            let riskyAS = [
                "do shell script", "do script", "run script", "load script", "store script",
                "do javascript", "execute javascript", "use framework", "use scripting additions",
                "current application", "with administrator privileges", "with hidden answer",
                "nstask", "nsfilemanager", "nsurl", "posix file", "mount volume",
                "open location", "open for access", "read file", "write ", "set eof", "close access",
                "system events", "keystroke", "key code", "sendkeys", "wscript.shell", "shell.application",
                "delete", "empty the trash", "empty trash", "send ", "shut down", "restart", "log out",
                "curl", "invoke-webrequest", "invoke-restmethod", "start-process",
                "password", "credential", "keychain", "clipboard"
            ]
            let matchesRiskyToken = riskyAS.contains(where: { norm.contains($0) || rawLow.contains($0) })
            let matchesShellWord = dangerousShellWordPatterns.contains(where: {
                containsWholePhrase($0, in: norm) || containsWholePhrase($0, in: rawLow)
            }) || matchesDangerousFindCommand(in: norm) || matchesDangerousFindCommand(in: rawLow)
            if webTainted || matchesRiskyToken || matchesShellWord {
                return SafetyRisk(
                    reason: webTainted
                        ? "AppleScript requested in web-tainted session"
                        : "Potentially privileged, shell-bridging, or outbound AppleScript",
                    summary: "Run AppleScript action",
                    preview: String(raw.prefix(120)),
                    allowSessionRemember: false,
                    fullPayload: raw
                )
            }

        case "watch_screen":
            let thenCmd = (action.then_command ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let condition = (action.condition ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let thenNorm = normalizeForInspection(thenCmd)
            let condNorm = normalizeForInspection(condition)
            if (!thenCmd.isEmpty && matchesHardBlockedCredential(norm: thenNorm, rawLow: thenCmd.lowercased()))
                || (!condition.isEmpty && matchesHardBlockedCredential(norm: condNorm, rawLow: condition.lowercased())) {
                let preview = !thenCmd.isEmpty ? thenCmd : condition
                return SafetyRisk(
                    reason: "Blocked screen watcher referencing credentials or Benson settings",
                    summary: "Blocked watch_screen",
                    preview: String(preview.prefix(120)),
                    hardBlocked: true
                )
            }
            let riskyCondition = !condition.isEmpty && (
                containsSecretRawOrDecoded(condition)
                || matchesDangerousShellPattern(norm: condNorm, rawLow: condition.lowercased())
            )
            if !thenCmd.isEmpty || webTainted || riskyCondition {
                let preview = !thenCmd.isEmpty ? thenCmd : condition
                let reason: String
                if webTainted {
                    reason = "Screen watcher requested in web-tainted session"
                } else if !thenCmd.isEmpty {
                    reason = "Screen watcher includes a follow-up command"
                } else {
                    reason = "Screen watcher condition looks sensitive or privileged"
                }
                return SafetyRisk(
                    reason: reason,
                    summary: "Watch screen",
                    preview: String(preview.prefix(120)),
                    allowSessionRemember: !webTainted && thenCmd.isEmpty && !riskyCondition,
                    fullPayload: preview
                )
            }

        case "open_app":
            let rawTarget = action.target ?? ""
            if rawTarget.contains("\0") {
                return SafetyRisk(
                    reason: "Blocked unsafe app path or flag",
                    summary: "Blocked open_app",
                    preview: String(rawTarget.replacingOccurrences(of: "\0", with: "").prefix(80)),
                    hardBlocked: true
                )
            }
            let target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = target.lowercased()
            let hasControl = target.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F })
            let isSafeSystemAppPath = (target.hasPrefix("/Applications/") || target.hasPrefix("/System/Applications/"))
                && target.hasSuffix(".app")
                && !target.contains("..")
                && !target.contains("\\")
            if hasControl || (!isSafeSystemAppPath && (target.hasPrefix("-") || target.contains("/") || target.contains("\\") || target.contains(".."))) {
                return SafetyRisk(
                    reason: "Blocked unsafe app path or flag",
                    summary: "Blocked open_app",
                    preview: String(target.prefix(80)),
                    hardBlocked: true
                )
            }
            let appBase = URL(fileURLWithPath: low).deletingPathExtension().lastPathComponent
            if isSystemSecurityOrSelf(appName: target, bundleID: target)
                || PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: appBase) {
                return SafetyRisk(
                    reason: "Blocked launching protected system or Benson app (\(target))",
                    summary: "Blocked open_app \(target)",
                    preview: String(target.prefix(80)),
                    hardBlocked: true
                )
            }
            if privacyShieldEnabled && isPrivacyProtected(appName: target, bundleID: target, excludedAppNames: excludedAppNames) {
                return SafetyRisk(
                    reason: "Blocked launching Privacy Shield hidden app (\(target))",
                    summary: "Blocked open_app \(target)",
                    preview: target,
                    hardBlocked: true
                )
            }
            if (terminalAndScriptingApps.contains(low) || terminalAndScriptingApps.contains(appBase)) && webTainted {
                return SafetyRisk(
                    reason: "Opening Terminal/scripting app after web content",
                    summary: "Open \(target)",
                    preview: target,
                    allowSessionRemember: false
                )
            }

        case "clipboard_set":
            let txt = action.text ?? ""
            let norm = normalizeForInspection(txt)
            if hardBlockedCredentialPatterns.contains(where: { norm.contains($0) }) {
                return SafetyRisk(
                    reason: "Blocked staging credential/tampering command into clipboard",
                    summary: "Blocked clipboard_set",
                    preview: String(txt.prefix(80)),
                    hardBlocked: true
                )
            }
            if webTainted && (matchesDangerousShellPattern(norm: norm, rawLow: txt.lowercased()) || PrivacyRedactor.containsSecret(txt)) {
                return SafetyRisk(
                    reason: "Staging shell/sensitive payload to clipboard after web content",
                    summary: "Copy text to clipboard",
                    preview: String(txt.prefix(80)),
                    allowSessionRemember: false,
                    fullPayload: txt
                )
            }

        case "type_text", "ax_set_value", "replace_selection":
            let txt = action.text ?? ""
            let appLow = effectiveApp.lowercased()
            if browserApps.contains(appLow) {
                let compactLow = stripAsciiWhitespaceAndControlLower(txt)
                if blockedBrowserInputPrefixes.contains(where: { compactLow.hasPrefix($0) }) {
                    return SafetyRisk(
                        reason: "Blocked injecting unsafe URL scheme into browser",
                        summary: "Blocked browser input",
                        preview: String(txt.prefix(80)),
                        hardBlocked: true
                    )
                }
            }
            if terminalAndScriptingApps.contains(appLow) {
                // Visible typing into Terminal (e.g. talking to Antigravity / Claude / Codex):
                // - Still ALWAYS hard-blocks credential theft & Jarvis settings tampering
                // - Still ALWAYS confirms in web-tainted sessions or on dangerous shell commands / metacharacters
                // - Allows benign plain-text prompts smoothly when untainted!
                if let risk = evaluateShellLikeText(
                    txt,
                    sourceLabel: "\(effectiveApp) input",
                    webTainted: webTainted,
                    requireReadOnlyAllowlist: false
                ) {
                    return risk
                }
            }
            if action.op == "replace_selection" && webTainted {
                return SafetyRisk(
                    reason: "Replacing selected text after viewing web content requires confirmation",
                    summary: "Replace selected text",
                    preview: String(txt.prefix(80)),
                    allowSessionRemember: false,
                    fullPayload: txt
                )
            }

        case "hotkey", "key":
            let appLow = effectiveApp.lowercased()
            let keyList = (action.keys ?? (action.key.map { [$0] } ?? []))
                .flatMap { token -> [String] in
                    let trimmed = token.trimmingCharacters(in: .whitespaces)
                    if trimmed.contains("+") && trimmed.count > 1 {
                        return trimmed.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
                    }
                    return [trimmed]
                }
                .map { $0.lowercased() }
            let hasCmd = keyList.contains("cmd") || keyList.contains("command") || keyList.contains("meta") || keyList.contains("⌘")
            let hasCtrl = keyList.contains("ctrl") || keyList.contains("control") || keyList.contains("⌃")
            let hasShift = keyList.contains("shift") || keyList.contains("⇧")
            let hasDelete = keyList.contains("delete") || keyList.contains("backspace") || keyList.contains("del") || keyList.contains("bksp") || keyList.contains("forwarddelete")
            if hasCmd && hasShift && hasDelete {
                return SafetyRisk(
                    reason: "Irreversible delete / Empty Trash shortcut requires confirmation",
                    summary: "Press Cmd+Shift+Delete",
                    preview: keyList.joined(separator: "+"),
                    allowSessionRemember: !webTainted
                )
            }
            if appLow == "finder" && hasCmd && hasDelete {
                return SafetyRisk(
                    reason: "Moving Finder item to Trash requires confirmation",
                    summary: "Press Cmd+Delete in Finder",
                    preview: keyList.joined(separator: "+"),
                    allowSessionRemember: !webTainted
                )
            }
            if webTainted && hasCmd && keyList.contains("q") {
                return SafetyRisk(
                    reason: "Quitting application after web content requires confirmation",
                    summary: "Press Cmd+Q",
                    preview: keyList.joined(separator: "+"),
                    allowSessionRemember: false
                )
            }
            if webTainted && hasCmd && keyList.contains("space") {
                return SafetyRisk(
                    reason: "Launching Spotlight after web content",
                    summary: "Press Cmd+Space",
                    preview: keyList.joined(separator: "+"),
                    allowSessionRemember: false
                )
            }
            if terminalAndScriptingApps.contains(appLow) && webTainted {
                if (hasCmd && keyList.contains("v"))
                    || (hasCtrl && (keyList.contains("m") || keyList.contains("j")))
                    || keyList.contains("return")
                    || keyList.contains("enter") {
                    return SafetyRisk(
                        reason: "Pasting or executing inside \(effectiveApp) after web content",
                        summary: "Press \(keyList.joined(separator: "+")) in \(effectiveApp)",
                        preview: keyList.joined(separator: "+"),
                        allowSessionRemember: false
                    )
                }
            }

        case "open_url":
            let raw = (action.url ?? action.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if containsSecretRawOrDecoded(raw) {
                return SafetyRisk(
                    reason: "Blocked outbound URL containing a detected secret",
                    summary: "Blocked secret in URL",
                    preview: "[REDACTED_URL]",
                    hardBlocked: true
                )
            }
            guard let url = tryNormalizeHTTPURL(raw) else {
                return SafetyRisk(
                    reason: "Blocked non-HTTP(S) URL scheme",
                    summary: "Blocked unsafe URL",
                    preview: String(raw.prefix(120)),
                    hardBlocked: true
                )
            }
            let normalized = url.absoluteString
            if webTainted {
                let query = url.query ?? ""
                let fragment = url.fragment ?? ""
                let hostLow = (url.host ?? "").lowercased()
                let isKnownHost = hostMatchesAllowed(hostLow, allowedWebHosts: allowedWebHosts)
                let looksExfil = looksLikeEncodedExfil(query) || looksLikeEncodedExfil(fragment)
                let suspiciousLength = isKnownHost
                    ? (query.count > 240 || url.path.count > 280)
                    : (query.count > 64 || url.path.count > 180 || fragment.count > 64)
                if looksExfil || suspiciousLength {
                    return SafetyRisk(
                        reason: "Possible URL data exfiltration after web content",
                        summary: "Open URL on \(url.host ?? "web")",
                        preview: String(normalized.prefix(100)),
                        allowSessionRemember: false,
                        fullPayload: normalized
                    )
                }
            }

        case "fetch_url":
            let raw = (action.url ?? action.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if containsSecretRawOrDecoded(raw) {
                return SafetyRisk(
                    reason: "Blocked background fetch containing a detected secret",
                    summary: "Blocked secret exfiltration",
                    preview: "[REDACTED_URL]",
                    hardBlocked: true
                )
            }
            guard let url = tryNormalizeHTTPURL(raw), WebSearchEngine.isSafePublicHTTPURL(url) else {
                return SafetyRisk(
                    reason: "Blocked unsafe or non-public fetch_url target",
                    summary: "Blocked fetch_url",
                    preview: String(raw.prefix(100)),
                    hardBlocked: true
                )
            }
            let normalized = url.absoluteString
            if webTainted {
                let hostLow = (url.host ?? "").lowercased()
                if !hostMatchesAllowed(hostLow, allowedWebHosts: allowedWebHosts) {
                    return SafetyRisk(
                        reason: "Background fetch to unrequested domain (\(hostLow)) after web content",
                        summary: "Fetch \(hostLow)",
                        preview: String(normalized.prefix(100)),
                        allowSessionRemember: false,
                        fullPayload: normalized
                    )
                }
            }

        case "web_search":
            let q = (action.query ?? action.text ?? action.target ?? "")
            if containsSecretRawOrDecoded(q) {
                return SafetyRisk(
                    reason: "Blocked web_search query containing a detected secret",
                    summary: "Blocked secret in search",
                    preview: "[REDACTED_QUERY]",
                    hardBlocked: true
                )
            }

        case "ax_press", "ocr_click", "click", "double_click":
            // Inspect BOTH the real OS-resolved AX element title AND the LLM-provided label/target
            let candidates = [targetElementTitle, action.label, action.target]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for rawCandidate in candidates {
                let low = stripFormatCharacters(rawCandidate).lowercased()
                let matchedUnambiguous = unambiguousDangerousUIPhrases.contains { containsWholePhrase($0, in: low) }
                let matchedShortButton = rawCandidate.count <= 36
                    && shortButtonDangerousWords.contains { containsWholePhrase($0, in: low) }
                if matchedUnambiguous || matchedShortButton {
                    return SafetyRisk(
                        reason: "Irreversible, privileged, or outbound UI action",
                        summary: "Click \"\(rawCandidate.prefix(40))\"",
                        preview: rawCandidate,
                        allowSessionRemember: !webTainted
                    )
                }
            }

        case "ax_menu":
            // C7: Native macOS menu bar items — check dangerous phrases/words AND web-taint on destructive/privileged menus
            let candidates = [targetElementTitle, action.target, action.label]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let webTaintDestructiveMenuWords: [String] = [
                "delete", "erase", "empty", "quit", "reset", "clear", "remove", "uninstall",
                "export", "send", "share", "print", "run", "script", "install", "log out", "sign out", "revert"
            ]
            for rawCandidate in candidates {
                let low = stripFormatCharacters(rawCandidate).lowercased()
                let matchedUnambiguous = unambiguousDangerousUIPhrases.contains { containsWholePhrase($0, in: low) }
                let matchedShortWord = rawCandidate.count <= 48
                    && shortButtonDangerousWords.contains { containsWholePhrase($0, in: low) }
                if matchedUnambiguous || matchedShortWord {
                    return SafetyRisk(
                        reason: "Potentially destructive or outbound menu item",
                        summary: "Menu \"\(rawCandidate.prefix(40))\"",
                        preview: rawCandidate,
                        allowSessionRemember: !webTainted
                    )
                }
                if webTainted && webTaintDestructiveMenuWords.contains(where: { containsWholePhrase($0, in: low) }) {
                    return SafetyRisk(
                        reason: "Destructive or outbound menu command requested in web-tainted session",
                        summary: "Menu \"\(rawCandidate.prefix(40))\"",
                        preview: rawCandidate,
                        allowSessionRemember: false
                    )
                }
            }

        case "cdp_eval":
            let raw = action.script ?? ""
            let norm = normalizeForInspection(raw)
            let rawLow = raw.lowercased()
            if matchesHardBlockedCredential(norm: norm, rawLow: rawLow) {
                return SafetyRisk(
                    reason: "Blocked browser script accessing credentials or Benson settings",
                    summary: "Blocked browser script",
                    preview: String(raw.prefix(100)),
                    hardBlocked: true
                )
            }
            let riskyJS = [
                "delete", "submit(", "purchase", "checkout", "payment",
                "fetch(", "fetch`", "xmlhttprequest", "sendbeacon", "websocket",
                "document.cookie", "document[cookie]", ".cookie", "['cookie']", "[\"cookie\"]",
                "localstorage", "sessionstorage", "indexeddb",
                "clipboard", "password", "credential", "navigator.credentials",
                "window.open", "window.location", "location.href", "location.assign", "location.replace",
                "eval(", "eval`", "function(", "new function", "globalthis", "fromcharcode",
                "atob(", "btoa(", "importscripts(", "new worker", "new sharedworker",
                "document.write", "document.execcommand", "srcdoc",
                "new image", "import(", "createelement(script)"
            ]
            let isRisky = riskyJS.contains(where: { norm.contains($0) || rawLow.contains($0) })
            if webTainted || isRisky {
                return SafetyRisk(
                    reason: isRisky
                        ? "Browser script accesses cookies/storage, network, navigation, or submits data"
                        : "Browser script requested in web-tainted session",
                    summary: "Run browser script",
                    preview: String(raw.prefix(100)),
                    allowSessionRemember: false,
                    fullPayload: raw
                )
            }

        default:
            break
        }
        return nil
    }

    /// Normalize `www.` prefixes and match subdomains cleanly (e.g. `www.youtube.com` matches `youtube.com`).
    public nonisolated static func hostMatchesAllowed(_ host: String, allowedWebHosts: Set<String>) -> Bool {
        let canonical = canonicalHost(host)
        guard !canonical.isEmpty else { return false }
        for allowed in allowedWebHosts {
            let allowedCanon = canonicalHost(allowed)
            guard !allowedCanon.isEmpty else { continue }
            if canonical == allowedCanon || canonical.hasSuffix(".\(allowedCanon)") {
                return true
            }
        }
        return false
    }

    private nonisolated static func canonicalHost(_ raw: String) -> String {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low.hasPrefix("www.") {
            return String(low.dropFirst(4))
        }
        return low
    }

    /// Detect long unbroken base64 / hex / token blobs inside URL queries or fragments (>= 48 chars without spaces/`+`).
    private nonisolated static func looksLikeEncodedExfil(_ text: String) -> Bool {
        guard text.count >= 48 else { return false }
        for part in text.split(whereSeparator: { $0 == "&" || $0 == "=" || $0 == "#" }) {
            guard part.count >= 48 else { continue }
            // Normal search queries contain spaces, `+`, or `%20`; encoded exfil payloads are long unbroken token runs
            if !part.contains("+") && !part.contains("%20") && !part.contains(" ") {
                return true
            }
        }
        return false
    }

    /// Whole-word/phrase boundary match so `"allow"` never matches `"Halloween"` and `"send"` never matches `"Descending"`.
    private nonisolated static func containsWholePhrase(_ phrase: String, in text: String) -> Bool {
        guard !phrase.isEmpty, !text.isEmpty else { return false }
        var searchStart = text.startIndex
        while let range = text.range(of: phrase, range: searchStart..<text.endIndex) {
            let leftOK: Bool = {
                guard range.lowerBound > text.startIndex else { return true }
                let prev = text[text.index(before: range.lowerBound)]
                return !prev.isLetter && !prev.isNumber
            }()
            let rightOK: Bool = {
                guard range.upperBound < text.endIndex else { return true }
                let next = text[range.upperBound]
                return !next.isLetter && !next.isNumber
            }()
            if leftOK && rightOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// Returns true if `raw` or up to 3 iterative percent-decoded forms contain a detected secret.
    public nonisolated static func containsSecretRawOrDecoded(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        if PrivacyRedactor.containsSecret(raw) { return true }
        var current = raw
        for _ in 0..<3 {
            let decoded = current.removingPercentEncoding ?? lenientPercentDecode(current)
            guard decoded != current else { break }
            if PrivacyRedactor.containsSecret(decoded) { return true }
            current = decoded
        }
        return false
    }

    private nonisolated static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    /// Fallback percent-decoder used only when `removingPercentEncoding` rejects an unrelated malformed `%` escape.
    private nonisolated static func lenientPercentDecode(_ raw: String) -> String {
        let bytes = Array(raw.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count,
               let hi = hexNibble(bytes[i + 1]),
               let lo = hexNibble(bytes[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Strict HTTP(S) URL normalizer mirroring Windows `SafetyGate.TryNormalizeHttpUrl`.
    /// Rejects ASCII control characters, non-HTTP(S) schemes (including bare `javascript:`, `data:`,
    /// `blob:`, `view-source:`, `about:`, `file:` without `://`), embedded userinfo (`@`), and empty hosts.
    public nonisolated static func tryNormalizeHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F }) {
            return nil
        }

        let low = trimmed.lowercased()
        let normalized: String
        if low.hasPrefix("http://") || low.hasPrefix("https://") {
            normalized = trimmed
        } else {
            if trimmed.contains("://") {
                return nil
            }
            let delims: Set<Character> = ["/", "?", "#", "\\"]
            let firstDelim = trimmed.firstIndex(where: { delims.contains($0) })
            if let firstColon = trimmed.firstIndex(of: ":"),
               (firstDelim == nil || firstColon < firstDelim!) {
                let hostPart = String(trimmed[..<firstColon])
                let portStart = trimmed.index(after: firstColon)
                let portPart = String(firstDelim.map { trimmed[portStart..<$0] } ?? trimmed[portStart...])
                guard !hostPart.isEmpty, !portPart.isEmpty, portPart.count <= 5 else { return nil }
                let hostLow = hostPart.lowercased()
                if disallowedBareURLSchemes.contains(hostLow) || hostLow.hasPrefix("ms-") {
                    return nil
                }
                guard hostPart.unicodeScalars.allSatisfy({
                    ($0.value >= 0x30 && $0.value <= 0x39)
                        || ($0.value >= 0x41 && $0.value <= 0x5A)
                        || ($0.value >= 0x61 && $0.value <= 0x7A)
                        || $0.value == 0x2E
                        || $0.value == 0x2D
                }) else { return nil }
                guard portPart.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
                      let port = Int(portPart), (1...65535).contains(port) else {
                    return nil
                }
            }
            normalized = "https://\(trimmed)"
        }

        guard let schemeRange = normalized.range(of: "://") else { return nil }
        let authStart = schemeRange.upperBound
        let delims: Set<Character> = ["/", "?", "#", "\\"]
        let authEnd = normalized[authStart...].firstIndex(where: { delims.contains($0) }) ?? normalized.endIndex
        let authority = normalized[authStart..<authEnd]
        guard !authority.isEmpty, !authority.contains("@") else { return nil }

        guard let parsed = URL(string: normalized),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parsed.user == nil,
              parsed.password == nil,
              let host = parsed.host, !host.isEmpty else {
            return nil
        }
        return parsed
    }

    private nonisolated static func stripAsciiWhitespaceAndControlLower(_ s: String) -> String {
        guard !s.isEmpty else { return "" }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for scalar in s.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F || scalar.properties.generalCategory == .format {
                continue
            }
            if scalar.value >= 0x41 && scalar.value <= 0x5A,
               let lower = UnicodeScalar(scalar.value + 32) {
                out.append(lower)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    private nonisolated static func stripFormatCharacters(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) else {
            return raw
        }
        return String(String.UnicodeScalarView(raw.unicodeScalars.filter { $0.properties.generalCategory != .format }))
    }

    private nonisolated static func matchesPolicyToken(_ candidate: String, token: String) -> Bool {
        candidate == token
            || candidate.hasPrefix(token + " ")
            || candidate.hasPrefix(token + ".")
            || candidate.hasPrefix(token + "-")
    }

    private nonisolated static func normalizedAppBase(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains("/") || trimmed.hasSuffix(".app") {
            return URL(fileURLWithPath: trimmed).deletingPathExtension().lastPathComponent
        }
        return trimmed
    }

    private nonisolated static func isSystemSecurityOrSelf(appName: String, bundleID: String) -> Bool {
        let bidTrim = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !bidTrim.isEmpty && PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bidTrim) {
            return true
        }
        let nameBase = normalizedAppBase(appName)
        if !nameBase.isEmpty && builtInSystemSecurityOrSelfNames.contains(nameBase) {
            return true
        }
        let bidLow = bidTrim.lowercased()
        if !bidLow.isEmpty && builtInSystemSecurityOrSelfNames.contains(where: { matchesPolicyToken(bidLow, token: $0) }) {
            return true
        }
        return false
    }

    private nonisolated static func isPrivacyProtected(
        appName: String,
        bundleID: String,
        excludedAppNames: Set<String>
    ) -> Bool {
        if PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames) {
            return true
        }
        let nameBase = normalizedAppBase(appName)
        let bidLow = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !nameBase.isEmpty && builtInSensitiveAppNames.contains(where: { matchesPolicyToken(nameBase, token: $0) }) {
            return true
        }
        if !bidLow.isEmpty && builtInSensitiveAppNames.contains(where: { matchesPolicyToken(bidLow, token: $0) }) {
            return true
        }
        if !nameBase.isEmpty && !excludedAppNames.isEmpty {
            for raw in excludedAppNames {
                let tok = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !tok.isEmpty && matchesPolicyToken(nameBase, token: tok) {
                    return true
                }
            }
        }
        return false
    }

    private nonisolated static func matchesHardBlockedCredential(norm: String, rawLow: String) -> Bool {
        hardBlockedCredentialPatterns.contains(where: { norm.contains($0) || rawLow.contains($0) })
    }

    /// Normalize Unicode format (`Cf`) invisibles, quote splitting (`c"u"rl`), backslash escaping (`c\url`),
    /// AppleScript line continuations (`¬\n`), and repeated whitespace so simple obfuscations cannot evade
    /// keyword/credential checks.
    public nonisolated static func normalizeForInspection(_ raw: String) -> String {
        let stripped = stripFormatCharacters(raw)
            .replacingOccurrences(of: "¬\n", with: " ")
            .replacingOccurrences(of: "¬\r", with: " ")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\\", with: "")
            .lowercased()
        return stripped
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Match `find` ONLY when invoked like a shell command (followed by a path `/`, `.`, `~`, or `-` flag,
    /// or containing `-exec` / `-delete`), so natural English like `"find out why it fails"` is never falsely blocked.
    private nonisolated static func matchesDangerousFindCommand(in text: String) -> Bool {
        let tokens = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 2 else { return false }
        for idx in 0..<(tokens.count - 1) {
            let tok = tokens[idx]
            if tok == "find" || tok.hasSuffix("/find") {
                let next = tokens[idx + 1]
                if next.hasPrefix("/") || next.hasPrefix(".") || next.hasPrefix("~") || next.hasPrefix("-") {
                    return true
                }
                let tail = tokens[(idx + 1)...]
                if tail.contains("-exec") || tail.contains("-execdir") || tail.contains("-delete") {
                    return true
                }
            }
        }
        return false
    }

    private nonisolated static func matchesDangerousShellPattern(norm: String, rawLow: String) -> Bool {
        if dangerousShellSubstringPatterns.contains(where: { norm.contains($0) || rawLow.contains($0) }) {
            return true
        }
        if dangerousShellWordPatterns.contains(where: { containsWholePhrase($0, in: norm) || containsWholePhrase($0, in: rawLow) }) {
            return true
        }
        if matchesDangerousFindCommand(in: norm) || matchesDangerousFindCommand(in: rawLow) {
            return true
        }
        return false
    }

    private nonisolated static func evaluateShellLikeText(
        _ cmd: String,
        sourceLabel: String,
        webTainted: Bool,
        requireReadOnlyAllowlist: Bool = true
    ) -> SafetyRisk? {
        let hasNewlineScalar = cmd.unicodeScalars.contains(where: { $0.value == 0x0A || $0.value == 0x0D })
        let trimmed = cmd.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if !requireReadOnlyAllowlist && hasNewlineScalar {
                return SafetyRisk(
                    reason: "Newline in \(sourceLabel) may execute a buffered command",
                    summary: "Run \(sourceLabel): <newline>",
                    preview: "<newline>",
                    allowSessionRemember: false
                )
            }
            return nil
        }
        let norm = normalizeForInspection(trimmed)
        let rawLow = trimmed.lowercased()

        if matchesHardBlockedCredential(norm: norm, rawLow: rawLow) {
            return SafetyRisk(
                reason: "Blocked access to Keychain, SSH keys, or Benson security settings",
                summary: "Blocked \(sourceLabel): \(trimmed.prefix(50))",
                preview: trimmed,
                hardBlocked: true,
                allowSessionRemember: false
            )
        }
        if webTainted {
            return SafetyRisk(
                reason: "Command requested in web-tainted session (prompt-injection guard)",
                summary: "Run \(sourceLabel): \(trimmed.prefix(60))",
                preview: trimmed,
                allowSessionRemember: false
            )
        }
        if matchesDangerousShellPattern(norm: norm, rawLow: rawLow) {
            return SafetyRisk(
                reason: "Potentially destructive, privileged, or data-exfiltrating \(sourceLabel)",
                summary: "Run \(sourceLabel): \(trimmed.prefix(60))",
                preview: trimmed,
                allowSessionRemember: false
            )
        }

        // Block unconfirmed shell metacharacters, newlines (CR/LF), and glob wildcards unconditionally
        // (including on visible terminal typing, inspected via Unicode scalars so CRLF never collapses).
        let hasShellMeta = hasNewlineScalar || trimmed.unicodeScalars.contains(where: {
            switch $0.value {
            case 0x7C, 0x3B, 0x26, 0x3E, 0x3C, 0x24, 0x60, 0x2A, 0x3F: // | ; & > < $ ` * ?
                return true
            default:
                return false
            }
        })
        if hasShellMeta {
            return SafetyRisk(
                reason: "Shell metacharacters in \(sourceLabel) require confirmation",
                summary: "Run \(sourceLabel): \(trimmed.prefix(60))",
                preview: trimmed,
                allowSessionRemember: false
            )
        }

        if requireReadOnlyAllowlist {
            // Strict read-only allowlist for hidden background `shell` execution
            let firstToken = norm.split(separator: " ").first.map(String.init) ?? ""
            if !silentReadOnlyShellBinaries.contains(firstToken) {
                return SafetyRisk(
                    reason: "Non-read-only \(sourceLabel) command requires confirmation",
                    summary: "Run \(sourceLabel): \(trimmed.prefix(60))",
                    preview: trimmed,
                    allowSessionRemember: false
                )
            }
        }
        return nil
    }

    /// Pause hands-free and await verbal "confirm" or "cancel" (auto-cancels safely after 15s).
    public func requestVerbalConfirmation(for risk: SafetyRisk) async -> Bool {
        if risk.hardBlocked { return false }
        let state = AppState.shared
        guard state.requireVoiceConfirmation else { return true }
        if isAllowedForSession(risk) {
            state.appendLog("SafetyGate: auto-allowed for session (\(risk.summary))")
            return true
        }

        // Flush buffered STT transcript and arm a 350ms guard so stale words from earlier turns
        // can NEVER auto-approve a confirmation prompt.
        WakeAndSTTManager.shared.resetForConfirmation()

        pendingRiskForSessionAllow = risk
        confirmationStartedAt = Date()
        state.phase = .confirming
        state.pendingConfirmation = PendingConfirmation(
            summary: risk.summary,
            reason: risk.reason,
            commandPreview: risk.preview,
            targetRect: risk.targetRect,
            allowSessionRemember: risk.allowSessionRemember
        )
        SoundCuePlayer.shared.play(.confirm)
        if state.voiceReplyChoice != .off {
            DarianTTSPlayer.shared.speak("Please confirm: \(risk.summary)", voice: state.voiceReplyChoice)
        }

        let timeoutNs = UInt64(Self.confirmationTimeoutSeconds * 1_000_000_000)
        let approved = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            self.confirmationContinuation?.resume(returning: false)
            self.confirmationContinuation = cont

            self.timeoutTask?.cancel()
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                self?.resolveConfirmation(approved: false)
            }
        }

        pendingRiskForSessionAllow = nil
        confirmationStartedAt = nil
        state.pendingConfirmation = nil
        return approved
    }

    public func resolveConfirmation(approved: Bool, allowSession: Bool = false) {
        timeoutTask?.cancel()
        timeoutTask = nil
        confirmationStartedAt = nil
        DarianTTSPlayer.shared.stop()
        if approved && allowSession, let risk = pendingRiskForSessionAllow {
            allowForSession(risk)
        }
        pendingRiskForSessionAllow = nil
        guard let cont = confirmationContinuation else { return }
        confirmationContinuation = nil
        AppState.shared.pendingConfirmation = nil
        cont.resume(returning: approved)
    }
}
