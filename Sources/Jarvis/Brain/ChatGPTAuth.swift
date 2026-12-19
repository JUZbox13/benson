import AppKit
import CryptoKit
import Foundation
import Network
import Security

// MARK: - Sign in with ChatGPT (ChatGPT plan usage for open-source apps)
//
// Implements OpenAI's documented open-source flow:
// https://developers.openai.com/siwc/token-sharing-open-source
//
// - First sign-in registers dynamically with `client_id=dynamic_agent_client`; OpenAI returns an issued
//   client ID in the callback, which is saved and reused for later sign-ins to the same account.
// - Authorization Code + PKCE (S256) with a 127.0.0.1 loopback redirect at `/auth/callback`. No client secret.
// - Tokens live in the macOS Keychain (never on disk in plaintext, never logged).
// - Requests go to `POST https://api.openai.com/v1/responses` with `store: false` and `stream: true`.

public extension Notification.Name {
    static let bensonChatGPTSessionChanged = Notification.Name("com.kenveroworks.benson.chatgptSessionChanged")
}

public struct ChatGPTSession: Codable, Sendable, Equatable {
    public var clientID: String
    public var accessToken: String
    public var refreshToken: String?
    public var idToken: String
    public var expiresAt: Date
    public var scopes: [String]
    public var subject: String
    public var email: String?
    public var name: String?

    public var planUsageEnabled: Bool { scopes.contains(ChatGPTAuth.planScope) }
    public var displayLabel: String { email ?? name ?? "ChatGPT account" }
}

/// Survives sign-out so the next sign-in reuses the issued client ID (per OpenAI's guidance).
struct ChatGPTRegistration: Codable, Sendable {
    var clientID: String
    var subject: String
    var email: String?
    var lastIDToken: String?
}

public struct ChatGPTModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String

    public func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedCaseInsensitiveContains(query) || id.localizedCaseInsensitiveContains(query)
    }
}

public enum ChatGPTAuthError: LocalizedError, Sendable {
    case alreadyInProgress
    case declined
    case timedOut
    case callbackFailed(String)
    case stateMismatch
    case clientMismatch
    case tokenExchange(String)
    case invalidIDToken(String)
    case notSignedIn
    case signInExpired
    case planNotEnabled
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyInProgress: return "A ChatGPT sign-in is already open in your browser."
        case .declined: return "ChatGPT sign-in was cancelled."
        case .timedOut: return "ChatGPT sign-in timed out. Try again."
        case .callbackFailed(let why): return "ChatGPT sign-in failed: \(why)"
        case .stateMismatch: return "ChatGPT sign-in failed a security check. Try again."
        case .clientMismatch: return "ChatGPT returned a different app registration. Try again."
        case .tokenExchange(let why): return "Couldn't finish ChatGPT sign-in: \(why)"
        case .invalidIDToken(let why): return "ChatGPT sign-in couldn't be verified: \(why)"
        case .notSignedIn: return "Sign in with ChatGPT in Benson to continue."
        case .signInExpired: return "Your ChatGPT sign-in expired. Open Benson and choose Continue with ChatGPT."
        case .planNotEnabled: return "ChatGPT plan usage isn't turned on for Benson. Sign in again and allow plan usage, or use an API key."
        case .network(let why): return "Couldn't reach ChatGPT: \(why)"
        }
    }
}

/// User-facing error for plan-usage failures returned by the Responses API.
public struct ChatGPTPlanError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }

    /// Maps documented `error.code` values to the behavior OpenAI asks apps to show.
    static func from(_ text: String) -> ChatGPTPlanError? {
        let t = text.lowercased()
        if t.contains("subscription_sharing_usage_limit_exceeded") {
            return .init(message: "ChatGPT usage limit reached. Open ChatGPT Settings → Usage to manage it.")
        }
        if t.contains("subscription_sharing_usage_unavailable") || t.contains("subscription_sharing_user_unavailable") {
            return .init(message: "ChatGPT plan usage is temporarily unavailable. Try again shortly.")
        }
        if t.contains("subscription_sharing_user_not_eligible") {
            return .init(message: "This ChatGPT account or workspace can't share plan usage with Benson.")
        }
        if t.contains("subscription_sharing_unsupported_capability") {
            return .init(message: "The selected ChatGPT model doesn't support a feature Benson needs. Pick another model in Benson.")
        }
        if t.contains("subscription_sharing_invalid_user") {
            return .init(message: "ChatGPT didn't accept this sign-in. If it keeps happening, sign out and choose Continue with ChatGPT again.")
        }
        if t.contains("chatpass_v2_scope_not_authorized") || t.contains("chatpass_v2_invalid_authorization_context") {
            return .init(message: "ChatGPT plan usage isn't authorized for Benson. Sign out and sign in again, allowing plan usage.")
        }
        return nil
    }
}

