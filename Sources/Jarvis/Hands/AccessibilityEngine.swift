import AppKit
import ApplicationServices
import Carbon
import Foundation
import os

/// Shared Privacy Shield app-matching policy used across Accessibility, ScreenCaptureKit, OCR, and SafetyGate.
public enum PrivacyAppPolicy {
    public static let sensitiveBundlePrefixes: [String] = [
        // macOS system security & built-in password / keychain apps
        "com.apple.securityagent",
        "com.apple.localauthentication.uiagent",
        "com.apple.coreservicesuiagent",
        "com.apple.passwords",
        "com.apple.keychainaccess",
        "passwords",
        "keychain access",
        // Password managers, passkeys, authenticators & private apps (parity with Windows PrivacyAppPolicy)
        "1password",
        "1password7",
        "1password8",
        "onepassword",
        "com.1password",
        "com.agilebits.onepassword",
        "com.agilebits.onepassword4",
        "com.agilebits.onepassword7",
        "bitwarden",
        "com.bitwarden",
        "keepass",
        "keepass2",
        "keepassxc",
        "org.keepassxc",
        "dashlane",
        "com.dashlane",
        "lastpass",
        "com.lastpass",
        "protonpass",
        "proton pass",
        "me.proton.pass",
        "ch.protonmail.pass",
        "protonmail",
        "proton mail",
        "ch.protonmail",
        "me.proton.mail",
        "tutanota",
        "tuta",
        "de.tutao.tutanota",
        "enpass",
        "in.sinew.enpass",
        "roboform",
        "com.siber.roboform",
        "nordpass",
        "com.nordpass",
        "keeper",
        "keeperpasswordmanager",
        "com.callpod.keeper",
        "icloudpasswords",
        "icloud passwords",
        "authy",
        "com.authy",
        "com.twilio.authy",
        "ente_auth",
        "ente auth",
        "io.ente.auth",
        "yubico authenticator",
        "com.yubico.yubioath",
        "pwsafe",
        "passwordsafe",
        "strongbox",
        "com.strongboxsafe",
        "macpass",
        "com.hicknhacksoftware.macpass",
        "secrets",
        "com.outercorner.secrets",
        "signal",
        "org.whispersystems.signal-desktop",
        // Crypto wallets & hardware wallet companions
        "ledger live",
        "com.ledger.live",
        "trezor suite",
        "io.trezor.trezorsuite",
        "exodus",
        "com.exodus",
        "phantom",
        "app.phantom",
        "electrum",
        "org.electrum"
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

    private static func normalizePolicyIdentifier(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lastSep = s.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            s = String(s[s.index(after: lastSep)...])
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasSuffix(".app") {
            s = String(s.dropLast(4))
        }
        return s
    }

    private static func matchesPolicyToken(_ candidate: String, _ prefix: String) -> Bool {
        candidate == prefix
            || candidate.hasPrefix(prefix + ".")
            || candidate.hasPrefix(prefix + "-")
            || candidate.hasPrefix(prefix + " ")
    }

    public static func isPrivacyBlocked(
        appName: String,
        bundleID: String,
        userExcludedApps: Set<String>
    ) -> Bool {
        let nameLow = normalizePolicyIdentifier(appName)
        let bidLow = normalizePolicyIdentifier(bundleID)
        guard !nameLow.isEmpty || !bidLow.isEmpty else { return false }

        for rawBlocked in userExcludedApps {
            let blocked = normalizePolicyIdentifier(rawBlocked)
            guard !blocked.isEmpty else { continue }
            if (!nameLow.isEmpty && matchesPolicyToken(nameLow, blocked))
                || (!bidLow.isEmpty && matchesPolicyToken(bidLow, blocked)) {
                return true
            }
        }
        for prefix in sensitiveBundlePrefixes {
            if (!nameLow.isEmpty && matchesPolicyToken(nameLow, prefix))
                || (!bidLow.isEmpty && matchesPolicyToken(bidLow, prefix)) {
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
    public let isFocused: Bool
    public let isEnabled: Bool?
    public let isSelected: Bool?
    public let isExpanded: Bool?

    public init(
        id: Int,
        role: String,
        title: String,
        value: String?,
        x: Int,
        y: Int,
        w: Int,
        h: Int,
        isFocused: Bool = false,
        isEnabled: Bool? = nil,
        isSelected: Bool? = nil,
        isExpanded: Bool? = nil
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.value = value
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.isFocused = isFocused
        self.isEnabled = isEnabled
        self.isSelected = isSelected
        self.isExpanded = isExpanded
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, title, value, x, y, w, h, isFocused, isEnabled, isSelected, isExpanded
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        role = try c.decode(String.self, forKey: .role)
        title = try c.decode(String.self, forKey: .title)
        value = try c.decodeIfPresent(String.self, forKey: .value)
        x = try c.decode(Int.self, forKey: .x)
        y = try c.decode(Int.self, forKey: .y)
        w = try c.decode(Int.self, forKey: .w)
        h = try c.decode(Int.self, forKey: .h)
        isFocused = try c.decodeIfPresent(Bool.self, forKey: .isFocused) ?? false
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled)
        isSelected = try c.decodeIfPresent(Bool.self, forKey: .isSelected)
        isExpanded = try c.decodeIfPresent(Bool.self, forKey: .isExpanded)
    }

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
        var statePart = ""
        if isFocused { statePart += " *focused" }
        if isEnabled == false { statePart += " [disabled]" }
        if isSelected == true { statePart += " [selected]" }
        if let expanded = isExpanded { statePart += expanded ? " [expanded]" : " [collapsed]" }

        if let bounds = imageLogicalBounds, let encoded = imageEncodedSize,
           bounds.width > 0, bounds.height > 0, encoded.width > 0, encoded.height > 0 {
            let cx = CGFloat(x) + CGFloat(w) / 2.0
            let cy = CGFloat(y) + CGFloat(h) / 2.0
            if bounds.contains(CGPoint(x: cx, y: cy)) {
                let sx = encoded.width / bounds.width
                let sy = encoded.height / bounds.height
                if encoded.width <= 1.0 && encoded.height <= 1.0 {
                    let fx = String(format: "%.3f", Double((cx - bounds.origin.x) * sx))
                    let fy = String(format: "%.3f", Double((cy - bounds.origin.y) * sy))
                    let fw = String(format: "%.3f", Double(CGFloat(w) * sx))
                    let fh = String(format: "%.3f", Double(CGFloat(h) * sy))
                    return "[\(id)] \(role) \"\(safeTitle.prefix(60))\"\(valPart)\(statePart) @(\(fx),\(fy)) \(fw)x\(fh)"
                }
                let px = Int(((cx - bounds.origin.x) * sx).rounded())
                let py = Int(((cy - bounds.origin.y) * sy).rounded())
                let pw = max(1, Int((CGFloat(w) * sx).rounded()))
                let ph = max(1, Int((CGFloat(h) * sy).rounded()))
                return "[\(id)] \(role) \"\(safeTitle.prefix(60))\"\(valPart)\(statePart) @(\(px),\(py)) \(pw)x\(ph)"
            }
            return "[\(id)] \(role) \"\(safeTitle.prefix(60))\"\(valPart)\(statePart) [off-crop — use ax_press]"
        }
        return "[\(id)] \(role) \"\(safeTitle.prefix(60))\"\(valPart)\(statePart) @(\(x + w/2),\(y + h/2)) \(w)x\(h)"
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
        let safeWindowTitle = redactSecrets ? PrivacyRedactor.redactText(windowTitle) : windowTitle
        var lines: [String] = [
            "App: \(appName) (\(bundleID))"
        ]
        if imageEncodedSize != nil {
            // Omit raw logical `frame=` / `Display:` when a screenshot is attached so the VLM only sees pixel space.
            lines.append("Window: \"\(safeWindowTitle)\"")
        } else {
            lines.append("Window: \"\(safeWindowTitle)\" frame=(\(Int(windowFrame.origin.x)),\(Int(windowFrame.origin.y)),\(Int(windowFrame.width))x\(Int(windowFrame.height)))")
            lines.append("Display: \(Int(screenSize.width))x\(Int(screenSize.height)) logical pts")
        }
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

    // `[role] + base11 + [children]` (13) — when role was not yet cached.
    let walkAttrsFull: CFArray
    let walkFullCount: Int = 13

    // `base11 + [children]` (12) — when role was cached and is a non-scrollable container.
    let walkAttrsKnown: CFArray
    let walkKnownCount: Int = 12

    // `base11 + [visibleChildren]` (12) — when role was cached and is a scrollable container (avoids `kAXChildrenAttribute`).
    let walkAttrsKnownVisible: CFArray
    let walkKnownVisibleCount: Int = 12

    // `base11` (11) — when role was cached and is a non-recursive leaf.
    let walkAttrsKnownLeaf: CFArray
    let walkKnownLeafCount: Int = 11

    // Compact walk attributes for `captureSecureFieldRects` (role, subrole, title, desc, help, placeholder, pos, size, children).
    let secureWalkAttrs: CFArray
    let secureWalkCount: Int = 9

    let windowMetaAttrs: CFArray
    let windowMetaCount: Int = 3

    let hitTestAttrs: CFArray
    let hitTestCount: Int = 5

    let selectedTextAttrs: CFArray
    let selectedTextCount: Int = 5

    let focusedInputAttrs: CFArray
    let focusedInputCount: Int = 3

    let roleAndSubroleAttrs: CFArray
    let roleAndSubroleCount: Int = 2

    let frameAttrs: CFArray
    let frameCount: Int = 2

    private init() {
        let base11: [CFString] = [
            kAXSubroleAttribute as CFString,     // +0
            kAXTitleAttribute as CFString,       // +1
            kAXDescriptionAttribute as CFString, // +2
            kAXHelpAttribute as CFString,        // +3
            "AXPlaceholderValue" as CFString,    // +4
            kAXPositionAttribute as CFString,    // +5
            kAXSizeAttribute as CFString,        // +6
            kAXEnabledAttribute as CFString,     // +7
            kAXSelectedAttribute as CFString,    // +8
            kAXExpandedAttribute as CFString,    // +9
            kAXTitleUIElementAttribute as CFString // +10
        ]
        walkAttrsFull = ([kAXRoleAttribute as CFString] + base11 + [kAXChildrenAttribute as CFString]) as CFArray
        walkAttrsKnown = (base11 + [kAXChildrenAttribute as CFString]) as CFArray
        walkAttrsKnownVisible = (base11 + [kAXVisibleChildrenAttribute as CFString]) as CFArray
        walkAttrsKnownLeaf = base11 as CFArray

        secureWalkAttrs = [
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

        selectedTextAttrs = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXSelectedTextAttribute as CFString
        ] as CFArray

        focusedInputAttrs = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString,
            "AXEditableAncestor" as CFString
        ] as CFArray

        roleAndSubroleAttrs = [
            kAXRoleAttribute as CFString,
            kAXSubroleAttribute as CFString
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

    private struct ConfirmationCardState: Sendable {
        var isVisible: Bool = false
        var cgFrame: CGRect? = nil
    }

    private static let confirmationCardLock = OSAllocatedUnfairLock(initialState: ConfirmationCardState())

    /// Thread-safe hook updated by `StatusPillController` so AX hit-testing / `backgroundPress` / `raiseWindow`
    /// never pierce `pid == getpid()` into windows behind an active confirmation card.
    public nonisolated static var isConfirmationCardVisible: Bool {
        get { confirmationCardLock.withLock { $0.isVisible } }
        set {
            confirmationCardLock.withLock { state in
                state.isVisible = newValue
                if !newValue { state.cgFrame = nil }
            }
        }
    }

    /// Global macOS top-left rect of the active confirmation card (nil when hidden or unmeasured).
    public nonisolated static var activeConfirmationRect: CGRect? {
        get { confirmationCardLock.withLock { $0.isVisible ? $0.cgFrame : nil } }
        set {
            confirmationCardLock.withLock { state in
                state.isVisible = (newValue != nil)
                state.cgFrame = newValue
            }
        }
    }

    /// Atomic update matching `PopoverMetricsState.setPopoverVisible(_:cgFrame:)`.
    public nonisolated static func setConfirmationCardVisible(_ visible: Bool, cgFrame: CGRect? = nil) {
        confirmationCardLock.withLock { state in
            state.isVisible = visible
            state.cgFrame = visible ? cgFrame : nil
        }
    }

    /// Returns `true` when a confirmation card is visible and `point` falls inside it (or its frame is not yet known).
    public nonisolated static func isPointInsideActiveConfirmationCard(_ point: CGPoint, padding: CGFloat = 12) -> Bool {
        confirmationCardLock.withLock { state in
            guard state.isVisible else { return false }
            guard let rect = state.cgFrame else { return true }
            return rect.insetBy(dx: -padding, dy: -padding).contains(point)
        }
    }

    private let lock = NSLock()
    private var elementCache: [Int: AXUIElement] = [:]
    private var snapshotCache: [Int: AXNodeSnapshot] = [:]
    private var webElementIDs: Set<Int> = []
    private var enhancedPIDs: Set<pid_t> = []
    private var menuBarCache: (pid: pid_t, expiresAt: CFAbsoluteTime, items: [CachedMenuItem])?

    private static let interactiveRoles: Set<String> = [
        kAXButtonRole as String,
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXCheckBoxRole as String,
        "AXSwitch",
        kAXRadioButtonRole as String,
        kAXPopUpButtonRole as String,
        kAXComboBoxRole as String,
        kAXMenuButtonRole as String,
        kAXMenuItemRole as String,
        kAXSliderRole as String,
        "AXDisclosureTriangle",
        "AXIncrementor",
        "AXLink",
        "AXTab",
        "AXSearchField",
        "AXCell",
        "AXRow",
        "AXOutlineRow"
    ]

    private static let valueBearingRoles: Set<String> = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
        "AXSearchField",
        kAXCheckBoxRole as String,
        "AXSwitch",
        kAXRadioButtonRole as String,
        kAXSliderRole as String,
        kAXPopUpButtonRole as String,
        "AXTab",
        "AXIncrementor"
    ]

    private static let toggleValueRoles: Set<String> = [
        kAXCheckBoxRole as String,
        "AXSwitch",
        kAXRadioButtonRole as String,
        "AXTab"
    ]

    private static let overlayRolesOrSubroles: Set<String> = [
        "AXSheet", "AXDialog", "AXPopover", "AXMenu", "AXSystemDialog", "AXFloatingWindow"
    ]

    private static let rowOrCellRoles: Set<String> = [
        "AXRow", "AXCell", "AXOutlineRow"
    ]

    private static let wrapperGroupRoles: Set<String> = [
        kAXGroupRole as String, "AXGenericContainer", "AXSection"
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
        "AXSwitch",
        kAXRadioButtonRole as String
    ]

    private static let scrollableContainerRoles: Set<String> = [
        "AXScrollArea", "AXTable", "AXOutline", "AXList"
    ]

    private static let sensitiveFieldHints: [String] = [
        "password", "passcode", "pin", "cvv", "cvc", "otp", "secret", "api key", "private key", "token"
    ]

    private static let openAndSavePanelBundleID = "com.apple.appkit.xpc.openandsavepanelservice"

    private init() {}

    /// Resolves the active display bounds (global top-left CoreGraphics coordinates) containing `rect`,
    /// falling back to largest intersection, then main display.
    public nonisolated static func displayBounds(containing rect: CGRect) -> CGRect {
        let fallbackMain: () -> CGRect = {
            let main = CGDisplayBounds(CGMainDisplayID())
            return (main.width > 0 && main.height > 0) ? main : CGRect(x: 0, y: 0, width: 1440, height: 900)
        }
        guard rect.width > 0 && rect.height > 0 else { return fallbackMain() }
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success, count > 0 else {
            return fallbackMain()
        }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var bestBounds: CGRect?
        var bestArea: CGFloat = 0
        for i in 0..<Int(count) {
            let b = CGDisplayBounds(displays[i])
            if b.contains(center) {
                return b
            }
            let inter = b.intersection(rect)
            if !inter.isNull {
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestBounds = b
                }
            }
        }
        return bestBounds ?? fallbackMain()
    }

    /// Convenience helper returning the focused window frame & title for `pid` (or the frontmost app when `nil`).
    public func focusedWindow(for pid: pid_t? = nil) -> (frame: CGRect, title: String)? {
        let targetPID = pid ?? (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        return focusedWindowHint(for: targetPID)
    }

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
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> DesktopContextSnapshot {
        let clock = ContinuousClock()
        let start = clock.now
        let mainDisplayBounds = CGDisplayBounds(CGMainDisplayID())
        var screenSize = (mainDisplayBounds.width > 0 && mainDisplayBounds.height > 0)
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
        if (privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames))
            || PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) {
            lock.lock()
            self.elementCache = [:]
            self.snapshotCache = [:]
            self.webElementIDs = []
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

        let appEl = AXUIElementCreateApplication(pid)
        // Strictly bound per-IPC AX timeout (0.25s vs macOS's 6.0s default!) so a heavy loading Chromium/Electron tab
        // like chess.com or YouTube can NEVER freeze perception for 5–10+ seconds!
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        // Enable Chrome/Electron AX tree once per PID instead of repeating IPC on every turn.
        // For Electron apps, prefer `AXManualAccessibility` first (avoids VoiceOver layout/animation quirks),
        // falling back to `AXEnhancedUserInterface` only on failure.
        let isElectron = Self.looksLikeElectronApp(bundleID: bundleID, bundleURL: frontApp.bundleURL)
        let alreadyEnhanced = lock.withLock { enhancedPIDs.contains(pid) }
        var didNewlyEnhance = false
        if !alreadyEnhanced {
            let wasAlreadyTrue = isEnhancedUIEnabled(on: appEl)
                || (isElectron && isBoolAttrTrue(on: appEl, attr: "AXManualAccessibility"))
            var activated = wasAlreadyTrue
            if !wasAlreadyTrue {
                if isElectron {
                    let manualErr = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    if manualErr == .success {
                        activated = true
                    } else {
                        let enhancedErr = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                        activated = (enhancedErr == .success)
                    }
                } else {
                    let enhancedErr = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                    if enhancedErr == .success {
                        activated = true
                    } else if enhancedErr == .attributeUnsupported {
                        let manualErr = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                        activated = (manualErr == .success)
                    }
                }
            }
            if activated {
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
        let rootKnownRole: String?
        let hasFocusedWindow: Bool
        var windowTitle = ""
        var windowFrame = CGRect(origin: .zero, size: screenSize)

        if winErr == .success, let winEl = Self.asAXElement(windowObj) {
            AXUIElementSetMessagingTimeout(winEl, 0.25)
            rootEl = winEl
            rootKnownRole = nil
            hasFocusedWindow = true
            let meta = multiAttrs(winEl, AXStaticAttrs.shared.windowMetaAttrs, count: AXStaticAttrs.shared.windowMetaCount)
            windowTitle = meta[0] as? String ?? ""
            windowFrame = Self.extractFrame(posRaw: meta[1], sizeRaw: meta[2]) ?? windowFrame
            let resolvedDisplay = Self.displayBounds(containing: windowFrame)
            if resolvedDisplay.width > 0 && resolvedDisplay.height > 0 {
                screenSize = resolvedDisplay.size
            }
        } else {
            rootEl = appEl
            rootKnownRole = kAXApplicationRole as String
            hasFocusedWindow = false
        }

        let visibleClipRect: CGRect = (windowFrame.width > 0 && windowFrame.height > 0)
            ? windowFrame.insetBy(dx: -120, dy: -120)
            : CGRect(origin: .zero, size: screenSize).insetBy(dx: -120, dy: -120)

        var nodes: [AXNodeSnapshot] = []
        var secureRects: [CGRect] = []
        var newCache: [Int: AXUIElement] = [:]
        var newSnaps: [Int: AXNodeSnapshot] = [:]
        var newWebIDs: Set<Int> = []
        var nextId = 1
        var visited = 0
        var chromeNodesAdded = 0
        var foundWebContent = false
        var pressActionChecks = 0
        let maxPressActionChecks = maxElements <= 30 ? min(30, maxElements) : 90
        let maxChromeNodes = 6
        let maxVisited = 750
        let maxRawDepth = 40
        var walkDeadline = CFAbsoluteTimeGetCurrent() + 0.22
        let staticAttrs = AXStaticAttrs.shared

        struct WalkItem {
            let el: AXUIElement
            let depth: Int
            let rawDepth: Int
            let inWebArea: Bool
            let inChrome: Bool
            let inOverlay: Bool
            let knownRole: String?
        }

        func rankForRole(_ role: String) -> Int {
            switch role {
            case "AXSheet", "AXDialog", "AXPopover", "AXMenu", "AXSystemDialog", "AXFloatingWindow":
                return 0
            case "AXWebArea":
                return 1
            case "AXScrollArea", "AXSplitGroup":
                return 2
            case "AXGroup", "AXTabGroup":
                return 3
            case "AXToolbar", "AXMenuBar":
                return 5
            default:
                return 4
            }
        }

        func childRoleAndRank(_ child: AXUIElement) -> (role: String, rank: Int) {
            let role = stringAttr(child, kAXRoleAttribute) ?? ""
            return (role, rankForRole(role))
        }

        func collectOverlayRoots(focusedAppEl: AXUIElement?, focusedAppBundleID: String?) -> [(el: AXUIElement, role: String?)] {
            var overlays: [(el: AXUIElement, role: String?)] = []
            func appendUnique(_ candidate: AXUIElement, role: String?) {
                if CFEqual(candidate, rootEl) { return }
                if overlays.contains(where: { CFEqual($0.el, candidate) }) { return }
                overlays.append((candidate, role))
            }

            // 1. Out-of-process Save/Open panels (`com.apple.appkit.xpc.openAndSavePanelService`)
            if let fApp = focusedAppEl,
               focusedAppBundleID?.lowercased() == Self.openAndSavePanelBundleID {
                AXUIElementSetMessagingTimeout(fApp, 0.12)
                var fWinRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(fApp, kAXFocusedWindowAttribute as CFString, &fWinRef) == .success,
                   let fWin = Self.asAXElement(fWinRef) {
                    AXUIElementSetMessagingTimeout(fWin, 0.15)
                    appendUnique(fWin, role: "AXSheet")
                } else {
                    var fWinsRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(fApp, kAXWindowsAttribute as CFString, &fWinsRef) == .success,
                       let fWins = fWinsRef as? [AXUIElement] {
                        for w in fWins.prefix(4) {
                            AXUIElementSetMessagingTimeout(w, 0.15)
                            appendUnique(w, role: "AXSheet")
                        }
                    }
                }
            }

            // 2. Attached sheets on the focused window (`"AXSheets"`)
            if hasFocusedWindow {
                var sheetsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(rootEl, "AXSheets" as CFString, &sheetsRef) == .success,
                   let sheets = sheetsRef as? [AXUIElement] {
                    for s in sheets.prefix(4) {
                        AXUIElementSetMessagingTimeout(s, 0.15)
                        appendUnique(s, role: "AXSheet")
                    }
                }
            }

            // 3. Floating dialogs, popovers, sheets, and open menus belonging to the frontmost app
            var winsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
               let wins = winsRef as? [AXUIElement] {
                for w in wins.prefix(8) {
                    if CFEqual(w, rootEl) { continue }
                    AXUIElementSetMessagingTimeout(w, 0.12)
                    let rs = multiAttrs(w, staticAttrs.roleAndSubroleAttrs, count: staticAttrs.roleAndSubroleCount)
                    let r = rs[0] as? String ?? ""
                    let sr = rs[1] as? String ?? ""
                    if Self.overlayRolesOrSubroles.contains(r) || Self.overlayRolesOrSubroles.contains(sr) {
                        appendUnique(w, role: r.isEmpty ? nil : r)
                    }
                }
            }

            var appChildrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXChildrenAttribute as CFString, &appChildrenRef) == .success,
               let appChildren = appChildrenRef as? [AXUIElement] {
                for child in appChildren.prefix(12) {
                    if CFEqual(child, rootEl) { continue }
                    let r = stringAttr(child, kAXRoleAttribute) ?? ""
                    if r == "AXMenu" || r == "AXPopover" || r == "AXSheet" {
                        AXUIElementSetMessagingTimeout(child, 0.12)
                        appendUnique(child, role: r)
                    }
                }
            }

            return overlays
        }

        func runBFS() {
            // Resolve system-wide focused application once (catches out-of-process Save/Open panels).
            let sysWide = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(sysWide, 0.10)
            var focusedAppObj: CFTypeRef?
            var focusedAppEl: AXUIElement? = nil
            var focusedAppBid: String? = nil
            if AXUIElementCopyAttributeValue(sysWide, kAXFocusedApplicationAttribute as CFString, &focusedAppObj) == .success,
               let fApp = Self.asAXElement(focusedAppObj) {
                var fPID: pid_t = 0
                if AXUIElementGetPid(fApp, &fPID) == .success, fPID > 0, fPID != getpid() {
                    let fRunning = NSRunningApplication(processIdentifier: fPID)
                    let fBid = fRunning?.bundleIdentifier ?? ""
                    let fName = fRunning?.localizedName ?? ""
                    let blocked = PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: fBid)
                        || (privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: fName, bundleID: fBid, userExcludedApps: excludedAppNames))
                    if !blocked {
                        focusedAppEl = fApp
                        focusedAppBid = fBid
                    }
                }
            }

            // Query `kAXFocusedUIElementAttribute` once per snapshot (marking focused node `*focused`
            // and masking deeply nested web password fields whenever Secure Event Input is active).
            let focusSourceApp: AXUIElement = (focusedAppBid?.lowercased() == Self.openAndSavePanelBundleID && focusedAppEl != nil)
                ? focusedAppEl!
                : appEl
            var focusedElObj: CFTypeRef?
            let focusedEl: AXUIElement? = (AXUIElementCopyAttributeValue(focusSourceApp, kAXFocusedUIElementAttribute as CFString, &focusedElObj) == .success)
                ? Self.asAXElement(focusedElObj)
                : nil
            if IsSecureEventInputEnabled(), let fEl = focusedEl,
               let frame = frameAttr(fEl), frame.width >= 4, frame.height >= 4 {
                secureRects.append(frame)
            }

            // 6-bucket priority FIFO queues (bounded BFS within each rank):
            // 0 = sheets/dialogs/popovers/menus/Save-Open panels, 1 = AXWebArea, 2 = AXScrollArea/AXSplitGroup,
            // 3 = AXGroup/AXTabGroup, 4 = default, 5 = AXToolbar/AXMenuBar.
            var buckets: [[WalkItem]] = Array(repeating: [], count: 6)
            var heads: [Int] = Array(repeating: 0, count: 6)

            func enqueue(_ item: WalkItem, rank: Int) {
                let r = min(max(rank, 0), 5)
                buckets[r].append(item)
            }

            func dequeue() -> WalkItem? {
                for r in 0..<6 {
                    if heads[r] < buckets[r].count {
                        let item = buckets[r][heads[r]]
                        heads[r] += 1
                        return item
                    }
                }
                return nil
            }

            for overlay in collectOverlayRoots(focusedAppEl: focusedAppEl, focusedAppBundleID: focusedAppBid) {
                enqueue(
                    WalkItem(
                        el: overlay.el,
                        depth: 0,
                        rawDepth: 0,
                        inWebArea: false,
                        inChrome: false,
                        inOverlay: true,
                        knownRole: overlay.role
                    ),
                    rank: 0
                )
            }
            enqueue(
                WalkItem(
                    el: rootEl,
                    depth: 0,
                    rawDepth: 0,
                    inWebArea: false,
                    inChrome: false,
                    inOverlay: false,
                    knownRole: rootKnownRole
                ),
                rank: 2
            )

            while nodes.count < maxElements && visited < maxVisited, let item = dequeue() {
                if (visited & 7) == 0 && CFAbsoluteTimeGetCurrent() >= walkDeadline { break }
                let effectiveMaxDepth = (item.inWebArea || item.inOverlay) ? max(maxDepth, 18) : maxDepth
                if item.depth > effectiveMaxDepth || item.rawDepth > maxRawDepth { continue }
                visited += 1

                let el = item.el
                let attrs: [Any?]
                let role: String
                let base: Int
                let childrenRaw: Any?
                let fetchedVisibleOnly: Bool
                let skippedChildrenFetch: Bool

                if let cachedRole = item.knownRole {
                    role = cachedRole
                    base = 0
                    if Self.nonRecursiveLeafRoles.contains(cachedRole) {
                        attrs = multiAttrs(el, staticAttrs.walkAttrsKnownLeaf, count: staticAttrs.walkKnownLeafCount)
                        childrenRaw = nil
                        fetchedVisibleOnly = false
                        skippedChildrenFetch = true
                    } else if Self.scrollableContainerRoles.contains(cachedRole) {
                        attrs = multiAttrs(el, staticAttrs.walkAttrsKnownVisible, count: staticAttrs.walkKnownVisibleCount)
                        childrenRaw = attrs[11]
                        fetchedVisibleOnly = true
                        skippedChildrenFetch = false
                    } else {
                        attrs = multiAttrs(el, staticAttrs.walkAttrsKnown, count: staticAttrs.walkKnownCount)
                        childrenRaw = attrs[11]
                        fetchedVisibleOnly = false
                        skippedChildrenFetch = false
                    }
                } else {
                    attrs = multiAttrs(el, staticAttrs.walkAttrsFull, count: staticAttrs.walkFullCount)
                    role = attrs[0] as? String ?? ""
                    base = 1
                    childrenRaw = attrs[12]
                    fetchedVisibleOnly = false
                    skippedChildrenFetch = false
                }

                let subrole = attrs[base + 0] as? String ?? ""
                let effectiveRole = subrole.isEmpty ? role : "\(role)/\(subrole)"

                // Detect macOS password / secure text fields so Privacy Shield masks them before screenshot upload!
                if subrole == "AXSecureTextField" || role == "AXSecureTextField" {
                    if let frame = Self.extractFrame(posRaw: attrs[base + 5], sizeRaw: attrs[base + 6]),
                       frame.width >= 4, frame.height >= 4 {
                        secureRects.append(frame)
                    }
                    continue
                }

                let nowInOverlay = item.inOverlay || Self.overlayRolesOrSubroles.contains(role) || Self.overlayRolesOrSubroles.contains(subrole)
                let nowInWebArea = item.inWebArea || (role == "AXWebArea")
                let nowInChrome = !nowInWebArea && !nowInOverlay && (item.inChrome || Self.chromeContainerRoles.contains(role))

                let isTextRole = (role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String) || role == (kAXComboBoxRole as String) || role == "AXSearchField")
                var isInteractive = Self.interactiveRoles.contains(role) || Self.interactiveRoles.contains(subrole)
                var title = Self.firstNonEmptyStrings(attrs[base + 1], attrs[base + 2], attrs[base + 3], attrs[base + 4]) ?? ""

                // Fall back to `kAXTitleUIElementAttribute` when title/description are empty on interactive/text controls.
                if title.isEmpty && (isInteractive || isTextRole),
                   let titleEl = Self.asAXElement(attrs[base + 10]) {
                    AXUIElementSetMessagingTimeout(titleEl, 0.10)
                    let tVals = multiAttrs(titleEl, staticAttrs.hitTestAttrs, count: staticAttrs.hitTestCount)
                    title = Self.firstNonEmptyStrings(tVals[4], tVals[1], tVals[2], tVals[3]) ?? ""
                }

                let frame = Self.extractFrame(posRaw: attrs[base + 5], sizeRaw: attrs[base + 6])
                let isVisibleNonZero: Bool = {
                    guard let frame, frame.width >= 4, frame.height >= 4 else { return false }
                    if nowInOverlay { return true }
                    return visibleClipRect.intersects(frame)
                }()

                // Include pressable AXGroup / AXStaticText / AXImage controls (common in React, Electron, Slack, Notion, VS Code)
                if !isInteractive && !isTextRole,
                   isVisibleNonZero,
                   Self.potentiallyPressableRoles.contains(role),
                   let frame, frame.width <= 900, frame.height <= 240,
                   pressActionChecks < maxPressActionChecks {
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

                    let isChromeLeaf = nowInChrome || role == "AXTab" || subrole == "AXTabButton"
                    let withinChromeCap = !isChromeLeaf || chromeNodesAdded < maxChromeNodes

                    if isInteractive && withinChromeCap && isVisibleNonZero, let frame {
                        let wantsValue = !isSensitiveInput && (Self.valueBearingRoles.contains(role) || Self.valueBearingRoles.contains(subrole))
                        let valStr: String? = wantsValue ? formattedValueAttr(el, role: role) : nil
                        let trimmedVal = valStr?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let isEmptyRowOrCell = Self.rowOrCellRoles.contains(role) && title.isEmpty && trimmedVal.isEmpty

                        if !isEmptyRowOrCell && (!title.isEmpty || !trimmedVal.isEmpty || role == (kAXTextFieldRole as String) || role == (kAXTextAreaRole as String)) {
                            let isFocused = focusedEl.map { CFEqual(el, $0) } ?? false
                            let isEnabled = Self.extractBool(attrs[base + 7])
                            let isSelected = Self.extractBool(attrs[base + 8])
                            let isExpanded = Self.extractBool(attrs[base + 9])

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
                                h: Int(frame.height),
                                isFocused: isFocused,
                                isEnabled: isEnabled,
                                isSelected: isSelected,
                                isExpanded: isExpanded
                            )
                            nodes.append(snap)
                            newCache[id] = el
                            newSnaps[id] = snap
                            if nowInWebArea {
                                newWebIDs.insert(id)
                                foundWebContent = true
                            }
                            if isChromeLeaf { chromeNodesAdded += 1 }
                        }
                    }
                }

                // Skip recursion into leaf roles and capped toolbar chrome
                if skippedChildrenFetch || Self.nonRecursiveLeafRoles.contains(role) {
                    continue
                }
                if role == "AXToolbar" && chromeNodesAdded >= maxChromeNodes {
                    continue
                }

                // Unlabeled non-interactive AXGroup wrappers do not consume effective depth (bounded by `maxRawDepth`).
                let isUnlabeledWrapper = Self.wrapperGroupRoles.contains(role)
                    && !isInteractive
                    && !isTextRole
                    && title.isEmpty
                let nextDepth = isUnlabeledWrapper ? item.depth : (item.depth + 1)
                let nextRawDepth = item.rawDepth + 1
                let childEffectiveMaxDepth = (nowInWebArea || nowInOverlay) ? max(maxDepth, 18) : maxDepth
                if nextDepth > childEffectiveMaxDepth || nextRawDepth > maxRawDepth {
                    continue
                }

                let children = childrenForWalk(el, role: role, rawChildren: childrenRaw, fetchedVisibleOnly: fetchedVisibleOnly)
                guard !children.isEmpty else { continue }

                if nowInOverlay {
                    for child in children {
                        enqueue(WalkItem(el: child, depth: nextDepth, rawDepth: nextRawDepth, inWebArea: nowInWebArea, inChrome: false, inOverlay: true, knownRole: nil), rank: 0)
                    }
                } else if !nowInWebArea && !nowInChrome && item.depth <= 5 && children.count <= 48 {
                    for child in children {
                        let (cRole, cRank) = childRoleAndRank(child)
                        enqueue(
                            WalkItem(
                                el: child,
                                depth: nextDepth,
                                rawDepth: nextRawDepth,
                                inWebArea: false,
                                inChrome: false,
                                inOverlay: cRank == 0,
                                knownRole: cRole.isEmpty ? nil : cRole
                            ),
                            rank: cRank
                        )
                    }
                } else if nowInWebArea {
                    for child in children {
                        enqueue(WalkItem(el: child, depth: nextDepth, rawDepth: nextRawDepth, inWebArea: true, inChrome: false, inOverlay: false, knownRole: nil), rank: 1)
                    }
                } else {
                    let targetRank = nowInChrome ? 5 : 4
                    for child in children {
                        enqueue(WalkItem(el: child, depth: nextDepth, rawDepth: nextRawDepth, inWebArea: false, inChrome: nowInChrome, inOverlay: false, knownRole: nil), rank: targetRank)
                    }
                }
            }
        }

