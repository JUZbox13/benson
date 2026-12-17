import AppKit
import Combine
import SwiftUI

/// Fully non-activating, click-through overlay panel so Benson's transparent HUD canvas never steals focus.
private final class HUDPassthroughPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Skydive-inspired click-through transparent desktop overlay (multi-monitor aware):
/// - Pure-black rounded Skydive reply card with smooth typewriter reveal (~200 chars/sec)
/// - Organic thin Apple-Pencil-style hand-drawn vector annotations & pure-black callout chips
/// - C10 Interactive "Guide Me" pulsing step ring + arrow + step badge
/// - C11a Visual Pre-Flight amber spotlight bounding box over confirmation targets
/// - C17a Live Stealth on Screen Share (`sharingType = .none / .readOnly`)
/// - Zero-lag lockstep custom Jarvis cursor isolated into its own `CursorOverlayState` layer
/// - Automatic `orderOut(nil)` when a display's overlay is empty (frees ~25–60 MB WindowServer VRAM per display!)
@MainActor
public final class HUDOverlayController {
    public static let shared = HUDOverlayController()

    private struct ScreenPanelEntry {
        let panel: NSPanel
        let cgFrame: CGRect
        let notchHeight: CGFloat
    }

    /// Optional callback fired when the pointer enters or leaves the interactive reply card (for hover-to-pause).
    public var onReplyHoverChanged: (@MainActor (Bool) -> Void)?

    private var panels: [ScreenPanelEntry] = []
    private var replyPanel: HUDPassthroughPanel?
    private var replyHideTask: Task<Void, Never>?
    private var measuredReplyCardSize: CGSize = .zero
    private var lastSampledReplyRect: CGRect?
    private var isReplyHovered: Bool = false
    private var primaryScreenHeight: CGFloat = 0
    private var observer: NSObjectProtocol?
    private var appSwitchObserver: NSObjectProtocol?
    private var spaceChangeObserver: NSObjectProtocol?
    private var lastActiveBundleID: String = ""
    private var cancellables: Set<AnyCancellable> = []
    private var hideTasks: [Int: Task<Void, Never>] = [:]
    private weak var boundAppState: AppState?

    private static let replyShadowPad: CGFloat = 20
    private static let replyMaxCardWidth: CGFloat = 350
    private static let replyMaxCardHeight: CGFloat = 360

    private init() {}

    public func start(appState: AppState) {
        if boundAppState !== appState {
            replyHideTask?.cancel()
            replyHideTask = nil
            replyPanel?.orderOut(nil)
            replyPanel?.close()
            replyPanel = nil
            measuredReplyCardSize = .zero
            lastSampledReplyRect = nil
            if isReplyHovered {
                isReplyHovered = false
                onReplyHoverChanged?(false)
            }
        }
        boundAppState = appState
        rebuildOverlays(appState: appState)

        cancellables.removeAll()
        appState.$drawings
            .combineLatest(appState.$pendingConfirmation)
            .combineLatest(CursorOverlayState.shared.$agentCursorPoint)
            .combineLatest(GuideModeController.shared.$activeSteps, GuideModeController.shared.$currentStepIndex)
            .sink { [weak self] combined, steps, stepIdx in
                let ((drawings, pendingConfirm), cursorPoint) = combined
                let currentGuide = (stepIdx >= 0 && stepIdx < steps.count) ? steps[stepIdx] : nil
                self?.syncPanelVisibility(
                    drawings: drawings,
                    pendingConfirm: pendingConfirm,
                    cursorPoint: cursorPoint,
                    guideStep: currentGuide
                )
            }
            .store(in: &cancellables)

        // Compact interactive reply card panel lives independently from full-screen drawing overlays
        // so text-only replies never wake a full-screen 5K backing store or block clicks elsewhere.
        appState.$drawings
            .combineLatest(appState.$replyText, appState.$replyAnchorPoint, appState.$pendingConfirmation)
            .combineLatest(GuideModeController.shared.$activeSteps, GuideModeController.shared.$currentStepIndex)
            .sink { [weak self] replyState, steps, stepIdx in
                let (drawings, replyText, replyAnchor, pendingConfirm) = replyState
                let guideActive = !steps.isEmpty && stepIdx >= 0 && stepIdx < steps.count
                self?.syncReplyPanel(
                    appState: appState,
                    drawings: drawings,
                    replyText: replyText,
                    replyAnchor: replyAnchor,
                    pendingConfirm: pendingConfirm,
                    guideActive: guideActive
                )
            }
            .store(in: &cancellables)

        appState.$phase
            .combineLatest(appState.$isScreenRecording, appState.$screenRecordingCountdown, appState.$canUndoLastTask)
            .combineLatest(appState.$backgroundPiPThumbnail)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self, appState.replyText != nil else { return }
                self.syncReplyPanelFromCurrentState(appState: appState)
            }
            .store(in: &cancellables)

