import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

struct AppleIntelligenceStatus: Equatable {
  let isAvailable: Bool
  let canOpenSettings: Bool
  let summary: String
  let detail: String
  let supportsChinese: Bool
  /// Why polish cannot use it, when it is unavailable.
  var failure: PolishFailure? = nil
}

struct PolishResult {
  let text: String
  let usedLLM: Bool
  /// The full message the history keeps.
  let error: String?
  /// Why it failed; nil when it worked, was not wanted, or stopped on purpose.
  var failure: PolishFailure? = nil
}

enum AIPolishService {
  /// The error when the polish stopped on purpose: the dictation ended, or what it may send changed.
  static var cancelled: String { L("已取消", "Cancelled") }

  /// Low, so the polished text stays close to what was said. Every service uses it.
  static let temperature = 0.2

  /// The longest a polish may take: a base for the kind of model, plus time to write out each
  /// character, at most `maxTimeout`. When it runs out, the transcript goes in as it was said.
  static func timeout(base: TimeInterval, for text: String) -> TimeInterval {
    #if MOMONGA_TESTS
    if let testTimeout { return testTimeout }
    #endif
    return min(maxTimeout, base + Double(text.count) * secondsPerCharacter)
  }
  static let maxTimeout: TimeInterval = 120
  static let secondsPerCharacter: TimeInterval = 0.02
  #if MOMONGA_TESTS
  nonisolated(unsafe) static var testTimeout: TimeInterval?
  #endif

  /// A session for one polish request that may take `seconds` in all and wait up to `reply` for
  /// the next part of the answer. The shared session gives up sooner, so such a polish gets a
  /// session of its own; one that fits keeps reusing the shared session's connections.
  static func session(for endpoint: ServiceEndpoint, seconds: TimeInterval,
                      waitingUpTo reply: TimeInterval) -> (session: URLSession, own: Bool) {
    let shared = ServiceTransport.session(for: endpoint)
    if reply <= shared.configuration.timeoutIntervalForRequest,
       seconds + 5 <= shared.configuration.timeoutIntervalForResource { return (shared, false) }
    let configuration = ServiceTransport.ephemeralConfiguration(for: endpoint, requestTimeout: reply,
                                                                resourceTimeout: seconds + 5)
    return (URLSession(configuration: configuration, delegate: ServiceTransport(), delegateQueue: nil), true)
  }

  /// What turns thinking off for a model whose service documents how, so polish answers in about
  /// a second. Only names checked on the service's own pages get anything: a model a person typed
  /// in gets no field it could reject. Gemini 3.5 Flash-Lite already thinks at its lowest level.
  static func thinkingOff(provider: LLMProviderPreset, model: String) -> [String: Any] {
    let name = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch provider {
    case .openai where name == "gpt-6-luna":
      return ["reasoning_effort": "none"]
    // deepseek-chat is no longer documented, but a saved one is served by deepseek-flash.
    case .deepseek where ["deepseek-flash", "deepseek-v4-pro", "deepseek-chat"].contains(name):
      return ["thinking": ["type": "disabled"]]
    case .dashscope where name == "qwen3.8-flash":
      return ["enable_thinking": false]
    case .volcArk where name.contains("seed-1-6") || [
      "doubao-seed-2-0-mini-260428", "doubao-seed-2-0-lite-260428", "doubao-seed-2-0-pro-260215",
      "doubao-seed-2-1-lite-260915", "doubao-seed-2-1-pro-260628", "doubao-seed-2-1-turbo-260628",
    ].contains(name):
      return ["thinking": ["type": "disabled"]]
    case .openrouter where name == "openai/gpt-6-luna" || name == "deepseek/deepseek-v4.1-flash":
      return ["reasoning": ["effort": "none"]]
    default:
      return [:]
    }
  }

