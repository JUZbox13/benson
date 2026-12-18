import AppKit
import Combine
import SwiftUI

/// Borderless key-capable NSPanel that ignores AppKit's menu-bar frame clamping so it sits
/// pixel-flush against the MacBook notch at the very top center of the screen.
private final class KeyableNotchPanel: NSPanel {
    var onEscapePressed: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }
}

/// Pure-black Dynamic Island Notch Command Bar (`Option + Space`):
/// - Drops seamlessly from the MacBook webcam notch for silent public typing (0 extra RAM, 100% accuracy)
/// - Saves and restores the previously focused app on submit so Jarvis ALWAYS observes your real target window
/// - Also includes a 1-click mic button to jump straight into hands-free voice mode
@MainActor
public final class NotchCommandBarController: NSObject, NSWindowDelegate {
    public static let shared = NotchCommandBarController()

    /// Strictly above `StatusPillController` (`statusBar + 1`) so the Notch Command Bar is never occluded.
    public nonisolated static var panelWindowLevel: NSWindow.Level {
        NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
    }

    private var panel: KeyableNotchPanel?
    private var previousApp: NSRunningApplication?
    private let viewModel = NotchBarViewModel()
    private var commandHistory: [String] = []
    private var historyIndex: Int?
    private var draftBeforeHistory: String = ""
    private var toggleToken: UInt64 = 0
    private var isTargetVisible: Bool = false
    private var presentTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private static let maxHistoryCount = 30

    private override init() {
        super.init()
    }

    public var isVisible: Bool {
        isTargetVisible && (panel?.isVisible ?? false)
    }

    /// C16b: Persist the last 30 commands across both voice and typed turns in memory for `↑`/`↓` recall.
    public func recordCommandHistory(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if commandHistory.last != trimmed {
            commandHistory.append(trimmed)
            if commandHistory.count > Self.maxHistoryCount {
                commandHistory.removeFirst(commandHistory.count - Self.maxHistoryCount)
            }
        }
    }

    public func navigateHistoryUp() {
        guard !commandHistory.isEmpty else { return }
        if let idx = historyIndex {
            let nextIdx = max(0, idx - 1)
            historyIndex = nextIdx
            viewModel.inputText = commandHistory[nextIdx]
        } else {
            draftBeforeHistory = viewModel.inputText
            let lastIdx = commandHistory.count - 1
            historyIndex = lastIdx
            viewModel.inputText = commandHistory[lastIdx]
        }
    }

    public func navigateHistoryDown() {
        guard let idx = historyIndex else { return }
        if idx + 1 < commandHistory.count {
            let nextIdx = idx + 1
            historyIndex = nextIdx
            viewModel.inputText = commandHistory[nextIdx]
        } else {
            historyIndex = nil
            viewModel.inputText = draftBeforeHistory
        }
    }

    public func toggle() {
        if isVisible {
            hide(restoreFocus: true)
        } else {
            show()
        }
    }