        // C17a: Live Stealth on Screen Share sharingType toggle
        appState.$stealthOnScreenShare
            .sink { [weak self] stealth in
                guard let self else { return }
                let sharing: NSWindow.SharingType = stealth ? .none : .readOnly
                for entry in self.panels {
                    entry.panel.sharingType = sharing
                }
                self.replyPanel?.sharingType = sharing
            }
            .store(in: &cancellables)

        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.rebuildOverlays(appState: appState)
                }
            }
        }

        // Clear app-specific ephemeral drawings whenever the user switches to a different app or macOS Space
        // so annotations drawn over Brave never linger floating on top of Terminal or the Desktop!
        lastActiveBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        if appSwitchObserver == nil {
            appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let activatedBundle = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier ?? ""
                Task { @MainActor in
                    guard let self else { return }
                    let selfBundle = Bundle.main.bundleIdentifier ?? ""
                    guard !activatedBundle.isEmpty, activatedBundle != selfBundle else { return }
                    if !self.lastActiveBundleID.isEmpty && activatedBundle != self.lastActiveBundleID {
                        if !appState.drawings.isEmpty {
                            appState.clearEphemeralDrawings()
                        }
                        if appState.pendingConfirmation == nil && appState.replyAnchorPoint != nil {
                            appState.dismissReply()
                        }
                    }
                    self.lastActiveBundleID = activatedBundle
                }
            }
        }
        if spaceChangeObserver == nil {
            spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    if !appState.drawings.isEmpty {
                        appState.clearEphemeralDrawings()
                    }
                    if appState.pendingConfirmation == nil && appState.replyAnchorPoint != nil {
                        appState.dismissReply()
                    }
                }
            }
        }
    }

    public func rebuildOverlays(appState: AppState) {
        for task in hideTasks.values { task.cancel() }
        hideTasks.removeAll()
        for entry in panels {
            entry.panel.orderOut(nil)
            entry.panel.close()
        }
        panels.removeAll()

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            primaryScreenHeight = 0
            replyHideTask?.cancel()
            replyHideTask = nil
            replyPanel?.orderOut(nil)
            return
        }
        let primaryHeight = screens[0].frame.height
        primaryScreenHeight = primaryHeight

        let allCGFrames: [CGRect] = screens.map { screen in
            CGRect(
                x: screen.frame.origin.x,
                y: primaryHeight - screen.frame.origin.y - screen.frame.height,
                width: screen.frame.width,
                height: screen.frame.height
            )
        }

        for (idx, screen) in screens.enumerated() {
            let panel = HUDPassthroughPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .statusBar
            panel.sharingType = appState.stealthOnScreenShare ? .none : .readOnly
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.setAccessibilityElement(false)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isReleasedWhenClosed = false

            // Convert AppKit bottom-left screen frame into CGEvent / ScreenCaptureKit top-left global coords
            let cgFrame = allCGFrames[idx]

            let view = HUDCanvasView(
                appState: appState,
                cgScreenFrame: cgFrame,
                allCGScreenFrames: allCGFrames,
                notchHeight: screen.safeAreaInsets.top,
                showReplyPill: idx == 0
            )
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: screen.frame.size)
            host.autoresizingMask = [.width, .height]
            panel.contentView = host
            // Keep panels ordered out when idle so macOS WindowServer holds 0 VRAM backing store!
            panels.append(ScreenPanelEntry(panel: panel, cgFrame: cgFrame, notchHeight: screen.safeAreaInsets.top))
        }

        syncPanelVisibility(
            drawings: appState.drawings,
            pendingConfirm: appState.pendingConfirmation,
            cursorPoint: CursorOverlayState.shared.agentCursorPoint,
            guideStep: GuideModeController.shared.currentStep
        )
        syncReplyPanelFromCurrentState(appState: appState)
    }

    /// Synchronously determines whether a reply card body will exceed `maxBodyHeight` at `maxCardWidth`,
    /// avoiding async `GeometryReader`/`PreferenceKey` loops that can lock short cards at the max height.
    public static func shouldScrollReplyBody(
        text: String,
        maxCardWidth: CGFloat = 350,
        maxBodyHeight: CGFloat = 280
    ) -> Bool {
        guard !text.isEmpty else { return false }
        let isCompactSingleLine = text.count <= 44 && !text.contains("\n")
        if isCompactSingleLine { return false }

        let lines = text.components(separatedBy: "\n")
        let hasStructuredHeader = text.contains("\n") && lines.count >= 2 && !(lines.first?.isEmpty ?? true)
        let innerWidth = max(1, maxCardWidth - 32)
        let constraint = CGSize(width: innerWidth, height: .greatestFiniteMagnitude)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2.5
        style.lineBreakMode = .byWordWrapping

        if hasStructuredHeader {
            let headerFont = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
            let bodyFont = NSFont.systemFont(ofSize: 13.5, weight: .medium)
            let headerHeight = ceil(headerFont.ascender - headerFont.descender + headerFont.leading)
            let bodyText = lines.dropFirst().joined(separator: "\n")
            let bodyHeight: CGFloat
            if bodyText.isEmpty {
                bodyHeight = 0
            } else {
                let attr = NSAttributedString(string: bodyText, attributes: [.font: bodyFont, .paragraphStyle: style])
                bodyHeight = ceil(attr.boundingRect(with: constraint, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height)
            }
            return (headerHeight + 4 + bodyHeight) > maxBodyHeight
        } else {
            let font = NSFont.systemFont(ofSize: 13.8, weight: .medium)
            let attr = NSAttributedString(string: text, attributes: [.font: font, .paragraphStyle: style])
            let height = ceil(attr.boundingRect(with: constraint, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height)
            return height > maxBodyHeight
        }
    }

    /// Converts a screen-local top-left center coordinate into an AppKit global bottom-left `NSRect`
    /// padded symmetrically by `shadowPad` so the card's drop shadow is never clipped by the panel bounds.
    public nonisolated static func replyPanelAppKitFrame(
        localCenter: CGPoint,
        in cgScreenFrame: CGRect,
        cardSize: CGSize,
        primaryScreenHeight: CGFloat,
        shadowPad: CGFloat = 20
    ) -> NSRect {
        let panelW = ceil(max(1, cardSize.width)) + shadowPad * 2
        let panelH = ceil(max(1, cardSize.height)) + shadowPad * 2
        let cgCenterX = cgScreenFrame.minX + localCenter.x
        let cgCenterY = cgScreenFrame.minY + localCenter.y
        let originX = (cgCenterX - panelW * 0.5).rounded()
        let originY = (primaryScreenHeight - cgCenterY - panelH * 0.5).rounded()
        return NSRect(x: originX, y: originY, width: panelW, height: panelH)
    }

    private func ensureReplyPanel(appState: AppState) -> HUDPassthroughPanel {
        if let existing = replyPanel { return existing }
        let initialSize = NSSize(
            width: Self.replyMaxCardWidth + Self.replyShadowPad * 2,
            height: 110 + Self.replyShadowPad * 2
        )
        let panel = HUDPassthroughPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.sharingType = appState.stealthOnScreenShare ? .none : .readOnly
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false

        let rootView = HUDReplyPanelView(
            appState: appState,
            maxCardWidth: Self.replyMaxCardWidth,
            maxCardHeight: Self.replyMaxCardHeight,
            onHoverChanged: { [weak self] hovering in
                self?.handleReplyHoverChanged(hovering)
            },
            onSizeChanged: { [weak self] size in
                Task { @MainActor in
                    self?.handleReplyCardSizeChanged(size)
                }
            }
        )
        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: initialSize)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        self.replyPanel = panel
        return panel
    }

    private func handleReplyHoverChanged(_ hovering: Bool) {
        guard isReplyHovered != hovering else { return }
        isReplyHovered = hovering
        onReplyHoverChanged?(hovering)
    }

    private func handleReplyCardSizeChanged(_ size: CGSize) {
        let clamped = CGSize(
            width: min(Self.replyMaxCardWidth, max(1, size.width)),
            height: min(Self.replyMaxCardHeight, max(1, size.height))
        )
        guard abs(clamped.width - measuredReplyCardSize.width) > 0.5
            || abs(clamped.height - measuredReplyCardSize.height) > 0.5 else {
            return
        }
        measuredReplyCardSize = clamped
        if let appState = boundAppState {
            syncReplyPanelFromCurrentState(appState: appState)
        }
    }

    private func syncReplyPanelFromCurrentState(appState: AppState) {
        syncReplyPanel(
            appState: appState,
            drawings: appState.drawings,
            replyText: appState.replyText,
            replyAnchor: appState.replyAnchorPoint,
            pendingConfirm: appState.pendingConfirmation,
            guideActive: GuideModeController.shared.isActive
        )
    }

    private func contextualReplyPosition(
        for globalAnchor: CGPoint,
        in entry: ScreenPanelEntry,
        drawings: [HUDDrawing],
        cardSize: CGSize
    ) -> CGPoint {
        let expanded = entry.cgFrame.insetBy(dx: -80, dy: -80)
        let localDrawings = drawings.filter { expanded.contains(CGPoint(x: $0.x, y: $0.y)) }
        var union: CGRect?
        if let first = localDrawings.first {
            var u = HUDCanvasView.drawingRectLocal(for: first, in: entry.cgFrame)
            for item in localDrawings.dropFirst() {
                u = u.union(HUDCanvasView.drawingRectLocal(for: item, in: entry.cgFrame))
            }
            union = u
        }
        let anchorLocal = CGPoint(
            x: globalAnchor.x - entry.cgFrame.minX,
            y: globalAnchor.y - entry.cgFrame.minY
        )
        return HUDCanvasView.clampedReplyCenter(
            union: union,
            anchorLocal: anchorLocal,
            cardSize: cardSize,
            screenSize: entry.cgFrame.size,
            notchHeight: entry.notchHeight
        )
    }

    private func syncReplyPanel(
        appState: AppState,
        drawings: [HUDDrawing],
        replyText: String?,
        replyAnchor: CGPoint?,
        pendingConfirm: PendingConfirmation?,
        guideActive: Bool
    ) {
        let hasReply = (pendingConfirm == nil) && !(replyText?.isEmpty ?? true)
        let targetEntry: ScreenPanelEntry?
        var isAnchoredOnTarget = false
        if hasReply, !panels.isEmpty {
            if let anchor = replyAnchor,
               let match = panels.first(where: { $0.cgFrame.contains(anchor) }) {
                targetEntry = match
                isAnchoredOnTarget = true
            } else if HUDCanvasView.shouldShowBottomCenterFallback(
                anchor: replyAnchor,
                allScreenFrames: panels.map(\.cgFrame),
                isPrimaryScreen: true
            ) {
                targetEntry = panels[0]
            } else {
                targetEntry = nil
            }
        } else {
            targetEntry = nil
        }

        guard let entry = targetEntry else {
            if isReplyHovered {
                isReplyHovered = false
                onReplyHoverChanged?(false)
            }
            guard let panel = replyPanel, panel.isVisible else {
                measuredReplyCardSize = .zero
            lastSampledReplyRect = nil
                return
            }
            // Immediately release mouse events so fading reply cards never intercept clicks.
            panel.ignoresMouseEvents = true
            if pendingConfirm != nil {
                replyHideTask?.cancel()
                replyHideTask = nil
                panel.orderOut(nil)
                measuredReplyCardSize = .zero
            lastSampledReplyRect = nil
            } else if replyHideTask == nil {
                replyHideTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 280_000_000)
                    guard !Task.isCancelled, let self, let state = self.boundAppState else { return }
                    self.replyHideTask = nil
                    let stillHasReply = (state.pendingConfirmation == nil) && !(state.replyText?.isEmpty ?? true)
                    if !stillHasReply {
                        self.replyPanel?.orderOut(nil)
                        self.measuredReplyCardSize = .zero
                        self.lastSampledReplyRect = nil
                    }
                }
            }
            return
        }

        replyHideTask?.cancel()
        replyHideTask = nil

        let cardSize = (measuredReplyCardSize.width > 1 && measuredReplyCardSize.height > 1)
            ? measuredReplyCardSize
            : CGSize(width: Self.replyMaxCardWidth, height: 96)

        let localCenter: CGPoint
        if isAnchoredOnTarget, let anchor = replyAnchor {
            localCenter = contextualReplyPosition(for: anchor, in: entry, drawings: drawings, cardSize: cardSize)
        } else {
            let statusActive = HUDCanvasView.isStatusWidgetActive(appState: appState, guideActive: guideActive)
            let desiredTop = HUDCanvasView.topReplyOffset(
                notchHeight: entry.notchHeight,
                statusWidgetActive: statusActive,
                hasBackgroundPiP: appState.backgroundPiPThumbnail != nil
            )
            let minTop = max(entry.notchHeight, 26) + 20
            let maxTop = max(minTop, entry.cgFrame.height - HUDCanvasView.replyBottomSafe - cardSize.height)
            let localTop = min(desiredTop, maxTop)
            localCenter = CGPoint(x: entry.cgFrame.width * 0.5, y: localTop + cardSize.height * 0.5)
        }

        let primaryH = primaryScreenHeight > 0
            ? primaryScreenHeight
            : (NSScreen.screens.first?.frame.height ?? entry.cgFrame.height)
        let targetFrame = Self.replyPanelAppKitFrame(
            localCenter: localCenter,
            in: entry.cgFrame,
            cardSize: cardSize,
            primaryScreenHeight: primaryH,
            shadowPad: Self.replyShadowPad
        )

        let panel = ensureReplyPanel(appState: appState)
        panel.sharingType = appState.stealthOnScreenShare ? .none : .readOnly
        panel.ignoresMouseEvents = false
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
        }
        let cardCGRect = CGRect(
            x: entry.cgFrame.minX + localCenter.x - cardSize.width * 0.5,
            y: entry.cgFrame.minY + localCenter.y - cardSize.height * 0.5,
            width: cardSize.width,
            height: cardSize.height
        )
        let shouldResample: Bool = {
            guard let prev = lastSampledReplyRect else { return true }
            return abs(prev.midX - cardCGRect.midX) > 16
                || abs(prev.midY - cardCGRect.midY) > 16
                || abs(prev.width - cardCGRect.width) > 32
                || abs(prev.height - cardCGRect.height) > 32
        }()
        if shouldResample {
            lastSampledReplyRect = cardCGRect
            Task { @MainActor in
                appState.refreshReplySurfaceLuminance(in: cardCGRect)
            }
        }
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    private func screenNeedsVisibility(
        cgFrame: CGRect,
        drawings: [HUDDrawing],
        pendingConfirm: PendingConfirmation?,
        cursorPoint: CGPoint?,
        guideStep: GuideModeController.StepItem?
    ) -> Bool {
        if let cursorPoint, cgFrame.contains(cursorPoint) {
            return true
        }
        if let guideStep, cgFrame.insetBy(dx: -80, dy: -80).contains(guideStep.center) {
            return true
        }
        if let targetRect = pendingConfirm?.targetRect,
           cgFrame.insetBy(dx: -40, dy: -40).intersects(targetRect) {
            return true
        }
        if !drawings.isEmpty {
            let expanded = cgFrame.insetBy(dx: -80, dy: -80)
            if drawings.contains(where: { expanded.contains(CGPoint(x: $0.x, y: $0.y)) }) {
                return true
            }
        }
        return false
    }

    private func syncPanelVisibility(
        drawings: [HUDDrawing],
        pendingConfirm: PendingConfirmation?,
        cursorPoint: CGPoint?,
        guideStep: GuideModeController.StepItem?
    ) {
        for (idx, entry) in panels.enumerated() {
            let needsVisible = screenNeedsVisibility(
                cgFrame: entry.cgFrame,
                drawings: drawings,
                pendingConfirm: pendingConfirm,
                cursorPoint: cursorPoint,
                guideStep: guideStep
            )
            if needsVisible {
                hideTasks[idx]?.cancel()
                hideTasks[idx] = nil
                if !entry.panel.isVisible {
                    entry.panel.orderFrontRegardless()
                }
            } else if entry.panel.isVisible && hideTasks[idx] == nil {
                // Allow spring fade-out transition (~320 ms) to finish cleanly before releasing VRAM backing store
                hideTasks[idx] = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 360_000_000)
                    guard !Task.isCancelled, let self, idx < self.panels.count, let state = self.boundAppState else {
                        return
                    }
                    self.hideTasks[idx] = nil
                    let stillNeeded = self.screenNeedsVisibility(
                        cgFrame: self.panels[idx].cgFrame,
                        drawings: state.drawings,
                        pendingConfirm: state.pendingConfirmation,
                        cursorPoint: CursorOverlayState.shared.agentCursorPoint,
                        guideStep: GuideModeController.shared.currentStep
                    )
                    if !stillNeeded {
                        self.panels[idx].panel.orderOut(nil)
                    }
                }
            }
        }
    }
}