  static func completionRequest(endpoint serviceEndpoint: ServiceEndpoint, settings: AppSettings, model: String,
                                systemPrompt: String, text trimmed: String, apiKey: String) -> URLRequest? {
    let lowerModel = model.lowercased()
    // These models reject a custom temperature on any service that relays them, e.g. "openai/gpt-5-mini".
    let baseModel = lowerModel.split(separator: "/").last.map(String.init) ?? lowerModel
    let isOpenAIReasoning = ["o1", "o3", "o4", "gpt-5", "gpt-6"].contains { baseModel.hasPrefix($0) }
    let thinkingOff = Self.thinkingOff(provider: settings.llmProvider, model: model)
    let isReasoningModel = thinkingOff.isEmpty && (isOpenAIReasoning
      || lowerModel.contains("deepseek-r1")
      || lowerModel.contains("deepseek-reasoner")
      || lowerModel.hasPrefix("o1") || lowerModel.hasPrefix("o3") || lowerModel.hasPrefix("o4")
      || lowerModel.contains("/o1") || lowerModel.contains("/o3") || lowerModel.contains("/o4")
      || lowerModel.contains("qwq")
      || lowerModel.contains("thinking")
      || lowerModel.contains("seed-1-6") || lowerModel.contains("seed-2-")
      // Hybrid models that think unless told not to.
      || ["deepseek-flash", "deepseek-v4", "qwen3.8-", "qwen3.6-", "qwen3.5-"].contains { baseModel.hasPrefix($0) }
      || (lowerModel.contains("gemini-2.5") && !lowerModel.contains("lite")))
    var body: [String: Any] = [
      "model": model,
      "messages": [
        ["role": "system", "content": systemPrompt],
        ["role": "user", "content": trimmed]
      ]
    ]
    if !isOpenAIReasoning {
      body["temperature"] = temperature
    }
    if settings.llmProvider == .ollama && lowerModel.contains("qwen3") {
      body["reasoning_effort"] = "none"
    }
    body.merge(thinkingOff) { _, new in new }

    guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else { return nil }

    var req = URLRequest(url: serviceEndpoint.url)
    req.httpMethod = "POST"
    let base: TimeInterval = isReasoningModel ? 45 : settings.llmProvider == .ollama || serviceEndpoint.isLoopback ? 30 : 20
    // The reply comes in one piece once the whole text is written, so this is the wait for all of it.
    req.timeoutInterval = timeout(base: base, for: trimmed)
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !apiKey.isEmpty {
      req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    if settings.llmProvider == .openrouter {
      req.setValue("Momonga", forHTTPHeaderField: "X-Title")
    }
    req.httpBody = jsonData
    return req
  }

  static func polish(
    rawText: String,
    settings: AppSettings,
    frontAppBundleID: String? = nil,
    fromDictationASR: Bool = false,
    oauthGeneration: UUID? = nil,
    consent: DictationConsent = .init(),
    context: String? = nil
  ) async -> PolishResult {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    let activeMode = consent.applying(to: settings).polishMode
    guard !trimmed.isEmpty, activeMode != .raw else {
      return PolishResult(text: trimmed, usedLLM: false, error: nil)
    }

    if settings.llmProvider == .asrBuiltIn {
      guard activeMode == .light else {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("豆包内置仅支持轻度模式，请切换至其他整理模型。", "Doubao Built-in only supports Light Polish. Choose another Polish model."),
          failure: .doubaoLightOnly
        )
      }
      guard settings.asrProvider == .doubao else {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("当前识别引擎不是豆包语音，无法使用豆包内置整理。", "Doubao Built-in requires Doubao Speech as the Recognition engine."),
          failure: .doubaoNeedsSpeech
        )
      }
      if !fromDictationASR {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("豆包内置仅在语音转写时生效；重新整理请选择其他模型。", "Doubao Built-in only applies during live dictation. Choose another model to repolish."),
          failure: .doubaoLiveOnly
        )
      }
      // Doubao ASR already applied `enable_ddc: true` during streaming — zero extra latency/cost!
      return PolishResult(text: trimmed, usedLLM: false, error: nil)
    }

    // Only `polishContext` decides whether the text before the cursor goes along.
    let context = consent.applying(to: settings).polishContext(context)

    if settings.llmProvider == .appleIntelligence {
      return await polishWithAppleIntelligence(
        trimmed: trimmed,
        settings: settings,
        activeMode: activeMode,
        frontAppBundleID: frontAppBundleID,
        context: context
      )
    }

    if settings.llmProvider == .openai && settings.openAIAuthMode == .chatGPTOAuth {
      let generation: UUID
      if let oauthGeneration { generation = oauthGeneration }
      else { generation = await OpenAIOAuthManager.shared.sessionGeneration }
      return await polishWithOpenAIOAuth(
        trimmed: trimmed,
        settings: settings,
        activeMode: activeMode,
        frontAppBundleID: frontAppBundleID,
        generation: generation,
        consent: consent,
        context: context
      )
    }

    let apiKey = KeychainStore.get(settings.polishAccount)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if settings.llmProvider.requiresAPIKey && apiKey.isEmpty {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L(
          "请先在“设置 › 听写 › AI 整理”中填写 \(settings.llmProvider.displayName) API Key。",
          "Enter your \(settings.llmProvider.displayName) API Key in Settings › Dictation › AI Polish first."
        ),
        failure: .noKey
      )
    }

    let base = settings.effectiveLLMBaseURL
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let endpointString = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
    guard !base.isEmpty, let serviceEndpoint = ServiceEndpoint(endpointString) else {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L("请先在“设置 › 听写 › AI 整理”中填写有效的接口地址。", "Enter a valid endpoint URL in Settings › Dictation › AI Polish first."),
        failure: .noEndpoint
      )
    }
    let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L("请先在“设置 › 听写 › AI 整理”中填写模型名称。", "Enter a model name in Settings › Dictation › AI Polish first."),
        failure: .noModelName
      )
    }

    let authorized = consent.applying(to: settings)
    let systemPrompt = authorized.effectiveSystemPrompt(mode: activeMode, frontAppBundleID: frontAppBundleID)
    guard let req = completionRequest(endpoint: serviceEndpoint, settings: settings, model: model,
                                      systemPrompt: withContext(systemPrompt, context), text: trimmed, apiKey: apiKey) else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("请求编码失败", "Failed to encode request"), failure: .other(nil))
    }

    do {
      try Task.checkCancellation()
      guard consent.allowsPolish, !authorized.allowCloudVocabulary || consent.allowsVocabulary,
            context == nil || settings.isLocalPolish || consent.allowsContext else {
        throw CancellationError()
      }
      let transport = session(for: serviceEndpoint, seconds: req.timeoutInterval, waitingUpTo: req.timeoutInterval)
      defer { if transport.own { transport.session.finishTasksAndInvalidate() } }
      let started = Date()
      let record = fromDictationASR ? DeveloperArchive.shared.current : nil
      record?.merge("polish", ["mode": activeMode.rawValue, "service": settings.llmProvider.rawValue, "model": model,
                               "host": req.url?.host ?? "", "prompt": systemPrompt, "input": trimmed,
                               "context_chars": context?.count ?? 0])
      let data: Data, resp: URLResponse
      do {
        (data, resp) = try await transport.session.data(for: req)
      } catch {
        DeveloperArchive.logRequest(req, started: started, status: nil, body: nil, error: error)
        record?.merge("polish", ["ms": Int(Date().timeIntervalSince(started) * 1000), "error": "\(error)"])
        throw error
      }
      let status = (resp as? HTTPURLResponse)?.statusCode
      DeveloperArchive.logRequest(req, started: started, status: status, body: data)
      record?.merge("polish", ["ms": Int(Date().timeIntervalSince(started) * 1000), "http_status": status ?? 0,
                               "reply": String(decoding: data.prefix(DeveloperArchive.maxReplyBytes), as: UTF8.self)])
      guard let http = resp as? HTTPURLResponse else {
        return PolishResult(text: trimmed, usedLLM: false, error: L("服务响应异常", "Invalid server response"), failure: .other(nil))
      }
      guard (200...299).contains(http.statusCode) else {
        if let detail = extractAPIErrorMessage(from: data) {
          return PolishResult(
            text: trimmed,
            usedLLM: false,
            error: L("请求失败（\(http.statusCode)）：\(detail)", "Request failed (\(http.statusCode)): \(detail)"),
            failure: .http(http.statusCode, body: data)
          )
        }
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("请求失败（\(http.statusCode)）", "Request failed (\(http.statusCode))"),
          failure: .http(http.statusCode, body: data)
        )
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let finalText = completedChatText(obj) else {
        return incompleteResult(trimmed)
      }

      return PolishResult(text: finalText, usedLLM: true, error: nil)
    } catch is CancellationError {
      return PolishResult(text: trimmed, usedLLM: false, error: cancelled)
    } catch {
      return PolishResult(text: trimmed, usedLLM: false, error: error.localizedDescription, failure: .transport(error))
    }
  }

  static func fetchOllamaModels(baseURL: String) async -> Result<[String], Error> {
    let rawBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    let effective = rawBase.isEmpty ? LLMProviderPreset.ollama.defaultBaseURL : rawBase
    let normalizedBase = effective.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

    guard !normalizedBase.isEmpty, let modelsEndpoint = ServiceEndpoint("\(normalizedBase)/models") else {
      return .failure(NSError(
        domain: "AIPolishService",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: L("无效的 Ollama 地址", "Invalid Ollama URL")]
      ))
    }

    var primarySucceededEmpty = false
    var primaryError: Error?

    // 1. Try OpenAI-compatible <base>/models (e.g. http://localhost:11434/v1/models)
    do {
      let names = try await requestModelList(endpoint: modelsEndpoint, parser: parseOpenAIModels(from:))
      if !names.isEmpty {
        return .success(names)
      }
      primarySucceededEmpty = true
    } catch {
      primaryError = error
    }

    // 2. Fallback to native Ollama /api/tags
    let rootBase: String
    if normalizedBase.hasSuffix("/v1") {
      rootBase = String(normalizedBase.dropLast(3)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    } else {
      rootBase = normalizedBase
    }

    if let tagsEndpoint = ServiceEndpoint("\(rootBase)/api/tags") {
      do {
        let names = try await requestModelList(endpoint: tagsEndpoint, parser: parseOllamaTags(from:))
        return .success(names)
      } catch {
        if primarySucceededEmpty {
          return .success([])
        }
        return .failure(primaryError ?? error)
      }
    }

    if primarySucceededEmpty {
      return .success([])
    }
    return .failure(primaryError ?? NSError(
      domain: "AIPolishService",
      code: -2,
      userInfo: [NSLocalizedDescriptionKey: L("无法连接到 Ollama 服务", "Unable to connect to Ollama")]
    ))
  }

  // MARK: - OpenAI OAuth ("Sign in with ChatGPT" -> /v1/responses SSE)

  private enum OAuthStreamOutcome: Sendable {
    case completed(text: String)
    case failed(message: String, failure: PolishFailure)
    case incomplete
  }

  private static func polishWithOpenAIOAuth(
    trimmed: String,
    settings: AppSettings,
    activeMode: PolishMode,
    frontAppBundleID: String?,
    generation: UUID,
    consent: DictationConsent,
    context: String?
  ) async -> PolishResult {
    let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveModel = model.isEmpty ? LLMProviderPreset.openai.defaultModel : model
    let turnsThinkingOff = !thinkingOff(provider: .openai, model: effectiveModel).isEmpty

    guard let service = ServiceEndpoint("https://api.openai.com/v1/responses") else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("服务地址无效", "Invalid service URL"), failure: .other(nil))
    }
    let endpoint = service.url

    @Sendable func prompt() -> String {
      consent.applying(to: settings).effectiveSystemPrompt(mode: activeMode, frontAppBundleID: frontAppBundleID)
    }

    // Refreshing the token can suspend. Check consent on each actual attempt.
    @Sendable func buildRequest(token: String) throws -> URLRequest {
      guard consent.allowsPolish, context == nil || consent.allowsContext else { throw CancellationError() }
      var req = URLRequest(url: endpoint)
      req.httpMethod = "POST"
      req.timeoutInterval = 30.0
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
      req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      var request: [String: Any] = [
        "model": effectiveModel,
        "instructions": withContext(prompt(), context),
        "input": [["role": "user", "content": trimmed]],
        "store": false,
        "stream": true
      ]
      // The Responses API takes the same switch as an object.
      if turnsThinkingOff { request["reasoning"] = ["effort": "none"] }
      req.httpBody = try JSONSerialization.data(withJSONObject: request)
      DeveloperArchive.shared.noteSecrets(of: req)
      return req
    }

    // The reply streams in as it is written; a long text may stream for up to `maxTimeout`.
    let seconds = timeout(base: 45, for: trimmed)
    let transport = session(for: service, seconds: seconds, waitingUpTo: 30)
    defer { if transport.own { transport.session.finishTasksAndInvalidate() } }
    let started = Date()
    let record = DeveloperArchive.shared.current
    record?.merge("polish", ["mode": activeMode.rawValue, "service": "openai-oauth", "model": effectiveModel,
                             "host": endpoint.host ?? "", "prompt": prompt(), "input": trimmed,
                             "context_chars": context?.count ?? 0])
    do {
      let outcome = try await AsyncTimeout.run(seconds: seconds) { () async throws -> OAuthStreamOutcome in
        let (bytes, resp) = try await OpenAIOAuthManager.shared.sendAuthorized(generation: generation) { token in
          try await transport.session.bytes(for: buildRequest(token: token))
        }
        guard let http = resp as? HTTPURLResponse else {
          return .failed(message: L("无效响应", "Invalid response"), failure: .other(nil))
        }
        guard (200...299).contains(http.statusCode) else {
          var errData = Data()
          for try await byte in bytes {
            try Task.checkCancellation()
            errData.append(byte)
            if errData.count >= 4096 { break }
          }
          // A 401 that remains after the token was renewed means the sign-in no longer works.
          let failure: PolishFailure = http.statusCode == 401 ? .signIn : .http(http.statusCode, body: errData)
          if let detail = extractAPIErrorMessage(from: errData) {
            return .failed(message: L("ChatGPT 请求失败（\(http.statusCode)）：\(detail)", "ChatGPT request failed (\(http.statusCode)): \(detail)"), failure: failure)
          }
          return .failed(message: L("ChatGPT 请求失败（\(http.statusCode)）", "ChatGPT request failed (\(http.statusCode))"), failure: failure)
        }

        var stream = ResponseStream()
        for try await line in bytes.lines {
          try Task.checkCancellation()
          stream.consume(line)
          if stream.ended { break }
        }
        guard let rawOut = stream.completedText else {
          if let errMsg = stream.errorMessage, !errMsg.isEmpty {
            return .failed(message: L("ChatGPT 整理失败：\(errMsg)", "ChatGPT polish failed: \(errMsg)"), failure: .other(nil))
          }
          return .incomplete
        }
        return .completed(text: rawOut)
      }

      devLog("network", "POST \(endpoint.host ?? "")\(endpoint.path) ChatGPT \(Int(Date().timeIntervalSince(started) * 1000))ms \(outcome)")
      record?.merge("polish", ["ms": Int(Date().timeIntervalSince(started) * 1000), "reply": "\(outcome)"])
      guard await OpenAIOAuthManager.shared.sessionGeneration == generation else { throw CancellationError() }
      switch outcome {
      case .failed(let message, let failure):
        return PolishResult(text: trimmed, usedLLM: false, error: message, failure: failure)
      case .incomplete:
        return incompleteResult(trimmed)
      case .completed(let rawOut):
        return PolishResult(text: rawOut, usedLLM: true, error: nil)
      }
    } catch is CancellationError {
      return PolishResult(text: trimmed, usedLLM: false, error: cancelled)
    } catch {
      return PolishResult(text: trimmed, usedLLM: false, error: error.localizedDescription,
                          failure: (error as NSError).domain == "OpenAIOAuth" ? .signIn : .transport(error))
    }
  }

  /// The prompt that is sent. Logs keep the prompt without the text before the cursor.
  static func withContext(_ prompt: String, _ context: String?) -> String {
    guard let context else { return prompt }
    return prompt + "\n\n" + CursorContext.polishNote(context)
  }

  static func incompleteResult(_ original: String) -> PolishResult {
    PolishResult(text: original, usedLLM: false, error: L("整理未完成，已保留识别原文。", "Polish was incomplete. Kept the original transcript."),
                 failure: .incomplete)
  }

  static func completedChatText(_ object: [String: Any]) -> String? {
    guard let choice = (object["choices"] as? [[String: Any]])?.first,
          let reason = (choice["finish_reason"] as? String)?.lowercased(),
          ["stop", "end_turn", "eos"].contains(reason),
          let message = choice["message"] as? [String: Any],
          (message["refusal"] as? String ?? "").isEmpty,
          let content = message["content"] as? String else { return nil }
    let text = stripThinkingTags(content).trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }

  struct ResponseStream {
    private(set) var ended = false
    private(set) var completedText: String?
    private(set) var errorMessage: String?
    private var delta = ""
    private var done = ""

    mutating func consume(_ line: String) {
      guard !ended, line.hasPrefix("data:") else { return }
      let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
      if data.isEmpty { return }
      if data == "[DONE]" { ended = true; return }
      guard let ev = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any],
            let type = ev["type"] as? String else {
        // Ignore non-JSON keepalive / ping data lines rather than aborting the SSE stream.
        return
      }
      switch type {
      case "response.output_text.delta":
        delta += ev["delta"] as? String ?? ""
      case "response.output_text.done":
        done += ev["text"] as? String ?? ""
      case "response.completed":
        ended = true
        guard let response = ev["response"] as? [String: Any],
              (response["status"] as? String ?? "completed") == "completed" else { return }
        var text = ""
        if let output = response["output"] as? [[String: Any]], !output.isEmpty {
          for item in output {
            if let itemType = item["type"] as? String, itemType != "message" { continue }
            if let status = item["status"] as? String, status != "completed" { return }
            for part in item["content"] as? [[String: Any]] ?? [] {
              if part["type"] as? String == "refusal" { return }
              if let partType = part["type"] as? String, partType != "output_text" { continue }
              if let piece = part["text"] as? String { text += piece }
            }
          }
        } else {
          text = done.isEmpty ? delta : done
        }
        text = stripThinkingTags(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        completedText = text
      case "response.failed":
        ended = true
        if let resp = ev["response"] as? [String: Any],
           let errObj = resp["error"] as? [String: Any],
           let msg = errObj["message"] as? String {
          errorMessage = String(msg.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        }
      case "error":
        ended = true
        if let errObj = ev["error"] as? [String: Any], let msg = errObj["message"] as? String {
          errorMessage = String(msg.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        } else if let msg = ev["message"] as? String {
          errorMessage = String(msg.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        }
      case "response.incomplete", "response.cancelled",
           "response.refusal.delta", "response.refusal.done":
        ended = true
      default: break
      }
    }
  }

  // MARK: - Apple Intelligence (macOS 26+ FoundationModels)

  static func appleIntelligenceStatus() -> AppleIntelligenceStatus {
    #if canImport(FoundationModels)
    if #available(macOS 26.0, *) {
      let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
      let supportsZh = model.supportsLocale(Locale(identifier: "zh-Hans"))
      switch model.availability {
      case .available:
        return AppleIntelligenceStatus(
          isAvailable: true,
          canOpenSettings: false,
          summary: L("已就绪", "Ready"),
          detail: supportsZh
            ? L("使用本机 Apple 智能处理，支持中文，数据不上传", "Processed on-device with Apple Intelligence. Supports Chinese; nothing leaves your Mac.")
            : L("已就绪，但系统尚未安装中文语言包", "Ready, though Chinese language support isn't installed yet."),
          supportsChinese: supportsZh
        )
      case .unavailable(.appleIntelligenceNotEnabled):
        return AppleIntelligenceStatus(
          isAvailable: false,
          canOpenSettings: true,
          summary: L("未开启", "Not Enabled"),
          detail: L("请在“系统设置”›“Apple 智能与 Siri”中启用。", "Enable in System Settings › Apple Intelligence & Siri."),
          supportsChinese: supportsZh,
          failure: .appleOff
        )
      case .unavailable(.modelNotReady):
        return AppleIntelligenceStatus(
          isAvailable: false,
          canOpenSettings: true,
          summary: L("准备中", "Preparing"),
          detail: L("系统正在准备本机模型，请稍后再试", "macOS is preparing the on-device model. Try again shortly."),
          supportsChinese: supportsZh,
          failure: .applePreparing
        )
      case .unavailable(.deviceNotEligible):
        return AppleIntelligenceStatus(
          isAvailable: false,
          canOpenSettings: false,
          summary: L("当前设备不支持", "Not Supported"),
          detail: L("当前系统暂未向第三方应用开放本机调用，请改选其他整理模型", "On-device access isn't available on this Mac. Choose another Polish model."),
          supportsChinese: supportsZh,
          failure: .appleUnsupported
        )
      @unknown default:
        return AppleIntelligenceStatus(
          isAvailable: false,
          canOpenSettings: true,
          summary: L("暂不可用", "Unavailable"),
          detail: L("当前无法使用 Apple 智能，请在系统设置中查看状态", "Apple Intelligence is unavailable. Check System Settings."),
          supportsChinese: supportsZh,
          failure: .other(nil)
        )
      }
    }
    #endif
    return AppleIntelligenceStatus(
      isAvailable: false,
      canOpenSettings: false,
      summary: L("需 macOS 26 及以上", "Requires macOS 26+"),
      detail: L("需要 macOS 26 及以上版本", "Requires macOS 26 or later."),
      supportsChinese: false,
      failure: .appleNeedsMacOS26
    )
  }

  private static func polishWithAppleIntelligence(
    trimmed: String,
    settings: AppSettings,
    activeMode: PolishMode,
    frontAppBundleID: String?,
    context: String?
  ) async -> PolishResult {
    #if canImport(FoundationModels)
    if #available(macOS 26.0, *) {
      let status = appleIntelligenceStatus()
      guard status.isAvailable else {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("Apple 智能不可用：\(status.summary)", "Apple Intelligence unavailable: \(status.summary)"),
          failure: status.failure ?? .other(nil)
        )
      }

      let instructions = withContext(buildCompactAppleIntelligenceInstructions(
        settings: settings,
        activeMode: activeMode,
        frontAppBundleID: frontAppBundleID
      ), context)
      do {
        let content = try await AsyncTimeout.run(seconds: timeout(base: 20, for: trimmed)) {
          let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
          let session = LanguageModelSession(model: model, instructions: instructions)
          let options = GenerationOptions(temperature: temperature)
          let response = try await session.respond(to: trimmed, options: options)
          return response.content
        }
        let cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return incompleteResult(trimmed) }
        return PolishResult(text: cleaned, usedLLM: true, error: nil)
      } catch let genErr as LanguageModelSession.GenerationError {
        let detail: String
        let failure: PolishFailure
        switch genErr {
        case .exceededContextWindowSize:
          detail = L("文本过长，超出本机模型上限", "Text exceeds the on-device model limit")
          failure = .appleTooLong
        case .guardrailViolation:
          detail = L("本机内容安全限制拒绝处理该段文本", "Blocked by on-device content guardrails")
          failure = .appleRefused
        case .assetsUnavailable:
          detail = L("本机模型尚未就绪，请稍后重试", "On-device model assets are not ready yet")
          failure = .applePreparing
        case .rateLimited:
          detail = L("请求过于频繁，请稍后重试", "Rate limited. Try again shortly")
          failure = .rateLimited
        case .unsupportedLanguageOrLocale:
          detail = L("当前系统语言包不支持该段文本", "Language is not supported by on-device model")
          failure = .appleLanguage
        default:
          detail = genErr.localizedDescription
          failure = .other(nil)
        }
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("Apple 智能整理失败：\(detail)", "Apple Intelligence failed: \(detail)"),
          failure: failure
        )
      } catch is CancellationError {
        return PolishResult(text: trimmed, usedLLM: false, error: cancelled)
      } catch {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("Apple 智能整理失败：\(error.localizedDescription)", "Apple Intelligence failed: \(error.localizedDescription)"),
          failure: (error as? URLError)?.code == .timedOut ? .timeout : .other(nil)
        )
      }
    }
    #endif
    return PolishResult(
      text: trimmed,
      usedLLM: false,
      error: L("当前系统不支持 Apple 智能（需要 macOS 26 及以上）", "Apple Intelligence requires macOS 26 or later."),
      failure: .appleNeedsMacOS26
    )
  }

  private static func buildCompactAppleIntelligenceInstructions(
    settings: AppSettings,
    activeMode: PolishMode,
    frontAppBundleID: String?
  ) -> String {
    var parts: [String] = []
    switch activeMode {
    case .raw:
      return ""
    case .light:
      parts.append(AppSettings.defaultLightPrompt)
    case .smart:
      parts.append(AppSettings.defaultSmartPrompt)
    case .custom:
      let custom = settings.customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
      parts.append(custom.isEmpty ? AppSettings.defaultLightPrompt : custom)
    }

    if settings.contextAwarePolish, activeMode != .custom, let bundle = frontAppBundleID, !bundle.isEmpty {
      if AppSettings.chatAppBundleIDs.contains(bundle) {
        parts.append("当前为聊天场景：保持口语自然，单句结尾不加句号“。”。")
      } else if AppSettings.codeAppBundleIDs.contains(bundle) {
        parts.append("当前为代码/终端场景：保留英文术语、参数大小写与半角符号。")
      }
    }

    // Keep context concise for the 4K-token on-device model
    let terms = settings.hintTerms(limit: 30)
    if !terms.isEmpty {
      parts.append("专有名词拼写参考：" + terms.joined(separator: ", "))
    }
    return parts.joined(separator: "\n\n")
  }

  // MARK: - Private Helpers

  static func stripThinkingTags(_ text: String) -> String {
    guard text.contains("<think>") else { return text }
    var result = text
    while true {
      let trimmedLeading = result.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmedLeading.hasPrefix("<think>"), let start = result.range(of: "<think>") else {
        break
      }
      if let end = result.range(of: "</think>", range: start.upperBound..<result.endIndex) {
        result.removeSubrange(result.startIndex..<end.upperBound)
      } else {
        // Unclosed leading <think> block (model exhausted reasoning without emitting answer).
        result.removeSubrange(start.lowerBound..<result.endIndex)
        break
      }
    }
    return result
  }

  private static func requestModelList(
    endpoint: ServiceEndpoint,
    parser: (Data) -> [String]?
  ) async throws -> [String] {
    var req = URLRequest(url: endpoint.url, timeoutInterval: 5.0)
    req.httpMethod = "GET"
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, resp) = try await ServiceTransport.session(for: endpoint).data(for: req)
    guard let http = resp as? HTTPURLResponse else {
      throw NSError(domain: "AIPolishService", code: -3, userInfo: [NSLocalizedDescriptionKey: L("无效响应", "Invalid response")])
    }
    guard (200...299).contains(http.statusCode) else {
      throw NSError(
        domain: "AIPolishService",
        code: http.statusCode,
        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
      )
    }
    guard let parsed = parser(data) else {
      throw NSError(domain: "AIPolishService", code: -4, userInfo: [NSLocalizedDescriptionKey: L("模型列表解析失败", "Failed to parse model list")])
    }
    let uniqueSorted = Set(
      parsed
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    ).sorted()
    return uniqueSorted
  }

  private static func parseOpenAIModels(from data: Data) -> [String]? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = obj["data"] as? [[String: Any]] else {
      return nil
    }
    return list.compactMap { $0["id"] as? String }
  }

  private static func parseOllamaTags(from data: Data) -> [String]? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let list = obj["models"] as? [[String: Any]] else {
      return nil
    }
    return list.compactMap { ($0["name"] as? String) ?? ($0["model"] as? String) }
  }

  private static func extractAPIErrorMessage(from data: Data) -> String? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return nil
    }
    let raw: String?
    if let errObj = obj["error"] as? [String: Any], let msg = errObj["message"] as? String {
      raw = msg
    } else if let errStr = obj["error"] as? String {
      raw = errStr
    } else if let msg = obj["message"] as? String {
      raw = msg
    } else {
      raw = nil
    }
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return nil
    }
    if trimmed.count > 120 {
      return String(trimmed.prefix(120)) + "…"
    }
    return trimmed
  }
}