        runBFS()

        // Newly enhanced Chromium/Electron PIDs can take 40–180 ms to materialize their AXWebArea subtree after
        // enabling accessibility; poll briefly (up to ~200 ms in 40 ms steps) whenever `!foundWebContent`.
        if didNewlyEnhance && !foundWebContent {
            let pollDeadline = CFAbsoluteTimeGetCurrent() + 0.20
            var bestNodes = nodes
            var bestSecure = secureRects
            var bestCache = newCache
            var bestSnaps = newSnaps
            var bestWebIDs = newWebIDs

            while !foundWebContent && CFAbsoluteTimeGetCurrent() < pollDeadline {
                usleep(40_000)
                nodes.removeAll(keepingCapacity: true)
                secureRects.removeAll(keepingCapacity: true)
                newCache.removeAll(keepingCapacity: true)
                newSnaps.removeAll(keepingCapacity: true)
                newWebIDs.removeAll(keepingCapacity: true)
                nextId = 1
                visited = 0
                chromeNodesAdded = 0
                pressActionChecks = 0
                walkDeadline = CFAbsoluteTimeGetCurrent() + 0.22
                runBFS()
                if foundWebContent || nodes.count >= bestNodes.count {
                    bestNodes = nodes
                    bestSecure = secureRects
                    bestCache = newCache
                    bestSnaps = newSnaps
                    bestWebIDs = newWebIDs
                }
            }
            nodes = bestNodes
            secureRects = bestSecure
            newCache = bestCache
            newSnaps = bestSnaps
            newWebIDs = bestWebIDs
        }

