import AppKit
import Combine
import CoreGraphics
import Foundation

/// C10 — Interactive "Guide Me" HUD Mode Controller:
/// - Lights up Step `1/N` on `HUDOverlayController` (pulsing organic ring, arrow, and badge `1/N · <label>`)
/// - Observes user clicks via `InputInjector.onUserClickObserved` and local `dHash` transitions ($0)
///   to check off each step and automatically advance to Step 2, 3…
/// - Exposes compact `Next` / `Done` controls for `StatusPillController`.
@MainActor
public final class GuideModeController: ObservableObject {
    public static let shared = GuideModeController()

    public struct StepItem: Identifiable, Sendable, Equatable {
        public let id: UUID
        /// Global macOS top-left screen coordinates.
        public let rect: CGRect
        public let label: String

        public var center: CGPoint {
            CGPoint(x: rect.midX, y: rect.midY)
        }

        public init(id: UUID = UUID(), rect: CGRect, label: String) {
            self.id = id
            self.rect = rect
            self.label = label
        }
    }

    @Published public private(set) var activeSteps: [StepItem] = []
    @Published public private(set) var currentStepIndex: Int = 0

    private var dHashMonitorTask: Task<Void, Never>?
    private var lastAdvanceAt: CFAbsoluteTime = 0

    public var isActive: Bool {
        !activeSteps.isEmpty && currentStepIndex < activeSteps.count
    }

    public var currentStep: StepItem? {
        guard isActive else { return nil }
        return activeSteps[currentStepIndex]
    }

    public var stepProgressLabel: String {
        guard isActive else { return "" }
        return "\(currentStepIndex + 1)/\(activeSteps.count)"
    }

    private init() {}

    public func start(steps: [StepItem]) {
        guard !steps.isEmpty else {
            stop()
            return
        }
        dHashMonitorTask?.cancel()
        activeSteps = steps
        currentStepIndex = 0
        lastAdvanceAt = CFAbsoluteTimeGetCurrent()
        SoundCuePlayer.shared.play(.wake)
        AppState.shared.appendLog("Guide Mode started (\(steps.count) step\(steps.count == 1 ? "" : "s"))")
        StatusPillController.shared.syncNow(appState: AppState.shared)
        startLocalTransitionWatch()
    }

    public func advanceStep() {
        guard isActive else { return }
        lastAdvanceAt = CFAbsoluteTimeGetCurrent()
        if currentStepIndex + 1 < activeSteps.count {
            currentStepIndex += 1
            SoundCuePlayer.shared.play(.noted)
            StatusPillController.shared.syncNow(appState: AppState.shared)
            startLocalTransitionWatch()
        } else {
            stop(completed: true)
        }
    }

    public func stop(completed: Bool = false) {
        dHashMonitorTask?.cancel()
        dHashMonitorTask = nil
        let wasActive = !activeSteps.isEmpty
        activeSteps = []
        currentStepIndex = 0
        StatusPillController.shared.syncNow(appState: AppState.shared)
        if wasActive {
            SoundCuePlayer.shared.play(completed ? .done : .abort)
            if completed {
                AppState.shared.showReply("All guide steps complete.", autoHideAfter: 2.8)
            }
        }
    }

    /// Called by `InputInjector.shared.onUserClickObserved` whenever the user clicks anywhere on screen.
    public func handleUserClick(at globalPoint: CGPoint) {
        guard let step = currentStep else { return }
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastAdvanceAt) > 0.35 else { return }

        // Generous hit tolerance around the guided target box so natural human clicks auto-advance!
        let expanded = step.rect.insetBy(dx: -36, dy: -36)
        if expanded.contains(globalPoint) {
            advanceStep()
        }
    }

    private func startLocalTransitionWatch() {
        dHashMonitorTask?.cancel()
        let baselineHash = ScreenVisionEngine.shared.currentRingHash()
        let watchedIndex = currentStepIndex
        guard baselineHash != 0 else { return }

        dHashMonitorTask = Task { @MainActor [weak self] in
            var significantChangeTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled, let self, self.isActive, self.currentStepIndex == watchedIndex else { return }
                let nowHash = ScreenVisionEngine.shared.currentRingHash()
                guard nowHash != 0 else { continue }
                let dist = (nowHash ^ baselineHash).nonzeroBitCount
                // Major screen/window transition (e.g. sheet/modal/menu opened after user acted via keyboard)
                if dist >= 14 {
                    significantChangeTicks += 1
                    if significantChangeTicks >= 2 && (CFAbsoluteTimeGetCurrent() - self.lastAdvanceAt) > 1.2 {
                        self.advanceStep()
                        return
                    }
                } else {
                    significantChangeTicks = 0
                }
            }
        }
    }
}
