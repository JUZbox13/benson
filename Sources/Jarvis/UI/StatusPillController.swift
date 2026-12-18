import AppKit
import Combine
import QuartzCore
import SwiftUI

/// Non-activating floating panel that accepts clicks ONLY on the compact Skydive-style
/// "Working [■]" pill (never steals keyboard focus from the user's active app).
private final class StatusPillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Observable visibility gate so hidden `.repeatForever` animations and active glass backdrop compositing
/// pause cleanly at 0% idle GPU/CPU while preserving 0 ms show readiness and identical visuals when visible.
@MainActor
private final class StatusPillVisibilityState: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var isPresented: Bool = false
}

/// Skydive-inspired top-center floating status widget:
/// - Luminous organic blue glass orb with directional cursor emblem inside
/// - C16a: Frosted dark single-line narrating pill ("Listening", "Opening YouTube", "Clicking Export", "Recording in 5…") + white circular `[■]` stop button
/// - C10: Interactive Guide Mode `Step k/N` + `Next` / `Done` buttons
/// - C11a: Confirm popover with `reason`, `commandPreview`, `Confirm`, `Allow this session`, and `Cancel`
/// - C11b: Brief 4s `↩ Undo` chip on completion when reversible steps ran
/// - C13: Clickable Background Browser Mini-PiP preview tucked cleanly beneath the pill
/// - C17a: Live Stealth on Screen Share (`panel.sharingType = .none / .readOnly`)
@MainActor
public final class StatusPillController {
    public static let shared = StatusPillController()

    private var panel: StatusPillPanel?
    private let visibilityState = StatusPillVisibilityState()
    private var cancellables: Set<AnyCancellable> = []
    private var spaceObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var hideDebounceTask: Task<Void, Never>?
    private var presentTask: Task<Void, Never>?
    private var visibilityToken: UInt64 = 0
    private var isTemporarilyDodged: Bool = false
    private let panelWidth: CGFloat = 368

    /// Fixed, transcription-free set of 1-word action labels permitted in the floating status pill during `.acting`.
    public nonisolated static let allowedActingLabels: Set<String> = [
        "Opening", "Clicking", "Typing", "Scrolling", "Searching", "Reading", "Waiting", "Working", "Noted"
    ]

    /// Resolves the floating status pill title to a strict fixed-word vocabulary so spoken user transcripts
    /// or arbitrary target strings never flash inside the pill.
    public nonisolated static func resolvedStatusTitle(
        phase: JarvisPhase,
        liveStatusText: String,
        isScreenRecording: Bool,
        recordingCountdown: Int?,
        isGuideActive: Bool,
        guideProgressLabel: String
    ) -> String {
        if let cd = recordingCountdown, cd > 0 {
            return "Recording in \(cd)…"
        }
        if isScreenRecording && phase == .sleeping {
            return "Recording"
        }
        switch phase {
        case .listening:
            return "Listening"
        case .thinking:
            return "Thinking"
        case .acting:
            let live = liveStatusText.trimmingCharacters(in: .whitespacesAndNewlines)
            return allowedActingLabels.contains(live) ? live : "Working"
        case .confirming:
            return "Confirm action"
        case .error:
            return "Error"
        case .sleeping:
            if isGuideActive {
                return "Guide \(guideProgressLabel)"
            }
            return "Working"
        }
    }

    private init() {}

    public func start(appState: AppState) {
        cancellables.removeAll()
        appState.$phase
            .combineLatest(appState.$pendingConfirmation, appState.$canUndoLastTask, appState.$backgroundPiPThumbnail)
            .combineLatest(appState.$isScreenRecording, appState.$screenRecordingCountdown)
            .combineLatest(GuideModeController.shared.$activeSteps)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.sync(appState: appState)
            }
            .store(in: &cancellables)

        // C17a: Live Stealth on Screen Share sharingType toggle
        appState.$stealthOnScreenShare
            .receive(on: RunLoop.main)
            .sink { [weak self] stealth in
                self?.panel?.sharingType = stealth ? .none : .readOnly
            }
            .store(in: &cancellables)

