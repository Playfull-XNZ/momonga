import AppKit
import CryptoKit
import Darwin
import Foundation
import Security

/// Stored OpenAI "Sign in with ChatGPT" OAuth session (lives strictly in macOS Keychain).
struct OpenAIOAuthSession: Codable, Equatable {
  var accessToken: String
  var refreshToken: String
  var expiresAt: Date
  var clientID: String
  var email: String?
  var displayName: String?

  var accountLabel: String {
    if let email, !email.isEmpty { return email }
    if let displayName, !displayName.isEmpty { return displayName }
    return L("ChatGPT 账号", "ChatGPT Account")
  }
}

/// Official OpenAI "Sign in with ChatGPT" OAuth 2.0 + OIDC + PKCE loopback manager.
/// Uses OpenAI's documented dynamic client registration (`dynamic_agent_client`) + loopback
/// redirect (`http://127.0.0.1:<port>/auth/callback`) with `chatgpt.tokens.use.direct` scope.
@MainActor
final class OpenAIOAuthManager: ObservableObject {
  static let shared = OpenAIOAuthManager()

  private nonisolated static let authEndpoint = "https://auth.openai.com/api/accounts/authorize"
  private nonisolated static let tokenEndpoint = "https://auth.openai.com/api/accounts/oauth/token"
  private nonisolated static let revokeEndpoint = "https://auth.openai.com/api/accounts/oauth/revoke"
  private nonisolated static let modelsEndpoint = "https://api.openai.com/v1/models"
  private nonisolated static let apiResource = "https://api.openai.com/v1"
  private nonisolated static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
  private nonisolated static let dynamicEntryClientID = "dynamic_agent_client"
  private nonisolated static let preferredCallbackPort: UInt16 = 1455
  private nonisolated static let callbackPath = "/auth/callback"

  @Published private(set) var session: OpenAIOAuthSession?
  @Published private(set) var isSigningIn = false
  @Published private(set) var lastError: String?
  @Published private(set) var availableModels: [String] = []
  @Published private(set) var isFetchingModels = false

  private var activeListener: LoopbackHTTPListener?
  private var signInTask: Task<Void, Never>?
  private var activeSignInID: UUID?

  private var refreshTask: Task<String, Error>?
  private(set) var sessionGeneration = UUID()

  private static var keychainError: NSError {
    makeError(L("无法更新钥匙串，请检查权限后重试。", "Could not update Keychain. Check permissions and retry."))
  }

  var isSignedIn: Bool { session != nil }

  private let loadSession: () -> OpenAIOAuthSession?
  private let saveSession: (OpenAIOAuthSession) -> Bool
  private let removeSession: () -> Bool
  private let refresh: (OpenAIOAuthSession) async throws -> OpenAIOAuthSession
  private let revoke: (OpenAIOAuthSession) async -> Void

  private convenience init() {
    // The hotkey captures a generation before mic startup. Load credentials only
    // when the account UI opens or an authorized request needs them.
    self.init(session: nil,
              load: Self.loadSessionFromKeychain,
              save: Self.saveSessionToKeychain,
              remove: {
                let ok = KeychainStore.delete(.openAIOAuthSession)
                if ok { _ = KeychainStore.delete(.openAIOAuthClientID) }
                return ok
              },
              refresh: Self.refreshAccessToken,
              revoke: { await Self.revokeToken($0.refreshToken, clientID: $0.clientID) })
  }

  /// Re-checks Keychain if no session is loaded (e.g., if macOS Keychain was locked at launch).
  func reloadFromKeychainIfNeeded() {
    guard session == nil, !isSigningIn else { return }
    if let loaded = loadSession() {
      session = loaded
    }
  }

  init(session: OpenAIOAuthSession?,
       load: @escaping () -> OpenAIOAuthSession? = { nil },
       save: @escaping (OpenAIOAuthSession) -> Bool,
       remove: @escaping () -> Bool,
       refresh: @escaping (OpenAIOAuthSession) async throws -> OpenAIOAuthSession,
       revoke: @escaping (OpenAIOAuthSession) async -> Void) {
    self.session = session
    self.loadSession = load
    self.saveSession = save
    self.removeSession = remove
    self.refresh = refresh
    self.revoke = revoke
  }

  // MARK: - Public Auth Flow

