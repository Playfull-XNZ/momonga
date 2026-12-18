import Foundation

/// The origin is derived from the exact URL sent to URLSession.
struct ServiceEndpoint {
  let url: URL
  let origin: String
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
    self.isLoopback = loopback
  }

  func account(_ base: KeychainAccount, official: String, webSocket: Bool = false) -> KeychainAccount {
    // Existing provider slots are valid only on the built-in service origin.
    if origin == ServiceEndpoint(official, webSocket: webSocket)?.origin { return base }
    return .scoped(base.rawValue, origin)
  }
}

/// Authenticated requests must never forward credentials or dictation on redirects.
class ServiceTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  static let session = URLSession(configuration: .ephemeral, delegate: ServiceTransport(), delegateQueue: nil)
  /// Proxy-free session for loopback endpoints (Ollama, LM Studio, local Whisper/vLLM) so
  /// system HTTP/SOCKS proxies never intercept or break 127.0.0.1 / localhost traffic.
  static let loopbackSession: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    cfg.waitsForConnectivity = false
    return URLSession(configuration: cfg, delegate: ServiceTransport(), delegateQueue: nil)
  }()

  static func session(for endpoint: ServiceEndpoint) -> URLSession {
    endpoint.isLoopback ? loopbackSession : session
  }

  static func ephemeralConfiguration(for endpoint: ServiceEndpoint) -> URLSessionConfiguration {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.waitsForConnectivity = false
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
  func send(_ message: URLSessionWebSocketTask.Message, using socket: URLSessionWebSocketTask?) async throws {
    guard let socket else { throw URLError(.notConnectedToInternet) }
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      try await withCheckedThrowingContinuation { continuation in
        let pending = PendingSend(continuation)
        socket.send(message) { pending.finish($0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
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

  var transcriptDestination: String {
    if polishMode == .raw || !canSendPolish || isLocalPolish { return localDestination }
    if llmProvider == .asrBuiltIn { return audioDestination }
    if llmProvider == .openai && openAIAuthMode == .chatGPTOAuth { return "https://api.openai.com:443" }
    return ServiceEndpoint(effectiveLLMBaseURL)?.origin ?? invalidDestination
  }

  var vocabularyDestination: String {
    guard allowCloudVocabulary else { return L("不发送给云服务", "Excluded from cloud requests") }
    var targets = [String]()
    if asrProvider == .doubao || (asrProvider == .openAICompatible &&
      (openAIASRPreset.supportsPromptHotwords || openAIASRPreset == .dashscope)) {
      let audioDest = audioDestination
      if audioDest != localDestination && audioDest != invalidDestination {
        targets.append(audioDest)
      }
    }
    let transcriptDest = transcriptDestination
    if transcriptDest != localDestination && transcriptDest != invalidDestination && !targets.contains(transcriptDest) {
      targets.append(transcriptDest)
    }
    if targets.isEmpty {
      return usesLocalRecognition
        ? localDestination
        : L("当前识别与整理配置未发送个人词典", "Not sent by the current recognition and polish configuration")
    }
    return targets.joined(separator: " · ")
  }
}
