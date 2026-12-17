import AppKit
import ApplicationServices
import Carbon
import Foundation

/// Shared Privacy Shield app-matching policy used across Accessibility, ScreenCaptureKit, OCR, and SafetyGate.
public enum PrivacyAppPolicy {
    public static let sensitiveBundlePrefixes: [String] = [
        "com.apple.securityagent",
        "com.apple.localauthentication.uiagent",
        "com.apple.coreservicesuiagent",
        "com.apple.passwords",
        "com.apple.keychainaccess",
        "com.1password",
        "com.agilebits.onepassword",
        "com.bitwarden",
        "org.whispersystems.signal-desktop"
    ]

    public static func isSystemSecurityOrSelf(bundleID: String) -> Bool {
        let low = bundleID.lowercased()
        if low.isEmpty { return false }
        if let selfID = Bundle.main.bundleIdentifier?.lowercased(), !selfID.isEmpty, low == selfID {
            return true
        }
        return low == "com.apple.securityagent"
            || low == "com.apple.localauthentication.uiagent"
            || low == "com.apple.coreservicesuiagent"
            || low == "com.apple.keychainaccess"
    }

    public static func isPrivacyBlocked(
        appName: String,
        bundleID: String,
        userExcludedApps: Set<String>
    ) -> Bool {
        let nameLow = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bidLow = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if !nameLow.isEmpty {
            for blocked in userExcludedApps {
                if nameLow == blocked || nameLow.hasPrefix(blocked + " ") {
                    return true
                }
            }
        }
        if !bidLow.isEmpty {
            if sensitiveBundlePrefixes.contains(where: { bidLow == $0 || bidLow.hasPrefix($0 + ".") }) {
                return true
            }
        }
        return false
    }
}

public struct AXNodeSnapshot: Sendable, Codable {
    public let id: Int
    public let role: String
    public let title: String
    public let value: String?
    public let x: Int
    public let y: Int
    public let w: Int
    public let h: Int

    public var center: CGPoint {
        CGPoint(x: Double(x) + Double(w) / 2.0, y: Double(y) + Double(h) / 2.0)
    }

    public var compactLine: String {
        compactLine(redactSecrets: true)
    }

    /// Redacts secrets BEFORE truncating so API keys / cards are never sliced below regex thresholds.
    /// When `imageLogicalBounds` + `imageEncodedSize` are provided (screenshot attached), projects `@(x,y)`
    /// into that exact screenshot's pixel coordinate space so the VLM never mixes logical points and image pixels.
    public func compactLine(
        redactSecrets: Bool,
        imageLogicalBounds: CGRect? = nil,
        imageEncodedSize: CGSize? = nil
    ) -> String {
        let safeTitle = redactSecrets ? PrivacyRedactor.redactText(title) : title
        let valPart: String = {
            guard let v = value else { return "" }
            let safeV = redactSecrets ? PrivacyRedactor.redactText(v) : v
            return " val=\"\(safeV.prefix(40))\""
        }()
        if let bounds = imageLogicalBounds, let encoded = imageEncodedSize,
           bounds.width > 0, bounds.height > 0, encoded.width > 0, encoded.height > 0 {
            let cx = CGFloat(x) + CGFloat(w) / 2.0
            let cy = CGFloat(y) + CGFloat(h) / 2.0
            if bounds.contains(CGPoint(x: cx, y: cy)) {
                let sx = encoded.width / bounds.width
                let sy = encoded.height / bounds.height
                let px = Int(((cx - bounds.origin.x) * sx).rounded())
                let py = Int(((cy - bounds.origin.y) * sy).rounded())
                let pw = max(1, Int((CGFloat(w) * sx).rounded()))
                let ph = max(1, Int((CGFloat(h) * sy).rounded()))
                return "[\(id)] \(role) \"\(safeTitle.prefix(60))\"\(valPart) @(\(px),\(py)) \(pw)x\(ph)"
            }
            return "[\(id)] \(role) \"\(safeTitle.prefix(60))\"\(valPart) [off-crop — use ax_press]"
        }
        return "[\(id)] \(role) \"\(safeTitle.prefix(60))\"\(valPart) @(\(x + w/2),\(y + h/2)) \(w)x\(h)"
    }
}

public struct DesktopContextSnapshot: Sendable {
    public let appName: String
    public let bundleID: String
    public let pid: pid_t
    public let windowTitle: String
    public let windowFrame: CGRect
    public let screenSize: CGSize
    public let elements: [AXNodeSnapshot]
    /// Bounding boxes of any AXSecureTextField password inputs so Privacy Shield masks them locally.
    public let secureFieldRects: [CGRect]
    public let elapsedMs: Int

    public var isVisuallyOpaque: Bool {
        elements.count < 4
    }

