import Foundation

/// The origin is derived from the exact URL sent to URLSession.
struct ServiceEndpoint {
  let url: URL
  let origin: String
  let displayHost: String
  let isLoopback: Bool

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
    let secure = scheme == (webSocket ? "wss" : "https")
    guard secure || (loopback && scheme == (webSocket ? "ws" : "http")) else { return nil }
    let port = url.port ?? (secure ? 443 : 80)
    guard (1...65535).contains(port) else { return nil }
    let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
    self.url = url
    self.origin = "\(scheme)://\(formattedHost):\(port)"
    self.displayHost = port == (secure ? 443 : 80) ? formattedHost : "\(formattedHost):\(port)"
    self.isLoopback = loopback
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
  static func run<T: Sendable>(
    seconds: TimeInterval,
    onTimeout: (@Sendable () -> Void)? = nil,
    operation: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    let state = RaceState<T>()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        guard state.install(continuation) else { return }

        let workTask = Task.detached(priority: .userInitiated) {
          do {
            let value = try await operation()
            state.finish(.success(value))
          } catch {
            state.finish(.failure(error))
          }
        }

        let timeoutTask = Task.detached(priority: .userInitiated) {
          let ns = UInt64(max(0, seconds) * 1_000_000_000)
          try? await Task.sleep(nanoseconds: ns)
          guard !Task.isCancelled else { return }
          state.finish(.failure(URLError(.timedOut)), beforeResume: {
            workTask.cancel()
            onTimeout?()
          })
        }

        state.attach(work: workTask, timeout: timeoutTask)
      }
    } onCancel: {
      state.cancel(onTimeout: onTimeout)
    }
  }

  private final class RaceState<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var workTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var resolved = false
    private var cancelledBeforeInstall = false

    func install(_ continuation: CheckedContinuation<T, Error>) -> Bool {
      lock.lock()
      if cancelledBeforeInstall || resolved {
        resolved = true
        lock.unlock()
        continuation.resume(throwing: CancellationError())
        return false
      }
      self.continuation = continuation
      lock.unlock()
      return true
    }

    func attach(work: Task<Void, Never>, timeout: Task<Void, Never>) {
      lock.lock()
      if resolved {
        lock.unlock()
        work.cancel()
        timeout.cancel()
        return
      }
      self.workTask = work
      self.timeoutTask = timeout
      lock.unlock()
    }

    @discardableResult
    func finish(_ result: Result<T, Error>, beforeResume: (() -> Void)? = nil) -> Bool {
      lock.lock()
      guard !resolved else {
        lock.unlock()
        return false
      }
      resolved = true
      let cont = continuation
      continuation = nil
      let work = workTask
      let timeout = timeoutTask
      workTask = nil
      timeoutTask = nil
      lock.unlock()

      work?.cancel()
      timeout?.cancel()
      beforeResume?()
      if let cont {
        switch result {
        case .success(let value): cont.resume(returning: value)
        case .failure(let error): cont.resume(throwing: error)
        }
      }
      return true
    }

    func cancel(onTimeout: (@Sendable () -> Void)?) {
      lock.lock()
      if resolved {
        lock.unlock()
        return
      }
      if continuation == nil {
        cancelledBeforeInstall = true
        lock.unlock()
        return
      }
      resolved = true
      let cont = continuation
      continuation = nil
      let work = workTask
      let timeout = timeoutTask
      workTask = nil
      timeoutTask = nil
      lock.unlock()

      work?.cancel()
      timeout?.cancel()
      onTimeout?()
      cont?.resume(throwing: CancellationError())
    }
  }
}