        if spaceObserver == nil {
            spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let panel = self.panel, self.isActiveState(appState: appState) else { return }
                    panel.orderFrontRegardless()
                }
            }
        }
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.sync(appState: appState)
                }
            }
        }
        // Pre-warm the hidden NSPanel + SwiftUI host so waking via "Jarvis" shows with 0 ms layout lag!
        ensurePanelCreated(appState: appState)
    }

    /// Synchronously show/update the orb on the current MainActor turn (0 ms delay on wake word).
    public func syncNow(appState: AppState = .shared) {
        sync(appState: appState)
    }

    /// Global macOS top-left rect of the visible Status Pill panel (nil when hidden).
    public var visibleCGFrame: CGRect? {
        guard let panel, panel.isVisible, let primaryH = NSScreen.screens.first?.frame.height else { return nil }
        let f = panel.frame
        return CGRect(x: f.origin.x, y: primaryH - f.origin.y - f.height, width: f.width, height: f.height)
    }

    /// True if a global macOS top-left point intersects the currently visible Status Pill panel.
    public func overlapsGlobalPoint(_ pt: CGPoint, padding: CGFloat = 16) -> Bool {
        guard let rect = visibleCGFrame else { return false }
        return rect.insetBy(dx: -padding, dy: -padding).contains(pt)
    }

    private func computeConfirmationCardCGFrame(panelFrame: NSRect) -> CGRect? {
        guard let primaryH = NSScreen.screens.first?.frame.height else { return nil }
        let panelCG = CGRect(
            x: panelFrame.origin.x,
            y: primaryH - panelFrame.origin.y - panelFrame.height,
            width: panelFrame.width,
            height: panelFrame.height
        )
        let cardW: CGFloat = min(344, panelCG.width)
        let topOffset: CGFloat = 42
        let cardH: CGFloat = max(80, panelCG.height - topOffset)
        return CGRect(
            x: panelCG.midX - cardW * 0.5,
            y: panelCG.minY + topOffset,
            width: cardW,
            height: cardH
        )
    }

    private func syncConfirmationCardAccessibility(appState: AppState, panelFrame: NSRect?) {
        if appState.pendingConfirmation != nil {
            let rect = panelFrame.flatMap { computeConfirmationCardCGFrame(panelFrame: $0) }
            AccessibilityEngine.setConfirmationCardVisible(true, cgFrame: rect)
        } else {
            AccessibilityEngine.setConfirmationCardVisible(false)
        }
    }

    /// True if a global macOS top-left point lands on (or within `padding` of) an active confirmation card.
    public func overlapsActiveConfirmation(_ pt: CGPoint, padding: CGFloat = 12) -> Bool {
        guard AppState.shared.pendingConfirmation != nil else { return false }
        if let panel, let rect = computeConfirmationCardCGFrame(panelFrame: panel.frame) {
            return rect.insetBy(dx: -padding, dy: -padding).contains(pt)
        }
        return AccessibilityEngine.isPointInsideActiveConfirmationCard(pt, padding: padding)
    }

    /// Briefly yields the floating Status Pill panel during a hit-test / click / drag targeting the top-center
    /// area (such as Brave/X/YouTube URL & Search bars or browser tab close buttons) so it NEVER blocks clicks or trips SafetyGate!
    public func withTemporaryDodge<T>(for point: CGPoint, _ body: @MainActor () async -> T) async -> T {
        guard AppState.shared.pendingConfirmation == nil,
              overlapsGlobalPoint(point, padding: 36),
              let panel, panel.isVisible else {
            return await body()
        }
        isTemporarilyDodged = true
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        CATransaction.flush()
        try? await Task.sleep(nanoseconds: 25_000_000)
        defer {
            self.isTemporarilyDodged = false
            panel.ignoresMouseEvents = false
            if self.isActiveState(appState: AppState.shared) {
                panel.orderFrontRegardless()
            }
        }
        return await body()
    }

    public func hide() {
        visibilityToken &+= 1
        hideDebounceTask?.cancel()
        hideDebounceTask = nil
        presentTask?.cancel()
        presentTask = nil
        isTemporarilyDodged = false
        visibilityState.isPresented = false
        visibilityState.isVisible = false
        panel?.orderOut(nil)
        AccessibilityEngine.setConfirmationCardVisible(false)
    }

    private func isActiveState(appState: AppState) -> Bool {
        appState.phase == .listening
            || appState.phase == .thinking
            || appState.phase == .acting
            || appState.phase == .confirming
            || appState.pendingConfirmation != nil
            || appState.isScreenRecording
            || (appState.screenRecordingCountdown ?? 0) > 0
            || appState.canUndoLastTask
            || GuideModeController.shared.isActive
    }

    private func desiredPanelHeight(for appState: AppState) -> CGFloat {
        if appState.pendingConfirmation != nil {
            return 248
        }
        if appState.backgroundPiPThumbnail != nil {
            return 250
        }
        if GuideModeController.shared.isActive {
            return 146
        }
        let isUndoChipOnly = appState.canUndoLastTask
            && appState.phase == .sleeping
            && !appState.isScreenRecording
            && (appState.screenRecordingCountdown ?? 0) == 0
        if isUndoChipOnly {
            return 52
        }
        return 92
    }

    private func sync(appState: AppState) {
        let shouldShow = isActiveState(appState: appState)
        guard shouldShow else {
            AccessibilityEngine.setConfirmationCardVisible(false)
            presentTask?.cancel()
            presentTask = nil
            guard let panel, panel.isVisible else {
                hideDebounceTask?.cancel()
                hideDebounceTask = nil
                if visibilityState.isPresented { visibilityState.isPresented = false }
                if visibilityState.isVisible { visibilityState.isVisible = false }
                return
            }
            // Don't reset an already-running hide fade when unrelated Combine publishers tick.
            guard hideDebounceTask == nil else { return }
            visibilityToken &+= 1
            let token = visibilityToken
            // Smooth 220 ms hide debounce prevents brief phase handoffs from blinking the status pill off mid-task,
            // followed by a 160 ms fade-out before releasing the window.
            hideDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 220_000_000)
                guard !Task.isCancelled, let self, self.visibilityToken == token else { return }
                guard !self.isActiveState(appState: appState) else {
                    self.hideDebounceTask = nil
                    return
                }
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                self.visibilityState.isPresented = false
                if !reduceMotion {
                    try? await Task.sleep(nanoseconds: 160_000_000)
                    guard !Task.isCancelled, self.visibilityToken == token else { return }
                    guard !self.isActiveState(appState: appState) else {
                        self.hideDebounceTask = nil
                        return
                    }
                }
                self.hideDebounceTask = nil
                self.visibilityState.isVisible = false
                self.panel?.orderOut(nil)
                AccessibilityEngine.setConfirmationCardVisible(false)
            }
            return
        }

        visibilityToken &+= 1
        let token = visibilityToken
        hideDebounceTask?.cancel()
        hideDebounceTask = nil
        presentTask?.cancel()
        presentTask = nil

        // Pin to primary display so activating an app on a secondary monitor never teleports/hides the status pill mid-task
        let screen = NSScreen.screens.first ?? NSScreen.main
        guard let screen else {
            syncConfirmationCardAccessibility(appState: appState, panelFrame: nil)
            return
        }

        let targetHeight = desiredPanelHeight(for: appState)
        let notchTop = max(screen.safeAreaInsets.top, 24)
        let originX = screen.frame.midX - panelWidth / 2.0
        let originY = screen.frame.maxY - notchTop - targetHeight - 2
        let frame = NSRect(x: originX, y: originY, width: panelWidth, height: targetHeight)

        let existing = ensurePanelCreated(appState: appState, initialFrame: frame)
        existing.sharingType = appState.stealthOnScreenShare ? .none : .readOnly
        if !visibilityState.isVisible {
            visibilityState.isVisible = true
        }
        if existing.frame != frame {
            existing.setFrame(frame, display: true)
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !existing.isVisible && !isTemporarilyDodged {
            if reduceMotion {
                visibilityState.isPresented = true
                existing.orderFrontRegardless()
            } else {
                var snap = Transaction(animation: nil)
                snap.disablesAnimations = true
                withTransaction(snap) {
                    visibilityState.isPresented = false
                }
                existing.orderFrontRegardless()
                presentTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 16_000_000)
                    guard !Task.isCancelled, let self, self.visibilityToken == token, self.visibilityState.isVisible else { return }
                    self.presentTask = nil
                    self.visibilityState.isPresented = true
                }
            }
        } else if !visibilityState.isPresented {
            visibilityState.isPresented = true
        }
        syncConfirmationCardAccessibility(appState: appState, panelFrame: existing.frame)
    }

    @discardableResult
    private func ensurePanelCreated(appState: AppState, initialFrame: NSRect? = nil) -> StatusPillPanel {
        if let existing = panel { return existing }
        let defaultHeight: CGFloat = 92
        let frame: NSRect
        if let initialFrame {
            frame = initialFrame
        } else if let screen = NSScreen.screens.first ?? NSScreen.main {
            let notchTop = max(screen.safeAreaInsets.top, 24)
            frame = NSRect(
                x: screen.frame.midX - panelWidth / 2.0,
                y: screen.frame.maxY - notchTop - defaultHeight - 2,
                width: panelWidth,
                height: defaultHeight
            )
        } else {
            frame = NSRect(x: 0, y: 0, width: panelWidth, height: defaultHeight)
        }

        let p = StatusPillPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        p.sharingType = appState.stealthOnScreenShare ? .none : .readOnly
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isReleasedWhenClosed = false

        let host = NSHostingView(
            rootView: SkydiveStatusWidgetView(
                appState: appState,
                visibility: visibilityState,
                guideController: GuideModeController.shared
            )
        )
        host.frame = NSRect(origin: .zero, size: frame.size)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        self.panel = p
        return p
    }
}

