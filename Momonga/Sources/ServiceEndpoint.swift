import Foundation
import os

/// The origin is derived from the exact URL sent to URLSession.
struct ServiceEndpoint {
  let url: URL
  let origin: String
  let displayHost: String
  let isLoopback: Bool
  /// This Mac or a device on the local network: plain http and ws are allowed and no proxy is used.
  let isLocalNetwork: Bool

  init?(_ address: String, webSocket: Bool = false) {
    let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: input, encodingInvalidCharacters: false),
          let scheme = url.scheme?.lowercased(),
          let rawHost = url.host(percentEncoded: true)?.lowercased(), !rawHost.isEmpty,
          let host = url.host?.lowercased(), !host.isEmpty,
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          !rawHost.contains("%"), !rawHost.contains("\\"), !rawHost.contains("/"), !rawHost.contains("@"),
          rawHost.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }) else { return nil }
    let loopback = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
    let localNetwork = loopback || Self.isPrivateHost(host)
    let secure = scheme == (webSocket ? "wss" : "https")
    guard secure || (localNetwork && scheme == (webSocket ? "ws" : "http")) else { return nil }
    let port = url.port ?? (secure ? 443 : 80)
    guard (1...65535).contains(port) else { return nil }
    let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
    self.url = url
    self.origin = "\(scheme)://\(formattedHost):\(port)"
    self.displayHost = port == (secure ? 443 : 80) ? formattedHost : "\(formattedHost):\(port)"
    self.isLoopback = loopback
    self.isLocalNetwork = localNetwork
  }

  /// A .local name or a private IPv4 or IPv6 address, which only the local network can reach.
  private static func isPrivateHost(_ host: String) -> Bool {
    if host.hasSuffix(".local") { return true }
    let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    var v4 = in_addr()
    if inet_pton(AF_INET, bare, &v4) == 1 {
      let b = withUnsafeBytes(of: v4) { Array($0) }
      return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
        || (b[0] == 169 && b[1] == 254)
    }
    var v6 = in6_addr()
    return inet_pton(AF_INET6, bare, &v6) == 1 && withUnsafeBytes(of: v6) { ($0[0] & 0xFE) == 0xFC }
  }

  func account(_ base: KeychainAccount, official: String, webSocket: Bool = false) -> KeychainAccount {
    // Existing provider slots are valid only on the built-in service origin.
    if origin == ServiceEndpoint(official, webSocket: webSocket)?.origin { return base }
    return .scoped(base.rawValue, origin)
  }
}

/// Races an async operation against a bounded wall-clock timeout without waiting for the
/// operation to cooperate with cancellation (preventing permanent hangs on stalled XPC calls).
enum AsyncTimeout {
  private struct Pending<T: Sendable>: Sendable {
    let continuation: CheckedContinuation<T, Error>
    let work: Task<Void, Never>
    let timer: Task<Void, Never>
  }

  static func run<T: Sendable>(
    seconds: TimeInterval,
    onTimeout: (@Sendable () -> Void)? = nil,
    operation: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    let pending = OSAllocatedUnfairLock<Pending<T>?>(initialState: nil)

    // Completion, cancellation and timeout all compete for the same continuation.
    // Release the lock before cancelling tasks, invoking client code or resuming.
    @Sendable func finish(_ result: Result<T, Error>, interrupted: Bool = false) {
      guard let winner = pending.withLock({ slot in
        defer { slot = nil }
        return slot
      }) else { return }
      winner.timer.cancel()
      if interrupted {
        winner.work.cancel()
        onTimeout?()
      }
      winner.continuation.resume(with: result)
    }

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        // Check cancellation under the same lock as publication. Even an
        // immediately completing task cannot win before its handles are stored.
        let started = pending.withLock { slot in
          guard !Task.isCancelled else { return false }
          let work = Task.detached(priority: .userInitiated) {
            do {
              try Task.checkCancellation()
              let value = try await operation()
              finish(.success(value))
            } catch { finish(.failure(error)) }
          }
          let timer = Task.detached(priority: .userInitiated) {
            do { try await Task.sleep(for: .seconds(max(0, seconds))) } catch { return }
            finish(.failure(URLError(.timedOut)), interrupted: true)
          }
          slot = Pending(continuation: continuation, work: work, timer: timer)
          return true
        }
        if !started { continuation.resume(throwing: CancellationError()) }
      }
    } onCancel: {
      finish(.failure(CancellationError()), interrupted: true)
    }
  }
}

