import CoreGraphics
import Foundation
import XCTest
@testable import JarvisCore

final class UXUpgradeTests: XCTestCase {

    // MARK: - StatusPillController `"Noted"` Acting Label

    func testStatusPillResolvedStatusTitleAllowsNotedOnlyAsExactActingLabel() {
        XCTAssertTrue(StatusPillController.allowedActingLabels.contains("Noted"))
        XCTAssertEqual(
            StatusPillController.resolvedStatusTitle(
                phase: .acting,
                liveStatusText: "Noted",
                isScreenRecording: false,
                recordingCountdown: nil,
                isGuideActive: false,
                guideProgressLabel: ""
            ),
            "Noted"
        )
        // Strict transcription-free 1-word contract remains intact for arbitrary suffixes/phrases.
        XCTAssertEqual(
            StatusPillController.resolvedStatusTitle(
                phase: .acting,
                liveStatusText: "Noted: secret text",
                isScreenRecording: false,
                recordingCountdown: nil,
                isGuideActive: false,
                guideProgressLabel: ""
            ),
            "Working"
        )
        XCTAssertEqual(
            StatusPillController.resolvedStatusTitle(
                phase: .thinking,
                liveStatusText: "Noted: secret text",
                isScreenRecording: false,
                recordingCountdown: nil,
                isGuideActive: false,
                guideProgressLabel: ""
            ),
            "Thinking"
        )
    }

    // MARK: - JarvisShortcutStore (`shortcuts.md`)

    func testShortcutStoreSaveLoadCacheDeleteStepsRedactionAndReserved() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-test-shortcuts-\(UUID().uuidString).md")
        let store = JarvisShortcutStore(fileURL: tempURL)
        defer { store.clear() }

        // Absent file = 0 disk reads & 0 entries.
        XCTAssertTrue(store.allShortcuts().isEmpty)
        XCTAssertNil(store.lookup(command: "morning setup"))
        XCTAssertEqual(store.debugDiskReadCount, 0)

        // Save multi-step routine & verify `;` splitting + case/punctuation-insensitive lookup.
        let savedOpt = store.save(
            trigger: "morning setup",
            action: "open Slack; open Calendar; tile left"
        )
        let saved = try XCTUnwrap(savedOpt)
        XCTAssertEqual(saved.trigger, "morning setup")
        XCTAssertEqual(saved.steps, ["open Slack", "open Calendar", "tile left"])
        XCTAssertEqual(store.debugDiskReadCount, 0)

        let lookedUpOpt = store.lookup(command: "  Morning Setup!  ")
        let lookedUp = try XCTUnwrap(lookedUpOpt)
        XCTAssertEqual(lookedUp, saved)

        // Verify `0600` file permissions and markdown line format.
        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let perms = try XCTUnwrap(attrs[.posixPermissions] as? NSNumber)
        XCTAssertEqual(perms.intValue & 0o777, 0o600)
        let rawDisk = try String(contentsOf: tempURL, encoding: .utf8)
        XCTAssertTrue(rawDisk.contains("- morning setup => open Slack; open Calendar; tile left"))

        // Fresh store instance reads once, then hits mtime/inode cache until file changes externally.
        let reader = JarvisShortcutStore(fileURL: tempURL)
        XCTAssertEqual(reader.lookup(command: "morning setup"), saved)
        XCTAssertEqual(reader.debugDiskReadCount, 1)
        XCTAssertEqual(reader.allShortcuts().count, 1)
        XCTAssertEqual(reader.debugDiskReadCount, 1)

        try "- wrap up => close Slack; open Notes\n".write(to: tempURL, atomically: true, encoding: .utf8)
        let reloadedOpt = reader.lookup(command: "wrap up")
        let reloaded = try XCTUnwrap(reloadedOpt)
        XCTAssertEqual(reloaded.steps, ["close Slack", "open Notes"])
        XCTAssertEqual(reader.debugDiskReadCount, 2)
        XCTAssertNil(reader.lookup(command: "morning setup"))

        // Redaction of embedded secrets before writing to disk.
        let secretAction = "type " + "sk-ant-" + "api03-abcdefghijklmnop12345678"
        let redactedOpt = store.save(trigger: "paste key", action: secretAction)
        let redacted = try XCTUnwrap(redactedOpt)
        XCTAssertTrue(redacted.action.contains("[REDACTED_SECRET]"))
        XCTAssertFalse(redacted.action.contains("sk-ant-api03"))
        let diskAfterSecret = try String(contentsOf: tempURL, encoding: .utf8)
        XCTAssertFalse(diskAfterSecret.contains("sk-ant-api03"))

