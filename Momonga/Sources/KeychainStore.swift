import Foundation
import Security

enum KeychainAccount: Hashable {
  case doubaoApiKey
  case doubaoAppKey
  case doubaoAccessKey
  case dashscopeApiKey
  case asrApiKey(String) // e.g. "openai", "groq", "siliconflow", "custom"
  case llmApiKey(String) // e.g. "openai", "deepseek", "gemini", "volcArk", "openrouter", "custom"
  case openAIOAuthSession
  case openAIOAuthHostID
  case openAIOAuthClientID
  case legacyLLMApiKey
  case scoped(String, String)
  case invalid

  var rawValue: String {
    switch self {
    case .doubaoApiKey: return "doubao_api_key"
    case .doubaoAppKey: return "doubao_app_key"
    case .doubaoAccessKey: return "doubao_access_key"
    case .dashscopeApiKey: return "dashscope_api_key"
    case .asrApiKey(let id): return "asr_api_key_\(id)"
    case .llmApiKey(let id): return "llm_api_key_\(id)"
    case .openAIOAuthSession: return "openai_oauth_session"
    case .openAIOAuthHostID: return "openai_oauth_host_id"
    case .openAIOAuthClientID: return "openai_oauth_client_id"
    case .legacyLLMApiKey: return "llm_api_key"
    case .scoped(let id, let origin): return "\(id)@\(origin)"
    case .invalid: return ""
    }
  }
}

enum KeychainReadResult: Equatable {
  case value(String)
  case notFound
  case error(OSStatus)
}

enum KeychainStore {
  private static let service = "app.momonga.studio"
  private static let lock = NSLock()
  private static var cache: [KeychainAccount: String] = [:]

  #if MOMONGA_TESTS
  /// Offscreen renders read every secret from here. While it is set, any write or deletion stops
  /// the process before it reaches the login Keychain.
  nonisolated(unsafe) static var testRead: ((KeychainAccount) -> KeychainReadResult)?
  #endif

  static func get(_ account: KeychainAccount) -> String {
    switch readStatus(account) {
    case .value(let val): return val
    case .notFound, .error: return ""
    }
  }

  static func readStatus(_ account: KeychainAccount) -> KeychainReadResult {
    guard account != .invalid else { return .notFound }
    #if MOMONGA_TESTS
    if let testRead { return testRead(account) }
    #endif
    return lock.withLock {
      if let cached = cache[account] {
        return .value(cached)
      }
      do {
        if let hit = try readRaw(account) {
          cache[account] = hit
          return .value(hit)
        }
        if account == .llmApiKey("openai") {
          if let legacy = try readRaw(.legacyLLMApiKey) {
            cache[account] = legacy
            return .value(legacy)
          }
        }
        return .notFound
      } catch let err as NSError {
        return .error(OSStatus(err.code))
      }
    }
  }

  static func credential(for account: KeychainAccount, read: (KeychainAccount) throws -> String?) -> String {
    guard account != .invalid else { return "" }
    do {
      if let hit = try read(account) { return hit }
      // The unscoped token belongs only to the default OpenAI endpoint.
      if account == .llmApiKey("openai") { return try read(.legacyLLMApiKey) ?? "" }
    } catch {
      // A locked or denied entry must not trigger fallback.
      return ""
    }
    return ""
  }

  /// Posted after a write or deletion, so status shown elsewhere can read the credential again.
  static let didChange = Notification.Name("app.momonga.keychain.didChange")

  @discardableResult
  static func set(_ value: String, for account: KeychainAccount) -> Bool {
    guard account != .invalid else { return false }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return delete(account) }
    defer { NotificationCenter.default.post(name: didChange, object: nil) }
    return lock.withLock {
      let ok = writeRaw(trimmed, for: account) && (try? readRaw(account)) == trimmed
      if ok {
        cache[account] = trimmed
      } else {
        cache.removeValue(forKey: account)
      }
      return ok
    }
  }

  private static func query(_ account: KeychainAccount) -> [String: Any] {
    #if MOMONGA_TESTS
    precondition(testRead == nil, "A test with a stand-in Keychain reached the login Keychain")
    #endif
    return [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account.rawValue
    ]
  }

  private static func writeRaw(_ value: String, for account: KeychainAccount) -> Bool {
    let data = Data(value.utf8)
    var item = query(account)
    let attrs = [kSecValueData as String: data]
    var status = SecItemUpdate(item as CFDictionary, attrs as CFDictionary)
    if status == errSecItemNotFound {
      item[kSecValueData as String] = data
      item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
      status = SecItemAdd(item as CFDictionary, nil)
    }
    return status == errSecSuccess
  }

  @discardableResult
  static func delete(_ account: KeychainAccount) -> Bool {
    guard account != .invalid else { return false }
    defer { NotificationCenter.default.post(name: didChange, object: nil) }
    return lock.withLock {
      cache.removeValue(forKey: account)
      // Remove the fallback first so a failed deletion cannot revive an old credential.
      if account == .llmApiKey("openai") {
        cache.removeValue(forKey: .legacyLLMApiKey)
        if !deleteRaw(.legacyLLMApiKey) { return false }
      }
      return deleteRaw(account)
    }
  }

  private static func deleteRaw(_ account: KeychainAccount) -> Bool {
    let status = SecItemDelete(query(account) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }

  private static func readRaw(_ account: KeychainAccount) throws -> String? {
    var request = query(account)
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data, let result = String(data: data, encoding: .utf8) else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status == errSecSuccess ? errSecDecode : status))
    }
    return result
  }
}