public actor ChatGPTAuth {
    public static let shared = ChatGPTAuth()

    static let issuer = "https://auth.openai.com"
    static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let discoveryURL = URL(string: "https://auth.openai.com/.well-known/openid-configuration")!
    static let modelsURL = URL(string: "https://api.openai.com/v1/models")!
    static let resource = "https://api.openai.com/v1"
    static let dynamicClientID = "dynamic_agent_client"
    static let planScope = "chatgpt.tokens.use.direct"
    static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static let appName = "Benson"
    public static let manageUsageURL = URL(string: "https://chatgpt.com/#settings/Usage")!
    public static let learnMoreURL = URL(string: "https://help.openai.com/en/articles/20001542")!

    private static let hostIDDefaultsKey = "jarvis.chatgpt.hostID"
    private static let welcomeShownDefaultsKey = "jarvis.chatgpt.welcomeShown"
    private static let terminalRefreshErrors: Set<String> = [
        "invalid_grant", "invalid_refresh_token", "token_expired",
        "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"
    ]

    private let session = LLMNetworking.makeHardenedSession(requestTimeout: 20, resourceTimeout: 40)
    private var refreshTask: Task<ChatGPTSession, Error>?
    private var activeServer: LoopbackCallbackServer?
    private var discovery: [String: Any]?

    // MARK: Stored state (synchronous reads for UI + routing)

    public nonisolated static func loadSession() -> ChatGPTSession? {
        guard let json = KeychainStore.load(.chatGPTSession), let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder.iso.decode(ChatGPTSession.self, from: data)
    }

    nonisolated static func loadRegistration() -> ChatGPTRegistration? {
        guard let json = KeychainStore.load(.chatGPTRegistration), let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder.iso.decode(ChatGPTRegistration.self, from: data)
    }

    private static func store<T: Encodable>(_ value: T, in account: KeychainStore.Account) throws {
        let data = try JSONEncoder.iso.encode(value)
        let status = KeychainStore.saveWithStatus(String(decoding: data, as: UTF8.self), for: account)
        guard status == errSecSuccess else {
            throw ChatGPTAuthError.tokenExchange("Keychain: \(KeychainStore.describeError(status))")
        }
    }

    private static func postChange() {
        Task { @MainActor in
            NotificationCenter.default.post(name: .bensonChatGPTSessionChanged, object: nil)
        }
    }

    /// Stable, opaque per-host ID (`urn:uuid:` UUIDv4 generated once). Not a credential.
    nonisolated static func hostID() -> String {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: hostIDDefaultsKey), saved.hasPrefix("urn:uuid:") { return saved }
        let fresh = "urn:uuid:" + UUID().uuidString.lowercased()
        defaults.set(fresh, forKey: hostIDDefaultsKey)
        return fresh
    }

    /// True once — the caller shows OpenAI's "You're using your ChatGPT plan" welcome the first time only.
    public nonisolated static func consumeFirstPlanWelcome() -> Bool {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: welcomeShownDefaultsKey) else { return false }
        defaults.set(true, forKey: welcomeShownDefaultsKey)
        return true
    }

    // MARK: Sign in

    public func signIn() async throws -> ChatGPTSession {
        guard activeServer == nil else { throw ChatGPTAuthError.alreadyInProgress }
        let registration = Self.loadRegistration()
        let requestClientID = registration?.clientID ?? Self.dynamicClientID
        let isNewRegistration = registration == nil

        let verifier = Self.randomURLSafe(bytes: 48)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafe(bytes: 24)
        let nonce = Self.randomURLSafe(bytes: 24)

        let server = LoopbackCallbackServer()
        activeServer = server
        defer {
            server.stop()
            activeServer = nil
        }
        let port = try await server.start()
        let redirectURI = "http://127.0.0.1:\(port)/auth/callback"

        var items: [URLQueryItem] = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: requestClientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "scope", value: Self.scopes),
            .init(name: "resource", value: Self.resource),
            .init(name: "state", value: state),
            .init(name: "nonce", value: nonce),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "ext_agent_host_id", value: Self.hostID())
        ]
        if isNewRegistration {
            items.append(.init(name: "agent_name_hint", value: Self.appName))
        } else {
            if let hint = registration?.lastIDToken { items.append(.init(name: "id_token_hint", value: hint)) }
            if let email = registration?.email { items.append(.init(name: "login_hint", value: email)) }
        }
        var components = URLComponents(url: Self.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = items
        guard let authURL = components.url else { throw ChatGPTAuthError.callbackFailed("bad authorize URL") }

        await MainActor.run { _ = NSWorkspace.shared.open(authURL) }

        let params = try await server.waitForCallback(timeoutSeconds: 600)

        guard params["state"] == state else { throw ChatGPTAuthError.stateMismatch }
        if let error = params["error"] {
            if error == "access_denied" { throw ChatGPTAuthError.declined }
            throw ChatGPTAuthError.callbackFailed(params["error_description"] ?? error)
        }
        guard let code = params["code"], !code.isEmpty else {
            throw ChatGPTAuthError.callbackFailed("no authorization code")
        }

        let returnedClientID = params["client_id"].flatMap { $0.isEmpty ? nil : $0 }
        let clientID: String
        if isNewRegistration {
            guard let issued = returnedClientID, issued != Self.dynamicClientID else {
                throw ChatGPTAuthError.callbackFailed("OpenAI didn't return an app registration")
            }
            clientID = issued
        } else {
            if let returnedClientID, returnedClientID != requestClientID { throw ChatGPTAuthError.clientMismatch }
            clientID = requestClientID
        }

        let tokens = try await postToken([
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": redirectURI,
            "resource": Self.resource
        ])
        guard let idToken = tokens.idToken else { throw ChatGPTAuthError.invalidIDToken("missing ID token") }
        let claims = try await verifyIDToken(idToken, clientID: clientID, nonce: nonce)
        guard let subject = claims["sub"] as? String, !subject.isEmpty else {
            throw ChatGPTAuthError.invalidIDToken("missing subject")
        }

        let granted = (tokens.scope ?? params["scope"] ?? Self.scopes)
            .split(separator: " ").map(String.init)
        let newSession = ChatGPTSession(
            clientID: clientID,
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            idToken: idToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(tokens.expiresIn ?? 3600)),
            scopes: granted,
            subject: subject,
            email: claims["email"] as? String,
            name: claims["name"] as? String
        )
        try Self.store(
            ChatGPTRegistration(clientID: clientID, subject: subject, email: newSession.email, lastIDToken: idToken),
            in: .chatGPTRegistration
        )
        try Self.store(newSession, in: .chatGPTSession)
        Self.postChange()
        return newSession
    }

    public func cancelSignIn() {
        activeServer?.cancel()
    }

    // MARK: Tokens

    /// Returns a usable access token, refreshing (serialized) when it is near expiry.
    public func validAccessToken() async throws -> String {
        guard let current = Self.loadSession() else { throw ChatGPTAuthError.notSignedIn }
        guard current.planUsageEnabled else { throw ChatGPTAuthError.planNotEnabled }
        if current.expiresAt.timeIntervalSinceNow > 120 { return current.accessToken }
        return try await refreshSerialized().accessToken
    }

    /// Forces a refresh (used once after a 401) and returns the new token.
    public func forceRefresh() async throws -> String {
        try await refreshSerialized().accessToken
    }

    private func refreshSerialized() async throws -> ChatGPTSession {
        if let inFlight = refreshTask { return try await inFlight.value }
        let task = Task { try await self.performRefresh() }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func performRefresh() async throws -> ChatGPTSession {
        guard var current = Self.loadSession() else { throw ChatGPTAuthError.notSignedIn }
        guard let refresh = current.refreshToken else {
            clearSession()
            throw ChatGPTAuthError.signInExpired
        }
        let tokens: TokenResponse
        do {
            tokens = try await postToken([
                "grant_type": "refresh_token",
                "client_id": current.clientID,
                "refresh_token": refresh,
                "resource": Self.resource
            ])
        } catch TokenEndpointError.oauth(let code, _) where Self.terminalRefreshErrors.contains(code) {
            clearSession()
            throw ChatGPTAuthError.signInExpired
        } catch TokenEndpointError.oauth(let code, let description) {
            throw ChatGPTAuthError.network(description ?? code)
        }
        current.accessToken = tokens.accessToken
        if let rotated = tokens.refreshToken { current.refreshToken = rotated }
        if let id = tokens.idToken { current.idToken = id }
        current.expiresAt = Date().addingTimeInterval(TimeInterval(tokens.expiresIn ?? 3600))
        if let scope = tokens.scope { current.scopes = scope.split(separator: " ").map(String.init) }
        try Self.store(current, in: .chatGPTSession)
        Self.postChange()
        return current
    }

    private func clearSession() {
        _ = KeychainStore.delete(.chatGPTSession)
        Self.postChange()
    }

    // MARK: Sign out

    /// Revokes the refresh token and removes the session. Keeps the registration + host ID for later sign-in.
    /// Returns `true` when OpenAI confirmed revocation.
    public func signOut() async -> Bool {
        guard let current = Self.loadSession() else { return true }
        var confirmed = false
        if let refresh = current.refreshToken,
           let endpoint = (try? await discoveryDocument())?["revocation_endpoint"] as? String,
           let url = URL(string: endpoint) {
            for attempt in 0..<3 {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                req.httpBody = Self.formBody([
                    "token": refresh,
                    "token_type_hint": "refresh_token",
                    "client_id": current.clientID
                ])
                if let result = try? await session.data(for: req),
                   let status = (result.1 as? HTTPURLResponse)?.statusCode {
                    if status == 200 { confirmed = true; break }
                    if status < 500 { break }
                }
                try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 700_000_000)
            }
        }
        if var reg = Self.loadRegistration() {
            reg.lastIDToken = current.idToken
            try? Self.store(reg, in: .chatGPTRegistration)
        }
        clearSession()
        return confirmed
    }

    // MARK: Models

    public func fetchModels() async throws -> [ChatGPTModel] {
        let token = try await validAccessToken()
        var req = URLRequest(url: Self.modelsURL)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let models = Self.parseModels(data)
        guard !models.isEmpty else { throw URLError(.cannotParseResponse) }
        return models
    }

    /// Documented shape: `{"models":[{"slug","display_name","visibility"}]}` — keep `visibility == "list"`.
    /// Falls back to the standard `{"data":[{"id"}]}` list shape.
    static func parseModels(_ data: Data) -> [ChatGPTModel] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        var seen = Set<String>()
        var out: [ChatGPTModel] = []
        if let models = obj["models"] as? [[String: Any]] {
            for m in models {
                guard let slug = m["slug"] as? String, !slug.isEmpty,
                      (m["visibility"] as? String ?? "list") == "list",
                      seen.insert(slug).inserted else { continue }
                out.append(ChatGPTModel(id: slug, name: (m["display_name"] as? String) ?? slug))
            }
        } else if let list = obj["data"] as? [[String: Any]] {
            for m in list {
                guard let id = m["id"] as? String, !id.isEmpty, seen.insert(id).inserted else { continue }
                out.append(ChatGPTModel(id: id, name: id))
            }
        }
        return out
    }

    // MARK: Token endpoint

    private struct TokenResponse {
        let accessToken: String
        let refreshToken: String?
        let idToken: String?
        let expiresIn: Int?
        let scope: String?
    }

    private enum TokenEndpointError: Error {
        case oauth(String, String?)
    }

    private func postToken(_ fields: [String: String]) async throws -> TokenResponse {
        var req = URLRequest(url: Self.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Self.formBody(fields)
        let data: Data
        let status: Int
        do {
            let (d, resp) = try await session.data(for: req)
            data = d
            status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            throw ChatGPTAuthError.network(error.localizedDescription)
        }
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard (200..<300).contains(status), let access = obj["access_token"] as? String, !access.isEmpty else {
            let code = (obj["error"] as? String) ?? "http_\(status)"
            let description = obj["error_description"] as? String
            if fields["grant_type"] == "authorization_code" {
                throw ChatGPTAuthError.tokenExchange(description ?? code)
            }
            throw TokenEndpointError.oauth(code, description)
        }
        let expires: Int? = (obj["expires_in"] as? Int) ?? (obj["expires_in"] as? Double).map { Int($0) }
        return TokenResponse(
            accessToken: access,
            refreshToken: obj["refresh_token"] as? String,
            idToken: obj["id_token"] as? String,
            expiresIn: expires,
            scope: obj["scope"] as? String
        )
    }

    // MARK: ID token verification (RS256 against OpenAI JWKS)

    private func discoveryDocument() async throws -> [String: Any] {
        if let discovery { return discovery }
        let (data, _) = try await session.data(from: Self.discoveryURL)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ChatGPTAuthError.invalidIDToken("bad discovery document")
        }
        discovery = obj
        return obj
    }

    private func verifyIDToken(_ token: String, clientID: String, nonce: String) async throws -> [String: Any] {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let headerData = Self.base64URLDecode(parts[0]),
              let payloadData = Self.base64URLDecode(parts[1]),
              let signature = Self.base64URLDecode(parts[2]),
              let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let claims = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            throw ChatGPTAuthError.invalidIDToken("malformed token")
        }
        guard (header["alg"] as? String) == "RS256" else { throw ChatGPTAuthError.invalidIDToken("unexpected algorithm") }

        let doc = try await discoveryDocument()
        guard let jwksString = doc["jwks_uri"] as? String, let jwksURL = URL(string: jwksString) else {
            throw ChatGPTAuthError.invalidIDToken("no JWKS")
        }
        let (jwksData, _) = try await session.data(from: jwksURL)
        guard let jwks = try JSONSerialization.jsonObject(with: jwksData) as? [String: Any],
              let keys = jwks["keys"] as? [[String: Any]] else {
            throw ChatGPTAuthError.invalidIDToken("bad JWKS")
        }
        let kid = header["kid"] as? String
        let candidates = keys.filter { ($0["kty"] as? String) == "RSA" && (kid == nil || ($0["kid"] as? String) == kid) }
        let signingInput = Data("\(parts[0]).\(parts[1])".utf8) as CFData
        let verified = candidates.contains { jwk in
            guard let n = (jwk["n"] as? String).flatMap(Self.base64URLDecode),
                  let e = (jwk["e"] as? String).flatMap(Self.base64URLDecode),
                  let key = Self.rsaPublicKey(modulus: n, exponent: e) else { return false }
            return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, signingInput, signature as CFData, nil)
        }
        guard verified else { throw ChatGPTAuthError.invalidIDToken("signature check failed") }

        let iss = (claims["iss"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard iss == Self.issuer else { throw ChatGPTAuthError.invalidIDToken("unexpected issuer") }
        let audiences: [String] = (claims["aud"] as? [String]) ?? [(claims["aud"] as? String)].compactMap { $0 }
        guard audiences.contains(clientID) else { throw ChatGPTAuthError.invalidIDToken("unexpected audience") }
        guard let exp = (claims["exp"] as? Double) ?? (claims["exp"] as? Int).map(Double.init),
              Date(timeIntervalSince1970: exp + 60) > Date() else {
            throw ChatGPTAuthError.invalidIDToken("expired")
        }
        guard (claims["nonce"] as? String) == nonce else { throw ChatGPTAuthError.invalidIDToken("nonce mismatch") }
        return claims
    }

    /// Builds a SecKey from a JWK's modulus/exponent (PKCS#1 RSAPublicKey DER).
    static func rsaPublicKey(modulus: Data, exponent: Data) -> SecKey? {
        func derLength(_ count: Int) -> Data {
            if count < 0x80 { return Data([UInt8(count)]) }
            var len = count
            var bytes: [UInt8] = []
            while len > 0 { bytes.insert(UInt8(len & 0xFF), at: 0); len >>= 8 }
            return Data([0x80 | UInt8(bytes.count)] + bytes)
        }
        func derInteger(_ raw: Data) -> Data {
            var value = Data(raw.drop(while: { $0 == 0 }))
            if value.isEmpty { value = Data([0]) }
            if let first = value.first, first & 0x80 != 0 { value.insert(0, at: 0) }
            return Data([0x02]) + derLength(value.count) + value
        }
        let body = derInteger(modulus) + derInteger(exponent)
        let der = Data([0x30]) + derLength(body.count) + body
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic
        ]
        return SecKeyCreateWithData(der as CFData, attrs as CFDictionary, nil)
    }

    // MARK: Helpers

    static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let pairs = fields.sorted { $0.key < $1.key }.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }
        return Data(pairs.joined(separator: "&").utf8)
    }

    static func randomURLSafe(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return base64URL(Data(bytes))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }
}