// MARK: - Frosted Dark Glass Backdrop

private struct DarkGlassPillBackdrop: NSViewRepresentable {
    var cornerRadius: CGFloat = 20
    var isActive: Bool = true

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.appearance = NSAppearance(named: .darkAqua)
        v.blendingMode = .behindWindow
        v.state = isActive ? .active : .inactive
        v.wantsLayer = true
        v.layer?.cornerRadius = cornerRadius
        v.layer?.masksToBounds = true
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.state = isActive ? .active : .inactive
        nsView.layer?.cornerRadius = cornerRadius
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSVisualEffectView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
}

/// Isolated ~20 Hz voice-reactive orb observing ONLY `VoiceMeterState.shared` so audio-level updates
/// redraw strictly the orb while `phase == .listening` (never the outer pill or SettingsView).
private struct VoiceReactiveOrbView: View {
    let phase: JarvisPhase
    let isRecording: Bool
    let isActive: Bool
    @ObservedObject private var voiceMeter = VoiceMeterState.shared

    @State private var orbitAngle: Double = 0
    @State private var breatheScale: CGFloat = 1.0
    @State private var isOrbitRunning: Bool = false

    private var isListening: Bool { phase == .listening }
    private var audioLevel: CGFloat { isListening ? CGFloat(voiceMeter.level) : 0 }