    public func compactPromptSummary(
        redactSecrets: Bool = true,
        imageLogicalBounds: CGRect? = nil,
        imageEncodedSize: CGSize? = nil
    ) -> String {
        let hasImageProjection = (imageLogicalBounds != nil && imageEncodedSize != nil)
        var lines: [String] = [
            "App: \(appName) (\(bundleID))",
            "Window: \"\(redactSecrets ? PrivacyRedactor.redactText(windowTitle) : windowTitle)\" frame=(\(Int(windowFrame.origin.x)),\(Int(windowFrame.origin.y)),\(Int(windowFrame.width))x\(Int(windowFrame.height)))",
            "Display: \(Int(screenSize.width))x\(Int(screenSize.height)) logical pts"
        ]
        if elements.isEmpty {
            lines.append("AX Elements: NONE (opaque/canvas UI — request screenshot if clicking needed)")
        } else {
            let coordNote = hasImageProjection ? "coords in attached screenshot px" : "logical pts"
            lines.append("AX Elements (\(elements.count), \(coordNote)):")
            for el in elements {
                lines.append("  \(el.compactLine(redactSecrets: redactSecrets, imageLogicalBounds: imageLogicalBounds, imageEncodedSize: imageEncodedSize))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Pre-bridged static `CFArray` attribute lists so AX tree walks never re-bridge `[CFString]` across 750+ nodes.
private final class AXStaticAttrs: @unchecked Sendable {
    static let shared = AXStaticAttrs()

    let walkAttrs: CFArray
    let walkCount: Int = 9

    let windowMetaAttrs: CFArray
    let windowMetaCount: Int = 3

    let hitTestAttrs: CFArray
    let hitTestCount: Int = 5

    let frameAttrs: CFArray
    let frameCount: Int = 2

    private init() {
        walkAttrs = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXHelpAttribute as CFString,
            "AXPlaceholderValue" as CFString,
            kAXPositionAttribute as CFString,
            kAXSizeAttribute as CFString,
            kAXChildrenAttribute as CFString
        ] as CFArray

        windowMetaAttrs = [
            kAXTitleAttribute as CFString,
            kAXPositionAttribute as CFString,
            kAXSizeAttribute as CFString
        ] as CFArray

        hitTestAttrs = [
            kAXRoleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXHelpAttribute as CFString,
            kAXValueAttribute as CFString
        ] as CFArray

        frameAttrs = [
            kAXPositionAttribute as CFString,
            kAXSizeAttribute as CFString
        ] as CFArray
    }
}

/// Fast (5–30 ms) macOS Accessibility tree inspector & direct AX action executor.
public final class AccessibilityEngine: @unchecked Sendable {
    public static let shared = AccessibilityEngine()

    private struct CachedMenuItem {
        let title: String
        let fullPath: String
        let element: AXUIElement
    }

    private let lock = NSLock()
    private var elementCache: [Int: AXUIElement] = [:]
    private var snapshotCache: [Int: AXNodeSnapshot] = [:]
    private var enhancedPIDs: Set<pid_t> = []
    private var menuBarCache: (pid: pid_t, expiresAt: CFAbsoluteTime, items: [CachedMenuItem])?

    private static let interactiveRoles: Set<String> = [
        kAXButtonRole as String,
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXCheckBoxRole as String,
        kAXRadioButtonRole as String,
        kAXPopUpButtonRole as String,
        kAXComboBoxRole as String,
        kAXMenuButtonRole as String,
        kAXMenuItemRole as String,
        kAXSliderRole as String,
        kAXTabGroupRole as String,
        "AXLink",
        "AXTab",
        "AXSearchField",
        "AXCell",
        "AXRow",
        "AXOutlineRow",
        "AXToolbar"
    ]

    private static let chromeContainerRoles: Set<String> = [
        "AXToolbar", "AXTabGroup", "AXMenuBar"
    ]

    private static let potentiallyPressableRoles: Set<String> = [
        kAXGroupRole as String,
        kAXStaticTextRole as String,
        kAXImageRole as String
    ]

    private static let nonRecursiveLeafRoles: Set<String> = [
        kAXStaticTextRole as String,
        kAXImageRole as String,
        kAXCheckBoxRole as String,
        kAXRadioButtonRole as String
    ]

    private static let scrollableContainerRoles: Set<String> = [
        "AXScrollArea", "AXTable", "AXOutline", "AXList"
    ]

    private static let sensitiveFieldHints: [String] = [
        "password", "passcode", "pin", "cvv", "cvc", "otp", "secret", "api key", "private key", "token"
    ]

    private init() {}

    /// Fast (<1 ms) focused window frame & title hint for display/window selection without walking the AX tree.
    public func focusedWindowHint(for pid: pid_t) -> (frame: CGRect, title: String)? {
        guard pid > 0, isTrusted(prompt: false) else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.15)
        var winObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winObj) == .success,
              let winObj else {
            return nil
        }
        let winEl = winObj as! AXUIElement
        AXUIElementSetMessagingTimeout(winEl, 0.15)
        let meta = multiAttrs(winEl, AXStaticAttrs.shared.windowMetaAttrs, count: AXStaticAttrs.shared.windowMetaCount)
        guard let frame = Self.extractFrame(posRaw: meta[1], sizeRaw: meta[2]), frame.width > 0, frame.height > 0 else {
            return nil
        }
        let title = meta[0] as? String ?? ""
        return (frame, title)
    }

    public func isTrusted(prompt: Bool = false) -> Bool {
        let key = "AXTrustedCheckOptionPrompt"
        let opts = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    public func captureFrontmostSnapshot(
        maxElements: Int = 90,
        maxDepth: Int = 9,
        excludedAppNames: Set<String> = []
    ) -> DesktopContextSnapshot {
        let clock = ContinuousClock()
        let start = clock.now
        let mainDisplayBounds = CGDisplayBounds(CGMainDisplayID())
        let screenSize = (mainDisplayBounds.width > 0 && mainDisplayBounds.height > 0)
            ? mainDisplayBounds.size
            : CGSize(width: 1440, height: 900)

        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return DesktopContextSnapshot(
                appName: "Unknown",
                bundleID: "",
                pid: 0,
                windowTitle: "",
                windowFrame: .zero,
                screenSize: screenSize,
                elements: [],
                secureFieldRects: [],
                elapsedMs: 0
            )
        }

        let appName = frontApp.localizedName ?? "Unknown"
        let bundleID = frontApp.bundleIdentifier ?? ""
        let pid = frontApp.processIdentifier

        // Privacy Shield: NEVER read window title or AX tree of blocked apps, macOS auth agents, or Jarvis itself
        if (!excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames))
            || PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) {
            lock.lock()
            self.elementCache = [:]
            self.snapshotCache = [:]
            lock.unlock()
            return DesktopContextSnapshot(
                appName: appName,
                bundleID: bundleID,
                pid: pid,
                windowTitle: "[Privacy Shield: hidden app]",
                windowFrame: .zero,
                screenSize: screenSize,
                elements: [],
                secureFieldRects: [],
                elapsedMs: 0
            )
        }

        guard isTrusted(prompt: false) else {
            return DesktopContextSnapshot(
                appName: appName,
                bundleID: bundleID,
                pid: pid,
                windowTitle: "(Accessibility permission not granted)",
                windowFrame: .zero,
                screenSize: screenSize,
                elements: [],
                secureFieldRects: [],
                elapsedMs: 0
            )
        }

        let appEl = AXUIElementCreateApplication(frontApp.processIdentifier)
        // Strictly bound per-IPC AX timeout (0.25s vs macOS's 6.0s default!) so a heavy loading Chromium/Electron tab
        // like chess.com or YouTube can NEVER freeze perception for 5–10+ seconds!
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        // Enable Chrome/Electron AX tree once per PID instead of repeating IPC on every turn.
        // Only cache the PID when activation succeeds (or is already enabled) so a transient
        // `.cannotComplete` during browser cold-start retries on the next capture.
        let alreadyEnhanced = lock.withLock { enhancedPIDs.contains(pid) }
        var didNewlyEnhance = false
        if !alreadyEnhanced {
            let wasAlreadyTrue = isEnhancedUIEnabled(on: appEl)
            let enhancedErr: AXError = wasAlreadyTrue
                ? .success
                : AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            let shouldTryManual = Self.looksLikeElectronApp(bundleID: bundleID, bundleURL: frontApp.bundleURL)
                || enhancedErr == .attributeUnsupported
            var manualSucceeded = false
            if shouldTryManual {
                let manualErr = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                manualSucceeded = (manualErr == .success)
            }
            if wasAlreadyTrue || enhancedErr == .success || (enhancedErr == .attributeUnsupported && manualSucceeded) {
                lock.withLock {
                    if enhancedPIDs.count > 64 { enhancedPIDs.removeAll() }
                    enhancedPIDs.insert(pid)
                }
                didNewlyEnhance = !wasAlreadyTrue
            }
        }

        var windowObj: CFTypeRef?
        let winErr = AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &windowObj)
        let rootEl: AXUIElement
        var windowTitle = ""
        var windowFrame = CGRect(origin: .zero, size: screenSize)

