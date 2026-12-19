import AppKit
import Combine
import SwiftUI

public extension Notification.Name {
    static let bensonSettingsPopoverClosed = Notification.Name("com.kenveroworks.benson.settingsPopoverClosed")
    static let bensonOpenSettingsPopover = Notification.Name("com.kenveroworks.benson.openSettingsPopover")
}

@MainActor
public final class JarvisAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var cancellables: Set<AnyCancellable> = []
    private var memTimer: Task<Void, Never>?
    private var appBeforePopover: NSRunningApplication?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let state = AppState.shared

        setupMenuBarAndPopover()
        HUDOverlayController.shared.start(appState: state)
        HUDOverlayController.shared.onReplyHoverChanged = { paused in
            AppState.shared.setReplyHoverPaused(paused)
        }
        StatusPillController.shared.start(appState: state)

        WakeAndSTTManager.shared.onCommandReady = { command, fromOpenSession in
            JarvisOrchestrator.shared.handleUserCommand(command, fromOpenSession: fromOpenSession)
        }
        WakeAndSTTManager.shared.onSteeringNote = { note, fromOpenSession in
            JarvisOrchestrator.shared.injectSteeringNote(note, fromOpenSession: fromOpenSession)
        }
        WakeAndSTTManager.shared.onSpeculativeTarget = { target in
            JarvisOrchestrator.shared.handleSpeculativeTarget(target)
        }
        WakeAndSTTManager.shared.onSpeculativeDraftReady = { draft, fromOpenSession in
            JarvisOrchestrator.shared.startSpeculativeDraft(draft, fromOpenSession: fromOpenSession)
        }
        WakeAndSTTManager.shared.onSpeculativeDraftCancelled = {
            JarvisOrchestrator.shared.cancelSpeculativeDraft()
        }
        WakeAndSTTManager.shared.onSpeechOnset = {
            JarvisOrchestrator.shared.prewarmActiveProvider()
        }
        WakeAndSTTManager.shared.onPerceptionWarmup = { partialCommand in
            JarvisOrchestrator.shared.warmTurn1Perception(partialCommand: partialCommand)
        }
        WakeAndSTTManager.shared.onLiveDictationStart = { targetBox in
            JarvisOrchestrator.shared.startLiveDictation(targetBox: targetBox)
        }
        WakeAndSTTManager.shared.onLiveDictationDelta = { delta in
            JarvisOrchestrator.shared.appendLiveDictationDelta(delta)
        }
        WakeAndSTTManager.shared.onLiveDictationEnd = {
            JarvisOrchestrator.shared.finishLiveDictation()
        }
        WakeAndSTTManager.shared.onLiveScroll = { step in
            JarvisOrchestrator.shared.performLiveScroll(step)
        }
        WakeAndSTTManager.shared.onEmergencyStop = {
            JarvisOrchestrator.shared.emergencyStop(reason: "Voice STOP received.")
        }
        WakeAndSTTManager.shared.onSleepListening = {
            JarvisOrchestrator.shared.sleepListening()
        }
        WakeAndSTTManager.shared.onConfirmationDecision = { approved in
            SafetyGate.shared.resolveConfirmation(approved: approved)
        }
        WakeAndSTTManager.shared.onSmartDictationReady = { cleaned in
            JarvisOrchestrator.shared.handleSmartDictation(cleaned)
        }
        WakeAndSTTManager.shared.onListeningVoiceLevel = { level in
            VoiceMeterState.shared.update(level)
        }

        Self.wireHardwareCallbacks()
        InputInjector.shared.updateHotkeys(
            notch: state.notchBarHotkey,
            abort: state.abortHotkey,
            pushToTalk: state.pushToTalkTrigger
        )
        InputInjector.shared.startHardwareMonitor()
        SileroVADController.shared.setEnabled(state.useSileroVAD)
        SmartTurnController.shared.setEnabled(state.useSmartTurn)

        SpeakerVerifierController.shared.onStateChanged = {
            let verifier = SpeakerVerifierController.shared
            let appState = AppState.shared
            appState.isSpeakerModelInstalled = verifier.isModelInstalled
            appState.isSpeakerEnrolled = verifier.isEnrolled
            appState.isSpeakerDownloading = verifier.isDownloading
            appState.speakerStatusNote = verifier.statusNote
        }
        SpeakerVerifierController.shared.setEnabled(state.useSpeakerVerification)

        SpeechEnhancerController.shared.onStateChanged = {
            let enhancer = SpeechEnhancerController.shared
            let appState = AppState.shared
            appState.isEnhancerModelInstalled = enhancer.isModelInstalled
            appState.isEnhancerDownloading = enhancer.isDownloading
            appState.enhancerStatusNote = enhancer.statusNote
        }
        SpeechEnhancerController.shared.setEnabled(state.useSpeechEnhancement)

        OpenAIClient.shared.useFastMode = state.useOpenAIFastMode
        OpenAIClient.shared.useWebSocketMode = state.useOpenAIWebSocket

        Task {
            // Skips Speech Recognition prompt when Earlybird is on disk (.earlybird/.parakeet)
            // and starts listening once required audio permissions are granted.
            _ = await WakeAndSTTManager.shared.requestPermissions()
            state.permissions.accessibility = AccessibilityEngine.shared.isTrusted(prompt: false)
            state.permissions.screenRecording = ScreenVisionEngine.shared.hasScreenRecordingPermission()
            state.refreshMemoryUsage()

            let needsSetup = Self.needsSetup(
                providerChoice: state.providerChoice,
                hasAnthropicKey: state.hasAnthropicKey,
                hasOpenAIKey: state.hasOpenAIKey,
                hasCustomKey: state.hasCustomKey,
                hasOpenRouterKey: state.hasOpenRouterKey,
                hasGeminiKey: state.hasGeminiKey,
                hasChatGPTPlan: state.chatGPTSignedIn && state.chatGPTPlanEnabled,
                customBaseURL: state.customBaseURL,
                customModelID: state.customModelID,
                hasAccessibility: state.permissions.accessibility,
                hasScreenRecording: state.permissions.screenRecording
            )
            let needsVoicePack = OnboardingWindowController.needsVoicePack(
                sttMode: state.sttMode,
                isParakeetInstalled: state.isParakeetInstalled,
                isSileroVADInstalled: state.isSileroVADInstalled
            )
            if let startStep = OnboardingWindowController.autoPresentStep(
                hasCompletedOnboarding: state.hasCompletedOnboarding,
                needsSetup: needsSetup,
                needsVoicePack: needsVoicePack
            ) {
                try? await Task.sleep(nanoseconds: 250_000_000)
                OnboardingWindowController.shared.show(startStep: startStep)
            } else {
                if !state.hasCompletedOnboarding && !needsSetup && !needsVoicePack {
                    state.hasCompletedOnboarding = true
                }
                if needsSetup {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    self.showPopover()
                }
            }
        }

        state.$phase
            .combineLatest(state.$isWakeListeningEnabled, state.$isSessionAwake, state.$activeWatcherSummary)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _, _ in
                self?.refreshMenuBarAppearance()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .bensonOpenSettingsPopover)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.openSettingsFromExternal()
            }
            .store(in: &cancellables)

        // Run lightweight 2 FPS SCStream ring buffer while awake, dynamically boosting to 12 FPS strictly during `.acting` / settle,
        // plus opt-in C9 RAM-only System Audio Ear (purged immediately on sleep or toggle-off!).
        state.$isSessionAwake
            .combineLatest(state.$enablePrivacyShield, state.$excludedPrivacyApps)
            .combineLatest(state.$enableSystemAudioEar, state.$systemAudioBufferSeconds)
            .receive(on: RunLoop.main)
            .sink { combined, audioEar, audioSecs in
                let (isAwake, privacyOn, _) = combined
                if !audioEar {
                    ScreenVisionEngine.shared.purgeSystemAudioBuffer()
                }
                if isAwake {
                    let excluded = privacyOn ? AppState.shared.excludedAppNameSet() : Set<String>()
                    ScreenVisionEngine.shared.startLiveBuffer(
                        privacyShieldEnabled: privacyOn,
                        excludedAppNames: excluded,
                        captureSystemAudio: audioEar,
                        audioBufferSeconds: audioSecs
                    )
                } else {
                    ScreenVisionEngine.shared.stopLiveBuffer()
                }
            }
            .store(in: &cancellables)

        // C1: Live CoreML Silero VAD enable/disable toggle (graceful automatic fallback to local RMS VAD)
        state.$useSileroVAD
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { enabled in
                SileroVADController.shared.setEnabled(enabled)
            }
            .store(in: &cancellables)

        // Opt-in CoreML Smart Turn v3.2 prosodic end-of-turn detector (off by default)
        state.$useSmartTurn
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { enabled in
                SmartTurnController.shared.setEnabled(enabled)
            }
            .store(in: &cancellables)

        // Opt-in CoreML wespeaker_v2 speaker verification (macOS 15+, off by default)
        state.$useSpeakerVerification
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { enabled in
                SpeakerVerifierController.shared.setEnabled(enabled)
            }
            .store(in: &cancellables)

        // Opt-in CoreML LocalVQE acoustic echo cancellation (macOS 14.2+, off by default)
        state.$useSpeechEnhancement
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { enabled in
                SpeechEnhancerController.shared.setEnabled(enabled)
            }
            .store(in: &cancellables)

        // Opt-in OpenAI Responses API Fast Mode (service_tier: fast)
        state.$useOpenAIFastMode
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { enabled in
                OpenAIClient.shared.useFastMode = enabled
            }
            .store(in: &cancellables)

        // Opt-in OpenAI Responses API persistent WebSocket mode (off by default; auto-falls back to REST)
        state.$useOpenAIWebSocket
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { enabled in
                OpenAIClient.shared.useWebSocketMode = enabled
                if !enabled {
                    OpenAIClient.shared.resetWebSocketSession()
                }
            }
            .store(in: &cancellables)

        // C8 + C17b: Live configurable hotkeys & Push-to-Talk trigger
        state.$notchBarHotkey
            .combineLatest(state.$abortHotkey, state.$pushToTalkTrigger)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { notch, abort, ptt in
                InputInjector.shared.updateHotkeys(notch: notch, abort: abort, pushToTalk: ptt)
            }
            .store(in: &cancellables)

        state.$phase
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { phase in
                ScreenVisionEngine.shared.setActingHighFPS(phase == .acting)
                let isListening = (phase == .listening)
                WakeAndSTTManager.shared.setListeningMeterActive(isListening)
                if !isListening {
                    VoiceMeterState.shared.update(0)
                }
            }
            .store(in: &cancellables)

        // Auto-load local Parakeet Ultra onto Apple Neural Engine on wake (for Parakeet & Hybrid Earlybird modes)
        // and unload completely on 60s sleep (~45 MB idle RAM).
        state.$isSessionAwake
            .combineLatest(state.$sttMode)
            .receive(on: RunLoop.main)
            .sink { isAwake, mode in
                if isAwake && (mode == .parakeet || mode == .earlybird) {
                    ParakeetLocalSTT.shared.warmLoadIfInstalled()
                } else {
                    ParakeetLocalSTT.shared.unloadFromMemory()
                }
            }
            .store(in: &cancellables)

        // Live-switch Earlybird-29M streaming engine when user changes Transcription mode in Settings.
        state.$sttMode
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { mode in
                if !mode.usesEarlybirdTriggerWhenAvailable {
                    EarlybirdLocalSTT.shared.unloadFromMemory()
                }
                WakeAndSTTManager.shared.syncSTTMode()
            }
            .store(in: &cancellables)

        state.$parakeetModelChoice
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { choice in
                ParakeetLocalSTT.shared.selectModelChoice(choice)
            }
            .store(in: &cancellables)

        // Auto-clear HUD annotations when the user switches away from or quits the annotated app.
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                AppState.shared.handleWorkspaceAppChanged(activePID: pid)
            }
            .store(in: &cancellables)
        wsCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                AppState.shared.handleWorkspaceAppChanged(terminatedPID: pid)
            }
            .store(in: &cancellables)

        // Passive, read-only once-per-launch check for a newer GitHub release (no telemetry or auto-install).
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard self != nil else { return }
            if let latest = await UpdateChecker.checkForUpdate() {
                AppState.shared.availableUpdateTag = latest
            }
        }

        // macOS window restoration re-opens the SwiftUI `Settings` scene window at launch whenever
        // the app was last terminated with it visible (the saved state is keyed by bundle ID, so it
        // survives rebuilds and reinstalls, and force-quits preserve it indefinitely). Benson's
        // settings window is on-demand only (⌘, / quick menu), so dismiss any restored instance —
        // restoration can complete slightly after didFinishLaunching, hence the second sweep.
        Task { @MainActor [weak self] in
            guard self != nil else { return }
            Self.dismissRestoredSettingsWindow()
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            Self.dismissRestoredSettingsWindow()
        }
    }

    /// Closes the SwiftUI Settings-scene window if macOS window restoration re-opened it at launch.
    /// The system tags every `Settings` scene window with this identifier (and the same
    /// frame-autosave name — visible as the `NSWindow Frame com_apple_SwiftUI_Settings_window`
    /// prefs key), so either match identifies it.
    static func dismissRestoredSettingsWindow() {
        let settingsWindowID = "com_apple_SwiftUI_Settings_window"
        for window in NSApp.windows
        where window.identifier?.rawValue == settingsWindowID || window.frameAutosaveName == settingsWindowID {
            window.isRestorable = false
            window.close()
        }
    }

    private func currentPopoverCGFrame() -> CGRect? {
        guard let win = popover?.contentViewController?.view.window,
              let primaryH = NSScreen.screens.first?.frame.height else {
            return nil
        }
        let f = win.frame
        return CGRect(x: f.origin.x, y: primaryH - f.origin.y - f.height, width: f.width, height: f.height)
    }

    public func popoverWillShow(_ notification: Notification) {
        PopoverMetricsState.shared.setPopoverVisible(true, cgFrame: currentPopoverCGFrame())
        AppState.shared.refreshMemoryUsage()
        memTimer?.cancel()
        memTimer = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { break }
                AppState.shared.refreshMemoryUsage()
            }
        }
    }

    public func popoverDidShow(_ notification: Notification) {
        PopoverMetricsState.shared.setPopoverVisible(true, cgFrame: currentPopoverCGFrame())
    }

    /// Pure check for whether the setup popover should open automatically on launch.
    /// Localhost custom endpoints (e.g. Ollama, LM Studio, MLX) with a non-empty model ID do not require an API key.
    public nonisolated static func needsSetup(
        providerChoice: LLMProviderChoice,
        hasAnthropicKey: Bool,
        hasOpenAIKey: Bool,
        hasCustomKey: Bool,
        hasOpenRouterKey: Bool = false,
        hasGeminiKey: Bool = false,
        hasChatGPTPlan: Bool = false,
        customBaseURL: String,
        customModelID: String,
        hasAccessibility: Bool,
        hasScreenRecording: Bool
    ) -> Bool {
        let hasLocalCustomEndpoint: Bool = {
            guard providerChoice == .custom,
                  !customModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let endpoint = CustomOpenAIClient.resolvedEndpointURL(from: customBaseURL) else {
                return false
            }
            return CustomOpenAIClient.isLocalEndpoint(endpoint)
        }()
        let hasConfiguredProvider: Bool
        switch providerChoice {
        case .openRouter: hasConfiguredProvider = hasOpenRouterKey
        case .gemini: hasConfiguredProvider = hasGeminiKey
        case .chatGPT: hasConfiguredProvider = hasChatGPTPlan
        default: hasConfiguredProvider = hasAnthropicKey || hasOpenAIKey || hasCustomKey || hasLocalCustomEndpoint
        }
        return !hasConfiguredProvider || !hasAccessibility || !hasScreenRecording
    }

    public func popoverDidClose(_ notification: Notification) {
        memTimer?.cancel()
        memTimer = nil
        PopoverMetricsState.shared.setPopoverVisible(false, cgFrame: nil)
        NotificationCenter.default.post(name: .bensonSettingsPopoverClosed, object: nil)
    }

    private nonisolated static func wireHardwareCallbacks() {
        InputInjector.shared.onDoubleEscapeAbort = {
            Task { @MainActor in
                NotchCommandBarController.shared.hide(restoreFocus: false)
                JarvisOrchestrator.shared.emergencyStop(reason: "Stopped via keyboard.")
            }
        }
        InputInjector.shared.onManualWakeHotkey = {
            Task { @MainActor in
                NotchCommandBarController.shared.toggle()
            }
        }
        InputInjector.shared.onHumanMouseOverride = {
            Task { @MainActor in
                JarvisOrchestrator.shared.emergencyStop(reason: "Paused — you moved the mouse.")
            }
        }
        InputInjector.shared.onCursorGlideFrame = { pt in
            Task { @MainActor in
                AppState.shared.moveAgentCursor(to: pt, clicked: false, autoHideAfter: 0.7)
            }
        }
        InputInjector.shared.onPushToTalkDown = {
            Task { @MainActor in
                WakeAndSTTManager.shared.beginPushToTalkCapture()
            }
        }
        InputInjector.shared.onPushToTalkUp = {
            Task { @MainActor in
                WakeAndSTTManager.shared.endPushToTalkCapture()
            }
        }
        InputInjector.shared.onUserClickObserved = { pt in
            Task { @MainActor in
                GuideModeController.shared.handleUserClick(at: pt)
            }
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPopover()
        return true
    }

    // MARK: - Direct Menu-Bar Popover (No Intermediate Gray Menu)

    private func setupMenuBarAndPopover() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.isVisible = true
        if let button = item.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        self.statusItem = item

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        let rootView = SettingsView(
            appState: AppState.shared,
            onOpenNotchBar: { [weak self] in
                let prior = self?.appBeforePopover
                self?.closePopover()
                NotchCommandBarController.shared.show(preferredPreviousApp: prior)
            },
            onRerunSetup: { [weak self] in
                self?.closePopover()
                OnboardingWindowController.shared.show(startStep: 0)
            },
            onQuit: { [weak self] in
                self?.quitApp()
            }
        )
        let host = NSHostingController(rootView: rootView)
        pop.contentViewController = host
        pop.contentSize = NSSize(width: 444, height: 600)
        self.popover = pop
        PopoverMetricsState.shared.onRequestCloseSettingsPopover = { [weak self] in
            self?.closePopoverAndYieldFocus()
        }
        PopoverMetricsState.shared.onRequestOpenSettingsPopover = { [weak self] in
            self?.openSettingsFromExternal()
        }

        refreshMenuBarAppearance()
    }

    private func refreshMenuBarAppearance() {
        guard let button = statusItem?.button else { return }
        let state = AppState.shared
        let symbolName: String
        switch state.phase {
        case .sleeping:
            if state.activeWatcherSummary != nil {
                symbolName = "eye.circle.fill"
            } else if !state.isWakeListeningEnabled {
                symbolName = "waveform.slash"
            } else {
                symbolName = state.isSessionAwake ? "waveform.circle.fill" : "waveform.circle"
            }
        case .listening: symbolName = "mic.circle.fill"
        case .thinking: symbolName = "sparkles"
        case .acting: symbolName = "cursorarrow.click.2"
        case .confirming: symbolName = "exclamationmark.triangle.fill"
        case .error: symbolName = "xmark.circle.fill"
        }
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Benson") {
            img.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
        }
        button.title = " Benson"
        button.toolTip = state.activeWatcherSummary
    }

    @objc private func handleStatusBarClick(_ sender: AnyObject?) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            showQuickContextMenu()
            return
        }
        togglePopover()
    }

    private func togglePopover() {
        if let popover, popover.isShown {
            closePopover()
        } else {
            showPopover()
        }
    }

    /// Opens the menu-bar Settings popover programmatically (e.g. from a reply-card "Add Key" button).
    public func openSettingsFromExternal() {
        showPopover()
    }

    private func showPopover() {
        guard let button = statusItem?.button, let popover else { return }
        if !popover.isShown {
            let front = NSWorkspace.shared.frontmostApplication
            if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
                appBeforePopover = front
            }
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if let win = popover.contentViewController?.view.window {
                win.makeKey()
                win.makeFirstResponder(nil)
            }
            // AppKit's popover key-view loop can auto-focus the first TextField on the next runloop tick;
            // clear it so no input box is pre-selected when opening the menu.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000)
                self?.popover?.contentViewController?.view.window?.makeFirstResponder(nil)
            }
        }
    }

    private func closePopover() {
        popover?.performClose(nil)
    }

    private func closePopoverAndYieldFocus() {
        popover?.performClose(nil)
        PopoverMetricsState.shared.setPopoverVisible(false, cgFrame: nil)
        NSApp.deactivate()
    }

    private func showQuickContextMenu() {
        guard let button = statusItem?.button else { return }
        closePopover()
        let menu = NSMenu()

        // Shortcuts live in the standard key-equivalent column (HIG "Menus"), not in titles.
        let barItem = NSMenuItem(title: "Notch Command Bar", action: #selector(menuNotchBar), keyEquivalent: " ")
        barItem.keyEquivalentModifierMask = [.option]
        barItem.target = self
        menu.addItem(barItem)

        let stopItem = NSMenuItem(title: "Stop (or press Esc twice)", action: #selector(menuEmergencyStop), keyEquivalent: "\u{1B}")
        stopItem.keyEquivalentModifierMask = [.option]
        stopItem.target = self
        menu.addItem(stopItem)

        let newSessItem = NSMenuItem(title: "New Session", action: #selector(menuNewSession), keyEquivalent: "")
        newSessItem.target = self
        menu.addItem(newSessItem)

        if AppState.shared.activeWatcherSummary != nil {
            let cancelWatcherItem = NSMenuItem(title: "Cancel Watcher", action: #selector(menuCancelWatcher), keyEquivalent: "")
            cancelWatcherItem.target = self
            menu.addItem(cancelWatcherItem)
        }

        if AppState.shared.lastReplyText != nil {
            menu.addItem(.separator())
            let showLastItem = NSMenuItem(title: "Show Last Reply", action: #selector(menuShowLastReply), keyEquivalent: "")
            showLastItem.target = self
            menu.addItem(showLastItem)

            let copyLastItem = NSMenuItem(title: "Copy Last Reply", action: #selector(menuCopyLastReply), keyEquivalent: "")
            copyLastItem.target = self
            menu.addItem(copyLastItem)
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let quitItem = NSMenuItem(title: "Quit Benson", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
    }

    /// Opens the standard SwiftUI Settings window (the `Settings` scene in `JarvisApp`),
    /// per the macOS convention of a real settings window distinct from the quick-status popover.
    @objc private func menuOpenSettings() {
        NSApp.activate(ignoringOtherApps: true)
        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }

    @objc private func menuNotchBar() {
        NotchCommandBarController.shared.show()
    }

    @objc private func menuEmergencyStop() {
        JarvisOrchestrator.shared.emergencyStop()
    }

    @objc private func menuNewSession() {
        JarvisOrchestrator.shared.clearSession(showConfirmation: true)
    }

    @objc private func menuCancelWatcher() {
        LocalWatcherManager.shared.cancelAll()
    }

    @objc private func menuShowLastReply() {
        AppState.shared.recallLastReply()
    }

    @objc private func menuCopyLastReply() {
        guard let text = AppState.shared.lastReplyText, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        _ = NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func menuQuit() {
        quitApp()
    }

    private func quitApp() {
        memTimer?.cancel()
        memTimer = nil
        DarianTTSPlayer.shared.stop()
        LocalWatcherManager.shared.cancelAll(silent: true)
        GuideModeController.shared.stop(completed: false)
        SileroVADController.shared.unload()
        SmartTurnController.shared.setEnabled(false)
        SpeakerVerifierController.shared.setEnabled(false)
        SpeechEnhancerController.shared.setEnabled(false)
        OpenAIClient.shared.resetWebSocketSession()
        EarlybirdLocalSTT.shared.unloadFromMemory()
        ParakeetLocalSTT.shared.unloadFromMemory()
        WakeAndSTTManager.shared.setListeningMeterActive(false)
        VoiceMeterState.shared.update(0)
        WakeAndSTTManager.shared.stopListening()
        ScreenVisionEngine.shared.purgeSystemAudioBuffer()
        ScreenVisionEngine.shared.stopLiveBuffer()
        NotchCommandBarController.shared.hide(restoreFocus: false)
        StatusPillController.shared.hide()
        AppState.shared.flushLogsNow()
        if ScreenRecorderEngine.shared.isRecordingOrCountingDown {
            Task { @MainActor in
                await ScreenRecorderEngine.shared.stopRecording(silent: true)
                NSApplication.shared.terminate(nil)
            }
        } else {
            NSApplication.shared.terminate(nil)
        }
    }
}

public struct JarvisApp: App {
    @NSApplicationDelegateAdaptor(JarvisAppDelegate.self) private var delegate

    public init() {}

    public var body: some Scene {
        Settings {
            SettingsView(appState: AppState.shared)
        }
    }
}