/// Dedicated cursor subview observing ONLY `CursorOverlayState` so 60 Hz cursor glides never redraw drawings or reply cards.
private struct HUDCursorLayerView: View {
    @ObservedObject var cursorState: CursorOverlayState
    let cgScreenFrame: CGRect

    var body: some View {
        if let cursor = cursorState.agentCursorPoint, cgScreenFrame.contains(cursor) {
            LockstepJarvisCursorView(clickTick: cursorState.agentCursorClickTick)
                .position(
                    x: cursor.x - cgScreenFrame.minX,
                    y: cursor.y - cgScreenFrame.minY
                )
        }
    }
}

/// C10: Dedicated Guide Mode subview observing ONLY `GuideModeController` so pulsing step rings never redraw other layers.
private struct HUDGuideStepLayerView: View {
    @ObservedObject var guideController: GuideModeController
    let cgScreenFrame: CGRect
    @State private var pulse = false

    var body: some View {
        if let step = guideController.currentStep,
           cgScreenFrame.insetBy(dx: -80, dy: -80).contains(step.center) {
            let localRect = CGRect(
                x: step.rect.minX - cgScreenFrame.minX,
                y: step.rect.minY - cgScreenFrame.minY,
                width: max(44, step.rect.width),
                height: max(36, step.rect.height)
            )
            let ringW = localRect.width + 18
            let ringH = localRect.height + 16
            let skyBlue = Color(red: 0.39, green: 0.70, blue: 1.0)
            let badgeAbove = localRect.minY > 96
            let badgeY = badgeAbove ? max(38, localRect.minY - 46) : min(cgScreenFrame.height - 46, localRect.maxY + 46)
            let arrowStart = CGPoint(x: localRect.midX, y: badgeAbove ? (badgeY + 18) : (badgeY - 18))
            let arrowEnd = CGPoint(x: localRect.midX, y: badgeAbove ? (localRect.minY - 8) : (localRect.maxY + 8))

            ZStack {
                // Pulsing organic Apple-Pencil sky-blue ring
                HandDrawnCircleShape(seed: step.id.hashValue)
                    .stroke(skyBlue.opacity(pulse ? 0.55 : 0.95), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    .frame(width: ringW, height: ringH)
                    .scaleEffect(pulse ? 1.08 : 0.99)
                    .position(x: localRect.midX, y: localRect.midY)

                // Crisp directional arrow into the target
                HandDrawnArrowShape(start: arrowStart, end: arrowEnd, seed: step.id.hashValue ^ 0x5A)
                    .stroke(skyBlue, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))

                // Pure-black floating step badge ("1/N · <label>")
                HStack(spacing: 7) {
                    Text(guideController.stepProgressLabel)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(skyBlue)
                    Text("·")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.45))
                    Text(step.label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white)
                        .lineLimit(2)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black))
                .shadow(color: Color.black.opacity(0.32), radius: 12, y: 4)
                .position(
                    x: min(max(localRect.midX, 130), max(130, cgScreenFrame.width - 130)),
                    y: badgeY
                )
            }
            .onAppear {
                pulse = false
                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .onChange(of: guideController.currentStepIndex) { _, _ in
                pulse = false
                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
        }
    }
}