    private var orbColors: (outer: Color, core: Color, rim: Color) {
        if isRecording {
            return (
                Color(red: 1.0, green: 0.36, blue: 0.38),
                Color(red: 0.90, green: 0.16, blue: 0.22),
                Color(red: 1.0, green: 0.80, blue: 0.82)
            )
        }
        switch phase {
        case .listening:
            return (
                Color(red: 0.36, green: 0.78, blue: 1.0),
                Color(red: 0.16, green: 0.56, blue: 0.98),
                Color(red: 0.78, green: 0.94, blue: 1.0)
            )
        case .thinking:
            return (
                Color(red: 0.48, green: 0.70, blue: 1.0),
                Color(red: 0.34, green: 0.52, blue: 0.98),
                Color(red: 0.84, green: 0.90, blue: 1.0)
            )
        case .acting:
            return (
                Color(red: 0.34, green: 0.76, blue: 1.0),
                Color(red: 0.14, green: 0.54, blue: 0.98),
                Color(red: 0.80, green: 0.95, blue: 1.0)
            )
        case .confirming:
            return (
                Color(red: 1.0, green: 0.72, blue: 0.32),
                Color(red: 0.95, green: 0.52, blue: 0.14),
                Color(red: 1.0, green: 0.92, blue: 0.76)
            )
        default:
            return (
                Color(red: 0.40, green: 0.76, blue: 1.0),
                Color(red: 0.20, green: 0.55, blue: 0.96),
                Color(red: 0.82, green: 0.94, blue: 1.0)
            )
        }
    }

    private var baseGlowOpacity: Double {
        if isRecording { return 0.48 }
        switch phase {
        case .listening: return 0.42
        case .thinking: return 0.46
        case .acting: return 0.38
        case .confirming: return 0.50
        default: return 0.34
        }
    }

    private var phaseScaleMultiplier: CGFloat {
        if isRecording { return 1.03 }
        switch phase {
        case .listening: return 1.02
        case .thinking: return 1.04
        case .acting: return 1.0
        case .confirming: return 1.03
        default: return 1.0
        }
    }