  func startSignIn() {
    guard !isSigningIn else { return }
    lastError = nil
    isSigningIn = true
    let runID = UUID()
    activeSignInID = runID

    signInTask?.cancel()
    signInTask = Task { [weak self] in
      guard let self else { return }
      do {
        let verifier = try Self.randomBase64URL(byteCount: 48)
        let challenge = Self.sha256Base64URL(verifier)
        let state = try Self.randomBase64URL(byteCount: 24)
        let listener = try LoopbackHTTPListener(
          preferredPort: Self.preferredCallbackPort,
          expectedPath: Self.callbackPath,
          expectedState: state
        )
        guard self.activeSignInID == runID else {
          listener.stop()
          return
        }
        self.activeListener = listener
        defer {
          listener.stop()
          if self.activeListener === listener {
            self.activeListener = nil
          }
        }

        let redirectURI = "http://127.0.0.1:\(listener.boundPort)\(Self.callbackPath)"
        let hostID = try Self.loadOrCreateHostID()
        let savedClientID = KeychainStore.get(.openAIOAuthClientID).trimmingCharacters(in: .whitespacesAndNewlines)
        let isInitialDynamic = savedClientID.isEmpty
        let requestClientID = isInitialDynamic ? Self.dynamicEntryClientID : savedClientID

        guard var comps = URLComponents(string: Self.authEndpoint) else {
          throw Self.makeError(L("无法构建 OpenAI 授权链接", "Unable to build OpenAI sign-in URL"))
        }
        var items: [URLQueryItem] = [
          URLQueryItem(name: "response_type", value: "code"),
          URLQueryItem(name: "client_id", value: requestClientID),
          URLQueryItem(name: "redirect_uri", value: redirectURI),
          URLQueryItem(name: "scope", value: Self.scopes),
          URLQueryItem(name: "resource", value: Self.apiResource),
          URLQueryItem(name: "state", value: state),
          URLQueryItem(name: "code_challenge", value: challenge),
          URLQueryItem(name: "code_challenge_method", value: "S256"),
          URLQueryItem(name: "ext_agent_host_id", value: hostID)
        ]
        if isInitialDynamic {
          items.append(URLQueryItem(name: "agent_name_hint", value: "Momonga"))
        }
        comps.queryItems = items

        guard let authURL = comps.url else {
          throw Self.makeError(L("无法生成授权地址", "Unable to create sign-in URL"))
        }

        guard NSWorkspace.shared.open(authURL) else {
          throw Self.makeError(L("无法打开浏览器完成登录", "Unable to open browser for sign-in"))
        }

        let callback = try await listener.waitForCallback(timeoutSeconds: 180)
        guard self.activeSignInID == runID else { return }
        guard callback["state"] == state else {
          throw Self.makeError(L("授权校验未通过，请重新登录", "Authorization verification failed. Please sign in again."))
        }
        if let err = callback["error"], !err.isEmpty {
          let desc = callback["error_description"] ?? err
          throw Self.makeError(L("授权未完成：\(desc)", "Sign-in incomplete: \(desc)"))
        }
        guard let code = callback["code"], !code.isEmpty else {
          throw Self.makeError(L("未收到授权码", "No authorization code received"))
        }

        let issuedClientID = callback["client_id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let exchangeClientID = (issuedClientID?.isEmpty == false) ? issuedClientID! : requestClientID

        let newSession = try await Self.exchangeAuthorizationCode(
          code: code,
          codeVerifier: verifier,
          redirectURI: redirectURI,
          clientID: exchangeClientID
        )
        guard self.activeSignInID == runID else { return }

        if !newSession.clientID.isEmpty && newSession.clientID != Self.dynamicEntryClientID {
          guard KeychainStore.set(newSession.clientID, for: .openAIOAuthClientID) else { throw Self.keychainError }
        }
        guard self.saveSession(newSession) else { throw Self.keychainError }
        self.invalidateRefresh()
        self.session = newSession
        self.isSigningIn = false
        self.activeSignInID = nil
        self.lastError = nil

        await self.refreshModels(silent: true)
      } catch is CancellationError {
        if self.activeSignInID == runID {
          self.isSigningIn = false
          self.activeSignInID = nil
        }
      } catch {
        if self.activeSignInID == runID {
          self.isSigningIn = false
          self.activeSignInID = nil
          self.lastError = error.localizedDescription
        }
      }
    }
  }

  func cancelSignIn() {
    activeSignInID = nil
    signInTask?.cancel()
    signInTask = nil
    activeListener?.stop()
    activeListener = nil
    isSigningIn = false
  }

  func signOut() {
    cancelSignIn()
    invalidateRefresh()
    guard removeSession() else {
      lastError = Self.keychainError.localizedDescription
      return
    }
    let old = session
    session = nil
    availableModels = []
    lastError = nil

    if let old, !old.refreshToken.isEmpty {
      Task { await revoke(old) }
    }
  }

  private func invalidateRefresh() {
    sessionGeneration = UUID()
    refreshTask?.cancel()
    refreshTask = nil
  }

  static func generation(for settings: AppSettings) -> UUID? {
    guard settings.polishMode != .raw, settings.llmProvider == .openai,
          settings.openAIAuthMode == .chatGPTOAuth else { return nil }
    return shared.sessionGeneration
  }

  /// Bind the original request and its single 401 retry to the same sign-in.
  func sendAuthorized<Body>(
    generation: UUID, send: (String) async throws -> (Body, URLResponse)
  ) async throws -> (Body, URLResponse) {
    func checkSession() throws {
      try Task.checkCancellation()
      guard generation == sessionGeneration else { throw CancellationError() }
    }
    try checkSession()
    let first = try await accessToken()
    try checkSession()
    let result = try await send(first)
    try checkSession()
    guard (result.1 as? HTTPURLResponse)?.statusCode == 401 else { return result }
    let renewed = try await accessToken(forceRefresh: true)
    try checkSession()
    let retry = try await send(renewed)
    try checkSession()
    return retry
  }

  // Sign-out and refresh commits share the main actor. Network I/O suspends the actor.
  func accessToken(forceRefresh: Bool = false) async throws -> String {
    reloadFromKeychainIfNeeded()
    guard let current = session else {
      throw Self.makeError(L("请先登录 ChatGPT 账号", "Sign in to ChatGPT first."))
    }
    if !forceRefresh && Date() < current.expiresAt.addingTimeInterval(-90) { return current.accessToken }
    guard !current.refreshToken.isEmpty else {
      _ = removeSession()
      invalidateRefresh()
      session = nil
      availableModels = []
      throw Self.makeError(L("ChatGPT 登录已过期，请重新登录", "ChatGPT session expired. Please sign in again."))
    }
    let generation = sessionGeneration
    let task: Task<String, Error>
    if let existing = refreshTask {
      task = existing
    } else {
      task = Task { @MainActor in
        defer { if self.sessionGeneration == generation { self.refreshTask = nil } }
        do {
          let refreshed = try await self.refresh(current)
          guard self.sessionGeneration == generation, !Task.isCancelled else { throw CancellationError() }
          guard self.saveSession(refreshed) else { throw Self.keychainError }
          self.session = refreshed
          return refreshed.accessToken
        } catch {
          if self.sessionGeneration == generation,
             let oauthErr = error as NSError?,
             oauthErr.domain == "OpenAIOAuth",
             oauthErr.code == -401 {
            _ = self.removeSession()
            self.invalidateRefresh()
            self.session = nil
            self.availableModels = []
          }
          throw error
        }
      }
      refreshTask = task
    }
    let token = try await task.value
    guard sessionGeneration == generation else { throw CancellationError() }
    return token
  }

  func refreshModels(silent: Bool = false) async {
    guard isSignedIn else { return }
    let generation = sessionGeneration
    isFetchingModels = true
    defer { isFetchingModels = false }
    do {
      let token = try await self.accessToken(forceRefresh: false)
      let models: [String]
      do {
        models = try await Self.fetchAvailableModels(accessToken: token)
      } catch let err as NSError where err.domain == "OpenAIOAuth" && err.code == 401 {
        guard sessionGeneration == generation else { return }
        let refreshedToken = try await self.accessToken(forceRefresh: true)
        models = try await Self.fetchAvailableModels(accessToken: refreshedToken)
      }
      guard sessionGeneration == generation else { return }
      availableModels = models
      if !silent { lastError = nil }
    } catch {
      if !silent && sessionGeneration == generation {
        lastError = L("获取模型列表失败：\(error.localizedDescription)", "Failed to load models: \(error.localizedDescription)")
      }
    }
  }

  // MARK: - Token & Models HTTP

  private nonisolated static func exchangeAuthorizationCode(
    code: String,
    codeVerifier: String,
    redirectURI: String,
    clientID: String
  ) async throws -> OpenAIOAuthSession {
    let params: [(String, String)] = [
      ("grant_type", "authorization_code"),
      ("code", code),
      ("redirect_uri", redirectURI),
      ("client_id", clientID),
      ("code_verifier", codeVerifier),
      ("resource", apiResource)
    ]
    return try await requestToken(params: params, fallbackClientID: clientID, existingSession: nil)
  }

  fileprivate nonisolated static func refreshAccessToken(for existing: OpenAIOAuthSession) async throws -> OpenAIOAuthSession {
    let params: [(String, String)] = [
      ("grant_type", "refresh_token"),
      ("refresh_token", existing.refreshToken),
      ("client_id", existing.clientID),
      ("resource", apiResource)
    ]
    return try await requestToken(params: params, fallbackClientID: existing.clientID, existingSession: existing)
  }

  private nonisolated static func requestToken(
    params: [(String, String)],
    fallbackClientID: String,
    existingSession: OpenAIOAuthSession?
  ) async throws -> OpenAIOAuthSession {
    guard let url = URL(string: tokenEndpoint) else {
      throw makeError(L("授权服务地址无效", "Invalid authorization service URL"))
    }
    var req = URLRequest(url: url, timeoutInterval: 20)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    req.httpBody = formEncode(params).data(using: .utf8)

    let (data, resp) = try await ServiceTransport.session.data(for: req)
    guard let http = resp as? HTTPURLResponse else {
      throw makeError(L("授权服务响应异常", "Unexpected authorization server response"))
    }
    guard (200...299).contains(http.statusCode) else {
      let classified = classifyTokenError(statusCode: http.statusCode, data: data)
      if existingSession != nil && classified.isPermanentAuthFailure {
        throw NSError(
          domain: "OpenAIOAuth",
          code: -401,
          userInfo: [NSLocalizedDescriptionKey: L("ChatGPT 登录已失效，请重新登录（\(classified.detail)）", "ChatGPT session expired. Please sign in again (\(classified.detail)).")]
        )
      }
      throw makeError(L("登录失败：\(classified.detail)", "Sign-in failed: \(classified.detail)"))
    }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let accessToken = obj["access_token"] as? String,
          !accessToken.isEmpty else {
      throw makeError(L("未能完成登录，请重试", "Could not complete sign-in. Please try again."))
    }

    let refreshToken = (obj["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      ?? existingSession?.refreshToken ?? ""
    let expiresIn: Double = {
      guard let num = obj["expires_in"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return 3600 }
      let v = num.doubleValue
      return v.isFinite ? max(120, v) : 3600
    }()
    let returnedClientID = (obj["client_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      ?? fallbackClientID

    let claims = decodeJWTClaims(obj["id_token"] as? String)
    let email = (claims?["email"] as? String) ?? existingSession?.email
    let name = (claims?["name"] as? String) ?? existingSession?.displayName

    return OpenAIOAuthSession(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiresAt: Date().addingTimeInterval(expiresIn),
      clientID: returnedClientID,
      email: email,
      displayName: name
    )
  }

  private nonisolated static func revokeToken(_ token: String, clientID: String) async {
    guard let url = URL(string: revokeEndpoint) else { return }
    var req = URLRequest(url: url, timeoutInterval: 10)
    req.httpMethod = "POST"
    req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    req.httpBody = formEncode([
      ("token", token),
      ("client_id", clientID)
    ]).data(using: .utf8)
    _ = try? await ServiceTransport.session.data(for: req)
  }

  private nonisolated static func fetchAvailableModels(accessToken: String) async throws -> [String] {
    guard let url = URL(string: modelsEndpoint) else { return [] }
    var req = URLRequest(url: url, timeoutInterval: 12)
    req.httpMethod = "GET"
    req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Accept")

    let (data, resp) = try await ServiceTransport.session.data(for: req)
    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
      let code = (resp as? HTTPURLResponse)?.statusCode
      throw NSError(
        domain: "OpenAIOAuth",
        code: code ?? -1,
        userInfo: [NSLocalizedDescriptionKey: code.map { L("服务暂不可用（\($0)）", "Service unavailable (\($0))") } ?? L("网络连接异常", "Network error")]
      )
    }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return []
    }
    let list = (obj["data"] as? [[String: Any]]) ?? (obj["models"] as? [[String: Any]]) ?? []
    var listed: [String] = []
    var fallback: [String] = []
    for item in list {
      guard let id = (item["id"] as? String) ?? (item["slug"] as? String), !id.isEmpty else { continue }
      if let vis = item["visibility"] as? String {
        if vis == "list" { listed.append(id) }
      } else {
        let low = id.lowercased()
        if low.hasPrefix("gpt-") || low.hasPrefix("o1") || low.hasPrefix("o3") || low.hasPrefix("o4") || low.contains("codex") {
          if !low.contains("audio") && !low.contains("realtime") && !low.contains("transcribe") && !low.contains("tts") && !low.contains("image") {
            fallback.append(id)
          }
        }
      }
    }
    let picked = listed.isEmpty ? fallback : listed
    var seen = Set<String>()
    return picked.filter { seen.insert($0).inserted }
  }

  // MARK: - Keychain & Crypto Helpers

  fileprivate nonisolated static func loadSessionFromKeychain() -> OpenAIOAuthSession? {
    let raw = KeychainStore.get(.openAIOAuthSession)
    guard !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(OpenAIOAuthSession.self, from: data)
  }

  private static func saveSessionToKeychain(_ session: OpenAIOAuthSession) -> Bool {
    guard let data = try? JSONEncoder().encode(session),
          let str = String(data: data, encoding: .utf8) else { return false }
    return KeychainStore.set(str, for: .openAIOAuthSession)
  }

  private static func loadOrCreateHostID() throws -> String {
    let existing = KeychainStore.get(.openAIOAuthHostID).trimmingCharacters(in: .whitespacesAndNewlines)
    if !existing.isEmpty { return existing }
    let fresh = UUID().uuidString.lowercased()
    guard KeychainStore.set(fresh, for: .openAIOAuthHostID) else { throw keychainError }
    return fresh
  }

  private nonisolated static func randomBase64URL(byteCount: Int) throws -> String {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    guard SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) == errSecSuccess else { throw makeError(L("无法生成登录验证参数", "Unable to generate sign-in parameters")) }
    return base64URLEncode(Data(bytes))
  }

  private nonisolated static func sha256Base64URL(_ input: String) -> String {
    let digest = SHA256.hash(data: Data(input.utf8))
    return base64URLEncode(Data(digest))
  }

  private nonisolated static func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  private nonisolated static func formEncode(_ pairs: [(String, String)]) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-._~")
    return pairs.map { k, v in
      let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
      let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
      return "\(ek)=\(ev)"
    }.joined(separator: "&")
  }

  private nonisolated static func decodeJWTClaims(_ jwt: String?) -> [String: Any]? {
    guard let jwt else { return nil }
    let parts = jwt.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var b64 = String(parts[1])
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let rem = b64.count % 4
    if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
    guard let data = Data(base64Encoded: b64) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  }

  nonisolated static func parseOAuthError(from data: Data) -> (code: String?, detail: String?) {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return (nil, nil)
    }
    var code: String?
    var detail: String?
    if let err = obj["error"] as? String, !err.isEmpty {
      code = err
    } else if let errObj = obj["error"] as? [String: Any] {
      if let c = errObj["code"] as? String, !c.isEmpty {
        code = c
      } else if let t = errObj["type"] as? String, !t.isEmpty {
        code = t
      }
      if let msg = errObj["message"] as? String, !msg.isEmpty {
        detail = msg
      }
    }
    if let desc = obj["error_description"] as? String, !desc.isEmpty {
      detail = desc
    }
    if detail == nil {
      detail = code
    }
    return (code, detail)
  }