/// C11a: Pulsing amber spotlight bounding box drawn directly over the screen target awaiting user confirmation.
private struct PreFlightSpotlightBoxView: View {
    let localRect: CGRect
    let summary: String
    @State private var pulse = false

    var body: some View {
        let amber = Color(red: 1.0, green: 0.70, blue: 0.25)
        let boxRect = CGRect(
            x: localRect.minX - 6,
            y: localRect.minY - 6,
            width: max(36, localRect.width + 12),
            height: max(28, localRect.height + 12)
        )
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(amber.opacity(pulse ? 0.14 : 0.06))
                .frame(width: boxRect.width, height: boxRect.height)
                .position(x: boxRect.midX, y: boxRect.midY)

            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(amber.opacity(pulse ? 0.98 : 0.62), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                .frame(width: boxRect.width, height: boxRect.height)
                .scaleEffect(pulse ? 1.02 : 0.995)
                .shadow(color: amber.opacity(0.45), radius: 10)
                .position(x: boxRect.midX, y: boxRect.midY)

            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(amber)
                Text(summary)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(amber)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black))
            .shadow(color: Color.black.opacity(0.32), radius: 10, y: 4)
            .position(x: boxRect.midX, y: max(34, boxRect.minY - 18))
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.85).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

public struct HUDCanvasView: View {
    @ObservedObject var appState: AppState
    let cgScreenFrame: CGRect
    let allCGScreenFrames: [CGRect]
    let notchHeight: CGFloat
    let showReplyPill: Bool

    /// Returns true when the primary screen should display the default fallback reply card:
    /// either no anchor point was supplied, OR the anchor landed off-edge outside every connected display.
    public nonisolated static func shouldShowBottomCenterFallback(
        anchor: CGPoint?,
        allScreenFrames: [CGRect],
        isPrimaryScreen: Bool
    ) -> Bool {
        guard isPrimaryScreen else { return false }
        guard let anchor else { return true }
        return !allScreenFrames.contains { $0.contains(anchor) }
    }

    public nonisolated static let replyBottomSafe: CGFloat = 72

    static func isStatusWidgetActive(appState: AppState, guideActive: Bool) -> Bool {
        appState.phase == .listening
            || appState.phase == .thinking
            || appState.phase == .acting
            || appState.phase == .confirming
            || appState.isScreenRecording
            || (appState.screenRecordingCountdown ?? 0) > 0
            || appState.canUndoLastTask
            || guideActive
    }

    public nonisolated static func topReplyOffset(
        notchHeight: CGFloat,
        statusWidgetActive: Bool,
        hasBackgroundPiP: Bool
    ) -> CGFloat {
        let notch = max(notchHeight, 26)
        if statusWidgetActive {
            return notch + (hasBackgroundPiP ? 248 : 112)
        }
        return notch + 20
    }

    private var statusWidgetActive: Bool {
        Self.isStatusWidgetActive(appState: appState, guideActive: GuideModeController.shared.isActive)
    }

    private var topReplyOffset: CGFloat {
        Self.topReplyOffset(
            notchHeight: notchHeight,
            statusWidgetActive: statusWidgetActive,
            hasBackgroundPiP: appState.backgroundPiPThumbnail != nil
        )
    }

