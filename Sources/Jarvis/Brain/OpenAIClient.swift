import CryptoKit
import Foundation
import os

/// OpenAI Responses API client with SSE & persistent WebSocket streaming tool-call execution,
/// zero-cost TLS pre-warming, stateless `store: false` requests, `detail: "original"` screenshots
/// (with automatic `"high"` fallback), optional Fast Mode (`service_tier: "fast"`), prompt caching
/// (`prompt_cache_key`), model-aware `reasoning.effort`, & telemetry.
public final class OpenAIClient: JarvisLLMClient, @unchecked Sendable {
    public static let shared = OpenAIClient()
    /// Same Responses API client, authenticated with a Sign in with ChatGPT token so requests use the
    /// user's ChatGPT plan. Plan rules: `store: false`, `stream: true`, no WebSocket, no `service_tier`,
    /// no `max_output_tokens` (see developers.openai.com/siwc/token-sharing-open-source/preview-limitations).
    public static let chatGPTPlan = OpenAIClient(chatGPTPlan: true)

    private static let endpointURL = URL(string: "https://api.openai.com/v1/responses")!
    fileprivate static let webSocketURL = URL(string: "wss://api.openai.com/v1/responses")!
    private static let defaultImageDetail = "original"

    private struct ClientConfig: Sendable {
        var useFastMode: Bool = false
        var useWebSocketMode: Bool = false
    }

    private let session: URLSession = LLMNetworking.makeHardenedSession(requestTimeout: 30, resourceTimeout: 60)
    private let configLock = OSAllocatedUnfairLock(initialState: ClientConfig())
    private let wsSession = OpenAIWebSocketSession()

    private let usesChatGPTPlan: Bool

    internal init(chatGPTPlan: Bool = false) {
        self.usesChatGPTPlan = chatGPTPlan
    }

    /// Swaps the placeholder key for a fresh ChatGPT access token (refreshing when near expiry).
    private func withPlanToken(_ payload: LLMRequestPayload, forceRefresh: Bool = false) async throws -> LLMRequestPayload {
        let token: String
        if forceRefresh {
            token = try await ChatGPTAuth.shared.forceRefresh()
        } else {
            token = try await ChatGPTAuth.shared.validAccessToken()
        }
        return LLMRequestPayload(
            systemPrompt: payload.systemPrompt,
            messages: payload.messages,
            tier: payload.tier,
            modelID: payload.modelID,
            apiKey: token,
            customBaseURL: payload.customBaseURL,
            reasoningEffort: payload.reasoningEffort
        )
    }

    /// Plan usage is covered by the ChatGPT subscription, so report $0 instead of API list prices.
    private static func zeroCost(_ result: LLMResponseResult) -> LLMResponseResult {
        guard let u = result.usage else { return result }
        return LLMResponseResult(
            plan: result.plan,
            latencyMs: result.latencyMs,
            modelUsed: result.modelUsed,
            usage: LLMTokenUsage(
                inputTokens: u.inputTokens,
                cachedReadTokens: u.cachedReadTokens,
                cacheWriteTokens: u.cacheWriteTokens,
                outputTokens: u.outputTokens,
                estimatedUSD: 0
            )
        )
    }

