import Foundation

enum OpenRouterCatalog {
    static let baseURL = "https://openrouter.ai/api/v1"
    static let defaultModel = "anthropic/claude-haiku-5.5"

    struct Model: Identifiable, Equatable, Sendable {
        let id: String
        let name: String

        func matches(_ query: String) -> Bool {
            query.isEmpty || name.localizedCaseInsensitiveContains(query) || id.localizedCaseInsensitiveContains(query)
        }
    }

    private struct Response: Decodable {
        struct Entry: Decodable {
            struct Architecture: Decodable {
                let inputModalities: [String]?
                let outputModalities: [String]?
            }

            let id: String
            let name: String?
            let architecture: Architecture?
            let supportedParameters: [String]?
        }

        let data: [Entry]
    }

    static func models(from data: Data) throws -> [Model] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let entries = try decoder.decode(Response.self, from: data).data
        var seen = Set<String>()
        return entries.compactMap { entry -> Model? in
            guard !entry.id.isEmpty, !entry.id.hasSuffix(":batch"),
                  entry.architecture?.inputModalities?.contains("image") == true,
                  entry.architecture?.outputModalities?.contains("text") == true,
                  entry.supportedParameters?.contains("tools") == true,
                  seen.insert(entry.id).inserted else { return nil }
            return Model(id: entry.id, name: entry.name ?? entry.id)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func fetch() async throws -> [Model] {
        guard let url = URL(string: baseURL + "/models") else { throw URLError(.badURL) }
        let session = LLMNetworking.makeHardenedSession(requestTimeout: 12, resourceTimeout: 20)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let catalog = try models(from: data)
        guard !catalog.isEmpty else { throw URLError(.cannotParseResponse) }
        return catalog
    }
}