    public var body: some View {
        ZStack(alignment: .top) {
            // Layer 1: Natural Apple-Pencil-style hand-drawn vector annotations scoped to this monitor
            ForEach(drawingsForThisScreen) { item in
                AnimatedDrawingItemView(item: item, cgScreenFrame: cgScreenFrame)
            }

            // Layer 1.5: C10 Interactive "Guide Me" pulsing step ring + arrow + badge
            HUDGuideStepLayerView(guideController: GuideModeController.shared, cgScreenFrame: cgScreenFrame)

            // Layer 1.75: C11a Visual Pre-Flight amber spotlight bounding box over target awaiting confirmation
            if let pending = appState.pendingConfirmation,
               let targetRect = pending.targetRect,
               cgScreenFrame.insetBy(dx: -40, dy: -40).intersects(targetRect) {
                let localRect = CGRect(
                    x: targetRect.minX - cgScreenFrame.minX,
                    y: targetRect.minY - cgScreenFrame.minY,
                    width: targetRect.width,
                    height: targetRect.height
                )
                PreFlightSpotlightBoxView(localRect: localRect, summary: pending.summary)
            }

            // Layer 2: Zero-lag lockstep custom Jarvis pointer cursor isolated in its own CursorOverlayState view
            // (The interactive reply card is hosted in HUDOverlayController's compact `replyPanel`.)
            HUDCursorLayerView(cursorState: CursorOverlayState.shared, cgScreenFrame: cgScreenFrame)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }

    public nonisolated static func drawingRectLocal(for item: HUDDrawing, in cgScreenFrame: CGRect) -> CGRect {
        let sx = item.x - cgScreenFrame.minX
        let sy = item.y - cgScreenFrame.minY
        let hasLabel = !(item.label?.isEmpty ?? true)
        var rect: CGRect
        let expandsUpwardForLabel: Bool
        switch item.kind {
        case .box, .highlight:
            let w = min(max(item.kind == .box ? 28 : 36, item.width), cgScreenFrame.width - 24)
            let h = min(max(item.kind == .box ? 22 : 20, item.height), cgScreenFrame.height - 48)
            let leftX = min(max(sx, 12), max(12, cgScreenFrame.width - w - 12))
            let topY = min(max(sy, 28), max(28, cgScreenFrame.height - h - 12))
            rect = CGRect(x: leftX, y: topY, width: w, height: h)
            expandsUpwardForLabel = (item.kind == .box)
        case .circle, .ripple:
            let w = min(max(32, item.width), cgScreenFrame.width - 24)
            let h = min(max(32, item.height), cgScreenFrame.height - 48)
            let cx = min(max(sx, w / 2 + 12), max(w / 2 + 12, cgScreenFrame.width - w / 2 - 12))
            let cy = min(max(sy, h / 2 + 28), max(h / 2 + 28, cgScreenFrame.height - h / 2 - 12))
            rect = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
            expandsUpwardForLabel = true
        case .arrow, .line:
            let ex = (item.endX ?? (item.x + 80)) - cgScreenFrame.minX
            let ey = (item.endY ?? item.y) - cgScreenFrame.minY
            rect = CGRect(x: min(sx, ex), y: min(sy, ey), width: max(12, abs(ex - sx)), height: max(12, abs(ey - sy)))
            expandsUpwardForLabel = (item.kind == .arrow)
        case .label:
            rect = CGRect(x: sx - 80, y: sy - 18, width: 160, height: 36)
            expandsUpwardForLabel = false
        }
        // Reserve vertical room for the black callout chip rendered above `.circle`/`.ripple`/`.box`/`.arrow`.
        if hasLabel && expandsUpwardForLabel {
            let newMinY = max(0, rect.minY - 28)
            rect = CGRect(x: rect.minX, y: newMinY, width: rect.width, height: rect.maxY - newMinY)
        }
        return rect
    }

    private func drawingRectLocal(for item: HUDDrawing) -> CGRect {
        Self.drawingRectLocal(for: item, in: cgScreenFrame)
    }

    /// Computes a screen-local top-left center point for the reply card using its actual rendered `cardSize`,
    /// preferring open right margin -> left margin -> top-center -> bottom-center around `union` and clamping
    /// both axes to keep the card clear of the notch/`StatusPillController`, side edges, and Dock/bottom edge.
    public nonisolated static func clampedReplyCenter(
        union: CGRect?,
        anchorLocal: CGPoint,
        cardSize: CGSize,
        screenSize: CGSize,
        notchHeight: CGFloat
    ) -> CGPoint {
        let w = max(1, screenSize.width)
        let h = max(1, screenSize.height)
        let topSafe = max(120, notchHeight + 90)
        let bottomSafe = replyBottomSafe
        let sidePad: CGFloat = 16
        let effectiveW = cardSize.width > 0 ? cardSize.width : 350
        let effectiveH = cardSize.height > 0 ? cardSize.height : 90
        let cardHalfW = effectiveW * 0.5
        let cardHalfH = effectiveH * 0.5
        let minX = min(w * 0.5, cardHalfW + sidePad)
        let maxX = max(w * 0.5, w - cardHalfW - sidePad)
        let minY = topSafe + cardHalfH
        let maxY = max(minY, h - bottomSafe - cardHalfH)
        let minSideSpace = effectiveW + sidePad * 2

        if let union, !union.isNull {
            let rightSpace = w - union.maxX
            let leftSpace = union.minX
            let midY = min(max(union.midY, minY), maxY)
            if rightSpace >= minSideSpace {
                let cx = min(maxX, max(union.maxX + cardHalfW + sidePad, union.maxX + rightSpace * 0.5))
                return CGPoint(x: cx, y: midY)
            }
            if leftSpace >= minSideSpace {
                let cx = max(minX, min(union.minX - cardHalfW - sidePad, leftSpace * 0.5))
                return CGPoint(x: cx, y: midY)
            }
            let topGap = union.minY - topSafe
            if topGap >= effectiveH + sidePad {
                return CGPoint(x: w * 0.5, y: minY)
            }
            let bottomGap = (h - bottomSafe) - union.maxY
            if bottomGap >= effectiveH + sidePad {
                return CGPoint(x: w * 0.5, y: maxY)
            }
            return CGPoint(x: w * 0.5, y: topGap >= bottomGap ? minY : maxY)
        }

        // No drawings (e.g. cursor "this" query): place neatly beside the anchor point
        let preferredOffset = cardHalfW + 20
        let preferredX = anchorLocal.x < w * 0.5 ? (anchorLocal.x + preferredOffset) : (anchorLocal.x - preferredOffset)
        let clampedX = min(max(preferredX, minX), maxX)
        let clampedY = min(max(anchorLocal.y, minY), maxY)
        return CGPoint(x: clampedX, y: clampedY)
    }

    private var drawingsForThisScreen: [HUDDrawing] {
        let expanded = cgScreenFrame.insetBy(dx: -80, dy: -80)
        return appState.drawings.filter { item in
            expanded.contains(CGPoint(x: item.x, y: item.y))
        }
    }
}

private struct ReplyCardSizePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 {
            value = next
        }
    }
}

/// Hosts `TypewriterReplyCardView` inside a fixed maximum layout proposal so short replies hug tightly
/// and long replies can grow cleanly, reporting the card's actual rendered size back via `PreferenceKey`.
private struct HUDReplyPanelView: View {
    @ObservedObject var appState: AppState
    let maxCardWidth: CGFloat
    let maxCardHeight: CGFloat
    let onHoverChanged: @MainActor @Sendable (Bool) -> Void
    let onSizeChanged: @Sendable (CGSize) -> Void

    var body: some View {
        ZStack {
            if appState.pendingConfirmation == nil, let reply = appState.replyText, !reply.isEmpty {
                TypewriterReplyCardView(
                    fullText: reply,
                    useLightSurface: appState.replyUseLightSurface,
                    isStreaming: appState.isReplyStreaming,
                    onDismiss: { appState.dismissReply() },
                    onHoverChanged: onHoverChanged
                )
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: ReplyCardSizePreferenceKey.self, value: proxy.size)
                    }
                )
                .onPreferenceChange(ReplyCardSizePreferenceKey.self) { [onSizeChanged] size in
                    guard size.width > 0 && size.height > 0 else { return }
                    onSizeChanged(size)
                }
                .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
        }
        .frame(width: maxCardWidth, height: maxCardHeight, alignment: .center)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: appState.replyText != nil)
    }
}

/// Adaptive Skydive rounded reply card with smooth ~200 chars/sec typewriter reveal:
/// - Light backgrounds: pure-black card with crisp white text & sky-blue header
/// - Dark backgrounds / dark mode apps: crisp inverted white card with jet-black text & deep-blue header
private struct TypewriterReplyCardView: View {
    private static let maxBodyHeight: CGFloat = 280

    let fullText: String
    let useLightSurface: Bool
    var isStreaming: Bool = false
    var onDismiss: (@MainActor @Sendable () -> Void)? = nil
    var onHoverChanged: (@MainActor @Sendable (Bool) -> Void)? = nil

