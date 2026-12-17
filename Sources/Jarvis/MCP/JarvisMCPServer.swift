import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Zero-dependency native Swift MCP (Model Context Protocol, 2024-11-05) stdio server.
/// Launch via `Benson.app/Contents/MacOS/Benson --mcp` from Claude Code, Cursor, Codex, or Antigravity
/// to give any coding agent safe, Privacy-Shield-protected native macOS eyes & hands.
public enum JarvisMCPServer {
    public static let protocolVersion = "2024-11-05"
    public static let serverName = "benson-macos"
    public static let serverVersion = "0.5.0"
    public static let maxStdioLineBytes = 4 * 1024 * 1024

    /// Main-thread-safe stdio JSON-RPC 2.0 entry point (called from `JarvisEntry.main()` when `--mcp` is passed).
    /// When invoked on the main thread, reads stdin on a dedicated background queue while pumping `RunLoop.main`
    /// so any `@MainActor` work inside tool handlers can never deadlock.
    public static func runStdio() {
        runStdioBlocking()
    }

    /// Blocking stdio JSON-RPC 2.0 loop. Safe to call on either the main thread or a background thread.
    public static func runStdioBlocking() {
        _ = signal(SIGPIPE, SIG_IGN)
        if Thread.isMainThread {
            runStdioPumpingMainRunLoop()
        } else {
            processStdio(input: FileHandle.standardInput, output: FileHandle.standardOutput)
        }
    }