        lock.lock()
        self.elementCache = newCache
        self.snapshotCache = newSnaps
        self.webElementIDs = newWebIDs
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
    public func captureSecureFieldRects(
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> [CGRect] {
        guard isTrusted(prompt: false), let front = NSWorkspace.shared.frontmostApplication else { return [] }
        let appName = front.localizedName ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID)
            || (privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames)) {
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

            let attrs = multiAttrs(el, staticAttrs.secureWalkAttrs, count: staticAttrs.secureWalkCount)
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
            for child in childrenForWalk(el, role: role, rawChildren: attrs[8], fetchedVisibleOnly: false) {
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
           !Self.isPointInsideActiveConfirmationCard(globalPoint),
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

    /// Raises the window owning the Accessibility element at `point` via `kAXRaiseAction` (even when its owning
    /// PID already matches the frontmost application) so same-app rear windows do not swallow clicks.
    @discardableResult
    public func raiseWindow(
        at point: CGPoint,
        privacyShieldEnabled: Bool = true,
        excludedAppNames: Set<String> = []
    ) -> Bool {
        guard isTrusted(prompt: false) else { return false }
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, 0.15)
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sysWide, Float(point.x), Float(point.y), &el) == .success,
              var resolvedEl = el else {
            return false
        }
        var pid: pid_t = 0
        AXUIElementGetPid(resolvedEl, &pid)
        if pid == getpid() {
            guard !PopoverMetricsState.isPointInsideOpenSettingsPopover(point),
                  !Self.isPointInsideActiveConfirmationCard(point),
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != getpid() else {
                return false
            }
            let frontAppEl = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(frontAppEl, 0.15)
            var underEl: AXUIElement?
            guard AXUIElementCopyElementAtPosition(frontAppEl, Float(point.x), Float(point.y), &underEl) == .success,
                  let underEl else {
                return false
            }
            resolvedEl = underEl
        }
        guard blockedAppReason(for: resolvedEl, privacyShieldEnabled: privacyShieldEnabled, excludedAppNames: excludedAppNames) == nil else {
            return false
        }
        AXUIElementSetMessagingTimeout(resolvedEl, 0.15)
        let hitRole = stringAttr(resolvedEl, kAXRoleAttribute) ?? ""
        if hitRole == (kAXWindowRole as String) || hitRole == "AXSheet" || hitRole == "AXDialog" {
            return AXUIElementPerformAction(resolvedEl, kAXRaiseAction as CFString) == .success
        }
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(resolvedEl, kAXWindowAttribute as CFString, &winRef) == .success,
           let winEl = Self.asAXElement(winRef) {
            AXUIElementSetMessagingTimeout(winEl, 0.15)
            if AXUIElementPerformAction(winEl, kAXRaiseAction as CFString) == .success {
                return true
            }
        }
        var current: AXUIElement? = resolvedEl
        for _ in 0..<8 {
            guard let node = current else { break }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = Self.asAXElement(parentRef) else {
                break
            }
            AXUIElementSetMessagingTimeout(parent, 0.12)
            let pRole = stringAttr(parent, kAXRoleAttribute) ?? ""
            if pRole == (kAXWindowRole as String) || pRole == "AXSheet" || pRole == "AXDialog" {
                return AXUIElementPerformAction(parent, kAXRaiseAction as CFString) == .success
            }
            if pRole == (kAXApplicationRole as String) { break }
            current = parent
        }
        return false
    }

