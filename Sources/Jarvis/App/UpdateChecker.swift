import Foundation

/// Passive, read-only once-per-launch check for a newer stable GitHub release.
/// Sends no app version, telemetry, or cookies, and never auto-downloads or auto-installs.
public enum UpdateChecker: Sendable {
    public static let releasesPageURL = URL(string: "https://github.com/kenveroworks/benson/releases/latest")!
    private static let latestAPIURL = URL(string: "https://api.github.com/repos/kenveroworks/benson/releases/latest")!
    private static let maxResponseBytes = 262_144

    private struct LatestReleasePayload: Decodable {
        let tag_name: String?
        let draft: Bool?
        let prerelease: Bool?
    }

    public static func parseVersion(_ raw: String, allowSuffix: Bool = false) -> [Int]? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        if allowSuffix, let cut = s.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            s = String(s[..<cut])
        } else if s.contains("-") || s.contains("+") {
            return nil
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(parts.count) else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part) else {
                return nil
            }
            nums.append(n)
        }
        return nums
    }

    public static func isNewerVersion(latest: String, current: String) -> Bool {
        guard let l = parseVersion(latest),
              let c = parseVersion(current, allowSuffix: true) else {
            return false
        }
        let count = max(l.count, c.count)
        for i in 0..<count {
            let lv = i < l.count ? l[i] : 0
            let cv = i < c.count ? c[i] : 0
            if lv != cv { return lv > cv }
        }
        return false
    }

    public static func extractNewerTag(from data: Data, currentVersion: String) -> String? {
        guard !data.isEmpty, data.count <= maxResponseBytes,
              let payload = try? JSONDecoder().decode(LatestReleasePayload.self, from: data),
              payload.draft != true,
              payload.prerelease != true,
              let rawTag = payload.tag_name?.trimmingCharacters(in: .whitespacesAndNewlines),
              isNewerVersion(latest: rawTag, current: currentVersion) else {
            return nil
        }
        let stripped = (rawTag.hasPrefix("v") || rawTag.hasPrefix("V")) ? String(rawTag.dropFirst()) : rawTag
        return "v\(stripped)"
    }

    public static func checkForUpdate(
        currentVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    ) async -> String? {
        guard let current = currentVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty,
              parseVersion(current, allowSuffix: true) != nil else {
            return nil
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 6
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData

        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: latestAPIURL)
        req.httpMethod = "GET"
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("Benson", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200 else {
            return nil
        }
        return extractNewerTag(from: data, currentVersion: current)
    }
}