/// Authenticated requests must never forward credentials or dictation on redirects.
class ServiceTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  static let session = makeSession(loopback: false)
  private static let loopbackSession = makeSession(loopback: true)

  static func session(for endpoint: ServiceEndpoint) -> URLSession {
    endpoint.isLocalNetwork ? loopbackSession : session
  }

  private static func makeSession(loopback: Bool) -> URLSession {
    URLSession(configuration: configuration(loopback: loopback, request: 30, resource: 60),
               delegate: ServiceTransport(), delegateQueue: nil)
  }

  static func ephemeralConfiguration(
    for endpoint: ServiceEndpoint,
    requestTimeout: TimeInterval = 30,
    resourceTimeout: TimeInterval = 60
  ) -> URLSessionConfiguration {
    configuration(loopback: endpoint.isLocalNetwork, request: requestTimeout, resource: resourceTimeout)
  }

  private static func configuration(loopback: Bool, request: TimeInterval, resource: TimeInterval) -> URLSessionConfiguration {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.waitsForConnectivity = false
    cfg.timeoutIntervalForRequest = request
    cfg.timeoutIntervalForResource = resource
    // Engines on this Mac or the local network must not send requests through a configured HTTP or SOCKS proxy.
    if loopback { cfg.connectionProxyDictionary = [:] }
    return cfg
  }

  // The handshake and final sends need their own deadline before the response timer starts.
  func send(
    _ message: URLSessionWebSocketTask.Message,
    using socket: URLSessionWebSocketTask?,
    timeout: TimeInterval = 6
  ) async throws {
    guard let socket else { throw URLError(.notConnectedToInternet) }
    do {
      try await AsyncTimeout.run(seconds: max(0.05, timeout)) {
        try await socket.send(message)
      }
    } catch is CancellationError {
      socket.cancel(with: .goingAway, reason: nil)
      throw CancellationError()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }
}

extension AppSettings {
  static let defaultDoubaoEndpoint = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async"
  static let defaultDashscopeEndpoint = "wss://dashscope.aliyuncs.com/api-ws/v1/inference"

  var doubaoService: ServiceEndpoint? {
    let endpoint = doubaoEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    return ServiceEndpoint(endpoint.isEmpty ? Self.defaultDoubaoEndpoint : endpoint, webSocket: true)
  }

  func doubaoAccount(_ base: KeychainAccount) -> KeychainAccount {
    doubaoService?.account(base, official: Self.defaultDoubaoEndpoint, webSocket: true) ?? .invalid
  }

  var dashscopeService: ServiceEndpoint? {
    let endpoint = dashscopeASREndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    return ServiceEndpoint(endpoint.isEmpty ? Self.defaultDashscopeEndpoint : endpoint, webSocket: true)
  }

  /// The one 百炼 key, for both ways it connects.
  var dashscopeAccount: KeychainAccount {
    dashscopeService?.account(.dashscopeApiKey, official: Self.defaultDashscopeEndpoint, webSocket: true) ?? .invalid
  }