  nonisolated static func classifyTokenError(statusCode: Int, data: Data) -> (isPermanentAuthFailure: Bool, detail: String) {
    let parsed = parseOAuthError(from: data)
    let detail = parsed.detail ?? L("状态码 \(statusCode)", "HTTP \(statusCode)")
    let lowerCode = parsed.code?.lowercased() ?? ""
    let lowerDetail = detail.lowercased()
    let permanentCodes: Set<String> = ["invalid_grant", "invalid_client"]
    let isAuthClientStatus = statusCode == 400 || statusCode == 403
    let isPermanent = statusCode == 401 || (isAuthClientStatus && (
      permanentCodes.contains(lowerCode)
      || lowerCode.contains("refresh_token")
      || lowerDetail.contains("invalid_grant")
      || lowerDetail.contains("invalid_client")
      || lowerDetail.contains("refresh_token")
    ))
    return (isPermanent, detail)
  }

  fileprivate nonisolated static func makeError(_ message: String) -> NSError {
    NSError(domain: "OpenAIOAuth", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
  }

}

// MARK: - Minimal POSIX 127.0.0.1 Loopback OAuth Listener

final class LoopbackHTTPListener: @unchecked Sendable {
  let boundPort: UInt16
  private let expectedPath: String
  private let expectedState: String
  private var listenFD: Int32 = -1
  private var wakeReadFD: Int32 = -1
  private var wakeWriteFD: Int32 = -1
  private let lock = NSLock()
  private var stopped = false
  private var acceptLoopRunning = false