    @State private var revealedCount: Int = 0
    @State private var lastFullText: String = ""
    @State private var isHovered: Bool = false
    @State private var didCopy: Bool = false
    @State private var copyResetTask: Task<Void, Never>?

    private var visibleText: String {
        guard !isStreaming, revealedCount < fullText.count else { return fullText }
        return String(fullText.prefix(max(1, revealedCount)))
    }

    private var isCompactSingleLine: Bool {
        fullText.count <= 44 && !fullText.contains("\n")
    }

    private var headerColor: Color {
        useLightSurface
            ? Color(red: 0.0, green: 0.42, blue: 0.85)
            : Color(red: 0.39, green: 0.70, blue: 1.0)
    }

    private var bodyColor: Color {
        useLightSurface
            ? Color(red: 0.06, green: 0.07, blue: 0.09)
            : Color.white
    }

    private var cardFill: Color {
        useLightSurface
            ? Color(red: 0.98, green: 0.98, blue: 0.99)
            : Color.black
    }

    private var cardBorderColor: Color {
        useLightSurface
            ? Color.black.opacity(0.12)
            : Color.white.opacity(0.08)
    }

    @ViewBuilder
    private func replyTextContent(_ text: String, hasStructuredHeader: Bool) -> some View {
        let lines = text.components(separatedBy: "\n")
        if hasStructuredHeader {
            VStack(alignment: .leading, spacing: 4) {
                Text(lines.first ?? "")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(headerColor)
                    .multilineTextAlignment(.leading)
                    .lineLimit(1)
                Text(lines.dropFirst().joined(separator: "\n"))
                    .font(.system(size: 13.5, weight: .medium))
                    .lineSpacing(2.5)
                    .foregroundStyle(bodyColor)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(text)
                .font(.system(size: 13.8, weight: .medium))
                .lineSpacing(2.5)
                .foregroundStyle(bodyColor)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func measuredTypewriterBlock(hasStructuredHeader: Bool) -> some View {
        // Measure tightly against `fullText` (hugging short replies snugly instead of stretching to 350pt)
        // while revealing `visibleText` smoothly with zero horizontal jitter or word-wrap jumps.
        replyTextContent(fullText, hasStructuredHeader: hasStructuredHeader)
            .fixedSize(horizontal: false, vertical: true)
            .hidden()
            .overlay(alignment: .topLeading) {
                replyTextContent(visibleText, hasStructuredHeader: hasStructuredHeader)
                    .fixedSize(horizontal: false, vertical: true)
            }
    }

    var body: some View {
        let fullLines = fullText.components(separatedBy: "\n")
        let hasStructuredHeader = fullText.contains("\n") && fullLines.count >= 2 && !(fullLines.first?.isEmpty ?? true)
        let cornerRadius: CGFloat = isCompactSingleLine ? 20 : 18
        let needsScroll = HUDOverlayController.shouldScrollReplyBody(
            text: fullText,
            maxCardWidth: 350,
            maxBodyHeight: Self.maxBodyHeight
        )

        Group {
            if needsScroll {
                ScrollView(.vertical, showsIndicators: true) {
                    measuredTypewriterBlock(hasStructuredHeader: hasStructuredHeader)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: Self.maxBodyHeight)
            } else {
                measuredTypewriterBlock(hasStructuredHeader: hasStructuredHeader)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, isCompactSingleLine ? 14 : 16)
        .padding(.vertical, isCompactSingleLine ? 8.5 : 12)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(cardFill)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(cardBorderColor, lineWidth: 0.85)
                )
        )
        .overlay(alignment: .topTrailing) {
            if isHovered {
                HStack(spacing: 4) {
                    Button {
                        NSPasteboard.general.clearContents()
                        _ = NSPasteboard.general.setString(fullText, forType: .string)
                        didCopy = true
                        copyResetTask?.cancel()
                        copyResetTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            guard !Task.isCancelled else { return }
                            didCopy = false
                        }
                    } label: {
                        Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(didCopy ? Color(red: 0.36, green: 0.88, blue: 0.54) : bodyColor.opacity(0.84))
                            .frame(width: 22, height: 22)
                            .background(
                                Circle().fill(useLightSurface ? Color.black.opacity(0.08) : Color.white.opacity(0.14))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Copy reply")

                    if let onDismiss {
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(bodyColor.opacity(0.84))
                                .frame(width: 22, height: 22)
                                .background(
                                    Circle().fill(useLightSurface ? Color.black.opacity(0.08) : Color.white.opacity(0.14))
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss")
                    }
                }
                .padding(3)
                .background(
                    Capsule()
                        .fill(cardFill.opacity(0.92))
                        .overlay(Capsule().strokeBorder(cardBorderColor, lineWidth: 0.6))
                )
                .padding(6)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .shadow(color: Color.black.opacity(useLightSurface ? 0.42 : 0.32), radius: 14, y: 6)
        .frame(maxWidth: 350)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.14)) {
                isHovered = hovering
            }
            onHoverChanged?(hovering)
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .task(id: fullText) {
            let total = fullText.count
            guard total > 0 else {
                revealedCount = 0
                lastFullText = ""
                didCopy = false
                return
            }
            if isStreaming {
                revealedCount = total
                lastFullText = fullText
                return
            }
            // When finalizing a previously streamed reply, keep all text revealed instead of restarting from 2 chars
            if !lastFullText.isEmpty && (fullText.hasPrefix(lastFullText) || lastFullText.hasPrefix(fullText)) {
                revealedCount = total
                lastFullText = fullText
                return
            }
            lastFullText = fullText
            didCopy = false
            // Start cleanly with first 2 chars so card opens with substance, then stream at ~200 chars/sec (2 chars / 10ms)
            revealedCount = min(total, 2)
            while revealedCount < total {
                try? await Task.sleep(nanoseconds: 10_000_000)
                if Task.isCancelled { return }
                revealedCount = min(total, revealedCount + 2)
            }
        }
    }
}

// MARK: - Zero-Lag Lockstep Custom Jarvis Cursor

private struct LockstepJarvisCursorView: View {
    let clickTick: Int

    @State private var pulseScale: CGFloat = 0.25
    @State private var pulseOpacity: Double = 0.0

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Luminous sky-blue aura hugging the pointer
            Circle()
                .fill(Color(red: 0.28, green: 0.78, blue: 1.0).opacity(0.32))
                .frame(width: 30, height: 30)
                .blur(radius: 7)
                .offset(x: -6, y: -4)

            // Crisp click ripple centered directly at the pointer tip (0, 0)
            Circle()
                .stroke(Color(red: 0.36, green: 0.82, blue: 1.0).opacity(pulseOpacity), lineWidth: 2.2)
                .frame(width: 30, height: 30)
                .scaleEffect(pulseScale)
                .offset(x: -15, y: -15)

            // Custom luminous azure-blue Skydive-style pointer with razor-sharp white outline
            ZStack {
                SkydiveCursorArrowShape()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.34, green: 0.80, blue: 1.0),
                                Color(red: 0.14, green: 0.52, blue: 0.98)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                SkydiveCursorArrowShape()
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            }
            .frame(width: 21, height: 26)
            .shadow(color: Color.black.opacity(0.42), radius: 5, y: 2)
        }
        .frame(width: 1, height: 1, alignment: .topLeading)
        .onChange(of: clickTick) { _, _ in
            fireClickRipple()
        }
        .onAppear {
            if clickTick > 0 { fireClickRipple() }
        }
    }

    private func fireClickRipple() {
        pulseScale = 0.20
        pulseOpacity = 0.90
        withAnimation(.easeOut(duration: 0.34)) {
            pulseScale = 1.40
            pulseOpacity = 0.0
        }
    }
}

private struct SkydiveCursorArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 20.0
        let sy = rect.height / 25.0
        var p = Path()
        p.move(to: CGPoint(x: 0.5 * sx, y: 0.5 * sy))
        p.addLine(to: CGPoint(x: 0.5 * sx, y: 20.0 * sy))
        p.addLine(to: CGPoint(x: 5.6 * sx, y: 15.2 * sy))
        p.addLine(to: CGPoint(x: 9.2 * sx, y: 23.2 * sy))
        p.addLine(to: CGPoint(x: 12.2 * sx, y: 21.8 * sy))
        p.addLine(to: CGPoint(x: 8.6 * sx, y: 14.0 * sy))
        p.addLine(to: CGPoint(x: 15.4 * sx, y: 14.0 * sy))
        p.closeSubpath()
        return p
    }
}

