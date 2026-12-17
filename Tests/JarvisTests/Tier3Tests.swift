import CoreGraphics
import Foundation
import XCTest
@testable import JarvisCore

final class Tier3Tests: XCTestCase {

    // MARK: - HUDCanvasView.clampedReplyCenter & Layout

    func testClampedReplyCenterPrefersRightMarginAndStaysInBounds() {
        let screen = CGSize(width: 1440, height: 900)
        let notch: CGFloat = 32
        let topSafe = max(120, notch + 90)
        let card = CGSize(width: 300, height: 120)
        let union = CGRect(x: 100, y: 300, width: 120, height: 80)

        let center = HUDCanvasView.clampedReplyCenter(
            union: union,
            anchorLocal: CGPoint(x: 160, y: 340),
            cardSize: card,
            screenSize: screen,
            notchHeight: notch
        )

        XCTAssertGreaterThanOrEqual(center.x - card.width * 0.5, union.maxX + 16)
        XCTAssertLessThanOrEqual(center.x + card.width * 0.5, screen.width - 16)
        XCTAssertGreaterThanOrEqual(center.y - card.height * 0.5, topSafe)
        XCTAssertLessThanOrEqual(center.y + card.height * 0.5, screen.height - HUDCanvasView.replyBottomSafe)
    }

    func testClampedReplyCenterFallsBackToLeftMarginWhenRightIsBlocked() {
        let screen = CGSize(width: 1440, height: 900)
        let card = CGSize(width: 300, height: 120)
        let union = CGRect(x: 1120, y: 320, width: 260, height: 100)

        let center = HUDCanvasView.clampedReplyCenter(
            union: union,
            anchorLocal: CGPoint(x: 1250, y: 370),
            cardSize: card,
            screenSize: screen,
            notchHeight: 0
        )

        XCTAssertLessThanOrEqual(center.x + card.width * 0.5, union.minX - 16)
        XCTAssertGreaterThanOrEqual(center.x - card.width * 0.5, 16)
    }

    func testClampedReplyCenterTallCardTopCenterDoesNotClipNotchOrTopSafe() {
        let screen = CGSize(width: 1440, height: 900)
        let notch: CGFloat = 38
        let topSafe = max(120, notch + 90)
        let card = CGSize(width: 340, height: 280)
        // Wide drawing in lower half leaves neither side margin wide enough, only top space.
        let union = CGRect(x: 40, y: 480, width: 1360, height: 320)

        let center = HUDCanvasView.clampedReplyCenter(
            union: union,
            anchorLocal: CGPoint(x: 720, y: 640),
            cardSize: card,
            screenSize: screen,
            notchHeight: notch
        )

        XCTAssertEqual(center.x, screen.width * 0.5, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(center.y - card.height * 0.5, topSafe)
        XCTAssertLessThanOrEqual(center.y + card.height * 0.5, union.minY - 16)
    }

    func testClampedReplyCenterTallCardBottomCenterDoesNotClipBottomEdge() {
        let screen = CGSize(width: 1440, height: 900)
        let notch: CGFloat = 32
        let card = CGSize(width: 340, height: 280)
        // Wide drawing in upper half blocks left, right, and top; card must go bottom-center without clipping Dock.
        let union = CGRect(x: 40, y: 120, width: 1360, height: 360)

        let center = HUDCanvasView.clampedReplyCenter(
            union: union,
            anchorLocal: CGPoint(x: 720, y: 300),
            cardSize: card,
            screenSize: screen,
            notchHeight: notch
        )

        XCTAssertEqual(center.x, screen.width * 0.5, accuracy: 0.5)
        XCTAssertLessThanOrEqual(center.y + card.height * 0.5, screen.height - HUDCanvasView.replyBottomSafe)
        XCTAssertGreaterThanOrEqual(center.y - card.height * 0.5, union.maxY + 16)
    }

    func testClampedReplyCenterWithoutDrawingsClampsAllFourEdges() {
        let screen = CGSize(width: 1280, height: 800)
        let notch: CGFloat = 34
        let topSafe = max(120, notch + 90)
        let card = CGSize(width: 320, height: 260)

        let topLeft = HUDCanvasView.clampedReplyCenter(
            union: nil,
            anchorLocal: CGPoint(x: 5, y: 5),
            cardSize: card,
            screenSize: screen,
            notchHeight: notch
        )
        XCTAssertGreaterThanOrEqual(topLeft.x - card.width * 0.5, 16)
        XCTAssertGreaterThanOrEqual(topLeft.y - card.height * 0.5, topSafe)

        let bottomRight = HUDCanvasView.clampedReplyCenter(
            union: nil,
            anchorLocal: CGPoint(x: 1275, y: 795),
            cardSize: card,
            screenSize: screen,
            notchHeight: notch
        )
        XCTAssertLessThanOrEqual(bottomRight.x + card.width * 0.5, screen.width - 16)
        XCTAssertLessThanOrEqual(bottomRight.y + card.height * 0.5, screen.height - HUDCanvasView.replyBottomSafe)
    }

    func testDrawingRectLocalExpandsUpwardOnlyForLabeledCalloutShapes() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)