    public func show(preferredPreviousApp: NSRunningApplication? = nil) {
        // Remember whatever app the user was working in BEFORE stealing focus to type.
        if let preferredPreviousApp {
            previousApp = preferredPreviousApp
        } else if let front = NSWorkspace.shared.frontmostApplication,
                  front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = front
        }

        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLoc) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }

        let notchTop = screen.safeAreaInsets.top
        let width: CGFloat = 456
        let height: CGFloat = (notchTop > 0 ? notchTop + 56 : 58)
        let originX = screen.frame.midX - width / 2.0
        let originY = screen.frame.maxY - height
        let frame = NSRect(x: originX, y: originY, width: width, height: height)

        let p: KeyableNotchPanel
        if let existing = panel {
            p = existing
            p.setFrame(frame, display: true)
        } else {
            p = KeyableNotchPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = Self.panelWindowLevel
            p.sharingType = .none // Keep silent public Notch Bar hidden from Zoom/Meet/Discord screen shares!
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
            p.isReleasedWhenClosed = false
            p.delegate = self
            p.onEscapePressed = { [weak self] in
                self?.hide(restoreFocus: true)
            }

            let view = NotchCommandBarView(
                viewModel: viewModel,
                onSubmit: { [weak self] cmd in
                    self?.submitCommand(cmd)
                },
                onVoiceTap: { [weak self] in
                    self?.switchToVoice()
                },
                onDismiss: { [weak self] in
                    self?.hide(restoreFocus: true)
                },
                onHistoryUp: { [weak self] in
                    self?.navigateHistoryUp()
                },
                onHistoryDown: { [weak self] in
                    self?.navigateHistoryDown()
                }
            )
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: frame.size)
            host.autoresizingMask = [.width, .height]
            p.contentView = host
            self.panel = p
        }

        toggleToken &+= 1
        let token = toggleToken
        hideTask?.cancel()
        hideTask = nil
        presentTask?.cancel()
        presentTask = nil
        isTargetVisible = true

        let wasAlreadyVisible = p.isVisible
        p.ignoresMouseEvents = false
        viewModel.notchHeight = notchTop
        viewModel.isSteeringMode = JarvisOrchestrator.shared.hasRunningTask
        viewModel.inputText = ""
        historyIndex = nil
        draftBeforeHistory = ""
        viewModel.focusTrigger += 1

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion || wasAlreadyVisible {
            viewModel.isExpanded = true
            NSApp.activate(ignoringOtherApps: true)
            p.makeKeyAndOrderFront(nil)
        } else {
            var snap = Transaction(animation: nil)
            snap.disablesAnimations = true
            withTransaction(snap) {
                viewModel.isExpanded = false
            }
            NSApp.activate(ignoringOtherApps: true)
            p.makeKeyAndOrderFront(nil)
            presentTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 16_000_000)
                guard !Task.isCancelled, let self, self.toggleToken == token, self.isTargetVisible else { return }
                self.presentTask = nil
                self.viewModel.isExpanded = true
            }
        }
    }

    private func restoreFocus(to app: NSRunningApplication?) {
        guard let app, !app.isTerminated else { return }
        NSApp.yieldActivation(to: app)
        _ = app.activate(options: [])
    }

    public func hide(restoreFocus: Bool = false) {
        let wasTargetVisible = isTargetVisible
        if !wasTargetVisible && hideTask != nil {
            if restoreFocus {
                self.restoreFocus(to: previousApp)
            }
            return
        }
        isTargetVisible = false
        toggleToken &+= 1
        let token = toggleToken
        presentTask?.cancel()
        presentTask = nil
        hideTask?.cancel()
        hideTask = nil

        guard let p = panel, p.isVisible else {
            viewModel.isExpanded = false
            if restoreFocus {
                self.restoreFocus(to: previousApp)
            }
            return
        }

        if restoreFocus {
            self.restoreFocus(to: previousApp)
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || !wasTargetVisible {
            viewModel.isExpanded = false
            p.ignoresMouseEvents = false
            p.orderOut(nil)
            return
        }

        p.ignoresMouseEvents = true
        viewModel.isExpanded = false
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 140_000_000)
            guard !Task.isCancelled, let self, self.toggleToken == token else { return }
            self.hideTask = nil
            p.orderOut(nil)
            p.ignoresMouseEvents = false
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard isTargetVisible else { return }
        hide(restoreFocus: false)
    }

    private func submitCommand(_ raw: String) {
        let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prev = previousApp
        let wasSteering = JarvisOrchestrator.shared.hasRunningTask
        hide(restoreFocus: false)
        guard !cmd.isEmpty else {
            restoreFocus(to: prev)
            return
        }

        recordCommandHistory(cmd)
        // Restore the user's real frontmost app BEFORE running/steering Jarvis so AX & window capture hit the right target.
        restoreFocus(to: prev)
        if wasSteering {
            JarvisOrchestrator.shared.injectSteeringNote(cmd)
        } else {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 90_000_000)
                JarvisOrchestrator.shared.handleUserCommand(cmd)
            }
        }
    }

    private func switchToVoice() {
        let prev = previousApp
        hide(restoreFocus: false)
        restoreFocus(to: prev)
        WakeAndSTTManager.shared.triggerManualListen()
    }
}

