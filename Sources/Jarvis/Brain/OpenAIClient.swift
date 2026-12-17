import Foundation

/// OpenAI Responses API client with SSE streaming tool-call execution, zero-cost TLS pre-warming,
/// cached base64 images, prompt caching (`prompt_cache_key`), model-aware `reasoning.effort`, & telemetry.
public final class OpenAIClient: JarvisLLMClient, @unchecked Sendable {
    public static let shared = OpenAIClient()

    private static let endpointURL = URL(string: "https://api.openai.com/v1/responses")!
    private let session: URLSession = LLMNetworking.makeHardenedSession(requestTimeout: 30, resourceTimeout: 60)

    private init() {}

    public func prewarmConnection() {
        LLMNetworking.prewarmStream(url: Self.endpointURL)
    }

    public func executePlan(_ payload: LLMRequestPayload) async throws -> LLMResponseResult {
        guard !payload.apiKey.isEmpty else { throw LLMClientError.missingAPIKey }

        let clock = ContinuousClock()
        let start = clock.now

        let effort = payload.reasoningEffort.openAIValue(modelID: payload.modelID, tier: payload.tier)
        let (data, status) = try await sendResponsesRequest(payload: payload, effortOverride: effort)

        let finalData: Data
        if status == 400 && (effort == "xhigh" || effort == "none") {
            let fallback = effort == "xhigh" ? "high" : "low"
            let retry = try await sendResponsesRequest(payload: payload, effortOverride: fallback)
            guard (200..<300).contains(retry.status) else {
                let errText = LLMNetworking.scrubErrorBody(String(decoding: retry.data, as: UTF8.self), secretKey: payload.apiKey)
                throw LLMClientError.httpError(retry.status, errText)
            }
            finalData = retry.data
        } else if (200..<300).contains(status) {
            finalData = data
        } else {
            let errText = LLMNetworking.scrubErrorBody(String(decoding: data, as: UTF8.self), secretKey: payload.apiKey)
            throw LLMClientError.httpError(status, errText)
        }

        let parsed = try parseResponsesAPIResponse(finalData, modelID: payload.modelID)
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
        guard !payload.apiKey.isEmpty else { throw LLMClientError.missingAPIKey }

        let clock = ContinuousClock()
        let start = clock.now
        let effort = payload.reasoningEffort.openAIValue(modelID: payload.modelID, tier: payload.tier)

        do {
            return try await streamResponsesRequest(
                payload: payload,
                effortOverride: effort,
                start: start,
                clock: clock,
                onActionReady: onActionReady,
                onSayDelta: onSayDelta
            )
        } catch LLMClientError.httpError(400, _) where effort == "xhigh" || effort == "none" {
            let fallback = effort == "xhigh" ? "high" : "low"
            return try await streamResponsesRequest(
                payload: payload,
                effortOverride: fallback,
                start: start,
                clock: clock,
                onActionReady: onActionReady,
                onSayDelta: onSayDelta
            )
        }
    }