// MARK: - Natural Hand-Drawn Apple-Pencil Pen Drawings

private struct AnimatedDrawingItemView: View {
    let item: HUDDrawing
    let cgScreenFrame: CGRect

    @State private var drawProgress: CGFloat = 0.0
    @State private var labelOpacity: Double = 0.0

    var body: some View {
        let sx = item.x - cgScreenFrame.minX
        let sy = item.y - cgScreenFrame.minY
        let strokeColor = Self.parseColor(item.colorHex) ?? Self.defaultColor(for: item.kind)
        let seed = item.id.hashValue

        Group {
            switch item.kind {
            case .circle, .ripple:
                let w = min(max(32, item.width), cgScreenFrame.width - 24)
                let h = min(max(32, item.height), cgScreenFrame.height - 48)
                let cx = min(max(sx, w / 2 + 12), max(w / 2 + 12, cgScreenFrame.width - w / 2 - 12))
                let cy = min(max(sy, h / 2 + 28), max(h / 2 + 28, cgScreenFrame.height - h / 2 - 12))
                let chipX = min(max(cx, 110), max(110, cgScreenFrame.width - 110))
                HandDrawnCircleShape(seed: seed)
                    .trim(from: 0, to: drawProgress)
                    .stroke(strokeColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .frame(width: w, height: h)
                    .shadow(color: Color.black.opacity(0.28), radius: 2, y: 1)
                    .position(x: cx, y: cy)
                    .overlay {
                        if let label = item.label, !label.isEmpty {
                            skydiveCalloutChip(label, accent: strokeColor)
                                .opacity(labelOpacity)
                                .position(x: chipX, y: max(30, cy - h / 2 - 22))
                        }
                    }

            case .box:
                let w = min(max(28, item.width), cgScreenFrame.width - 24)
                let h = min(max(22, item.height), cgScreenFrame.height - 48)
                // (x, y) is TOP-LEFT corner (universal CGRect/bbox convention); convert to center & clamp inside screen bounds
                let leftX = min(max(sx, 12), max(12, cgScreenFrame.width - w - 12))
                let topY = min(max(sy, 28), max(28, cgScreenFrame.height - h - 12))
                let cx = leftX + w / 2
                let cy = topY + h / 2
                let chipX = min(max(cx, 110), max(110, cgScreenFrame.width - 110))
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(strokeColor.opacity(0.06 * Double(drawProgress)))
                        .frame(width: w, height: h)
                    HandDrawnBoxShape(seed: seed)
                        .trim(from: 0, to: drawProgress)
                        .stroke(strokeColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                        .frame(width: w, height: h)
                        .shadow(color: Color.black.opacity(0.28), radius: 2, y: 1)
                }
                .position(x: cx, y: cy)
                .overlay {
                    if let label = item.label, !label.isEmpty {
                        skydiveCalloutChip(label, accent: strokeColor)
                            .opacity(labelOpacity)
                            .position(x: chipX, y: max(30, topY - 20))
                    }
                }

            case .highlight:
                let w = min(max(36, item.width), cgScreenFrame.width - 24)
                let h = min(max(20, item.height), cgScreenFrame.height - 48)
                let leftX = min(max(sx, 12), max(12, cgScreenFrame.width - w - 12))
                let topY = min(max(sy, 28), max(28, cgScreenFrame.height - h - 12))
                Capsule()
                    .fill(strokeColor.opacity(0.26))
                    .overlay(Capsule().strokeBorder(strokeColor.opacity(0.48), lineWidth: 1.0))
                    .frame(width: max(8, w * drawProgress), height: h)
                    .position(x: leftX + (w * drawProgress) / 2, y: topY + h / 2)

            case .arrow:
                let ex = (item.endX ?? (item.x + 70)) - cgScreenFrame.minX
                let ey = (item.endY ?? (item.y + 45)) - cgScreenFrame.minY
                HandDrawnArrowShape(start: CGPoint(x: sx, y: sy), end: CGPoint(x: ex, y: ey), seed: seed)
                    .trim(from: 0, to: drawProgress)
                    .stroke(strokeColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .shadow(color: Color.black.opacity(0.28), radius: 2, y: 1)
                    .overlay {
                        if let label = item.label, !label.isEmpty {
                            skydiveCalloutChip(label, accent: strokeColor)
                                .opacity(labelOpacity)
                                .position(x: sx, y: max(30, sy - 22))
                        }
                    }

            case .line:
                let ex = (item.endX ?? (item.x + 90)) - cgScreenFrame.minX
                let ey = (item.endY ?? item.y) - cgScreenFrame.minY
                HandDrawnLineShape(start: CGPoint(x: sx, y: sy), end: CGPoint(x: ex, y: ey), seed: seed)
                    .trim(from: 0, to: drawProgress)
                    .stroke(strokeColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .shadow(color: Color.black.opacity(0.28), radius: 2, y: 1)

            case .label:
                if let label = item.label, !label.isEmpty {
                    skydiveCalloutChip(label, accent: strokeColor)
                        .opacity(labelOpacity)
                        .scaleEffect(0.92 + 0.08 * labelOpacity)
                        .position(x: sx, y: sy)
                }
            }
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.30)) {
                drawProgress = 1.0
            }
            withAnimation(.easeOut(duration: 0.22).delay(0.08)) {
                labelOpacity = 1.0
            }
        }
    }

    /// Clean pure-black floating callout / legend chip with color-matched text.
    private func skydiveCalloutChip(_ text: String, accent: Color) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(accent)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(accent)
                .lineLimit(2)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black)
        )
        .shadow(color: Color.black.opacity(0.30), radius: 10, y: 4)
    }

    private static func defaultColor(for kind: HUDDrawing.Kind) -> Color {
        switch kind {
        case .highlight: return Color(red: 1.0, green: 0.70, blue: 0.25)   // Amber #FFB340
        case .arrow, .circle, .box: return Color(red: 0.39, green: 0.70, blue: 1.0) // Sky blue #63B3FF
        case .line, .label: return Color(red: 0.36, green: 0.88, blue: 0.54) // Mint green #5CE08A
        case .ripple: return Color(red: 0.39, green: 0.70, blue: 1.0)
        }
    }

    private static func parseColor(_ hex: String?) -> Color? {
        guard let hex else { return nil }
        switch hex.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "red", "coral": return Color(red: 1.0, green: 0.42, blue: 0.42)       // Coral #FF6B6B
        case "blue", "cyan", "sky": return Color(red: 0.39, green: 0.70, blue: 1.0) // Sky blue #63B3FF
        case "green", "mint": return Color(red: 0.36, green: 0.88, blue: 0.54)     // Mint green #5CE08A
        case "yellow", "gold", "amber", "orange": return Color(red: 1.0, green: 0.70, blue: 0.25) // Amber #FFB340
        case "purple", "violet": return Color(red: 0.74, green: 0.56, blue: 1.0)
        case "pink", "magenta": return Color(red: 1.0, green: 0.46, blue: 0.72)
        case "white": return .white
        default:
            let cleaned = hex.replacingOccurrences(of: "#", with: "")
            guard cleaned.count == 6, let rgb = UInt64(cleaned, radix: 16) else { return nil }
            return Color(
                red: Double((rgb >> 16) & 0xFF) / 255.0,
                green: Double((rgb >> 8) & 0xFF) / 255.0,
                blue: Double(rgb & 0xFF) / 255.0
            )
        }
    }
}