/// Authenticated requests must never forward credentials or dictation on redirects.
class ServiceTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  static let session: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 30
    cfg.timeoutIntervalForResource = 60
    return URLSession(configuration: cfg, delegate: ServiceTransport(), delegateQueue: nil)
  }()
  /// Proxy-free session for loopback endpoints (Ollama, LM Studio, local Whisper/vLLM) so
  /// system HTTP/SOCKS proxies never intercept or break 127.0.0.1 / localhost traffic.
  static let loopbackSession: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    cfg.waitsForConnectivity = false
    cfg.timeoutIntervalForRequest = 30
    cfg.timeoutIntervalForResource = 60
    return URLSession(configuration: cfg, delegate: ServiceTransport(), delegateQueue: nil)
  }()

  static func session(for endpoint: ServiceEndpoint) -> URLSession {
    endpoint.isLoopback ? loopbackSession : session
  }

  static func ephemeralConfiguration(
    for endpoint: ServiceEndpoint,
    requestTimeout: TimeInterval = 30,
    resourceTimeout: TimeInterval = 60
  ) -> URLSessionConfiguration {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.waitsForConnectivity = false
    cfg.timeoutIntervalForRequest = requestTimeout
    cfg.timeoutIntervalForResource = resourceTimeout
    if endpoint.isLoopback {
      cfg.connectionProxyDictionary = [:]
    }
    return cfg
  }

  private final class PendingSend: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) {
      self.continuation = continuation
    }

    func finish(_ error: Error?) {
      let pending = lock.withLock {
        defer { continuation = nil }
        return continuation
      }
      if let error { pending?.resume(throwing: error) }
      else { pending?.resume() }
    }
  }

  // A WebSocket send can stall before the provider's final-response timer starts.
  func send(
    _ message: URLSessionWebSocketTask.Message,
    using socket: URLSessionWebSocketTask?,
    timeout: TimeInterval = 6
  ) async throws {
    guard let socket else { throw URLError(.notConnectedToInternet) }
    let effectiveTimeout = max(0.05, timeout)
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      try await withCheckedThrowingContinuation { continuation in
        let pending = PendingSend(continuation)
        socket.send(message) { pending.finish($0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + effectiveTimeout) {
          pending.finish(URLError(.timedOut))
        }
      }
    } onCancel: {
      socket.cancel(with: .goingAway, reason: nil)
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

  var dashscopeAccount: KeychainAccount {
    dashscopeService?.account(.dashscopeApiKey, official: Self.defaultDashscopeEndpoint, webSocket: true) ?? .invalid
  }

  var compatibleASRAccount: KeychainAccount {
    ServiceEndpoint(effectiveOpenAIASRBaseURL)?.account(openAIASRPreset.keychainAccount,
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
      guard let svc = dashscopeService else { return invalidDestination }
      if svc.isLoopback { return localDestination }
      let isOfficial = svc.origin == ServiceEndpoint(Self.defaultDashscopeEndpoint, webSocket: true)?.origin
      return isOfficial ? L("阿里云百炼（\(svc.displayHost)）", "Alibaba DashScope (\(svc.displayHost))") : svc.displayHost
    case .openAICompatible:
      guard let svc = ServiceEndpoint(effectiveOpenAIASRBaseURL) else { return invalidDestination }
      if svc.isLoopback { return localDestination }
      let isOfficial = openAIASRPreset != .custom && svc.origin == ServiceEndpoint(openAIASRPreset.defaultBaseURL)?.origin
      return isOfficial ? "\(openAIASRPreset.shortName) (\(svc.displayHost))" : svc.displayHost
    }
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

  var vocabularyDestination: String {
    guard allowCloudVocabulary else { return L("不发送给云服务", "Excluded from cloud requests") }
    var targets = [String]()
    if cloudASRSupportsVocabulary {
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
    if targets.isEmpty {
      return usesLocalRecognition
        ? L("已开启；当前使用本地识别，不会上传云端", "Enabled; nothing is uploaded while using on-device recognition")
        : L("当前识别与整理配置未发送个人词典", "Not sent by the current recognition and polish setup")
    }
    return L("随请求发送至：\(targets.joined(separator: "、"))", "Sent with requests to: \(targets.joined(separator: ", "))")
  }
}
