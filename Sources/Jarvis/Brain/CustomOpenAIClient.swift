import Foundation

/// Universal OpenAI-compatible Chat Completions client (`/chat/completions`):
/// - SSE streaming tool calls (`"stream": true`) with cached per-(host, model) capability negotiation
/// - Zero-cost TLS pre-warming + cached base64 images
/// - Works out-of-the-box with OpenRouter, Google Gemini OpenAI-compat, Groq, Cerebras, & local Ollama / MLX
public final class CustomOpenAIClient: JarvisLLMClient, @unchecked Sendable {
    public static let shared = CustomOpenAIClient()

    private struct EndpointCapabilities: Sendable {
        var forceToolChoice: Bool = true
        var includeReasoningEffort: Bool = true
        var includeThinkingToggle: Bool = true
        var supportsStreaming: Bool = true
    }

    private let session: URLSession = LLMNetworking.makeHardenedSession(requestTimeout: 35, resourceTimeout: 70)
    private let capLock = NSLock()
    private var capabilities: [String: EndpointCapabilities] = [:]

    private init() {}

    public func prewarmConnection(rawBaseURL: String?) {
        guard let url = Self.resolvedEndpointURL(from: rawBaseURL),
              url.scheme?.lowercased() == "https" else { return }
        LLMNetworking.prewarmStream(url: url)
    }

