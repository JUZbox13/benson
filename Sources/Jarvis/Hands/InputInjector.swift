import AppKit
import Carbon
import CoreGraphics
import Foundation
import os

/// Native CGEvent mouse/keyboard injector + global hardware monitor:
/// - Smooth cubic ease-out real-cursor gliding (~85 ms) so clicks look natural & pixel-exact with zero double-cursor lag
/// - Clean Draft.js / React web-editor keyboard handling (explicit modifier release, newline Return, key aliases)
/// - Double-Esc (within 350ms) / Option+Esc -> instant emergency abort
/// - Option+Space -> Notch Command Bar toggle
/// - Sudden physical human mouse movement during automation -> instant user preemption
public final class InputInjector: @unchecked Sendable {
    public static let shared = InputInjector()

    public var onDoubleEscapeAbort: (@Sendable () -> Void)?
    public var onManualWakeHotkey: (@Sendable () -> Void)?
    public var onHumanMouseOverride: (@Sendable () -> Void)?
    /// Fired on every smooth glide step so our luminous custom Jarvis cursor rides in 0ms lockstep.
    public var onCursorGlideFrame: (@Sendable (CGPoint) -> Void)?
    /// C8: Hold-to-Talk Push-to-Talk callbacks (strictly disabled when `pushToTalkTrigger == .off`).
    public var onPushToTalkDown: (@Sendable () -> Void)?
    public var onPushToTalkUp: (@Sendable () -> Void)?
    /// C10: Non-blocking observer for user physical clicks (used by Interactive Guide Mode).
    public var onUserClickObserved: (@Sendable (CGPoint) -> Void)?

    private struct TapState: Sendable {
        var isAgentActing: Bool = false
        var actingGeneration: UInt64 = 0
        var lastSyntheticPoint: CGPoint? = nil
        var lastSyntheticAt: CFAbsoluteTime = 0
        var lastEscapeTime: CFAbsoluteTime = 0
        var notchHotkey: NotchBarHotkey = .optionSpace
        var abortHotkey: AbortHotkey = .optionEsc
        var pttTrigger: PushToTalkTrigger = .off
        var pttIsDown: Bool = false
        var rightCmdHeld: Bool = false
        var rightOptionHeld: Bool = false
        var carbonNotchHotkeyActive: Bool = false
        var lastNotchTriggerAt: CFAbsoluteTime = 0
    }

    private final class ClipboardRestoreState: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var pendingWorkItem: DispatchWorkItem?
        private var savedOriginalItems: [[(NSPasteboard.PasteboardType, Data)]]?
        private var lastExpectedChangeCount: Int?

        func isOurPendingPaste(changeCount: Int) -> Bool {
            lock.withLock {
                savedOriginalItems != nil && lastExpectedChangeCount == changeCount
            }
        }

        func beginPaste(
            currentChangeCount: Int,
            snapshotLoader: () -> [[(NSPasteboard.PasteboardType, Data)]]
        ) -> UInt64 {
            lock.lock()
            generation &+= 1
            let token = generation
            pendingWorkItem?.cancel()
            pendingWorkItem = nil
            let reuseOriginal = (savedOriginalItems != nil && lastExpectedChangeCount == currentChangeCount)
            lock.unlock()

            if !reuseOriginal {
                let fresh = snapshotLoader()
                lock.lock()
                if generation == token {
                    savedOriginalItems = fresh
                }
                lock.unlock()
            }
            return token
        }

