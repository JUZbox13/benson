import AppKit
import Foundation

public struct ToolExecResult: Sendable {
    public let ok: Bool
    public let output: String
}

private final class SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func setTrue() {
        lock.withLock { flag = true }
    }

    func isSet() -> Bool {
        lock.withLock { flag }
    }
}

/// Strictly refuses all HTTP redirects on local CDP probes.
private final class LocalCDPNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Thread-safe byte-capped pipe accumulator to prevent 64 KB pipe buffer deadlocks.
private final class CappedPipeBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let maxBytes: Int

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let remaining = maxBytes - data.count
        if remaining > 0 {
            data.append(chunk.prefix(remaining))
        }
    }

    func snapshot() -> Data {
        lock.withLock { data }
    }
}

/// Thread-safe TTL cache for default browser detection (30s) and trusted app bundle resolution (60s).
private final class SystemLookupCache: @unchecked Sendable {
    private let lock = NSLock()
    private var defaultBrowser: (name: String, expiresAt: CFAbsoluteTime)?
    private var appURLs: [String: (url: URL, expiresAt: CFAbsoluteTime)] = [:]

    func getBrowserName(loader: () -> String) -> String {
        let now = CFAbsoluteTimeGetCurrent()
        if let cached = lock.withLock({ defaultBrowser }), now < cached.expiresAt {
            return cached.name
        }
        let fresh = loader()
        lock.withLock {
            defaultBrowser = (fresh, now + 30.0)
        }
        return fresh
    }

    func getAppURL(key: String, loader: () -> URL?) -> URL? {
        let now = CFAbsoluteTimeGetCurrent()
        if let cached = lock.withLock({ appURLs[key] }),
           now < cached.expiresAt,
           FileManager.default.fileExists(atPath: cached.url.path) {
            return cached.url
        }
        guard let fresh = loader() else {
            lock.withLock { _ = appURLs.removeValue(forKey: key) }
            return nil
        }
        lock.withLock {
            if appURLs.count > 128 {
                appURLs.removeAll(keepingCapacity: true)
            }
            appURLs[key] = (fresh, now + 60.0)
        }
        return fresh
    }
}

/// Serialized, precompiled `NSAppleScript` runner for bulk browser tab inspection & O(1) tab actions.
/// Runs exclusively on one dedicated serial queue (AppleScript's Component Manager is not thread-safe)
/// and passes all dynamic arguments strictly out-of-band via `NSAppleEventDescriptor` subroutines.
private final class PrecompiledBrowserAppleScriptRunner: @unchecked Sendable {
    static let shared = PrecompiledBrowserAppleScriptRunner()

    private let queue = DispatchQueue(label: "com.jarvis.applescript", qos: .userInitiated)
    private var compiledCache: [String: NSAppleScript] = [:]

    private init() {}

    struct BulkTabSnapshot: Sendable {
        let windows: [[String]]
        let activeURL: String
    }

    private enum BrowserKind: String {
        case safari = "Safari"
        case chrome = "Google Chrome"
        case brave = "Brave Browser"
        case arc = "Arc"

        var activeTabTerm: String {
            self == .safari ? "current tab" : "active tab"
        }

        var unminimizeProp: String {
            (self == .chrome || self == .brave) ? "minimized" : "miniaturized"
        }
    }

    private func compiledScript(cacheKey: String, source: String) -> NSAppleScript? {
        if let existing = compiledCache[cacheKey] {
            return existing
        }
        guard let script = NSAppleScript(source: source) else { return nil }
        var compileError: NSDictionary?
        guard script.compileAndReturnError(&compileError) else { return nil }
        compiledCache[cacheKey] = script
        return script
    }

    private func invokeSubroutine(
        script: NSAppleScript,
        lowercaseHandlerName: String,
        arguments: [NSAppleEventDescriptor]
    ) -> NSAppleEventDescriptor? {
        // AppleScript stores compiled subroutine names lowercased (TN2084).
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(0x61736372), // kASAppleScriptSuite ('ascr')
            eventID: AEEventID(0x70736272),           // kASSubroutineEvent ('psbr')
            targetDescriptor: NSAppleEventDescriptor.null(),
            returnID: AEReturnID(-1),                 // kAutoGenerateReturnID
            transactionID: AETransactionID(0)         // kAnyTransactionID
        )
        event.setParam(
            NSAppleEventDescriptor(string: lowercaseHandlerName),
            forKeyword: AEKeyword(0x736E616D)         // keyASSubroutineName ('snam')
        )
        let paramList = NSAppleEventDescriptor.list()
        for (idx, desc) in arguments.enumerated() {
            paramList.insert(desc, at: idx + 1)
        }
        event.setParam(paramList, forKeyword: AEKeyword(0x2D2D2D2D)) // keyDirectObject ('----')