        // Reserved trigger rejection (core safety words, built-in wake names, custom wake word, empty).
        let reserved = [
            "", "   ", "stop", "STOP!", "abort", "halt", "cancel", "confirm",
            "sleep", "go to sleep", "stop listening",
            "undo", "undo that", "undo all of that",
            "jarvis", "benson", "nova", "hey nova"
        ]
        for word in reserved {
            XCTAssertTrue(
                JarvisShortcutStore.isReservedTrigger(word, wakeWord: "Nova"),
                "Expected '\(word)' to be rejected as reserved"
            )
            XCTAssertNil(store.save(trigger: word, action: "open Safari", wakeWord: "Nova"))
        }
        XCTAssertFalse(JarvisShortcutStore.isReservedTrigger("focus mode", wakeWord: "Nova"))

        // Delete removes entry and returns false on repeat.
        XCTAssertTrue(store.delete(trigger: "Wrap Up"))
        XCTAssertNil(store.lookup(command: "wrap up"))
        XCTAssertFalse(store.delete(trigger: "wrap up"))

        // Empty file yields 0 entries.
        try "   \n# comment\n".write(to: tempURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(store.allShortcuts().isEmpty)
    }

    func testShortcutStoreParseVoiceCommand() {
        XCTAssertEqual(
            JarvisShortcutStore.parseVoiceCommand("when I say morning setup, open Slack; open Calendar; tile left"),
            .save(trigger: "morning setup", action: "open Slack; open Calendar; tile left")
        )
        XCTAssertEqual(
            JarvisShortcutStore.parseVoiceCommand("When I say focus mode then close Slack"),
            .save(trigger: "focus mode", action: "close Slack")
        )
        XCTAssertEqual(
            JarvisShortcutStore.parseVoiceCommand("shortcut standup to open Zoom."),
            .save(trigger: "standup", action: "open Zoom")
        )
        XCTAssertEqual(
            JarvisShortcutStore.parseVoiceCommand("delete shortcut morning setup"),
            .delete(trigger: "morning setup")
        )
        XCTAssertEqual(
            JarvisShortcutStore.parseVoiceCommand("remove shortcut focus mode!"),
            .delete(trigger: "focus mode")
        )
        XCTAssertNil(JarvisShortcutStore.parseVoiceCommand("open Safari"))
    }

    // MARK: - Safe Inline Markdown (No Clickable Links)

    func testSafeMarkdownStripsLinksWhileKeepingBoldAndCode() {
        let input = "Click [here](https://evil.example/phish) or https://evil.example for **bold** and `code`."
        let attr = HUDOverlayController.safeMarkdownAttributedString(from: input)

        for run in attr.runs {
            XCTAssertNil(run.link, "Untrusted markdown must never retain clickable .link attributes")
        }

        let plain = String(attr.characters)
        XCTAssertTrue(plain.contains("here"))
        XCTAssertTrue(plain.contains("bold"))
        XCTAssertTrue(plain.contains("code"))
        XCTAssertFalse(plain.contains("phish"))
        XCTAssertFalse(plain.contains("**"))

        let hasBold = attr.runs.contains { run in
            String(attr[run.range].characters) == "bold"
                && run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        }
        let hasCode = attr.runs.contains { run in
            String(attr[run.range].characters) == "code"
                && run.inlinePresentationIntent?.contains(.code) == true
        }
        XCTAssertTrue(hasBold)
        XCTAssertTrue(hasCode)
    }

    // MARK: - HUDDrawing.Kind.underline & Cross-Monitor Bounds

    func testHUDDrawingKindUnderlineCodableAndCrossMonitorBounds() throws {
        XCTAssertEqual(HUDDrawing.Kind.underline.rawValue, "underline")
        let encoded = try JSONEncoder().encode(HUDDrawing.Kind.underline)
        XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"underline\"")
        let decoded = try JSONDecoder().decode(HUDDrawing.Kind.self, from: encoded)
        XCTAssertEqual(decoded, .underline)

        let screen1 = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let screen2 = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        let crossArrow = HUDDrawing(kind: .arrow, x: 1200, y: 300, endX: 1800, endY: 320)
        let bounds = HUDCanvasView.globalBoundingRect(for: crossArrow)
        XCTAssertTrue(screen1.intersects(bounds))
        XCTAssertTrue(screen2.intersects(bounds))
    }

    // MARK: - VoiceMeterState Clamping

    @MainActor
    func testVoiceMeterStateClampsToUnitRange() {
        let meter = VoiceMeterState.shared
        defer { meter.update(0) }
        meter.update(0)
        XCTAssertEqual(meter.level, 0, accuracy: 0.0001)
        meter.update(0.45)
        XCTAssertEqual(meter.level, 0.45, accuracy: 0.0001)
        meter.update(2.5)
        XCTAssertEqual(meter.level, 1.0, accuracy: 0.0001)
        meter.update(-0.8)
        XCTAssertEqual(meter.level, 0, accuracy: 0.0001)
        meter.update(.nan)
        XCTAssertEqual(meter.level, 0, accuracy: 0.0001)
    }
}