    /// Plan-mode request: always streamed over REST SSE; one refresh-and-retry on 401; plan errors mapped.
    private func executePlanUsingChatGPT(
        _ original: LLMRequestPayload,
        onActionReady: @escaping @Sendable (ActionStep) -> Void,
        onSayDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMResponseResult {
        var payload = try await withPlanToken(original)
        var refreshed = false
        let clock = ContinuousClock()
        let start = clock.now
        var currentEffort = payload.reasoningEffort.openAIValue(modelID: payload.modelID, tier: payload.tier)
        var currentDetail = Self.defaultImageDetail
        var retriedDetail = false
        var retriedEffort = false
        let hasImage = payload.messages.contains(where: \.hasImage)

        while true {
            do {
                let result = try await streamResponsesRequest(
                    payload: payload,
                    effortOverride: currentEffort,
                    imageDetailOverride: currentDetail,
                    fastMode: false,
                    start: start,
                    clock: clock,
                    onActionReady: onActionReady,
                    onSayDelta: onSayDelta
                )
                return Self.zeroCost(result)
            } catch LLMClientError.httpError(401, let errText) {
                if let mapped = ChatGPTPlanError.from(errText), !errText.contains("subscription_sharing_invalid_user") {
                    throw mapped
                }
                guard !refreshed else {
                    throw ChatGPTPlanError.from(errText) ?? ChatGPTAuthError.signInExpired
                }
                refreshed = true
                payload = try await withPlanToken(original, forceRefresh: true)
                continue
            } catch LLMClientError.httpError(400, let errText) {
                if !retriedDetail && hasImage && currentDetail == Self.defaultImageDetail && Self.isImageDetailError(errText) {
                    retriedDetail = true
                    currentDetail = "high"
                    continue
                }
                if !retriedEffort && (currentEffort == "xhigh" || currentEffort == "none") {
                    retriedEffort = true
                    currentEffort = currentEffort == "xhigh" ? "high" : "low"
                    continue
                }
                throw ChatGPTPlanError.from(errText) ?? LLMClientError.httpError(400, errText)
            } catch LLMClientError.httpError(let status, let errText) {
                throw ChatGPTPlanError.from(errText) ?? LLMClientError.httpError(status, errText)
            } catch LLMClientError.invalidResponse(let detail) {
                throw ChatGPTPlanError.from(detail) ?? LLMClientError.invalidResponse(detail)
            }
        }
    }

    /// When `true`, sends `"service_tier": "fast"` (2× token multiplier) on Responses API requests.
    public var useFastMode: Bool {
        get { configLock.withLock { $0.useFastMode } }
        set { configLock.withLock { $0.useFastMode = newValue } }
    }

    /// When `true`, streams via a persistent `wss://api.openai.com/v1/responses` session with
    /// connection-local `previous_response_id` chaining and transparent fallback to REST SSE.
    public var useWebSocketMode: Bool {
        get { configLock.withLock { $0.useWebSocketMode } }
        set {
            configLock.withLock { $0.useWebSocketMode = newValue }
            if !newValue {
                resetWebSocketSession()
            }
        }
    }

    /// Pricing multiplier applied when OpenAI Fast Mode (`service_tier: "fast"`) is active.
    public nonisolated static func fastModeMultiplier(enabled: Bool) -> Double {
        enabled ? 2.0 : 1.0
    }

    public func prewarmConnection() {
        LLMNetworking.prewarmStream(url: Self.endpointURL)
    }

    /// Cancels/closes any active Responses API WebSocket and clears `previous_response_id` / `syncedMessageCount`.
    public func resetWebSocketSession() {
        wsSession.resetSync()
        let ws = wsSession
        Task.detached(priority: .utility) {
            await ws.clearStateIfStale()
        }
    }

    /// Connects (if needed) and sends a `generate: false` `response.create` frame to prime the persistent
    /// WebSocket session, caching the returned `response.id` for the next turn's `previous_response_id`.
    public func prewarmWebSocket(apiKey: String, modelID: String, systemPrompt: String) async {
        guard useWebSocketMode, !apiKey.isEmpty, !modelID.isEmpty else { return }
        let fastMode = useFastMode
        let event = buildWebSocketPrewarmEvent(modelID: modelID, systemPrompt: systemPrompt, fastMode: fastMode)
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes, .sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        await wsSession.prewarm(
            apiKey: apiKey,
            modelID: modelID,
            systemPrompt: systemPrompt,
            fastMode: fastMode,
            eventJSON: json
        )
    }

    public func executePlan(_ payload: LLMRequestPayload) async throws -> LLMResponseResult {
        if usesChatGPTPlan {
            return try await executePlanUsingChatGPT(payload, onActionReady: { _ in }, onSayDelta: { _ in })
        }
        guard !payload.apiKey.isEmpty else { throw LLMClientError.missingAPIKey }

        let clock = ContinuousClock()
        let start = clock.now
        let fastMode = useFastMode
        let hasImage = payload.messages.contains(where: \.hasImage)

        var currentEffort = payload.reasoningEffort.openAIValue(modelID: payload.modelID, tier: payload.tier)
        var currentDetail = Self.defaultImageDetail
        var retriedDetail = false
        var retriedEffort = false
        var finalData: Data?

        while true {
            let (data, status) = try await sendResponsesRequest(
                payload: payload,
                effortOverride: currentEffort,
                imageDetailOverride: currentDetail,
                fastModeOverride: fastMode
            )
            if (200..<300).contains(status) {
                finalData = data
                break
            }
            let errText = LLMNetworking.scrubErrorBody(String(decoding: data, as: UTF8.self), secretKey: payload.apiKey)
            if status == 400 {
                if !retriedDetail && hasImage && currentDetail == Self.defaultImageDetail && Self.isImageDetailError(errText) {
                    retriedDetail = true
                    currentDetail = "high"
                    continue
                }
                if !retriedEffort && (currentEffort == "xhigh" || currentEffort == "none") {
                    retriedEffort = true
                    currentEffort = currentEffort == "xhigh" ? "high" : "low"
                    continue
                }
            }
            throw LLMClientError.httpError(status, errText)
        }

        let parsed = try parseResponsesAPIResponse(finalData ?? Data(), modelID: payload.modelID, fastMode: fastMode)
        let elapsed = start.duration(to: clock.now)
        let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)

        return LLMResponseResult(
            plan: parsed.plan,
            latencyMs: ms,
            modelUsed: payload.modelID,
            usage: parsed.usage
        )
    }

    public func executePlanStreaming(
        _ payload: LLMRequestPayload,
        onActionReady: @escaping @Sendable (ActionStep) -> Void
    ) async throws -> LLMResponseResult {
        try await executePlanStreaming(payload, onActionReady: onActionReady, onSayDelta: { _ in })
    }