    private func streamResponsesRequest(
        payload: LLMRequestPayload,
        effortOverride: String,
        start: ContinuousClock.Instant,
        clock: ContinuousClock,
        onActionReady: @escaping @Sendable (ActionStep) -> Void,
        onSayDelta: @escaping @Sendable (String) -> Void
    ) async throws -> LLMResponseResult {
        var body = buildRequestBody(payload, effortOverride: effortOverride)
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
        var scanner = StreamingActionScanner()
        var sayScanner = StreamingSayScanner()
        var argBuffer = ""
        var activeItemID: String? = nil
        var textBuffer = ""
        var usage: LLMTokenUsage?
        var completedObj: [String: Any]?

        func handleSSEPayload(_ data: Data) throws {
            guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let eventType = event["type"] as? String else {
                return
            }

            switch eventType {
            case "response.function_call_arguments.delta":
                let itemID = event["item_id"] as? String
                if activeItemID == nil, let itemID { activeItemID = itemID }
                if (activeItemID == nil || itemID == nil || itemID == activeItemID),
                   let delta = event["delta"] as? String {
                    argBuffer += delta
                    for step in scanner.feed(delta) {
                        onActionReady(step)
                    }
                    let sayDelta = sayScanner.feed(delta)
                    if !sayDelta.isEmpty {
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
                if let respObj = event["response"] as? [String: Any] {
                    completedObj = respObj
                    usage = Self.parseUsage(from: respObj, modelID: payload.modelID)
                }
            case "response.failed":
                let respObj = event["response"] as? [String: Any]
                let errObj = respObj?["error"] as? [String: Any]
                let errMsg = (errObj?["message"] as? String) ?? "OpenAI response failed"
                throw LLMClientError.invalidResponse(LLMNetworking.scrubErrorBody(errMsg, secretKey: payload.apiKey))
            case "response.incomplete":
                let respObj = event["response"] as? [String: Any]
                let reason = ((respObj?["incomplete_details"] as? [String: Any])?["reason"] as? String) ?? "incomplete"
                throw LLMClientError.invalidResponse("OpenAI response incomplete (\(reason))")
            case "error":
                let nestedErr = (event["error"] as? [String: Any])?["message"] as? String
                let errMsg = nestedErr ?? (event["message"] as? String) ?? "OpenAI stream error"
                throw LLMClientError.invalidResponse(LLMNetworking.scrubErrorBody(errMsg, secretKey: payload.apiKey))
            default:
                break
            }
        }

        for try await chunk in chunkStream {
            if Task.isCancelled { throw CancellationError() }
            for data in sseDecoder.feedDataPayloads(chunk) {
                try handleSSEPayload(data)
            }
        }
        for data in sseDecoder.finishDataPayloads() {
            try handleSSEPayload(data)
        }

        let plan: ModelPlanResponse
        if !argBuffer.isEmpty {
            plan = try JarvisPrompts.decodePlan(from: argBuffer)
        } else if let completedObj,
                  let data = try? JSONSerialization.data(withJSONObject: completedObj),
                  let parsed = try? parseResponsesAPIResponse(data, modelID: payload.modelID) {
            plan = parsed.plan
            if usage == nil { usage = parsed.usage }
        } else if !textBuffer.isEmpty {
            plan = (try? JarvisPrompts.decodePlan(from: textBuffer)) ?? ModelPlanResponse(say: textBuffer, actions: [], done: true)
        } else {
            throw LLMClientError.invalidResponse("Empty OpenAI streaming response")
        }

        let elapsed = start.duration(to: clock.now)
        let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)

        return LLMResponseResult(
            plan: plan,
            latencyMs: ms,
            modelUsed: payload.modelID,
            usage: usage
        )
    }

    private func sendResponsesRequest(
        payload: LLMRequestPayload,
        effortOverride: String? = nil
    ) async throws -> (data: Data, status: Int) {
        let body = buildRequestBody(payload, effortOverride: effortOverride)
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

    public func buildRequestBody(_ payload: LLMRequestPayload, effortOverride: String? = nil) -> [String: Any] {
        var inputItems: [[String: Any]] = []
        inputItems.reserveCapacity(payload.messages.count)

        for msg in payload.messages {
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
                        "detail": "auto"
                    ])
                }
                inputItems.append([
                    "role": "user",
                    "content": content
                ])
            }
        }

        var body: [String: Any] = [
            "model": payload.modelID,
            "instructions": payload.systemPrompt,
            "input": inputItems,
            "tools": [
                [
                    "type": "function",
                    "name": "execute_batch",
                    "description": "Execute batched macOS/web actions, draw on screen, and reply concisely when done.",
                    "parameters": JarvisPrompts.executeBatchJSONSchema
                ]
            ],
            "tool_choice": ["type": "function", "name": "execute_batch"],
            "parallel_tool_calls": false,
            "max_output_tokens": 2048,
            "prompt_cache_key": "jarvis-desktop-v4"
        ]

        let effort = effortOverride ?? payload.reasoningEffort.openAIValue(modelID: payload.modelID, tier: payload.tier)
        let maxOut = (effort == "high" || effort == "xhigh") ? 4096 : 2048
        body["max_output_tokens"] = maxOut
        body["reasoning"] = ["effort": effort]

        return body
    }

    public func parseResponsesAPIOutput(_ data: Data) throws -> ModelPlanResponse {
        try parseResponsesAPIResponse(data, modelID: "gpt-6.1-terra").plan
    }

    public func parseResponsesAPIResponse(_ data: Data, modelID: String) throws -> (plan: ModelPlanResponse, usage: LLMTokenUsage?) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMClientError.invalidResponse("Root is not JSON object")
        }

        let usage = Self.parseUsage(from: root, modelID: modelID)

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

    private static func parseUsage(from root: [String: Any], modelID: String) -> LLMTokenUsage? {
        guard let u = root["usage"] as? [String: Any] else { return nil }
        let totalIn = (u["input_tokens"] as? NSNumber)?.intValue ?? 0
        let details = u["input_tokens_details"] as? [String: Any]
        let cachedRead = (details?["cached_tokens"] as? NSNumber)?.intValue ?? 0
        let uncachedIn = max(0, totalIn - cachedRead)
        let output = (u["output_tokens"] as? NSNumber)?.intValue ?? 0
        let usd = JarvisPrompts.estimateCostUSD(
            modelID: modelID,
            uncachedInput: uncachedIn,
            cachedRead: cachedRead,
            output: output
        )
        return LLMTokenUsage(
            inputTokens: uncachedIn,
            cachedReadTokens: cachedRead,
            outputTokens: output,
            estimatedUSD: usd
        )
    }
}