  /// Where Qwen3-ASR goes: 百炼's compatible path on the host and port of the realtime address, so
  /// an international address sends it to the same region. Empty while that address is invalid.
  var dashscopeCompatibleURL: String {
    guard let service = dashscopeService,
          var parts = URLComponents(url: service.url, resolvingAgainstBaseURL: false) else { return "" }
    // ws is accepted only on the local network, where plain http is too.
    parts.scheme = parts.scheme?.lowercased() == "ws" ? "http" : "https"
    // A proxy may serve 百炼 under its own path prefix; keep it.
    let realtime = "api-ws/v1/inference"
    let path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    parts.path = "/" + (path.hasSuffix(realtime) ? String(path.dropLast(realtime.count)) : "") + "compatible-mode/v1"
    return parts.string ?? ""
  }

  var compatibleASRAccount: KeychainAccount {
    // Qwen3-ASR is a 百炼 model and reads the realtime models' key.
    if openAIASRPreset == .dashscope { return dashscopeAccount }
    return ServiceEndpoint(effectiveOpenAIASRBaseURL)?.account(.asrApiKey(openAIASRPreset.rawValue),
                                                              official: openAIASRPreset.defaultBaseURL) ?? .invalid
  }

  var polishAccount: KeychainAccount {
    ServiceEndpoint(effectiveLLMBaseURL)?.account(llmProvider.keychainAccount,
                                                 official: llmProvider.defaultBaseURL) ?? .invalid
  }
}

extension AppSettings {
  private var localDestination: String { L("仅本机", "This Mac only") }
  private var invalidDestination: String { L("服务地址无效", "Invalid service URL") }

  var audioDestination: String {
    switch asrProvider {
    case .appleSpeech, .qwenMLX: return localDestination
    case .doubao: return doubaoService?.origin ?? invalidDestination
    case .dashscopeRealtime: return dashscopeService?.origin ?? invalidDestination
    case .openAICompatible: return ServiceEndpoint(effectiveOpenAIASRBaseURL)?.origin ?? invalidDestination
    }
  }

  var audioDestinationDisplay: String {
    switch asrProvider {
    case .appleSpeech, .qwenMLX: return localDestination
    case .doubao:
      guard let svc = doubaoService else { return invalidDestination }
      if svc.isLoopback { return localDestination }
      let isOfficial = svc.origin == ServiceEndpoint(Self.defaultDoubaoEndpoint, webSocket: true)?.origin
      return isOfficial ? L("豆包语音（\(svc.displayHost)）", "Doubao Speech (\(svc.displayHost))") : svc.displayHost
    case .dashscopeRealtime:
      return dashscopeDestinationDisplay
    case .openAICompatible:
      if openAIASRPreset == .dashscope { return dashscopeDestinationDisplay }
      guard let svc = ServiceEndpoint(effectiveOpenAIASRBaseURL) else { return invalidDestination }
      if svc.isLoopback { return localDestination }
      let isOfficial = openAIASRPreset != .custom && svc.origin == ServiceEndpoint(openAIASRPreset.defaultBaseURL)?.origin
      return isOfficial ? "\(openAIASRPreset.shortName) (\(svc.displayHost))" : svc.displayHost
    }
  }

  /// Every 百炼 model sends audio to the host of the one 百炼 address.
  private var dashscopeDestinationDisplay: String {
    guard let svc = dashscopeService else { return invalidDestination }
    if svc.isLoopback { return localDestination }
    let isOfficial = svc.origin == ServiceEndpoint(Self.defaultDashscopeEndpoint, webSocket: true)?.origin
    return isOfficial ? L("阿里云百炼（\(svc.displayHost)）", "Alibaba DashScope (\(svc.displayHost))") : svc.displayHost
  }

  var transcriptDestination: String {
    if polishMode == .raw || isLocalPolish { return localDestination }
    if llmProvider == .asrBuiltIn { return audioDestination }
    if llmProvider == .openai && openAIAuthMode == .chatGPTOAuth { return "https://api.openai.com:443" }
    return ServiceEndpoint(effectiveLLMBaseURL)?.origin ?? invalidDestination
  }

