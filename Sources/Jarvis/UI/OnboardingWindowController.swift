import AppKit
import AVFoundation
import Security
import ServiceManagement
import Speech
import SwiftUI

/// Neutral first-run & voice-pack setup window matching macOS Light/Dark appearance automatically.
@MainActor
public final class OnboardingWindowController: NSObject, NSWindowDelegate {
    public static let shared = OnboardingWindowController()

    private var window: NSWindow?

    private override init() {
        super.init()
    }

    /// Returns `true` when required default voice-pack downloads are still missing for the selected STT mode.
    /// Offline modes require both Silero VAD (~2 MB) and Parakeet Ultra (~630 MB); cloud STT only requires Silero VAD.
    public nonisolated static func needsVoicePack(
        sttMode: STTProviderMode,
        isParakeetInstalled: Bool,
        isSileroVADInstalled: Bool
    ) -> Bool {
        switch sttMode {
        case .openAI, .groq:
            return !isSileroVADInstalled
        case .earlybird, .parakeet, .appleLocal:
            return !isParakeetInstalled || !isSileroVADInstalled
        }
    }

    /// Returns the initial onboarding step to auto-present on launch (`0` = Welcome, `3` = Voice Pack),
    /// or `nil` when onboarding should stay hidden.
    public nonisolated static func autoPresentStep(
        hasCompletedOnboarding: Bool,
        needsSetup: Bool,
        needsVoicePack: Bool
    ) -> Int? {
        guard !hasCompletedOnboarding else { return nil }
        if needsSetup { return 0 }
        if needsVoicePack { return 3 }
        return nil
    }

    public func show(startStep: Int = 0) {
        if let existing = window {
            existing.delegate = nil
            existing.close()
            window = nil
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 536),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isOpaque = false
        win.backgroundColor = .clear
        win.isReleasedWhenClosed = false
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.delegate = self

        let rootView = OnboardingRootView(
            appState: AppState.shared,
            initialStep: startStep,
            onClose: { [weak self] in
                self?.close()
            }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(x: 0, y: 0, width: 460, height: 536)
        win.contentView = hosting
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.window = win
    }

    public func close() {
        window?.close()
        window = nil
    }

    public func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

// MARK: - Neutral Apple/OpenAI Palette

private struct OnboardingPalette {
    let isDark: Bool

    var bg: Color { isDark ? Color(white: 0.055) : Color(white: 0.985) }
    var surface: Color { isDark ? Color(white: 0.095) : Color.white }
    var surfaceSelected: Color { isDark ? Color(white: 0.125) : Color.white }
    var fieldBg: Color { isDark ? Color(white: 0.09) : Color.white }

    var border: Color { isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.085) }
    var borderStrong: Color { isDark ? Color.white.opacity(0.26) : Color.black.opacity(0.32) }

    var textPrimary: Color { isDark ? Color.white.opacity(0.95) : Color.black.opacity(0.90) }
    var textSecondary: Color { isDark ? Color.white.opacity(0.55) : Color.black.opacity(0.54) }
    var textTertiary: Color { isDark ? Color.white.opacity(0.36) : Color.black.opacity(0.38) }

    var primaryBg: Color { isDark ? Color.white : Color(white: 0.08) }
    var primaryFg: Color { isDark ? Color.black : Color.white }
    var primaryMutedBg: Color { isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.075) }
    var primaryMutedFg: Color { isDark ? Color.white.opacity(0.84) : Color.black.opacity(0.80) }

    var secondaryBg: Color { isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.05) }
    var secondaryFg: Color { isDark ? Color.white.opacity(0.78) : Color.black.opacity(0.74) }

    var segmentTrack: Color { isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.055) }
    var segmentSelectedBg: Color { isDark ? Color(white: 0.19) : Color.white }
    var segmentSelectedBorder: Color { isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06) }
    var segmentSelectedFg: Color { isDark ? Color.white : Color.black.opacity(0.90) }

    var dotActive: Color { isDark ? Color.white.opacity(0.90) : Color.black.opacity(0.84) }
    var dotInactive: Color { isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.15) }

    var badgeBg: Color { isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.055) }
    var badgeFg: Color { isDark ? Color.white.opacity(0.56) : Color.black.opacity(0.52) }

    var iconTileBg: Color { isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.045) }
    var iconTileFg: Color { isDark ? Color.white.opacity(0.82) : Color.black.opacity(0.76) }

    var cardShadow: Color { isDark ? Color.clear : Color.black.opacity(0.035) }
    var replyCardBg: Color { isDark ? Color(white: 0.105) : Color.white }
    var replyCardShadow: Color { isDark ? Color.black.opacity(0.45) : Color.black.opacity(0.09) }
}

