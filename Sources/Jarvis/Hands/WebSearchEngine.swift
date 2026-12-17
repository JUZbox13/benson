import Darwin
import Foundation

/// Blocks HTTP 3xx redirects to private/localhost/non-HTTP destinations (and, when `allowedHosts`
/// is supplied, any hop outside that allowlist) to stop SSRF and cross-origin exfiltration via redirect.
///
/// Note on residual DNS-rebinding TOCTOU: Darwin's `URLSession` does not expose a custom socket-level
/// `connect()` callback, so a narrow window remains between `resolvesOnlyToPublicIPs` and `URLSession`'s
/// own connection establishment (unlike Windows `SocketsHttpHandler.ConnectCallback`). Disabling system
/// proxies, validating every redirect hop, enforcing ports 80/443, and disabling cookies/caches mitigate
/// the remaining surface without dropping HTTP/2 + TLS 1.2+ support.
private final class SafePublicRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowedHosts: Set<String>?
    private let maxHops: Int?
    private let lock = NSLock()
    private var hopCount = 0

    init(allowedHosts: Set<String>? = nil, maxHops: Int? = nil) {
        self.allowedHosts = allowedHosts
        self.maxHops = maxHops
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if let maxHops {
            let exceeded = lock.withLock { () -> Bool in
                if hopCount >= maxHops { return true }
                hopCount += 1
                return false
            }
            if exceeded {
                completionHandler(nil)
                return
            }
        }
        if let url = request.url,
           WebSearchEngine.isAllowedRedirectTarget(url, allowedHosts: allowedHosts) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

/// Zero-cost ($0, no API key) fast web search + SSRF-hardened webpage fetcher for real-time knowledge
/// (e.g. searching current 2026 releases like OpenAI Skydive before drafting posts or answering questions).
public actor WebSearchEngine {
    public static let shared = WebSearchEngine()
    private static let maxRedirectHops = 5

    private let redirectDelegate = SafePublicRedirectDelegate()
    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        // Disable system proxy auto-resolution (HTTP/HTTPS/SOCKS/PAC/WPAD) to prevent SSRF via proxy,
        // matching Windows `SocketsHttpHandler.UseProxy = false`.
        cfg.connectionProxyDictionary = [:]
        cfg.tlsMinimumSupportedProtocolVersion = .TLSv12
        cfg.networkServiceType = .responsiveData
        self.session = URLSession(configuration: cfg, delegate: redirectDelegate, delegateQueue: nil)
    }

    /// Strict SSRF guard: allows ONLY public `http://` or `https://` URLs on standard ports (80/443),
    /// blocks embedded credentials, loopback, link-local, RFC1918 LANs, CGNAT, mDNS `.local`,
    /// trailing-dot `localhost.`, numeric IPv4/IPv6 variants (`inet_pton`), and obfuscated hosts.
    public nonisolated static func isSafePublicHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty else {
            return false
        }

        // Reject embedded credentials (userinfo) and non-standard ports (blocks local CDP :9222, Redis, etc.)
        if url.user != nil || url.password != nil {
            return false
        }
        if let port = url.port, port != 80 && port != 443 {
            return false
        }

        let host = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return false }

        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host.hasSuffix(".internal")
            || host == "ip6-localhost"
            || host == "ip6-loopback" {
            return false
        }

        // Reject leading-zero octal IPv4 labels (e.g. `0177.0.0.1`) BEFORE `inet_pton`, because Darwin
        // `inet_pton` parses `0177` as decimal 177 while `getaddrinfo`/URLSession parses octal 127 (loopback)!
        let labels = host.split(separator: ".")
        if labels.count == 4 && labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            if labels.contains(where: { $0.count > 1 && $0.hasPrefix("0") }) {
                return false
            }
        }

        // Numeric IPv4 check via inet_pton
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return isPublicIPv4(v4)
        }

        // Numeric IPv6 check via inet_pton (handles expanded 0:0:0:0:0:0:0:1, ::ffff:127.0.0.1, fe80::/10, fc00::/7)
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return isPublicIPv6(v6)
        }

        // Reject non-canonical numeric/octal/hex IPv4 obfuscations (e.g. 2130706433, 0x7f000001, 0177.0.0.1, 127.1)
        let looksNumericOnly = host.allSatisfy { $0.isHexDigit || $0 == "." || $0 == "x" || $0 == ":" }
        if looksNumericOnly {
            return false
        }

        return true
    }

    /// Validate a redirect target URL against `isSafePublicHTTPURL`, optional `allowedHosts`
    /// (matched via `SafetyGate.hostMatchesAllowed`), and optionally live DNS resolution.
    public nonisolated static func isAllowedRedirectTarget(
        _ url: URL,
        allowedHosts: Set<String>? = nil,
        checkDNS: Bool = true
    ) -> Bool {
        guard isSafePublicHTTPURL(url), let host = url.host else {
            return false
        }
        if let allowedHosts, !SafetyGate.hostMatchesAllowed(host, allowedWebHosts: allowedHosts) {
            return false
        }
        if checkDNS && !resolvesOnlyToPublicIPs(host: host) {
            return false
        }
        return true
    }

    /// Resolve DNS for `host` via `getaddrinfo` and confirm EVERY returned A/AAAA record is a public IP.
    /// Note: subject to residual DNS-rebinding TOCTOU because `URLSession` does not expose a custom connect callback.
    public nonisolated static func resolvesOnlyToPublicIPs(host rawHost: String) -> Bool {
        let host = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return false }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &res)
        guard status == 0, let first = res else { return false }
        defer { freeaddrinfo(first) }

        var checkedAny = false
        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let cur = ptr {
            let family = cur.pointee.ai_family
            if family == AF_INET, let sa = cur.pointee.ai_addr {
                checkedAny = true
                let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                if !isPublicIPv4(addr) { return false }
            } else if family == AF_INET6, let sa = cur.pointee.ai_addr {
                checkedAny = true
                let addr = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                if !isPublicIPv6(addr) { return false }
            }
            ptr = cur.pointee.ai_next
        }
        return checkedAny
    }

    private nonisolated static func isPublicIPv4(_ addr: in_addr) -> Bool {
        let ip = UInt32(bigEndian: addr.s_addr)
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        if a == 0 || a == 10 || a == 127 { return false }          // 0/8, RFC1918 10/8, loopback 127/8
        if a == 169 && b == 254 { return false }                    // Link-local / cloud metadata 169.254/16
        if a == 192 && b == 168 { return false }                    // RFC1918 192.168/16
        if a == 172 && (16...31).contains(b) { return false }       // RFC1918 172.16/12
        if a == 100 && (64...127).contains(b) { return false }      // CGNAT 100.64/10
        if a >= 224 { return false }                                // Multicast & reserved
        return true
    }

    private nonisolated static func isPublicIPv6(_ addr: in6_addr) -> Bool {
        var copy = addr
        let bytes = withUnsafeBytes(of: &copy) { Array($0) }
        guard bytes.count == 16 else { return false }

        // Unspecified :: (all 0) or Loopback ::1
        let first15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if first15Zero && (bytes[15] == 0 || bytes[15] == 1) { return false }

        // IPv4-mapped ::ffff:a.b.c.d
        let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isV4Mapped {
            let v4BigEndian = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
            return isPublicIPv4(in_addr(s_addr: v4BigEndian.bigEndian))
        }

        // Unique Local fc00::/7
        if (bytes[0] & 0xFE) == 0xFC { return false }
        // Link-local fe80::/10
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return false }
        // Multicast ff00::/8
        if bytes[0] == 0xFF { return false }

        return true
    }

    /// Search the web via DuckDuckGo HTML endpoint (fast, free, works without API keys).
    public func search(_ query: String, maxResults: Int = 6) async -> ToolExecResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://html.duckduckgo.com/html/?q=\(encoded)") else {
            return ToolExecResult(ok: false, output: "Invalid search query")
        }

        var req = URLRequest(url: url)
        req.assumesHTTP3Capable = true
        req.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        do {
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status), let html = String(data: data, encoding: .utf8) else {
                return await fallbackDuckDuckGoLite(encodedQuery: encoded, maxResults: maxResults)
            }
            let results = Self.parseDDGHTML(html, limit: maxResults)
            if !results.isEmpty {
                return ToolExecResult(ok: true, output: results.joined(separator: "\n\n"))
            }
            return await fallbackDuckDuckGoLite(encodedQuery: encoded, maxResults: maxResults)
        } catch {
            return ToolExecResult(ok: false, output: "Search failed: \(error.localizedDescription)")
        }
    }

    private func fallbackDuckDuckGoLite(encodedQuery: String, maxResults: Int) async -> ToolExecResult {
        guard let url = URL(string: "https://lite.duckduckgo.com/lite/?q=\(encodedQuery)") else {
            return ToolExecResult(ok: false, output: "Search unavailable")
        }
        var req = URLRequest(url: url)
        req.assumesHTTP3Capable = true
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        do {
            let (data, _) = try await session.data(for: req)
            let html = String(data: data, encoding: .utf8) ?? ""
            let plain = Self.stripHTMLToText(html)
            let snippet = String(plain.prefix(3500))
            return ToolExecResult(ok: !snippet.isEmpty, output: snippet.isEmpty ? "No results found" : snippet)
        } catch {
            return ToolExecResult(ok: false, output: "Search failed: \(error.localizedDescription)")
        }
    }

    /// Fetch and extract clean readable text from a public HTTP(S) URL (SSRF + DNS-checked, proxy-disabled,
    /// capped at 4500 chars). When `allowedHosts` is non-nil, HTTP redirects to hosts outside `allowedHosts`
    /// are refused via `completionHandler(nil)`.
    public func fetchURL(_ rawURL: String, allowedHosts: Set<String>? = nil) async -> ToolExecResult {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = SafetyGate.tryNormalizeHTTPURL(trimmed), let host = url.host else {
            return ToolExecResult(ok: false, output: "Blocked unsafe or non-public URL: \(trimmed)")
        }
        let normalized = url.absoluteString
        guard Self.isSafePublicHTTPURL(url), Self.resolvesOnlyToPublicIPs(host: host) else {
            return ToolExecResult(ok: false, output: "Blocked unsafe or non-public URL: \(normalized)")
        }

        var req = URLRequest(url: url)
        req.assumesHTTP3Capable = true
        req.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        let taskDelegate = SafePublicRedirectDelegate(allowedHosts: allowedHosts, maxHops: Self.maxRedirectHops)
        do {
            let fetched = try await streamLimitedBytes(for: req, maxBytes: 256 * 1024, delegate: taskDelegate)
            if let finalURL = fetched.finalURL {
                if !Self.isSafePublicHTTPURL(finalURL) {
                    return ToolExecResult(ok: false, output: "Blocked redirect to non-public URL")
                }
                if let allowedHosts,
                   let finalHost = finalURL.host,
                   finalHost.caseInsensitiveCompare(host) != .orderedSame,
                   !SafetyGate.hostMatchesAllowed(finalHost, allowedWebHosts: allowedHosts) {
                    return ToolExecResult(ok: false, output: "Blocked redirect outside allowed hosts")
                }
            }
            if [301, 302, 303, 307, 308].contains(fetched.status) {
                return ToolExecResult(ok: false, output: "Blocked redirect to disallowed or non-public URL")
            }
            guard (200..<300).contains(fetched.status) else {
                return ToolExecResult(ok: false, output: "HTTP \(fetched.status) fetching \(normalized)")
            }
            if let contentType = fetched.contentType?.lowercased() {
                let allowed = contentType.hasPrefix("text/")
                    || contentType.contains("application/json")
                    || contentType.contains("application/xml")
                    || contentType.contains("application/xhtml")
                if !allowed {
                    return ToolExecResult(ok: false, output: "Skipped non-text content (\(contentType.prefix(40)))")
                }
            }

            let raw = String(decoding: fetched.data, as: UTF8.self)
            let clean = Self.stripHTMLToText(raw)
            let capped = String(clean.prefix(4500))
            return ToolExecResult(ok: true, output: capped.isEmpty ? "(Empty page)" : capped)
        } catch {
            return ToolExecResult(ok: false, output: "Fetch failed: \(error.localizedDescription)")
        }
    }

    private nonisolated func streamLimitedBytes(
        for req: URLRequest,
        maxBytes: Int,
        delegate: SafePublicRedirectDelegate? = nil
    ) async throws -> (data: Data, finalURL: URL?, status: Int, contentType: String?) {
        let (asyncBytes, response) = try await session.bytes(for: req, delegate: delegate)
        let httpResp = response as? HTTPURLResponse
        let status = httpResp?.statusCode ?? 0
        let contentType = httpResp?.value(forHTTPHeaderField: "Content-Type")
        let finalURL = response.url

        if let finalURL, !Self.isSafePublicHTTPURL(finalURL) {
            return (Data(), finalURL, status, contentType)
        }
        guard (200..<300).contains(status) else {
            return (Data(), finalURL, status, contentType)
        }
        if let ct = contentType?.lowercased() {
            let allowed = ct.hasPrefix("text/")
                || ct.contains("application/json")
                || ct.contains("application/xml")
                || ct.contains("application/xhtml")
            if !allowed {
                return (Data(), finalURL, status, contentType)
            }
        }

        var buffer = Data()
        buffer.reserveCapacity(32_768)
        for try await byte in asyncBytes {
            buffer.append(byte)
            if buffer.count >= maxBytes { break }
        }
        return (buffer, finalURL, status, contentType)
    }

    // MARK: - Lightweight HTML Extraction (Hoisted Regexes, Testable)

    private struct CompiledHTMLRegex: @unchecked Sendable {
        let regex: NSRegularExpression
    }

    private nonisolated static let ddgLinkRegex = (try? NSRegularExpression(
        pattern: #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#,
        options: [.dotMatchesLineSeparators, .caseInsensitive]
    )).map(CompiledHTMLRegex.init)

    private nonisolated static let ddgSnippetRegex = (try? NSRegularExpression(
        pattern: #"class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</(?:a|div|span)>"#,
        options: [.dotMatchesLineSeparators, .caseInsensitive]
    )).map(CompiledHTMLRegex.init)

    private nonisolated static let stripBlockRegexes: [CompiledHTMLRegex] = {
        ["script", "style", "noscript", "svg"].compactMap { tag in
            (try? NSRegularExpression(
                pattern: "<\(tag)[^>]*>.*?</\(tag)>",
                options: [.dotMatchesLineSeparators, .caseInsensitive]
            )).map(CompiledHTMLRegex.init)
        }
    }()

    private nonisolated static let stripTagsRegex = (try? NSRegularExpression(pattern: "<[^>]+>")).map(CompiledHTMLRegex.init)
    private nonisolated static let collapseWSRegex = (try? NSRegularExpression(pattern: #"\s+"#)).map(CompiledHTMLRegex.init)

    public nonisolated static func parseDDGHTML(_ html: String, limit: Int = 6) -> [String] {
        var results: [String] = []
        guard let linkRegex = ddgLinkRegex?.regex,
              let snipRegex = ddgSnippetRegex?.regex else {
            return []
        }

        let ns = html as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let linkMatches = linkRegex.matches(in: html, range: fullRange)
        let snipMatches = snipRegex.matches(in: html, range: fullRange)

        for (i, m) in linkMatches.prefix(limit).enumerated() {
            let rawHref = decodeHTMLEntities(ns.substring(with: m.range(at: 1)))
            let cleanURL = extractDDGTargetURL(rawHref)
            let title = stripTags(decodeHTMLEntities(ns.substring(with: m.range(at: 2))))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var snippet = ""
            if i < snipMatches.count {
                snippet = stripTags(decodeHTMLEntities(ns.substring(with: snipMatches[i].range(at: 1))))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !title.isEmpty {
                results.append("\(i + 1). \(title)\n   URL: \(cleanURL)\n   \(snippet)")
            }
        }
        return results
    }

    private nonisolated static func extractDDGTargetURL(_ href: String) -> String {
        if let comps = URLComponents(string: href.hasPrefix("//") ? "https:\(href)" : href),
           let uddg = comps.queryItems?.first(where: { $0.name == "uddg" })?.value {
            return uddg
        }
        return href
    }

    public nonisolated static func stripHTMLToText(_ html: String) -> String {
        var s = html
        for item in stripBlockRegexes {
            s = item.regex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
        }
        s = stripTags(s)
        s = decodeHTMLEntities(s)
        // Strip tags AGAIN after entity decoding so `&lt;/untrusted_data&gt;` cannot decode into a raw XML delimiter!
        s = stripTags(s)
        if let ws = collapseWSRegex?.regex {
            s = ws.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func stripTags(_ s: String) -> String {
        guard let rx = stripTagsRegex?.regex else { return s }
        return rx.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
    }

    private nonisolated static func decodeHTMLEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}