    public func executePlanStreaming(
        _ payload: LLMRequestPayload,
        onActionReady: @escaping @Sendable (ActionStep) -> Void,
        onSayDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMResponseResult {
        if usesChatGPTPlan {
            return try await executePlanUsingChatGPT(payload, onActionReady: onActionReady, onSayDelta: onSayDelta)
        }
        guard !payload.apiKey.isEmpty else { throw LLMClientError.missingAPIKey }

        let clock = ContinuousClock()
        let start = clock.now
        let fastMode = useFastMode
        let hasImage = payload.messages.contains(where: \.hasImage)
        var currentEffort = payload.reasoningEffort.openAIValue(modelID: payload.modelID, tier: payload.tier)
        var currentDetail = Self.defaultImageDetail

        if useWebSocketMode {
            do {
                let parsed = try await wsSession.executeTurn(
                    payload: payload,
                    fastMode: fastMode,
                    effortOverride: currentEffort,
                    imageDetailOverride: currentDetail,
                    client: self,
                    onActionReady: onActionReady,
                    onSayDelta: onSayDelta
                )
                let elapsed = start.duration(to: clock.now)
                let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
                return LLMResponseResult(
                    plan: parsed.plan,
                    latencyMs: ms,
                    modelUsed: payload.modelID,
                    usage: parsed.usage
                )
            } catch is CancellationError {
                resetWebSocketSession()
                throw CancellationError()
            } catch let wsErr as WebSocketFallbackError {
                if wsErr.alreadyEmittedOutput {
                    throw wsErr.underlying
                }
                // Transparently fall back to REST SSE below.
            } catch {
                // Transparently fall back to REST SSE below.
            }
        }

        var retriedDetail = false
        var retriedEffort = false

        while true {
            do {
                return try await streamResponsesRequest(
                    payload: payload,
                    effortOverride: currentEffort,
                    imageDetailOverride: currentDetail,
                    fastMode: fastMode,
                    start: start,
                    clock: clock,
                    onActionReady: onActionReady,
                    onSayDelta: onSayDelta
                )
            } catch LLMClientError.httpError(400, let errText) {
                if !retriedDetail && hasImage && currentDetail == Self.defaultImageDetail && Self.isImageDetailError(errText) {
                    retriedDetail = true
                    currentDetail = "high"
                    continue
                }
                if !retriedEffort && (currentEffort == "xhigh" || currentEffort == "none") {
                    retriedEffort = true
                    currentEffort = currentEffort == "xhigh" ? "high" : "low"
                    continue
                }
                throw LLMClientError.httpError(400, errText)
            }
        }
    }

    private func streamResponsesRequest(
        payload: LLMRequestPayload,
        effortOverride: String,
        imageDetailOverride: String,
        fastMode: Bool,
        start: ContinuousClock.Instant,
        clock: ContinuousClock,
        onActionReady: @escaping @Sendable (ActionStep) -> Void,
        onSayDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMResponseResult {
        var body = buildRequestBody(
            messages: payload.messages,
            systemPrompt: payload.systemPrompt,
            modelID: payload.modelID,
            tier: payload.tier,
            reasoningEffort: payload.reasoningEffort,
            effortOverride: effortOverride,
            imageDetailOverride: imageDetailOverride,
            fastModeOverride: fastMode
        )
        body["stream"] = true

        var req = URLRequest(url: Self.endpointURL)
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = true
        req.setValue("Bearer \(payload.apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])

        let (status, chunkStream) = try await LLMNetworking.streamData(for: req)
        guard (200..<300).contains(status) else {
            let errBytes = await LLMNetworking.collectErrorBody(from: chunkStream, maxBytes: 4096)
            let errText = LLMNetworking.scrubErrorBody(String(decoding: errBytes, as: UTF8.self), secretKey: payload.apiKey)
            throw LLMClientError.httpError(status, errText)
        }

        var sseDecoder = SSELineDecoder()
        var accumulator = ResponsesStreamAccumulator()

        for try await chunk in chunkStream {
            if Task.isCancelled { throw CancellationError() }
            for data in sseDecoder.feedDataPayloads(chunk) {
                try accumulator.handleEvent(
                    data,
                    modelID: payload.modelID,
                    secretKey: payload.apiKey,
                    fastMode: fastMode,
                    onActionReady: onActionReady,
                    onSayDelta: onSayDelta
                )
            }
        }
        for data in sseDecoder.finishDataPayloads() {
            try accumulator.handleEvent(
                data,
                modelID: payload.modelID,
                secretKey: payload.apiKey,
                fastMode: fastMode,
                onActionReady: onActionReady,
                onSayDelta: onSayDelta
            )
        }

        let parsed = try accumulator.finalize(using: self, modelID: payload.modelID, fastMode: fastMode)
        let elapsed = start.duration(to: clock.now)
        let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)

        return LLMResponseResult(
            plan: parsed.plan,
            latencyMs: ms,
            modelUsed: payload.modelID,
            usage: parsed.usage
        )
    }

    private func sendResponsesRequest(
        payload: LLMRequestPayload,
        effortOverride: String? = nil,
        imageDetailOverride: String? = nil,
        fastModeOverride: Bool? = nil
    ) async throws -> (data: Data, status: Int) {
        let body = buildRequestBody(
            messages: payload.messages,
            systemPrompt: payload.systemPrompt,
            modelID: payload.modelID,
            tier: payload.tier,
            reasoningEffort: payload.reasoningEffort,
            effortOverride: effortOverride,
            imageDetailOverride: imageDetailOverride,
            fastModeOverride: fastModeOverride
        )
        var req = URLRequest(url: Self.endpointURL)
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = true
        req.setValue("Bearer \(payload.apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])

        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    public func buildRequestBody(
        _ payload: LLMRequestPayload,
        effortOverride: String? = nil,
        imageDetailOverride: String? = nil
    ) -> [String: Any] {
        buildRequestBody(
            messages: payload.messages,
            systemPrompt: payload.systemPrompt,
            modelID: payload.modelID,
            tier: payload.tier,
            reasoningEffort: payload.reasoningEffort,
            effortOverride: effortOverride,
            imageDetailOverride: imageDetailOverride
        )
    }

    /// Builds a `response.create` event frame for `wss://api.openai.com/v1/responses`.
    /// When `previousResponseID` is provided and `payload.messages.count > syncedMessageCount`,
    /// chains via `previous_response_id` and encodes only the new tail messages; otherwise omits
    /// `previous_response_id` and sends the full `input`.
    public func buildWebSocketCreateEvent(
        _ payload: LLMRequestPayload,
        previousResponseID: String? = nil,
        syncedMessageCount: Int = 0,
        effortOverride: String? = nil,
        imageDetailOverride: String? = nil
    ) -> [String: Any] {
        let canChain = (previousResponseID?.isEmpty == false)
            && syncedMessageCount >= 0
            && payload.messages.count > syncedMessageCount

        let messagesToEncode: ArraySlice<ConversationMessage> = canChain
            ? payload.messages.dropFirst(syncedMessageCount)
            : payload.messages[...]

        var event = buildRequestBody(
            messages: messagesToEncode,
            systemPrompt: payload.systemPrompt,
            modelID: payload.modelID,
            tier: payload.tier,
            reasoningEffort: payload.reasoningEffort,
            effortOverride: effortOverride,
            imageDetailOverride: imageDetailOverride
        )
        event["type"] = "response.create"
        if canChain, let prevID = previousResponseID {
            event["previous_response_id"] = prevID
        }
        return event
    }

    /// Builds a `generate: false` `response.create` warm-up event frame for WebSocket pre-warming.
    public func buildWebSocketPrewarmEvent(
        modelID: String,
        systemPrompt: String
    ) -> [String: Any] {
        buildWebSocketPrewarmEvent(modelID: modelID, systemPrompt: systemPrompt, fastMode: useFastMode)
    }

    private func buildWebSocketPrewarmEvent(
        modelID: String,
        systemPrompt: String,
        fastMode: Bool
    ) -> [String: Any] {
        var event: [String: Any] = [
            "type": "response.create",
            "generate": false,
            "model": modelID,
            "instructions": systemPrompt,
            "tools": Self.executeBatchTools,
            "tool_choice": ["type": "function", "name": "execute_batch"],
            "parallel_tool_calls": false,
            "store": false,
            "prompt_cache_key": "jarvis-desktop-v4"
        ]
        if fastMode {
            event["service_tier"] = "fast"
        }
        return event
    }

    fileprivate func serializeWebSocketCreateEvent(
        _ payload: LLMRequestPayload,
        previousResponseID: String?,
        syncedMessageCount: Int,
        effortOverride: String,
        imageDetailOverride: String,
        fastMode: Bool
    ) throws -> String {
        let canChain = (previousResponseID?.isEmpty == false)
            && syncedMessageCount >= 0
            && payload.messages.count > syncedMessageCount
        let messagesToEncode: ArraySlice<ConversationMessage> = canChain
            ? payload.messages.dropFirst(syncedMessageCount)
            : payload.messages[...]
        var event = buildRequestBody(
            messages: messagesToEncode,
            systemPrompt: payload.systemPrompt,
            modelID: payload.modelID,
            tier: payload.tier,
            reasoningEffort: payload.reasoningEffort,
            effortOverride: effortOverride,
            imageDetailOverride: imageDetailOverride,
            fastModeOverride: fastMode
        )
        event["type"] = "response.create"
        if canChain, let prevID = previousResponseID {
            event["previous_response_id"] = prevID
        }
        let data = try JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes, .sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else {
            throw LLMClientError.invalidResponse("Failed to encode OpenAI WebSocket frame")
        }
        return json
    }

    private func buildRequestBody<S: Collection>(
        messages: S,
        systemPrompt: String,
        modelID: String,
        tier: ModelTier,
        reasoningEffort: ReasoningEffortLevel,
        effortOverride: String?,
        imageDetailOverride: String?,
        fastModeOverride: Bool? = nil
    ) -> [String: Any] where S.Element == ConversationMessage {
        let imageDetail = imageDetailOverride ?? Self.defaultImageDetail
        var inputItems: [[String: Any]] = []
        inputItems.reserveCapacity(messages.count)

        for msg in messages {
            if msg.role == .assistant {
                inputItems.append([
                    "role": "assistant",
                    "content": [["type": "output_text", "text": msg.text]]
                ])
            } else {
                var content: [[String: Any]] = [
                    ["type": "input_text", "text": msg.text]
                ]
                if let b64 = msg.resolvedImageBase64() {
                    content.append([
                        "type": "input_image",
                        "image_url": "data:image/jpeg;base64,\(b64)",
                        "detail": imageDetail
                    ])
                }
                inputItems.append([
                    "role": "user",
                    "content": content
                ])
            }
        }

        var body: [String: Any] = [
            "model": modelID,
            "instructions": systemPrompt,
            "input": inputItems,
            "tools": Self.executeBatchTools,
            "tool_choice": ["type": "function", "name": "execute_batch"],
            "parallel_tool_calls": false,
            "max_output_tokens": 2048,
            "prompt_cache_key": "jarvis-desktop-v4",
            "store": false
        ]

        let effort = effortOverride ?? reasoningEffort.openAIValue(modelID: modelID, tier: tier)
        let maxOut = (effort == "high" || effort == "xhigh") ? 4096 : 2048
        body["max_output_tokens"] = maxOut
        body["reasoning"] = ["effort": effort]

        if usesChatGPTPlan {
            // ChatGPT plan route rejects these fields; streaming is set by the caller.
            body.removeValue(forKey: "max_output_tokens")
            return body
        }

        if fastModeOverride ?? useFastMode {
            body["service_tier"] = "fast"
        }

        return body
    }

    private static var executeBatchTools: [[String: Any]] {
        [
            [
                "type": "function",
                "name": "execute_batch",
                "description": "Execute batched macOS/web actions, draw on screen, and reply concisely when done.",
                "parameters": JarvisPrompts.executeBatchJSONSchema
            ]
        ]
    }

    private static func isImageDetailError(_ errorBody: String) -> Bool {
        let low = errorBody.lowercased()
        return low.contains("detail") || low.contains("original")
    }

    fileprivate static func messageDigest(_ msg: ConversationMessage) -> Int {
        var h = Hasher()
        h.combine(msg.role.rawValue)
        h.combine(msg.text)
        h.combine(msg.hasImage)
        h.combine(msg.imageWidth)
        h.combine(msg.imageHeight)
        if let b64 = msg.imageBase64 {
            h.combine(b64.count)
            h.combine(b64.prefix(32))
            h.combine(b64.suffix(32))
        } else if let jpg = msg.imageJPEG {
            h.combine(jpg.count)
            h.combine(jpg.prefix(16))
        }
        return h.finalize()
    }

    public func parseResponsesAPIOutput(_ data: Data) throws -> ModelPlanResponse {
        try parseResponsesAPIResponse(data, modelID: "gpt-6.1-terra").plan
    }

    public func parseResponsesAPIResponse(_ data: Data, modelID: String) throws -> (plan: ModelPlanResponse, usage: LLMTokenUsage?) {
        try parseResponsesAPIResponse(data, modelID: modelID, fastMode: false)
    }

    fileprivate func parseResponsesAPIResponse(
        _ data: Data,
        modelID: String,
        fastMode: Bool
    ) throws -> (plan: ModelPlanResponse, usage: LLMTokenUsage?) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMClientError.invalidResponse("Root is not JSON object")
        }

        let usage = Self.parseUsage(from: root, modelID: modelID, fastMode: fastMode)

        if let output = root["output"] as? [[String: Any]] {
            for item in output {
                if (item["type"] as? String) == "function_call",
                   let args = item["arguments"] as? String {
                    return (try JarvisPrompts.decodePlan(from: args), usage)
                }
            }
            for item in output {
                if let content = item["content"] as? [[String: Any]] {
                    for part in content {
                        if let txt = part["text"] as? String, !txt.isEmpty {
                            if let decoded = try? JarvisPrompts.decodePlan(from: txt) {
                                return (decoded, usage)
                            }
                            return (ModelPlanResponse(say: txt, actions: [], done: true), usage)
                        }
                    }
                }
            }
        }

        if let outText = root["output_text"] as? String, !outText.isEmpty {
            if let decoded = try? JarvisPrompts.decodePlan(from: outText) {
                return (decoded, usage)
            }
            return (ModelPlanResponse(say: outText, actions: [], done: true), usage)
        }

        throw LLMClientError.invalidResponse("No function_call or output text in Responses API payload")
    }

    fileprivate static func parseUsage(
        from root: [String: Any],
        modelID: String,
        fastMode: Bool = false
    ) -> LLMTokenUsage? {
        guard let u = root["usage"] as? [String: Any] else { return nil }
        let totalIn = (u["input_tokens"] as? NSNumber)?.intValue ?? 0
        let details = u["input_tokens_details"] as? [String: Any]
        let cachedRead = (details?["cached_tokens"] as? NSNumber)?.intValue ?? 0
        let uncachedIn = max(0, totalIn - cachedRead)
        let output = (u["output_tokens"] as? NSNumber)?.intValue ?? 0
        let baseUSD = JarvisPrompts.estimateCostUSD(
            modelID: modelID,
            uncachedInput: uncachedIn,
            cachedRead: cachedRead,
            output: output
        )
        return LLMTokenUsage(
            inputTokens: uncachedIn,
            cachedReadTokens: cachedRead,
            outputTokens: output,
            estimatedUSD: baseUSD * fastModeMultiplier(enabled: fastMode)
        )
    }
}

/// Shared incremental event accumulator used by both REST SSE and WebSocket Responses API transports.
private struct ResponsesStreamAccumulator {
    private var scanner = StreamingActionScanner()
    private var sayScanner = StreamingSayScanner()
    private var argBuffer = ""
    private var activeItemID: String?
    private var textBuffer = ""
    private var usage: LLMTokenUsage?
    private var completedObj: [String: Any]?

    private(set) var responseID: String?
    private(set) var emittedStreamingOutput = false
    private(set) var isTerminal = false

    mutating func handleEvent(
        _ data: Data,
        modelID: String,
        secretKey: String,
        fastMode: Bool,
        onActionReady: @escaping @Sendable (ActionStep) -> Void,
        onSayDelta: @escaping @Sendable (String) -> Void
    ) throws {
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let eventType = event["type"] as? String else {
            return
        }

        switch eventType {
        case "response.created":
            if let respObj = event["response"] as? [String: Any],
               let id = respObj["id"] as? String, !id.isEmpty {
                responseID = id
            }
        case "response.function_call_arguments.delta":
            let itemID = event["item_id"] as? String
            if activeItemID == nil, let itemID { activeItemID = itemID }
            if (activeItemID == nil || itemID == nil || itemID == activeItemID),
               let delta = event["delta"] as? String {
                argBuffer += delta
                for step in scanner.feed(delta) {
                    emittedStreamingOutput = true
                    onActionReady(step)
                }
                let sayDelta = sayScanner.feed(delta)
                if !sayDelta.isEmpty {
                    emittedStreamingOutput = true
                    onSayDelta(sayDelta)
                }
            }
        case "response.function_call_arguments.done":
            let itemID = event["item_id"] as? String
            if argBuffer.isEmpty, (activeItemID == nil || itemID == nil || itemID == activeItemID),
               let full = event["arguments"] as? String {
                argBuffer = full
            }
        case "response.output_text.delta":
            if let delta = event["delta"] as? String {
                textBuffer += delta
            }
        case "response.completed":
            isTerminal = true
            if let respObj = event["response"] as? [String: Any] {
                completedObj = respObj
                if let id = respObj["id"] as? String, !id.isEmpty {
                    responseID = id
                }
                usage = OpenAIClient.parseUsage(from: respObj, modelID: modelID, fastMode: fastMode)
            }
        case "response.failed":
            isTerminal = true
            let respObj = event["response"] as? [String: Any]
            let errObj = respObj?["error"] as? [String: Any]
            var errMsg = (errObj?["message"] as? String) ?? "OpenAI response failed"
            if let code = errObj?["code"] as? String, !code.isEmpty { errMsg = "\(code): \(errMsg)" }
            throw LLMClientError.invalidResponse(LLMNetworking.scrubErrorBody(errMsg, secretKey: secretKey))
        case "response.incomplete":
            isTerminal = true
            let respObj = event["response"] as? [String: Any]
            let reason = ((respObj?["incomplete_details"] as? [String: Any])?["reason"] as? String) ?? "incomplete"
            throw LLMClientError.invalidResponse("OpenAI response incomplete (\(reason))")
        case "error":
            isTerminal = true
            let nestedObj = event["error"] as? [String: Any]
            let nestedErr = nestedObj?["message"] as? String
            var errMsg = nestedErr ?? (event["message"] as? String) ?? "OpenAI stream error"
            if let code = (nestedObj?["code"] as? String) ?? (event["code"] as? String), !code.isEmpty {
                errMsg = "\(code): \(errMsg)"
            }
            throw LLMClientError.invalidResponse(LLMNetworking.scrubErrorBody(errMsg, secretKey: secretKey))
        default:
            break
        }
    }

    func finalize(
        using client: OpenAIClient,
        modelID: String,
        fastMode: Bool
    ) throws -> (plan: ModelPlanResponse, usage: LLMTokenUsage?) {
        var resolvedUsage = usage
        let plan: ModelPlanResponse
        if !argBuffer.isEmpty {
            plan = try JarvisPrompts.decodePlan(from: argBuffer)
        } else if let completedObj,
                  let data = try? JSONSerialization.data(withJSONObject: completedObj),
                  let parsed = try? client.parseResponsesAPIResponse(data, modelID: modelID, fastMode: fastMode) {
            plan = parsed.plan
            if resolvedUsage == nil { resolvedUsage = parsed.usage }
        } else if !textBuffer.isEmpty {
            plan = (try? JarvisPrompts.decodePlan(from: textBuffer)) ?? ModelPlanResponse(say: textBuffer, actions: [], done: true)
        } else {
            throw LLMClientError.invalidResponse("Empty OpenAI streaming response")
        }
        return (plan, resolvedUsage)
    }
}

private struct WebSocketFallbackError: Error {
    let underlying: Error
    let alreadyEmittedOutput: Bool
}

private struct SendableWSTask: @unchecked Sendable {
    let task: URLSessionWebSocketTask
}

private final class WebSocketCancellationSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var taskBox: SendableWSTask?

    var currentGeneration: UInt64 {
        lock.withLock { generation }
    }

    func attach(_ newTask: SendableWSTask, generation expectedGen: UInt64) -> Bool {
        lock.withLock {
            guard generation == expectedGen else { return false }
            taskBox = newTask
            return true
        }
    }

    func detach(_ target: SendableWSTask) {
        lock.withLock {
            if taskBox?.task === target.task {
                taskBox = nil
            }
        }
    }

    @discardableResult
    func bumpAndCancel(code: URLSessionWebSocketTask.CloseCode = .normalClosure) -> UInt64 {
        let (nextGen, oldTask): (UInt64, SendableWSTask?) = lock.withLock {
            generation &+= 1
            let old = taskBox
            taskBox = nil
            return (generation, old)
        }
        oldTask?.task.cancel(with: code, reason: nil)
        return nextGen
    }

    func cancel(matchingGeneration expectedGen: UInt64, code: URLSessionWebSocketTask.CloseCode = .goingAway) {
        let oldTask: SendableWSTask? = lock.withLock {
            guard generation == expectedGen else { return nil }
            generation &+= 1
            let old = taskBox
            taskBox = nil
            return old
        }
        oldTask?.task.cancel(with: code, reason: nil)
    }
}

/// Serialized persistent WebSocket session for `wss://api.openai.com/v1/responses`.
private actor OpenAIWebSocketSession {
    private let slot = WebSocketCancellationSlot()
    private var wsURLSession: URLSession?
    private var activeTask: URLSessionWebSocketTask?
    private var activeGeneration: UInt64 = 0
    private var previousResponseID: String?
    private var syncedMessageCount: Int = 0
    private var syncedMessageDigests: [Int] = []
    private var syncedSystemPrompt: String = ""
    private var syncedModelID: String = ""
    private var syncedFastMode: Bool = false
    private var syncedKeyDigest: Data = Data()
    private var lastActivityAt: CFAbsoluteTime = 0
    private var inFlight: Bool = false

    private static let maxIdleReuseSeconds: CFAbsoluteTime = 240.0
    private static let prewarmFreshSeconds: CFAbsoluteTime = 180.0
    private static let prewarmTimeoutNanoseconds: UInt64 = 5_000_000_000

    deinit {
        wsURLSession?.invalidateAndCancel()
    }

    nonisolated func resetSync() {
        slot.bumpAndCancel(code: .normalClosure)
    }

    func clearStateIfStale() {
        if slot.currentGeneration != activeGeneration {
            resetActorState(cancelTask: false)
        }
    }

    func prewarm(
        apiKey: String,
        modelID: String,
        systemPrompt: String,
        fastMode: Bool,
        eventJSON: String
    ) async {
        guard !inFlight, !apiKey.isEmpty else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let keyDigest = Data(SHA256.hash(data: Data(apiKey.utf8)))
        if slot.currentGeneration != activeGeneration {
            resetActorState(cancelTask: false)
        }
        if let existing = activeTask,
           existing.state == .running,
           previousResponseID != nil,
           syncedMessageCount == 0,
           syncedKeyDigest == keyDigest,
           syncedModelID == modelID,
           syncedSystemPrompt == systemPrompt,
           syncedFastMode == fastMode,
           (now - lastActivityAt) < Self.prewarmFreshSeconds {
            return
        }

        inFlight = true
        defer { inFlight = false }

        do {
            let (task, gen) = try ensureConnectedTask(apiKey: apiKey, keyDigest: keyDigest, now: now)
            let cancelSlot = self.slot
            let timeoutTask = Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: Self.prewarmTimeoutNanoseconds)
                guard !Task.isCancelled else { return }
                cancelSlot.cancel(matchingGeneration: gen, code: .goingAway)
            }
            defer { timeoutTask.cancel() }

            var capturedID: String?
            var completed = false

            try await withTaskCancellationHandler {
                try await task.send(.string(eventJSON))
                while !completed {
                    if Task.isCancelled { throw CancellationError() }
                    let msg = try await task.receive()
                    let frameData: Data
                    switch msg {
                    case .string(let text):
                        frameData = Data(text.utf8)
                    case .data(let data):
                        frameData = data
                    @unknown default:
                        continue
                    }
                    guard let obj = try? JSONSerialization.jsonObject(with: frameData) as? [String: Any],
                          let eventType = obj["type"] as? String else {
                        continue
                    }
                    if let resp = obj["response"] as? [String: Any],
                       let id = resp["id"] as? String, !id.isEmpty {
                        capturedID = id
                    }
                    switch eventType {
                    case "response.completed":
                        completed = true
                    case "response.failed", "response.incomplete", "error":
                        throw URLError(.badServerResponse)
                    default:
                        break
                    }
                }
            } onCancel: {
                cancelSlot.cancel(matchingGeneration: gen, code: .goingAway)
            }

            if completed,
               cancelSlot.currentGeneration == gen,
               task.state == .running,
               let id = capturedID, !id.isEmpty {
                previousResponseID = id
                syncedMessageCount = 0
                syncedMessageDigests = []
                syncedSystemPrompt = systemPrompt
                syncedModelID = modelID
                syncedFastMode = fastMode
                lastActivityAt = CFAbsoluteTimeGetCurrent()
            } else {
                resetActorState(cancelTask: true)
            }
        } catch {
            resetActorState(cancelTask: true)
        }
    }

    func executeTurn(
        payload: LLMRequestPayload,
        fastMode: Bool,
        effortOverride: String,
        imageDetailOverride: String,
        client: OpenAIClient,
        onActionReady: @escaping @Sendable (ActionStep) -> Void,
        onSayDelta: @escaping @Sendable (String) -> Void
    ) async throws -> (plan: ModelPlanResponse, usage: LLMTokenUsage?) {
        // Never interleave concurrent turns on a single WebSocket; let callers fall back to REST SSE.
        guard !inFlight else {
            throw WebSocketFallbackError(underlying: URLError(.resourceUnavailable), alreadyEmittedOutput: false)
        }
        inFlight = true
        defer { inFlight = false }

        let now = CFAbsoluteTimeGetCurrent()
        let keyDigest = Data(SHA256.hash(data: Data(payload.apiKey.utf8)))
        let digests = payload.messages.map(OpenAIClient.messageDigest)

        let task: URLSessionWebSocketTask
        let gen: UInt64
        do {
            (task, gen) = try ensureConnectedTask(apiKey: payload.apiKey, keyDigest: keyDigest, now: now)
        } catch {
            resetActorState(cancelTask: true)
            throw WebSocketFallbackError(underlying: error, alreadyEmittedOutput: false)
        }

        let canChain: Bool
        if let prev = previousResponseID,
           !prev.isEmpty,
           syncedSystemPrompt == payload.systemPrompt,
           syncedModelID == payload.modelID,
           syncedFastMode == fastMode,
           payload.messages.count > syncedMessageCount,
           syncedMessageCount == syncedMessageDigests.count,
           digests.prefix(syncedMessageCount).elementsEqual(syncedMessageDigests) {
            canChain = true
        } else {
            canChain = false
            previousResponseID = nil
            syncedMessageCount = 0
            syncedMessageDigests.removeAll(keepingCapacity: true)
        }

        let prevIDToSend = canChain ? previousResponseID : nil
        let syncedCountToSend = canChain ? syncedMessageCount : 0
        let jsonString: String
        do {
            jsonString = try client.serializeWebSocketCreateEvent(
                payload,
                previousResponseID: prevIDToSend,
                syncedMessageCount: syncedCountToSend,
                effortOverride: effortOverride,
                imageDetailOverride: imageDetailOverride,
                fastMode: fastMode
            )
        } catch {
            resetActorState(cancelTask: true)
            throw WebSocketFallbackError(underlying: error, alreadyEmittedOutput: false)
        }

        var accumulator = ResponsesStreamAccumulator()
        let cancelSlot = self.slot

        do {
            try await withTaskCancellationHandler {
                try await task.send(.string(jsonString))
                while !accumulator.isTerminal {
                    if Task.isCancelled { throw CancellationError() }
                    let message = try await task.receive()
                    let frameData: Data
                    switch message {
                    case .string(let text):
                        frameData = Data(text.utf8)
                    case .data(let data):
                        frameData = data
                    @unknown default:
                        continue
                    }
                    try accumulator.handleEvent(
                        frameData,
                        modelID: payload.modelID,
                        secretKey: payload.apiKey,
                        fastMode: fastMode,
                        onActionReady: onActionReady,
                        onSayDelta: onSayDelta
                    )
                }
            } onCancel: {
                cancelSlot.cancel(matchingGeneration: gen, code: .goingAway)
            }

            let parsed = try accumulator.finalize(using: client, modelID: payload.modelID, fastMode: fastMode)
            if cancelSlot.currentGeneration == gen,
               task.state == .running,
               let nextID = accumulator.responseID, !nextID.isEmpty {
                previousResponseID = nextID
                syncedMessageCount = payload.messages.count
                syncedMessageDigests = digests
                syncedSystemPrompt = payload.systemPrompt
                syncedModelID = payload.modelID
                syncedFastMode = fastMode
                lastActivityAt = CFAbsoluteTimeGetCurrent()
            } else {
                resetActorState(cancelTask: false)
            }
            return parsed
        } catch {
            let emitted = accumulator.emittedStreamingOutput
            resetActorState(cancelTask: true)
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            throw WebSocketFallbackError(underlying: error, alreadyEmittedOutput: emitted)
        }
    }

    private func ensureConnectedTask(
        apiKey: String,
        keyDigest: Data,
        now: CFAbsoluteTime
    ) throws -> (task: URLSessionWebSocketTask, generation: UInt64) {
        if slot.currentGeneration != activeGeneration {
            resetActorState(cancelTask: false)
        }
        if let existing = activeTask,
           existing.state == .running,
           syncedKeyDigest == keyDigest,
           (now - lastActivityAt) < Self.maxIdleReuseSeconds {
            return (existing, activeGeneration)
        }

        resetActorState(cancelTask: true)

        let urlSession: URLSession
        if let existingSession = wsURLSession {
            urlSession = existingSession
        } else {
            // Hardened ephemeral session (TLS 1.2+, strict no-redirect); 1h resource cap matches OpenAI WS limit.
            let created = LLMNetworking.makeHardenedSession(requestTimeout: 30, resourceTimeout: 3600)
            wsURLSession = created
            urlSession = created
        }

        var req = URLRequest(url: OpenAIClient.webSocketURL)
        req.timeoutInterval = 30
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let newTask = urlSession.webSocketTask(with: req)
        newTask.maximumMessageSize = 16 * 1024 * 1024
        let gen = slot.currentGeneration
        guard slot.attach(SendableWSTask(task: newTask), generation: gen) else {
            newTask.cancel(with: .goingAway, reason: nil)
            throw CancellationError()
        }
        newTask.resume()
        activeTask = newTask
        activeGeneration = gen
        syncedKeyDigest = keyDigest
        lastActivityAt = now
        return (newTask, gen)
    }

    private func resetActorState(cancelTask: Bool) {
        if cancelTask {
            slot.bumpAndCancel(code: .normalClosure)
        } else if let existing = activeTask {
            slot.detach(SendableWSTask(task: existing))
            existing.cancel(with: .normalClosure, reason: nil)
        }
        activeTask = nil
        activeGeneration = slot.currentGeneration
        previousResponseID = nil
        syncedMessageCount = 0
        syncedMessageDigests.removeAll(keepingCapacity: true)
        syncedSystemPrompt = ""
        syncedModelID = ""
        syncedFastMode = false
        syncedKeyDigest = Data()
        lastActivityAt = 0
    }
}
