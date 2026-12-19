import Foundation

/// Google Gemini via the Gemini API's OpenAI-compatible endpoint, authenticated with a Google AI Studio key.
/// (Benson does not reuse Gemini CLI / Antigravity sign-ins: Google's terms forbid third-party use of those.)
enum GeminiCatalog {
    static let baseURL = "https://generativelanguage.googleapis.com/v1beta/openai"
    static let defaultModel = "gemini-3.8-flash"
    static let keyPageURL = URL(string: "https://aistudio.google.com/apikey")!

    struct Model: Identifiable, Equatable, Sendable {
        let id: String
        let name: String

        func matches(_ query: String) -> Bool {
            query.isEmpty || name.localizedCaseInsensitiveContains(query) || id.localizedCaseInsensitiveContains(query)
        }
    }

    /// Keeps chat-capable Gemini text models; drops embedding, TTS, image, audio/live, video and robotics variants.
    static func models(from data: Data) throws -> [Model] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        let excluded = ["embedding", "tts", "image", "audio", "live", "omni", "robotics", "transcribe", "translate", "aqa", "imagen", "veo", "deep-research", "antigravity"]
        var seen = Set<String>()
        return list.compactMap { entry -> Model? in
            guard var id = entry["id"] as? String else { return nil }
            if id.hasPrefix("models/") { id.removeFirst("models/".count) }
            let lower = id.lowercased()
            guard lower.hasPrefix("gemini"),
                  !excluded.contains(where: { lower.contains($0) }),
                  seen.insert(id).inserted else { return nil }
            let display = (entry["display_name"] as? String) ?? id
            return Model(id: id, name: display)
        }
        .sorted { $0.id.localizedStandardCompare($1.id) == .orderedDescending }
    }

    static func fetch(apiKey: String) async throws -> [Model] {
        guard let url = URL(string: baseURL + "/models") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let session = LLMNetworking.makeHardenedSession(requestTimeout: 12, resourceTimeout: 20)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.userAuthenticationRequired) }
        let catalog = try models(from: data)
        guard !catalog.isEmpty else { throw URLError(.cannotParseResponse) }
        return catalog
    }
}