@MainActor
private final class NotchBarViewModel: ObservableObject {
    @Published var inputText: String = ""
    @Published var notchHeight: CGFloat = 0
    @Published var focusTrigger: Int = 0
    @Published var isSteeringMode: Bool = false
    @Published var isExpanded: Bool = false
}

private struct NotchCommandBarView: View {
    @ObservedObject var viewModel: NotchBarViewModel
    let onSubmit: (String) -> Void
    let onVoiceTap: () -> Void
    let onDismiss: () -> Void
    let onHistoryUp: () -> Void
    let onHistoryDown: () -> Void

    @FocusState private var isFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.notchHeight > 0 {
                Color.clear.frame(height: viewModel.notchHeight + 2)
            } else {
                Color.clear.frame(height: 6)
            }

            HStack(spacing: 10) {
                Image(systemName: viewModel.isSteeringMode ? "arrow.triangle.turn.up.right.diamond.fill" : "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(
                        viewModel.isSteeringMode
                            ? Color(red: 0.36, green: 0.88, blue: 0.54)
                            : Color(red: 0.35, green: 0.78, blue: 1.0)
                    )

                TextField(viewModel.isSteeringMode ? "Steer Benson…" : "Ask Benson anything…", text: $viewModel.inputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.white)
                    .focused($isFieldFocused)
                    .onSubmit {
                        onSubmit(viewModel.inputText)
                    }
                    .onKeyPress(.upArrow) {
                        onHistoryUp()
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        onHistoryDown()
                        return .handled
                    }

                Button(action: onVoiceTap) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.68))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Switch to voice listening")

                Button {
                    onSubmit(viewModel.inputText)
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 28, height: 28)
                        .background(
                            viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? Color.white.opacity(0.32)
                                : Color.white,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            // Real Liquid Glass on macOS 26+ (tinted near-black to keep the white foreground
            // legible and the notch-flush identity); painted-black fallback on macOS 14–25.
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(
                        BensonGlass.tintedRegular,
                        in: UnevenRoundedRectangle(
                            topLeadingRadius: 0,
                            bottomLeadingRadius: 20,
                            bottomTrailingRadius: 20,
                            topTrailingRadius: 0,
                            style: .continuous
                        )
                    )
            } else {
                UnevenRoundedRectangle(
                    topLeadingRadius: 0,
                    bottomLeadingRadius: 20,
                    bottomTrailingRadius: 20,
                    topTrailingRadius: 0,
                    style: .continuous
                )
                .fill(Color.black)
                .overlay(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 0,
                        bottomLeadingRadius: 20,
                        bottomTrailingRadius: 20,
                        topTrailingRadius: 0,
                        style: .continuous
                    )
                    .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75)
                )
            }
        }
        .task(id: viewModel.focusTrigger) {
            try? await Task.sleep(nanoseconds: 35_000_000)
            isFieldFocused = true
        }
        .scaleEffect(
            x: viewModel.isExpanded ? 1.0 : 0.90,
            y: viewModel.isExpanded ? 1.0 : 0.72,
            anchor: .top
        )
        .opacity(viewModel.isExpanded ? 1.0 : 0.0)
        .offset(y: viewModel.isExpanded ? 0 : -10)
        .animation(
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                ? nil
                : (viewModel.isExpanded
                   ? .spring(response: 0.26, dampingFraction: 0.84)
                   : .easeOut(duration: 0.14)),
            value: viewModel.isExpanded
        )
        .onExitCommand {
            onDismiss()
        }
    }
}
