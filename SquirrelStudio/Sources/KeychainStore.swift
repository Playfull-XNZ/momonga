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

enum KeychainStore {
  private static let service = "app.momonga.studio"
  private static let legacyService = "im.rime.SquirrelStudio"

  private static let lock = NSLock()

  static func get(_ account: KeychainAccount) -> String {
    guard account != .invalid else { return "" }
    return lock.withLock {
      do {
        if let hit = try readRaw(account.rawValue, service: service) { return hit }
        if let legacyHit = try readRaw(account.rawValue, service: legacyService) {
          _ = migrate(legacyHit,
                      write: { writeRaw($0, for: account) },
                      readBack: { try readRaw(account.rawValue, service: service) },
                      removeOld: { deleteRaw(account.rawValue, service: legacyService) })
          return legacyHit
        }
        // Never use an unscoped historical token on a custom origin.
        if account == .llmApiKey("openai") {
          let legacy = KeychainAccount.legacyLLMApiKey.rawValue
          return try readRaw(legacy, service: service) ?? readRaw(legacy, service: legacyService) ?? ""
        }
      } catch {
        // A locked or denied entry is not evidence that the credential is absent.
      }
      return ""
    }
  }

  @discardableResult
  static func set(_ value: String, for account: KeychainAccount) -> Bool {
    guard account != .invalid else { return false }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return delete(account) }
    return lock.withLock {
      writeRaw(trimmed, for: account) && (try? readRaw(account.rawValue, service: service)) == trimmed
    }
  }

  private static func query(_ account: String, service: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account
    ]
  }

  static func migrate(_ value: String, write: (String) -> Bool, readBack: () throws -> String?,
                      removeOld: () -> Bool) -> Bool {
    guard write(value), (try? readBack()) == value else { return false }
    return removeOld()
  }

  private static func writeRaw(_ value: String, for account: KeychainAccount) -> Bool {
    let data = Data(value.utf8)
    var item = query(account.rawValue, service: service)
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
    return lock.withLock {
      // Delete fallback slots first so a failed deletion cannot revive an old credential.
      if account == .llmApiKey("openai") {
        let legacy = KeychainAccount.legacyLLMApiKey.rawValue
        guard deleteRaw(legacy, service: legacyService), deleteRaw(legacy, service: service) else { return false }
      }
      return deleteRaw(account.rawValue, service: legacyService) && deleteRaw(account.rawValue, service: service)
    }
  }

  private static func deleteRaw(_ account: String, service: String) -> Bool {
    let status = SecItemDelete(query(account, service: service) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }

  private static func readRaw(_ account: String, service: String) throws -> String? {
    var request = query(account, service: service)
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