private enum OnboardingProvider: String, CaseIterable, Identifiable {
    case chatGPT = "ChatGPT"
    case gemini = "Gemini"
    case openRouter = "OpenRouter"
    case anthropic = "Anthropic"
    case openAI = "OpenAI"
    case local = "Local"
    var id: String { rawValue }
}

private enum OnboardingCloudSTT: String, CaseIterable, Identifiable {
    case openAI = "OpenAI"
    case groq = "Groq"
    var id: String { rawValue }
}

private enum OnboardingPreviewStage: Equatable {
    case idle, listening, thinking, opening, replied
}

// MARK: - Orb

private struct BensonOnboardingOrb: View {
    var size: CGFloat = 84
    var isComplete: Bool = false
    var isDark: Bool = true

    @State private var orbitAngle: Double = 0
    @State private var breathe: CGFloat = 1.0

    private let outer = Color(red: 0.34, green: 0.72, blue: 1.0)
    private let core = Color(red: 0.14, green: 0.49, blue: 0.96)
    private let rim = Color(red: 0.84, green: 0.94, blue: 1.0)

    var body: some View {
        let scale = size / 84.0
        ZStack {
            Circle()
                .fill(outer.opacity(isDark ? 0.16 : 0.08))
                .frame(width: 90 * scale, height: 90 * scale)
                .blur(radius: 16 * scale)

            ZStack {
                ForEach(0..<5, id: \.self) { i in
                    let angle = Double(i) * 72.0 + orbitAngle
                    let rad = angle * .pi / 180.0
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [rim.opacity(0.90), outer.opacity(0.84), core.opacity(0.74)],
                                center: .center,
                                startRadius: 3 * scale,
                                endRadius: 28 * scale
                            )
                        )
                        .frame(width: 42 * scale, height: 42 * scale)
                        .offset(x: CGFloat(cos(rad)) * 10.5 * scale, y: CGFloat(sin(rad)) * 10.5 * scale)
                }

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [rim.opacity(0.95), outer.opacity(0.92), core],
                            center: .topLeading,
                            startRadius: 4 * scale,
                            endRadius: 38 * scale
                        )
                    )
                    .frame(width: 54 * scale, height: 54 * scale)
            }
            .scaleEffect(breathe)
            .shadow(color: core.opacity(isDark ? 0.30 : 0.22), radius: 14 * scale, y: 5 * scale)

            Image(systemName: isComplete ? "checkmark" : "cursorarrow")
                .font(.system(size: (isComplete ? 22 : 19) * scale, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.96))
                .shadow(color: Color.black.opacity(0.16), radius: 2, y: 1)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: size, height: size)
        .onAppear {
            // Honor Reduce Motion (HIG "Motion"): the perpetual orbit/breathe loop is
            // decorative and must not run when the user prefers reduced motion.
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            withAnimation(.linear(duration: 12.0).repeatForever(autoreverses: false)) {
                orbitAngle = 360
            }
            withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true)) {
                breathe = 1.045
            }
        }
    }
}

// MARK: - Root View

private struct OnboardingRootView: View {
    @ObservedObject var appState: AppState
    let initialStep: Int
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    @State private var step: Int
    @State private var goingForward: Bool = true

    // Step 0 preview
    @State private var previewStage: OnboardingPreviewStage = .idle
    @State private var previewTask: Task<Void, Never>?

    // Step 1 provider / API key
    @State private var provider: OnboardingProvider
    @State private var apiKeyInput: String = ""
    @State private var localHostInput: String
    @State private var localModelInput: String
    @State private var keyError: String? = nil
    @State private var chatGPTBusy = false

    // Step 3 voice pack
    @State private var useCloudSTT: Bool
    @State private var cloudSTT: OnboardingCloudSTT
    @State private var groqKeyInput: String = ""
    @State private var isDownloadingPack: Bool = false
    @State private var downloadFailed: Bool = false
    @State private var downloadError: String? = nil
    @State private var downloadTask: Task<Void, Never>?
    @State private var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @State private var launchAtLoginNote: String? = nil

    init(appState: AppState, initialStep: Int, onClose: @escaping () -> Void) {
        self.appState = appState
        self.initialStep = initialStep
        self.onClose = onClose
        self._step = State(initialValue: initialStep)
        let initialProv: OnboardingProvider = {
            switch appState.providerChoice {
            case .openAI: return .openAI
            case .openRouter: return .openRouter
            case .chatGPT: return .chatGPT
            case .gemini: return .gemini
            case .custom: return .local
            case .anthropic, .auto: return .anthropic
            }
        }()
        self._provider = State(initialValue: initialProv)
        let savedURL = appState.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLocal = CustomOpenAIClient.resolvedEndpointURL(from: savedURL).map(CustomOpenAIClient.isLocalEndpoint) ?? false
        self._localHostInput = State(initialValue: isLocal ? savedURL : "http://localhost:11434/v1")
        let savedModel = appState.customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self._localModelInput = State(initialValue: isLocal && !savedModel.isEmpty ? savedModel : "qwen2.5vl:7b")
        let startsCloud = (appState.sttMode == .openAI || appState.sttMode == .groq)
        self._useCloudSTT = State(initialValue: startsCloud)
        self._cloudSTT = State(initialValue: appState.sttMode == .groq ? .groq : .openAI)
    }