  #if MOMONGA_TESTS
  var testDescriptors: [Int32] { lock.withLock { [listenFD, wakeReadFD, wakeWriteFD] } }
  #endif

  init(preferredPort: UInt16, expectedPath: String, expectedState: String) throws {
    self.expectedPath = expectedPath
    self.expectedState = expectedState
    let fd = try Self.createBoundSocket(port: preferredPort)
      ?? Self.createBoundSocket(port: 0)
    guard let validFD = fd else {
      throw NSError(domain: "OpenAIOAuth", code: -10, userInfo: [NSLocalizedDescriptionKey: L("无法接收本机登录回调，请稍后重试", "Unable to listen for sign-in callback. Please try again.")])
    }
    var addr = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let rc = withUnsafeMutablePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(validFD, $0, &len)
      }
    }
    guard rc == 0 else {
      close(validFD)
      throw NSError(domain: "OpenAIOAuth", code: -11, userInfo: [NSLocalizedDescriptionKey: L("无法初始化本机登录回调", "Unable to initialize local sign-in callback")])
    }
    var pipeFDs: [Int32] = [-1, -1]
    if pipe(&pipeFDs) == 0 {
      _ = fcntl(pipeFDs[0], F_SETFL, O_NONBLOCK)
      _ = fcntl(pipeFDs[1], F_SETFL, O_NONBLOCK)
      _ = fcntl(pipeFDs[0], F_SETFD, FD_CLOEXEC)
      _ = fcntl(pipeFDs[1], F_SETFD, FD_CLOEXEC)
      self.wakeReadFD = pipeFDs[0]
      self.wakeWriteFD = pipeFDs[1]
    }
    self.listenFD = validFD
    self.boundPort = UInt16(bigEndian: addr.sin_port)
  }

  deinit {
    stop()
  }

  func stop() {
    let (fdToClose, wakeW, wakeR): (Int32, Int32, Int32) = lock.withLock {
      stopped = true
      if wakeWriteFD >= 0 {
        // wakeWriteFD is O_NONBLOCK; write inside the lock so the accept loop's defer cannot close/reuse it concurrently.
        var byte: UInt8 = 1
        _ = write(wakeWriteFD, &byte, 1)
      }
      if acceptLoopRunning {
        return (-1, -1, -1)
      }
      let fd = listenFD
      listenFD = -1
      let r = wakeReadFD
      let w = wakeWriteFD
      wakeReadFD = -1
      wakeWriteFD = -1
      return (fd, w, r)
    }
    if wakeW >= 0 { close(wakeW) }
    if wakeR >= 0 { close(wakeR) }
    if fdToClose >= 0 {
      shutdown(fdToClose, SHUT_RDWR)
      close(fdToClose)
    }
  }

  func waitForCallback(timeoutSeconds: TimeInterval) async throws -> [String: String] {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        let finishLock = NSLock()
        var finished = false
        let resolve: (Result<[String: String], Error>) -> Void = { result in
          let shouldResume: Bool = finishLock.withLock {
            if finished { return false }
            finished = true
            return true
          }
          if shouldResume {
            cont.resume(with: result)
          }
        }

        let deadline = DispatchTime.now() + timeoutSeconds
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline) { [weak self] in
          self?.stop()
          resolve(.failure(NSError(domain: "OpenAIOAuth", code: -12, userInfo: [NSLocalizedDescriptionKey: L("登录超时，请重试", "Sign-in timed out. Please try again.")])))
        }

        let (fdOpt, wakeR, wakeW): (Int32?, Int32, Int32) = self.lock.withLock {
          guard !self.stopped, self.listenFD >= 0 else { return (nil, -1, -1) }
          self.acceptLoopRunning = true
          return (self.listenFD, self.wakeReadFD, self.wakeWriteFD)
        }
        guard let ownedFD = fdOpt else {
          resolve(.failure(CancellationError()))
          return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
          defer {
            let (shouldClose, wR, wW): (Bool, Int32, Int32) = self?.lock.withLock {
              self?.acceptLoopRunning = false
              let r = self?.wakeReadFD ?? -1
              let w = self?.wakeWriteFD ?? -1
              self?.wakeReadFD = -1
              self?.wakeWriteFD = -1
              if self?.listenFD == ownedFD {
                self?.listenFD = -1
                return (true, r, w)
              }
              return (false, r, w)
            } ?? (true, wakeR, wakeW)
            if wR >= 0 { close(wR) }
            if wW >= 0 { close(wW) }
            if shouldClose && ownedFD >= 0 {
              shutdown(ownedFD, SHUT_RDWR)
              close(ownedFD)
            }
          }
          guard let self else {
            resolve(.failure(CancellationError()))
            return
          }
          while true {
            if self.lock.withLock({ self.stopped }) {
              resolve(.failure(CancellationError()))
              return
            }

            var pfds = wakeR >= 0
              ? [pollfd(fd: ownedFD, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeR, events: Int16(POLLIN), revents: 0)]
              : [pollfd(fd: ownedFD, events: Int16(POLLIN), revents: 0)]
            let pollRC = poll(&pfds, nfds_t(pfds.count), 500)
            if pollRC == 0 {
              continue
            }
            if pollRC < 0 {
              if errno == EINTR { continue }
              let wasStopped = self.lock.withLock { self.stopped }
              resolve(.failure(wasStopped
                ? CancellationError()
                : NSError(domain: "OpenAIOAuth", code: -13, userInfo: [NSLocalizedDescriptionKey: L("登录连接已中断，请重试", "Sign-in connection interrupted. Please try again.")])))
              return
            }
            if self.lock.withLock({ self.stopped }) {
              resolve(.failure(CancellationError()))
              return
            }
            guard (pfds[0].revents & Int16(POLLIN)) != 0 else { continue }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
              $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                accept(ownedFD, $0, &clientLen)
              }
            }
            if clientFD < 0 {
              if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK || errno == ECONNABORTED { continue }
              let wasStopped = self.lock.withLock { self.stopped }
              resolve(.failure(wasStopped
                ? CancellationError()
                : NSError(domain: "OpenAIOAuth", code: -13, userInfo: [NSLocalizedDescriptionKey: L("登录连接已中断，请重试", "Sign-in connection interrupted. Please try again.")])))
              return
            }

            if let query = self.handleClient(clientFD) {
              resolve(.success(query))
              return
            }
          }
        }
      }
    } onCancel: { [weak self] in
      self?.stop()
    }
  }

  private static func sendAll(_ fd: Int32, bytes: [UInt8]) {
    var offset = 0
    bytes.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      while offset < raw.count {
        let sent = send(fd, base.advanced(by: offset), raw.count - offset, 0)
        if sent < 0 && errno == EINTR { continue }
        guard sent > 0 else { return }
        offset += sent
      }
    }
  }

  private func handleClient(_ clientFD: Int32) -> [String: String]? {
    defer {
      _ = shutdown(clientFD, SHUT_WR)
      close(clientFD)
    }
    _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
    let clientFlags = fcntl(clientFD, F_GETFL, 0)
    if clientFlags >= 0 {
      _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
    }
    var noSigPipe: Int32 = 1
    setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    // Drain request headers through \r\n\r\n (capped at 16 KB) so the browser never receives
    // a TCP RST from unread headers when we respond and close the socket.
    let maxHeaderBytes = 16 * 1024
    var rawBytes: [UInt8] = []
    rawBytes.reserveCapacity(2048)
    var chunk = [UInt8](repeating: 0, count: 2048)
    var lineEnd: Int? = nil
    var headersComplete = false
    while rawBytes.count < maxHeaderBytes {
      let remaining = maxHeaderBytes - rawBytes.count
      let n = recv(clientFD, &chunk, min(chunk.count, remaining), 0)
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { break }
      let prevCount = rawBytes.count
      rawBytes.append(contentsOf: chunk[0..<n])
      if lineEnd == nil {
        let start = max(0, prevCount - 1)
        let limit = rawBytes.count - 1
        if start < limit {
          for idx in start..<limit where rawBytes[idx] == 13 && rawBytes[idx + 1] == 10 {
            lineEnd = idx
            break
          }
        }
      }
      let hdrStart = max(0, prevCount - 3)
      let hdrLimit = rawBytes.count - 3
      if hdrStart < hdrLimit {
        for idx in hdrStart..<hdrLimit where rawBytes[idx] == 13 && rawBytes[idx + 1] == 10 && rawBytes[idx + 2] == 13 && rawBytes[idx + 3] == 10 {
          headersComplete = true
          break
        }
      }
      if headersComplete { break }
    }
    let slice = lineEnd.map { rawBytes[0..<$0] } ?? rawBytes[...]
    guard !slice.isEmpty, let firstLine = String(bytes: slice, encoding: .utf8) else {
      return nil
    }
    let parts = firstLine.split(separator: " ")
    guard parts.count >= 2, parts[0] == "GET" else {
      Self.sendAll(clientFD, bytes: Array("HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
      return nil
    }
    let rawTarget = String(parts[1])
    let comps: URLComponents?
    if rawTarget.hasPrefix("http://") || rawTarget.hasPrefix("https://") {
      comps = URLComponents(string: rawTarget)
    } else if rawTarget.hasPrefix("/") {
      comps = URLComponents(string: "http://127.0.0.1\(rawTarget)")
    } else {
      comps = nil
    }
    guard let comps else { return nil }
    guard comps.path == expectedPath else {
      Self.sendAll(clientFD, bytes: Array("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
      return nil
    }

    var params: [String: String] = [:]
    for item in comps.queryItems ?? [] {
      params[item.name] = item.value ?? ""
    }

    // Reject stray or spoofed local requests whose `state` does not match this sign-in attempt,
    // keeping the listener alive for the real OAuth callback.
    guard params["state"] == expectedState else {
      Self.sendAll(clientFD, bytes: Array("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
      return nil
    }

    let ok = (params["error"] == nil && !(params["code"] ?? "").isEmpty)
    let title = ok ? L("已连接 ChatGPT", "Connected to ChatGPT") : L("授权未完成", "Sign-In Incomplete")
    let subtitle = ok
      ? L("现在可以关闭此页面，返回小飞鼠继续使用。", "You can close this tab and return to Momonga.")
      : L("请返回小飞鼠查看详情或重试。", "Return to Momonga for details or try again.")
    let html = """
    <!doctype html>
    <html lang="\(L("zh-CN", "en"))">
    <head>
      <meta charset="utf-8" />
      <title>\(title) · \(L("小飞鼠", "Momonga"))</title>
      <style>
        body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; display: flex; align-items: center; justify-content: center; height: 100vh; margin: 0; background: #141416; color: #f5f5f7; }
        .card { text-align: center; padding: 32px 40px; border-radius: 16px; background: rgba(255,255,255,0.06); border: 1px solid rgba(255,255,255,0.12); max-width: 360px; }
        h1 { font-size: 18px; margin: 0 0 8px; font-weight: 600; }
        p { font-size: 13px; color: #a1a1a6; margin: 0; line-height: 1.5; }
      </style>
    </head>
    <body><div class="card"><h1>\(title)</h1><p>\(subtitle)</p></div></body>
    </html>
    """
    let bodyBytes = Array(html.utf8)
    let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyBytes.count)\r\nConnection: close\r\n\r\n"
    Self.sendAll(clientFD, bytes: Array(header.utf8))
    Self.sendAll(clientFD, bytes: bodyBytes)
    return params
  }

  private static func createBoundSocket(port: UInt16) throws -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    let flags = fcntl(fd, F_GETFL, 0)
    if flags >= 0 {
      _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

    let bindRC = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindRC == 0, listen(fd, 4) == 0 else {
      close(fd)
      return nil
    }
    return fd
  }
}