/// Deterministic pseudo-random offset in `[-1, 1]` for subtle organic pen jitter (no re-randomization on SwiftUI redraws).
private func penJitter(seed: Int, index: Int) -> CGFloat {
    let mixed = UInt64(bitPattern: Int64(seed &* 2654435761 ^ (index &* 2246822519)))
    let shifted = (mixed ^ (mixed >> 15)) &* 0x2C1B3C6D
    let norm = Double(shifted & 0xFFFF) / 65535.0
    return CGFloat(norm * 2.0 - 1.0)
}

/// Natural Apple-Pencil organic hand-drawn circle with subtle radius variation & gentle overlapping end tail.
private struct HandDrawnCircleShape: Shape {
    let seed: Int

    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let rx = max(6, rect.width * 0.5)
        let ry = max(6, rect.height * 0.5)
        let segments = 20
        // Slight ~22° natural hand-drawn overshoot tail
        let totalAngle: CGFloat = .pi * 2.0 + 0.38
        let startAngle: CGFloat = -.pi * 0.62 + penJitter(seed: seed, index: 0) * 0.25

        var pts: [CGPoint] = []
        pts.reserveCapacity(segments + 1)
        for i in 0...segments {
            let t = CGFloat(i) / CGFloat(segments)
            let angle = startAngle + totalAngle * t
            let radialWobble = 1.0 + penJitter(seed: seed, index: i + 1) * 0.032 + sin(t * .pi * 3.0) * 0.015
            let tailExpand: CGFloat = t > 0.92 ? (1.0 + (t - 0.92) * 0.35) : 1.0
            let px = cx + cos(angle) * rx * radialWobble * tailExpand
            let py = cy + sin(angle) * ry * radialWobble * tailExpand
            pts.append(CGPoint(x: px, y: py))
        }

        var p = Path()
        guard let first = pts.first else { return p }
        p.move(to: first)
        for i in 1..<pts.count {
            let prev = pts[i - 1]
            let curr = pts[i]
            let mid = CGPoint(x: (prev.x + curr.x) * 0.5, y: (prev.y + curr.y) * 0.5)
            p.addQuadCurve(to: mid, control: prev)
        }
        if let last = pts.last {
            p.addLine(to: last)
        }
        return p
    }
}

/// Natural Apple-Pencil hand-drawn rectangle with slight Bezier edge bow and subtle corner tail overshoot.
private struct HandDrawnBoxShape: Shape {
    let seed: Int

    func path(in rect: CGRect) -> Path {
        let overshoot: CGFloat = min(5.0, min(rect.width, rect.height) * 0.06)
        let tl = CGPoint(x: rect.minX + penJitter(seed: seed, index: 1) * 1.4, y: rect.minY + penJitter(seed: seed, index: 2) * 1.4)
        let tr = CGPoint(x: rect.maxX + penJitter(seed: seed, index: 3) * 1.4, y: rect.minY + penJitter(seed: seed, index: 4) * 1.4)
        let br = CGPoint(x: rect.maxX + penJitter(seed: seed, index: 5) * 1.4, y: rect.maxY + penJitter(seed: seed, index: 6) * 1.4)
        let bl = CGPoint(x: rect.minX + penJitter(seed: seed, index: 7) * 1.4, y: rect.maxY + penJitter(seed: seed, index: 8) * 1.4)

        func addEdge(_ p: inout Path, from a: CGPoint, to b: CGPoint, idx: Int) {
            let midX = (a.x + b.x) * 0.5 + penJitter(seed: seed, index: idx) * 1.8
            let midY = (a.y + b.y) * 0.5 + penJitter(seed: seed, index: idx + 10) * 1.8
            p.addQuadCurve(to: b, control: CGPoint(x: midX, y: midY))
        }

        var p = Path()
        p.move(to: CGPoint(x: tl.x - overshoot * 0.4, y: tl.y + 0.5))
        addEdge(&p, from: tl, to: tr, idx: 20)
        addEdge(&p, from: tr, to: br, idx: 21)
        addEdge(&p, from: br, to: bl, idx: 22)
        addEdge(&p, from: bl, to: CGPoint(x: tl.x + 1.0, y: tl.y - overshoot * 0.6), idx: 23)
        return p
    }
}

/// Natural Apple-Pencil gently curved hand-drawn line.
private struct HandDrawnLineShape: Shape {
    let start: CGPoint
    let end: CGPoint
    let seed: Int

    func path(in rect: CGRect) -> Path {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = max(1, hypot(dx, dy))
        let nx = -dy / len
        let ny = dx / len
        let bow = min(8.0, len * 0.035) * penJitter(seed: seed, index: 1)
        let ctrl = CGPoint(
            x: (start.x + end.x) * 0.5 + nx * bow,
            y: (start.y + end.y) * 0.5 + ny * bow
        )
        var p = Path()
        p.move(to: start)
        p.addQuadCurve(to: end, control: ctrl)
        return p
    }
}

/// Natural Apple-Pencil arched arrow with crisp hand-sketched arrowhead.
private struct HandDrawnArrowShape: Shape {
    let start: CGPoint
    let end: CGPoint
    let seed: Int

    func path(in rect: CGRect) -> Path {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = max(1, hypot(dx, dy))
        let nx = -dy / len
        let ny = dx / len
        let archSign: CGFloat = penJitter(seed: seed, index: 2) >= 0 ? 1.0 : -1.0
        let arch = min(14.0, len * 0.08) * archSign
        let ctrl = CGPoint(
            x: (start.x + end.x) * 0.5 + nx * arch,
            y: (start.y + end.y) * 0.5 + ny * arch
        )

        var p = Path()
        p.move(to: start)
        p.addQuadCurve(to: end, control: ctrl)

        // Tangent at end of quadratic Bezier points from `ctrl` -> `end`
        let angle = atan2(end.y - ctrl.y, end.x - ctrl.x)
        let headLen: CGFloat = 12.5
        let spread: CGFloat = .pi / 6.0

        let p1 = CGPoint(
            x: end.x - headLen * cos(angle - spread),
            y: end.y - headLen * sin(angle - spread)
        )
        let p2 = CGPoint(
            x: end.x - headLen * cos(angle + spread),
            y: end.y - headLen * sin(angle + spread)
        )
        p.move(to: p1)
        p.addLine(to: end)
        p.addLine(to: p2)
        return p
    }
}