        for kind: HUDDrawing.Kind in [.box, .circle, .ripple, .arrow] {
            let unlabeled = HUDDrawing(kind: kind, x: 300, y: 260, endX: 420, endY: 320, width: 100, height: 60, label: nil)
            let labeled = HUDDrawing(kind: kind, x: 300, y: 260, endX: 420, endY: 320, width: 100, height: 60, label: "Step 1")
            let rPlain = HUDCanvasView.drawingRectLocal(for: unlabeled, in: screenFrame)
            let rLabel = HUDCanvasView.drawingRectLocal(for: labeled, in: screenFrame)
            XCTAssertEqual(rLabel.minY, rPlain.minY - 28, accuracy: 0.01, "Expected 28pt upward expansion for \(kind)")
            XCTAssertEqual(rLabel.maxY, rPlain.maxY, accuracy: 0.01)
            XCTAssertEqual(rLabel.minX, rPlain.minX, accuracy: 0.01)
            XCTAssertEqual(rLabel.width, rPlain.width, accuracy: 0.01)
        }

        let emptyLabelBox = HUDDrawing(kind: .box, x: 300, y: 260, width: 100, height: 60, label: "")
        let plainBox = HUDDrawing(kind: .box, x: 300, y: 260, width: 100, height: 60, label: nil)
        XCTAssertEqual(
            HUDCanvasView.drawingRectLocal(for: emptyLabelBox, in: screenFrame),
            HUDCanvasView.drawingRectLocal(for: plainBox, in: screenFrame)
        )

