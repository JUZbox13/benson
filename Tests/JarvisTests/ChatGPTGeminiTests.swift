import Foundation
import XCTest
@testable import JarvisCore

final class ChatGPTGeminiTests: XCTestCase {
    func testChatGPTModelListKeepsListedSlugs() {
        let data = Data("""
        {"models":[
          {"slug":"gpt-6.1-sol","display_name":"GPT-6.1 Sol","visibility":"list"},
          {"slug":"hidden-model","display_name":"Hidden","visibility":"hide"},
          {"slug":"gpt-6.1-sol","display_name":"dup","visibility":"list"},
          {"display_name":"no slug","visibility":"list"}
        ]}
        """.utf8)
        let models = ChatGPTAuth.parseModels(data)
        XCTAssertEqual(models.map(\.id), ["gpt-6.1-sol"])
        XCTAssertEqual(models.first?.name, "GPT-6.1 Sol")
    }

    func testChatGPTModelListFallsBackToDataShape() {
        let data = Data(#"{"data":[{"id":"a"},{"id":"b"}]}"#.utf8)
        XCTAssertEqual(ChatGPTAuth.parseModels(data).map(\.id), ["a", "b"])
    }

    func testPKCEHelpersAreURLSafe() {
        let v = ChatGPTAuth.randomURLSafe(bytes: 48)
        XCTAssertFalse(v.contains("+") || v.contains("/") || v.contains("="))
        XCTAssertGreaterThanOrEqual(v.count, 43)
        let round = ChatGPTAuth.base64URLDecode(ChatGPTAuth.base64URL(Data([0xfb, 0xff, 0x00, 0x10])))
        XCTAssertEqual(round, Data([0xfb, 0xff, 0x00, 0x10]))
    }

    func testFormBodyEncodesReservedCharacters() {
        let body = String(decoding: ChatGPTAuth.formBody(["redirect_uri": "http://127.0.0.1:5/auth/callback", "a": "x y"]), as: UTF8.self)
        XCTAssertEqual(body, "a=x%20y&redirect_uri=http%3A%2F%2F127.0.0.1%3A5%2Fauth%2Fcallback")
    }

    func testPlanErrorsMapToFriendlyMessages() {
        XCTAssertNotNil(ChatGPTPlanError.from("subscription_sharing_usage_limit_exceeded: limit"))
        XCTAssertNotNil(ChatGPTPlanError.from(#"{"error":{"code":"subscription_sharing_user_not_eligible"}}"#))
        XCTAssertNil(ChatGPTPlanError.from("some other error"))
    }

    func testHostIDIsStableURN() {
        let first = ChatGPTAuth.hostID()
        XCTAssertTrue(first.hasPrefix("urn:uuid:"))
        XCTAssertEqual(first, ChatGPTAuth.hostID())
    }

    func testGeminiCatalogFiltersToChatModels() throws {
        let data = Data("""
        {"object":"list","data":[
          {"id":"models/gemini-3.8-flash","object":"model"},
          {"id":"models/gemini-3.8-flash-tts","object":"model"},
          {"id":"models/gemini-embedding-001","object":"model"},
          {"id":"models/gemini-3.1-flash-image","object":"model"},
          {"id":"models/imagen-4","object":"model"},
          {"id":"models/gemini-3.6-flash","object":"model"}
        ]}
        """.utf8)
        let ids = try GeminiCatalog.models(from: data).map(\.id)
        XCTAssertEqual(ids, ["gemini-3.8-flash", "gemini-3.6-flash"])
    }

    func testGeminiUsesThousandGridAndCompatEndpoint() {
        XCTAssertEqual(ModelCoordinateSpace.auto.resolved(modelID: GeminiCatalog.defaultModel, baseURL: GeminiCatalog.baseURL), .normalized1000)
        XCTAssertEqual(CustomOpenAIClient.resolvedEndpointURL(from: GeminiCatalog.baseURL)?.absoluteString,
                       "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")
    }

    func testNewProvidersNeedTheirOwnCredentials() {
        func needs(_ choice: LLMProviderChoice, gemini: Bool, plan: Bool) -> Bool {
            JarvisAppDelegate.needsSetup(
                providerChoice: choice,
                hasAnthropicKey: true, hasOpenAIKey: true, hasCustomKey: true,
                hasGeminiKey: gemini, hasChatGPTPlan: plan,
                customBaseURL: "", customModelID: "",
                hasAccessibility: true, hasScreenRecording: true
            )
        }
        XCTAssertTrue(needs(.gemini, gemini: false, plan: true))
        XCTAssertFalse(needs(.gemini, gemini: true, plan: false))
        XCTAssertTrue(needs(.chatGPT, gemini: true, plan: false))
        XCTAssertFalse(needs(.chatGPT, gemini: false, plan: true))
    }
}