    // MARK: - C6: Safe Selected Text Reader

    /// Safely reads `kAXSelectedTextAttribute` from the frontmost app's focused element ONLY when:
    /// - Frontmost app is NOT system/self and NOT Privacy-blocked
    /// - Secure Event Input is inactive and focused element is NOT `AXSecureTextField` / password input
    /// Always runs `PrivacyRedactor.redactText(...)` on the extracted string.
    public func readSelectedTextIfSafe(
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> String? {
        guard isTrusted(prompt: false), !IsSecureEventInputEnabled() else { return nil }
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let appName = front.localizedName ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) { return nil }
        if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames) {
            return nil
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.18)
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focusedEl = Self.asAXElement(focusedObj) else {
            return nil
        }
        AXUIElementSetMessagingTimeout(focusedEl, 0.18)

        let attrs = multiAttrs(focusedEl, AXStaticAttrs.shared.selectedTextAttrs, count: AXStaticAttrs.shared.selectedTextCount)
        let role = attrs[0] as? String ?? ""
        let subrole = attrs[1] as? String ?? ""
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return nil
        }
        let titleLower = (Self.firstNonEmptyStrings(attrs[2], attrs[3], nil, nil) ?? "").lowercased()
        if Self.sensitiveFieldHints.contains(where: { titleLower.contains($0) }) {
            return nil
        }

        guard let rawSelected = attrs[4] as? String, !rawSelected.isEmpty else {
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
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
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
        if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames) {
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

    public func cachedMenuSummary(
        excludedAppNames: Set<String> = [],
        limit: Int = 24,
        privacyShieldEnabled: Bool = true
    ) -> [String] {
        guard isTrusted(prompt: false), let front = NSWorkspace.shared.frontmostApplication else { return [] }
        let appName = front.localizedName ?? ""
        let bundleID = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bundleID) { return [] }
        if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: appName, bundleID: bundleID, userExcludedApps: excludedAppNames) {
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
              let focusedEl = Self.asAXElement(focusedObj) else {
            return false
        }
        AXUIElementSetMessagingTimeout(focusedEl, 0.10)
        let attrs = multiAttrs(focusedEl, AXStaticAttrs.shared.focusedInputAttrs, count: AXStaticAttrs.shared.focusedInputCount)
        let role = attrs[0] as? String ?? ""
        let subrole = attrs[1] as? String ?? ""
        let textRoles: Set<String> = [
            "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField"
        ]
        if textRoles.contains(role) || subrole == "AXSearchField" || subrole == "AXContentEditable" {
            return true
        }
        return Self.asAXElement(attrs[2]) != nil
    }

    /// Attempt a pure background Accessibility `kAXPressAction` directly at a global point WITHOUT
    /// moving the user's physical mouse cursor (used in Background Mode).
    /// Strictly restricted to discrete non-positional controls (buttons/links/tabs/checkboxes) so positional
    /// controls like video progress sliders, text inputs, chat rows, and canvases ALWAYS receive an exact `(x, y)` click!
    public func backgroundPress(
        at globalPoint: CGPoint,
        privacyShieldEnabled: Bool = true,
        excludedAppNames: Set<String> = []
    ) -> (ok: Bool, detail: String) {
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
                  !Self.isPointInsideActiveConfirmationCard(globalPoint),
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
        if let reason = blockedAppReason(for: hitEl, privacyShieldEnabled: privacyShieldEnabled, excludedAppNames: excludedAppNames) {
            return (false, reason)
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
    public func press(
        id: Int,
        backgroundOnly: Bool = false,
        privacyShieldEnabled: Bool = true,
        excludedAppNames: Set<String> = []
    ) -> (ok: Bool, point: CGPoint?, detail: String) {
        lock.lock()
        let el = elementCache[id]
        let snap = snapshotCache[id]
        lock.unlock()

        guard let el else { return (false, nil, "AX element #\(id) not found") }
        if let reason = blockedAppReason(for: el, privacyShieldEnabled: privacyShieldEnabled, excludedAppNames: excludedAppNames) {
            return (false, nil, reason)
        }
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

    /// Set text value directly on a cached text field (verifying `readBack == value`, or preferring
    /// click-and-type with focus settle for web/Electron `contenteditable` and `AXWebArea` fields).
    public func setValue(
        id: Int,
        value: String,
        backgroundOnly: Bool = false,
        privacyShieldEnabled: Bool = true,
        excludedAppNames: Set<String> = []
    ) -> (ok: Bool, point: CGPoint?, detail: String) {
        lock.lock()
        let el = elementCache[id]
        let snap = snapshotCache[id]
        let inWebArea = webElementIDs.contains(id)
        lock.unlock()

        guard let el else { return (false, nil, "AX element #\(id) not found") }
        if let reason = blockedAppReason(for: el, privacyShieldEnabled: privacyShieldEnabled, excludedAppNames: excludedAppNames) {
            return (false, nil, reason)
        }

        let preferClickAndType = shouldPreferClickAndType(for: el, inWebArea: inWebArea)
        if !preferClickAndType {
            if !backgroundOnly {
                AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFTypeRef)
            if err == .success {
                var readBackRef: CFTypeRef?
                let readBack: String? = (AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &readBackRef) == .success)
                    ? (readBackRef as? String)
                    : nil
                // Strictly require `readBack == value` (do NOT treat `readBack == nil` as success).
                if let readBack, readBack == value {
                    return (true, snap?.center, "AXSetValue #\(id)")
                }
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
            // Allow ~50 ms for focus to settle before selecting all so `Cmd+A` hits the newly focused field.
            usleep(50_000)
            if !isSecureField(el, snap: snap) {
                InputInjector.shared.pressHotkey(["cmd", "a"])
                usleep(20_000)
            }
            InputInjector.shared.typeText(value)
            return (true, pt, "Focused & typed into #\(id)")
        }
        if preferClickAndType {
            // Last-resort direct AXSetValue when no bounding box was available for click-and-type.
            let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFTypeRef)
            if err == .success {
                var readBackRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &readBackRef) == .success,
                   let readBack = readBackRef as? String,
                   readBack == value {
                    return (true, snap?.center, "AXSetValue #\(id)")
                }
            }
        }
        return (false, nil, "AXSetValue #\(id) failed")
    }

    /// Zero-LLM fast lookup: find best matching element by label on the active window.
    public func findBestMatch(
        label query: String,
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> AXNodeSnapshot? {
        let snap = captureFrontmostSnapshot(
            maxElements: 100,
            maxDepth: 9,
            excludedAppNames: excludedAppNames,
            privacyShieldEnabled: privacyShieldEnabled
        )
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
    public func findBestTextField(
        matching query: String,
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> AXNodeSnapshot? {
        let snap = captureFrontmostSnapshot(
            maxElements: 90,
            maxDepth: 9,
            excludedAppNames: excludedAppNames,
            privacyShieldEnabled: privacyShieldEnabled
        )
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

    private static func asAXElement(_ raw: Any?) -> AXUIElement? {
        guard let raw else { return nil }
        let obj = raw as AnyObject
        guard CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
        return (obj as! AXUIElement)
    }

    private static func extractBool(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        let obj = raw as AnyObject
        if CFGetTypeID(obj) == CFBooleanGetTypeID() {
            return CFBooleanGetValue(obj as! CFBoolean)
        }
        if CFGetTypeID(obj) == AXValueGetTypeID() {
            return nil
        }
        return raw as? Bool
    }

    private func formattedValueAttr(_ el: AXUIElement, role: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &val) == .success, let val else {
            return nil
        }
        if let s = val as? String {
            return s.isEmpty ? nil : s
        }
        if CFGetTypeID(val) == CFBooleanGetTypeID() {
            return CFBooleanGetValue(val as! CFBoolean) ? "on" : "off"
        }
        if let num = val as? NSNumber {
            if Self.toggleValueRoles.contains(role) {
                switch num.intValue {
                case 0: return "off"
                case 1: return "on"
                case 2: return "mixed"
                default: return nil
                }
            }
            let d = num.doubleValue
            guard d.isFinite else { return nil }
            if d == d.rounded(), abs(d) < Double(Int.max) {
                return String(Int(d))
            }
            return String(format: "%.2g", d)
        }
        return nil
    }

    private func blockedAppReason(
        for el: AXUIElement,
        privacyShieldEnabled: Bool,
        excludedAppNames: Set<String>
    ) -> String? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0 else { return nil }
        if pid == getpid() {
            return "Blocked AX action on Benson UI"
        }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        let bid = app.bundleIdentifier ?? ""
        let name = app.localizedName ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid) {
            return "Blocked AX action on protected/security app (\(bid.isEmpty ? name : bid))"
        }
        if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(
            appName: name,
            bundleID: bid,
            userExcludedApps: excludedAppNames
        ) {
            return "Blocked AX action on Privacy Shield app (\(name.isEmpty ? bid : name))"
        }
        return nil
    }

    private func shouldPreferClickAndType(for el: AXUIElement, inWebArea: Bool) -> Bool {
        if inWebArea { return true }
        AXUIElementSetMessagingTimeout(el, 0.12)
        let attrs = multiAttrs(el, AXStaticAttrs.shared.focusedInputAttrs, count: AXStaticAttrs.shared.focusedInputCount)
        let role = attrs[0] as? String ?? ""
        let subrole = attrs[1] as? String ?? ""
        if role == "AXWebArea" || subrole == "AXContentEditable" || Self.asAXElement(attrs[2]) != nil {
            return true
        }
        var pid: pid_t = 0
        if AXUIElementGetPid(el, &pid) == .success, pid > 0,
           let app = NSRunningApplication(processIdentifier: pid),
           Self.looksLikeElectronApp(bundleID: app.bundleIdentifier ?? "", bundleURL: app.bundleURL) {
            return true
        }
        return false
    }

    private func childrenForWalk(_ el: AXUIElement, role: String, rawChildren: Any?, fetchedVisibleOnly: Bool) -> [AXUIElement] {
        if fetchedVisibleOnly {
            if let visible = rawChildren as? [AXUIElement], !visible.isEmpty {
                return visible
            }
            var fallbackObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &fallbackObj) == .success,
               let fallback = fallbackObj as? [AXUIElement] {
                return fallback
            }
            return []
        }
        if let existing = rawChildren as? [AXUIElement] {
            if Self.scrollableContainerRoles.contains(role) && existing.count > 48 {
                var visibleObj: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXVisibleChildrenAttribute as CFString, &visibleObj) == .success,
                   let visible = visibleObj as? [AXUIElement],
                   !visible.isEmpty {
                    return visible
                }
            }
            return existing
        }
        if Self.scrollableContainerRoles.contains(role) {
            var visibleObj: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXVisibleChildrenAttribute as CFString, &visibleObj) == .success,
               let visible = visibleObj as? [AXUIElement] {
                return visible
            }
        }
        return []
    }

    private func isBoolAttrTrue(on appEl: AXUIElement, attr: String) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, attr as CFString, &ref) == .success,
              let enabled = Self.extractBool(ref) else {
            return false
        }
        return enabled
    }

    private func isEnhancedUIEnabled(on appEl: AXUIElement) -> Bool {
        isBoolAttrTrue(on: appEl, attr: "AXEnhancedUserInterface")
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
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let name = front.localizedName ?? ""
        let bid = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid) { return false }
        if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bid, userExcludedApps: excludedAppNames) {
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
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let name = front.localizedName ?? ""
        let bid = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid) { return false }
        if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bid, userExcludedApps: excludedAppNames) {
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

        return arrangeFrontmostWindow(
            .maximize,
            visibleBoundsTopLeft: visibleBoundsTopLeft,
            excludedAppNames: excludedAppNames,
            privacyShieldEnabled: privacyShieldEnabled
        )
    }

    /// Returns the global top-left frame of the focused UI element (or an enclosing compact dialog/sheet)
    /// so floating reply cards can stay clear of active compose boxes and modals.
    public func focusedElementFrame(
        excludedAppNames: Set<String> = [],
        privacyShieldEnabled: Bool = true
    ) -> CGRect? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let name = front.localizedName ?? ""
        let bid = front.bundleIdentifier ?? ""
        if PrivacyAppPolicy.isSystemSecurityOrSelf(bundleID: bid) { return nil }
        if privacyShieldEnabled && PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bid, userExcludedApps: excludedAppNames) {
            return nil
        }

        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.06)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = Self.asAXElement(focusedRef) else {
            return nil
        }
        AXUIElementSetMessagingTimeout(focused, 0.06)
        let focusedRect = frameAttr(focused)

        var current = focused
        for _ in 0..<5 {
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = Self.asAXElement(parentRef) else {
                break
            }
            AXUIElementSetMessagingTimeout(parent, 0.04)
            var roleRef: CFTypeRef?
            var subroleRef: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(parent, kAXRoleAttribute as CFString, &roleRef)
            _ = AXUIElementCopyAttributeValue(parent, kAXSubroleAttribute as CFString, &subroleRef)
            let role = roleRef as? String ?? ""
            let subrole = subroleRef as? String ?? ""
            if role == "AXWindow" || role == "AXApplication" { break }
            if role == "AXSheet" || role == "AXDialog" || subrole == "AXDialog" || subrole == "AXWebDialog",
               let rect = frameAttr(parent),
               rect.width >= 120, rect.height >= 80, rect.width <= 960, rect.height <= 800 {
                return rect
            }
            current = parent
        }

        guard let rect = focusedRect, rect.width >= 16, rect.height >= 12 else { return nil }
        return rect
    }
}