private extension JSONEncoder {
    static var iso: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

private extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

// MARK: - Loopback callback server (127.0.0.1 only)

/// Minimal one-shot HTTP listener for the OAuth redirect. Binds to 127.0.0.1 on an ephemeral port,
/// answers `GET /auth/callback?...` with a small page, and ignores anything else (e.g. `/favicon.ico`).
final class LoopbackCallbackServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.kenveroworks.benson.chatgpt.loopback")
    private let lock = NSLock()
    private var listener: NWListener?
    private var readyContinuation: CheckedContinuation<UInt16, Error>?
    private var callbackContinuation: CheckedContinuation<[String: String], Error>?
    private var pendingResult: Result<[String: String], Error>?
    private var finished = false

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: .any)
        params.acceptLocalOnly = true
        let listener = try NWListener(using: params)
        lock.withLock { self.listener = listener }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            lock.withLock { readyContinuation = cont }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let port = listener.port?.rawValue ?? 0
                    self.resumeReady(.success(port))
                case .failed(let error):
                    self.resumeReady(.failure(ChatGPTAuthError.callbackFailed(error.localizedDescription)))
                    self.finish(.failure(ChatGPTAuthError.callbackFailed(error.localizedDescription)))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    func waitForCallback(timeoutSeconds: Double) async throws -> [String: String] {
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            self?.finish(.failure(ChatGPTAuthError.timedOut))
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: String], Error>) in
                let pending: Result<[String: String], Error>? = lock.withLock {
                    if let pendingResult { return pendingResult }
                    callbackContinuation = cont
                    return nil
                }
                if let pending { cont.resume(with: pending) }
            }
        } onCancel: { [weak self] in
            self?.finish(.failure(ChatGPTAuthError.declined))
        }
    }

    func cancel() {
        finish(.failure(ChatGPTAuthError.declined))
    }

    func stop() {
        let l: NWListener? = lock.withLock {
            let current = listener
            listener = nil
            return current
        }
        l?.cancel()
    }

    private func resumeReady(_ result: Result<UInt16, Error>) {
        let cont: CheckedContinuation<UInt16, Error>? = lock.withLock {
            let c = readyContinuation
            readyContinuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    private func finish(_ result: Result<[String: String], Error>) {
        let cont: CheckedContinuation<[String: String], Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let c = callbackContinuation
            callbackContinuation = nil
            if c == nil { pendingResult = result }
            return c
        }
        cont?.resume(with: result)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self else { connection.cancel(); return }
            let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let requestLine = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET",
                  let comps = URLComponents(string: "http://127.0.0.1" + parts[1]),
                  comps.path == "/auth/callback" else {
                self.respond(connection, status: "404 Not Found", body: "Not found")
                return
            }
            var params: [String: String] = [:]
            for item in comps.queryItems ?? [] { params[item.name] = item.value ?? "" }
            let ok = params["error"] == nil
            let html = """
            <!doctype html><html><head><meta charset="utf-8"><title>Benson</title>
            <style>body{font:16px -apple-system,system-ui,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0;background:#111;color:#eee}div{text-align:center}</style>
            </head><body><div><h2>\(ok ? "You're signed in" : "Sign-in was cancelled")</h2>
            <p>You can close this tab and go back to Benson.</p></div></body></html>
            """
            self.respond(connection, status: "200 OK", body: html, contentType: "text/html; charset=utf-8")
            self.finish(.success(params))
        }
    }

    private func respond(_ connection: NWConnection, status: String, body: String, contentType: String = "text/plain") {
        let bodyData = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bodyData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