        var errDict: NSDictionary?
        let result = script.executeAppleEvent(event, error: &errDict)
        if errDict != nil {
            return nil
        }
        return result
    }

    func fetchBulkTabSnapshot(browser: String) async -> BulkTabSnapshot? {
        guard let kind = BrowserKind(rawValue: browser) else { return nil }
        return await withCheckedContinuation { cont in
            queue.async {
                let source = """
                with timeout of 2 seconds
                    tell application "\(kind.rawValue)"
                        if (count of windows) = 0 then return {{}, ""}
                        set allURLs to URL of every tab of every window
                        set activeURL to ""
                        try
                            set activeURL to (URL of \(kind.activeTabTerm) of front window) as text
                        end try
                        return {allURLs, activeURL}
                    end tell
                end timeout
                """
                guard let script = self.compiledScript(cacheKey: "list:\(kind.rawValue)", source: source) else {
                    cont.resume(returning: nil)
                    return
                }
                var errDict: NSDictionary?
                let res = script.executeAndReturnError(&errDict)
                guard errDict == nil, res.numberOfItems >= 2 else {
                    cont.resume(returning: nil)
                    return
                }
                var windows: [[String]] = []
                if let winListDesc = res.atIndex(1) {
                    let winCount = winListDesc.numberOfItems
                    if winCount > 0 {
                        windows.reserveCapacity(winCount)
                        for wIdx in 1...winCount {
                            var tabURLs: [String] = []
                            if let tabsDesc = winListDesc.atIndex(wIdx) {
                                let tabCount = tabsDesc.numberOfItems
                                if tabCount > 0 {
                                    tabURLs.reserveCapacity(tabCount)
                                    for tIdx in 1...tabCount {
                                        tabURLs.append(tabsDesc.atIndex(tIdx)?.stringValue ?? "")
                                    }
                                } else if let single = tabsDesc.stringValue {
                                    tabURLs.append(single)
                                }
                            }
                            windows.append(tabURLs)
                        }
                    }
                }
                let activeURL = res.atIndex(2)?.stringValue ?? ""
                cont.resume(returning: BulkTabSnapshot(windows: windows, activeURL: activeURL))
            }
        }
    }

    func focusTab(
        browser: String,
        windowIndex: Int,
        tabIndex: Int,
        targetURL: String,
        keepPath: Bool,
        activateBrowser: Bool
    ) async -> Bool {
        guard let kind = BrowserKind(rawValue: browser) else { return false }
        return await withCheckedContinuation { cont in
            queue.async {
                let selectBody: String
                switch kind {
                case .safari:
                    selectBody = """
                        set w to window wIdx
                        set t to tab tIdx of w
                        set current tab of w to t
                        if keepPath is 0 then
                            if ((URL of t) as text) is not targetURL then
                                set URL of t to targetURL
                            end if
                        end if
                    """
                case .arc:
                    selectBody = """
                        set w to window wIdx
                        set t to tab tIdx of w
                        select t
                        if keepPath is 0 then
                            if ((URL of t) as text) is not targetURL then
                                set URL of t to targetURL
                            end if
                        end if
                    """
                case .chrome, .brave:
                    selectBody = """
                        set w to window wIdx
                        set active tab index of w to tIdx
                        if keepPath is 0 then
                            if ((URL of tab tIdx of w) as text) is not targetURL then
                                set URL of tab tIdx of w to targetURL
                            end if
                        end if
                    """
                }
                let source = """
                on focustab(wIdx, tIdx, targetURL, keepPath, shouldActivate)
                    with timeout of 2 seconds
                        tell application "\(kind.rawValue)"
                            \(selectBody)
                            if shouldActivate is 1 then
                                try
                                    set \(kind.unminimizeProp) of w to false
                                end try
                                set index of w to 1
                                activate
                            end if
                            return "REUSED"
                        end tell
                    end timeout
                end focustab
                """
                guard let script = self.compiledScript(cacheKey: "focus:\(kind.rawValue)", source: source) else {
                    cont.resume(returning: false)
                    return
                }
                let out = self.invokeSubroutine(
                    script: script,
                    lowercaseHandlerName: "focustab",
                    arguments: [
                        NSAppleEventDescriptor(int32: Int32(windowIndex)),
                        NSAppleEventDescriptor(int32: Int32(tabIndex)),
                        NSAppleEventDescriptor(string: targetURL),
                        NSAppleEventDescriptor(int32: keepPath ? 1 : 0),
                        NSAppleEventDescriptor(int32: activateBrowser ? 1 : 0)
                    ]
                )
                cont.resume(returning: out?.stringValue == "REUSED")
            }
        }
    }

    func replaceActiveTab(browser: String, targetURL: String, activateBrowser: Bool) async -> Bool {
        guard let kind = BrowserKind(rawValue: browser) else { return false }
        return await withCheckedContinuation { cont in
            queue.async {
                let source = """
                on replaceactivetab(targetURL, shouldActivate)
                    with timeout of 2 seconds
                        tell application "\(kind.rawValue)"
                            set URL of \(kind.activeTabTerm) of front window to targetURL
                            if shouldActivate is 1 then
                                try
                                    set \(kind.unminimizeProp) of front window to false
                                end try
                                activate
                            end if
                            return "REPLACED"
                        end tell
                    end timeout
                end replaceactivetab
                """
                guard let script = self.compiledScript(cacheKey: "replace:\(kind.rawValue)", source: source) else {
                    cont.resume(returning: false)
                    return
                }
                let out = self.invokeSubroutine(
                    script: script,
                    lowercaseHandlerName: "replaceactivetab",
                    arguments: [
                        NSAppleEventDescriptor(string: targetURL),
                        NSAppleEventDescriptor(int32: activateBrowser ? 1 : 0)
                    ]
                )
                cont.resume(returning: out?.stringValue == "REPLACED")
            }
        }
    }

    func openNewTabInExistingWindow(browser: String, targetURL: String, activateBrowser: Bool) async -> Bool {
        guard let kind = BrowserKind(rawValue: browser) else { return false }
        return await withCheckedContinuation { cont in
            queue.async {
                let makeTabBody: String
                switch kind {
                case .safari:
                    makeTabBody = """
                        set newTab to (make new tab at end of tabs of w with properties {URL:targetURL})
                        set current tab of w to newTab
                    """
                case .arc:
                    makeTabBody = """
                        tell w
                            make new tab with properties {URL:targetURL}
                        end tell
                    """
                case .chrome, .brave:
                    makeTabBody = """
                        make new tab at end of tabs of w with properties {URL:targetURL}
                        set active tab index of w to (count of tabs of w)
                    """
                }
                let zeroWindowBody: String
                switch kind {
                case .safari:
                    zeroWindowBody = """
                        make new document with properties {URL:targetURL}
                        if shouldActivate is 1 then
                            activate
                        end if
                        return "OPENED_IN_EXISTING"
                    """
                case .chrome, .brave:
                    zeroWindowBody = """
                        make new window
                        set w to front window
                        set URL of active tab of w to targetURL
                        if shouldActivate is 1 then
                            set index of w to 1
                            activate
                        end if
                        return "OPENED_IN_EXISTING"
                    """
                case .arc:
                    zeroWindowBody = """
                        return "NO_WINDOW"
                    """
                }
                let source = """
                on openinexisting(targetURL, shouldActivate)
                    with timeout of 2 seconds
                        tell application "\(kind.rawValue)"
                            if (count of windows) is 0 then
                                \(zeroWindowBody)
                            end if
                            set w to front window
                            if shouldActivate is 1 then
                                try
                                    set \(kind.unminimizeProp) of w to false
                                end try
                            end if
                            \(makeTabBody)
                            if shouldActivate is 1 then
                                set index of w to 1
                                activate
                            end if
                            return "OPENED_IN_EXISTING"
                        end tell
                    end timeout
                end openinexisting
                """
                guard let script = self.compiledScript(cacheKey: "newtab:\(kind.rawValue)", source: source) else {
                    cont.resume(returning: false)
                    return
                }
                let out = self.invokeSubroutine(
                    script: script,
                    lowercaseHandlerName: "openinexisting",
                    arguments: [
                        NSAppleEventDescriptor(string: targetURL),
                        NSAppleEventDescriptor(int32: activateBrowser ? 1 : 0)
                    ]
                )
                cont.resume(returning: out?.stringValue == "OPENED_IN_EXISTING")
            }
        }
    }

    func closeTab(browser: String, windowIndex: Int, tabIndex: Int) async -> Bool {
        guard let kind = BrowserKind(rawValue: browser) else { return false }
        return await withCheckedContinuation { cont in
            queue.async {
                let source = """
                on closetab(wIdx, tIdx)
                    with timeout of 2 seconds
                        tell application "\(kind.rawValue)"
                            close tab tIdx of window wIdx
                            return "CLOSED"
                        end tell
                    end timeout
                end closetab
                """
                guard let script = self.compiledScript(cacheKey: "close:\(kind.rawValue)", source: source) else {
                    cont.resume(returning: false)
                    return
                }
                let out = self.invokeSubroutine(
                    script: script,
                    lowercaseHandlerName: "closetab",
                    arguments: [
                        NSAppleEventDescriptor(int32: Int32(windowIndex)),
                        NSAppleEventDescriptor(int32: Int32(tabIndex))
                    ]
                )
                cont.resume(returning: out?.stringValue == "CLOSED")
            }
        }
    }
}