        if winErr == .success, let w = windowObj {
            let winEl = w as! AXUIElement
            AXUIElementSetMessagingTimeout(winEl, 0.25)
            rootEl = winEl
            let meta = multiAttrs(winEl, AXStaticAttrs.shared.windowMetaAttrs, count: AXStaticAttrs.shared.windowMetaCount)
            windowTitle = meta[0] as? String ?? ""
            windowFrame = Self.extractFrame(posRaw: meta[1], sizeRaw: meta[2]) ?? windowFrame
        } else {
            rootEl = appEl
        }

        let visibleClipRect: CGRect = (windowFrame.width > 0 && windowFrame.height > 0)
            ? windowFrame.insetBy(dx: -120, dy: -120)
            : CGRect(origin: .zero, size: screenSize).insetBy(dx: -120, dy: -120)

        var nodes: [AXNodeSnapshot] = []
        var secureRects: [CGRect] = []
        var newCache: [Int: AXUIElement] = [:]
        var newSnaps: [Int: AXNodeSnapshot] = [:]
        var nextId = 1
        var visited = 0
        var chromeNodesAdded = 0
        var foundWebContent = false
        var pressActionChecks = 0
        let maxChromeNodes = 6
        let maxVisited = 750
        var walkDeadline = CFAbsoluteTimeGetCurrent() + 0.22

        // If Secure Event Input is active, always capture the focused element's bounding box directly
        // so deeply nested web <input type="password"> fields are masked regardless of AX tree depth.
        func appendFocusedSecureFieldIfActive() {
            if let frame = focusedSecureFieldRect(in: appEl) {
                secureRects.append(frame)
            }
        }
        appendFocusedSecureFieldIfActive()

        let staticAttrs = AXStaticAttrs.shared

        func childPriorityRank(_ child: AXUIElement) -> Int {
            let role = stringAttr(child, kAXRoleAttribute) ?? ""
            switch role {
            case "AXWebArea": return 0
            case "AXScrollArea", "AXSplitGroup": return 1
            case "AXGroup", "AXTabGroup": return 2
            case "AXToolbar", "AXMenuBar": return 4
            default: return 3
            }
        }

        func walk(_ el: AXUIElement, depth: Int, inWebArea: Bool, inChrome: Bool) {
            let effectiveMaxDepth = inWebArea ? max(maxDepth, 18) : maxDepth
            if depth > effectiveMaxDepth || nodes.count >= maxElements || visited >= maxVisited { return }
            if (visited & 7) == 0 && CFAbsoluteTimeGetCurrent() >= walkDeadline { return }
            visited += 1

            // Fetch all 9 attributes (including kAXChildrenAttribute!) in a SINGLE Mach IPC!
            let attrs = multiAttrs(el, staticAttrs.walkAttrs, count: staticAttrs.walkCount)
            let role = attrs[0] as? String ?? ""
            let subrole = attrs[1] as? String ?? ""
            let effectiveRole = subrole.isEmpty ? role : "\(role)/\(subrole)"

            // Detect macOS password / secure text fields so Privacy Shield masks them before screenshot upload!
            if subrole == "AXSecureTextField" || role == "AXSecureTextField" {
                if let frame = Self.extractFrame(posRaw: attrs[6], sizeRaw: attrs[7]), frame.width >= 4, frame.height >= 4 {
                    secureRects.append(frame)
                }
                return
            }

            let nowInWebArea = inWebArea || (role == "AXWebArea")
            let nowInChrome = !nowInWebArea && (inChrome || Self.chromeContainerRoles.contains(role))

            let isTextRole = (role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) || role == (kAXComboBoxRole as String))
            var isInteractive = Self.interactiveRoles.contains(role) || Self.interactiveRoles.contains(subrole)
            var title = Self.firstNonEmptyStrings(attrs[2], attrs[3], attrs[4], attrs[5]) ?? ""
            let frame = Self.extractFrame(posRaw: attrs[6], sizeRaw: attrs[7])
            let isVisibleNonZero: Bool = {
                guard let frame, frame.width >= 4, frame.height >= 4 else { return false }
                return visibleClipRect.intersects(frame)
            }()

