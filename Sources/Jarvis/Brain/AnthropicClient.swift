import Foundation

/// Anthropic Messages API client tuned for maximum speed & lowest cost:
/// - SSE streaming tool-call execution (`"stream": true`): fires `onActionReady` as each action JSON closes
/// - Zero-cost TLS 1.3 pre-warming (`prewarmConnection`) on speech onset
/// - Cached base64 images + multi-turn ephemeral prompt caching (90% cache read discount)
/// - Explicit `output_config.effort` tuning (`low` default on Haiku 5.5) with automatic `max -> high` fallback
public final class AnthropicClient: JarvisLLMClient, @unchecked Sendable {
    public static let shared = AnthropicClient()

    /// Standard Anthropic ephemeral message-breakpoint prompt cache TTL (5 minutes).
    public nonisolated static let messageCacheTTLSeconds: TimeInterval = 300

    private static let endpointURL = URL(string: "https://api.anthropic.com/v1/messages")!
    private let session: URLSession = LLMNetworking.makeHardenedSession(requestTimeout: 30, resourceTimeout: 60)

    private init() {}

    public func prewarmConnection() {
        LLMNetworking.prewarmStream(url: Self.endpointURL)
    }

    public func executePlan(_ payload: LLMRequestPayload) async throws -> LLMResponseResult {
        guard !payload.apiKey.isEmpty else { throw LLMClientError.missingAPIKey }

        let clock = ContinuousClock()
        let start = clock.now

        let effort = payload.reasoningEffort.anthropicValue(modelID: payload.modelID, tier: payload.tier)
        let (data, status) = try await sendMessagesRequest(payload: payload, effortOverride: effort)

        let finalData: Data
        if status == 400 && effort == "max" {
            let retry = try await sendMessagesRequest(payload: payload, effortOverride: "high")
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

        let parsed = try parseMessagesAPIResponse(finalData, modelID: payload.modelID)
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
        let effort = payload.reasoningEffort.anthropicValue(modelID: payload.modelID, tier: payload.tier)

        do {
            return try await streamMessagesRequest(
                payload: payload,
                effortOverride: effort,
                start: start,
                clock: clock,
                onActionReady: onActionReady,
                onSayDelta: onSayDelta
            )
        } catch LLMClientError.httpError(400, _) where effort == "max" {
            return try await streamMessagesRequest(
                payload: payload,
                effortOverride: "high",
                start: start,
                clock: clock,
                onActionReady: onActionReady,
                onSayDelta: onSayDelta
            )
        }
    }

    private func streamMessagesRequest(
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
        req.setValue(payload.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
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
        var toolJSONBuffer = ""
        var activeToolBlockIndex: Int? = nil
        var textBuffer = ""
        var uncachedIn = 0
        var cacheRead = 0
        var cacheWrite = 0
        var outputTokens = 0
        var sawUsage = false

        func handleSSEPayload(_ data: Data) throws {
            guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let eventType = event["type"] as? String else {
                return
            }

            switch eventType {
            case "message_start":
                if let message = event["message"] as? [String: Any],
                   let u = message["usage"] as? [String: Any] {
                    sawUsage = true
                    uncachedIn = (u["input_tokens"] as? NSNumber)?.intValue ?? uncachedIn
                    cacheRead = (u["cache_read_input_tokens"] as? NSNumber)?.intValue ?? cacheRead
                    cacheWrite = (u["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? cacheWrite
                    outputTokens = (u["output_tokens"] as? NSNumber)?.intValue ?? outputTokens
                }

            case "content_block_start":
                if activeToolBlockIndex == nil,
                   let idx = (event["index"] as? NSNumber)?.intValue,
                   let block = event["content_block"] as? [String: Any],
                   (block["type"] as? String) == "tool_use" {
                    activeToolBlockIndex = idx
                }

            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any],
                   let deltaType = delta["type"] as? String {
                    let blockIdx = (event["index"] as? NSNumber)?.intValue
                    if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
                        if activeToolBlockIndex == nil || blockIdx == nil || blockIdx == activeToolBlockIndex {
                            toolJSONBuffer += partial
                            for step in scanner.feed(partial) {
                                onActionReady(step)
                            }
                            let sayDelta = sayScanner.feed(partial)
                            if !sayDelta.isEmpty {
                                onSayDelta(sayDelta)
                            }
                        }
                    } else if deltaType == "text_delta", let txt = delta["text"] as? String {
                        textBuffer += txt
                    }
                }

            case "message_delta":
                if let u = event["usage"] as? [String: Any] {
                    sawUsage = true
                    if let out = (u["output_tokens"] as? NSNumber)?.intValue {
                        outputTokens = out
                    }
                }
                if let delta = event["delta"] as? [String: Any],
                   (delta["stop_reason"] as? String) == "max_tokens" {
                    throw LLMClientError.invalidResponse("Anthropic response truncated at max_tokens")
                }

            case "error":
                let errDict = event["error"] as? [String: Any]
                let msg = (errDict?["message"] as? String) ?? "Anthropic stream error"
                throw LLMClientError.invalidResponse(LLMNetworking.scrubErrorBody(msg, secretKey: payload.apiKey))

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
        if !toolJSONBuffer.isEmpty {
            plan = try JarvisPrompts.decodePlan(from: toolJSONBuffer)
        } else if !textBuffer.isEmpty {
            plan = (try? JarvisPrompts.decodePlan(from: textBuffer)) ?? ModelPlanResponse(say: textBuffer, actions: [], done: true)
        } else {
            throw LLMClientError.invalidResponse("Empty Anthropic streaming response")
        }

        let usage: LLMTokenUsage? = sawUsage ? LLMTokenUsage(
            inputTokens: uncachedIn + cacheWrite,
            cachedReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            outputTokens: outputTokens,
            estimatedUSD: JarvisPrompts.estimateCostUSD(
                modelID: payload.modelID,
                uncachedInput: uncachedIn,
                cachedRead: cacheRead,
                cacheWrite: cacheWrite,
                output: outputTokens
            )
        ) : nil

        let elapsed = start.duration(to: clock.now)
        let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)

        return LLMResponseResult(
            plan: plan,
            latencyMs: ms,
            modelUsed: payload.modelID,
            usage: usage
        )
    }

    private func sendMessagesRequest(
        payload: LLMRequestPayload,
        effortOverride: String? = nil
    ) async throws -> (data: Data, status: Int) {
        let body = buildRequestBody(payload, effortOverride: effortOverride)
        var req = URLRequest(url: Self.endpointURL)
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = true
        req.setValue(payload.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])

        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    public func buildRequestBody(_ payload: LLMRequestPayload, effortOverride: String? = nil) -> [String: Any] {
        let normalized = Self.normalizeAlternatingMessages(payload.messages)
        let cacheIdx = normalized.isEmpty ? -1 : normalized.count - 1

        var apiMessages: [[String: Any]] = []
        apiMessages.reserveCapacity(normalized.count)

        for (idx, msg) in normalized.enumerated() {
            // Order user blocks strictly as [text, image] so text prefixes cache cleanly across turns
            var blocks: [[String: Any]] = [
                [
                    "type": "text",
                    "text": msg.text
                ]
            ]
            if let b64 = msg.resolvedImageBase64() {
                blocks.append([
                    "type": "image",
                    "source": [
                        "type": "base64",
                        "media_type": "image/jpeg",
                        "data": b64
                    ]
                ])
            }
            if idx == cacheIdx {
                blocks[blocks.count - 1]["cache_control"] = ["type": "ephemeral"]
            }
            apiMessages.append([
                "role": msg.role.rawValue,
                "content": blocks
            ])
        }

        let effort = effortOverride ?? payload.reasoningEffort.anthropicValue(modelID: payload.modelID, tier: payload.tier)
        let maxTokens = (effort == "high" || effort == "max") ? 4096 : 2048

        return [
            "model": payload.modelID,
            "max_tokens": maxTokens,
            "output_config": [
                "effort": effort
            ],
            "system": [
                [
                    "type": "text",
                    "text": payload.systemPrompt,
                    "cache_control": ["type": "ephemeral", "ttl": "1h"]
                ]
            ],
            "tools": [
                [
                    "name": "execute_batch",
                    "description": "Execute batched macOS/web actions, draw on screen, and reply concisely when done.",
                    "input_schema": JarvisPrompts.executeBatchJSONSchema
                ]
            ],
            "tool_choice": ["type": "tool", "name": "execute_batch", "disable_parallel_tool_use": true],
            "messages": apiMessages
        ]
    }

    /// Anthropic requires strictly alternating user/assistant messages starting with `user`.
    private static func normalizeAlternatingMessages(_ input: [ConversationMessage]) -> [ConversationMessage] {
        var result: [ConversationMessage] = []
        for msg in input {
            if result.isEmpty && msg.role == .assistant {
                continue
            }
            if let last = result.last, last.role == msg.role {
                var merged = last
                merged.text = last.text + "\n\n" + msg.text
                if msg.hasImage {
                    merged.imageJPEG = msg.imageJPEG
                    merged.imageBase64 = msg.imageBase64
                    merged.imageWidth = msg.imageWidth
                    merged.imageHeight = msg.imageHeight
                }
                result[result.count - 1] = merged
            } else {
                result.append(msg)
            }
        }
        if result.isEmpty {
            result.append(ConversationMessage(role: .user, text: "Ready."))
        }
        return result
    }

    public func parseMessagesAPIOutput(_ data: Data) throws -> ModelPlanResponse {
        try parseMessagesAPIResponse(data, modelID: "claude-haiku-5-5").plan
    }

    public func parseMessagesAPIResponse(_ data: Data, modelID: String) throws -> (plan: ModelPlanResponse, usage: LLMTokenUsage?) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = root["content"] as? [[String: Any]] else {
            throw LLMClientError.invalidResponse("Missing content blocks in Anthropic response")
        }

        let usage = Self.parseUsage(from: root, modelID: modelID)

        for block in content {
            if (block["type"] as? String) == "tool_use",
               let inputObj = block["input"] {
                let inputData = try JSONSerialization.data(withJSONObject: inputObj)
                let plan = try JarvisPrompts.decodePlan(from: inputData)
                return (plan, usage)
            }
        }

        for block in content {
            if (block["type"] as? String) == "text",
               let txt = block["text"] as? String, !txt.isEmpty {
                if let decoded = try? JarvisPrompts.decodePlan(from: txt) {
                    return (decoded, usage)
                }
                return (ModelPlanResponse(say: txt, actions: [], done: true), usage)
            }
        }

        throw LLMClientError.invalidResponse("No tool_use or text block found")
    }

    private static func parseUsage(from root: [String: Any], modelID: String) -> LLMTokenUsage? {
        guard let u = root["usage"] as? [String: Any] else { return nil }
        let uncachedIn = (u["input_tokens"] as? NSNumber)?.intValue ?? 0
        let cacheRead = (u["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0
        let cacheWrite = (u["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0
        let output = (u["output_tokens"] as? NSNumber)?.intValue ?? 0
        let usd = JarvisPrompts.estimateCostUSD(
            modelID: modelID,
            uncachedInput: uncachedIn,
            cachedRead: cacheRead,
            cacheWrite: cacheWrite,
            output: output
        )
        return LLMTokenUsage(
            inputTokens: uncachedIn + cacheWrite,
            cachedReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            outputTokens: output,
            estimatedUSD: usd
        )
    }
}
