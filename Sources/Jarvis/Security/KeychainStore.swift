import Foundation
import Security

/// Thread-safe macOS Keychain storage for BYOK API keys (never stored in plaintext on disk),
/// with an in-memory read-through cache invalidated on `save`/`delete` to eliminate per-turn Keychain IPC overhead.
public enum KeychainStore {
    private final class CacheBox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Account: String?] = [:]

        func get(_ account: Account) -> String?? {
            lock.withLock { values[account] }
        }

        func set(_ account: Account, value: String?) {
            lock.withLock { values[account] = .some(value) }
        }
    }

    private static let service = "com.kenveroworks.benson.byok"
    private static let legacyService = "com.jarvis.desktop.byok"
    private static let cache = CacheBox()

    public enum Account: String, CaseIterable, Sendable {
        case openAI = "openai_api_key"
        case anthropic = "anthropic_api_key"
        case custom = "custom_api_key"
        case openRouter = "openrouter_api_key"
        case jev = "jev_api_key"
        case geminiDecision = "gemini_decision_api_key"
        case groq = "groq_api_key"
        case gemini = "gemini_api_key"
        case chatGPTSession = "chatgpt_session"
        case chatGPTRegistration = "chatgpt_registration"
    }

    @discardableResult
    public static func save(_ value: String, for account: Account) -> Bool {
        saveWithStatus(value, for: account) == errSecSuccess
    }

    @discardableResult
    public static func saveWithStatus(_ value: String, for account: Account) -> OSStatus {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return deleteWithStatus(account)
        }
        guard let data = trimmed.data(using: .utf8) else { return errSecParam }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue
        ]

        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            cache.set(account, value: trimmed)
            return errSecSuccess
        }
        guard updateStatus == errSecItemNotFound else {
            return updateStatus
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            cache.set(account, value: trimmed)
        }
        return addStatus
    }

    public static func describeError(_ status: OSStatus) -> String {
        switch status {
        case errSecAuthFailed:
            return "Keychain denied access (click Always Allow or rebuild with Benson Local Dev cert)"
        case errSecUserCanceled:
            return "Keychain prompt canceled"
        case errSecDuplicateItem:
            return "Duplicate Keychain entry"
        case errSecInteractionNotAllowed:
            return "Keychain is locked or unavailable"
        default:
            if let cfMessage = SecCopyErrorMessageString(status, nil) {
                let message = cfMessage as String
                if !message.isEmpty {
                    return message
                }
            }
            return "Keychain error (OSStatus \(status))"
        }
    }

    /// Check whether a key is stored in Keychain WITHOUT decrypting or loading the secret into memory.
    public static func exists(_ account: Account) -> Bool {
        if let cached = cache.get(account) {
            return cached != nil
        }
        for svc in [service, legacyService] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: svc,
                kSecAttrAccount as String: account.rawValue,
                kSecReturnData as String: false,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
                return true
            }
        }
        return false
    }

    public static func load(_ account: Account) -> String? {
        if let cached = cache.get(account) {
            return cached
        }
        var loaded: String? = nil
        var allNotFound = true
        for svc in [service, legacyService] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: svc,
                kSecAttrAccount as String: account.rawValue,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess,
               let data = result as? Data,
               let str = String(data: data, encoding: .utf8),
               !str.isEmpty {
                loaded = str
                break
            } else if status != errSecItemNotFound {
                allNotFound = false
            }
        }
        if loaded != nil || allNotFound {
            cache.set(account, value: loaded)
        }
        return loaded
    }

    @discardableResult
    public static func delete(_ account: Account) -> Bool {
        deleteWithStatus(account) == errSecSuccess
    }

    private static func deleteWithStatus(_ account: Account) -> OSStatus {
        var firstError: OSStatus = errSecSuccess
        for svc in [service, legacyService] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: svc,
                kSecAttrAccount as String: account.rawValue
            ]
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound && firstError == errSecSuccess {
                firstError = status
            }
        }
        if firstError == errSecSuccess {
            cache.set(account, value: nil)
        }
        return firstError
    }
}