        for nonChipKind: HUDDrawing.Kind in [.highlight, .line, .label] {
            let unlabeled = HUDDrawing(kind: nonChipKind, x: 300, y: 260, endX: 420, endY: 320, width: 100, height: 40, label: nil)
            let labeled = HUDDrawing(kind: nonChipKind, x: 300, y: 260, endX: 420, endY: 320, width: 100, height: 40, label: "Note")
            XCTAssertEqual(
                HUDCanvasView.drawingRectLocal(for: labeled, in: screenFrame),
                HUDCanvasView.drawingRectLocal(for: unlabeled, in: screenFrame),
                "Did not expect upward expansion for \(nonChipKind)"
            )
        }
    }

    func testReplyPanelAppKitFrameCoordinateFlip() {
        // Primary display 1440x900
        let primaryCG = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let primaryFrame = HUDOverlayController.replyPanelAppKitFrame(
            localCenter: CGPoint(x: 720, y: 200),
            in: primaryCG,
            cardSize: CGSize(width: 300, height: 100),
            primaryScreenHeight: 900,
            shadowPad: 20
        )
        XCTAssertEqual(primaryFrame.width, 340, accuracy: 0.01)
        XCTAssertEqual(primaryFrame.height, 140, accuracy: 0.01)
        XCTAssertEqual(primaryFrame.origin.x, 550, accuracy: 0.01)
        XCTAssertEqual(primaryFrame.origin.y, 630, accuracy: 0.01)

        // Secondary 2560x1440 display positioned directly above primary (AppKit y in [900, 2340], CG y in [-1440, 0])
        let upperCG = CGRect(x: 0, y: -1440, width: 2560, height: 1440)
        let upperFrame = HUDOverlayController.replyPanelAppKitFrame(
            localCenter: CGPoint(x: 500, y: 200),
            in: upperCG,
            cardSize: CGSize(width: 260, height: 60),
            primaryScreenHeight: 900,
            shadowPad: 20
        )
        XCTAssertEqual(upperFrame.width, 300, accuracy: 0.01)
        XCTAssertEqual(upperFrame.height, 100, accuracy: 0.01)
        XCTAssertEqual(upperFrame.origin.x, 350, accuracy: 0.01)
        XCTAssertEqual(upperFrame.origin.y, 2090, accuracy: 0.01)
    }

    // MARK: - EarlybirdStream RAM Cleanup Helpers

    func testEarlybirdClearBufferRetainsSmallAndFreesOversized() {
        let cap = EarlybirdStream.maxRetainedFrames * EarlybirdModel.hiddenSize

        var small = [Float]()
        small.reserveCapacity(64 * EarlybirdModel.hiddenSize)
        small.append(1.0)
        let smallInitialCap = small.capacity
        XCTAssertLessThanOrEqual(smallInitialCap, cap)
        EarlybirdStream.clearBuffer(&small, maxRetainedCapacity: cap)
        XCTAssertTrue(small.isEmpty)
        XCTAssertEqual(small.capacity, smallInitialCap)

        var large = [Float](repeating: 0.5, count: cap + EarlybirdModel.hiddenSize)
        XCTAssertGreaterThan(large.capacity, cap)
        EarlybirdStream.clearBuffer(&large, maxRetainedCapacity: cap)
        XCTAssertTrue(large.isEmpty)
        XCTAssertEqual(large.capacity, 0)
    }

    func testEarlybirdHeadKVResetShrinksOnlyWhenAboveCap() {
        let heads = EarlybirdModel.numHeads
        let headDim = EarlybirdModel.headDim
        let maxElems = EarlybirdStream.maxRetainedFrames * headDim
        var kv = EarlybirdStream.HeadKV.empty(numHeads: heads)

        // Small utterance (32 frames): capacity stays warm on capped reset.
        kv.ensureCapacity(frames: 32, headDim: headDim)
        kv.len = 32
        kv.reset(maxRetainedElementsPerHead: maxElems)
        XCTAssertEqual(kv.len, 0)
        XCTAssertEqual(kv.k.count, heads)
        XCTAssertGreaterThanOrEqual(kv.k[0].capacity, 32 * headDim)
        XCTAssertGreaterThanOrEqual(kv.v[0].capacity, 32 * headDim)

        // Long utterance (512 frames): uncapped reset keeps capacity (mid-utterance decode path).
        kv.ensureCapacity(frames: 512, headDim: headDim)
        kv.len = 512
        kv.reset()
        XCTAssertEqual(kv.len, 0)
        XCTAssertGreaterThanOrEqual(kv.k[0].capacity, 512 * headDim)

        // Capped reset frees all head buffers while keeping the 8 head slots intact.
        kv.reset(maxRetainedElementsPerHead: maxElems)
        XCTAssertEqual(kv.len, 0)
        XCTAssertEqual(kv.k.count, heads)
        XCTAssertEqual(kv.v.count, heads)
        for h in 0..<heads {
            XCTAssertEqual(kv.k[h].capacity, 0)
            XCTAssertEqual(kv.v[h].capacity, 0)
        }
    }

    // MARK: - InputInjector Safe Helpers & Thresholds

    func testInputInjectorHumanOverrideThresholdsAndDelays() {
        XCTAssertFalse(InputInjector.shouldTriggerHumanMouseOverride(sinceSynthetic: 0.02, distance: 200))
        XCTAssertFalse(InputInjector.shouldTriggerHumanMouseOverride(sinceSynthetic: 0.035, distance: 200))
        XCTAssertFalse(InputInjector.shouldTriggerHumanMouseOverride(sinceSynthetic: 0.05, distance: 65))
        XCTAssertTrue(InputInjector.shouldTriggerHumanMouseOverride(sinceSynthetic: 0.04, distance: 66))
        XCTAssertTrue(InputInjector.shouldTriggerHumanMouseOverride(sinceSynthetic: 0.15, distance: 120))

        XCTAssertEqual(InputInjector.hoverPreservingCursorDelayUs, 140_000)
        XCTAssertEqual(InputInjector.clipboardRestoreDelayUs, 180_000)

        if let interval = InputInjector.shared.eventSourceSuppressionInterval {
            XCTAssertEqual(interval, 0.0, accuracy: 0.0001)
        }
    }

    // MARK: - SmartTurnController Pure Helpers

    func testSmartTurnBuildPaddedWindowAndAdjustedSilenceMs() {
        // Short clip is front zero-padded with most recent audio at the tail.
        let padded = SmartTurnController.buildPaddedWindow(from: [0.25, -0.5, 0.75], targetCount: 6)
        XCTAssertEqual(padded, [0, 0, 0, 0.25, -0.5, 0.75])

        // Empty clip returns all zeros; zero targetCount returns empty.
        XCTAssertEqual(SmartTurnController.buildPaddedWindow(from: [], targetCount: 4), [0, 0, 0, 0])
        XCTAssertEqual(SmartTurnController.buildPaddedWindow(from: [1, 2], targetCount: 0), [])

        // Long clip keeps only the newest tail samples.
        let trimmed = SmartTurnController.buildPaddedWindow(from: [1, 2, 3, 4, 5], targetCount: 3)
        XCTAssertEqual(trimmed, [3, 4, 5])

        // Probability mapping onto adjusted silence endpoint thresholds (ms).
        XCTAssertEqual(SmartTurnController.adjustedSilenceMs(baseMs: 700, probability: 0.85), 160, accuracy: 0.01)
        XCTAssertEqual(SmartTurnController.adjustedSilenceMs(baseMs: 120, probability: 0.85), 120, accuracy: 0.01)
        XCTAssertEqual(SmartTurnController.adjustedSilenceMs(baseMs: 700, probability: 0.55), 260, accuracy: 0.01)
        XCTAssertEqual(SmartTurnController.adjustedSilenceMs(baseMs: 200, probability: 0.55), 200, accuracy: 0.01)
        XCTAssertEqual(SmartTurnController.adjustedSilenceMs(baseMs: 400, probability: 0.40), 400, accuracy: 0.01)
        XCTAssertEqual(SmartTurnController.adjustedSilenceMs(baseMs: 320, probability: 0.15), 1100, accuracy: 0.01)
        XCTAssertEqual(SmartTurnController.adjustedSilenceMs(baseMs: 2500, probability: 0.15), 2200, accuracy: 0.01)
    }

    // MARK: - STT Accuracy Hardening, Robust AGC & Custom Vocabulary

    func testSTTAccuracyHardeningAndVocabHelpers() {
        // 1. Single loud keyboard click inside quiet speech must NOT starve AGC gain, and spike stays soft-clipped <= 1.0.
        var spikedVoice = [Int16](repeating: 400, count: 4_000)
        spikedVoice[1_234] = 30_000
        let boostedFloat = ParakeetLocalSTT.pcm16ToFloat(spikedVoice, minSampleCount: 4_000, trailingSilenceSamples: 0)
        XCTAssertGreaterThan(boostedFloat[10], 0.08)
        XCTAssertLessThanOrEqual(abs(boostedFloat[1_234]), 1.0)
        XCTAssertGreaterThan(boostedFloat[1_234], 0.85)

        let boostedCloud = CloudSTTClient.normalizePCM16kForSTT(spikedVoice)
        XCTAssertGreaterThan(boostedCloud[10], 2_500)
        XCTAssertGreaterThan(boostedCloud[1_234], 27_000)

        // 2. Silero VAD gentle chunk normalization boosts quiet speech without touching dead silence.
        let quietChunk = [Float](repeating: 0.01, count: 512)
        let normQuiet = SileroVADController.normalizedChunkForVAD(quietChunk)
        XCTAssertGreaterThan(normQuiet[0], 0.05)
        XCTAssertLessThanOrEqual(normQuiet[0], 0.09)

        let silentChunk = [Float](repeating: 0.0005, count: 512)
        XCTAssertEqual(SileroVADController.normalizedChunkForVAD(silentChunk)[0], 0.0005, accuracy: 0.00001)

        // 3. Curated custom vocabulary keeps wake word, app, and memory names; drops short all-caps acronyms.
        let strings = ParakeetLocalSTT.extractVocabularyStrings(
            wakeWord: "benson",
            memorySnippet: "- Prefer chatting with Hormozi and Kenvero about IBM and AI on Monday",
            frontmostApp: "Antigravity",
            maxTerms: 20
        )
        XCTAssertLessThanOrEqual(strings.count, 20)
        let texts = Set(strings)
        XCTAssertTrue(texts.contains("Benson"))
        XCTAssertTrue(texts.contains("Antigravity"))
        XCTAssertTrue(texts.contains("Hormozi"))
        XCTAssertTrue(texts.contains("Kenvero"))
        XCTAssertFalse(texts.contains("IBM"))
        XCTAssertFalse(texts.contains("AI"))
        XCTAssertFalse(texts.contains("Monday"))
        let terms = ParakeetLocalSTT.buildCustomVocabulary(
            wakeWord: "benson",
            memorySnippet: "- Prefer chatting with Hormozi and Kenvero about IBM and AI on Monday",
            frontmostApp: "Antigravity",
            maxTerms: 20
        )
        XCTAssertEqual(terms.count, strings.count)

        // 4. Cloud STT context prompt includes wake word, active app, and stays compact.
        let prompt = CloudSTTClient.buildContextPrompt(
            wakeWord: "benson",
            memorySnippet: "- Colleague name is Hormozi",
            frontmostApp: "Brave Browser"
        )
        XCTAssertTrue(prompt.contains("benson"))
        XCTAssertTrue(prompt.contains("Brave Browser"))
        XCTAssertTrue(prompt.contains("Hormozi"))
        XCTAssertLessThanOrEqual(prompt.count, 460)

        // 5. Groq mode & trigger helper metadata.
        XCTAssertEqual(STTProviderMode.groq.modelID, "whisper-large-v3-turbo")
        XCTAssertEqual(STTProviderMode.groq.endpointURL?.host, "api.groq.com")
        XCTAssertTrue(STTProviderMode.groq.isCloud)
        XCTAssertTrue(STTProviderMode.openAI.isCloud)
        XCTAssertFalse(STTProviderMode.parakeet.isCloud)
        XCTAssertTrue(STTProviderMode.groq.usesEarlybirdTriggerWhenAvailable)
        XCTAssertTrue(STTProviderMode.parakeet.usesEarlybirdTriggerWhenAvailable)
        XCTAssertFalse(STTProviderMode.appleLocal.usesEarlybirdTriggerWhenAvailable)

        // 6. Default "benson" wake-word variants & post-wake near-misses.
        XCTAssertTrue(WakeAndSTTManager.wakeWordVariants(for: "benson").contains("bensen"))
        XCTAssertTrue(WakeAndSTTManager.phoneticWakeNearMisses(for: "benson").contains("penson"))
        XCTAssertTrue(WakeAndSTTManager.phoneticWakeNearMisses(for: "benson").contains("vincent"))

        // 7. Trivial command skip requires >= 0.98 confidence so mumbled mishearings still refine.
        let highTrivial = EarlybirdUpdate(
            time: 0.6,
            text: "close tab",
            words: [EarlybirdWord(text: "close", confidence: 0.99), EarlybirdWord(text: "tab", confidence: 0.99)],
            guess: []
        )
        let lowTrivial = EarlybirdUpdate(
            time: 0.6,
            text: "close tab",
            words: [EarlybirdWord(text: "close", confidence: 0.85), EarlybirdWord(text: "tab", confidence: 0.40)],
            guess: []
        )
        XCTAssertFalse(EarlybirdLocalSTT.shouldRefineWithParakeet(
            update: highTrivial,
            commandText: "close tab",
            wakeWord: "benson",
            capturedViaWakeWord: false
        ))
        XCTAssertTrue(EarlybirdLocalSTT.shouldRefineWithParakeet(
            update: lowTrivial,
            commandText: "close tab",
            wakeWord: "benson",
            capturedViaWakeWord: false
        ))
    }

    @MainActor
    func testReplyCardShouldScrollBodyOnlyForTallReplies() {
        XCTAssertFalse(HUDOverlayController.shouldScrollReplyBody(text: ""))
        XCTAssertFalse(HUDOverlayController.shouldScrollReplyBody(text: "You're welcome."))
        XCTAssertFalse(HUDOverlayController.shouldScrollReplyBody(text: "Summary\nTwo short lines fit comfortably without scrolling."))
        let longBody = Array(repeating: "This is a detailed explanation sentence meant to wrap cleanly across many lines inside the reply card.", count: 10).joined(separator: " ")
        XCTAssertTrue(HUDOverlayController.shouldScrollReplyBody(text: longBody))
        XCTAssertTrue(HUDOverlayController.shouldScrollReplyBody(text: "Header\n" + longBody))
    }
}