    private var isDark: Bool { colorScheme == .dark }
    private var p: OnboardingPalette { OnboardingPalette(isDark: isDark) }

    private var selectedKeySaved: Bool {
        switch provider {
        case .anthropic: return appState.hasAnthropicKey
        case .openAI: return appState.hasOpenAIKey
        case .openRouter: return appState.hasOpenRouterKey
        case .gemini: return appState.hasGeminiKey
        case .chatGPT: return appState.chatGPTSignedIn && appState.chatGPTPlanEnabled
        case .local:
            let modelOK = !localModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let endpointOK = CustomOpenAIClient.resolvedEndpointURL(from: localHostInput).map(CustomOpenAIClient.isLocalEndpoint) ?? false
            return modelOK && endpointOK
        }
    }

    private var hasKeyOrLocalReady: Bool {
        if selectedKeySaved { return true }
        if provider == .local || provider == .chatGPT { return false }
        return apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).count >= 6
    }

    private var allPermsGranted: Bool {
        appState.permissions.microphone && appState.permissions.accessibility && appState.permissions.screenRecording
    }

    private var requiresParakeet: Bool { !useCloudSTT }

    private var cloudKeyReady: Bool {
        guard useCloudSTT else { return true }
        switch cloudSTT {
        case .openAI: return appState.hasOpenAIKey
        case .groq:
            return appState.hasGroqKey || groqKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).count >= 6
        }
    }

    private var requiredModelsInstalled: Bool {
        let sileroOK = appState.isSileroVADInstalled
        let parakeetOK = !requiresParakeet || appState.isParakeetInstalled
        return sileroOK && parakeetOK
    }

    private func go(to next: Int) {
        previewTask?.cancel()
        previewTask = nil
        previewStage = .idle
        goingForward = next >= step
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Reduce Motion: swap steps without the sliding spring (HIG "Motion").
            step = next
        } else {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.90)) {
                step = next
            }
        }
    }

    private func stepTransition() -> AnyTransition {
        let insertion = AnyTransition.move(edge: goingForward ? .trailing : .leading).combined(with: .opacity)
        let removal = AnyTransition.move(edge: goingForward ? .leading : .trailing).combined(with: .opacity)
        return .asymmetric(insertion: insertion, removal: removal)
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                ZStack {
                    switch step {
                    case 0:
                        welcomeStep.transition(stepTransition())
                    case 1:
                        apiKeyStep.transition(stepTransition())
                    case 2:
                        permissionsStep.transition(stepTransition())
                    case 3:
                        voicePackStep.transition(stepTransition())
                    default:
                        doneStep.transition(stepTransition())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
            .padding(.horizontal, 28)
            .padding(.top, 10)
            .padding(.bottom, 26)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onAppear {
            appState.refreshKeychainStatus()
            appState.isSileroVADInstalled = SileroVADController.isModelCachedOnDisk()
            ParakeetLocalSTT.shared.refreshInstallState()
            refreshPermissions()
        }
        .onDisappear {
            previewTask?.cancel()
            downloadTask?.cancel()
        }
        .task(id: step) {
            guard step == 2 else { return }
            while !Task.isCancelled {
                refreshPermissions()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack {
            Spacer().frame(width: 44)
            Spacer()
            if (1...3).contains(step) && initialStep == 0 {
                HStack(spacing: 7) {
                    ForEach(1...3, id: \.self) { idx in
                        Circle()
                            .fill(idx <= step ? p.dotActive : p.dotInactive)
                            .frame(width: 5.5, height: 5.5)
                    }
                }
                .animation(.easeInOut(duration: 0.22), value: step)
                .transition(.opacity)
            }
            Spacer()
            Spacer().frame(width: 44)
        }
        .frame(height: 24)
    }

    // MARK: - Step 0: Welcome

    private var welcomeStep: some View {
        VStack(spacing: 0) {
            Spacer()

            BensonOnboardingOrb(size: 86, isComplete: false, isDark: isDark)
                .padding(.bottom, 24)

            Text("Meet Benson")
                .font(.system(size: 27, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(p.textPrimary)

            Text("Hands-free voice control for your Mac.\nLocal speech, your own API key.")
                .font(.system(size: 14))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.top, 9)
                .padding(.horizontal, 12)

            ZStack {
                if previewStage != .idle {
                    miniPreviewCard
                        .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
            .frame(height: previewStage == .idle ? 20 : 88)
            .padding(.top, 18)
            .animation(.spring(response: 0.30, dampingFraction: 0.86), value: previewStage)

            Spacer()

            VStack(spacing: 10) {
                Button { go(to: 1) } label: {
                    Text("Get Started")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(p.primaryFg)
                        .frame(maxWidth: .infinity)
                        .frame(height: 41)
                        .background(Capsule().fill(p.primaryBg))
                }
                .buttonStyle(.plain)

                Button { runMiniPreview() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: previewStage == .idle ? "play.fill" : "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                        Text(previewStage == .idle ? "Play preview" : "Replay preview")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(p.textSecondary)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var miniPreviewCard: some View {
        switch previewStage {
        case .idle:
            EmptyView()
        case .listening, .thinking, .opening:
            let label = previewStage == .listening ? "Listening" : (previewStage == .thinking ? "Thinking" : "Opening")
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text(label)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                    ZStack {
                        Circle().fill(Color.white).frame(width: 17, height: 17)
                        RoundedRectangle(cornerRadius: 2).fill(Color.black).frame(width: 6, height: 6)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 5)
                .padding(.vertical, 4.5)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.90))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                )
                .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.16), radius: 10, y: 4)

                Text(previewStage == .listening ? "\"Benson, open YouTube\"" : "Handled locally")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textTertiary)
            }
        case .replied:
            VStack(alignment: .leading, spacing: 3) {
                Text("Benson")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(p.textSecondary)
                Text("Opened YouTube. Replies stream into a small card like this.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.textPrimary)
                    .lineSpacing(2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 310, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(p.replyCardBg)
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
            )
            .shadow(color: p.replyCardShadow, radius: 12, y: 5)
        }
    }

    private func runMiniPreview() {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            previewStage = .listening
            try? await Task.sleep(nanoseconds: 950_000_000)
            guard !Task.isCancelled else { return }
            previewStage = .thinking
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            previewStage = .opening
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            previewStage = .replied
        }
    }

    // MARK: - Step 1: API Key

    private var apiKeyStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHeader(
                title: "Connect a model",
                subtitle: "Tuned best for Claude Haiku 5.5. Local models are experimental."
            )
            .padding(.top, 22)

            HStack(spacing: 3) {
                ForEach(OnboardingProvider.allCases) { item in
                    let selected = provider == item
                    Button {
                        withAnimation(.snappy(duration: 0.20)) {
                            provider = item
                            apiKeyInput = ""
                            keyError = nil
                        }
                    } label: {
                        Text(item.rawValue)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? p.segmentSelectedFg : p.textSecondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .background(
                                Capsule()
                                    .fill(selected ? p.segmentSelectedBg : Color.clear)
                                    .overlay(Capsule().strokeBorder(selected ? p.segmentSelectedBorder : Color.clear, lineWidth: 0.6))
                                    .shadow(color: selected && !isDark ? Color.black.opacity(0.07) : Color.clear, radius: 2, y: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Capsule().fill(p.segmentTrack))
            .padding(.top, 24)

            if provider == .local {
                let isGemini = localHostInput.lowercased().contains("googleapis.com")
                    || localHostInput.lowercased().contains("gemini")
                    || localModelInput.lowercased().contains("gemini")
                VStack(alignment: .leading, spacing: 12) {
                    inputField(label: "Endpoint URL", placeholder: "http://localhost:11434/v1", text: $localHostInput, isSecure: false)
                    inputField(label: "Model ID", placeholder: "qwen2.5vl:7b", text: $localModelInput, isSecure: false)
                    Text(isGemini
                         ? "For Gemini, use the Gemini tab with a Google AI Studio key."
                         : "Experimental. No API key needed for localhost (Ollama, LM Studio, MLX). Smaller local models miss clicks more often than Haiku 5.5.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(isGemini ? Color.orange : p.textTertiary)
                }
                .padding(.top, 20)
            } else if provider == .chatGPT {
                VStack(alignment: .leading, spacing: 10) {
                    if selectedKeySaved {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(Color.green)
                            Text("Signed in as \(appState.chatGPTAccountLabel)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(p.textPrimary)
                            Spacer()
                        }
                        Text("Using ChatGPT plan. Pick a model from the Benson menu.")
                            .font(.system(size: 12))
                            .foregroundStyle(p.textTertiary)
                    } else {
                        Text("Use your ChatGPT plan")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.textPrimary)
                        Text("Sign in with your ChatGPT account and eligible AI requests in Benson use your ChatGPT plan. No API key needed.")
                            .font(.system(size: 12))
                            .foregroundStyle(p.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            onboardingChatGPTSignIn()
                        } label: {
                            Text(chatGPTBusy ? "Waiting for browser…" : "Continue with ChatGPT")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(height: 36)
                                .background(Color.black, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(chatGPTBusy)
                    }
                }
                .padding(.top, 22)
            } else {
                let (placeholder, modelHint) = cloudKeyDetails
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(provider.rawValue) API key")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(p.textSecondary)

                    if selectedKeySaved && apiKeyInput.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(Color.green)
                            Text("Saved in macOS Keychain")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(p.textPrimary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(p.fieldBg)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(p.border, lineWidth: 0.85))
                        )
                    } else {
                        HStack(spacing: 8) {
                            SecureField(placeholder, text: $apiKeyInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(p.textPrimary)
                            if hasKeyOrLocalReady {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 15))
                                    .foregroundStyle(Color.green)
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(p.fieldBg)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(p.border, lineWidth: 0.85))
                        )
                        .shadow(color: p.cardShadow, radius: 1.5, y: 1)
                    }

                    Text(modelHint)
                        .font(.system(size: 12))
                        .foregroundStyle(p.textTertiary)
                        .padding(.top, 2)
                }
                .padding(.top, 22)
            }

            if let err = keyError {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.orange)
                    .padding(.top, 10)
            }

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(p.textTertiary)
                Text("Stored in macOS Keychain. Sent only to your chosen provider.")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textTertiary)
            }
            .padding(.bottom, 16)

            footerNav(
                backStep: 0,
                primaryTitle: hasKeyOrLocalReady ? "Continue" : "Skip for now",
                primaryHighlighted: hasKeyOrLocalReady,
                primaryDisabled: false,
                primaryAction: { commitProviderAndContinue() }
            )
        }
    }

    private var cloudKeyDetails: (String, String) {
        switch provider {
        case .anthropic: return ("sk-ant-api03-...", "Recommended. Benson is tuned for Claude Haiku 5.5.")
        case .openAI: return ("sk-proj-...", "Uses GPT-6 Luna. Benson is tuned best for Claude Haiku 5.5.")
        case .openRouter: return ("sk-or-v1-...", "Uses \(appState.openRouterModelID). Change models from the Benson menu.")
        case .gemini: return ("AIza...", "Free key from aistudio.google.com/apikey. Uses \(appState.geminiModelID); change it from the Benson menu.")
        case .chatGPT, .local: return ("", "")
        }
    }

    private func onboardingChatGPTSignIn() {
        keyError = nil
        chatGPTBusy = true
        Task { @MainActor in
            defer { chatGPTBusy = false }
            do {
                let session = try await ChatGPTAuth.shared.signIn()
                appState.refreshKeychainStatus()
                if session.planUsageEnabled {
                    appState.providerChoice = .chatGPT
                    _ = ChatGPTAuth.consumeFirstPlanWelcome()
                    keyError = nil
                } else {
                    keyError = ChatGPTAuthError.planNotEnabled.localizedDescription
                }
            } catch ChatGPTAuthError.declined {
                keyError = nil
            } catch {
                keyError = error.localizedDescription
            }
        }
    }

    private func commitProviderAndContinue() {
        keyError = nil
        switch provider {
        case .chatGPT:
            if selectedKeySaved { appState.providerChoice = .chatGPT }
        case .gemini:
            let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let status = KeychainStore.saveWithStatus(trimmed, for: .gemini)
                guard status == errSecSuccess else {
                    keyError = KeychainStore.describeError(status)
                    return
                }
                apiKeyInput = ""
                appState.refreshKeychainStatus()
            }
            appState.providerChoice = .gemini
        case .anthropic:
            let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let status = KeychainStore.saveWithStatus(trimmed, for: .anthropic)
                guard status == errSecSuccess else {
                    keyError = KeychainStore.describeError(status)
                    return
                }
                apiKeyInput = ""
                appState.refreshKeychainStatus()
            }
            appState.providerChoice = .anthropic
        case .openAI, .openRouter:
            let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let status = KeychainStore.saveWithStatus(trimmed, for: provider == .openRouter ? .openRouter : .openAI)
                guard status == errSecSuccess else {
                    keyError = KeychainStore.describeError(status)
                    return
                }
                apiKeyInput = ""
                appState.refreshKeychainStatus()
            }
            appState.providerChoice = provider == .openRouter ? .openRouter : .openAI
        case .local:
            let url = localHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = localModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !url.isEmpty {
                appState.customBaseURL = url
            }
            if !model.isEmpty {
                appState.customModelID = model
            }
            if selectedKeySaved {
                appState.providerChoice = .custom
            }
        }
        go(to: 2)
    }

    // MARK: - Step 2: Permissions

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHeader(
                title: "Allow permissions",
                subtitle: "Benson runs locally and uses three macOS permissions."
            )
            .padding(.top, 22)

            VStack(spacing: 10) {
                permissionRow(
                    icon: "mic.fill",
                    title: "Microphone",
                    detail: "Listen for your wake word and voice commands locally",
                    granted: appState.permissions.microphone,
                    onAllow: { requestMicPermission() }
                )
                permissionRow(
                    icon: "hand.point.up.left.fill",
                    title: "Accessibility",
                    detail: "Click, type, scroll, and read UI labels for you",
                    granted: appState.permissions.accessibility,
                    onAllow: { requestAccessibilityPermission() }
                )
                permissionRow(
                    icon: "macwindow",
                    title: "Screen Recording",
                    detail: "View your screen only when a task needs it",
                    granted: appState.permissions.screenRecording,
                    onAllow: { requestScreenPermission() }
                )
            }
            .padding(.top, 24)

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textTertiary)
                Text("Privacy Shield masks password managers, keys, and cards before upload.")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textTertiary)
            }
            .padding(.bottom, 16)

            footerNav(
                backStep: 1,
                primaryTitle: allPermsGranted ? "Continue" : "Continue anyway",
                primaryHighlighted: allPermsGranted,
                primaryDisabled: false,
                primaryAction: { go(to: 3) }
            )
        }
    }

    private func requestMicPermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .denied || status == .restricted {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
            refreshPermissions()
        } else {
            Task { @MainActor in
                _ = await WakeAndSTTManager.shared.requestPermissions()
                refreshPermissions()
            }
        }
    }

    private func requestAccessibilityPermission() {
        _ = AccessibilityEngine.shared.isTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    private func requestScreenPermission() {
        _ = ScreenVisionEngine.shared.requestScreenRecordingPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    private func refreshPermissions() {
        appState.permissions.microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        appState.permissions.speechRecognition = SFSpeechRecognizer.authorizationStatus() == .authorized
        appState.permissions.accessibility = AccessibilityEngine.shared.isTrusted(prompt: false)
        appState.permissions.screenRecording = ScreenVisionEngine.shared.hasScreenRecordingPermission()
        if appState.permissions.accessibility {
            InputInjector.shared.startHardwareMonitor()
        }
        let canEarlybird = EarlybirdLocalSTT.isAvailableOnDisk() && appState.sttMode.usesEarlybirdTriggerWhenAvailable
        if appState.permissions.microphone && (appState.permissions.speechRecognition || canEarlybird)
            && appState.isWakeListeningEnabled && !WakeAndSTTManager.shared.isRunning {
            WakeAndSTTManager.shared.startListening()
        }
    }

    // MARK: - Step 3: Required Voice Pack

    private var voicePackStep: some View {
        let busy = isDownloadingPack || appState.isSileroVADDownloading || (requiresParakeet && appState.isParakeetDownloading)
        let primaryTitle: String = {
            if busy { return "Downloading..." }
            if requiredModelsInstalled { return "Finish Setup" }
            if downloadFailed { return "Retry Download" }
            return useCloudSTT ? "Download & Continue (~2 MB)" : "Download & Continue (~632 MB)"
        }()

        return VStack(alignment: .leading, spacing: 0) {
            stepHeader(
                title: "Download voice pack",
                subtitle: "Required once for accurate speech recognition and noise filtering."
            )
            .padding(.top, 22)

            VStack(spacing: 10) {
                modelRow(
                    title: "Smart Speech Detection (Silero VAD)",
                    detail: "Ignores keyboard clicks and background noise (~2 MB)",
                    installed: appState.isSileroVADInstalled,
                    downloading: appState.isSileroVADDownloading || (isDownloadingPack && !appState.isSileroVADInstalled),
                    failed: downloadFailed && !appState.isSileroVADInstalled
                )

                if requiresParakeet {
                    modelRow(
                        title: appState.parakeetModelChoice.shortName,
                        detail: parakeetDetailLine,
                        installed: appState.isParakeetInstalled,
                        downloading: appState.isParakeetDownloading || (isDownloadingPack && !appState.isParakeetInstalled),
                        failed: downloadFailed && !appState.isParakeetInstalled
                    )
                }
            }
            .padding(.top, 22)

            if useCloudSTT {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 3) {
                        ForEach(OnboardingCloudSTT.allCases) { item in
                            let selected = cloudSTT == item
                            Button {
                                cloudSTT = item
                                downloadError = nil
                            } label: {
                                Text(item.rawValue)
                                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? p.segmentSelectedFg : p.textSecondary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 28)
                                    .background(Capsule().fill(selected ? p.segmentSelectedBg : Color.clear))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Capsule().fill(p.segmentTrack))

                    if cloudSTT == .groq && !appState.hasGroqKey {
                        inputField(label: "Groq API key", placeholder: "gsk_...", text: $groqKeyInput, isSecure: true)
                    } else if cloudSTT == .openAI && !appState.hasOpenAIKey {
                        Text("Add an OpenAI API key in step 1 (or in Settings) to use OpenAI cloud voice.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.orange)
                    }
                }
                .padding(.top, 12)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    useCloudSTT.toggle()
                    downloadFailed = false
                    downloadError = nil
                }
            } label: {
                Text(useCloudSTT ? "Use offline Parakeet voice pack instead ($0)" : "Use cloud transcription instead (OpenAI / Groq)")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(p.textSecondary)
                    .padding(.top, 10)
            }
            .buttonStyle(.plain)
            .disabled(busy)

            if let err = downloadError {
                Text(err)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.orange)
                    .lineLimit(2)
                    .padding(.top, 8)
            }

            if initialStep == 0 {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Launch at login")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(p.textPrimary)
                        Text(launchAtLoginNote ?? "Keep Benson ready in your menu bar")
                            .font(.system(size: 11.5))
                            .foregroundStyle(launchAtLoginNote == nil ? p.textSecondary : Color.orange)
                            .lineLimit(2)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { launchAtLogin },
                        set: { enabled in toggleLaunchAtLogin(enabled) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(p.surface)
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
                )
                .padding(.top, 14)
            }

            Spacer()

            VStack(spacing: 8) {
                footerNav(
                    backStep: initialStep == 0 ? 2 : nil,
                    backDisabled: busy,
                    primaryTitle: primaryTitle,
                    primaryHighlighted: !busy && cloudKeyReady,
                    primaryDisabled: busy || !cloudKeyReady,
                    primaryAction: {
                        if requiredModelsInstalled {
                            completeVoiceSetup(fallbackOffline: false)
                        } else {
                            startVoicePackDownload()
                        }
                    }
                )

                if downloadFailed && !busy && !requiredModelsInstalled {
                    Button {
                        completeVoiceSetup(fallbackOffline: true)
                    } label: {
                        Text("Continue with lighter voice for now")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(p.textTertiary)
                            .frame(height: 24)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var parakeetDetailLine: String {
        if appState.isParakeetInstalled {
            return "Installed. Runs on Apple Neural Engine ($0 offline)."
        }
        let note = appState.parakeetStatusNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty && (appState.isParakeetDownloading || isDownloadingPack) {
            return note
        }
        return "High-accuracy offline transcription (~630 MB once, $0)"
    }

    private func startVoicePackDownload() {
        if useCloudSTT && cloudSTT == .groq && !appState.hasGroqKey {
            let trimmed = groqKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let status = KeychainStore.saveWithStatus(trimmed, for: .groq)
            guard status == errSecSuccess else {
                downloadError = KeychainStore.describeError(status)
                return
            }
            groqKeyInput = ""
            appState.refreshKeychainStatus()
        }

        downloadTask?.cancel()
        downloadFailed = false
        downloadError = nil
        isDownloadingPack = true
        appState.useSileroVAD = true
        if !useCloudSTT {
            appState.sttMode = EarlybirdLocalSTT.isAvailableOnDisk() ? .earlybird : .parakeet
        } else {
            appState.sttMode = cloudSTT == .groq ? .groq : .openAI
        }

        if !appState.isSileroVADInstalled && !appState.isSileroVADDownloading {
            SileroVADController.shared.downloadAndLoad()
        }
        if requiresParakeet && !appState.isParakeetInstalled && !appState.isParakeetDownloading {
            ParakeetLocalSTT.shared.downloadModel()
        }

        downloadTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            while !Task.isCancelled {
                let active = appState.isSileroVADDownloading || (requiresParakeet && appState.isParakeetDownloading)
                if !active { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled else { return }

            appState.isSileroVADInstalled = SileroVADController.isModelCachedOnDisk()
            ParakeetLocalSTT.shared.refreshInstallState()
            isDownloadingPack = false

            if requiredModelsInstalled {
                downloadFailed = false
                downloadError = nil
                completeVoiceSetup(fallbackOffline: false)
            } else {
                downloadFailed = true
                let note = appState.parakeetStatusNote.trimmingCharacters(in: .whitespacesAndNewlines)
                downloadError = note.isEmpty ? "Download did not finish. Check your connection and try again." : note
            }
        }
    }

    private func completeVoiceSetup(fallbackOffline: Bool) {
        if useCloudSTT && cloudSTT == .groq && !appState.hasGroqKey {
            let trimmed = groqKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let status = KeychainStore.saveWithStatus(trimmed, for: .groq)
                guard status == errSecSuccess else {
                    downloadError = KeychainStore.describeError(status)
                    return
                }
                groqKeyInput = ""
                appState.refreshKeychainStatus()
            }
        }
        appState.useSileroVAD = true
        if useCloudSTT {
            appState.sttMode = cloudSTT == .groq ? .groq : .openAI
        } else {
            appState.sttMode = EarlybirdLocalSTT.isAvailableOnDisk() ? .earlybird : .parakeet
        }
        if !fallbackOffline {
            appState.hasCompletedOnboarding = true
            go(to: 4)
        } else {
            appState.hasCompletedOnboarding = true
            onClose()
        }
    }

    private func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            launchAtLoginNote = nil
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            launchAtLoginNote = "Requires running Benson.app (enable in System Settings > Login Items)."
        }
    }

    // MARK: - Step 4: Done

    private var doneStep: some View {
        VStack(spacing: 0) {
            Spacer()

            BensonOnboardingOrb(size: 80, isComplete: true, isDark: isDark)
                .padding(.bottom, 22)

            Text("You're all set")
                .font(.system(size: 25, weight: .semibold))
                .tracking(-0.4)
                .foregroundStyle(p.textPrimary)

            Text("Benson lives in your menu bar.\nTry either of these anytime:")
                .font(.system(size: 13.5))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.top, 8)

            VStack(spacing: 10) {
                tipRow(
                    icon: "waveform",
                    headline: "\"Benson, open YouTube\"",
                    detail: "Say it once, then keep talking naturally"
                )
                tipRow(
                    icon: "command",
                    headline: "Option + Space",
                    detail: "Type silently from the notch anytime"
                )
            }
            .padding(.top, 26)

            Spacer()

            Button(action: onClose) {
                Text("Start Using Benson")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.primaryFg)
                    .frame(maxWidth: .infinity)
                    .frame(height: 41)
                    .background(Capsule().fill(p.primaryBg))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Shared Helpers

    private func stepHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 22, weight: .semibold))
                .tracking(-0.35)
                .foregroundStyle(p.textPrimary)
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)
        }
    }

    private func inputField(label: String, placeholder: String, text: Binding<String>, isSecure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(p.textSecondary)
            Group {
                if isSecure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(p.textPrimary)
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(p.fieldBg)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(p.border, lineWidth: 0.85))
            )
            .shadow(color: p.cardShadow, radius: 1.5, y: 1)
        }
    }

    private func permissionRow(icon: String, title: String, detail: String, granted: Bool, onAllow: @escaping () -> Void) -> some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(p.iconTileBg)
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(p.iconTileFg)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(p.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.green)
            } else {
                Button(action: onAllow) {
                    Text("Allow")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(p.secondaryFg)
                        .frame(width: 56, height: 27)
                        .background(
                            Capsule()
                                .fill(p.secondaryBg)
                                .overlay(Capsule().strokeBorder(p.border, lineWidth: 0.6))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
        .shadow(color: p.cardShadow, radius: 2, y: 1)
    }

    private func modelRow(title: String, detail: String, installed: Bool, downloading: Bool, failed: Bool) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(p.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if installed {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.green)
            } else if downloading {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 20, height: 20)
            } else if failed {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.orange)
            } else {
                Text("Required")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(p.badgeFg)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(p.badgeBg))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
        .shadow(color: p.cardShadow, radius: 2, y: 1)
    }

    private func tipRow(icon: String, headline: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(p.iconTileFg)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(p.iconTileBg))
            VStack(alignment: .leading, spacing: 1.5) {
                Text(headline)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
        .shadow(color: p.cardShadow, radius: 1.5, y: 1)
    }

    private func footerNav(
        backStep: Int?,
        backDisabled: Bool = false,
        primaryTitle: String,
        primaryHighlighted: Bool,
        primaryDisabled: Bool,
        primaryAction: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            if let backStep {
                Button { go(to: backStep) } label: {
                    Text("Back")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(p.secondaryFg)
                        .frame(width: 82, height: 40)
                        .background(
                            Capsule()
                                .fill(p.secondaryBg)
                                .overlay(Capsule().strokeBorder(p.border, lineWidth: 0.7))
                        )
                }
                .buttonStyle(.plain)
                .disabled(backDisabled)
                .opacity(backDisabled ? 0.55 : 1.0)
            }

            Button(action: primaryAction) {
                Text(primaryTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(primaryHighlighted ? p.primaryFg : p.primaryMutedFg)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(Capsule().fill(primaryHighlighted ? p.primaryBg : p.primaryMutedBg))
            }
            .buttonStyle(.plain)
            .disabled(primaryDisabled)
            .opacity(primaryDisabled ? 0.65 : 1.0)
        }
    }
}