        func scheduleRestore(token: UInt64, expectedChangeCount: Int, delaySeconds: Double) {
            let item = DispatchWorkItem { [weak self] in
                self?.performRestoreIfCurrent(token: token)
            }
            let shouldSchedule: Bool = lock.withLock {
                guard generation == token else { return false }
                lastExpectedChangeCount = expectedChangeCount
                pendingWorkItem?.cancel()
                pendingWorkItem = item
                return true
            }
            if shouldSchedule {
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delaySeconds), execute: item)
            }
        }

        private func performRestoreIfCurrent(token: UInt64) {
            let payload: (expected: Int, items: [[(NSPasteboard.PasteboardType, Data)]])? = lock.withLock {
                guard generation == token,
                      let expected = lastExpectedChangeCount,
                      let items = savedOriginalItems else {
                    return nil
                }
                pendingWorkItem = nil
                savedOriginalItems = nil
                lastExpectedChangeCount = nil
                return (expected, items)
            }
            guard let payload else { return }
            let pb = NSPasteboard.general
            guard pb.changeCount == payload.expected else { return }
            pb.clearContents()
            if !payload.items.isEmpty {
                let restored: [NSPasteboardItem] = payload.items.compactMap { pairs in
                    guard !pairs.isEmpty else { return nil }
                    let item = NSPasteboardItem()
                    for (t, d) in pairs {
                        _ = item.setData(d, forType: t)
                    }
                    return item
                }
                if !restored.isEmpty {
                    _ = pb.writeObjects(restored)
                }
            }
        }
    }

    private let tapState = OSAllocatedUnfairLock(initialState: TapState())
    private let lifecycleLock = NSLock()
    private let clipboardRestore = ClipboardRestoreState()
    /// Reused HID event source (avoids repeated `CGEventSourceCreate` allocations across mouse/key bursts).
    /// Zero suppression interval ensures physical user input isn't blocked for 250 ms after synthetic events/warps.
    private let cachedEventSource: CGEventSource? = {
        let src = CGEventSource(stateID: .hidSystemState)
        src?.localEventsSuppressionInterval = 0.0
        return src
    }()
    static let humanOverrideMinDelaySeconds: Double = 0.035
    static let humanOverrideMinDistance: CGFloat = 65
    static let hoverPreservingCursorDelayUs: useconds_t = 140_000
    static let clipboardRestoreDelayUs: useconds_t = 180_000
    public static let inlineTypingMaxLength: Int = 120
    private static let maxClipboardSnapshotBytes: Int = 5 * 1024 * 1024
    public static let chatAppsRequiringShiftReturn: Set<String> = [
        "slack",
        "discord",
        "whatsapp",
        "messages",
        "telegram",
        "chatgpt",
        "microsoft teams"
    ]

    /// Returns `true` when inline newline typing inside `frontmostAppName` should emit `Shift+Return`
    /// instead of raw `Return` so short multiline messages don't prematurely send in chat apps.
    public nonisolated static func shouldUseShiftReturnForNewline(frontmostAppName: String?) -> Bool {
        guard let raw = frontmostAppName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return false
        }
        return chatAppsRequiringShiftReturn.contains(raw)
            || chatAppsRequiringShiftReturn.contains(where: { raw.hasPrefix($0 + " ") })
    }
    /// Private magic tag stamped on Jarvis's own synthetic CGEvents so our CGEventTap
    /// NEVER lets Jarvis trigger its own Option+Space Notch Bar or Esc kill-switch.
    private static let syntheticEventTag: Int64 = 0x4A52_5653_0001
    private static let modifierTokenSet: Set<String> = [
        "cmd", "command", "meta", "super", "⌘",
        "shift", "⇧",
        "alt", "opt", "option", "⌥",
        "ctrl", "control", "⌃"
    ]
    private var isStartingTap = false
    private var eventTap: CFMachPort?
    private var tapThread: Thread?
    private var carbonHotKeyHandler: EventHandlerRef?
    private var carbonNotchHotKeyRef: EventHotKeyRef?
    private static let carbonHotKeySignature: OSType = 0x424E_534E // 'BNSN'
    private static let carbonNotchHotKeyID: UInt32 = 1

    /// Maps a `NotchBarHotkey` to its Carbon `RegisterEventHotKey` `(keyCode, modifiers)` pair.
    public static func carbonHotKeySpec(for hotkey: NotchBarHotkey) -> (keyCode: UInt32, modifiers: UInt32) {
        switch hotkey {
        case .optionSpace:
            return (UInt32(kVK_Space), UInt32(optionKey))
        case .cmdShiftSpace:
            return (UInt32(kVK_Space), UInt32(cmdKey | shiftKey))
        case .ctrlSpace:
            return (UInt32(kVK_Space), UInt32(controlKey))
        case .optionJ:
            return (UInt32(kVK_ANSI_J), UInt32(optionKey))
        }
    }

    private init() {}

    var eventSourceSuppressionInterval: CFTimeInterval? {
        cachedEventSource?.localEventsSuppressionInterval
    }

    static func shouldTriggerHumanMouseOverride(sinceSynthetic: Double, distance: CGFloat) -> Bool {
        sinceSynthetic > humanOverrideMinDelaySeconds && distance > humanOverrideMinDistance
    }

    /// Current acting flag (thread-safe, testable).
    public var isCurrentlyActing: Bool {
        tapState.withLock { $0.isAgentActing }
    }

    /// Begin a token-gated acting burst; pair with `endAgentActing(token:)` so an older/cancelled task
    /// can NEVER prematurely clear `isAgentActing` for a newer burst.
    @discardableResult
    public func beginAgentActing() -> UInt64 {
        tapState.withLock { state in
            state.actingGeneration &+= 1
            state.isAgentActing = true
            return state.actingGeneration
        }
    }

    public func endAgentActing(token: UInt64) {
        tapState.withLock { state in
            guard state.actingGeneration == token else { return }
            state.isAgentActing = false
            state.lastSyntheticPoint = nil
        }
    }

    public func setAgentActing(_ acting: Bool) {
        tapState.withLock { state in
            state.actingGeneration &+= 1
            state.isAgentActing = acting
            if !acting { state.lastSyntheticPoint = nil }
        }
    }

    /// C8 + C17b: Live-update configured Notch Bar, Abort, and Push-to-Talk hardware triggers.
    public func updateHotkeys(
        notch: NotchBarHotkey,
        abort: AbortHotkey,
        pushToTalk: PushToTalkTrigger
    ) {
        let shouldEmitUp: Bool = tapState.withLock { state in
            state.notchHotkey = notch
            state.abortHotkey = abort
            let wasDown = state.pttIsDown
            state.pttTrigger = pushToTalk
            if pushToTalk == .off {
                state.pttIsDown = false
                state.rightCmdHeld = false
                state.rightOptionHeld = false
                return wasDown
            }
            return false
        }
        if shouldEmitUp {
            onPushToTalkUp?()
        }
        registerCarbonNotchHotKey(notch)
    }

    private func triggerNotchBarDebounced() {
        let now = CFAbsoluteTimeGetCurrent()
        let allowed: Bool = tapState.withLock { state in
            if now - state.lastNotchTriggerAt < 0.18 {
                return false
            }
            state.lastNotchTriggerAt = now
            return true
        }
        if allowed {
            onManualWakeHotkey?()
        }
    }

    /// Registers the Notch Command Bar hotkey via Carbon `RegisterEventHotKey` so it works globally
    /// without requiring macOS Input Monitoring permission and consumes the keystroke cleanly.
    private func registerCarbonNotchHotKey(_: NotchBarHotkey) {
        let work: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            let latestHotkey = self.tapState.withLock { $0.notchHotkey }
            self.lifecycleLock.lock()
            if let existing = self.carbonNotchHotKeyRef {
                UnregisterEventHotKey(existing)
                self.carbonNotchHotKeyRef = nil
            }
            if self.carbonHotKeyHandler == nil {
                var eventSpec = EventTypeSpec(
                    eventClass: OSType(kEventClassKeyboard),
                    eventKind: UInt32(kEventHotKeyPressed)
                )
                let selfPtr = Unmanaged.passUnretained(self).toOpaque()
                var handlerRef: EventHandlerRef?
                let installStatus = InstallEventHandler(
                    GetApplicationEventTarget(),
                    { _, event, userInfo -> OSStatus in
                        guard let userInfo, let event else { return OSStatus(eventNotHandledErr) }
                        var hkID = EventHotKeyID()
                        let status = GetEventParameter(
                            event,
                            EventParamName(kEventParamDirectObject),
                            EventParamType(typeEventHotKeyID),
                            nil,
                            MemoryLayout<EventHotKeyID>.size,
                            nil,
                            &hkID
                        )
                        guard status == noErr,
                              hkID.signature == InputInjector.carbonHotKeySignature,
                              hkID.id == InputInjector.carbonNotchHotKeyID else {
                            return OSStatus(eventNotHandledErr)
                        }
                        let injector = Unmanaged<InputInjector>.fromOpaque(userInfo).takeUnretainedValue()
                        injector.triggerNotchBarDebounced()
                        return noErr
                    },
                    1,
                    &eventSpec,
                    selfPtr,
                    &handlerRef
                )
                if installStatus == noErr {
                    self.carbonHotKeyHandler = handlerRef
                }
            }

            guard self.carbonHotKeyHandler != nil else {
                self.lifecycleLock.unlock()
                self.tapState.withLock { $0.carbonNotchHotkeyActive = false }
                return
            }

            let spec = Self.carbonHotKeySpec(for: latestHotkey)
            let hkID = EventHotKeyID(signature: Self.carbonHotKeySignature, id: Self.carbonNotchHotKeyID)
            var ref: EventHotKeyRef?
            let regStatus = RegisterEventHotKey(
                spec.keyCode,
                spec.modifiers,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            let isActive = (regStatus == noErr && ref != nil)
            self.carbonNotchHotKeyRef = isActive ? ref : nil
            self.lifecycleLock.unlock()

            self.tapState.withLock { $0.carbonNotchHotkeyActive = isActive }
        }

        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// Current live cursor position in global macOS top-left logical coordinates (matches CGEvent & ScreenCaptureKit).
    public func currentMouseLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// True when macOS Secure Event Input is active (password fields, sudo, Keychain prompts),
    /// where the kernel blocks synthetic keystrokes.
    public func isSecureInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    // MARK: - Global Hardware Kill-Switch & Preemption Monitor

    public func startHardwareMonitor() {
        let currentNotch = tapState.withLock { $0.notchHotkey }
        registerCarbonNotchHotKey(currentNotch)

        lifecycleLock.lock()
        if eventTap != nil || isStartingTap {
            lifecycleLock.unlock()
            return
        }
        isStartingTap = true
        lifecycleLock.unlock()

        let thread = Thread { [weak self] in
            self?.runEventTapLoop()
        }
        thread.name = "com.jarvis.eventtap"
        thread.qualityOfService = .userInteractive
        lifecycleLock.lock()
        self.tapThread = thread
        lifecycleLock.unlock()
        thread.start()
    }

    private func runEventTapLoop() {
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let injector = Unmanaged<InputInjector>.fromOpaque(userInfo).takeUnretainedValue()
                injector.handleTapEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) else {
            lifecycleLock.lock()
            self.isStartingTap = false
            self.tapThread = nil
            lifecycleLock.unlock()
            return
        }

        lifecycleLock.lock()
        self.eventTap = tap
        self.isStartingTap = false
        lifecycleLock.unlock()

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        // Ultra-fast idle mouseMoved path: single ~4 ns unfair-lock read, zero Date()/event.location calls!
        if type == .mouseMoved {
            let snap: (acting: Bool, synthPt: CGPoint?, synthAt: CFAbsoluteTime) = tapState.withLock { state in
                guard state.isAgentActing else { return (false, nil, 0) }
                return (true, state.lastSyntheticPoint, state.lastSyntheticAt)
            }
            guard snap.acting else { return }
            if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
                return
            }
            let sinceSynth = CFAbsoluteTimeGetCurrent() - snap.synthAt
            guard sinceSynth > Self.humanOverrideMinDelaySeconds, let synthPt = snap.synthPt else { return }
            let loc = event.location
            let dist = hypot(loc.x - synthPt.x, loc.y - synthPt.y)
            if Self.shouldTriggerHumanMouseOverride(sinceSynthetic: sinceSynth, distance: dist) {
                tapState.withLock { $0.isAgentActing = false }
                onHumanMouseOverride?()
            }
            return
        }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tap = lifecycleLock.withLock { eventTap }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // Ignore our own synthetic CGEvents to prevent self-hijacking hotkeys.
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
            return
        }

        // C10: Observe physical user clicks non-blockingly for Interactive Guide Mode
        if type == .leftMouseDown {
            if let obs = onUserClickObserved {
                obs(event.location)
            }
            return
        }

        // C8: Hold-to-Talk Push-to-Talk modifier edge detection (strictly no-op when trigger == .off!)
        if type == .flagsChanged {
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let transition: Int = tapState.withLock { state in
                guard state.pttTrigger != .off else { return 0 }
                if keyCode == kVK_RightOption {
                    state.rightOptionHeld = flags.contains(.maskAlternate)
                } else if !flags.contains(.maskAlternate) {
                    state.rightOptionHeld = false
                }
                if keyCode == kVK_RightCommand {
                    state.rightCmdHeld = flags.contains(.maskCommand)
                } else if !flags.contains(.maskCommand) {
                    state.rightCmdHeld = false
                }

                let desiredDown: Bool
                switch state.pttTrigger {
                case .off:
                    desiredDown = false
                case .rightOption:
                    desiredDown = state.rightOptionHeld && !flags.contains(.maskCommand) && !flags.contains(.maskControl)
                case .rightCmdOption:
                    desiredDown = state.rightCmdHeld && state.rightOptionHeld
                case .fnKey:
                    desiredDown = flags.contains(.maskSecondaryFn)
                }

                if desiredDown && !state.pttIsDown {
                    state.pttIsDown = true
                    return 1
                } else if !desiredDown && state.pttIsDown {
                    state.pttIsDown = false
                    return -1
                }
                return 0
            }
            if transition == 1 {
                onPushToTalkDown?()
            } else if transition == -1 {
                onPushToTalkUp?()
            }
            return
        }

        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            let (notchHot, abortHot) = tapState.withLock { ($0.notchHotkey, $0.abortHotkey) }

            // Configurable single-press instant hard abort
            if keyCode == Int64(kVK_Escape) {
                let singlePressMatch: Bool
                switch abortHot {
                case .optionEsc:
                    singlePressMatch = flags.contains(.maskAlternate)
                case .ctrlEsc:
                    singlePressMatch = flags.contains(.maskControl)
                case .doubleEscOnly:
                    singlePressMatch = false
                }
                if singlePressMatch {
                    releaseAllModifiers()
                    onDoubleEscapeAbort?()
                    return
                }

                // Double-Escape within 350ms -> instant hard abort (always active across all abort modes)
                let now = CFAbsoluteTimeGetCurrent()
                let delta = tapState.withLock { state -> CFAbsoluteTime in
                    let prev = state.lastEscapeTime
                    state.lastEscapeTime = now
                    return prev > 0 ? (now - prev) : 999.0
                }
                if delta < 0.35 {
                    releaseAllModifiers()
                    onDoubleEscapeAbort?()
                    return
                }
            }

            // Configurable Notch Command Bar toggle (fallback when Carbon hotkey isn't registered)
            let carbonActive = tapState.withLock { $0.carbonNotchHotkeyActive }
            if !carbonActive {
                let notchTriggered: Bool
                switch notchHot {
                case .optionSpace:
                    notchTriggered = (keyCode == Int64(kVK_Space)) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) && !flags.contains(.maskControl)
                case .cmdShiftSpace:
                    notchTriggered = (keyCode == Int64(kVK_Space)) && flags.contains(.maskCommand) && flags.contains(.maskShift) && !flags.contains(.maskAlternate)
                case .ctrlSpace:
                    notchTriggered = (keyCode == Int64(kVK_Space)) && flags.contains(.maskControl) && !flags.contains(.maskCommand) && !flags.contains(.maskAlternate)
                case .optionJ:
                    notchTriggered = (keyCode == Int64(kVK_ANSI_J)) && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) && !flags.contains(.maskControl)
                }
                if notchTriggered {
                    triggerNotchBarDebounced()
                }
            }
        }
    }

    private func tagAndPost(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Mouse Actions (Distance-Scaled Real-Cursor Glide)

    public func moveMouse(to point: CGPoint) {
        recordSyntheticPoint(point)
        if let ev = CGEvent(mouseEventSource: cachedEventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            ev.flags = []
            tagAndPost(ev)
        }
    }

    /// Distance-scaled glide duration: tiny hops (<18 px) are 0 ms, short hops take 12–22 ms,
    /// long across-screen hops smoothly ramp up to `maxDurationMs`.
    public static func scaledGlideDurationMs(distance: CGFloat, maxDurationMs: Int) -> Int {
        guard distance >= 18, maxDurationMs > 0 else { return 0 }
        let floorMs = min(12, maxDurationMs)
        let frac = min(1.0, max(0.0, Double(distance - 18.0) / 560.0))
        let scaled = Int((Double(floorMs) + frac * Double(maxDurationMs - floorMs)).rounded())
        return min(maxDurationMs, max(floorMs, scaled))
    }

    /// Glides the real macOS cursor smoothly along an ease-out curve (distance-scaled 12–38 ms) right onto
    /// the target before clicking — snappy, natural, and locked 1:1 with the custom Jarvis cursor.
    public func glideMouse(to target: CGPoint, durationMs: Int = 38) {
        let start = currentMouseLocation()
        let dist = hypot(target.x - start.x, target.y - start.y)
        let effectiveDurationMs = Self.scaledGlideDurationMs(distance: dist, maxDurationMs: durationMs)
        guard effectiveDurationMs > 0 else {
            moveMouse(to: target)
            onCursorGlideFrame?(target)
            return
        }
        let steps = min(9, max(3, Int(dist / 130) + 3))
        let stepSleepUs = useconds_t(max(2_500, (effectiveDurationMs * 1000) / steps))
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let u = 1.0 - t
            let eased = 1.0 - (u * u * u)
            let pt = CGPoint(
                x: start.x + (target.x - start.x) * eased,
                y: start.y + (target.y - start.y) * eased
            )
            moveMouse(to: pt)
            onCursorGlideFrame?(pt)
            if i < steps {
                usleep(stepSleepUs)
            }
        }
    }

    public func click(at point: CGPoint, clickCount: Int = 1, rightButton: Bool = false) {
        let downType: CGEventType = rightButton ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightButton ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = rightButton ? .right : .left

        glideMouse(to: point, durationMs: 38)
        usleep(6_000)

        for n in 1...max(1, clickCount) {
            recordSyntheticPoint(point)
            if let down = CGEvent(mouseEventSource: cachedEventSource, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
               let up = CGEvent(mouseEventSource: cachedEventSource, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
                down.flags = []
                up.flags = []
                down.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                tagAndPost(down)
                usleep(28_000)
                tagAndPost(up)
                if n < clickCount { usleep(24_000) }
            }
        }
    }

    /// Smoothly restores the physical OS pointer via `CGWarpMouseCursorPosition` (suppresses extraneous
    /// hover-exit events and prevents false human-override preemption).
    private func warpRestorePhysicalCursor(to point: CGPoint) {
        recordSyntheticPoint(point)
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
    }

    /// Background Mode non-hijacking click: NEVER calls `glideMouse` on the user's physical mouse.
    /// Animates only Jarvis's HUD cursor, fires an instant 28 ms click at `point`, waits 25 ms post-up
    /// so target apps register the click, and smoothly restores the physical pointer via `CGWarpMouseCursorPosition`.
    public func clickPreservingCursor(at point: CGPoint, clickCount: Int = 1, rightButton: Bool = false) {
        let savedCursor = currentMouseLocation()
        let downType: CGEventType = rightButton ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = rightButton ? .rightMouseUp : .leftMouseUp
        let button: CGMouseButton = rightButton ? .right : .left

        onCursorGlideFrame?(point)
        moveMouse(to: point)
        usleep(6_000)
        for n in 1...max(1, clickCount) {
            recordSyntheticPoint(point)
            if let down = CGEvent(mouseEventSource: cachedEventSource, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
               let up = CGEvent(mouseEventSource: cachedEventSource, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
                down.flags = []
                up.flags = []
                down.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                tagAndPost(down)
                usleep(28_000)
                tagAndPost(up)
                if n < clickCount { usleep(24_000) }
            }
        }
        usleep(25_000)
        warpRestorePhysicalCursor(to: savedCursor)
    }

    /// Background Mode non-hijacking hover: animates Jarvis's custom HUD cursor and triggers hover at `point`
    /// without gliding the user's OS mouse. Pass `restoreCursor: false` to keep the pointer parked over
    /// hover-revealed controls until the next screenshot turn.
    public func hoverPreservingCursor(at point: CGPoint, restoreCursor: Bool = true) {
        let savedCursor = restoreCursor ? currentMouseLocation() : nil
        onCursorGlideFrame?(point)
        moveMouse(to: point)
        usleep(Self.hoverPreservingCursorDelayUs)
        if let savedCursor {
            warpRestorePhysicalCursor(to: savedCursor)
        }
    }

    /// C4: Reliable HTML5/Canvas/Game drag (Chess.com, Figma, native macOS):
    /// sets clickState=1 & pressure=1.0, holds 45 ms on mouseDown before moving, stamps per-step
    /// deltaX/deltaY on `.leftMouseDragged`, and holds 35 ms at `end` before `.leftMouseUp`.
    public func drag(from start: CGPoint, to end: CGPoint) {
        glideMouse(to: start, durationMs: 80)
        usleep(18_000)
        recordSyntheticPoint(start)
        if let down = CGEvent(mouseEventSource: cachedEventSource, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
            down.flags = []
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.setDoubleValueField(.mouseEventPressure, value: 1.0)
            tagAndPost(down)
        }
        usleep(45_000)

        let steps = 14
        var prev = start
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            recordSyntheticPoint(p)
            if let dragEv = CGEvent(mouseEventSource: cachedEventSource, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left) {
                dragEv.flags = []
                dragEv.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - prev.x).rounded()))
                dragEv.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - prev.y).rounded()))
                dragEv.setDoubleValueField(.mouseEventPressure, value: 1.0)
                tagAndPost(dragEv)
            }
            prev = p
            onCursorGlideFrame?(p)
            usleep(12_000)
        }
        usleep(35_000)
        if let up = CGEvent(mouseEventSource: cachedEventSource, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.flags = []
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            tagAndPost(up)
        }
    }

    /// Background Mode drag: HTML5/canvas-safe drag without gliding physical cursor, restoring via `CGWarpMouseCursorPosition`.
    public func dragPreservingCursor(from start: CGPoint, to end: CGPoint) {
        let savedCursor = currentMouseLocation()
        onCursorGlideFrame?(start)
        moveMouse(to: start)
        usleep(14_000)
        recordSyntheticPoint(start)
        if let down = CGEvent(mouseEventSource: cachedEventSource, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
            down.flags = []
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.setDoubleValueField(.mouseEventPressure, value: 1.0)
            tagAndPost(down)
        }
        usleep(45_000)

        let steps = 14
        var prev = start
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            recordSyntheticPoint(p)
            if let dragEv = CGEvent(mouseEventSource: cachedEventSource, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left) {
                dragEv.flags = []
                dragEv.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - prev.x).rounded()))
                dragEv.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - prev.y).rounded()))
                dragEv.setDoubleValueField(.mouseEventPressure, value: 1.0)
                tagAndPost(dragEv)
            }
            prev = p
            onCursorGlideFrame?(p)
            usleep(12_000)
        }
        usleep(35_000)
        if let up = CGEvent(mouseEventSource: cachedEventSource, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.flags = []
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            tagAndPost(up)
        }
        usleep(25_000)
        warpRestorePhysicalCursor(to: savedCursor)
    }

    public func scroll(deltaY: Int32, deltaX: Int32 = 0, at point: CGPoint? = nil, preserveCursor: Bool = false) {
        guard deltaY != 0 || deltaX != 0 else { return }
        // Route through stepped `scrollSmooth` (~28 px per line tick) instead of a single giant discrete `.line`
        // event so Chromium, Electron, and native scroll views respond smoothly and predictably.
        let pixelsPerLine: Int64 = 28
        let totalY = Int32(clamping: Int64(deltaY) * pixelsPerLine)
        let totalX = Int32(clamping: Int64(deltaX) * pixelsPerLine)
        let mag = max(abs(Int(deltaY)), abs(Int(deltaX)))
        let steps = min(8, max(3, mag))
        let stepDelayUs: useconds_t = mag >= 10 ? 9_000 : 11_000
        scrollSmooth(
            totalPixelsY: totalY,
            steps: steps,
            stepDelayUs: stepDelayUs,
            at: point,
            preserveCursor: preserveCursor,
            totalPixelsX: totalX
        )
    }

    /// Silky trackpad-style ease-out pixel scroll burst (~45–110 ms) for instant live voice scrolling
    /// (front-loaded so motion starts on millisecond 0 and glides smoothly without blocking MainActor).
    /// When `point` is supplied (e.g. cursor parked on the menu bar/Dock), temporarily scrolls there and restores the pointer.
    public func scrollSmooth(
        totalPixelsY: Int32,
        steps: Int = 6,
        stepDelayUs: useconds_t = 11_000,
        at point: CGPoint? = nil,
        preserveCursor: Bool = true,
        totalPixelsX: Int32 = 0
    ) {
        let savedCursor: CGPoint?
        if let point {
            if preserveCursor {
                savedCursor = currentMouseLocation()
                onCursorGlideFrame?(point)
                moveMouse(to: point)
                usleep(8_000)
            } else {
                savedCursor = nil
                glideMouse(to: point, durationMs: 38)
                usleep(8_000)
            }
        } else {
            savedCursor = nil
        }
        defer {
            if let savedCursor {
                usleep(12_000)
                warpRestorePhysicalCursor(to: savedCursor)
            }
        }
        let count = max(1, steps)
        let denom = Double(count * (count + 1)) / 2.0
        var remainingY = totalPixelsY
        var remainingX = totalPixelsX
        for i in 0..<count {
            let chunkY: Int32
            let chunkX: Int32
            if i == count - 1 {
                chunkY = remainingY
                chunkX = remainingX
            } else {
                let weight = Double(count - i) / denom
                chunkY = Int32((Double(totalPixelsY) * weight).rounded())
                chunkX = Int32((Double(totalPixelsX) * weight).rounded())
                remainingY &-= chunkY
                remainingX &-= chunkX
            }
            if chunkY != 0 || chunkX != 0 {
                if let scrollEv = CGEvent(scrollWheelEvent2Source: cachedEventSource, units: .pixel, wheelCount: 2, wheel1: chunkY, wheel2: chunkX, wheel3: 0) {
                    scrollEv.flags = []
                    tagAndPost(scrollEv)
                }
            }
            if i < count - 1 {
                usleep(stepDelayUs)
            }
        }
    }

    // MARK: - Keyboard Actions (Draft.js / React & Native macOS Safe)

    /// Splits `text` into UTF-16 code-unit chunks of at most `maxUnits` WITHOUT ever splitting a surrogate pair
    /// (keeping emoji and supplementary Unicode characters intact across `keyboardSetUnicodeString` events).
    public static func utf16SafeChunks(_ text: String, maxUnits: Int = 20) -> [[UInt16]] {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return [] }
        let cap = max(2, maxUnits)
        var chunks: [[UInt16]] = []
        var offset = 0
        while offset < utf16.count {
            var end = min(offset + cap, utf16.count)
            if end < utf16.count && end > offset {
                let lastUnit = utf16[end - 1]
                // High surrogate (0xD800...0xDBFF) must stay paired with its trailing low surrogate
                if lastUnit >= 0xD800 && lastUnit <= 0xDBFF {
                    end -= 1
                    if end == offset {
                        end = min(offset + 2, utf16.count)
                    }
                }
            }
            chunks.append(Array(utf16[offset..<end]))
            offset = end
        }
        return chunks
    }

    /// Snapshots lightweight, materialized pasteboard items while skipping lazy/promised items, redundant
    /// TIFF representations (when PNG exists), heavy media types, and items exceeding 5 MB.
    private static func snapshotPasteboardSafely(_ pb: NSPasteboard) -> [[(NSPasteboard.PasteboardType, Data)]] {
        guard let items = pb.pasteboardItems, !items.isEmpty else { return [] }
        let maxBytes = maxClipboardSnapshotBytes
        let skippedHeavyTypes: Set<String> = [
            "public.movie", "public.audio", "public.mpeg-4", "com.apple.quicktime-movie"
        ]
        var totalBytes = 0
        var saved: [[(NSPasteboard.PasteboardType, Data)]] = []
        saved.reserveCapacity(min(items.count, 16))

        for item in items.prefix(16) {
            guard totalBytes < maxBytes else { break }
            let types = item.types
            let lowerTypes = Set(types.map { $0.rawValue.lowercased() })
            // Never trigger synchronous fulfillment of lazy/promised pasteboard items.
            if lowerTypes.contains(where: { $0.contains("promise") }) {
                continue
            }
            let hasPNG = lowerTypes.contains("public.png")
            var pairs: [(NSPasteboard.PasteboardType, Data)] = []
            var itemBytes = 0
            var itemTooLarge = false
            for type in types {
                let low = type.rawValue.lowercased()
                if hasPNG && low == "public.tiff" { continue }
                if skippedHeavyTypes.contains(low) { continue }
                if low.contains("concealedtype") || low.contains("transienttype") || low.contains("autogeneratedtype") {
                    continue
                }
                guard let data = item.data(forType: type) else { continue }
                if data.count > maxBytes || itemBytes + data.count > maxBytes || totalBytes + itemBytes + data.count > maxBytes {
                    itemTooLarge = true
                    break
                }
                itemBytes += data.count
                pairs.append((type, data))
            }
            if !itemTooLarge && !pairs.isEmpty {
                totalBytes += itemBytes
                saved.append(pairs)
            }
        }
        return saved
    }

    /// Pasteboard-preserving Cmd+V fast path for long safe text (>120 chars); waits ~30 ms synchronously
    /// for `Cmd+V` dispatch and restores the user's prior pasteboard asynchronously after 180 ms via a
    /// lock-protected, `changeCount`-guarded, cancellable token (preserving the original snapshot across rapid back-to-back pastes).
    private func pastePreservingClipboard(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        let initialChangeCount = pb.changeCount
        let isOwnPending = clipboardRestore.isOurPendingPaste(changeCount: initialChangeCount)
        if !isOwnPending && SystemToolsEngine.isPasteboardConcealed(pb.types ?? []) {
            return false
        }
        let transientItem = NSPasteboardItem()
        guard transientItem.setString(text, forType: .string) else { return false }
        _ = transientItem.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))

        let token = clipboardRestore.beginPaste(currentChangeCount: initialChangeCount) {
            Self.snapshotPasteboardSafely(pb)
        }
        pb.clearContents()
        guard pb.writeObjects([transientItem]) else {
            clipboardRestore.scheduleRestore(token: token, expectedChangeCount: pb.changeCount, delaySeconds: 0)
            return false
        }
        let expectedChangeCount = pb.changeCount

        usleep(12_000)
        let ok = pressHotkey(["cmd", "v"])
        usleep(30_000)
        clipboardRestore.scheduleRestore(
            token: token,
            expectedChangeCount: expectedChangeCount,
            delaySeconds: Double(Self.clipboardRestoreDelayUs) / 1_000_000.0
        )
        return ok
    }

    /// C6: Replace the currently selected text cleanly via pasteboard-preserving `Cmd+V` (or unicode typing fallback
    /// if a concealed password manager pasteboard item is active). Refuses execution during Secure Input.
    @discardableResult
    public func pasteReplacingSelection(_ text: String) -> Bool {
        guard !text.isEmpty, !isSecureInputActive(), !text.contains("\0") else { return false }
        if !PrivacyRedactor.containsSecret(text), pastePreservingClipboard(text) {
            return true
        }
        typeText(text)
        return true
    }

    public func typeText(_ text: String) {
        guard !text.isEmpty else { return }

        // Fast pasteboard-preserving Cmd+V path for long safe text (>120 chars) when Secure Input is inactive
        if text.count > Self.inlineTypingMaxLength,
           !isSecureInputActive(),
           !text.contains("\0"),
           !PrivacyRedactor.containsSecret(text),
           pastePreservingClipboard(text) {
            return
        }

        // Split on newlines and send real Return (or Shift+Return for short multiline strings in chat apps)
        // so web editors (X/Draft.js, Slack, Notion) never drop line breaks or prematurely send messages.
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        let useShiftReturn = normalized.count <= Self.inlineTypingMaxLength
            && lines.count > 1
            && Self.shouldUseShiftReturnForNewline(
                frontmostAppName: NSWorkspace.shared.frontmostApplication?.localizedName
            )
        let src = cachedEventSource ?? CGEventSource(stateID: .hidSystemState)

        for (lineIdx, lineSub) in lines.enumerated() {
            if !lineSub.isEmpty {
                for chunk in Self.utf16SafeChunks(String(lineSub), maxUnits: 20) {
                    var slice = chunk
                    if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                       let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                        down.flags = []
                        up.flags = []
                        down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                        up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                        tagAndPost(down)
                        usleep(2_000)
                        tagAndPost(up)
                    }
                    usleep(3_000)
                }
            }
            if lineIdx < lines.count - 1 {
                if useShiftReturn {
                    _ = pressKey("return", modifiers: ["shift"])
                } else {
                    _ = pressKey("return")
                }
                usleep(20_000)
            }
        }
    }

    /// Parses hotkey chord arrays / strings cleanly, preserving literal `"+"` keys in chords like `"cmd++"` or `"cmd+shift++"`.
    public static func parseChordTokens(_ keys: [String]) -> [String] {
        var out: [String] = []
        for raw in keys {
            let token = raw.trimmingCharacters(in: .whitespaces)
            guard !token.isEmpty else { continue }
            if token == "+" {
                out.append("+")
            } else if token.hasSuffix("++") {
                let prefix = String(token.dropLast(2))
                if !prefix.isEmpty {
                    out.append(contentsOf: prefix.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                }
                out.append("+")
            } else if token.contains("+") && token.count > 1 {
                out.append(contentsOf: token.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            } else {
                out.append(token)
            }
        }
        return out
    }

    @discardableResult
    public func pressKey(_ keyName: String, modifiers: [String] = []) -> Bool {
        // Support combined chord strings like "cmd+a" or "cmd++" if a model passes them into `key`
        let trimmedKey = keyName.trimmingCharacters(in: .whitespaces)
        if modifiers.isEmpty && trimmedKey.contains("+") && trimmedKey.count > 1 {
            return pressHotkey([trimmedKey])
        }

        let keyLow = trimmedKey.lowercased()
        guard let code = Self.keyCode(for: keyLow) else { return false }

        var flags: CGEventFlags = []
        var modEntries: [(code: CGKeyCode, flag: CGEventFlags)] = []
        for m in modifiers {
            switch m.lowercased().trimmingCharacters(in: .whitespaces) {
            case "cmd", "command", "meta", "super", "⌘":
                if !flags.contains(.maskCommand) {
                    flags.insert(.maskCommand)
                    modEntries.append((CGKeyCode(kVK_Command), .maskCommand))
                }
            case "shift", "⇧":
                if !flags.contains(.maskShift) {
                    flags.insert(.maskShift)
                    modEntries.append((CGKeyCode(kVK_Shift), .maskShift))
                }
            case "alt", "opt", "option", "⌥":
                if !flags.contains(.maskAlternate) {
                    flags.insert(.maskAlternate)
                    modEntries.append((CGKeyCode(kVK_Option), .maskAlternate))
                }
            case "ctrl", "control", "⌃":
                if !flags.contains(.maskControl) {
                    flags.insert(.maskControl)
                    modEntries.append((CGKeyCode(kVK_Control), .maskControl))
                }
            default:
                break
            }
        }

        // Literal "+" / "plus" requires Shift on ANSI keyboards (`Shift + =`)
        if (keyLow == "+" || keyLow == "plus") && !flags.contains(.maskShift) {
            flags.insert(.maskShift)
            modEntries.append((CGKeyCode(kVK_Shift), .maskShift))
        }

        let src = cachedEventSource ?? CGEventSource(stateID: .hidSystemState)
        // Emit proper `.flagsChanged` events for modifier transitions so Chromium / Electron / native apps
        // track modifier state cleanly without stuck flags!
        var activeFlags: CGEventFlags = []
        for entry in modEntries {
            activeFlags.insert(entry.flag)
            if let modDown = CGEvent(keyboardEventSource: src, virtualKey: entry.code, keyDown: true) {
                modDown.type = .flagsChanged
                modDown.flags = activeFlags
                tagAndPost(modDown)
            }
        }
        if !modEntries.isEmpty { usleep(10_000) }

        let holdUs: useconds_t = (code == CGKeyCode(kVK_Delete) || code == CGKeyCode(kVK_ForwardDelete) || code == CGKeyCode(kVK_Return)) ? 26_000 : 25_000
        if let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
            down.flags = flags
            up.flags = flags
            tagAndPost(down)
            usleep(holdUs)
            tagAndPost(up)
        }

        if !modEntries.isEmpty {
            usleep(10_000)
            for entry in modEntries.reversed() {
                activeFlags.remove(entry.flag)
                if let modUp = CGEvent(keyboardEventSource: src, virtualKey: entry.code, keyDown: false) {
                    modUp.type = .flagsChanged
                    modUp.flags = activeFlags
                    tagAndPost(modUp)
                }
            }
        }
        return true
    }

    @discardableResult
    public func pressHotkey(_ keys: [String]) -> Bool {
        let flatKeys = Self.parseChordTokens(keys)
        guard !flatKeys.isEmpty else { return false }
        let mods = flatKeys.filter { Self.modifierTokenSet.contains($0.lowercased()) }
        if let mainKey = flatKeys.last(where: { !Self.modifierTokenSet.contains($0.lowercased()) }) {
            return pressKey(mainKey, modifiers: mods)
        }
        return false
    }

    /// Native macOS HID system-defined media/hardware keys (<1 ms, zero subprocesses):
    /// `0=soundUp, 1=soundDown, 2=brightnessUp, 3=brightnessDown, 7=mute, 16=playPause, 17=nextTrack, 18=prevTrack`.
    public func postMediaKey(_ keyType: Int32, repeatCount: Int = 1) {
        let count = max(1, min(repeatCount, 6))
        for i in 0..<count {
            let downData1 = (Int(keyType) << 16) | (0xa << 8)
            let upData1 = (Int(keyType) << 16) | (0xb << 8)
            if let down = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: 0xa00),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: downData1,
                data2: -1
            )?.cgEvent {
                tagAndPost(down)
            }
            usleep(12_000)
            if let up = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: 0xb00),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: upData1,
                data2: -1
            )?.cgEvent {
                tagAndPost(up)
            }
            if i < count - 1 { usleep(20_000) }
        }
    }

    public func releaseAllModifiers() {
        let src = cachedEventSource ?? CGEventSource(stateID: .hidSystemState)
        let modCodes: [CGKeyCode] = [
            CGKeyCode(kVK_Command), CGKeyCode(kVK_RightCommand),
            CGKeyCode(kVK_Shift), CGKeyCode(kVK_RightShift),
            CGKeyCode(kVK_Option), CGKeyCode(kVK_RightOption),
            CGKeyCode(kVK_Control), CGKeyCode(kVK_RightControl)
        ]
        for code in modCodes {
            if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
                ev.type = .flagsChanged
                ev.flags = []
                tagAndPost(ev)
            }
        }
    }

    private func recordSyntheticPoint(_ pt: CGPoint) {
        let now = CFAbsoluteTimeGetCurrent()
        tapState.withLock { state in
            state.lastSyntheticPoint = pt
            state.lastSyntheticAt = now
        }
    }

    public static func keyCode(for name: String) -> CGKeyCode? {
        switch name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "return", "enter", "kp_enter": return CGKeyCode(kVK_Return)
        case "tab": return CGKeyCode(kVK_Tab)
        case "space", "spacebar", " ": return CGKeyCode(kVK_Space)
        case "delete", "backspace", "del", "bksp", "back", "back_space": return CGKeyCode(kVK_Delete)
        case "forwarddelete", "forward_delete", "fn+delete": return CGKeyCode(kVK_ForwardDelete)
        case "escape", "esc": return CGKeyCode(kVK_Escape)
        case "up", "uparrow", "arrowup", "arrow_up": return CGKeyCode(kVK_UpArrow)
        case "down", "downarrow", "arrowdown", "arrow_down": return CGKeyCode(kVK_DownArrow)
        case "left", "leftarrow", "arrowleft", "arrow_left": return CGKeyCode(kVK_LeftArrow)
        case "right", "rightarrow", "arrowright", "arrow_right": return CGKeyCode(kVK_RightArrow)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup", "page_up": return CGKeyCode(kVK_PageUp)
        case "pagedown", "page_down": return CGKeyCode(kVK_PageDown)
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
        case "-", "minus": return CGKeyCode(kVK_ANSI_Minus)
        case "=", "equal", "plus", "+": return CGKeyCode(kVK_ANSI_Equal)
        case "[", "leftbracket": return CGKeyCode(kVK_ANSI_LeftBracket)
        case "]", "rightbracket": return CGKeyCode(kVK_ANSI_RightBracket)
        case ";", "semicolon": return CGKeyCode(kVK_ANSI_Semicolon)
        case "'", "quote", "apostrophe": return CGKeyCode(kVK_ANSI_Quote)
        case "`", "grave", "backtick": return CGKeyCode(kVK_ANSI_Grave)
        case "\\", "backslash": return CGKeyCode(kVK_ANSI_Backslash)
        case "/", "slash": return CGKeyCode(kVK_ANSI_Slash)
        case ".", "period": return CGKeyCode(kVK_ANSI_Period)
        case ",", "comma": return CGKeyCode(kVK_ANSI_Comma)
        case "f1": return CGKeyCode(kVK_F1)
        case "f2": return CGKeyCode(kVK_F2)
        case "f3": return CGKeyCode(kVK_F3)
        case "f4": return CGKeyCode(kVK_F4)
        case "f5": return CGKeyCode(kVK_F5)
        case "f6": return CGKeyCode(kVK_F6)
        case "f7": return CGKeyCode(kVK_F7)
        case "f8": return CGKeyCode(kVK_F8)
        case "f9": return CGKeyCode(kVK_F9)
        case "f10": return CGKeyCode(kVK_F10)
        case "f11": return CGKeyCode(kVK_F11)
        case "f12": return CGKeyCode(kVK_F12)
        default: return nil
        }
    }
}