    public static func resolvedEndpointURL(from rawBaseURL: String?) -> URL? {
        let trimmed = (rawBaseURL ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("/chat/completions") {
            return URL(string: trimmed)
        }
        return URL(string: "\(trimmed)/chat/completions")
    }

    public static func isLocalEndpoint(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    public static func validateEndpointSecurity(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            throw LLMClientError.invalidEndpoint(url.absoluteString)
        }
        if scheme == "https" { return }
        if scheme == "http" && isLocalEndpoint(url) { return }
        throw LLMClientError.invalidEndpoint("HTTPS is required for non-local Custom endpoints to protect your API key")
    }

    private func capKey(url: URL, modelID: String) -> String {
        "\(url.host?.lowercased() ?? "")|\(modelID.lowercased())"
    }

    public func executePlan(_ payload: LLMRequestPayload) async throws -> LLMResponseResult {
        guard let endpointURL = Self.resolvedEndpointURL(from: payload.customBaseURL) else {
            throw LLMClientError.invalidEndpoint(payload.customBaseURL ?? "(empty)")
        }
        try Self.validateEndpointSecurity(endpointURL)
        let isLocal = Self.isLocalEndpoint(endpointURL)
        if !isLocal && payload.apiKey.isEmpty {
            throw LLMClientError.missingAPIKey
        }

        let clock = ContinuousClock()
        let start = clock.now
        let key = capKey(url: endpointURL, modelID: payload.modelID)
        let caps = capLock.withLock { capabilities[key] ?? EndpointCapabilities() }

        let (data, status) = try await sendRequest(
            payload: payload,
            endpointURL: endpointURL,
            forceToolChoice: caps.forceToolChoice,
            includeReasoningEffort: caps.includeReasoningEffort,
            includeThinkingToggle: caps.includeThinkingToggle,
            isLocal: isLocal
        )

        let finalData: Data
        if (status == 400 || status == 422) && (caps.forceToolChoice || caps.includeReasoningEffort || caps.includeThinkingToggle) {
            capLock.withLock {
                var c = capabilities[key] ?? EndpointCapabilities()
                c.forceToolChoice = false
                c.includeReasoningEffort = false
                c.includeThinkingToggle = false
                capabilities[key] = c
            }
            let retry = try await sendRequest(
                payload: payload,
                endpointURL: endpointURL,
                forceToolChoice: false,
                includeReasoningEffort: false,
                includeThinkingToggle: false,
                isLocal: isLocal
            )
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

        let parsed = try parseChatCompletionsResponse(
            finalData,
            modelID: payload.modelID,
            isLocalEndpoint: isLocal
        )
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
        guard let endpointURL = Self.resolvedEndpointURL(from: payload.customBaseURL) else {
            throw LLMClientError.invalidEndpoint(payload.customBaseURL ?? "(empty)")
        }
        try Self.validateEndpointSecurity(endpointURL)
        let isLocal = Self.isLocalEndpoint(endpointURL)
        if !isLocal && payload.apiKey.isEmpty {
            throw LLMClientError.missingAPIKey
        }

        let key = capKey(url: endpointURL, modelID: payload.modelID)
        let caps = capLock.withLock { capabilities[key] ?? EndpointCapabilities() }
        guard caps.supportsStreaming else {
            return try await executePlan(payload)
        }

        let clock = ContinuousClock()
        let start = clock.now

        func makeStreamingRequest(for c: EndpointCapabilities) throws -> URLRequest {
            var body = buildRequestBody(
                payload,
                forceToolChoice: c.forceToolChoice,
                includeReasoningEffort: c.includeReasoningEffort,
                includeThinkingToggle: c.includeThinkingToggle,
                isLocal: isLocal
            )
            body["stream"] = true

            var req = URLRequest(url: endpointURL)
            req.httpMethod = "POST"
            req.assumesHTTP3Capable = (endpointURL.scheme?.lowercased() == "https")
            if !payload.apiKey.isEmpty && endpointURL.scheme?.lowercased() == "https" {
                req.setValue("Bearer \(payload.apiKey)", forHTTPHeaderField: "Authorization")
            }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("Jarvis Desktop", forHTTPHeaderField: "X-Title")
            req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])
            return req
        }

        var activeCaps = caps
        let initialReq = try makeStreamingRequest(for: activeCaps)
        var (status, chunkStream) = try await LLMNetworking.streamData(for: initialReq)
        if (status == 400 || status == 422) && (activeCaps.forceToolChoice || activeCaps.includeReasoningEffort || activeCaps.includeThinkingToggle) {
            _ = await LLMNetworking.collectErrorBody(from: chunkStream, maxBytes: 4096)
            let relaxed = EndpointCapabilities(
                forceToolChoice: false,
                includeReasoningEffort: false,
                includeThinkingToggle: false,
                supportsStreaming: true
            )
            capLock.withLock {
                capabilities[key] = relaxed
            }
            activeCaps = relaxed
            let retryReq = try makeStreamingRequest(for: activeCaps)
            (status, chunkStream) = try await LLMNetworking.streamData(for: retryReq)
        }
        if status == 400 || status == 422 {
            _ = await LLMNetworking.collectErrorBody(from: chunkStream, maxBytes: 4096)
            // Stripped streaming request still rejected -> remember endpoint prefers non-streaming and retry once
            capLock.withLock {
                capabilities[key] = EndpointCapabilities(
                    forceToolChoice: false,
                    includeReasoningEffort: false,
                    includeThinkingToggle: false,
                    supportsStreaming: false
                )
            }
            return try await executePlan(payload)
        }
        guard (200..<300).contains(status) else {
            let errBytes = await LLMNetworking.collectErrorBody(from: chunkStream, maxBytes: 4096)
            let errText = LLMNetworking.scrubErrorBody(String(decoding: errBytes, as: UTF8.self), secretKey: payload.apiKey)
            throw LLMClientError.httpError(status, errText)
        }

        var sseDecoder = SSELineDecoder()
        var scanner = StreamingActionScanner()
        var sayScanner = StreamingSayScanner()
        var argBuffer = ""
        var textBuffer = ""
        var usage: LLMTokenUsage?

        func handleSSEPayload(_ data: Data) throws {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            if let errObj = root["error"] as? [String: Any] {
                let msg = (errObj["message"] as? String) ?? "Custom provider stream error"
                throw LLMClientError.invalidResponse(LLMNetworking.scrubErrorBody(msg, secretKey: payload.apiKey))
            }

            if let u = Self.parseUsage(from: root, modelID: payload.modelID, isLocalEndpoint: isLocal) {
                usage = u
            }

            if let choices = root["choices"] as? [[String: Any]],
               let delta = choices.first?["delta"] as? [String: Any] {
                if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                    for tc in toolCalls {
                        let tcIdx = (tc["index"] as? NSNumber)?.intValue ?? 0
                        guard tcIdx == 0 else { continue }
                        if let fn = tc["function"] as? [String: Any],
                           let argChunk = fn["arguments"] as? String {
                            argBuffer += argChunk
                            for step in scanner.feed(argChunk) {
                                onActionReady(step)
                            }
                            let sayDelta = sayScanner.feed(argChunk)
                            if !sayDelta.isEmpty {
                                onSayDelta(sayDelta)
                            }
                        }
                    }
                }
                if let contentChunk = delta["content"] as? String {
                    textBuffer += contentChunk
                }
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
        } else if !textBuffer.isEmpty {
            plan = (try? JarvisPrompts.decodePlan(from: textBuffer)) ?? ModelPlanResponse(say: textBuffer, actions: [], done: true)
        } else {
            capLock.withLock {
                var c = capabilities[key] ?? EndpointCapabilities()
                c.supportsStreaming = false
                capabilities[key] = c
            }
            return try await executePlan(payload)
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

    private func sendRequest(
        payload: LLMRequestPayload,
        endpointURL: URL,
        forceToolChoice: Bool,
        includeReasoningEffort: Bool,
        includeThinkingToggle: Bool,
        isLocal: Bool
    ) async throws -> (data: Data, status: Int) {
        let body = buildRequestBody(
            payload,
            forceToolChoice: forceToolChoice,
            includeReasoningEffort: includeReasoningEffort,
            includeThinkingToggle: includeThinkingToggle,
            isLocal: isLocal
        )
        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.assumesHTTP3Capable = (endpointURL.scheme?.lowercased() == "https")
        if !payload.apiKey.isEmpty && endpointURL.scheme?.lowercased() == "https" {
            req.setValue("Bearer \(payload.apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Jarvis Desktop", forHTTPHeaderField: "X-Title")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes, .sortedKeys])

        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    public func buildRequestBody(
        _ payload: LLMRequestPayload,
        forceToolChoice: Bool = true,
        includeReasoningEffort: Bool = true,
        includeThinkingToggle: Bool = true,
        isLocal: Bool = false
    ) -> [String: Any] {
        var apiMessages: [[String: Any]] = [
            [
                "role": "system",
                "content": payload.systemPrompt
            ]
        ]

        for msg in payload.messages {
            if msg.role == .assistant {
                apiMessages.append([
                    "role": "assistant",
                    "content": msg.text
                ])
            } else if let b64 = msg.resolvedImageBase64() {
                let parts: [[String: Any]] = [
                    ["type": "text", "text": msg.text],
                    [
                        "type": "image_url",
                        "image_url": [
                            "url": "data:image/jpeg;base64,\(b64)"
                        ]
                    ]
                ]
                apiMessages.append([
                    "role": "user",
                    "content": parts
                ])
            } else {
                apiMessages.append([
                    "role": "user",
                    "content": msg.text
                ])
            }
        }

        let toolChoice: Any
        if forceToolChoice {
            let fnChoice: [String: Any] = ["type": "function", "function": ["name": "execute_batch"]]
            toolChoice = fnChoice
        } else {
            toolChoice = "auto"
        }

        var body: [String: Any] = [
            "model": payload.modelID,
            "messages": apiMessages,
            "max_tokens": (payload.reasoningEffort == .high || payload.reasoningEffort == .max) ? 4096 : 2048,
            "tools": [
                [
                    "type": "function",
                    "function": [
                        "name": "execute_batch",
                        "description": "Execute batched macOS/web actions, draw on screen, and reply concisely when done.",
                        "parameters": JarvisPrompts.executeBatchJSONSchema
                    ]
                ]
            ],
            "tool_choice": toolChoice
        ]
        if includeReasoningEffort, let effort = payload.reasoningEffort.customOpenAIValue(isLocal: isLocal) {
            body["reasoning_effort"] = effort
        }
        if includeThinkingToggle && payload.reasoningEffort == .lowest && ModelCoordinateSpace.supportsThinkingToggle(modelID: payload.modelID) {
            body["chat_template_kwargs"] = ["enable_thinking": false]
        }
        return body
    }

    public func parseChatCompletionsResponse(
        _ data: Data,
        modelID: String,
        isLocalEndpoint: Bool = false
    ) throws -> (plan: ModelPlanResponse, usage: LLMTokenUsage?) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw LLMClientError.invalidResponse("Missing choices[0].message in Chat Completions response")
        }

        let usage = Self.parseUsage(from: root, modelID: modelID, isLocalEndpoint: isLocalEndpoint)

        if let toolCalls = message["tool_calls"] as? [[String: Any]] {
            for tc in toolCalls {
                if let fn = tc["function"] as? [String: Any] {
                    if let argStr = fn["arguments"] as? String {
                        return (try JarvisPrompts.decodePlan(from: argStr), usage)
                    }
                    if let argDict = fn["arguments"] as? [String: Any] {
                        let d = try JSONSerialization.data(withJSONObject: argDict)
                        let plan = try JarvisPrompts.decodePlan(from: d)
                        return (plan, usage)
                    }
                }
            }
        }

        if let content = message["content"] as? String, !content.isEmpty {
            if let decoded = try? JarvisPrompts.decodePlan(from: content) {
                return (decoded, usage)
            }
            return (ModelPlanResponse(say: content, actions: [], done: true), usage)
        }

        throw LLMClientError.invalidResponse("No tool_calls or content found in Chat Completions response")
    }

    private static func parseUsage(
        from root: [String: Any],
        modelID: String,
        isLocalEndpoint: Bool
    ) -> LLMTokenUsage? {
        guard let u = root["usage"] as? [String: Any] else { return nil }
        let totalIn = (u["prompt_tokens"] as? NSNumber)?.intValue ?? 0
        let details = u["prompt_tokens_details"] as? [String: Any]
        let cachedRead = (details?["cached_tokens"] as? NSNumber)?.intValue ?? 0
        let uncachedIn = max(0, totalIn - cachedRead)
        let output = (u["completion_tokens"] as? NSNumber)?.intValue ?? 0
        let usd = JarvisPrompts.estimateCostUSD(
            modelID: modelID,
            uncachedInput: uncachedIn,
            cachedRead: cachedRead,
            output: output,
            isLocalEndpoint: isLocalEndpoint
        )
        return LLMTokenUsage(
            inputTokens: uncachedIn,
            cachedReadTokens: cachedRead,
            outputTokens: output,
            estimatedUSD: usd
        )
    }
}