    var body: some View {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let glowOpacity = min(0.82, baseGlowOpacity + Double(audioLevel) * 0.32)
        let petalOffset: CGFloat = 6.5 + (reduceMotion ? 0 : audioLevel * 2.2)
        let phaseReactiveBoost: CGFloat = reduceMotion ? 1.0 : (phaseScaleMultiplier + audioLevel * 0.05)

        ZStack {
            Circle()
                .fill(orbColors.outer.opacity(glowOpacity))
                .frame(width: 48, height: 48)
                .blur(radius: 8)
                .animation(.easeInOut(duration: 0.30), value: phase)
                .animation(.easeInOut(duration: 0.30), value: isRecording)
                .animation(.easeOut(duration: 0.08), value: audioLevel)

            ZStack {
                ZStack {
                    ForEach(0..<5, id: \.self) { i in
                        let rad = Double(i) * (360.0 / 5.0) * .pi / 180.0
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [orbColors.rim.opacity(0.92), orbColors.outer.opacity(0.88), orbColors.core.opacity(0.75)],
                                    center: .center,
                                    startRadius: 2,
                                    endRadius: 17
                                )
                            )
                            .frame(width: 24, height: 24)
                            .offset(x: CGFloat(cos(rad)) * petalOffset, y: CGFloat(sin(rad)) * petalOffset)
                    }
                }
                .animation(.easeInOut(duration: 0.30), value: phase)
                .animation(.easeInOut(duration: 0.30), value: isRecording)
                .animation(.easeOut(duration: 0.08), value: petalOffset)
                .rotationEffect(.degrees(orbitAngle))

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [orbColors.rim.opacity(0.95), orbColors.outer.opacity(0.92), orbColors.core],
                            center: .topLeading,
                            startRadius: 3,
                            endRadius: 22
                        )
                    )
                    .frame(width: 30, height: 30)
                    .animation(.easeInOut(duration: 0.30), value: phase)
                    .animation(.easeInOut(duration: 0.30), value: isRecording)
            }
            .scaleEffect(breatheScale)
            .scaleEffect(phaseReactiveBoost)
            .animation(.easeInOut(duration: 0.32), value: phase)
            .animation(.easeOut(duration: 0.08), value: audioLevel)
            .shadow(color: orbColors.core.opacity(0.35 + Double(audioLevel) * 0.20), radius: 9, y: 3)

            OrbPointerEmblem(isListening: isListening, level: audioLevel)
                .frame(width: 14, height: 14)
                .shadow(color: Color.white.opacity(0.45), radius: 2, y: 0.5)
        }
        .frame(width: 48, height: 42)
        .onAppear {
            syncOrbit(active: isActive)
        }
        .onChange(of: isActive) { _, active in
            syncOrbit(active: active)
        }
    }

    private func syncOrbit(active: Bool) {
        let shouldRun = active && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard shouldRun != isOrbitRunning else { return }
        isOrbitRunning = shouldRun
        if shouldRun {
            var resetTx = Transaction(animation: nil)
            resetTx.disablesAnimations = true
            withTransaction(resetTx) {
                orbitAngle = 0
                breatheScale = 1.0
            }
            withAnimation(.linear(duration: 9.0).repeatForever(autoreverses: false)) {
                orbitAngle = 360
            }
            withAnimation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true)) {
                breatheScale = 1.06
            }
        } else {
            var stopTx = Transaction(animation: nil)
            stopTx.disablesAnimations = true
            withTransaction(stopTx) {
                orbitAngle = 0
                breatheScale = 1.0
            }
        }
    }
}

/// 1.5 pt bottom hairline progress bar that pauses cleanly at 0% CPU when hovered or hidden.
private struct DrainingHairlineBar: View {
    let startedAt: Date?
    let duration: Double
    let isPaused: Bool
    let color: Color

    @State private var frozenFraction: CGFloat? = nil

    private func fraction(at now: Date) -> CGFloat {
        guard let startedAt, duration > 0 else { return 0 }
        let elapsed = now.timeIntervalSince(startedAt)
        let rem = 1.0 - (elapsed / duration)
        return CGFloat(min(1.0, max(0.0, rem)))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused || startedAt == nil)) { context in
            let f = isPaused ? (frozenFraction ?? fraction(at: context.date)) : fraction(at: context.date)
            GeometryReader { geo in
                Rectangle()
                    .fill(color)
                    .frame(width: geo.size.width * f, height: 1.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: 1.5)
        .allowsHitTesting(false)
        .onChange(of: isPaused) { _, paused in
            frozenFraction = paused ? fraction(at: Date()) : nil
        }
        .onChange(of: startedAt) { _, _ in
            if isPaused {
                frozenFraction = fraction(at: Date())
            }
        }
    }
}

// MARK: - Skydive-Inspired Organic Orb + Narrating Dark Pill + Mini-PiP + Confirm + Undo

