import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import JarvisCore

final class HandsUpgradeTests: XCTestCase {

    private func makeBGRAPixelBuffer(
        width: Int,
        height: Int,
        fill: (_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8)
    ) throws -> CVPixelBuffer {
        var pbOpt: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pbOpt
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pbOpt)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pb, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb))
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = y * bpr
            for x in 0..<width {
                let c = fill(x, y)
                let off = row + x * 4
                ptr[off] = c.b
                ptr[off + 1] = c.g
                ptr[off + 2] = c.r
                ptr[off + 3] = 255
            }
        }
        return pb
    }

    private func makeRGBACGImage(
        width: Int,
        height: Int,
        fill: (_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8)
    ) throws -> CGImage {
        let bpr = width * 4
        var bytes = [UInt8](repeating: 0, count: bpr * height)
        for y in 0..<height {
            let row = y * bpr
            for x in 0..<width {
                let c = fill(x, y)
                let off = row + x * 4
                bytes[off] = c.r
                bytes[off + 1] = c.g
                bytes[off + 2] = c.b
                bytes[off + 3] = 255
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let img: CGImage? = bytes.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return nil
            }
            return ctx.makeImage()
        }
        return try XCTUnwrap(img)
    }

    private func makeCGImage(from pixelBuffer: CVPixelBuffer) throws -> CGImage {
        var cgOut: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgOut)
        XCTAssertEqual(status, noErr)
        return try XCTUnwrap(cgOut)
    }

    func testComputeDHashParityBetweenPixelBufferAndCGImage() throws {
        // 1. Bright-left -> dark-right sets all 64 bits (UInt64.max) in both paths
        let brightLeft: (Int, Int) -> (UInt8, UInt8, UInt8) = { x, _ in
            let v = UInt8(255 - (x * 255) / 179)
            return (v, v, v)
        }
        let pbBright = try makeBGRAPixelBuffer(width: 180, height: 160, fill: brightLeft)
        let vtBright = try makeCGImage(from: pbBright)
        let rgbaBright = try makeRGBACGImage(width: 180, height: 160, fill: brightLeft)
        XCTAssertEqual(ScreenVisionEngine.computeDHash(pixelBuffer: pbBright), UInt64.max)
        XCTAssertEqual(ScreenVisionEngine.computeDHash(vtBright), UInt64.max)
        XCTAssertEqual(ScreenVisionEngine.computeDHash(rgbaBright), UInt64.max)

        // 2. Dark-left -> bright-right sets 0 in both paths
        let darkLeft: (Int, Int) -> (UInt8, UInt8, UInt8) = { x, _ in
            let v = UInt8((x * 255) / 179)
            return (v, v, v)
        }
        let pbDark = try makeBGRAPixelBuffer(width: 180, height: 160, fill: darkLeft)
        let vtDark = try makeCGImage(from: pbDark)
        let rgbaDark = try makeRGBACGImage(width: 180, height: 160, fill: darkLeft)
        XCTAssertEqual(ScreenVisionEngine.computeDHash(pixelBuffer: pbDark), 0)
        XCTAssertEqual(ScreenVisionEngine.computeDHash(vtDark), 0)
        XCTAssertEqual(ScreenVisionEngine.computeDHash(rgbaDark), 0)

        // 3. Deterministic colorful pattern on non-multiple-of-9 dimensions (verifies BGRA vs RGBA luma parity)
        let pattern: (Int, Int) -> (UInt8, UInt8, UInt8) = { x, y in
            (
                UInt8((x * 13 + y * 7) & 0xFF),
                UInt8((x * 5 + y * 19 + 41) & 0xFF),
                UInt8((x * 23 + y * 3 + 97) & 0xFF)
            )
        }
        let pbPattern = try makeBGRAPixelBuffer(width: 173, height: 119, fill: pattern)
        let vtPattern = try makeCGImage(from: pbPattern)
        let rgbaPattern = try makeRGBACGImage(width: 173, height: 119, fill: pattern)
        let pbHash = ScreenVisionEngine.computeDHash(pixelBuffer: pbPattern)
        XCTAssertEqual(ScreenVisionEngine.computeDHash(vtPattern), pbHash)
        XCTAssertEqual(ScreenVisionEngine.computeDHash(rgbaPattern), pbHash)

        // 4. Cropped CGImage sub-region matches standalone CVPixelBuffer of the exact same sub-region
        let fullCG = try makeRGBACGImage(width: 200, height: 160, fill: pattern)
        let croppedCG = try XCTUnwrap(fullCG.cropping(to: CGRect(x: 40, y: 20, width: 96, height: 80)))
        let subPB = try makeBGRAPixelBuffer(width: 96, height: 80) { x, y in
            pattern(x + 40, y + 20)
        }
        XCTAssertEqual(
            ScreenVisionEngine.computeDHash(croppedCG),
            ScreenVisionEngine.computeDHash(pixelBuffer: subPB)
        )
    }

    func testCapturedFrameToImagePointRoundTrip() throws {
        let mon2 = CapturedFrame(
            jpegData: Data(),
            logicalBounds: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            encodedSize: CGSize(width: 1280, height: 720),
            dHash: 0x1234,
            captureMs: 5,
            isWindowCrop: false,
            redactedCount: 0,
            cursorInImage: nil
        )
        let logical = CGPoint(x: 2152, y: 540)
        let imgPt = try XCTUnwrap(mon2.toImagePoint(logicalPoint: logical))
        XCTAssertEqual(imgPt.x, 320, accuracy: 0.01)
        XCTAssertEqual(imgPt.y, 270, accuracy: 0.01)
        let roundTrip = mon2.toLogicalPoint(imageX: Double(imgPt.x), imageY: Double(imgPt.y))
        XCTAssertEqual(roundTrip.x, logical.x, accuracy: 0.01)
        XCTAssertEqual(roundTrip.y, logical.y, accuracy: 0.01)
        XCTAssertNil(mon2.toImagePoint(logicalPoint: CGPoint(x: 100, y: 100)))

        let win = CapturedFrame(
            jpegData: Data(),
            logicalBounds: CGRect(x: 200, y: 120, width: 1000, height: 700),
            encodedSize: CGSize(width: 500, height: 350),
            dHash: 0x5678,
            captureMs: 4,
            isWindowCrop: true,
            redactedCount: 0,
            cursorInImage: nil
        )
        XCTAssertNotEqual(mon2.id, win.id)
        let winImg = try XCTUnwrap(win.toImagePoint(logicalPoint: CGPoint(x: 450, y: 295)))
        let winBack = win.toLogicalPoint(imageX: Double(winImg.x), imageY: Double(winImg.y))
        XCTAssertEqual(winBack.x, 450, accuracy: 0.01)
        XCTAssertEqual(winBack.y, 295, accuracy: 0.01)

        let zero = CapturedFrame(
            jpegData: Data(),
            logicalBounds: CGRect(x: 0, y: 0, width: 100, height: 100),
            encodedSize: .zero,
            dHash: 0,
            captureMs: 0,
            isWindowCrop: false,
            redactedCount: 0,
            cursorInImage: nil
        )
        XCTAssertNil(zero.toImagePoint(logicalPoint: CGPoint(x: 50, y: 50)))
    }

    func testAspectPreservingZoomSizeNoLetterboxing() {
        // 2x Retina small crop doubles resolution cleanly
        let retinaSmall = ScreenVisionEngine.aspectPreservingPixelSize(
            logicalSize: CGSize(width: 300, height: 200),
            pointPixelScale: 2.0,
            maxLongEdge: 1280
        )
        XCTAssertEqual(retinaSmall.width, 600)
        XCTAssertEqual(retinaSmall.height, 400)

        // 2x Retina large crop caps long edge at 1280 preserving exact aspect ratio
        let retinaLarge = ScreenVisionEngine.aspectPreservingPixelSize(
            logicalSize: CGSize(width: 800, height: 600),
            pointPixelScale: 2.0,
            maxLongEdge: 1280
        )
        XCTAssertEqual(retinaLarge.width, 1280)
        XCTAssertEqual(retinaLarge.height, 960)

        // Narrow tall strip must NOT clamp width up to 320 (would pillarbox under scalesToFit = true)
        let tall = ScreenVisionEngine.aspectPreservingPixelSize(
            logicalSize: CGSize(width: 200, height: 900),
            pointPixelScale: 1.0,
            maxLongEdge: 1280
        )
        XCTAssertEqual(tall.width, 200)
        XCTAssertEqual(tall.height, 900)
        XCTAssertEqual(Double(tall.width) / Double(tall.height), 200.0 / 900.0, accuracy: 0.005)

        // Wide thin strip must NOT clamp height up to 240 (would letterbox under scalesToFit = true)
        let wide = ScreenVisionEngine.aspectPreservingPixelSize(
            logicalSize: CGSize(width: 1000, height: 180),
            pointPixelScale: 1.0,
            maxLongEdge: 1280
        )
        XCTAssertEqual(wide.width, 1000)
        XCTAssertEqual(wide.height, 180)
        XCTAssertEqual(Double(wide.width) / Double(wide.height), 1000.0 / 180.0, accuracy: 0.005)

        // Routine 1512x982 display downscaled to maxWidth 1024
        let display = ScreenVisionEngine.aspectPreservingPixelSize(
            logicalSize: CGSize(width: 1512, height: 982),
            pointPixelScale: 1.0,
            maxWidth: 1024,
            maxLongEdge: 1280
        )
        XCTAssertEqual(display.width, 1024)
        XCTAssertEqual(display.height, 665)
    }

    func testPrivacyAppPolicyBlocksBuiltInAppsWithEmptyCustomExcludeList() async {
        XCTAssertGreaterThanOrEqual(PrivacyAppPolicy.sensitiveBundlePrefixes.count, 30)

        let blockedNames = [
            "1Password", "1Password 7", "Bitwarden", "Proton Pass", "KeePassXC",
            "Dashlane", "LastPass", "NordPass", "Enpass", "Keeper", "Authy",
            "Ente Auth", "Yubico Authenticator", "Signal", "Passwords",
            "Keychain Access", "Tuta", "Proton Mail", "Ledger Live"
        ]
        for name in blockedNames {
            XCTAssertTrue(
                PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: "", userExcludedApps: []),
                "Expected built-in Privacy Shield block for app name '\(name)' with empty exclude list"
            )
        }

        let blockedBundles = [
            "com.1password.1password",
            "com.agilebits.onepassword7",
            "com.bitwarden.desktop",
            "me.proton.pass",
            "com.apple.Passwords",
            "org.whispersystems.signal-desktop"
        ]
        for bid in blockedBundles {
            XCTAssertTrue(
                PrivacyAppPolicy.isPrivacyBlocked(appName: "", bundleID: bid, userExcludedApps: []),
                "Expected built-in Privacy Shield block for bundle '\(bid)' with empty exclude list"
            )
        }

        let allowed: [(String, String)] = [
            ("Safari", "com.apple.Safari"),
            ("Brave Browser", "com.brave.Browser"),
            ("Notes", "com.apple.Notes"),
            ("Finder", "com.apple.finder"),
            ("Xcode", "com.apple.dt.Xcode")
        ]
        for (name, bid) in allowed {
            XCTAssertFalse(
                PrivacyAppPolicy.isPrivacyBlocked(appName: name, bundleID: bid, userExcludedApps: []),
                "Unexpected Privacy Shield block for benign app '\(name)' (\(bid))"
            )
        }

        // SystemToolsEngine gates enforce built-in policy even with empty `excludedAppNames`
        XCTAssertFalse(SystemToolsEngine.shared.closeApp("1Password").ok)
        let openResult = await SystemToolsEngine.shared.openApp("Bitwarden")
        XCTAssertFalse(openResult.ok)
    }

    func testInputInjectorChatAppNewlineRouting() {
        XCTAssertEqual(InputInjector.inlineTypingMaxLength, 120)

        for app in ["Slack", "slack", "Discord", "WhatsApp", "Messages", "Telegram", "ChatGPT", "Microsoft Teams", "Microsoft Teams (work or school)"] {
            XCTAssertTrue(
                InputInjector.shouldUseShiftReturnForNewline(frontmostAppName: app),
                "Expected Shift+Return newline routing for chat app '\(app)'"
            )
        }
        for app in ["Notes", "TextEdit", "Xcode", "Safari", "Mail", ""] {
            XCTAssertFalse(
                InputInjector.shouldUseShiftReturnForNewline(frontmostAppName: app),
                "Expected raw Return newline routing for non-chat app '\(app)'"
            )
        }
        XCTAssertFalse(InputInjector.shouldUseShiftReturnForNewline(frontmostAppName: nil))
    }

    func testCDPDispatchKeyPayloadForReturnAndCommonKeys() {
        let retSpec = SystemToolsEngine.cdpKeyEventSpec(for: "Return")
        XCTAssertEqual(retSpec.key, "Enter")
        XCTAssertEqual(retSpec.code, "Enter")
        XCTAssertEqual(retSpec.windowsVirtualKeyCode, 13)
        XCTAssertEqual(retSpec.text, "\r")

        let retDown = SystemToolsEngine.cdpDispatchKeyParams(for: "Return", type: "keyDown")
        XCTAssertEqual(retDown["type"] as? String, "keyDown")
        XCTAssertEqual(retDown["key"] as? String, "Enter")
        XCTAssertEqual(retDown["code"] as? String, "Enter")
        XCTAssertEqual(retDown["windowsVirtualKeyCode"] as? Int, 13)
        XCTAssertEqual(retDown["text"] as? String, "\r")
        XCTAssertEqual(retDown["unmodifiedText"] as? String, "\r")

        let retUp = SystemToolsEngine.cdpDispatchKeyParams(for: "Return", type: "keyUp")
        XCTAssertEqual(retUp["type"] as? String, "keyUp")
        XCTAssertNil(retUp["text"])
        XCTAssertNil(retUp["unmodifiedText"])

        let esc = SystemToolsEngine.cdpKeyEventSpec(for: "Escape")
        XCTAssertEqual(esc.key, "Escape")
        XCTAssertEqual(esc.windowsVirtualKeyCode, 27)
        XCTAssertNil(esc.text)

        let tab = SystemToolsEngine.cdpKeyEventSpec(for: "Tab")
        XCTAssertEqual(tab.key, "Tab")
        XCTAssertEqual(tab.windowsVirtualKeyCode, 9)
        XCTAssertNil(tab.text)

        let space = SystemToolsEngine.cdpKeyEventSpec(for: " ")
        XCTAssertEqual(space.key, " ")
        XCTAssertEqual(space.code, "Space")
        XCTAssertEqual(space.windowsVirtualKeyCode, 32)
        XCTAssertEqual(space.text, " ")

        let letterA = SystemToolsEngine.cdpKeyEventSpec(for: "a")
        XCTAssertEqual(letterA.code, "KeyA")
        XCTAssertEqual(letterA.windowsVirtualKeyCode, 65)
        XCTAssertEqual(letterA.text, "a")

        let digit5 = SystemToolsEngine.cdpKeyEventSpec(for: "5")
        XCTAssertEqual(digit5.code, "Digit5")
        XCTAssertEqual(digit5.windowsVirtualKeyCode, 53)
        XCTAssertEqual(digit5.text, "5")
    }

    func testConfirmationCardPierceHookAndPromptSummaryCleanup() {
        defer { AccessibilityEngine.setConfirmationCardVisible(false) }

        AccessibilityEngine.setConfirmationCardVisible(true, cgFrame: CGRect(x: 500, y: 40, width: 368, height: 248))
        XCTAssertTrue(AccessibilityEngine.isConfirmationCardVisible)
        XCTAssertTrue(AccessibilityEngine.isPointInsideActiveConfirmationCard(CGPoint(x: 680, y: 120)))
        XCTAssertFalse(AccessibilityEngine.isPointInsideActiveConfirmationCard(CGPoint(x: 50, y: 50)))

        // Unknown rect while visible blocks piercing conservatively
        AccessibilityEngine.setConfirmationCardVisible(true, cgFrame: nil)
        XCTAssertTrue(AccessibilityEngine.isPointInsideActiveConfirmationCard(CGPoint(x: 50, y: 50)))

        AccessibilityEngine.setConfirmationCardVisible(false)
        XCTAssertFalse(AccessibilityEngine.isConfirmationCardVisible)
        XCTAssertFalse(AccessibilityEngine.isPointInsideActiveConfirmationCard(CGPoint(x: 680, y: 120)))

        let focusedNode = AXNodeSnapshot(
            id: 1, role: "TextField", title: "Search", value: "swift",
            x: 100, y: 100, w: 200, h: 30, isFocused: true, isEnabled: true
        )
        let disabledNode = AXNodeSnapshot(
            id: 2, role: "Button", title: "Submit", value: nil,
            x: 100, y: 150, w: 80, h: 30, isEnabled: false
        )
        let snap = DesktopContextSnapshot(
            appName: "Brave Browser",
            bundleID: "com.brave.Browser",
            pid: 99,
            windowTitle: "Docs",
            windowFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            screenSize: CGSize(width: 1512, height: 982),
            elements: [focusedNode, disabledNode],
            secureFieldRects: [],
            elapsedMs: 4
        )
        let withImage = snap.compactPromptSummary(
            redactSecrets: true,
            imageLogicalBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            imageEncodedSize: CGSize(width: 1024, height: 665)
        )
        XCTAssertFalse(withImage.contains("frame="))
        XCTAssertFalse(withImage.contains("Display:"))
        XCTAssertTrue(withImage.contains("*focused"))
        XCTAssertTrue(withImage.contains("[disabled]"))

        let withoutImage = snap.compactPromptSummary(redactSecrets: true)
        XCTAssertTrue(withoutImage.contains("frame="))
        XCTAssertTrue(withoutImage.contains("Display:"))
    }

    func testSupportedBrowserCanonicalMatching() {
        XCTAssertEqual(SystemToolsEngine.canonicalSupportedBrowserName(appName: "Microsoft Edge"), "Microsoft Edge")
        XCTAssertEqual(SystemToolsEngine.canonicalSupportedBrowserName(appName: nil, bundleID: "org.mozilla.firefox"), "Firefox")
        XCTAssertEqual(SystemToolsEngine.canonicalSupportedBrowserName(appName: "Orion"), "Orion")
        XCTAssertEqual(SystemToolsEngine.canonicalSupportedBrowserName(appName: nil, bundleID: "com.brave.Browser"), "Brave Browser")
        XCTAssertNil(SystemToolsEngine.canonicalSupportedBrowserName(appName: "Notes", bundleID: "com.apple.Notes"))
    }

    func testCarbonHotKeySpecCoversAllNotchBarHotkeys() {
        let optSpace = InputInjector.carbonHotKeySpec(for: .optionSpace)
        XCTAssertEqual(optSpace.keyCode, 49) // kVK_Space
        XCTAssertNotEqual(optSpace.modifiers, 0)

        let cmdShiftSpace = InputInjector.carbonHotKeySpec(for: .cmdShiftSpace)
        XCTAssertEqual(cmdShiftSpace.keyCode, 49)
        XCTAssertNotEqual(cmdShiftSpace.modifiers, optSpace.modifiers)

        let ctrlSpace = InputInjector.carbonHotKeySpec(for: .ctrlSpace)
        XCTAssertEqual(ctrlSpace.keyCode, 49)
        XCTAssertNotEqual(ctrlSpace.modifiers, optSpace.modifiers)

        let optJ = InputInjector.carbonHotKeySpec(for: .optionJ)
        XCTAssertEqual(optJ.keyCode, 38) // kVK_ANSI_J
        XCTAssertEqual(optJ.modifiers, optSpace.modifiers)
    }
}