  var transcriptDestinationDisplay: String {
    if polishMode == .raw || isLocalPolish { return localDestination }
    if llmProvider == .asrBuiltIn { return audioDestinationDisplay }
    if llmProvider == .openai && openAIAuthMode == .chatGPTOAuth { return "OpenAI (api.openai.com)" }
    guard let svc = ServiceEndpoint(effectiveLLMBaseURL) else { return invalidDestination }
    if svc.isLoopback { return localDestination }
    let isOfficial = llmProvider != .custom && llmProvider != .ollama && svc.origin == ServiceEndpoint(llmProvider.defaultBaseURL)?.origin
    return isOfficial ? "\(llmProvider.displayName) (\(svc.displayHost))" : svc.displayHost
  }

  var cloudASRSupportsVocabulary: Bool {
    guard !usesLocalRecognition else { return false }
    return asrProvider == .doubao || (asrProvider == .openAICompatible &&
      (openAIASRPreset.supportsPromptHotwords || openAIASRPreset == .dashscope))
  }

  var cloudPolishUsesVocabulary: Bool {
    polishMode != .raw && !isLocalPolish && llmProvider != .asrBuiltIn
  }

  var hasCloudVocabularyConsumer: Bool {
    cloudASRSupportsVocabulary || cloudPolishUsesVocabulary
  }

  // A dictionary grant covers the services shown when the user enabled sharing.
  // Removing a service leaves the other grant intact. Adding a destination needs fresh consent.
  var dictionaryRecipients: Set<String> { recipients(speech: cloudASRSupportsVocabulary) }

  private func recipients(speech: Bool) -> Set<String> {
    var recipients = Set<String>()
    if speech {
      let service = asrProvider == .openAICompatible ? "openai_compat:\(openAIASRPreset.rawValue)" : asrProvider.rawValue
      recipients.insert("\(service):\(audioDestination)")
    }
    if cloudPolishUsesVocabulary {
      recipients.insert("polish:\(llmProvider.rawValue):\(transcriptDestination)")
    }
    return recipients
  }

  /// The cloud services, by name, that would get the dictionary or the text before the cursor.
  private func cloudRecipientNames(speech: Bool) -> [String] {
    var targets = [String]()
    if speech {
      let dest = audioDestinationDisplay
      if dest != localDestination && dest != invalidDestination {
        targets.append(dest)
      }
    }
    if cloudPolishUsesVocabulary {
      let dest = transcriptDestinationDisplay
      if dest != localDestination && dest != invalidDestination && !targets.contains(dest) {
        targets.append(dest)
      }
    }
    return targets
  }

  var vocabularyDestination: String {
    let targets = cloudRecipientNames(speech: cloudASRSupportsVocabulary)
    if targets.isEmpty {
      return L("当前配置不发送个人词典", "This configuration does not send your dictionary")
    }
    return allowCloudVocabulary
      ? L("随请求发送至\(targets.joined(separator: "、"))", "Shared with \(targets.joined(separator: ", "))")
      : L("开启后发送至\(targets.joined(separator: "、"))", "If enabled, shared with \(targets.joined(separator: ", "))")
  }

  /// Doubao's `corpus.context` is documented as words or earlier text, not both. Shared words win.
  private var doubaoSendsWords: Bool { asrProvider == .doubao && !cloudTerms.isEmpty }

  /// Whether the engine may take the text. Only shared hand-made words keep it from Doubao for
  /// sure: they change only through `updateSettings`, where the grant is checked. Learned words
  /// come and go without that, so while they alone are shared the card names Doubao too.
  private var speechMayTakeContext: Bool {
    cloudASRSupportsVocabulary && !(asrProvider == .doubao && allowCloudVocabulary && !dictationTerms().isEmpty)
  }

  /// The engine counts only when it may take the text, AI 整理 whenever it is in the cloud.
  private var cursorContextNames: [String] { cloudRecipientNames(speech: speechMayTakeContext) }