    private static func runStdioPumpingMainRunLoop() {
        let done = AtomicFlagBox()
        let keepAliveTimer = Timer(timeInterval: 3600, repeats: true) { _ in }
        RunLoop.current.add(keepAliveTimer, forMode: .default)
        defer { keepAliveTimer.invalidate() }
        let queue = DispatchQueue(label: "com.kenveroworks.benson.mcp.stdio", qos: .userInitiated)
        queue.async {
            processStdio(input: FileHandle.standardInput, output: FileHandle.standardOutput)
            done.setTrue()
            DispatchQueue.main.async {
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
        }
        while !done.isTrue() {
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25))
        }
    }

    /// Reads newline-delimited JSON-RPC 2.0 requests from `input` with a strict `maxLineBytes` cap
    /// (default 4 MB). Oversized lines are discarded without growing the buffer and return `-32600`.
    internal static func processStdio(
        input: FileHandle,
        output: FileHandle,
        maxLineBytes: Int = maxStdioLineBytes
    ) {
        let cap = max(1, maxLineBytes)
        var buffer = Data()
        var discardingOversizedLine = false

        func emitOversizedError() {
            if var err = encodeJSONRPCError(
                id: NSNull(),
                code: -32600,
                message: "Invalid Request: line exceeds \(cap) byte limit"
            ) {
                err.append(0x0A)
                try? output.write(contentsOf: err)
            }
        }

        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }

            var offset = chunk.startIndex
            while offset < chunk.endIndex {
                let remaining = chunk[offset...]
                if let newlineIdx = remaining.firstIndex(of: 0x0A) {
                    let segment = remaining[..<newlineIdx]
                    offset = chunk.index(after: newlineIdx)
                    if discardingOversizedLine {
                        discardingOversizedLine = false
                        continue
                    }
                    if buffer.count + segment.count > cap {
                        buffer.removeAll(keepingCapacity: false)
                        emitOversizedError()
                        continue
                    }
                    buffer.append(contentsOf: segment)
                    let lineData = buffer
                    buffer.removeAll(keepingCapacity: buffer.count <= 65_536)
                    dispatchStdioLine(lineData, to: output)
                } else {
                    offset = chunk.endIndex
                    if discardingOversizedLine {
                        continue
                    }
                    if buffer.count + remaining.count > cap {
                        buffer.removeAll(keepingCapacity: false)
                        discardingOversizedLine = true
                        emitOversizedError()
                        continue
                    }
                    buffer.append(contentsOf: remaining)
                }
            }
        }

        if !discardingOversizedLine && !buffer.isEmpty {
            dispatchStdioLine(buffer, to: output)
        }
    }

    private static func dispatchStdioLine(_ lineData: Data, to output: FileHandle) {
        let trimmed = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let reqData = trimmed.data(using: .utf8) else { return }

        let responseBox = SyncResponseBox()
        let sema = DispatchSemaphore(value: 0)
        Task.detached {
            let reply = await handleJSONRPCRequest(reqData)
            responseBox.set(reply)
            sema.signal()
        }
        sema.wait()

        if var reply = responseBox.get() {
            reply.append(0x0A)
            try? output.write(contentsOf: reply)
        }
    }

    /// Generate a ready-to-paste MCP server JSON config pointing to this signed Benson binary.
    public static func mcpConfigSnippet(executablePath: String? = Bundle.main.executablePath) -> String {
        let path = executablePath ?? "/Applications/Benson.app/Contents/MacOS/Benson"
        let obj: [String: Any] = [
            "mcpServers": [
                "benson": [
                    "command": path,
                    "args": ["--mcp"]
                ]
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return "{}"
    }

    /// Pure async JSON-RPC 2.0 request dispatcher (directly unit-testable).
    public static func handleJSONRPCRequest(_ data: Data) async -> Data? {
        guard let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = req["method"] as? String else {
            return encodeJSONRPCError(id: NSNull(), code: -32700, message: "Parse error")
        }

        let id = req["id"]
        let params = req["params"] as? [String: Any] ?? [:]

        // JSON-RPC notifications (no `id`) receive no response.
        if id == nil {
            return nil
        }
        let reqID = id!

        switch method {
        case "initialize":
            let emptyToolsCap: [String: Any] = [:]
            let result: [String: Any] = [
                "protocolVersion": protocolVersion,
                "capabilities": [
                    "tools": emptyToolsCap
                ],
                "serverInfo": [
                    "name": serverName,
                    "version": serverVersion
                ]
            ]
            return encodeJSONRPCResult(id: reqID, result: result)

        case "ping":
            let empty: [String: Any] = [:]
            return encodeJSONRPCResult(id: reqID, result: empty)

        case "tools/list":
            return encodeJSONRPCResult(id: reqID, result: ["tools": toolDefinitions])

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return encodeJSONRPCError(id: reqID, code: -32602, message: "Missing tool name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let toolResult = await executeTool(name: toolName, args: args)
            return encodeJSONRPCResult(id: reqID, result: toolResult)

        default:
            return encodeJSONRPCError(id: reqID, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - Tool Execution (Protected by Privacy Shield + SafetyGate)

    private static func privacySettings() -> (enabled: Bool, excludedApps: Set<String>, defaultBackground: Bool) {
        let d = UserDefaults.standard
        let enabled = d.object(forKey: "jarvis.enablePrivacyShield") as? Bool ?? true
        let rawApps = d.string(forKey: "jarvis.excludedPrivacyApps") ?? "1Password, Passwords, Keychain Access, Bitwarden, Signal"
        let excluded = enabled
            ? Set(rawApps.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
            : Set<String>()
        let bg = d.object(forKey: "jarvis.backgroundMode") as? Bool ?? false
        return (enabled, excluded, bg)
    }

    private static func executeTool(name: String, args: [String: Any]) async -> [String: Any] {
        let prefs = privacySettings()

        switch name {
        case "benson_desktop_context", "jarvis_desktop_context":
            let maxEl = min(max((args["max_elements"] as? NSNumber)?.intValue ?? 60, 5), 120)
            let snap = AccessibilityEngine.shared.captureFrontmostSnapshot(maxElements: maxEl, excludedAppNames: prefs.excludedApps)
            let cursor = InputInjector.shared.currentMouseLocation()
            let text = "Cursor: (\(Int(cursor.x)), \(Int(cursor.y)))\n" + snap.compactPromptSummary(redactSecrets: prefs.enabled)
            return textContent(text)

        case "benson_screenshot", "jarvis_screenshot":
            let cropWindow = (args["active_window_only"] as? Bool) ?? false
            let frontApp = NSWorkspace.shared.frontmostApplication
            let frontPID = frontApp?.processIdentifier ?? 0
            let frontName = frontApp?.localizedName ?? ""
            let frontBundle = frontApp?.bundleIdentifier ?? ""
            let frontBlocked = PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: frontBundle)
                || (prefs.enabled && PrivacyAppPolicy.isPrivacyBlocked(
                    appName: frontName,
                    bundleID: frontBundle,
                    userExcludedApps: prefs.excludedApps
                ))
            let windowHint = frontBlocked ? nil : AccessibilityEngine.shared.focusedWindowHint(for: frontPID)
            let secureRects = frontBlocked ? [] : AccessibilityEngine.shared.captureSecureFieldRects(excludedAppNames: prefs.excludedApps)
            let cursor = InputInjector.shared.currentMouseLocation()
            do {
                let frame = try await ScreenVisionEngine.shared.captureActiveContext(
                    preferActiveWindow: cropWindow,
                    frontmostPID: frontPID,
                    preferredWindowFrame: windowHint?.frame,
                    preferredWindowTitle: windowHint?.title,
                    cursorGlobalPoint: cursor,
                    privacyShieldEnabled: prefs.enabled,
                    excludedAppNames: prefs.excludedApps,
                    secureFieldGlobalRects: secureRects,
                    maxWidth: 1440,
                    jpegQuality: 0.78
                )
                let meta = "Captured \(Int(frame.encodedSize.width))x\(Int(frame.encodedSize.height)) px "
                    + "(logical origin=(\(Int(frame.logicalBounds.origin.x)),\(Int(frame.logicalBounds.origin.y))) "
                    + "size=\(Int(frame.logicalBounds.width))x\(Int(frame.logicalBounds.height)), redacted=\(frame.redactedCount))"
                return [
                    "content": [
                        ["type": "text", "text": meta],
                        ["type": "image", "data": frame.jpegData.base64EncodedString(), "mimeType": "image/jpeg"]
                    ]
                ]
            } catch {
                return textContent("Screenshot failed: \(error.localizedDescription)", isError: true)
            }

        case "benson_click", "jarvis_click":
            let bg = (args["background"] as? Bool) ?? prefs.defaultBackground
            let rightClick = (args["right_click"] as? Bool) ?? false
            let doubleClick = (args["double_click"] as? Bool) ?? false
            let front = NSWorkspace.shared.frontmostApplication
            let frontPID = front?.processIdentifier ?? 0
            let frontName = front?.localizedName ?? ""
            let frontBundle = front?.bundleIdentifier ?? ""

            // 1. AX element ID press
            if let axID = (args["ax_id"] as? NSNumber)?.intValue {
                guard let cachedNode = AccessibilityEngine.shared.cachedNode(id: axID) else {
                    return textContent("Blocked: unknown or stale ax_id \(axID)", isError: true)
                }
                let hit = AccessibilityEngine.shared.hitTestElement(at: cachedNode.center)
                let nodeTitle = cachedNode.title
                let step = ActionStep(
                    op: "ax_press", id: axID, x: nil, y: nil, end_x: nil, end_y: nil,
                    dx: nil, dy: nil, text: nil, key: nil, keys: nil, target: nil,
                    url: nil, query: nil, script: nil, command: nil, ms: nil, label: nodeTitle
                )
                if let risk = SafetyGate.evaluateRisk(
                    for: step,
                    frontmostApp: frontName,
                    frontmostBundleID: frontBundle,
                    targetElementTitle: nodeTitle,
                    targetAppName: hit?.appName ?? "",
                    targetBundleID: hit?.bundleID ?? "",
                    excludedAppNames: prefs.excludedApps,
                    webTainted: true,
                    privacyShieldEnabled: prefs.enabled
                ) {
                    return textContent("Blocked by Benson SafetyGate: \(risk.reason)", isError: true)
                }
                if let hit, !hit.title.isEmpty, hit.title.caseInsensitiveCompare(nodeTitle) != .orderedSame {
                    if let hitRisk = SafetyGate.evaluateRisk(
                        for: step,
                        frontmostApp: frontName,
                        frontmostBundleID: frontBundle,
                        targetElementTitle: hit.title,
                        targetAppName: hit.appName,
                        targetBundleID: hit.bundleID,
                        excludedAppNames: prefs.excludedApps,
                        webTainted: true,
                        privacyShieldEnabled: prefs.enabled
                    ) {
                        return textContent("Blocked by Benson SafetyGate: \(hitRisk.reason)", isError: true)
                    }
                }
                let res = AccessibilityEngine.shared.press(id: axID, backgroundOnly: bg)
                return textContent(res.detail, isError: !res.ok)
            }

            // 2. Text / visual icon click (OCR -> Jev Box fallback if Jev key is saved)
            if let target = args["text"] as? String, !target.isEmpty {
                let step = ActionStep(
                    op: "ocr_click", id: nil, x: nil, y: nil, end_x: nil, end_y: nil,
                    dx: nil, dy: nil, text: nil, key: nil, keys: nil, target: target,
                    url: nil, query: nil, script: nil, command: nil, ms: nil, label: target
                )
                if let risk = SafetyGate.evaluateRisk(
                    for: step,
                    frontmostApp: frontName,
                    frontmostBundleID: frontBundle,
                    excludedAppNames: prefs.excludedApps,
                    webTainted: true,
                    privacyShieldEnabled: prefs.enabled
                ) {
                    return textContent("Blocked by Benson SafetyGate: \(risk.reason)", isError: true)
                }
                let cursor = InputInjector.shared.currentMouseLocation()
                var hitPoint: CGPoint? = nil
                var ocrHit: OCRHit? = nil
                if let hit = try? await ScreenVisionEngine.shared.findTextOnScreen(
                    target,
                    nearPoint: cursor,
                    privacyShieldEnabled: prefs.enabled,
                    excludedAppNames: prefs.excludedApps
                ) {
                    ocrHit = hit
                    hitPoint = hit.center
                } else if let jevKey = KeychainStore.load(.jev) {
                    let frontBlocked = PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: frontBundle)
                        || (prefs.enabled && PrivacyAppPolicy.isPrivacyBlocked(
                            appName: frontName,
                            bundleID: frontBundle,
                            userExcludedApps: prefs.excludedApps
                        ))
                    if frontBlocked {
                        return textContent("Blocked by Benson SafetyGate: target app is protected by Privacy Shield", isError: true)
                    }
                    let windowHint = AccessibilityEngine.shared.focusedWindowHint(for: frontPID)
                    let secureRects = AccessibilityEngine.shared.captureSecureFieldRects(excludedAppNames: prefs.excludedApps)
                    if let frame = try? await ScreenVisionEngine.shared.captureActiveContext(
                        preferActiveWindow: false,
                        frontmostPID: frontPID,
                        preferredWindowFrame: windowHint?.frame,
                        preferredWindowTitle: windowHint?.title,
                        cursorGlobalPoint: cursor,
                        privacyShieldEnabled: prefs.enabled,
                        excludedAppNames: prefs.excludedApps,
                        secureFieldGlobalRects: secureRects
                    ),
                    let box = await JevClient.shared.locateUIElementBox(targetDescription: target, jpegData: frame.jpegData, apiKey: jevKey) {
                        let imgPt = CGPoint(
                            x: box.normalizedCenter.x * frame.encodedSize.width,
                            y: box.normalizedCenter.y * frame.encodedSize.height
                        )
                        hitPoint = frame.toLogicalPoint(imageX: Double(imgPt.x), imageY: Double(imgPt.y))
                    }
                }
                guard let pt = hitPoint else {
                    return textContent("Could not locate '\(target)' on screen", isError: true)
                }
                if let ocrHit, !ocrHit.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let ocrStep = ActionStep(
                        op: "ocr_click", id: nil, x: nil, y: nil, end_x: nil, end_y: nil,
                        dx: nil, dy: nil, text: nil, key: nil, keys: nil, target: ocrHit.text,
                        url: nil, query: nil, script: nil, command: nil, ms: nil, label: target
                    )
                    if let ocrRisk = SafetyGate.evaluateRisk(
                        for: ocrStep,
                        frontmostApp: frontName,
                        frontmostBundleID: frontBundle,
                        targetElementTitle: ocrHit.text,
                        excludedAppNames: prefs.excludedApps,
                        webTainted: true,
                        privacyShieldEnabled: prefs.enabled
                    ) {
                        return textContent("Blocked by Benson SafetyGate: \(ocrRisk.reason)", isError: true)
                    }
                }
                return performSafeClick(at: pt, background: bg, clickCount: doubleClick ? 2 : 1, rightButton: rightClick, prefs: prefs)
            }

            // 3. Coordinate click (global logical macOS top-left coordinates)
            if let x = (args["x"] as? NSNumber)?.doubleValue,
               let y = (args["y"] as? NSNumber)?.doubleValue,
               x.isFinite, y.isFinite {
                return performSafeClick(
                    at: CGPoint(x: x, y: y),
                    background: bg,
                    clickCount: doubleClick ? 2 : 1,
                    rightButton: rightClick,
                    prefs: prefs
                )
            }

            return textContent("Provide `ax_id`, `text`, or numeric `x` and `y`", isError: true)

        case "benson_type", "jarvis_type":
            guard let text = args["text"] as? String, !text.isEmpty else {
                return textContent("Missing `text`", isError: true)
            }
            if InputInjector.shared.isSecureInputActive() {
                return textContent("Blocked: macOS Secure Event Input (password field) is active", isError: true)
            }
            let front = NSWorkspace.shared.frontmostApplication
            let step = ActionStep(
                op: "type_text", id: nil, x: nil, y: nil, end_x: nil, end_y: nil,
                dx: nil, dy: nil, text: text, key: nil, keys: nil, target: nil,
                url: nil, query: nil, script: nil, command: nil, ms: nil, label: nil
            )
            if let risk = SafetyGate.evaluateRisk(
                for: step,
                frontmostApp: front?.localizedName ?? "",
                frontmostBundleID: front?.bundleIdentifier ?? "",
                excludedAppNames: prefs.excludedApps,
                webTainted: true,
                privacyShieldEnabled: prefs.enabled
            ) {
                return textContent("Blocked by Benson SafetyGate: \(risk.reason)", isError: true)
            }
            InputInjector.shared.typeText(text)
            return textContent("Typed \(text.count) chars")

        case "benson_hotkey", "jarvis_hotkey":
            let keys = (args["keys"] as? [String]) ?? (args["key"] as? String).map { [$0] } ?? []
            guard !keys.isEmpty else { return textContent("Missing `keys` or `key`", isError: true) }
            let front = NSWorkspace.shared.frontmostApplication
            let step = ActionStep(
                op: "hotkey", id: nil, x: nil, y: nil, end_x: nil, end_y: nil,
                dx: nil, dy: nil, text: nil, key: nil, keys: keys, target: nil,
                url: nil, query: nil, script: nil, command: nil, ms: nil, label: nil
            )
            if let risk = SafetyGate.evaluateRisk(
                for: step,
                frontmostApp: front?.localizedName ?? "",
                frontmostBundleID: front?.bundleIdentifier ?? "",
                excludedAppNames: prefs.excludedApps,
                webTainted: true,
                privacyShieldEnabled: prefs.enabled
            ) {
                return textContent("Blocked by Benson SafetyGate: \(risk.reason)", isError: true)
            }
            let ok = InputInjector.shared.pressHotkey(keys)
            return textContent(ok ? "Pressed \(keys.joined(separator: "+"))" : "Unknown key in \(keys)", isError: !ok)

        case "benson_scroll", "jarvis_scroll":
            let (dx, dy) = scrollDeltas(from: args)
            let pt: CGPoint? = {
                guard let x = (args["x"] as? NSNumber)?.doubleValue,
                      let y = (args["y"] as? NSNumber)?.doubleValue,
                      x.isFinite, y.isFinite else { return nil }
                return CGPoint(x: x, y: y)
            }()
            if let pt, let hit = AccessibilityEngine.shared.hitTestElement(at: pt) {
                if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: hit.bundleID)
                    || (prefs.enabled && PrivacyAppPolicy.isPrivacyBlocked(appName: hit.appName, bundleID: hit.bundleID, userExcludedApps: prefs.excludedApps)) {
                    return textContent("Blocked scroll inside protected or Privacy Shield window", isError: true)
                }
            } else if let front = NSWorkspace.shared.frontmostApplication {
                let bid = front.bundleIdentifier ?? ""
                let name = front.localizedName ?? ""
                if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid)
                    || (prefs.enabled && PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bid, userExcludedApps: prefs.excludedApps)) {
                    return textContent("Blocked scroll inside protected or Privacy Shield app", isError: true)
                }
            }
            InputInjector.shared.scroll(deltaY: dy, deltaX: dx, at: pt)
            return textContent("Scrolled (dx=\(dx), dy=\(dy))")

        case "benson_open_app", "jarvis_open_app":
            guard let app = args["app"] as? String, !app.isEmpty else {
                return textContent("Missing `app`", isError: true)
            }
            let step = ActionStep(
                op: "open_app", id: nil, x: nil, y: nil, end_x: nil, end_y: nil,
                dx: nil, dy: nil, text: nil, key: nil, keys: nil, target: app,
                url: nil, query: nil, script: nil, command: nil, ms: nil, label: nil
            )
            if let risk = SafetyGate.evaluateRisk(
                for: step,
                excludedAppNames: prefs.excludedApps,
                webTainted: true,
                privacyShieldEnabled: prefs.enabled
            ) {
                return textContent("Blocked by Benson SafetyGate: \(risk.reason)", isError: true)
            }
            let r = await SystemToolsEngine.shared.openApp(app, excludedAppNames: prefs.excludedApps)
            return textContent(r.output, isError: !r.ok)

        case "benson_open_url", "jarvis_open_url":
            guard let url = args["url"] as? String, !url.isEmpty else {
                return textContent("Missing `url`", isError: true)
            }
            if SafetyGate.containsSecretRawOrDecoded(url) {
                return textContent("Blocked: URL contains a detected secret", isError: true)
            }
            guard let parsedURL = SafetyGate.tryNormalizeHTTPURL(url),
                  WebSearchEngine.isSafePublicHTTPURL(parsedURL) else {
                return textContent("Blocked: unsafe or non-public URL", isError: true)
            }
            let normalizedURL = parsedURL.absoluteString
            if SafetyGate.containsSecretRawOrDecoded(normalizedURL) {
                return textContent("Blocked: URL contains a detected secret", isError: true)
            }
            let step = ActionStep(
                op: "open_url", id: nil, x: nil, y: nil, end_x: nil, end_y: nil,
                dx: nil, dy: nil, text: nil, key: nil, keys: nil, target: nil,
                url: normalizedURL, query: nil, script: nil, command: nil, ms: nil, label: nil
            )
            if let risk = SafetyGate.evaluateRisk(
                for: step,
                excludedAppNames: prefs.excludedApps,
                webTainted: true,
                privacyShieldEnabled: prefs.enabled
            ) {
                return textContent("Blocked by Benson SafetyGate: \(risk.reason)", isError: true)
            }
            let bg = (args["background"] as? Bool) ?? prefs.defaultBackground
            let r = await SystemToolsEngine.shared.openURL(normalizedURL, allowTabReuse: true, activateBrowser: !bg)
            return textContent(r.output, isError: !r.ok)

        case "benson_web_search", "jarvis_web_search":
            guard let query = args["query"] as? String, !query.isEmpty else {
                return textContent("Missing `query`", isError: true)
            }
            if SafetyGate.containsSecretRawOrDecoded(query) {
                return textContent("Blocked: query contains a detected secret", isError: true)
            }
            let r = await WebSearchEngine.shared.search(query)
            let out = prefs.enabled ? PrivacyRedactor.redactText(r.output) : r.output
            return textContent(out, isError: !r.ok)

        case "benson_fetch_url", "jarvis_fetch_url":
            guard let url = args["url"] as? String, !url.isEmpty else {
                return textContent("Missing `url`", isError: true)
            }
            if SafetyGate.containsSecretRawOrDecoded(url) {
                return textContent("Blocked: URL contains a detected secret", isError: true)
            }
            let r = await WebSearchEngine.shared.fetchURL(url)
            let out = prefs.enabled ? PrivacyRedactor.redactText(r.output) : r.output
            return textContent(out, isError: !r.ok)

        default:
            return textContent("Unknown tool: \(name)", isError: true)
        }
    }

    /// Safely converts an untrusted JSON numeric scroll delta into `Int32` clamped to `[-10_000, 10_000]`
    /// without trapping on `Int64.max`, `Int64.min`, oversized floats, or non-finite values.
    public static func clampedScrollDelta(_ raw: Any?, default defaultValue: Int32) -> Int32 {
        guard let num = raw as? NSNumber else { return defaultValue }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return defaultValue }
        let d = num.doubleValue
        guard d.isFinite else { return defaultValue }
        if d >= 10_000 { return 10_000 }
        if d <= -10_000 { return -10_000 }
        return Int32(d.rounded(.towardZero))
    }

    internal static func scrollDeltas(from args: [String: Any]) -> (dx: Int32, dy: Int32) {
        (
            dx: clampedScrollDelta(args["dx"], default: 0),
            dy: clampedScrollDelta(args["dy"], default: -6)
        )
    }

    private static func performSafeClick(
        at pt: CGPoint,
        background: Bool,
        clickCount: Int,
        rightButton: Bool,
        prefs: (enabled: Bool, excludedApps: Set<String>, defaultBackground: Bool)
    ) -> [String: Any] {
        let hit = AccessibilityEngine.shared.hitTestElement(at: pt)
        let front = NSWorkspace.shared.frontmostApplication
        let step = ActionStep(
            op: rightButton ? "right_click" : (clickCount == 2 ? "double_click" : "click"),
            id: nil, x: Double(pt.x), y: Double(pt.y), end_x: nil, end_y: nil,
            dx: nil, dy: nil, text: nil, key: nil, keys: nil, target: nil,
            url: nil, query: nil, script: nil, command: nil, ms: nil, label: hit?.title
        )
        if let risk = SafetyGate.evaluateRisk(
            for: step,
            frontmostApp: front?.localizedName ?? "",
            frontmostBundleID: front?.bundleIdentifier ?? "",
            targetElementTitle: hit?.title ?? "",
            targetAppName: hit?.appName ?? "",
            targetBundleID: hit?.bundleID ?? "",
            excludedAppNames: prefs.excludedApps,
            webTainted: true,
            privacyShieldEnabled: prefs.enabled
        ) {
            return textContent("Blocked by Benson SafetyGate: \(risk.reason)", isError: true)
        }

        if background && !rightButton && clickCount == 1 {
            let axRes = AccessibilityEngine.shared.backgroundPress(at: pt)
            if axRes.ok {
                return textContent(axRes.detail)
            }
            InputInjector.shared.clickPreservingCursor(at: pt, clickCount: 1, rightButton: false)
            return textContent("Background clicked (\(Int(pt.x)),\(Int(pt.y))) and restored cursor")
        }

        InputInjector.shared.click(at: pt, clickCount: clickCount, rightButton: rightButton)
        return textContent("Clicked (\(Int(pt.x)),\(Int(pt.y)))")
    }

    // MARK: - Tool Schema Registry

    private static var toolDefinitions: [[String: Any]] {
        [
            [
                "name": "benson_desktop_context",
                "description": "Read the frontmost macOS window metadata, live cursor position, and Privacy-Shield-redacted Accessibility tree.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "max_elements": ["type": "integer", "description": "Max AX elements to return (default 60)."]
                    ]
                ]
            ],
            [
                "name": "benson_screenshot",
                "description": "Capture the active display (or focused window) as a Privacy-Shield-redacted JPEG image.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "active_window_only": ["type": "boolean", "description": "If true, crop strictly to the focused window."]
                    ]
                ]
            ],
            [
                "name": "benson_click",
                "description": "Safely click a macOS UI element by Accessibility `ax_id`, visible `text` (OCR + Jev icon grounding), or global logical `(x, y)` coordinates. Supports `background: true` to avoid hijacking the user's cursor.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "ax_id": ["type": "integer"],
                        "text": ["type": "string"],
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "double_click": ["type": "boolean"],
                        "right_click": ["type": "boolean"],
                        "background": ["type": "boolean"]
                    ]
                ]
            ],
            [
                "name": "benson_type",
                "description": "Type text into the currently focused field (automatically blocked in macOS password fields).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string"]
                    ],
                    "required": ["text"]
                ]
            ],
            [
                "name": "benson_hotkey",
                "description": "Press a keyboard shortcut or key (e.g. `keys: [\"cmd\", \"c\"]` or `key: \"return\"`).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "keys": ["type": "array", "items": ["type": "string"]],
                        "key": ["type": "string"]
                    ]
                ]
            ],
            [
                "name": "benson_scroll",
                "description": "Scroll vertically or horizontally at an optional `(x, y)` point.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "dy": ["type": "integer"],
                        "dx": ["type": "integer"],
                        "x": ["type": "number"],
                        "y": ["type": "number"]
                    ]
                ]
            ],
            [
                "name": "benson_open_app",
                "description": "Launch an installed macOS app from Applications (blocks hidden privacy apps).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": ["type": "string"]
                    ],
                    "required": ["app"]
                ]
            ],
            [
                "name": "benson_open_url",
                "description": "Open a public HTTP(S) URL in the default browser, reusing an existing tab on the same domain.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string"],
                        "background": ["type": "boolean"]
                    ],
                    "required": ["url"]
                ]
            ],
            [
                "name": "benson_web_search",
                "description": "Run a free DuckDuckGo web search without opening browser tabs.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string"]
                    ],
                    "required": ["query"]
                ]
            ],
            [
                "name": "benson_fetch_url",
                "description": "Fetch readable text from a public HTTP(S) webpage (SSRF & DNS hardened).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string"]
                    ],
                    "required": ["url"]
                ]
            ]
        ]
    }

    // MARK: - JSON-RPC Framing Helpers

    private static func textContent(_ text: String, isError: Bool = false) -> [String: Any] {
        var out: [String: Any] = [
            "content": [
                ["type": "text", "text": text]
            ]
        ]
        if isError {
            out["isError"] = true
        }
        return out
    }

    private static func encodeJSONRPCResult(id: Any, result: [String: Any]) -> Data? {
        let obj: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
        return try? JSONSerialization.data(withJSONObject: obj)
    }

    private static func encodeJSONRPCError(id: Any, code: Int, message: String) -> Data? {
        let obj: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: obj)
    }
}

private final class SyncResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    func set(_ value: Data?) {
        lock.withLock { data = value }
    }

    func get() -> Data? {
        lock.withLock { data }
    }
}

private final class AtomicFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func setTrue() {
        lock.withLock { flag = true }
    }

    func isTrue() -> Bool {
        lock.withLock { flag }
    }
}
