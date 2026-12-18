import Foundation
import Security
import XCTest
@testable import JarvisCore

final class Tier2Tests: XCTestCase {

    private func fetchMCPToolNames() async throws -> [String] {
        let reqData = try XCTUnwrap(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#.data(using: .utf8))
        let rawResp = await JarvisMCPServer.handleJSONRPCRequest(reqData)
        let respData = try XCTUnwrap(rawResp)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: respData) as? [String: Any])
        let result = try XCTUnwrap(obj["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        return tools.compactMap { $0["name"] as? String }
    }

    private func callMCPTool(
        id: Int,
        name: String,
        argumentsJSON: String = "{}"
    ) async throws -> (isError: Bool, text: String) {
        let payload = #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(name)","arguments":\#(argumentsJSON)}}"#
        let reqData = try XCTUnwrap(payload.data(using: .utf8))
        let rawResp = await JarvisMCPServer.handleJSONRPCRequest(reqData)
        let respData = try XCTUnwrap(rawResp)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: respData) as? [String: Any])
        let result = try XCTUnwrap(obj["result"] as? [String: Any])
        let isError = (result["isError"] as? Bool) ?? false
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        let text = content.first?["text"] as? String ?? ""
        return (isError, text)
    }

    func testMCPToolsListAdvertisesBensonNamesOnly() async throws {
        let names = try await fetchMCPToolNames()
        let expected: Set<String> = [
            "benson_desktop_context",
            "benson_screenshot",
            "benson_click",
            "benson_type",
            "benson_hotkey",
            "benson_scroll",
            "benson_open_app",
            "benson_open_url",
            "benson_web_search",
            "benson_fetch_url"
        ]
        XCTAssertEqual(names.count, 10)
        XCTAssertEqual(Set(names), expected)
        XCTAssertTrue(names.allSatisfy { !$0.hasPrefix("jarvis_") })
    }

    func testMCPToolsCallAcceptsBensonAndLegacyJarvisAliases() async throws {
        let validationCases: [(suffix: String, expectedFragment: String)] = [
            ("click", "Provide `ax_id`"),
            ("type", "Missing `text`"),
            ("hotkey", "Missing `keys` or `key`"),
            ("open_app", "Missing `app`"),
            ("open_url", "Missing `url`"),
            ("web_search", "Missing `query`"),
            ("fetch_url", "Missing `url`")
        ]

        var nextID = 10
        for (suffix, fragment) in validationCases {
            for prefix in ["benson_", "jarvis_"] {
                let tool = prefix + suffix
                let res = try await callMCPTool(id: nextID, name: tool)
                nextID += 1
                XCTAssertTrue(res.isError, "Expected validation error for \(tool)")
                XCTAssertTrue(res.text.contains(fragment), "Expected '\(fragment)' for \(tool), got '\(res.text)'")
            }
        }

        // SafetyGate blocks use Benson branding for both primary and legacy alias names.
        for tool in ["benson_open_app", "jarvis_open_app"] {
            let res = try await callMCPTool(id: nextID, name: tool, argumentsJSON: #"{"app":"/tmp/evil.app"}"#)
            nextID += 1
            XCTAssertTrue(res.isError)
            XCTAssertTrue(res.text.contains("Blocked by Benson SafetyGate"), "Got: \(res.text)")
            XCTAssertFalse(res.text.contains("Blocked by Jarvis SafetyGate"))
        }

        let unknown = try await callMCPTool(id: nextID, name: "benson_nonexistent")
        XCTAssertTrue(unknown.isError)
        XCTAssertTrue(unknown.text.contains("Unknown tool"))
    }

    func testKeychainDescribeErrorReturnsReadableMessages() {
        let authMsg = KeychainStore.describeError(errSecAuthFailed)
        XCTAssertTrue(authMsg.contains("Keychain denied access"), "Got: \(authMsg)")

        XCTAssertEqual(KeychainStore.describeError(errSecUserCanceled), "Keychain prompt canceled")
        XCTAssertEqual(KeychainStore.describeError(errSecDuplicateItem), "Duplicate Keychain entry")

        let lockedMsg = KeychainStore.describeError(errSecInteractionNotAllowed)
        XCTAssertFalse(lockedMsg.isEmpty)
        XCTAssertTrue(lockedMsg.contains("Keychain"), "Got: \(lockedMsg)")

        let unknownMsg = KeychainStore.describeError(OSStatus(999_999))
        XCTAssertFalse(unknownMsg.isEmpty)
    }

    func testNeedsSetupAllowsLocalhostCustomEndpointWithoutAPIKey() {
        // Localhost custom endpoint with model ID and permissions granted needs no setup.
        XCTAssertFalse(JarvisAppDelegate.needsSetup(
            providerChoice: .custom,
            hasAnthropicKey: false,
            hasOpenAIKey: false,
            hasCustomKey: false,
            customBaseURL: "http://localhost:11434/v1",
            customModelID: "qwen2.5vl:7b",
            hasAccessibility: true,
            hasScreenRecording: true
        ))

        // Blank model ID still requires setup even on localhost.
        XCTAssertTrue(JarvisAppDelegate.needsSetup(
            providerChoice: .custom,
            hasAnthropicKey: false,
            hasOpenAIKey: false,
            hasCustomKey: false,
            customBaseURL: "http://localhost:11434/v1",
            customModelID: "   ",
            hasAccessibility: true,
            hasScreenRecording: true
        ))

        // Remote custom endpoint without a key still requires setup.
        XCTAssertTrue(JarvisAppDelegate.needsSetup(
            providerChoice: .custom,
            hasAnthropicKey: false,
            hasOpenAIKey: false,
            hasCustomKey: false,
            customBaseURL: "https://openrouter.ai/api/v1",
            customModelID: "anthropic/claude-haiku-5-5",
            hasAccessibility: true,
            hasScreenRecording: true
        ))

        // Remote custom endpoint with a saved key is ready.
        XCTAssertFalse(JarvisAppDelegate.needsSetup(
            providerChoice: .custom,
            hasAnthropicKey: false,
            hasOpenAIKey: false,
            hasCustomKey: true,
            customBaseURL: "https://openrouter.ai/api/v1",
            customModelID: "anthropic/claude-haiku-5-5",
            hasAccessibility: true,
            hasScreenRecording: true
        ))

        // Localhost URL does not bypass setup when a cloud provider is selected.
        XCTAssertTrue(JarvisAppDelegate.needsSetup(
            providerChoice: .anthropic,
            hasAnthropicKey: false,
            hasOpenAIKey: false,
            hasCustomKey: false,
            customBaseURL: "http://localhost:11434/v1",
            customModelID: "qwen2.5vl:7b",
            hasAccessibility: true,
            hasScreenRecording: true
        ))

        // Missing Accessibility or Screen Recording still opens setup.
        XCTAssertTrue(JarvisAppDelegate.needsSetup(
            providerChoice: .custom,
            hasAnthropicKey: false,
            hasOpenAIKey: false,
            hasCustomKey: false,
            customBaseURL: "http://localhost:11434/v1",
            customModelID: "qwen2.5vl:7b",
            hasAccessibility: false,
            hasScreenRecording: true
        ))
        XCTAssertTrue(JarvisAppDelegate.needsSetup(
            providerChoice: .custom,
            hasAnthropicKey: false,
            hasOpenAIKey: false,
            hasCustomKey: false,
            customBaseURL: "http://localhost:11434/v1",
            customModelID: "qwen2.5vl:7b",
            hasAccessibility: true,
            hasScreenRecording: false
        ))

        XCTAssertEqual(
            Notification.Name.bensonSettingsPopoverClosed.rawValue,
            "com.kenveroworks.benson.settingsPopoverClosed"
        )
    }

    func testOnboardingVoicePackAndAutoPresentRules() {
        XCTAssertTrue(OnboardingWindowController.needsVoicePack(sttMode: .earlybird, isParakeetInstalled: false, isSileroVADInstalled: true))
        XCTAssertTrue(OnboardingWindowController.needsVoicePack(sttMode: .earlybird, isParakeetInstalled: true, isSileroVADInstalled: false))
        XCTAssertFalse(OnboardingWindowController.needsVoicePack(sttMode: .earlybird, isParakeetInstalled: true, isSileroVADInstalled: true))
        XCTAssertFalse(OnboardingWindowController.needsVoicePack(sttMode: .groq, isParakeetInstalled: false, isSileroVADInstalled: true))
        XCTAssertTrue(OnboardingWindowController.needsVoicePack(sttMode: .openAI, isParakeetInstalled: false, isSileroVADInstalled: false))

        XCTAssertEqual(OnboardingWindowController.autoPresentStep(hasCompletedOnboarding: false, needsSetup: true, needsVoicePack: true), 0)
        XCTAssertEqual(OnboardingWindowController.autoPresentStep(hasCompletedOnboarding: false, needsSetup: false, needsVoicePack: true), 3)
        XCTAssertNil(OnboardingWindowController.autoPresentStep(hasCompletedOnboarding: false, needsSetup: false, needsVoicePack: false))
        XCTAssertNil(OnboardingWindowController.autoPresentStep(hasCompletedOnboarding: true, needsSetup: true, needsVoicePack: true))
    }

    func testUpdateCheckerVersionComparisonAndParsing() throws {
        XCTAssertTrue(UpdateChecker.isNewerVersion(latest: "v0.6", current: "0.5.0"))
        XCTAssertTrue(UpdateChecker.isNewerVersion(latest: "v0.10", current: "0.5"))
        XCTAssertTrue(UpdateChecker.isNewerVersion(latest: "v0.5.1", current: "0.5"))
        XCTAssertFalse(UpdateChecker.isNewerVersion(latest: "v0.5", current: "0.5.0"))
        XCTAssertFalse(UpdateChecker.isNewerVersion(latest: "v0.4", current: "0.5.0"))
        XCTAssertFalse(UpdateChecker.isNewerVersion(latest: "v0.6-beta.1", current: "0.5.0"))
        XCTAssertFalse(UpdateChecker.isNewerVersion(latest: "latest", current: "0.5.0"))

        let newer = try XCTUnwrap(#"{"tag_name":"V0.6","draft":false,"prerelease":false}"#.data(using: .utf8))
        XCTAssertEqual(UpdateChecker.extractNewerTag(from: newer, currentVersion: "0.5.0"), "v0.6")

        let pre = try XCTUnwrap(#"{"tag_name":"v0.6","draft":false,"prerelease":true}"#.data(using: .utf8))
        XCTAssertNil(UpdateChecker.extractNewerTag(from: pre, currentVersion: "0.5.0"))

        let draft = try XCTUnwrap(#"{"tag_name":"v0.6","draft":true,"prerelease":false}"#.data(using: .utf8))
        XCTAssertNil(UpdateChecker.extractNewerTag(from: draft, currentVersion: "0.5.0"))

        let same = try XCTUnwrap(#"{"tag_name":"v0.5","draft":false,"prerelease":false}"#.data(using: .utf8))
        XCTAssertNil(UpdateChecker.extractNewerTag(from: same, currentVersion: "0.5.0"))
    }

    @MainActor
    func testV051ParakeetDefaultDrawingAutoClearPreOpenAndLabelTrim() {
        XCTAssertEqual(ParakeetLocalSTT.resolveDefaultChoice(savedRaw: "ultra", hasV2Cached: true, hasUltraCached: false, preferredLanguage: "en-US"), .multilingualUltra)
        XCTAssertEqual(ParakeetLocalSTT.resolveDefaultChoice(savedRaw: nil, hasV2Cached: false, hasUltraCached: true, preferredLanguage: "en-US"), .multilingualUltra)
        XCTAssertEqual(ParakeetLocalSTT.resolveDefaultChoice(savedRaw: nil, hasV2Cached: true, hasUltraCached: true, preferredLanguage: "en-US"), .englishV2)
        XCTAssertEqual(ParakeetLocalSTT.resolveDefaultChoice(savedRaw: nil, hasV2Cached: false, hasUltraCached: false, preferredLanguage: "en-ZA"), .englishV2)
        XCTAssertEqual(ParakeetLocalSTT.resolveDefaultChoice(savedRaw: nil, hasV2Cached: false, hasUltraCached: false, preferredLanguage: "pt-BR"), .multilingualUltra)

        let state = AppState.shared
        state.clearDrawings()
        defer { state.clearDrawings() }
        state.addDrawings([HUDDrawing(kind: .box, x: 10, y: 10, width: 50, height: 30, persist: true)], ownerPID: 1001)
        state.handleWorkspaceAppChanged(activePID: 9999, ownPID: 9999)
        XCTAssertEqual(state.drawings.count, 1)
        state.handleWorkspaceAppChanged(activePID: 1001, ownPID: 9999)
        XCTAssertEqual(state.drawings.count, 1)
        state.handleWorkspaceAppChanged(activePID: 2002, ownPID: 9999)
        XCTAssertTrue(state.drawings.isEmpty)

        state.addDrawings([HUDDrawing(kind: .box, x: 10, y: 10, width: 50, height: 30, persist: true)], ownerPID: 1001)
        state.handleWorkspaceAppChanged(terminatedPID: 1001, ownPID: 9999)
        XCTAssertTrue(state.drawings.isEmpty)

        XCTAssertTrue(WakeAndSTTManager.isEarlybirdConfidentForSpeculativePreOpen(nil))
        let lowConf = EarlybirdUpdate(time: 0.5, text: "go to notes", words: [EarlybirdWord(text: "go", confidence: 0.9), EarlybirdWord(text: "notes", confidence: 0.13)], guess: [])
        XCTAssertFalse(WakeAndSTTManager.isEarlybirdConfidentForSpeculativePreOpen(lowConf))
        let highConf = EarlybirdUpdate(time: 0.5, text: "open youtube", words: [EarlybirdWord(text: "open", confidence: 0.92), EarlybirdWord(text: "youtube", confidence: 0.88)], guess: [])
        XCTAssertTrue(WakeAndSTTManager.isEarlybirdConfidentForSpeculativePreOpen(highConf))
        XCTAssertNil(WakeAndSTTManager.extractSpeculativeTarget(from: "go to google flights to london"))

        let flightLabel = "Recommended: Kenya Airways is cheapest ZAR 14,797 but 2 stops; KLM 1-stop ZAR 14,945"
        XCTAssertEqual(JarvisOrchestrator.trimDrawingLabel(flightLabel), flightLabel)
        let longTrimmed = JarvisOrchestrator.trimDrawingLabel("Recommended flight is KLM at ZAR 14,945 with one short stop", maxLength: 36)
        XCTAssertEqual(longTrimmed, "Recommended flight is KLM at ZAR…")

        XCTAssertTrue(JarvisOrchestrator.looksLikeClarificationOrWait("Which dates should I search?"))
        XCTAssertTrue(JarvisOrchestrator.looksLikeClarificationOrWait("I am waiting for your dates."))
        XCTAssertTrue(JarvisOrchestrator.looksLikeClarificationOrWait("Let me know which option to open."))
        XCTAssertFalse(JarvisOrchestrator.looksLikeClarificationOrWait("Opened YouTube."))
    }

    func testV052EffectiveEffortAutoBoost() {
        XCTAssertEqual(JarvisOrchestrator.effectiveEffortForTurn(configured: .lowest, repetitionRecovery: false), .lowest)
        XCTAssertEqual(JarvisOrchestrator.effectiveEffortForTurn(configured: .lowest, repetitionRecovery: false, unchangedStreak: 2), .medium)
        XCTAssertEqual(JarvisOrchestrator.effectiveEffortForTurn(configured: .lowest, repetitionRecovery: true, recoveryCount: 2), .high)
        XCTAssertEqual(JarvisOrchestrator.effectiveEffortForTurn(configured: .medium, repetitionRecovery: false, unchangedStreak: 3), .high)
        XCTAssertEqual(JarvisOrchestrator.effectiveEffortForTurn(configured: .max, repetitionRecovery: true, unchangedStreak: 4, recoveryCount: 3), .max)
        XCTAssertEqual(JarvisOrchestrator.effectiveEffortForTurn(configured: .lowest, repetitionRecovery: true, autoEffortBump: false, unchangedStreak: 4, recoveryCount: 3), .lowest)
    }

    func testV053UnanchoredReplyAvoidsFocusedArea() {
        let screen = CGSize(width: 1512, height: 982)
        let card = CGSize(width: 350, height: 160)
        let centered = HUDCanvasView.unanchoredReplyCenter(avoidRectLocal: nil, cardSize: card, screenSize: screen, notchHeight: 32, desiredTop: 120)
        XCTAssertEqual(centered.x, screen.width * 0.5, accuracy: 0.5)

        let composeModal = CGRect(x: 455, y: 155, width: 600, height: 335)
        let dodgedRight = HUDCanvasView.unanchoredReplyCenter(avoidRectLocal: composeModal, cardSize: card, screenSize: screen, notchHeight: 32, desiredTop: 120)
        XCTAssertGreaterThan(dodgedRight.x - card.width * 0.5, composeModal.maxX)

        let rightModal = CGRect(x: 760, y: 155, width: 700, height: 360)
        let dodgedLeft = HUDCanvasView.unanchoredReplyCenter(avoidRectLocal: rightModal, cardSize: card, screenSize: screen, notchHeight: 32, desiredTop: 120)
        XCTAssertLessThan(dodgedLeft.x + card.width * 0.5, rightModal.minX)

        let fullPage = CGRect(x: 0, y: 80, width: 1512, height: 880)
        let staysCentered = HUDCanvasView.unanchoredReplyCenter(avoidRectLocal: fullPage, cardSize: card, screenSize: screen, notchHeight: 32, desiredTop: 120)
        XCTAssertEqual(staysCentered.x, screen.width * 0.5, accuracy: 0.5)
    }

    func testV054CursorThisCommandExcludesWholePage() {
        XCTAssertFalse(JarvisOrchestrator.looksLikeCursorThisCommand("Can you annotate the page to explain what's going on here?"))
        XCTAssertFalse(JarvisOrchestrator.looksLikeCursorThisCommand("annotate this page"))
        XCTAssertFalse(JarvisOrchestrator.looksLikeCursorThisCommand("annotate this"))
        XCTAssertFalse(JarvisOrchestrator.looksLikeCursorThisCommand("explain this page"))
        XCTAssertFalse(JarvisOrchestrator.looksLikeCursorThisCommand("what's going on here?"))
        XCTAssertFalse(JarvisOrchestrator.looksLikeCursorThisCommand("circle this chart"))
        XCTAssertFalse(JarvisOrchestrator.looksLikeCursorThisCommand("highlight this screen"))
        XCTAssertFalse(JarvisOrchestrator.looksLikeCursorThisCommand("summarize this"))

        XCTAssertTrue(JarvisOrchestrator.looksLikeCursorThisCommand("what is this?"))
        XCTAssertTrue(JarvisOrchestrator.looksLikeCursorThisCommand("what’s this"))
        XCTAssertTrue(JarvisOrchestrator.looksLikeCursorThisCommand("click this"))
        XCTAssertTrue(JarvisOrchestrator.looksLikeCursorThisCommand("click here"))
        XCTAssertTrue(JarvisOrchestrator.looksLikeCursorThisCommand("circle this"))
        XCTAssertTrue(JarvisOrchestrator.looksLikeCursorThisCommand("what is under my cursor on this page"))
        XCTAssertTrue(JarvisOrchestrator.looksLikeCursorThisCommand("annotate what's right here"))
    }

    func testV055CoordinateSpaceAndMissedFinalClickGuard() {
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: "Qwen/Qwen3.8-27B"), .normalized1000)
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: "qwen3.5:9b"), .normalized1000)
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: "Hcompany/Holo3.1-35B-A3B"), .normalized1000)
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: "GUI-Owl-1.5-4B"), .normalized1000)
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: "google/gemini-2.5-flash"), .normalized1000)
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: "moondream3"), .normalized1)
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: "qwen2.5vl:7b"), .pixels)
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: "anthropic/claude-haiku-5-5"), .pixels)
        XCTAssertEqual(ModelCoordinateSpace.pixels.resolved(modelID: "Qwen/Qwen3.8-27B"), .pixels)

        let frame = CapturedFrame(
            jpegData: Data(),
            logicalBounds: CGRect(x: 100, y: 50, width: 1500, height: 1000),
            encodedSize: CGSize(width: 1200, height: 800),
            dHash: 0,
            captureMs: 0,
            isWindowCrop: false,
            redactedCount: 0,
            cursorInImage: nil
        )
        let p1000 = frame.toLogicalPoint(modelX: 500, modelY: 250, space: .normalized1000)
        XCTAssertEqual(p1000.x, 850, accuracy: 0.5)
        XCTAssertEqual(p1000.y, 300, accuracy: 0.5)
        let p1 = frame.toLogicalPoint(modelX: 0.5, modelY: 0.25, space: .normalized1)
        XCTAssertEqual(p1.x, 850, accuracy: 0.5)
        XCTAssertEqual(p1.y, 300, accuracy: 0.5)
        let m1000 = frame.toModelPoint(imagePoint: CGPoint(x: 600, y: 200), space: .normalized1000)
        XCTAssertEqual(m1000.x, 500, accuracy: 0.5)
        XCTAssertEqual(m1000.y, 250, accuracy: 0.5)

        let qwenPayload = LLMRequestPayload(
            systemPrompt: "sys",
            messages: [ConversationMessage(role: .user, text: "hi")],
            tier: .vision,
            modelID: "Qwen/Qwen3.8-27B",
            apiKey: "",
            customBaseURL: "http://localhost:8000/v1",
            reasoningEffort: .lowest
        )
        let body = CustomOpenAIClient.shared.buildRequestBody(qwenPayload, isLocal: true)
        let kwargs = body["chat_template_kwargs"] as? [String: Any]
        XCTAssertEqual(kwargs?["enable_thinking"] as? Bool, false)

        let click = [ActionStep(op: "click", x: 100, y: 200)]
        XCTAssertTrue(JarvisOrchestrator.shouldForceObserveNext(
            actions: click, ranHover: false, ranNavigationOrSearch: false, anyActionFailed: false,
            isMultiPartGoal: false, planDone: true, reusedExistingTab: false, turn: 1, maxTurns: 10,
            roiUnchanged: true, canRetryUnchangedClick: true
        ))
        XCTAssertFalse(JarvisOrchestrator.shouldForceObserveNext(
            actions: click, ranHover: false, ranNavigationOrSearch: false, anyActionFailed: false,
            isMultiPartGoal: false, planDone: true, reusedExistingTab: false, turn: 1, maxTurns: 10,
            roiUnchanged: true, canRetryUnchangedClick: false
        ))
        let clickType = [ActionStep(op: "click", x: 100, y: 200), ActionStep(op: "type_text", text: "hi")]
        XCTAssertFalse(JarvisOrchestrator.shouldForceObserveNext(
            actions: clickType, ranHover: false, ranNavigationOrSearch: false, anyActionFailed: false,
            isMultiPartGoal: false, planDone: true, reusedExistingTab: false, turn: 1, maxTurns: 10,
            roiUnchanged: true, canRetryUnchangedClick: true
        ))

        XCTAssertEqual(JarvisOrchestrator.recommendedScreenshotMaxWidth(
            command: "pick a date on the calendar", frontmostAppName: "Brave Browser",
            isRetryOrRecovery: false, hasRetinaCrop: false, isWindowCrop: false
        ), 1280)
        XCTAssertEqual(JarvisOrchestrator.recommendedScreenshotMaxWidth(
            command: "scroll down", frontmostAppName: "Calendar",
            isRetryOrRecovery: false, hasRetinaCrop: false, isWindowCrop: false
        ), 1280)
    }
}