/// Blazing-fast, security-hardened Tier-1 OS & Browser hands:
/// - App launching strictly scoped to trusted system/user Applications directories (60s TTL cache)
/// - URL opening restricted strictly to `http://` and `https://`
/// - Precompiled bulk `NSAppleScript` tab inspection on a dedicated serial queue with out-of-band AppleEvent params
/// - Sanitized `/bin/zsh -f -c` execution (no `~/.zshrc` secrets, concurrent pipe draining, safe UTF-8 decoding)
/// - Hardened Chrome/Arc/Brave CDP WebSocket bridge (loopback-only WS validation, stripped query tokens)
public actor SystemToolsEngine {
    public static let shared = SystemToolsEngine()
    private static let lookupCache = SystemLookupCache()

    private let noRedirectDelegate = LocalCDPNoRedirectDelegate()
    private let session: URLSession
    private var nextCDPRequestID: Int = 0

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.0
        cfg.timeoutIntervalForResource = 8.0
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg, delegate: noRedirectDelegate, delegateQueue: nil)
    }

    // MARK: - App, URL, Browser Detection & Clipboard

    public nonisolated static func defaultBrowserName() -> String {
        lookupCache.getBrowserName {
            guard let probeURL = URL(string: "https://example.com"),
                  let appURL = NSWorkspace.shared.urlForApplication(toOpen: probeURL) else {
                return "Safari"
            }
            return appURL.deletingPathExtension().lastPathComponent
        }
    }

    /// Resolve and launch an installed macOS app strictly from trusted Applications directories
    /// (never executes arbitrary paths in ~/Downloads or /tmp and never passes `-` flags to `/usr/bin/open`).
    public func openApp(_ name: String, excludedAppNames: Set<String> = []) async -> ToolExecResult {
        var trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ToolExecResult(ok: false, output: "Empty app name") }
        // Accept standard macOS system bundle paths like "/System/Applications/Utilities/Terminal.app"
        // by normalizing them to their clean app name (still strictly scoped to trusted Applications dirs).
        if (trimmed.hasPrefix("/Applications/") || trimmed.hasPrefix("/System/Applications/")),
           trimmed.hasSuffix(".app"),
           !trimmed.contains(".."),
           !trimmed.contains("\\"),
           !trimmed.contains("\0") {
            trimmed = URL(fileURLWithPath: trimmed).deletingPathExtension().lastPathComponent
        }
        if trimmed.hasPrefix("-")
            || trimmed.contains("/")
            || trimmed.contains("\\")
            || trimmed.contains("..")
            || trimmed.contains("\0") {
            return ToolExecResult(ok: false, output: "Blocked unsafe app target: \(trimmed)")
        }

        if !excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: trimmed, bundleID: "", userExcludedApps: excludedAppNames) {
            return ToolExecResult(ok: false, output: "Blocked launching Privacy Shield hidden app: \(trimmed)")
        }

        guard let appURL = Self.resolveTrustedAppURL(named: trimmed) else {
            return ToolExecResult(ok: false, output: "App not found in Applications: \(trimmed)")
        }

        if let bundle = Bundle(url: appURL),
           let bid = bundle.bundleIdentifier,
           PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid)
            || (!excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: trimmed, bundleID: bid, userExcludedApps: excludedAppNames)) {
            return ToolExecResult(ok: false, output: "Blocked launching protected app: \(trimmed)")
        }

        let displayName = appURL.deletingPathExtension().lastPathComponent
        return await Self.launchTrustedApp(at: appURL, displayName: displayName)
    }

    private nonisolated static func launchTrustedApp(at appURL: URL, displayName: String) async -> ToolExecResult {
        await withCheckedContinuation { cont in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                if let error {
                    cont.resume(returning: ToolExecResult(ok: false, output: "Could not open \(displayName): \(error.localizedDescription)"))
                } else {
                    cont.resume(returning: ToolExecResult(ok: true, output: "Opened \(displayName)"))
                }
            }
        }
    }

    private nonisolated static func resolveTrustedAppURL(named rawName: String) -> URL? {
        let cacheKey = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cacheKey.isEmpty else { return nil }
        return lookupCache.getAppURL(key: cacheKey) {
            let fm = FileManager.default
            let searchRoots: [URL] = [
                URL(fileURLWithPath: "/Applications", isDirectory: true),
                URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true),
                URL(fileURLWithPath: "/System/Applications", isDirectory: true),
                URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
                URL(fileURLWithPath: "/System/Library/CoreServices/Applications", isDirectory: true),
                fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
            ]
            return resolveAppBundleURL(named: rawName, inRoots: searchRoots)
        }
    }

    /// Resolves an `.app` bundle across trusted application roots, including depth-2 nested folders
    /// such as `/Applications/Utilities`, `/Applications/Adobe ...`, and JetBrains Toolbox directories.
    public nonisolated static func resolveAppBundleURL(named rawName: String, inRoots searchRoots: [URL]) -> URL? {
        let baseName = rawName.hasSuffix(".app") ? String(rawName.dropLast(4)) : rawName
        guard !baseName.isEmpty else { return nil }
        let fm = FileManager.default
        let targetLow = "\(baseName.lowercased()).app"

        // 1. Exact depth-1 bundle match in trusted roots
        for root in searchRoots {
            let candidate = root.appendingPathComponent("\(baseName).app", isDirectory: true)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        // 2. Case-insensitive depth-1 direct child match in trusted roots
        for root in searchRoots {
            if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                if let match = entries.first(where: { $0.lastPathComponent.lowercased() == targetLow }) {
                    return match
                }
            }
        }

        // 3. Depth-2 scan for nested `.app` bundles inside non-`.app` subdirectories (Utilities, Adobe, JetBrains, etc.)
        for root in searchRoots {
            guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
                continue
            }
            for entry in entries {
                if entry.pathExtension.lowercased() == "app" { continue }
                let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }

                let exactNested = entry.appendingPathComponent("\(baseName).app", isDirectory: true)
                if fm.fileExists(atPath: exactNested.path) {
                    return exactNested
                }
                if let subEntries = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
                   let nestedMatch = subEntries.first(where: { $0.lastPathComponent.lowercased() == targetLow }) {
                    return nestedMatch
                }
            }
        }

        return nil
    }

    private nonisolated static func openURLWithConfiguration(_ url: URL, activates: Bool) async -> Bool {
        await withCheckedContinuation { cont in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = activates
            NSWorkspace.shared.open(url, configuration: config) { _, error in
                cont.resume(returning: error == nil)
            }
        }
    }

    /// Opens a public HTTP(S) URL in the default browser — reusing & focusing an existing tab on the
    /// same domain via fast CDP (~3 ms, independent of AppleScript toggle) or bounded AppleScript.
    public func openURL(
        _ raw: String,
        allowTabReuse: Bool = true,
        activateBrowser: Bool = true,
        cdpPort: Int? = nil
    ) async -> ToolExecResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ToolExecResult(ok: false, output: "Blocked unsafe URL scheme: \(raw)")
        }

        if let rawHost = url.host?.lowercased(), !rawHost.isEmpty {
            let cleanHost = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
            let isRootNav = (url.path.isEmpty || url.path == "/") && url.query == nil && url.fragment == nil
            let browser = Self.defaultBrowserName()

            // Fast-path 1: Instant ~3 ms loopback CDP tab activation whenever CDP is enabled (independent of AppleScript!)
            if let port = cdpPort, isRootNav {
                if await activateCDPTab(matchingHost: cleanHost, port: port, browserName: browser, activateBrowser: activateBrowser) {
                    return ToolExecResult(
                        ok: true,
                        output: "Focused existing \(cleanHost) tab in \(browser) (reused, no duplicate tab)"
                    )
                }
            }

            // Cold-start Brave/Chrome cleanly BEFORE navigating so macOS `NSWorkspace.open(url)` never races
            // Chromium's startup `New tab` window (which otherwise spawns 2 windows with YouTube buried behind!).
            if allowTabReuse,
               activateBrowser,
               !Self.isBrowserRunning(named: browser),
               (browser == "Brave Browser" || browser == "Google Chrome") {
                let launched = await openApp(browser)
                if launched.ok {
                    for _ in 0..<14 {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        if let snap = await PrecompiledBrowserAppleScriptRunner.shared.fetchBulkTabSnapshot(browser: browser),
                           !snap.windows.isEmpty {
                            break
                        }
                    }
                }
            }

            // Fast-path 2: AppleScript tab reuse ONLY when AppleScript/Shell is enabled and browser is running
            if allowTabReuse,
               Self.isBrowserRunning(named: browser),
               (browser == "Brave Browser" || browser == "Google Chrome" || browser == "Safari" || browser == "Arc") {
                let reuseResult = await focusOrReuseExistingTab(
                    browser: browser,
                    host: cleanHost,
                    targetURL: normalized,
                    keepExistingPathIfRoot: isRootNav,
                    activateBrowser: activateBrowser
                )
                if reuseResult == .focusedOrNavigatedSameHost {
                    return ToolExecResult(
                        ok: true,
                        output: isRootNav
                            ? "Focused existing \(cleanHost) tab in \(browser) (reused, no duplicate tab)"
                            : "Navigated existing \(cleanHost) tab to \(normalized) in \(browser)"
                    )
                } else if reuseResult == .replacedDisposableTab {
                    return ToolExecResult(
                        ok: true,
                        output: "Navigated active search/new tab to \(normalized) in \(browser) (no extra tab)"
                    )
                }
                // Always open a new tab inside the existing browser window instead of letting NSWorkspace spawn a 2nd window!
                if await PrecompiledBrowserAppleScriptRunner.shared.openNewTabInExistingWindow(
                    browser: browser,
                    targetURL: normalized,
                    activateBrowser: activateBrowser
                ) {
                    return ToolExecResult(
                        ok: true,
                        output: "Opened \(normalized) in existing \(browser) window"
                    )
                }
            }
        }

        let ok = await Self.openURLWithConfiguration(url, activates: activateBrowser)
        return ToolExecResult(ok: ok, output: ok ? "Opened \(normalized)" : "Failed to open \(normalized)")
    }

    /// Gracefully terminates a running macOS app (<5 ms, $0) via `NSRunningApplication.terminate()`,
    /// refusing to terminate Finder, Jarvis itself, or Privacy Shield protected apps.
    public nonisolated func closeApp(_ appName: String, excludedAppNames: Set<String> = []) -> ToolExecResult {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("\\"), !trimmed.hasPrefix("-") else {
            return ToolExecResult(ok: false, output: "Invalid app name: \(appName)")
        }
        let low = trimmed.lowercased()
        if low == "finder" || low == "jarvis" || low == "benson" {
            return ToolExecResult(ok: false, output: "Blocked closing protected system/self app: \(trimmed)")
        }
        if !excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: trimmed, bundleID: "", userExcludedApps: excludedAppNames) {
            return ToolExecResult(ok: false, output: "Blocked closing Privacy Shield app: \(trimmed)")
        }

        let running = NSWorkspace.shared.runningApplications
        guard let target = running.first(where: { app in
            let name = app.localizedName ?? ""
            let bundleBase = app.bundleURL?.deletingPathExtension().lastPathComponent ?? ""
            return name.caseInsensitiveCompare(trimmed) == .orderedSame
                || bundleBase.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            return ToolExecResult(ok: false, output: "\(trimmed) is not running")
        }

        let bid = target.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid)
            || (!excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: target.localizedName ?? trimmed, bundleID: bid, userExcludedApps: excludedAppNames)) {
            return ToolExecResult(ok: false, output: "Blocked closing protected app: \(trimmed)")
        }

        let ok = target.terminate()
        let display = target.localizedName ?? trimmed
        return ToolExecResult(ok: ok, output: ok ? "Closed \(display)" : "Could not close \(display)")
    }

    /// Closes an open browser tab matching a website's exact domain (CDP fast-path or timeout-bounded AppleScript).
    public func closeBrowserTab(
        matchingURL raw: String,
        allowAppleScript: Bool = true,
        cdpPort: Int? = nil
    ) async -> ToolExecResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: normalized),
              let rawHost = url.host?.lowercased(), !rawHost.isEmpty else {
            return ToolExecResult(ok: false, output: "Invalid URL for tab close: \(raw)")
        }
        let cleanHost = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let browser = Self.defaultBrowserName()

        // Fast-path 1: Loopback CDP tab close (~3 ms)
        if let port = cdpPort {
            let safePort = Self.clampedPort(port)
            let tabs = await listCDPTabs(port: safePort)
            if let match = tabs.first(where: { Self.tabURLMatchesHost($0.url, targetHost: cleanHost) }),
               Self.isValidCDPTabID(match.id),
               let closeURL = URL(string: "http://127.0.0.1:\(safePort)/json/close/\(match.id)") {
                if let (_, resp) = try? await session.data(from: closeURL),
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode) {
                    return ToolExecResult(ok: true, output: "Closed \(cleanHost) tab in \(browser)")
                }
            }
        }

        // Fast-path 2: Bulk precompiled NSAppleScript tab scan + exact-hostname close (~8 ms, zero process fork)
        guard allowAppleScript,
              Self.isBrowserRunning(named: browser),
              (browser == "Brave Browser" || browser == "Google Chrome" || browser == "Safari" || browser == "Arc") else {
            return ToolExecResult(ok: false, output: "No matching \(cleanHost) tab closed")
        }

        if let snap = await PrecompiledBrowserAppleScriptRunner.shared.fetchBulkTabSnapshot(browser: browser) {
            for (wZeroIdx, tabs) in snap.windows.enumerated() {
                for tZeroIdx in stride(from: tabs.count - 1, through: 0, by: -1) {
                    if Self.tabURLMatchesHost(tabs[tZeroIdx], targetHost: cleanHost) {
                        let closed = await PrecompiledBrowserAppleScriptRunner.shared.closeTab(
                            browser: browser,
                            windowIndex: wZeroIdx + 1,
                            tabIndex: tZeroIdx + 1
                        )
                        return ToolExecResult(
                            ok: closed,
                            output: closed ? "Closed \(cleanHost) tab in \(browser)" : "No open \(cleanHost) tab found in \(browser)"
                        )
                    }
                }
            }
            return ToolExecResult(ok: false, output: "No open \(cleanHost) tab found in \(browser)")
        }
        return ToolExecResult(ok: false, output: "No open \(cleanHost) tab found in \(browser)")
    }

    private nonisolated static func isBrowserRunning(named browser: String) -> Bool {
        let bid: String?
        switch browser {
        case "Brave Browser": bid = "com.brave.Browser"
        case "Google Chrome": bid = "com.google.Chrome"
        case "Safari": bid = "com.apple.Safari"
        case "Arc": bid = "company.thebrowser.Browser"
        default: bid = nil
        }
        if let bid {
            return !NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty
        }
        return NSWorkspace.shared.runningApplications.contains { $0.localizedName == browser }
    }

    private func activateCDPTab(matchingHost cleanHost: String, port: Int, browserName: String, activateBrowser: Bool) async -> Bool {
        let safePort = Self.clampedPort(port)
        let tabs = await listCDPTabs(port: safePort)
        guard let match = tabs.first(where: { Self.tabURLMatchesHost($0.url, targetHost: cleanHost) }),
              let activateURL = URL(string: "http://127.0.0.1:\(safePort)/json/activate/\(match.id)") else {
            return false
        }
        do {
            let (_, resp) = try await session.data(from: activateURL)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return false }
            if activateBrowser {
                for app in NSWorkspace.shared.runningApplications where app.localizedName == browserName {
                    app.activate()
                    break
                }
            }
            return true
        } catch {
            return false
        }
    }

    private enum TabReuseOutcome: Sendable {
        case miss
        case focusedOrNavigatedSameHost
        case replacedDisposableTab
    }

    /// Exact normalized hostname match (strips optional leading `www.` or `m.` —
    /// prevents `"google.com"` from hijacking `"mail.google.com"` / `"docs.google.com"` and `"x.com"` from `"netflix.com"`).
    public nonisolated static func tabURLMatchesHost(_ rawURL: String, targetHost: String) -> Bool {
        func normalizeHost(_ host: String) -> String {
            var low = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low.hasPrefix("www.") {
                let rest = low.dropFirst(4)
                if rest.contains(".") { low = String(rest) }
            } else if low.hasPrefix("m.") {
                let rest = low.dropFirst(2)
                if rest.contains(".") { low = String(rest) }
            }
            return low
        }
        let normTarget = normalizeHost(targetHost)
        guard !normTarget.isEmpty,
              let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let rawHost = url.host,
              !rawHost.isEmpty else {
            return false
        }
        return normalizeHost(rawHost) == normTarget
    }

    /// True for search-results pages and blank New Tab pages that `open_url` should navigate in place
    /// instead of leaving behind an orphaned Google Search / blank tab.
    public nonisolated static func isDisposableBrowserTabURL(_ rawURL: String) -> Bool {
        let low = rawURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low.isEmpty { return true }
        let blankPrefixes = ["chrome://newtab", "brave://newtab", "about:blank", "favorites://", "arc://newtab"]
        if blankPrefixes.contains(where: { low.hasPrefix($0) }) { return true }
        let searchMarkers = ["google.com/search", "bing.com/search", "duckduckgo.com/?q=", "search.brave.com/search"]
        return searchMarkers.contains(where: { low.contains($0) })
    }

    private func focusOrReuseExistingTab(
        browser: String,
        host: String,
        targetURL: String,
        keepExistingPathIfRoot: Bool,
        activateBrowser: Bool
    ) async -> TabReuseOutcome {
        // Bulk 1-IPC `URL of every tab of every window` via precompiled NSAppleScript on serial queue,
        // pure-Swift exact hostname boundary matching, then O(1) out-of-band AppleEvent subroutine call!
        guard let snap = await PrecompiledBrowserAppleScriptRunner.shared.fetchBulkTabSnapshot(browser: browser),
              !snap.windows.isEmpty else {
            return .miss
        }

        // 1. Always check the FRONT window (window 1) first so multi-window users stay in the window they're looking at!
        if let frontTabs = snap.windows.first {
            for (tZeroIdx, tabURL) in frontTabs.enumerated() {
                if Self.tabURLMatchesHost(tabURL, targetHost: host) {
                    let ok = await PrecompiledBrowserAppleScriptRunner.shared.focusTab(
                        browser: browser,
                        windowIndex: 1,
                        tabIndex: tZeroIdx + 1,
                        targetURL: targetURL,
                        keepPath: keepExistingPathIfRoot,
                        activateBrowser: activateBrowser
                    )
                    return ok ? .focusedOrNavigatedSameHost : .miss
                }
            }
        }

        // 2. If the front window's active tab is a blank New Tab or search page, navigate it in place
        // instead of jumping away to a different background browser window!
        if Self.isDisposableBrowserTabURL(snap.activeURL) {
            let ok = await PrecompiledBrowserAppleScriptRunner.shared.replaceActiveTab(
                browser: browser,
                targetURL: targetURL,
                activateBrowser: activateBrowser
            )
            return ok ? .replacedDisposableTab : .miss
        }

        // 3. If the user is ALREADY actively inside this browser, stay in their front window (open a new tab there
        // via `openNewTabInExistingWindow`) instead of silently opening/focusing a tab in a different browser window!
        let frontAppName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        if frontAppName.caseInsensitiveCompare(browser) == .orderedSame {
            return .miss
        }

        // 4. Otherwise (browser was in the background), reuse a matching tab in any other open window.
        for wZeroIdx in 1..<snap.windows.count {
            for (tZeroIdx, tabURL) in snap.windows[wZeroIdx].enumerated() {
                if Self.tabURLMatchesHost(tabURL, targetHost: host) {
                    let ok = await PrecompiledBrowserAppleScriptRunner.shared.focusTab(
                        browser: browser,
                        windowIndex: wZeroIdx + 1,
                        tabIndex: tZeroIdx + 1,
                        targetURL: targetURL,
                        keepPath: keepExistingPathIfRoot,
                        activateBrowser: activateBrowser
                    )
                    return ok ? .focusedOrNavigatedSameHost : .miss
                }
            }
        }
        return .miss
    }

    @MainActor
    public func setClipboard(_ text: String) -> ToolExecResult {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return ToolExecResult(ok: true, output: "Copied \(text.count) chars to clipboard")
    }

    @MainActor
    public func getClipboard() -> String {
        String((NSPasteboard.general.string(forType: .string) ?? "").prefix(2000))
    }

    /// C6 Privacy Guard: strictly detects concealed / transient / auto-generated / 1Password pasteboard markers
    /// so password-manager secrets are NEVER read or forwarded!
    public nonisolated static func isPasteboardConcealed(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        let forbiddenExact: Set<String> = [
            "org.nspasteboard.concealedtype",
            "org.nspasteboard.transienttype",
            "org.nspasteboard.autogeneratedtype",
            "com.agilebits.onepassword"
        ]
        for t in types {
            let low = t.rawValue.lowercased()
            if forbiddenExact.contains(low) || low.contains("onepassword") || low.contains("concealedtype") {
                return true
            }
        }
        return false
    }

    /// C6: On-demand safe clipboard read — strictly skips concealed/password-manager items and redacts secrets.
    @MainActor
    public func getClipboardIfSafe() -> String? {
        let pb = NSPasteboard.general
        guard !Self.isPasteboardConcealed(pb.types ?? []) else { return nil }
        guard let raw = pb.string(forType: .string) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(PrivacyRedactor.redactText(trimmed).prefix(2000))
    }

    /// C6: On-demand Finder selected file/folder paths (only called when Finder is frontmost and user mentions files/selection).
    public func getFinderSelectedPaths() async -> [String] {
        let script = """
        with timeout of 2 seconds
            tell application "Finder"
                set sel to selection
                set outList to {}
                repeat with itemRef in sel
                    try
                        set end of outList to POSIX path of (itemRef as alias)
                    end try
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outList as text
            end tell
        end timeout
        """
        let res = await runAppleScript(script, timeoutSeconds: 2.5)
        guard res.ok, !res.output.isEmpty, res.output != "OK" else { return [] }
        return res.output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { PrivacyRedactor.redactText(String($0).trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }
            .prefix(12)
            .map { $0 }
    }

    // MARK: - AppleScript & Sanitized Shell (Timeout + Output Capped, No RC Secret Inheritance)

    public func runAppleScript(_ script: String, arguments: [String] = [], timeoutSeconds: Double = 8.0) async -> ToolExecResult {
        var args = ["-e", script]
        if !arguments.isEmpty {
            args.append("--")
            args.append(contentsOf: arguments)
        }
        return await runProcess(executable: "/usr/bin/osascript", arguments: args, timeoutSeconds: timeoutSeconds)
    }

    /// Runs `/bin/zsh -f -c` (`-f` skips ~/.zshrc & ~/.zprofile so user API/cloud env secrets are NEVER inherited).
    public func runShell(_ command: String, timeoutSeconds: Double = 15.0) async -> ToolExecResult {
        await runProcess(
            executable: "/bin/zsh",
            arguments: ["-f", "-c", command],
            timeoutSeconds: timeoutSeconds,
            sanitizedEnvironment: true
        )
    }

    private nonisolated func runProcess(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double,
        sanitizedEnvironment: Bool = false
    ) async -> ToolExecResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments

                if sanitizedEnvironment {
                    proc.environment = [
                        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                        "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                        "LANG": "en_US.UTF-8",
                        "TERM": "dumb"
                    ]
                }

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                let outBuf = CappedPipeBuffer(maxBytes: 16_384)
                let errBuf = CappedPipeBuffer(maxBytes: 4_096)

                // Drain stdout & stderr concurrently during execution to avoid 64 KB pipe buffer deadlocks.
                outPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        outBuf.append(chunk)
                    }
                }
                errPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        errBuf.append(chunk)
                    }
                }

                let sema = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in sema.signal() }

                do {
                    try proc.run()
                } catch {
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    cont.resume(returning: ToolExecResult(ok: false, output: error.localizedDescription))
                    return
                }

                let deadline = DispatchTime.now() + timeoutSeconds
                if sema.wait(timeout: deadline) == .timedOut {
                    proc.terminate()
                    _ = sema.wait(timeout: .now() + 0.5)
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    cont.resume(returning: ToolExecResult(ok: false, output: "Timed out after \(Int(timeoutSeconds))s"))
                    return
                }

                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                outBuf.append(outPipe.fileHandleForReading.readDataToEndOfFile())
                errBuf.append(errPipe.fileHandleForReading.readDataToEndOfFile())

                let outStr = String(decoding: outBuf.snapshot().prefix(6000), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let errStr = String(decoding: errBuf.snapshot().prefix(2000), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let combined = [outStr, errStr.isEmpty ? nil : "stderr: \(errStr)"].compactMap { $0 }.joined(separator: "\n")
                cont.resume(returning: ToolExecResult(ok: proc.terminationStatus == 0, output: combined.isEmpty ? "OK" : combined))
            }
        }
    }

    // MARK: - Hardened Chrome / Arc / Brave CDP Bridge

    public struct CDPTab: Sendable, Decodable {
        public let id: String
        public let title: String
        public let url: String
        public let type: String
        public let webSocketDebuggerUrl: String?
    }

    private nonisolated static func clampedPort(_ port: Int) -> Int {
        min(max(port, 1024), 65535)
    }

    public nonisolated static func isValidLocalCDPWebSocketURL(_ url: URL, expectedPort: Int) -> Bool {
        guard url.scheme?.lowercased() == "ws",
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1",
              url.port == clampedPort(expectedPort),
              url.path.hasPrefix("/devtools/page/") else {
            return false
        }
        return true
    }

    /// Strip query strings & fragments from tab URLs so OAuth codes / magic links never leak to the LLM.
    public nonisolated static func sanitizedTabURL(_ raw: String) -> String {
        guard var comps = URLComponents(string: raw) else {
            return String(raw.prefix(60))
        }
        comps.query = nil
        comps.fragment = nil
        comps.user = nil
        comps.password = nil
        return String((comps.string ?? raw).prefix(70))
    }

    public func listCDPTabs(port: Int = 9222) async -> [CDPTab] {
        let safePort = Self.clampedPort(port)
        guard let url = URL(string: "http://127.0.0.1:\(safePort)/json") else { return [] }
        do {
            let (data, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { return [] }
            let tabs = try JSONDecoder().decode([CDPTab].self, from: data)
            return tabs.filter { $0.type == "page" }
        } catch {
            return []
        }
    }

    public func cdpSummary(port: Int = 9222) async -> String? {
        let safePort = Self.clampedPort(port)
        let tabs = await listCDPTabs(port: safePort)
        guard !tabs.isEmpty else { return nil }
        let lines = tabs.prefix(12).enumerated().map { idx, t in
            "  Tab \(idx + 1): \"\(t.title.prefix(50))\" (\(Self.sanitizedTabURL(t.url)))"
        }
        return "Browser CDP Tabs (port \(safePort)):\n" + lines.joined(separator: "\n")
    }

    /// Select the most relevant active browser page tab (matching focused window title if available,
    /// then preferring real HTTP(S) web pages over `devtools://` or `chrome-extension://` tabs).
    public nonisolated static func selectBestCDPTab(
        from tabs: [CDPTab],
        expectedPort: Int,
        preferredTitle: String? = nil
    ) -> CDPTab? {
        let validPages = tabs.filter { tab in
            guard tab.type == "page",
                  let wsRaw = tab.webSocketDebuggerUrl,
                  let wsURL = URL(string: wsRaw),
                  isValidLocalCDPWebSocketURL(wsURL, expectedPort: expectedPort) else {
                return false
            }
            return true
        }
        guard !validPages.isEmpty else { return nil }

        if let pref = preferredTitle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !pref.isEmpty {
            if let exact = validPages.first(where: { !$0.title.isEmpty && $0.title.lowercased() == pref }) {
                return exact
            }
            if let matched = validPages.first(where: {
                let t = $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !t.isEmpty && (pref.contains(t) || t.contains(pref))
            }) {
                return matched
            }
        }

        if let webTab = validPages.first(where: { tab in
            let low = tab.url.lowercased()
            return low.hasPrefix("https://") || low.hasPrefix("http://")
        }) {
            return webTab
        }
        return validPages.first
    }

    /// Match a CDP WebSocket JSON-RPC response strictly by `id` (returning `nil` for unsolicited CDP events).
    public nonisolated static func extractCDPResponse(
        from rawText: String,
        expectedID: Int,
        maxOutputChars: Int = 3000
    ) -> (ok: Bool, output: String)? {
        guard let data = rawText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msgID = (obj["id"] as? NSNumber)?.intValue,
              msgID == expectedID else {
            return nil
        }
        if let errObj = obj["error"] as? [String: Any] {
            let msg = (errObj["message"] as? String) ?? String(rawText.prefix(500))
            return (false, "CDP error: \(msg)")
        }
        if let resObj = obj["result"] as? [String: Any],
           let exc = resObj["exceptionDetails"] as? [String: Any] {
            let excText = (exc["text"] as? String) ?? String(rawText.prefix(500))
            return (false, "JS exception: \(excText)")
        }
        let capped = max(256, maxOutputChars)
        return (true, rawText.count > capped ? String(rawText.prefix(capped)) : rawText)
    }

    private nonisolated static func runCDPWebSocketEval(
        task: URLSessionWebSocketTask,
        payloadString: String,
        expectedID: Int,
        timeoutSeconds: Double = 3.0,
        maxOutputChars: Int = 3000
    ) async -> ToolExecResult? {
        // Default URLSessionWebSocketTask max message size is 1 MB; allow up to 8 MB for base64 viewport screenshots.
        task.maximumMessageSize = max(task.maximumMessageSize, 8 * 1024 * 1024)
        let taskBox = SendableBox(task)
        let timedOut = AtomicFlag()
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        return await withTaskGroup(of: ToolExecResult?.self) { group in
            group.addTask {
                do {
                    try await taskBox.value.send(.string(payloadString))
                    while !Task.isCancelled {
                        let msg = try await taskBox.value.receive()
                        let rawText: String
                        switch msg {
                        case .string(let s):
                            rawText = s
                        case .data(let d):
                            rawText = String(decoding: d, as: UTF8.self)
                        @unknown default:
                            continue
                        }
                        if let matched = Self.extractCDPResponse(
                            from: rawText,
                            expectedID: expectedID,
                            maxOutputChars: maxOutputChars
                        ) {
                            return ToolExecResult(ok: matched.ok, output: matched.output)
                        }
                    }
                } catch {
                    if timedOut.isSet() {
                        return ToolExecResult(ok: false, output: "CDP eval timed out after \(Int(timeoutSeconds))s")
                    }
                    return nil
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return nil }
                timedOut.setTrue()
                taskBox.value.cancel(with: .goingAway, reason: nil)
                return ToolExecResult(ok: false, output: "CDP eval timed out after \(Int(timeoutSeconds))s")
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Evaluate JavaScript in the active browser tab via validated loopback CDP WebSocket
    /// (with active-tab matching, strict JSON-RPC `id` filtering, 3s timeout, and optional AppleScript fallback).
    public func browserEvalJS(
        _ js: String,
        port: Int = 9222,
        allowAppleScriptFallback: Bool = false,
        preferredWindowTitle: String? = nil
    ) async -> ToolExecResult {
        guard !js.contains("\0") else {
            return ToolExecResult(ok: false, output: "Blocked JS containing NUL byte")
        }

        let safePort = Self.clampedPort(port)
        let tabs = await listCDPTabs(port: safePort)
        if let targetTab = Self.selectBestCDPTab(from: tabs, expectedPort: safePort, preferredTitle: preferredWindowTitle),
           let wsRaw = targetTab.webSocketDebuggerUrl,
           let wsURL = URL(string: wsRaw) {
            nextCDPRequestID = (nextCDPRequestID % 900_000) + 1
            let reqID = nextCDPRequestID
            let payload: [String: Any] = [
                "id": reqID,
                "method": "Runtime.evaluate",
                "params": ["expression": js, "returnByValue": true, "awaitPromise": true]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let str = String(data: data, encoding: .utf8) {
                let task = session.webSocketTask(with: wsURL)
                if let res = await Self.runCDPWebSocketEval(task: task, payloadString: str, expectedID: reqID, timeoutSeconds: 3.0) {
                    return res
                }
            }
        }

        guard allowAppleScriptFallback else {
            return ToolExecResult(ok: false, output: "CDP unavailable and AppleScript fallback disabled")
        }

        // Pass `js` strictly out-of-band via `on run argv` — completely immune to AppleScript string/quote injection!
        let script = """
        on run argv
            set jsCode to item 1 of argv
            tell application "System Events" to set frontApp to name of first application process whose frontmost is true
            if frontApp is "Google Chrome" or frontApp is "Arc" or frontApp is "Brave Browser" then
                tell application frontApp to execute front window's active tab javascript jsCode
            else if frontApp is "Safari" then
                tell application "Safari" to do JavaScript jsCode in current tab of front window
            else
                error "No supported frontmost browser (or enable Chrome --remote-debugging-port=9222)"
            end if
        end run
        """
        return await runAppleScript(script, arguments: [js])
    }

    // MARK: - C3 + C13: Smart Browser DOM Snapshot & Zero-Hijack Background CDP Worker

    private func sendCDPCommand(
        method: String,
        params: [String: Any],
        port: Int = 9222,
        tabID: String? = nil,
        preferredWindowTitle: String? = nil,
        timeoutSeconds: Double = 3.0
    ) async -> (ok: Bool, rawJSON: [String: Any]?, rawOutput: String, tab: CDPTab?) {
        let safePort = Self.clampedPort(port)
        let tabs = await listCDPTabs(port: safePort)
        let targetTab: CDPTab?
        if let tabID, !tabID.isEmpty,
           let matched = tabs.first(where: {
               $0.id == tabID && $0.webSocketDebuggerUrl.flatMap(URL.init(string:)).map({ Self.isValidLocalCDPWebSocketURL($0, expectedPort: safePort) }) == true
           }) {
            targetTab = matched
        } else {
            targetTab = Self.selectBestCDPTab(from: tabs, expectedPort: safePort, preferredTitle: preferredWindowTitle)
        }
        guard let tab = targetTab,
              let wsRaw = tab.webSocketDebuggerUrl,
              let wsURL = URL(string: wsRaw),
              Self.isValidLocalCDPWebSocketURL(wsURL, expectedPort: safePort) else {
            return (false, nil, "No local CDP tab available", nil)
        }

        nextCDPRequestID = (nextCDPRequestID % 900_000) + 1
        let reqID = nextCDPRequestID
        let payload: [String: Any] = [
            "id": reqID,
            "method": method,
            "params": params
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: data, encoding: .utf8) else {
            return (false, nil, "Failed to encode CDP command", tab)
        }
        let task = session.webSocketTask(with: wsURL)
        // Parse full JSON up to 6 MB (so base64 Page.captureScreenshot and 40-element DOM snapshots don't truncate mid-JSON).
        guard let res = await Self.runCDPWebSocketEval(
            task: task,
            payloadString: str,
            expectedID: reqID,
            timeoutSeconds: timeoutSeconds,
            maxOutputChars: 6_000_000
        ) else {
            return (false, nil, "CDP command failed", tab)
        }
        let json = res.output.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (res.ok, json, String(res.output.prefix(3000)), tab)
    }

    /// C3: Compact read-only viewport DOM snapshot over loopback CDP (`Runtime.evaluate`) extracting visible
    /// interactive controls (`a, button, input, textarea, select, [role=button], [contenteditable=true]`,
    /// strictly skipping password fields!) with short label & viewport rect.
    public func captureCDPInteractiveDOM(
        port: Int = 9222,
        preferredWindowTitle: String? = nil,
        maxElements: Int = 40
    ) async -> String? {
        let cap = max(5, min(60, maxElements))
        let js = """
        (() => {
          const vw = window.innerWidth || 1280, vh = window.innerHeight || 800;
          const nodes = document.querySelectorAll('a,button,input,textarea,select,[role="button"],[contenteditable="true"]');
          const out = [];
          for (const el of nodes) {
            if (out.length >= \(cap)) break;
            if (el.tagName === 'INPUT' && (el.type || '').toLowerCase() === 'password') continue;
            const r = el.getBoundingClientRect();
            if (r.width < 6 || r.height < 6 || r.bottom < 0 || r.top > vh || r.right < 0 || r.left > vw) continue;
            const st = window.getComputedStyle(el);
            if (st.visibility === 'hidden' || st.display === 'none' || parseFloat(st.opacity) === 0) continue;
            const label = (el.getAttribute('aria-label') || el.innerText || el.getAttribute('placeholder') || el.getAttribute('title') || el.name || '').replace(/\\s+/g, ' ').trim().slice(0, 48);
            if (!label && el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA') continue;
            const tag = el.tagName.toLowerCase();
            out.push(`${tag} "${label}" @(${Math.round(r.left + r.width/2)},${Math.round(r.top + r.height/2)}) ${Math.round(r.width)}x${Math.round(r.height)}`);
          }
          return out.join('\\n');
        })()
        """
        let resp = await sendCDPCommand(
            method: "Runtime.evaluate",
            params: ["expression": js, "returnByValue": true],
            port: port,
            preferredWindowTitle: preferredWindowTitle,
            timeoutSeconds: 1.5
        )
        guard resp.ok,
              let resultObj = resp.rawJSON?["result"] as? [String: Any],
              let inner = resultObj["result"] as? [String: Any],
              let val = inner["value"] as? String else {
            return nil
        }
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return "Interactive Browser DOM (viewport CSS px — reference only; use screenshot px for click/annotate):\n" + String(trimmed.prefix(3500))
    }

    /// C13: Zero-hijack background browser screenshot via CDP `Page.captureScreenshot` (no focus steal!).
    public func cdpCaptureScreenshot(
        port: Int = 9222,
        tabID: String? = nil,
        preferredWindowTitle: String? = nil
    ) async -> (jpegData: Data, tabID: String, tabTitle: String)? {
        let resp = await sendCDPCommand(
            method: "Page.captureScreenshot",
            params: ["format": "jpeg", "quality": 58],
            port: port,
            tabID: tabID,
            preferredWindowTitle: preferredWindowTitle,
            timeoutSeconds: 2.5
        )
        guard resp.ok,
              let tab = resp.tab,
              let resObj = resp.rawJSON?["result"] as? [String: Any],
              let b64 = resObj["data"] as? String,
              let jpeg = Data(base64Encoded: b64) else {
            return nil
        }
        return (jpeg, tab.id, tab.title)
    }

    /// C13: Zero-hijack background browser click via CDP `Input.dispatchMouseEvent` (zero cursor movement, zero focus steal!).
    public func cdpDispatchClick(
        port: Int = 9222,
        tabID: String? = nil,
        x: Double,
        y: Double,
        doubleClick: Bool = false
    ) async -> ToolExecResult {
        let clicks = doubleClick ? 2 : 1
        _ = await sendCDPCommand(
            method: "Input.dispatchMouseEvent",
            params: ["type": "mouseMoved", "x": x, "y": y],
            port: port,
            tabID: tabID,
            timeoutSeconds: 2.0
        )
        for n in 1...clicks {
            let down = await sendCDPCommand(
                method: "Input.dispatchMouseEvent",
                params: ["type": "mousePressed", "x": x, "y": y, "button": "left", "clickCount": n],
                port: port,
                tabID: tabID,
                timeoutSeconds: 2.0
            )
            guard down.ok else { return ToolExecResult(ok: false, output: down.rawOutput) }
            let up = await sendCDPCommand(
                method: "Input.dispatchMouseEvent",
                params: ["type": "mouseReleased", "x": x, "y": y, "button": "left", "clickCount": n],
                port: port,
                tabID: tabID,
                timeoutSeconds: 2.0
            )
            guard up.ok else { return ToolExecResult(ok: false, output: up.rawOutput) }
        }
        return ToolExecResult(ok: true, output: "CDP background click (\(Int(x)),\(Int(y)))")
    }

    /// C13: Zero-hijack background browser text insertion via CDP `Input.insertText`.
    public func cdpInsertText(
        port: Int = 9222,
        tabID: String? = nil,
        text: String
    ) async -> ToolExecResult {
        let resp = await sendCDPCommand(
            method: "Input.insertText",
            params: ["text": text],
            port: port,
            tabID: tabID,
            timeoutSeconds: 2.0
        )
        return ToolExecResult(ok: resp.ok, output: resp.ok ? "CDP background inserted \(text.count) chars" : resp.rawOutput)
    }

    /// C13: Zero-hijack background browser key dispatch via CDP `Input.dispatchKeyEvent`.
    public func cdpDispatchKey(
        port: Int = 9222,
        tabID: String? = nil,
        key: String
    ) async -> ToolExecResult {
        let normalizedKey: String
        let keyCode: Int
        switch key.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "return", "enter": normalizedKey = "Enter"; keyCode = 13
        case "escape", "esc": normalizedKey = "Escape"; keyCode = 27
        case "tab": normalizedKey = "Tab"; keyCode = 9
        case "backspace", "delete", "del": normalizedKey = "Backspace"; keyCode = 8
        case "space", " ": normalizedKey = " "; keyCode = 32
        case "up", "arrowup": normalizedKey = "ArrowUp"; keyCode = 38
        case "down", "arrowdown": normalizedKey = "ArrowDown"; keyCode = 40
        case "left", "arrowleft": normalizedKey = "ArrowLeft"; keyCode = 37
        case "right", "arrowright": normalizedKey = "ArrowRight"; keyCode = 39
        default: normalizedKey = key; keyCode = 0
        }
        let down = await sendCDPCommand(
            method: "Input.dispatchKeyEvent",
            params: ["type": "keyDown", "key": normalizedKey, "windowsVirtualKeyCode": keyCode],
            port: port,
            tabID: tabID,
            timeoutSeconds: 2.0
        )
        guard down.ok else { return ToolExecResult(ok: false, output: down.rawOutput) }
        let up = await sendCDPCommand(
            method: "Input.dispatchKeyEvent",
            params: ["type": "keyUp", "key": normalizedKey, "windowsVirtualKeyCode": keyCode],
            port: port,
            tabID: tabID,
            timeoutSeconds: 2.0
        )
        return ToolExecResult(ok: up.ok, output: up.ok ? "CDP background key '\(normalizedKey)'" : up.rawOutput)
    }

    private nonisolated static func isValidCDPTabID(_ tabID: String) -> Bool {
        guard !tabID.isEmpty, tabID.count <= 128 else { return false }
        return tabID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// C13: Focus a specific CDP tab by `tabID` (invoked when clicking the Mini-PiP preview!).
    public func cdpFocusTab(port: Int = 9222, tabID: String) async -> Bool {
        let safePort = Self.clampedPort(port)
        guard Self.isValidCDPTabID(tabID),
              let activateURL = URL(string: "http://127.0.0.1:\(safePort)/json/activate/\(tabID)") else {
            return false
        }
        do {
            let (_, resp) = try await session.data(from: activateURL)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return false }
            let browser = Self.defaultBrowserName()
            for app in NSWorkspace.shared.runningApplications where app.localizedName == browser {
                app.activate()
                break
            }
            return true
        } catch {
            return false
        }
    }
}