  /// The services the card names, for the same rule as the dictionary's grant: a service the
  /// card didn't name when the person turned it on, or none at all, takes it back.
  var cursorContextRecipients: Set<String> { recipients(speech: speechMayTakeContext) }

  var hasCursorContextConsumer: Bool { !cursorContextNames.isEmpty }

  var cursorContextDestination: String {
    let targets = cursorContextNames
    return L("听写时把光标前最多 150 个字发给\(targets.joined(separator: "、"))，人名和语气更准",
             "Sends up to 150 characters before the cursor to \(targets.joined(separator: ", ")) when you dictate, for better names and tone")
  }

  /// A cloud engine gets the text before the cursor only with consent. Engines on this Mac never do.
  var speechTakesContext: Bool { allowCursorContext && cloudASRSupportsVocabulary && !doubaoSendsWords }

  func speechContext(_ context: String?) -> String? {
    guard speechTakesContext, let context, !context.isEmpty else { return nil }
    return context
  }

  /// AI 整理 on this Mac always gets the text before the cursor, a cloud one only with consent.
  func polishContext(_ context: String?) -> String? {
    guard polishMode != .raw, llmProvider != .asrBuiltIn, isLocalPolish || allowCursorContext,
          let context, !context.isEmpty else { return nil }
    return context
  }
}

/// Captured with each recording or history action. Copies share revocations, never new grants.
struct DictationConsent: Sendable {
  private var vocabulary = OSAllocatedUnfairLock(initialState: true)
  private var polish = OSAllocatedUnfairLock(initialState: true)
  private var context = OSAllocatedUnfairLock(initialState: true)

  mutating func revoke(vocabulary revokeWords: Bool, polish revokePolish: Bool, context revokeContext: Bool = false) {
    if revokeWords {
      vocabulary.withLock { $0 = false }
      vocabulary = OSAllocatedUnfairLock(initialState: true)
    }
    if revokePolish {
      polish.withLock { $0 = false }
      polish = OSAllocatedUnfairLock(initialState: true)
    }
    if revokeContext {
      context.withLock { $0 = false }
      context = OSAllocatedUnfairLock(initialState: true)
    }
  }

  var allowsVocabulary: Bool { vocabulary.withLock { $0 } }
  var allowsPolish: Bool { polish.withLock { $0 } }
  var allowsContext: Bool { context.withLock { $0 } }

  func applying(to snapshot: AppSettings) -> AppSettings {
    var result = snapshot
    if !allowsVocabulary { result.allowCloudVocabulary = false }
    if !allowsPolish { result.polishMode = .raw }
    if !allowsContext { result.allowCursorContext = false }
    return result
  }
}

struct PolishChoice: Equatable {
  let mode: PolishMode
  let title: String
  let canRepolish: Bool
  private let destination: String

  init(mode: PolishMode, settings: AppSettings) {
    self.mode = mode
    var target = settings
    target.switchPolishMode(to: mode)
    destination = target.transcriptDestination
    canRepolish = settings.dictationEnabled && mode != .raw && target.llmProvider != .asrBuiltIn
    if mode == .raw {
      title = mode.title
    } else if target.llmProvider == .asrBuiltIn {
      title = "\(mode.title) · \(L("仅实时听写", "Live dictation only"))"
    } else if target.isLocalPolish {
      title = "\(mode.title) · \(target.transcriptDestinationDisplay)"
    } else {
      let host = target.transcriptDestinationDisplay
      title = L("\(mode.title) · 发送至\(host)", "\(mode.title) · Send to \(host)")
    }
  }

  // Recheck the menu selection after pending endpoint edits have been committed.
  func resolve(in current: AppSettings) -> AppSettings? {
    guard canRepolish, self == PolishChoice(mode: mode, settings: current) else { return nil }
    var target = current
    target.switchPolishMode(to: mode)
    if target.allowCloudVocabulary && !target.dictionaryRecipients.isSubset(of: current.dictionaryRecipients) {
      target.allowCloudVocabulary = false
    }
    return target
  }
}
