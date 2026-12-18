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
    }
  }
}

enum KeychainStore {
  private static let service = "app.momonga.studio"
  private static let legacyService = "im.rime.SquirrelStudio"

  static func get(_ account: KeychainAccount) -> String {
    if let hit = readRaw(account.rawValue, service: service), !hit.isEmpty {
      return hit
    }
    // Seamless one-time migration from legacy im.rime.SquirrelStudio keychain service.
    if let legacyHit = readRaw(account.rawValue, service: legacyService), !legacyHit.isEmpty {
      set(legacyHit, for: account)
      deleteRaw(account.rawValue, service: legacyService)
      return legacyHit
    }
    // Seamless one-way fallback from single legacy llm_api_key slot to OpenAI / Custom.
    if case .llmApiKey(let id) = account, (id == "openai" || id == "custom") {
      if let legacy = readRaw(KeychainAccount.legacyLLMApiKey.rawValue, service: service)
          ?? readRaw(KeychainAccount.legacyLLMApiKey.rawValue, service: legacyService),
         !legacy.isEmpty {
        return legacy
      }
    }
    return ""
  }

  static func set(_ value: String, for account: KeychainAccount) {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      delete(account)
      return
    }
    let data = Data(trimmed.utf8)
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account.rawValue
    ]
    let attrs: [String: Any] = [
      kSecValueData as String: data
    ]
    let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
    if updateStatus == errSecItemNotFound {
      var addQuery = query
      addQuery[kSecValueData as String] = data
      addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
      _ = SecItemAdd(addQuery as CFDictionary, nil)
    }
  }

  static func delete(_ account: KeychainAccount) {
    deleteRaw(account.rawValue, service: service)
    deleteRaw(account.rawValue, service: legacyService)
    if case .llmApiKey(let id) = account, (id == "openai" || id == "custom") {
      deleteRaw(KeychainAccount.legacyLLMApiKey.rawValue, service: service)
      deleteRaw(KeychainAccount.legacyLLMApiKey.rawValue, service: legacyService)
    }
  }

  private static func deleteRaw(_ rawAccount: String, service: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: rawAccount
    ]
    _ = SecItemDelete(query as CFDictionary)
  }

  private static func readRaw(_ rawAccount: String, service: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: rawAccount,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess,
          let data = item as? Data,
          let str = String(data: data, encoding: .utf8) else {
      return nil
    }
    return str
  }
}