private struct SkydiveStatusWidgetView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var visibility: StatusPillVisibilityState
    @ObservedObject var guideController: GuideModeController
    @State private var isHoveringStop: Bool = false
    @State private var confirmArmedAt: Date? = nil
    @State private var confirmReady: Bool = false

    private var isUndoChipOnly: Bool {
        appState.canUndoLastTask
            && appState.phase == .sleeping
            && appState.pendingConfirmation == nil
            && !appState.isScreenRecording
            && (appState.screenRecordingCountdown ?? 0) == 0
            && !guideController.isActive
    }

    private var statusTitle: String {
        StatusPillController.resolvedStatusTitle(
            phase: appState.phase,
            liveStatusText: appState.liveStatusText,
            isScreenRecording: appState.isScreenRecording,
            recordingCountdown: appState.screenRecordingCountdown,
            isGuideActive: guideController.isActive,
            guideProgressLabel: guideController.stepProgressLabel
        )
    }

    private func isConfirmationCooldownElapsed() -> Bool {
        guard let armedAt = confirmArmedAt else { return false }
        let now = Date()
        if let gateStarted = SafetyGate.shared.confirmationStartedAt,
           now.timeIntervalSince(gateStarted) < 0.30 {
            return false
        }
        return now.timeIntervalSince(armedAt) >= 0.30
    }

    var body: some View {
        let isRecording = appState.isScreenRecording || (appState.screenRecordingCountdown ?? 0) > 0
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        VStack(spacing: 3) {
            if isUndoChipOnly {
                undoChip
            } else {
                // 1. Luminous Organic Frosted-Blue Orb with crisp voice-reactive / pointer emblem inside
                VoiceReactiveOrbView(
                    phase: appState.phase,
                    isRecording: isRecording,
                    isActive: visibility.isVisible && !isUndoChipOnly
                )

                // 2. Frosted dark narrating single-line pill, Guide Mode bar, or Confirm popover
                if let pending = appState.pendingConfirmation {
                    confirmPill(pending)
                } else if guideController.isActive && appState.phase == .sleeping {
                    guideModePill
                } else {
                    statusPill
                }

                // 3. C13: Clickable Background Browser Mini-PiP tucked cleanly beneath the pill
                if appState.pendingConfirmation == nil,
                   let thumbData = appState.backgroundPiPThumbnail,
                   let nsImage = NSImage(data: thumbData) {
                    backgroundPiPCard(image: nsImage, title: appState.backgroundPiPTabTitle, tabID: appState.backgroundPiPTabID)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .opacity(visibility.isPresented ? 1.0 : 0.0)
        .scaleEffect(visibility.isPresented ? 1.0 : 0.88, anchor: .top)
        .offset(y: visibility.isPresented ? 0 : -12)
        .animation(
            reduceMotion
                ? nil
                : (visibility.isPresented
                   ? .spring(response: 0.28, dampingFraction: 0.82)
                   : .easeOut(duration: 0.16)),
            value: visibility.isPresented
        )
        .task(id: appState.pendingConfirmation) {
            guard appState.pendingConfirmation != nil else {
                confirmArmedAt = nil
                confirmReady = false
                return
            }
            confirmArmedAt = Date()
            confirmReady = false
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            confirmReady = true
        }
    }

    private var statusPill: some View {
        let isRecActive = appState.isScreenRecording || (appState.screenRecordingCountdown ?? 0) > 0
        let canSteer = (appState.phase == .thinking || appState.phase == .acting)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                if isRecActive {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.30, blue: 0.30))
                        .frame(width: 7, height: 7)
                }

                Text(statusTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: statusTitle)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if appState.phase == .thinking || appState.phase == .acting {
                    NotchCommandBarController.shared.show()
                }
            }
            .help(canSteer ? "Click to steer Benson" : "")

            Button {
                if isRecActive && !JarvisOrchestrator.shared.hasRunningTask {
                    Task { await ScreenRecorderEngine.shared.stopRecording() }
                } else {
                    JarvisOrchestrator.shared.emergencyStop(reason: "Stopped via status pill.")
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(isHoveringStop ? Color.white : Color.white.opacity(0.94))
                        .frame(width: 19, height: 19)
                    RoundedRectangle(cornerRadius: 2.0, style: .continuous)
                        .fill(Color(red: 0.08, green: 0.09, blue: 0.12))
                        .frame(width: 7, height: 7)
                }
                // 28×28 hit target per HIG Accessibility (macOS default); visual stays 19 pt.
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in isHoveringStop = hovering }
            .accessibilityLabel(isRecActive ? "Stop screen recording" : "Stop Benson immediately")
            .help(isRecActive ? "Stop screen recording" : "Stop Benson immediately")
        }
        .padding(.leading, 11)
        .padding(.trailing, 5.5)
        .padding(.vertical, 4.5)
        .background {
            // Real Liquid Glass on macOS 26+ (adapts to Light/Dark, Reduce Transparency,
            // Increase Contrast, and the system glass-transparency slider); painted
            // frosted-dark fallback on macOS 14–25. HIG "Materials"/"Adopting Liquid Glass".
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(BensonGlass.tintedRegular, in: Capsule())
                    .overlay {
                        if appState.steeringNotedFlash {
                            Capsule()
                                .strokeBorder(Color(red: 0.30, green: 0.86, blue: 0.54).opacity(0.85), lineWidth: 1.15)
                                .animation(.easeInOut(duration: 0.2), value: appState.steeringNotedFlash)
                        }
                    }
            } else {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                    .overlay(
                        Capsule()
                            .fill(BensonGlass.darkTint.opacity(BensonGlass.legacyScrimOpacity))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                appState.steeringNotedFlash
                                    ? Color(red: 0.30, green: 0.86, blue: 0.54).opacity(0.85)
                                    : Color.white.opacity(0.12),
                                lineWidth: appState.steeringNotedFlash ? 1.15 : 0.8
                            )
                            .animation(.easeInOut(duration: 0.2), value: appState.steeringNotedFlash)
                    )
            }
        }
        .shadow(color: Color.black.opacity(0.28), radius: 12, y: 4)
        .frame(maxWidth: 240)
    }

    private var guideModePill: some View {
        HStack(spacing: 8) {
            Text("Step \(guideController.stepProgressLabel)")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(red: 0.39, green: 0.70, blue: 1.0))

            Button {
                guideController.advanceStep()
            } label: {
                Text("Next")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                guideController.stop(completed: false)
            } label: {
                Text("Done")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.86))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(BensonGlass.tintedRegular, in: Capsule())
            } else {
                ZStack {
                    DarkGlassPillBackdrop(cornerRadius: 18, isActive: visibility.isVisible)
                    Capsule()
                        .fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.88))
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                }
            }
        }
        .shadow(color: Color.black.opacity(0.28), radius: 14, y: 5)
    }

    private var undoChip: some View {
        Button {
            JarvisOrchestrator.shared.undoLastTask()
        } label: {
            HStack(spacing: 6) {
                Text("↩ Undo")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                if !appState.lastTaskUndoSummary.isEmpty {
                    Text("·")
                        .foregroundStyle(Color.white.opacity(0.45))
                    Text(appState.lastTaskUndoSummary)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background {
                if #available(macOS 26.0, *) {
                    Color.clear
                        .glassEffect(BensonGlass.tintedRegular, in: Capsule())
                } else {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .environment(\.colorScheme, .dark)
                        .overlay(
                            Capsule()
                                .fill(BensonGlass.darkTint.opacity(BensonGlass.legacyScrimOpacity))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                        )
                }
            }
            .overlay(alignment: .bottom) {
                DrainingHairlineBar(
                    startedAt: appState.undoChipStartedAt,
                    duration: appState.undoChipDuration,
                    isPaused: appState.isUndoHoverPaused || !visibility.isVisible,
                    color: Color.white.opacity(0.55)
                )
            }
            .clipShape(Capsule())
            .shadow(color: Color.black.opacity(0.28), radius: 12, y: 4)
            .frame(maxWidth: 280)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            appState.setUndoHoverPaused(hovering)
        }
        .help("Rewind Benson's last reversible actions")
    }

    private func backgroundPiPCard(image: NSImage, title: String, tabID: String?) -> some View {
        Button {
            if let tabID {
                let port = AppState.shared.cdpPort
                Task {
                    await SystemToolsEngine.shared.cdpFocusTab(port: port, tabID: tabID)
                }
            }
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color(red: 0.36, green: 0.88, blue: 0.54))
                        .frame(width: 6, height: 6)
                    Text(title.isEmpty ? "Background Tab" : title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.6))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black)

                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 192, height: 100)
                    .clipped()
            }
            .frame(width: 192)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
            )
            .shadow(color: Color.black.opacity(0.34), radius: 14, y: 6)
        }
        .buttonStyle(.plain)
        .help("Click to focus background browser tab")
    }

    private func confirmPill(_ pending: PendingConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            confirmHeader(pending)

            commandPreviewBox(pending)

            Rectangle()
                .fill(Color.white.opacity(0.09))
                .frame(height: 0.7)

            confirmActionButtons(pending)

            if appState.requireVoiceConfirmation {
                Text("Or say \"confirm\" or \"cancel\"")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.42))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.top, -5)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 344)
        .background {
            confirmCardBackground()
        }
        .overlay(alignment: .bottom) {
            DrainingHairlineBar(
                startedAt: SafetyGate.shared.confirmationStartedAt ?? confirmArmedAt,
                duration: SafetyGate.confirmationTimeoutSeconds,
                isPaused: !visibility.isVisible,
                color: Color(red: 1.0, green: 0.74, blue: 0.30).opacity(0.85)
            )
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: Color.black.opacity(0.44), radius: 24, y: 10)
        // Accessibility: this is the app's safety-critical surface, so it must be visible to
        // VoiceOver (the panel itself is non-activating) and announced when it appears.
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityLabel("Confirmation required. \(pending.summary)")
        .onAppear {
            Self.postVoiceOverAnnouncement("Benson needs confirmation: \(pending.summary)")
        }
        .onChange(of: pending.summary) { _, newValue in
            Self.postVoiceOverAnnouncement("Benson needs confirmation: \(newValue)")
        }
    }

    /// Asks VoiceOver to speak `message` via the public AppKit announcement API
    /// (`NSAccessibilityAnnouncementRequestedNotification`, macOS 10.7+). The confirmation
    /// card lives in a non-activating panel, so a spoken announcement is the only way an
    /// assistive user learns a destructive action is awaiting them.
    private static func postVoiceOverAnnouncement(_ message: String) {
        NSAccessibility.post(
            element: NSApp,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSNumber(value: NSAccessibilityPriorityLevel.high.rawValue)
            ]
        )
    }

    /// Shield badge + summary/reason header of the confirmation card.
    @ViewBuilder
    private func confirmHeader(_ pending: PendingConfirmation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color(red: 1.0, green: 0.74, blue: 0.30).opacity(0.16))
                    .frame(width: 28, height: 28)
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.36))
            }
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2.5) {
                Text(pending.summary)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if !pending.reason.isEmpty {
                    Text(pending.reason)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.68))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// Monospaced preview of the command awaiting confirmation.
    @ViewBuilder
    private func commandPreviewBox(_ pending: PendingConfirmation) -> some View {
        if !pending.commandPreview.isEmpty {
            Text(pending.commandPreview)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.86))
                .lineLimit(2)
                .truncationMode(.tail)
                .accessibilityLabel("Command to run: \(pending.commandPreview)")
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.7)
                        )
                )
        }
    }

    /// Cancel / This-session / Confirm triage row, extracted so the compiler type-checks
    /// it independently of the (large) confirm-card expression.
    @ViewBuilder
    private func confirmActionButtons(_ pending: PendingConfirmation) -> some View {
        HStack(spacing: 6) {
            Button {
                SafetyGate.shared.resolveConfirmation(approved: false)
            } label: {
                Text("Cancel")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(Color.white.opacity(0.09), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel and do not run")

            Spacer(minLength: 4)

            if pending.allowSessionRemember {
                Button {
                    guard confirmReady && isConfirmationCooldownElapsed() else { return }
                    SafetyGate.shared.resolveConfirmation(approved: true, allowSession: true)
                } label: {
                    Text("This session")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.90))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.08))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7)
                                )
                        )
                }
                .buttonStyle(.plain)
                .opacity(confirmReady ? 1.0 : 0.70)
                .animation(.easeOut(duration: 0.12), value: confirmReady)
                .help("Allow this action for the rest of the session")
                .accessibilityLabel("Approve for the rest of this session")
            }

            Button {
                guard confirmReady && isConfirmationCooldownElapsed() else { return }
                SafetyGate.shared.resolveConfirmation(approved: true)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                    Text("Confirm")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(Color(red: 0.06, green: 0.07, blue: 0.09))
                .padding(.horizontal, 13)
                .padding(.vertical, 5.5)
                .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .opacity(confirmReady ? 1.0 : 0.70)
            .animation(.easeOut(duration: 0.12), value: confirmReady)
            .accessibilityLabel("Confirm and run now")
        }
    }

    /// Real Liquid Glass card background on macOS 26+; the painted frosted-dark stack
    /// (hudWindow backdrop + gradient + hairline stroke) below that, unchanged.
    @ViewBuilder
    private func confirmCardBackground() -> some View {
        if #available(macOS 26.0, *) {
            Color.clear
                .glassEffect(BensonGlass.tintedRegular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        } else {
            ZStack {
                DarkGlassPillBackdrop(cornerRadius: 20, isActive: visibility.isVisible)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.09, green: 0.10, blue: 0.13).opacity(0.94),
                                Color(red: 0.05, green: 0.06, blue: 0.08).opacity(0.96)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.22),
                                Color.white.opacity(0.08)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
            }
        }
    }
}

private struct OrbPointerEmblem: View {
    let isListening: Bool
    var level: CGFloat = 0

    var body: some View {
        if isListening {
            HStack(spacing: 2.0) {
                ForEach(0..<3, id: \.self) { idx in
                    let weight: CGFloat = (idx == 1) ? 1.0 : 0.65
                    let baseH: CGFloat = (idx == 1) ? 6.0 : 4.0
                    let h = min(13.0, baseH + level * 9.0 * weight)
                    Capsule()
                        .fill(Color(red: 0.08, green: 0.14, blue: 0.24))
                        .frame(width: 2.3, height: h)
                }
            }
            .animation(
                NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.08),
                value: level
            )
        } else {
            // Sleek tilted Skydive-style pointer triangle inside the luminous blue orb
            Path { p in
                p.move(to: CGPoint(x: 2.5, y: 1.8))
                p.addLine(to: CGPoint(x: 13.4, y: 6.4))
                p.addLine(to: CGPoint(x: 8.6, y: 8.5))
                p.addLine(to: CGPoint(x: 6.2, y: 13.4))
                p.closeSubpath()
            }
            .fill(Color(red: 0.08, green: 0.16, blue: 0.28))
        }
    }
}