            // Include pressable AXGroup / AXStaticText / AXImage controls (common in React, Electron, Slack, Notion, VS Code)
            if !isInteractive && !isTextRole,
               isVisibleNonZero,
               Self.potentiallyPressableRoles.contains(role),
               let frame, frame.width <= 900, frame.height <= 240,
               pressActionChecks < 90 {
                if !title.isEmpty || role == (kAXStaticTextRole as String) {
                    pressActionChecks += 1
                    if supportsPressAction(el) {
                        if title.isEmpty && role == (kAXStaticTextRole as String) {
                            title = stringAttr(el, kAXValueAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        }
                        if !title.isEmpty {
                            isInteractive = true
                        }
                    }
                }
            }

            if isInteractive || isTextRole {
                let titleLower = title.lowercased()
                let isSensitiveInput = (role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String))
                    && Self.sensitiveFieldHints.contains(where: { titleLower.contains($0) })

                if isSensitiveInput, let frame, frame.width >= 4, frame.height >= 4 {
                    secureRects.append(frame)
                }

                let isChromeLeaf = nowInChrome || role == "AXTab" || subrole == "AXTabButton" || role == "AXToolbar"
                let withinChromeCap = !isChromeLeaf || chromeNodesAdded < maxChromeNodes

                if isInteractive && withinChromeCap && isVisibleNonZero, let frame {
                    let valStr: String? = (!isSensitiveInput && isTextRole) ? stringAttr(el, kAXValueAttribute) : nil
                    if !title.isEmpty || valStr != nil || role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) {
                        let id = nextId
                        nextId += 1
                        let snap = AXNodeSnapshot(
                            id: id,
                            role: effectiveRole.replacingOccurrences(of: "AX", with: ""),
                            title: title.isEmpty ? "(unlabeled)" : title,
                            value: valStr,
                            x: Int(frame.origin.x),
                            y: Int(frame.origin.y),
                            w: Int(frame.width),
                            h: Int(frame.height)
                        )
                        nodes.append(snap)
                        newCache[id] = el
                        newSnaps[id] = snap
                        if isChromeLeaf { chromeNodesAdded += 1 }
                        if nowInWebArea { foundWebContent = true }
                    }
                }
            }

            // Skip recursion into leaf roles and capped toolbar chrome
            if Self.nonRecursiveLeafRoles.contains(role) {
                return
            }
            if role == "AXToolbar" && chromeNodesAdded >= maxChromeNodes {
                return
            }

            var children = childrenForWalk(el, role: role, fallbackRaw: attrs[8])
            if !children.isEmpty {
                // Content-first child ordering above AXWebArea: dive into AXWebArea / AXScrollArea / AXSplitGroup
                // BEFORE toolbar/tab chrome consumes our element budget!
                if !nowInWebArea && depth <= 5 && children.count > 1 && children.count <= 24 {
                    let ranked = children.map { (el: $0, rank: childPriorityRank($0)) }
                    children = ranked.sorted { $0.rank < $1.rank }.map(\.el)
                }
                for child in children {
                    if nodes.count >= maxElements || visited >= maxVisited || CFAbsoluteTimeGetCurrent() >= walkDeadline { break }
                    walk(child, depth: depth + 1, inWebArea: nowInWebArea, inChrome: nowInChrome)
                }
            }
        }

        walk(rootEl, depth: 0, inWebArea: false, inChrome: false)

        // Newly enhanced Chromium/Electron PIDs take ~30–60 ms to materialize their AX tree after
        // `AXEnhancedUserInterface = true`; wait 60 ms once and retry if initial walk returned sparse content.
        if didNewlyEnhance && !foundWebContent && nodes.count < 6 {
            usleep(60_000)
            nodes.removeAll(keepingCapacity: true)
            secureRects.removeAll(keepingCapacity: true)
            newCache.removeAll(keepingCapacity: true)
            newSnaps.removeAll(keepingCapacity: true)
            nextId = 1
            visited = 0
            chromeNodesAdded = 0
            pressActionChecks = 0
            walkDeadline = CFAbsoluteTimeGetCurrent() + 0.22
            appendFocusedSecureFieldIfActive()
            walk(rootEl, depth: 0, inWebArea: false, inChrome: false)
        }

        lock.lock()
        self.elementCache = newCache
        self.snapshotCache = newSnaps
        lock.unlock()

        let elapsed = start.duration(to: clock.now)
        let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)

        return DesktopContextSnapshot(
            appName: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            screenSize: screenSize,
            elements: nodes,
            secureFieldRects: secureRects,
            elapsedMs: ms
        )
    }

    /// Read-only lookup of focused-app secure/password field bounding rects without modifying
    /// `elementCache` or `snapshotCache` (safe for screenshots/probes while AX element IDs are in use).
    public func captureSecureFieldRects(excludedAppNames: Set<String> = []) -> [CGRect] {
        guard isTrusted(prompt: false), let front = NSWorkspace.shared.frontmostApplication else { return [] }
        let appName = front.localizedName ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID)
            || (!excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames)) {
            return []
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.18)
        var winObj: CFTypeRef?
        let rootEl: AXUIElement
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winObj) == .success,
           let winObj {
            let winEl = winObj as! AXUIElement
            AXUIElementSetMessagingTimeout(winEl, 0.18)
            rootEl = winEl
        } else {
            rootEl = appEl
        }

        var rects: [CGRect] = []
        if let focused = focusedSecureFieldRect(in: appEl) {
            rects.append(focused)
        }

        let staticAttrs = AXStaticAttrs.shared
        var visited = 0
        let maxVisited = 500
        let deadline = CFAbsoluteTimeGetCurrent() + 0.15

        func walk(_ el: AXUIElement, depth: Int, inWebArea: Bool) {
            let effectiveMaxDepth = inWebArea ? 18 : 9
            if depth > effectiveMaxDepth || visited >= maxVisited { return }
            if (visited & 7) == 0 && CFAbsoluteTimeGetCurrent() >= deadline { return }
            visited += 1

            let attrs = multiAttrs(el, staticAttrs.walkAttrs, count: staticAttrs.walkCount)
            let role = attrs[0] as? String ?? ""
            let subrole = attrs[1] as? String ?? ""

            if subrole == "AXSecureTextField" || role == "AXSecureTextField" {
                if let frame = Self.extractFrame(posRaw: attrs[6], sizeRaw: attrs[7]), frame.width >= 4, frame.height >= 4 {
                    rects.append(frame)
                }
                return
            }

            if role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) {
                let titleLower = (Self.firstNonEmptyStrings(attrs[2], attrs[3], attrs[4], attrs[5]) ?? "").lowercased()
                if Self.sensitiveFieldHints.contains(where: { titleLower.contains($0) }),
                   let frame = Self.extractFrame(posRaw: attrs[6], sizeRaw: attrs[7]),
                   frame.width >= 4, frame.height >= 4 {
                    rects.append(frame)
                }
            }

            if Self.nonRecursiveLeafRoles.contains(role) { return }
            let nowInWebArea = inWebArea || (role == "AXWebArea")
            for child in childrenForWalk(el, role: role, fallbackRaw: attrs[8]) {
                if visited >= maxVisited || CFAbsoluteTimeGetCurrent() >= deadline { break }
                walk(child, depth: depth + 1, inWebArea: nowInWebArea)
            }
        }

        walk(rootEl, depth: 0, inWebArea: false)
        return rects
    }

    /// Return the cached OS-level AX snapshot for `id` so SafetyGate checks real element titles, not LLM claims.
    public func cachedNode(id: Int) -> AXNodeSnapshot? {
        lock.withLock { snapshotCache[id] }
    }

    /// Hit-test the live macOS Accessibility element at a global top-left point so SafetyGate knows
    /// the TRUE target app, bundle ID, role, and button label even if the LLM omits `label`.
    public func hitTestElement(at globalPoint: CGPoint) -> (appName: String, bundleID: String, title: String, role: String)? {
        guard let detailed = hitTestElementDetailed(at: globalPoint) else { return nil }
        return (detailed.appName, detailed.bundleID, detailed.title, detailed.role)
    }

    /// Detailed hit-test also returning owning PID (for C4 unfocused window wake-up) and element rect (for C11a spotlight).
    public func hitTestElementDetailed(
        at globalPoint: CGPoint
    ) -> (appName: String, bundleID: String, title: String, role: String, pid: pid_t, frame: CGRect?)? {
        guard isTrusted(prompt: false) else { return nil }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.15)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float(globalPoint.x), Float(globalPoint.y), &el) == .success,
              let el else {
            return nil
        }
        var resolvedEl = el
        var pid: pid_t = 0
        AXUIElementGetPid(resolvedEl, &pid)

        // If AX hit-testing lands on Benson's own transient floating HUD/Status Pill outside our Settings
        // popover while another app (e.g. Brave's URL bar) is frontmost, pierce through to the real
        // frontmost app so SafetyGate inspects the true target instead of false-blocking our own HUD!
        if pid == getpid(),
           !PopoverMetricsState.isPointInsideOpenSettingsPopover(globalPoint),
           let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != getpid() {
            let frontPID = front.processIdentifier
            let frontAppEl = AXUIElementCreateApplication(frontPID)
            AXUIElementSetMessagingTimeout(frontAppEl, 0.15)
            var underEl: AXUIElement?
            if AXUIElementCopyElementAtPosition(frontAppEl, Float(globalPoint.x), Float(globalPoint.y), &underEl) == .success,
               let underEl {
                resolvedEl = underEl
                pid = frontPID
            } else {
                return (front.localizedName ?? "", front.bundleIdentifier ?? "", "", "", frontPID, nil)
            }
        }

        AXUIElementSetMessagingTimeout(resolvedEl, 0.15)
        let runningApp = NSRunningApplication(processIdentifier: pid)
        let appName = runningApp?.localizedName ?? ""
        let bundleID = runningApp?.bundleIdentifier ?? ""
        let attrs = multiAttrs(resolvedEl, AXStaticAttrs.shared.hitTestAttrs, count: AXStaticAttrs.shared.hitTestCount)
        let role = attrs[0] as? String ?? ""
        let title = Self.firstNonEmptyStrings(attrs[1], attrs[2], attrs[3], attrs[4]) ?? ""
        let frame = frameAttr(resolvedEl)
        return (appName, bundleID, title, role, pid, frame)
    }

    // MARK: - C6: Safe Selected Text Reader

    /// Safely reads `kAXSelectedTextAttribute` from the frontmost app's focused element ONLY when:
    /// - Frontmost app is NOT system/self and NOT Privacy-blocked
    /// - Secure Event Input is inactive and focused element is NOT `AXSecureTextField` / password input
    /// Always runs `PrivacyRedactor.redactText(...)` on the extracted string.
    public func readSelectedTextIfSafe(excludedAppNames: Set<String> = []) -> String? {
        guard isTrusted(prompt: false), !IsSecureEventInputEnabled() else { return nil }
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let appName = front.localizedName ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) { return nil }
        if !excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames) {
            return nil
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.18)
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focusedObj else {
            return nil
        }
        let focusedEl = focusedObj as! AXUIElement
        AXUIElementSetMessagingTimeout(focusedEl, 0.18)

        let role = stringAttr(focusedEl, kAXRoleAttribute) ?? ""
        let subrole = stringAttr(focusedEl, kAXSubroleAttribute) ?? ""
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return nil
        }
        let titleLower = (stringAttr(focusedEl, kAXTitleAttribute) ?? stringAttr(focusedEl, kAXDescriptionAttribute) ?? "").lowercased()
        if Self.sensitiveFieldHints.contains(where: { titleLower.contains($0) }) {
            return nil
        }

        guard let rawSelected = stringAttr(focusedEl, kAXSelectedTextAttribute) else {
            return nil
        }
        let trimmed = rawSelected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(PrivacyRedactor.redactText(trimmed).prefix(2500))
    }

    // MARK: - C7: Native macOS Menu Bar Walker & Direct Invoker (`ax_menu`)

    private func loadMenuItemsLockedOrFresh(for pid: pid_t) -> [CachedMenuItem] {
        let now = CFAbsoluteTimeGetCurrent()
        if let cached = lock.withLock({ menuBarCache }),
           cached.pid == pid,
           now < cached.expiresAt {
            return cached.items
        }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.20)
        var barObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &barObj) == .success,
              let barObj else {
            return []
        }
        let menuBar = barObj as! AXUIElement
        AXUIElementSetMessagingTimeout(menuBar, 0.20)

        var collected: [CachedMenuItem] = []
        let deadline = CFAbsoluteTimeGetCurrent() + 0.22
        let maxItems = 260

        func walkMenu(_ el: AXUIElement, pathPrefix: String, depth: Int) {
            guard depth <= 4, collected.count < maxItems, CFAbsoluteTimeGetCurrent() < deadline else { return }
            var childrenObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenObj) == .success,
                  let children = childrenObj as? [AXUIElement] else {
                return
            }

            for child in children {
                if collected.count >= maxItems || CFAbsoluteTimeGetCurrent() >= deadline { break }
                AXUIElementSetMessagingTimeout(child, 0.12)
                let role = stringAttr(child, kAXRoleAttribute) ?? ""
                let title = (stringAttr(child, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                if role == (kAXMenuBarItemRole as String) {
                    if title.isEmpty || title == "Apple" { continue }
                    walkMenu(child, pathPrefix: title, depth: depth + 1)
                    continue
                }
                if role == (kAXMenuRole as String) {
                    walkMenu(child, pathPrefix: pathPrefix, depth: depth + 1)
                    continue
                }
                if role == (kAXMenuItemRole as String) {
                    if title.isEmpty { continue }
                    var enabledRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(child, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                       let num = enabledRef as? Bool, !num {
                        continue
                    }
                    let fullPath = pathPrefix.isEmpty ? title : "\(pathPrefix) > \(title)"
                    var subChildrenObj: CFTypeRef?
                    let hasSubmenu = (AXUIElementCopyAttributeValue(child, kAXChildrenAttribute as CFString, &subChildrenObj) == .success)
                        && ((subChildrenObj as? [AXUIElement])?.isEmpty == false)
                    if hasSubmenu {
                        walkMenu(child, pathPrefix: fullPath, depth: depth + 1)
                    } else {
                        collected.append(CachedMenuItem(title: title, fullPath: fullPath, element: child))
                    }
                }
            }
        }

        walkMenu(menuBar, pathPrefix: "", depth: 0)
        lock.withLock {
            menuBarCache = (pid: pid, expiresAt: CFAbsoluteTimeGetCurrent() + 10.0, items: collected)
        }
        return collected
    }

    /// Invoke a frontmost app's native macOS menu bar item in ~15 ms via `kAXPressAction` with zero cursor movement.
    public func invokeMenuItem(
        matching query: String,
        excludedAppNames: Set<String> = []
    ) -> (ok: Bool, detail: String, matchedTitle: String?) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return (false, "Empty menu target", nil) }
        guard isTrusted(prompt: false) else { return (false, "Accessibility permission not granted", nil) }
        guard let front = NSWorkspace.shared.frontmostApplication else { return (false, "No frontmost app", nil) }

        let appName = front.localizedName ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) {
            return (false, "Blocked menu access on protected/self app", nil)
        }
        if !excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames) {
            return (false, "Blocked menu access on Privacy Shield app (\(appName))", nil)
        }

        let items = loadMenuItemsLockedOrFresh(for: front.processIdentifier)
        guard !items.isEmpty else {
            return (false, "No menu bar items available in \(appName)", nil)
        }

        let qLow = q.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
        func norm(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let match: CachedMenuItem? =
            items.first(where: { norm($0.fullPath) == qLow }) ??
            items.first(where: { norm($0.title) == qLow }) ??
            items.first(where: { norm($0.title).hasPrefix(qLow) }) ??
            items.first(where: { norm($0.fullPath).hasSuffix("> \(qLow)") }) ??
            items.first(where: { norm($0.title).contains(qLow) || norm($0.fullPath).contains(qLow) })

        guard let target = match else {
            return (false, "Menu item '\(q)' not found in \(appName)", nil)
        }

        let err = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
        if err == .success {
            return (true, "Menu '\(target.fullPath)' invoked", target.fullPath)
        }
        return (false, "AXPress failed on menu '\(target.fullPath)' (\(err.rawValue))", target.fullPath)
    }

    public func cachedMenuSummary(excludedAppNames: Set<String> = [], limit: Int = 24) -> [String] {
        guard isTrusted(prompt: false), let front = NSWorkspace.shared.frontmostApplication else { return [] }
        let appName = front.localizedName ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) { return [] }
        if !excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames) {
            return []
        }
        return loadMenuItemsLockedOrFresh(for: front.processIdentifier).prefix(limit).map(\.fullPath)
    }

    private func supportsPressAction(_ el: AXUIElement) -> Bool {
        var actionsRef: CFArray?
        guard AXUIElementCopyActionNames(el, &actionsRef) == .success,
              let names = actionsRef as? [String] else {
            return false
        }
        return names.contains(kAXPressAction as String)
    }

    /// True if the frontmost app's currently focused AX element is a text input (prevents media key shortcuts
    /// like YouTube `0`–`9` seek digits from typing into search or comment boxes).
    public func isFocusedElementTextInput() -> Bool {
        guard isTrusted(prompt: false) else { return false }
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.10)
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focusedObj else {
            return false
        }
        let focusedEl = focusedObj as! AXUIElement
        AXUIElementSetMessagingTimeout(focusedEl, 0.10)
        let role = stringAttr(focusedEl, kAXRoleAttribute) ?? ""
        let textRoles: Set<String> = [
            "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField"
        ]
        return textRoles.contains(role)
    }

    /// Attempt a pure background Accessibility `kAXPressAction` directly at a global point WITHOUT
    /// moving the user's physical mouse cursor (used in Background Mode).
    /// Strictly restricted to discrete non-positional controls (buttons/links/tabs/checkboxes) so positional
    /// controls like video progress sliders, text inputs, chat rows, and canvases ALWAYS receive an exact `(x, y)` click!
    public func backgroundPress(at globalPoint: CGPoint) -> (ok: Bool, detail: String) {
        guard isTrusted(prompt: false) else { return (false, "AX not trusted") }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.15)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float(globalPoint.x), Float(globalPoint.y), &el) == .success,
              var hitEl = el else {
            return (false, "No AX element at point")
        }
        var hitPID: pid_t = 0
        AXUIElementGetPid(hitEl, &hitPID)
        if hitPID == getpid() {
            guard !PopoverMetricsState.isPointInsideOpenSettingsPopover(globalPoint),
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != getpid() else {
                return (false, "Blocked background AXPress on Benson UI")
            }
            let frontAppEl = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(frontAppEl, 0.15)
            var underEl: AXUIElement?
            guard AXUIElementCopyElementAtPosition(frontAppEl, Float(globalPoint.x), Float(globalPoint.y), &underEl) == .success,
                  let underEl else {
                return (false, "No underlying AX element under overlay")
            }
            hitEl = underEl
        }

        let positionalOrTextRoles: Set<String> = [
            "AXSlider", "AXValueIndicator", "AXScrollBar",
            "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField",
            "AXWebArea", "AXCanvas"
        ]
        let discretePressableRoles: Set<String> = [
            "AXButton", "AXLink", "AXMenuItem", "AXCheckBox",
            "AXRadioButton", "AXPopUpButton", "AXTab", "AXDisclosureTriangle"
        ]

        AXUIElementSetMessagingTimeout(hitEl, 0.12)
        let hitRole = stringAttr(hitEl, kAXRoleAttribute) ?? ""
        if positionalOrTextRoles.contains(hitRole) {
            return (false, "Positional or text element (\(hitRole)) — use coordinate click")
        }

        var current: AXUIElement? = hitEl
        for _ in 0..<4 {
            guard let node = current else { break }
            AXUIElementSetMessagingTimeout(node, 0.15)
            let role = stringAttr(node, kAXRoleAttribute) ?? ""
            if role == (kAXWindowRole as String) || role == (kAXApplicationRole as String) || positionalOrTextRoles.contains(role) {
                break
            }
            if discretePressableRoles.contains(role), supportsPressAction(node) {
                if let frame = frameAttr(node), (frame.width > 360 || frame.height > 120) {
                    return (false, "Large container (\(Int(frame.width))x\(Int(frame.height))) — use coordinate click")
                }
                if AXUIElementPerformAction(node, kAXPressAction as CFString) == .success {
                    return (true, "Background AXPress at (\(Int(globalPoint.x)),\(Int(globalPoint.y)))")
                }
            }
            var parentRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parentRef) == .success,
               let parentObj = parentRef,
               CFGetTypeID(parentObj) == AXUIElementGetTypeID() {
                current = (parentObj as! AXUIElement)
            } else {
                break
            }
        }
        return (false, "Element does not support safe background AXPress")
    }

    /// Press a cached AX element directly (falls back to CGEvent click at its center unless `backgroundOnly == true`).
    public func press(id: Int, backgroundOnly: Bool = false) -> (ok: Bool, point: CGPoint?, detail: String) {
        lock.lock()
        let el = elementCache[id]
        let snap = snapshotCache[id]
        lock.unlock()

        guard let el else { return (false, nil, "AX element #\(id) not found") }
        let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
        if err == .success {
            return (true, snap?.center, "AXPress #\(id)")
        }
        if let pt = liveOrCachedCenter(for: el, snap: snap) {
            if backgroundOnly {
                InputInjector.shared.clickPreservingCursor(at: pt)
                return (true, pt, "Background click-and-restore on AX #\(id)")
            }
            InputInjector.shared.click(at: pt)
            return (true, pt, "Clicked center of AX #\(id)")
        }
        return (false, nil, "AXPress #\(id) failed (\(err.rawValue))")
    }

    /// Set text value directly on a cached text field (instant, no keystroke delay or cursor hijack).
    public func setValue(id: Int, value: String, backgroundOnly: Bool = false) -> (ok: Bool, point: CGPoint?, detail: String) {
        lock.lock()
        let el = elementCache[id]
        let snap = snapshotCache[id]
        lock.unlock()

        guard let el else { return (false, nil, "AX element #\(id) not found") }
        if !backgroundOnly {
            AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFTypeRef)
        if err == .success {
            var readBackRef: CFTypeRef?
            let readBack: String? = (AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &readBackRef) == .success)
                ? (readBackRef as? String)
                : nil
            if readBack == nil || readBack == value {
                return (true, snap?.center, "AXSetValue #\(id)")
            }
        }
        if let pt = liveOrCachedCenter(for: el, snap: snap) {
            if InputInjector.shared.isSecureInputActive() {
                return (false, pt, "Paused: macOS Secure Input active")
            }
            if backgroundOnly {
                InputInjector.shared.clickPreservingCursor(at: pt)
            } else {
                InputInjector.shared.click(at: pt)
            }
            if !isSecureField(el, snap: snap) {
                InputInjector.shared.pressHotkey(["cmd", "a"])
                usleep(20_000)
            }
            InputInjector.shared.typeText(value)
            return (true, pt, "Focused & typed into #\(id)")
        }
        return (false, nil, "AXSetValue #\(id) failed")
    }

    /// Zero-LLM fast lookup: find best matching element by label on the active window.
    public func findBestMatch(label query: String, excludedAppNames: Set<String> = []) -> AXNodeSnapshot? {
        let snap = captureFrontmostSnapshot(maxElements: 100, maxDepth: 9, excludedAppNames: excludedAppNames)
        return findBestMatch(label: query, in: snap)
    }

    public func findBestMatch(label query: String, in snap: DesktopContextSnapshot) -> AXNodeSnapshot? {
        let q = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }

        if let exact = snap.elements.first(where: { $0.title.lowercased() == q }) {
            return exact
        }
        if let prefix = snap.elements.first(where: { $0.title.lowercased().hasPrefix(q) }) {
            return prefix
        }
        return snap.elements.first(where: { $0.title.lowercased().contains(q) })
    }

    /// Zero-LLM fast lookup for text inputs (e.g. "chat", "search", "message") used by live streaming dictation.
    public func findBestTextField(matching query: String, excludedAppNames: Set<String> = []) -> AXNodeSnapshot? {
        let snap = captureFrontmostSnapshot(maxElements: 90, maxDepth: 9, excludedAppNames: excludedAppNames)
        let q = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let textInputs = snap.elements.filter { el in
            let r = el.role.lowercased()
            return r.contains("textfield") || r.contains("textarea") || r.contains("searchfield") || r.contains("combobox")
        }
        if !q.isEmpty {
            if let hit = textInputs.first(where: { $0.title.lowercased().contains(q) }) {
                return hit
            }
            if let anyHit = findBestMatch(label: q, in: snap) {
                return anyHit
            }
        }
        return textInputs.first
    }

    // MARK: - Low-level Batched AX helpers

    private func multiAttrs(_ el: AXUIElement, _ cfNames: CFArray, count expectedCount: Int) -> [Any?] {
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(el, cfNames, [], &valuesRef) == .success,
              let valuesRef else {
            return Array(repeating: nil, count: expectedCount)
        }
        let count = CFArrayGetCount(valuesRef)
        var out: [Any?] = []
        out.reserveCapacity(expectedCount)
        for i in 0..<expectedCount {
            if i < count, let ptr = CFArrayGetValueAtIndex(valuesRef, i) {
                let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
                out.append(obj)
            } else {
                out.append(nil)
            }
        }
        return out
    }

    private static func extractFrame(posRaw: Any?, sizeRaw: Any?) -> CGRect? {
        guard let posRaw, let sizeRaw else { return nil }
        let posObj = posRaw as AnyObject
        let sizeObj = sizeRaw as AnyObject
        guard CFGetTypeID(posObj) == AXValueGetTypeID(),
              CFGetTypeID(sizeObj) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posObj as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeObj as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private static func firstNonEmptyStrings(_ a: Any?, _ b: Any?, _ c: Any?, _ d: Any?) -> String? {
        for raw in [a, b, c, d] {
            if let s = raw as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success, let val else {
            return nil
        }
        if let s = val as? String, !s.isEmpty { return s }
        return nil
    }

    private func frameAttr(_ el: AXUIElement) -> CGRect? {
        let vals = multiAttrs(el, AXStaticAttrs.shared.frameAttrs, count: AXStaticAttrs.shared.frameCount)
        return Self.extractFrame(posRaw: vals[0], sizeRaw: vals[1])
    }

    private func liveOrCachedCenter(for el: AXUIElement, snap: AXNodeSnapshot?) -> CGPoint? {
        AXUIElementSetMessagingTimeout(el, 0.15)
        if let live = frameAttr(el),
           !live.isEmpty,
           live.origin.x.isFinite, live.origin.y.isFinite,
           live.width.isFinite, live.height.isFinite {
            return CGPoint(x: live.midX, y: live.midY)
        }
        return snap?.center
    }

    private func isSecureField(_ el: AXUIElement, snap: AXNodeSnapshot?) -> Bool {
        if IsSecureEventInputEnabled() { return true }
        let role = stringAttr(el, kAXRoleAttribute) ?? ""
        let subrole = stringAttr(el, kAXSubroleAttribute) ?? ""
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return true }
        if let snapRole = snap?.role, snapRole.contains("SecureTextField") { return true }
        let titleLower = (firstNonEmpty([
            stringAttr(el, kAXTitleAttribute),
            stringAttr(el, kAXDescriptionAttribute),
            snap?.title
        ]) ?? "").lowercased()
        return Self.sensitiveFieldHints.contains(where: { titleLower.contains($0) })
    }

    private func focusedSecureFieldRect(in appEl: AXUIElement) -> CGRect? {
        guard IsSecureEventInputEnabled() else { return nil }
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focusedObj else {
            return nil
        }
        let focusedEl = focusedObj as! AXUIElement
        guard let frame = frameAttr(focusedEl), frame.width >= 4, frame.height >= 4 else {
            return nil
        }
        return frame
    }

    private func childrenForWalk(_ el: AXUIElement, role: String, fallbackRaw: Any?) -> [AXUIElement] {
        if Self.scrollableContainerRoles.contains(role) {
            var visibleObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXVisibleChildrenAttribute as CFString, &visibleObj) == .success,
               let visible = visibleObj as? [AXUIElement],
               !visible.isEmpty {
                return visible
            }
        }
        return (fallbackRaw as? [AXUIElement]) ?? []
    }

    private func isEnhancedUIEnabled(on appEl: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, &ref) == .success,
              let enabled = ref as? Bool else {
            return false
        }
        return enabled
    }

    private static func looksLikeElectronApp(bundleID: String, bundleURL: URL?) -> Bool {
        if bundleID.lowercased().contains("electron") { return true }
        if let bundleURL {
            let frameworkPath = bundleURL
                .appendingPathComponent("Contents/Frameworks/Electron Framework.framework", isDirectory: true)
                .path
            if FileManager.default.fileExists(atPath: frameworkPath) {
                return true
            }
        }
        return false
    }

    private func firstNonEmpty(_ candidates: [String?]) -> String? {
        for c in candidates {
            if let s = c?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return nil
    }

    public enum WindowTileLayout: Sendable {
        case leftHalf
        case rightHalf
        case maximize
    }

    /// Instant (~2 ms) native AX window tiling/maximize onto `visibleBoundsTopLeft` (top-left display coordinates).
    @discardableResult
    public func arrangeFrontmostWindow(
        _ layout: WindowTileLayout,
        visibleBoundsTopLeft: CGRect,
        excludedAppNames: Set<String> = []
    ) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let name = front.localizedName ?? ""
        let bid = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid) { return false }
        if !excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bid, userExcludedApps: excludedAppNames) {
            return false
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef else {
            return false
        }
        let win = winRef as! AXUIElement
        AXUIElementSetMessagingTimeout(win, 0.25)

        let target: CGRect
        switch layout {
        case .leftHalf:
            target = CGRect(
                x: visibleBoundsTopLeft.minX,
                y: visibleBoundsTopLeft.minY,
                width: floor(visibleBoundsTopLeft.width / 2.0),
                height: visibleBoundsTopLeft.height
            )
        case .rightHalf:
            let halfW = floor(visibleBoundsTopLeft.width / 2.0)
            target = CGRect(
                x: visibleBoundsTopLeft.minX + halfW,
                y: visibleBoundsTopLeft.minY,
                width: visibleBoundsTopLeft.width - halfW,
                height: visibleBoundsTopLeft.height
            )
        case .maximize:
            target = visibleBoundsTopLeft
        }

        var origin = target.origin
        var size = target.size
        guard let posVal = AXValueCreate(.cgPoint, &origin),
              let sizeVal = AXValueCreate(.cgSize, &size) else {
            return false
        }
        // Temporarily suppress AXEnhancedUserInterface only when already enabled so Chromium/Electron/VoiceOver
        // apps don't animate or fight AXPosition/AXSize mutations, then restore immediately.
        let wasEnhanced = isEnhancedUIEnabled(on: appEl)
        if wasEnhanced {
            _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
        defer {
            if wasEnhanced {
                _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
        }
        let r1 = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
        let r2 = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
        _ = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
        return r1 == .success || r2 == .success
    }

    /// Expands the frontmost app's window to fill the visible screen (menu bar to Dock, NOT native macOS Full Screen)
    /// when it opens noticeably smaller than the display, skipping already-filled or native full-screen windows.
    @discardableResult
    public func fillFrontmostWindowIfCompact(
        visibleBoundsTopLeft: CGRect,
        excludedAppNames: Set<String> = []
    ) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let name = front.localizedName ?? ""
        let bid = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid) { return false }
        if !excludedAppNames.isEmpty && PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bid, userExcludedApps: excludedAppNames) {
            return false
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.20)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef else {
            return false
        }
        let win = winRef as! AXUIElement
        AXUIElementSetMessagingTimeout(win, 0.20)

        // Never touch native macOS Spaces full-screen windows
        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
           let isFS = fsRef as? Bool, isFS {
            return false
        }

        // Skip if window already fills >= 85% of the visible screen in both dimensions
        if let cur = frameAttr(win),
           cur.width >= visibleBoundsTopLeft.width * 0.85,
           cur.height >= visibleBoundsTopLeft.height * 0.85 {
            return false
        }

        return arrangeFrontmostWindow(.maximize, visibleBoundsTopLeft: visibleBoundsTopLeft, excludedAppNames: excludedAppNames)
    }
}
