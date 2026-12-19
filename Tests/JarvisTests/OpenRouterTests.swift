import Foundation
import XCTest
@testable import JarvisCore

final class OpenRouterTests: XCTestCase {
    func testCatalogIncludesInteractiveVisionToolsAndSearchesIDsAndNames() throws {
        let data = Data("""
        {"data":[
            {"id":"vendor/bright", "name":"Vision Plus", "architecture":{"input_modalities":["text","image"],"output_modalities":["text"]}, "supported_parameters":["tools"]},
            {"id":"vendor/bright", "architecture":{"input_modalities":["image"],"output_modalities":["text"]}, "supported_parameters":["tools"]},
            {"id":"vendor/bright:batch", "architecture":{"input_modalities":["image"],"output_modalities":["text"]}, "supported_parameters":["tools"]},
            {"id":"chat", "architecture":{"input_modalities":["text"],"output_modalities":["text"]}, "supported_parameters":["tools"]},
            {"id":"draw", "architecture":{"input_modalities":["image"],"output_modalities":["image"]}, "supported_parameters":["tools"]},
            {"id":"vision", "architecture":{"input_modalities":["image"],"output_modalities":["text"]}, "supported_parameters":[]},
            {"id":"incomplete"}
        ]}
        """.utf8)
        let models = try OpenRouterCatalog.models(from: data)
        XCTAssertEqual(models.map(\.id), ["vendor/bright"])
        let model = try XCTUnwrap(models.first)
        XCTAssertTrue(model.matches("VISION"))
        XCTAssertTrue(model.matches("vendor/BRIGHT"))
        XCTAssertFalse(model.matches("other"))
    }

    func testOpenRouterNeedsItsOwnKey() {
        func needsSetup(routerKey: Bool, otherKeys: Bool) -> Bool {
            JarvisAppDelegate.needsSetup(
                providerChoice: .openRouter,
                hasAnthropicKey: otherKeys, hasOpenAIKey: otherKeys, hasCustomKey: otherKeys,
                hasOpenRouterKey: routerKey,
                customBaseURL: "http://localhost:11434/v1", customModelID: "local",
                hasAccessibility: true, hasScreenRecording: true
            )
        }

        XCTAssertTrue(needsSetup(routerKey: false, otherKeys: true))
        XCTAssertFalse(needsSetup(routerKey: true, otherKeys: false))
        XCTAssertNotEqual(KeychainStore.Account.openRouter, .custom)
        XCTAssertEqual(CustomOpenAIClient.resolvedEndpointURL(from: OpenRouterCatalog.baseURL)?.absoluteString,
                       "https://openrouter.ai/api/v1/chat/completions")
    }
}
