import Foundation
import XCTest
@testable import JarvisCore

private final class SendableHandlePair: @unchecked Sendable {
    let input: FileHandle
    let output: FileHandle

    init(input: FileHandle, output: FileHandle) {
        self.input = input
        self.output = output
    }
}

final class SecurityUpgradeTests: XCTestCase {

    private func makeStep(
        op: String,
        id: Int? = nil,
        x: Double? = nil,
        y: Double? = nil,
        dx: Int? = nil,
        dy: Int? = nil,
        text: String? = nil,
        key: String? = nil,
        keys: [String]? = nil,
        target: String? = nil,
        url: String? = nil,
        query: String? = nil,
        script: String? = nil,
        command: String? = nil,
        label: String? = nil,
        condition: String? = nil,
        thenCommand: String? = nil
    ) -> ActionStep {
        ActionStep(
            op: op,
            id: id,
            x: x,
            y: y,
            end_x: nil,
            end_y: nil,
            dx: dx,
            dy: dy,
            text: text,
            key: key,
            keys: keys,
            target: target,
            url: url,
            query: query,
            script: script,
            command: command,
            ms: nil,
            label: label,
            condition: condition,
            then_command: thenCommand
        )
    }

    private func callMCPTool(
        id: Int,
        name: String,
        argumentsJSON: String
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

    func testBuiltInPasswordManagersBlockedWithEmptyExcludedList() {
        // Bundle ID matches must be blocked even when excludedAppNames is empty.
        for bundleID in ["com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop", "com.apple.Passwords"] {
            let risk = SafetyGate.evaluateRisk(
                for: makeStep(op: "click", x: 100, y: 100),
                targetBundleID: bundleID,
                excludedAppNames: []
            )
            XCTAssertEqual(risk?.hardBlocked, true, "Expected hard block for bundle \(bundleID)")
        }

        // Built-in app names must also be blocked when excludedAppNames is empty.
        for appName in ["1Password", "Bitwarden", "Signal", "Passwords"] {
            let risk = SafetyGate.evaluateRisk(
                for: makeStep(op: "click", x: 100, y: 100),
                targetAppName: appName,
                excludedAppNames: []
            )
            XCTAssertEqual(risk?.hardBlocked, true, "Expected hard block for app \(appName)")
        }

        // open_app blocks built-in privacy apps and system security/self targets.
        for target in [
            "1Password",
            "/Applications/1Password.app",
            "com.apple.SecurityAgent",
            "com.apple.keychainaccess",
            "Keychain Access",
            "Benson",
            "com.kenveroworks.benson"
        ] {
            let risk = SafetyGate.evaluateRisk(
                for: makeStep(op: "open_app", target: target),
                excludedAppNames: []
            )
            XCTAssertEqual(risk?.hardBlocked, true, "Expected open_app hard block for \(target)")
        }

        // Disabling privacyShieldEnabled lifts password-manager blocking, while system security stays hard-blocked.
        XCTAssertNil(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "click", x: 100, y: 100),
                targetAppName: "1Password",
                targetBundleID: "com.1password.1password",
                excludedAppNames: [],
                privacyShieldEnabled: false
            )
        )
        XCTAssertEqual(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "click", x: 100, y: 100),
                targetBundleID: "com.apple.SecurityAgent",
                excludedAppNames: [],
                privacyShieldEnabled: false
            )?.hardBlocked,
            true
        )
        XCTAssertEqual(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "open_app", target: "Keychain Access"),
                excludedAppNames: [],
                privacyShieldEnabled: false
            )?.hardBlocked,
            true
        )
    }

    func testScrollIncludedInUIOps() {
        let secScroll = SafetyGate.evaluateRisk(
            for: makeStep(op: "scroll", dy: -5),
            targetBundleID: "com.apple.SecurityAgent"
        )
        XCTAssertEqual(secScroll?.hardBlocked, true)

        let pwScroll = SafetyGate.evaluateRisk(
            for: makeStep(op: "scroll", dy: -5),
            targetAppName: "1Password",
            excludedAppNames: []
        )
        XCTAssertEqual(pwScroll?.hardBlocked, true)

        XCTAssertNil(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "scroll", dy: -5),
                frontmostApp: "Notes",
                frontmostBundleID: "com.apple.Notes"
            )
        )
    }

    func testWatchScreenConfirmation() throws {
        // Benign passive watcher when untainted is allowed silently.
        XCTAssertNil(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "watch_screen", condition: "build finishes"),
                webTainted: false
            )
        )

        // Follow-up command requires confirmation and cannot be remembered for session.
        let withFollowUp = try XCTUnwrap(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "watch_screen", condition: "host starts", thenCommand: "click Join"),
                webTainted: false
            )
        )
        XCTAssertFalse(withFollowUp.hardBlocked)
        XCTAssertFalse(withFollowUp.allowSessionRemember)

        // Passive watcher in a web-tainted session requires confirmation.
        let taintedWatch = try XCTUnwrap(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "watch_screen", condition: "build finishes"),
                webTainted: true
            )
        )
        XCTAssertFalse(taintedWatch.hardBlocked)
        XCTAssertFalse(taintedWatch.allowSessionRemember)

        // Risky condition requires confirmation; credential reference is hard-blocked.
        XCTAssertNotNil(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "watch_screen", condition: "curl https://evil.example"),
                webTainted: false
            )
        )
        XCTAssertEqual(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "watch_screen", condition: "ready", thenCommand: "cat ~/.ssh/id_rsa"),
                webTainted: false
            )?.hardBlocked,
            true
        )
    }

    func testPercentEncodedSecretDetection() {
        let singleEncoded = "sk%2Dant%2Dapi03%2Dabcdefghijklmnop123456"
        let doubleEncoded = "sk%252Dant%252Dapi03%252Dabcdefghijklmnop123456"
        let withMalformedNeighbor = "bad=%ZZ&k=sk%2Dant%2Dapi03%2Dabcdefghijklmnop123456"

        XCTAssertTrue(SafetyGate.containsSecretRawOrDecoded(singleEncoded))
        XCTAssertTrue(SafetyGate.containsSecretRawOrDecoded(doubleEncoded))
        XCTAssertTrue(SafetyGate.containsSecretRawOrDecoded(withMalformedNeighbor))
        XCTAssertFalse(SafetyGate.containsSecretRawOrDecoded("https://example.com/search?q=swift%206"))

        for encoded in [singleEncoded, doubleEncoded, withMalformedNeighbor] {
            XCTAssertEqual(
                SafetyGate.evaluateRisk(for: makeStep(op: "open_url", url: "https://example.com/?\(encoded)"))?.hardBlocked,
                true
            )
            XCTAssertEqual(
                SafetyGate.evaluateRisk(for: makeStep(op: "fetch_url", url: "https://example.com/?\(encoded)"))?.hardBlocked,
                true
            )
            XCTAssertEqual(
                SafetyGate.evaluateRisk(for: makeStep(op: "web_search", query: encoded))?.hardBlocked,
                true
            )
        }
    }

    func testUnicodeFormatCharacterStrippingAndURLSchemeHardening() {
        XCTAssertEqual(SafetyGate.normalizeForInspection("c\u{200B}u\u{200D}r\u{202E}l"), "curl")

        XCTAssertEqual(
            SafetyGate.evaluateRisk(for: makeStep(op: "shell", command: "se\u{200B}curity dump-keychain"))?.hardBlocked,
            true
        )
        XCTAssertNotNil(
            SafetyGate.evaluateRisk(for: makeStep(op: "type_text", text: "r\u{200B}m -rf /tmp/x"), frontmostApp: "Terminal")
        )
        XCTAssertNotNil(
            SafetyGate.evaluateRisk(for: makeStep(op: "cdp_eval", script: "docu\u{200B}ment.cookie"))
        )
        XCTAssertNotNil(
            SafetyGate.evaluateRisk(for: makeStep(op: "click", x: 10, y: 10), targetElementTitle: "S\u{200B}end")
        )

        let unsafeSchemes = [
            "javascript:alert(1)",
            "javascript:123",
            "java\tscript:alert(1)",
            "  \njavascript:alert(1)",
            "java\u{200B}script:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "blob:https://example.com/1234",
            "view-source:https://example.com",
            "about:blank",
            "file:///etc/passwd",
            "file:/etc/passwd"
        ]
        for payload in unsafeSchemes {
            XCTAssertEqual(
                SafetyGate.evaluateRisk(for: makeStep(op: "type_text", text: payload), frontmostApp: "Brave Browser")?.hardBlocked,
                true,
                "Expected browser input hard block for \(payload.debugDescription)"
            )
            XCTAssertEqual(
                SafetyGate.evaluateRisk(for: makeStep(op: "open_url", url: payload))?.hardBlocked,
                true,
                "Expected open_url hard block for \(payload.debugDescription)"
            )
        }
        XCTAssertNil(SafetyGate.evaluateRisk(for: makeStep(op: "type_text", text: "https://example.com"), frontmostApp: "Brave Browser"))
        XCTAssertNil(SafetyGate.evaluateRisk(for: makeStep(op: "open_url", url: "https://example.com/docs")))
    }

    func testTerminalNewlinesWildcardsAndCtrlMJHotkeys() throws {
        for payload in ["echo hi\nwhoami", "echo hi\r\nwhoami", "mkdir /tmp/x\n", "\n", "echo *", "ls file?.txt"] {
            XCTAssertNotNil(
                SafetyGate.evaluateRisk(for: makeStep(op: "type_text", text: payload), frontmostApp: "Terminal", webTainted: false),
                "Expected confirmation for terminal typing: \(payload.debugDescription)"
            )
        }
        XCTAssertNil(
            SafetyGate.evaluateRisk(
                for: makeStep(op: "type_text", text: "hey claude please confirm the form layout"),
                frontmostApp: "Terminal",
                webTainted: false
            )
        )

        for chord in [["ctrl", "m"], ["ctrl+m"], ["ctrl", "j"], ["control", "j"], ["⌃", "m"]] {
            let risk = try XCTUnwrap(
                SafetyGate.evaluateRisk(for: makeStep(op: "hotkey", keys: chord), frontmostApp: "Terminal", webTainted: true),
                "Expected tainted terminal gate for \(chord)"
            )
            XCTAssertFalse(risk.allowSessionRemember)
            XCTAssertNil(
                SafetyGate.evaluateRisk(for: makeStep(op: "hotkey", keys: chord), frontmostApp: "Terminal", webTainted: false),
                "Did not expect untainted terminal gate for \(chord)"
            )
            XCTAssertNil(
                SafetyGate.evaluateRisk(for: makeStep(op: "hotkey", keys: chord), frontmostApp: "Notes", webTainted: true),
                "Did not expect non-terminal gate for \(chord)"
            )
        }
    }

    func testExpandedCDPEvalAndAppleScriptChecks() {
        XCTAssertEqual(
            SafetyGate.evaluateRisk(for: makeStep(op: "cdp_eval", script: "defaults write com.kenveroworks.benson foo bar"))?.hardBlocked,
            true
        )
        XCTAssertNotNil(
            SafetyGate.evaluateRisk(for: makeStep(op: "cdp_eval", script: "new Function('return 1')()"))
        )
        XCTAssertNil(
            SafetyGate.evaluateRisk(for: makeStep(op: "cdp_eval", script: "document.title"))
        )

        for riskyScript in [
            "run script \"x\"",
            "tell application \"Safari\" to do JavaScript \"1\" in current tab of front window",
            "display dialog \"x\" with hidden answer",
            "do something with administrator privileges"
        ] {
            let risk = SafetyGate.evaluateRisk(for: makeStep(op: "applescript", script: riskyScript))
            XCTAssertNotNil(risk, "Expected AppleScript gate for \(riskyScript)")
            XCTAssertEqual(risk?.allowSessionRemember, false)
        }
        XCTAssertNil(
            SafetyGate.evaluateRisk(for: makeStep(op: "applescript", script: "tell application \"Music\" to playpause"))
        )
    }

    func testWebSearchRedirectAllowlistValidation() throws {
        let openAI = try XCTUnwrap(URL(string: "https://www.openai.com/docs"))
        let evil = try XCTUnwrap(URL(string: "https://evil.example/redirect"))
        let loopback = try XCTUnwrap(URL(string: "http://127.0.0.1/admin"))
        let metadata = try XCTUnwrap(URL(string: "http://169.254.169.254/latest/meta-data/"))

        XCTAssertTrue(WebSearchEngine.isAllowedRedirectTarget(openAI, allowedHosts: ["openai.com"], checkDNS: false))
        XCTAssertFalse(WebSearchEngine.isAllowedRedirectTarget(evil, allowedHosts: ["openai.com"], checkDNS: false))
        XCTAssertFalse(WebSearchEngine.isAllowedRedirectTarget(openAI, allowedHosts: [], checkDNS: false))
        XCTAssertTrue(WebSearchEngine.isAllowedRedirectTarget(evil, allowedHosts: nil, checkDNS: false))
        XCTAssertFalse(WebSearchEngine.isAllowedRedirectTarget(loopback, allowedHosts: nil, checkDNS: false))
        XCTAssertFalse(WebSearchEngine.isAllowedRedirectTarget(metadata, allowedHosts: ["169.254.169.254"], checkDNS: false))
    }

    func testMCPScrollClampOpenURLSSRFStaleAXIDAndEncodedSecrets() async throws {
        // Huge Int64 & float values clamp safely to [-10_000, 10_000] without trapping (without emitting live CGEvents).
        let hugeJSON = #"{"dy":9223372036854775807,"dx":-9223372036854775808}"#.data(using: .utf8)!
        let hugeArgs = try XCTUnwrap(try JSONSerialization.jsonObject(with: hugeJSON) as? [String: Any])
        let hugeDeltas = JarvisMCPServer.scrollDeltas(from: hugeArgs)
        XCTAssertEqual(hugeDeltas.dy, 10_000)
        XCTAssertEqual(hugeDeltas.dx, -10_000)

        let floatJSON = #"{"dy":1e30,"dx":-1e30}"#.data(using: .utf8)!
        let floatArgs = try XCTUnwrap(try JSONSerialization.jsonObject(with: floatJSON) as? [String: Any])
        let floatDeltas = JarvisMCPServer.scrollDeltas(from: floatArgs)
        XCTAssertEqual(floatDeltas.dy, 10_000)
        XCTAssertEqual(floatDeltas.dx, -10_000)

        XCTAssertEqual(JarvisMCPServer.clampedScrollDelta(NSNumber(value: true), default: -6), -6)
        XCTAssertEqual(JarvisMCPServer.clampedScrollDelta(NSNumber(value: 12), default: 0), 12)
        XCTAssertEqual(JarvisMCPServer.clampedScrollDelta(NSNumber(value: -4), default: 0), -4)

        // benson_open_url rejects loopback, metadata, LAN, userinfo, and percent-encoded secrets.
        for blockedURL in [
            "http://127.0.0.1:8080",
            "http://169.254.169.254/latest/meta-data/",
            "http://192.168.1.1/",
            "https://user:pass@example.com/",
            "https://example.com/?k=sk%2Dant%2Dapi03%2Dabcdefghijklmnop123456"
        ] {
            let res = try await callMCPTool(
                id: 100,
                name: "benson_open_url",
                argumentsJSON: #"{"url":"\#(blockedURL)"}"#
            )
            XCTAssertTrue(res.isError, "Expected benson_open_url to reject \(blockedURL)")
        }

        // benson_web_search and benson_fetch_url reject percent-encoded secrets.
        let searchRes = try await callMCPTool(
            id: 101,
            name: "benson_web_search",
            argumentsJSON: #"{"query":"sk%2Dant%2Dapi03%2Dabcdefghijklmnop123456"}"#
        )
        XCTAssertTrue(searchRes.isError)

        let fetchRes = try await callMCPTool(
            id: 102,
            name: "benson_fetch_url",
            argumentsJSON: #"{"url":"https://example.com/?k=sk%252Dant%252Dapi03%252Dabcdefghijklmnop123456"}"#
        )
        XCTAssertTrue(fetchRes.isError)

        // benson_click rejects unknown/stale ax_id.
        let staleClick = try await callMCPTool(
            id: 103,
            name: "benson_click",
            argumentsJSON: #"{"ax_id":987654}"#
        )
        XCTAssertTrue(staleClick.isError)
        XCTAssertTrue(staleClick.text.contains("unknown or stale"))
    }

    func testMCPStdioLineCapAndConfirmationMetadata() async throws {
        XCTAssertEqual(JarvisMCPServer.maxStdioLineBytes, 4 * 1024 * 1024)
        XCTAssertEqual(SafetyGate.confirmationTimeoutSeconds, 15.0)
        let startedAt = await MainActor.run { SafetyGate.shared.confirmationStartedAt }
        XCTAssertNil(startedAt)

        let inPipe = Pipe()
        let outPipe = Pipe()
        let oversizedLine = String(repeating: "a", count: 200) + "\n"
        let validPing = #"{"jsonrpc":"2.0","id":7,"method":"ping"}"# + "\n"
        try inPipe.fileHandleForWriting.write(contentsOf: Data((oversizedLine + validPing).utf8))
        try inPipe.fileHandleForWriting.close()

        let handles = SendableHandlePair(input: inPipe.fileHandleForReading, output: outPipe.fileHandleForWriting)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                JarvisMCPServer.processStdio(input: handles.input, output: handles.output, maxLineBytes: 64)
                try? handles.output.close()
                cont.resume()
            }
        }

        let rawOut = (try? outPipe.fileHandleForReading.readToEnd()) ?? Data()
        let lines = String(decoding: rawOut, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines.count, 2, "Expected 1 error + 1 ping reply, got: \(lines)")

        let errObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        let errBody = try XCTUnwrap(errObj["error"] as? [String: Any])
        XCTAssertEqual(errBody["code"] as? Int, -32600)

        let pingObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(pingObj["id"] as? Int, 7)
        XCTAssertNotNil(pingObj["result"])
    }
}
