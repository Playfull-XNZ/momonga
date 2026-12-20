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
}

struct PolishResult {
  let text: String
  let usedLLM: Bool
  let error: String?
  let usage: LLMUsage?
}

enum AIPolishService {
  static func completionRequest(endpoint serviceEndpoint: ServiceEndpoint, settings: AppSettings, model: String,
                                systemPrompt: String, text trimmed: String, apiKey: String) -> URLRequest? {
    let lowerModel = model.lowercased()
    // These models reject a custom temperature on any service that relays them, e.g. "openai/gpt-5-mini".
    let baseModel = lowerModel.split(separator: "/").last.map(String.init) ?? lowerModel
    let isOpenAIReasoning = ["o1", "o3", "o4", "gpt-5"].contains { baseModel.hasPrefix($0) }
    let disableVolcArkThinking = settings.llmProvider == .volcArk && lowerModel.contains("seed-1-6")
    let isReasoningModel = isOpenAIReasoning
      || lowerModel.contains("deepseek-r1")
      || lowerModel.contains("deepseek-reasoner")
      || lowerModel.hasPrefix("o1") || lowerModel.hasPrefix("o3") || lowerModel.hasPrefix("o4")
      || lowerModel.contains("/o1") || lowerModel.contains("/o3") || lowerModel.contains("/o4")
      || lowerModel.contains("qwq")
      || lowerModel.contains("thinking")
      || (lowerModel.contains("seed-1-6") && !disableVolcArkThinking)
      || (lowerModel.contains("gemini-2.5") && !lowerModel.contains("lite"))
    var body: [String: Any] = [
      "model": model,
      "messages": [
        ["role": "system", "content": systemPrompt],
        ["role": "user", "content": trimmed]
      ]
    ]
    if !isOpenAIReasoning {
      body["temperature"] = settings.llmTemperature
    }
    if settings.llmProvider == .openrouter {
      body["usage"] = ["include": true]
    }
    if settings.llmProvider == .ollama && lowerModel.contains("qwen3") {
      body["reasoning_effort"] = "none"
    }
    if disableVolcArkThinking {
      body["thinking"] = ["type": "disabled"]
    }

    guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else { return nil }

    var req = URLRequest(url: serviceEndpoint.url)
    req.httpMethod = "POST"
    if isReasoningModel {
      req.timeoutInterval = 45.0
    } else if settings.llmProvider == .ollama || serviceEndpoint.isLoopback {
      req.timeoutInterval = 30.0
    } else {
      req.timeoutInterval = 20.0
    }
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
    consent: DictationConsent = .init()
  ) async -> PolishResult {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    let activeMode = consent.applying(to: settings).polishMode
    guard !trimmed.isEmpty, activeMode != .raw else {
      return PolishResult(text: trimmed, usedLLM: false, error: nil, usage: nil)
    }

    if settings.llmProvider == .asrBuiltIn {
      guard activeMode == .light else {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("豆包内置仅支持轻度模式，请切换至其他整理模型。", "Doubao Built-in only supports Light Polish. Choose another Polish model."),
          usage: nil
        )
      }
      guard settings.asrProvider == .doubao else {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("当前识别引擎不是豆包语音，无法使用豆包内置整理。", "Doubao Built-in requires Doubao Speech as the Recognition engine."),
          usage: nil
        )
      }
      if !fromDictationASR {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("豆包内置仅在语音转写时生效；重新整理请选择其他模型。", "Doubao Built-in only applies during live dictation. Choose another model to repolish."),
          usage: nil
        )
      }
      // Doubao ASR already applied `enable_ddc: true` during streaming — zero extra latency/cost!
      return PolishResult(text: trimmed, usedLLM: false, error: nil, usage: nil)
    }

    if settings.llmProvider == .appleIntelligence {
      return await polishWithAppleIntelligence(
        trimmed: trimmed,
        settings: settings,
        activeMode: activeMode,
        frontAppBundleID: frontAppBundleID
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
        consent: consent
      )
    }

    let apiKey = KeychainStore.get(settings.polishAccount)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if settings.llmProvider.requiresAPIKey && apiKey.isEmpty {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L(
          "请先在“AI 整理”中填写 \(settings.llmProvider.displayName) API Key。",
          "Enter your \(settings.llmProvider.displayName) API Key under AI Polish first."
        ),
        usage: nil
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
        error: L("请先在“AI 整理”中填写有效的接口地址。", "Enter a valid endpoint URL under AI Polish first."),
        usage: nil
      )
    }
    let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L("请先在“AI 整理”中填写模型名称。", "Enter a model name under AI Polish first."),
        usage: nil
      )
    }

    let authorized = consent.applying(to: settings)
    let systemPrompt = authorized.effectiveSystemPrompt(mode: activeMode, frontAppBundleID: frontAppBundleID)
    guard let req = completionRequest(endpoint: serviceEndpoint, settings: settings, model: model,
                                      systemPrompt: systemPrompt, text: trimmed, apiKey: apiKey) else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("请求编码失败", "Failed to encode request"), usage: nil)
    }

    do {
      try Task.checkCancellation()
      guard consent.allowsPolish, !authorized.allowCloudVocabulary || consent.allowsVocabulary else {
        throw CancellationError()
      }
      let (data, resp) = try await ServiceTransport.session(for: serviceEndpoint).data(for: req)
      guard let http = resp as? HTTPURLResponse else {
        return PolishResult(text: trimmed, usedLLM: false, error: L("服务响应异常", "Invalid server response"), usage: nil)
      }
      guard (200...299).contains(http.statusCode) else {
        if let detail = extractAPIErrorMessage(from: data) {
          return PolishResult(
            text: trimmed,
            usedLLM: false,
            error: L("请求失败（\(http.statusCode)）：\(detail)", "Request failed (\(http.statusCode)): \(detail)"),
            usage: nil
          )
        }
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("请求失败（\(http.statusCode)）", "Request failed (\(http.statusCode))"),
          usage: nil
        )
      }
      guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let finalText = completedChatText(obj) else {
        return incompleteResult(trimmed)
      }

      let usageObj = obj["usage"] as? [String: Any]
      let parsedPrompt = jsonInt(usageObj?["prompt_tokens"])
      let parsedCompletion = jsonInt(usageObj?["completion_tokens"])

      let cachedPromptTokens: Int?
      if let details = usageObj?["prompt_tokens_details"] as? [String: Any],
         let cached = jsonInt(details["cached_tokens"]) {
        cachedPromptTokens = max(0, cached)
      } else if let cached = jsonInt(usageObj?["prompt_cache_hit_tokens"]) {
        cachedPromptTokens = max(0, cached)
      } else {
        cachedPromptTokens = nil
      }

      let reportedCostUSD: Double?
      if let cost = jsonDouble(usageObj?["cost"]), (0...1_000_000).contains(cost) {
        reportedCostUSD = cost
      } else if let costStr = usageObj?["cost"] as? String, let cost = Double(costStr), (0...1_000_000).contains(cost) {
        reportedCostUSD = cost
      } else {
        reportedCostUSD = nil
      }

      let promptTokens: Int
      let completionTokens: Int
      let isEstimatedTokens: Bool
      if let p = parsedPrompt, let c = parsedCompletion, (p > 0 || c > 0) {
        promptTokens = max(0, p)
        completionTokens = max(0, c)
        isEstimatedTokens = false
      } else {
        promptTokens = max(1, Int(Double(systemPrompt.count + trimmed.count) * 0.7))
        completionTokens = max(1, Int(Double(finalText.count) * 0.7))
        isEstimatedTokens = true
      }

      let llmUsage = PricingCatalog.computeLLMUsage(
        settings: settings,
        promptTokens: promptTokens,
        cachedPromptTokens: cachedPromptTokens,
        completionTokens: completionTokens,
        isEstimatedTokens: isEstimatedTokens,
        reportedCostUSD: reportedCostUSD
      )

      return PolishResult(
        text: finalText,
        usedLLM: true,
        error: nil,
        usage: llmUsage
      )
    } catch is CancellationError {
      return PolishResult(text: trimmed, usedLLM: false, error: L("已取消", "Cancelled"), usage: nil)
    } catch {
      return PolishResult(text: trimmed, usedLLM: false, error: error.localizedDescription, usage: nil)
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
    case completed(text: String, inputTokens: Int?, outputTokens: Int?, cachedTokens: Int?)
    case failed(message: String)
    case incomplete
  }

  private static func polishWithOpenAIOAuth(
    trimmed: String,
    settings: AppSettings,
    activeMode: PolishMode,
    frontAppBundleID: String?,
    generation: UUID,
    consent: DictationConsent
  ) async -> PolishResult {
    let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveModel = model.isEmpty ? LLMProviderPreset.openai.defaultModel : model

    guard let endpoint = URL(string: "https://api.openai.com/v1/responses") else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("服务地址无效", "Invalid service URL"), usage: nil)
    }

    @Sendable func prompt() -> String {
      consent.applying(to: settings).effectiveSystemPrompt(mode: activeMode, frontAppBundleID: frontAppBundleID)
    }

    // Refreshing the token can suspend. Check consent on each actual attempt.
    @Sendable func buildRequest(token: String) throws -> URLRequest {
      guard consent.allowsPolish else { throw CancellationError() }
      var req = URLRequest(url: endpoint)
      req.httpMethod = "POST"
      req.timeoutInterval = 30.0
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
      req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      req.httpBody = try JSONSerialization.data(withJSONObject: [
        "model": effectiveModel,
        "instructions": prompt(),
        "input": [["role": "user", "content": trimmed]],
        "store": false,
        "stream": true
      ])
      return req
    }

    do {
      let outcome = try await AsyncTimeout.run(seconds: 45) { () async throws -> OAuthStreamOutcome in
        let (bytes, resp) = try await OpenAIOAuthManager.shared.sendAuthorized(generation: generation) { token in
          try await ServiceTransport.session.bytes(for: buildRequest(token: token))
        }
        guard let http = resp as? HTTPURLResponse else {
          return .failed(message: L("无效响应", "Invalid response"))
        }
        guard (200...299).contains(http.statusCode) else {
          var errData = Data()
          for try await byte in bytes {
            try Task.checkCancellation()
            errData.append(byte)
            if errData.count >= 4096 { break }
          }
          if let detail = extractAPIErrorMessage(from: errData) {
            return .failed(message: L("ChatGPT 请求失败（\(http.statusCode)）：\(detail)", "ChatGPT request failed (\(http.statusCode)): \(detail)"))
          }
          return .failed(message: L("ChatGPT 请求失败（\(http.statusCode)）", "ChatGPT request failed (\(http.statusCode))"))
        }

        var stream = ResponseStream()
        for try await line in bytes.lines {
          try Task.checkCancellation()
          stream.consume(line)
          if stream.ended { break }
        }
        guard let rawOut = stream.completedText else {
          if let errMsg = stream.errorMessage, !errMsg.isEmpty {
            return .failed(message: L("ChatGPT 整理失败：\(errMsg)", "ChatGPT polish failed: \(errMsg)"))
          }
          return .incomplete
        }
        return .completed(
          text: rawOut,
          inputTokens: stream.inputTokens,
          outputTokens: stream.outputTokens,
          cachedTokens: stream.cachedTokens
        )
      }

      guard await OpenAIOAuthManager.shared.sessionGeneration == generation else { throw CancellationError() }
      switch outcome {
      case .failed(let message):
        return PolishResult(text: trimmed, usedLLM: false, error: message, usage: nil)
      case .incomplete:
        return incompleteResult(trimmed)
      case .completed(let rawOut, let inputTokens, let outputTokens, let cachedTokens):
        let pTok = inputTokens ?? max(1, Int(Double(prompt().count + trimmed.count) * 0.7))
        let cTok = outputTokens ?? max(1, Int(Double(rawOut.count) * 0.7))
        let llmUsage = LLMUsage(
          providerID: LLMProviderPreset.openai.rawValue,
          modelID: effectiveModel,
          promptTokens: pTok,
          cachedPromptTokens: cachedTokens,
          completionTokens: cTok,
          isEstimatedTokens: inputTokens == nil || outputTokens == nil,
          costMicros: nil,
          currency: settings.displayCurrency,
          accuracy: .subscription
        )
        return PolishResult(text: rawOut, usedLLM: true, error: nil, usage: llmUsage)
      }
    } catch is CancellationError {
      return PolishResult(text: trimmed, usedLLM: false, error: L("已取消", "Cancelled"), usage: nil)
    } catch {
      return PolishResult(text: trimmed, usedLLM: false, error: error.localizedDescription, usage: nil)
    }
  }

  static func incompleteResult(_ original: String) -> PolishResult {
    PolishResult(text: original, usedLLM: false, error: L("整理未完成，已保留识别原文。", "Polish was incomplete. Kept the original transcript."), usage: nil)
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
    private(set) var inputTokens: Int?
    private(set) var outputTokens: Int?
    private(set) var cachedTokens: Int?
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
        if let usage = response["usage"] as? [String: Any] {
          inputTokens = jsonInt(usage["input_tokens"])
          outputTokens = jsonInt(usage["output_tokens"])
          cachedTokens = jsonInt((usage["input_tokens_details"] as? [String: Any])?["cached_tokens"])
        }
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
          supportsChinese: supportsZh
        )
      case .unavailable(.modelNotReady):
        return AppleIntelligenceStatus(
          isAvailable: false,
          canOpenSettings: true,
          summary: L("准备中", "Preparing"),
          detail: L("系统正在准备本机模型，请稍后再试", "macOS is preparing the on-device model. Try again shortly."),
          supportsChinese: supportsZh
        )
      case .unavailable(.deviceNotEligible):
        return AppleIntelligenceStatus(
          isAvailable: false,
          canOpenSettings: false,
          summary: L("当前设备不支持", "Not Supported"),
          detail: L("当前系统暂未向第三方应用开放本机调用，请改选其他整理模型", "On-device access isn't available on this Mac. Choose another Polish model."),
          supportsChinese: supportsZh
        )
      @unknown default:
        return AppleIntelligenceStatus(
          isAvailable: false,
          canOpenSettings: true,
          summary: L("暂不可用", "Unavailable"),
          detail: L("当前无法使用 Apple 智能，请在系统设置中查看状态", "Apple Intelligence is unavailable. Check System Settings."),
          supportsChinese: supportsZh
        )
      }
    }
    #endif
    return AppleIntelligenceStatus(
      isAvailable: false,
      canOpenSettings: false,
      summary: L("需 macOS 26 及以上", "Requires macOS 26+"),
      detail: L("需要 macOS 26 及以上版本", "Requires macOS 26 or later."),
      supportsChinese: false
    )
  }

  private static func polishWithAppleIntelligence(
    trimmed: String,
    settings: AppSettings,
    activeMode: PolishMode,
    frontAppBundleID: String?
  ) async -> PolishResult {
    #if canImport(FoundationModels)
    if #available(macOS 26.0, *) {
      let status = appleIntelligenceStatus()
      guard status.isAvailable else {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("Apple 智能不可用：\(status.summary)", "Apple Intelligence unavailable: \(status.summary)"),
          usage: nil
        )
      }

      let instructions = buildCompactAppleIntelligenceInstructions(
        settings: settings,
        activeMode: activeMode,
        frontAppBundleID: frontAppBundleID
      )
      let temperature = settings.llmTemperature

      do {
        let content = try await AsyncTimeout.run(seconds: 20) {
          let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
          let session = LanguageModelSession(model: model, instructions: instructions)
          let options = GenerationOptions(temperature: temperature)
          let response = try await session.respond(to: trimmed, options: options)
          return response.content
        }
        let cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return incompleteResult(trimmed) }
        let finalText = cleaned
        let promptTokens = max(1, Int(Double(instructions.count + trimmed.count) * 0.7))
        let completionTokens = max(1, Int(Double(finalText.count) * 0.7))
        let usage = LLMUsage(
          providerID: LLMProviderPreset.appleIntelligence.rawValue,
          modelID: LLMProviderPreset.appleIntelligence.defaultModel,
          promptTokens: promptTokens,
          cachedPromptTokens: nil,
          completionTokens: completionTokens,
          isEstimatedTokens: true,
          costMicros: 0,
          currency: settings.displayCurrency,
          accuracy: .exact
        )
        return PolishResult(text: finalText, usedLLM: true, error: nil, usage: usage)
      } catch let genErr as LanguageModelSession.GenerationError {
        let detail: String
        switch genErr {
        case .exceededContextWindowSize:
          detail = L("文本过长，超出本机模型上限", "Text exceeds the on-device model limit")
        case .guardrailViolation:
          detail = L("本机内容安全限制拒绝处理该段文本", "Blocked by on-device content guardrails")
        case .assetsUnavailable:
          detail = L("本机模型尚未就绪，请稍后重试", "On-device model assets are not ready yet")
        case .rateLimited:
          detail = L("请求过于频繁，请稍后重试", "Rate limited. Try again shortly")
        case .unsupportedLanguageOrLocale:
          detail = L("当前系统语言包不支持该段文本", "Language is not supported by on-device model")
        default:
          detail = genErr.localizedDescription
        }
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("Apple 智能整理失败：\(detail)", "Apple Intelligence failed: \(detail)"),
          usage: nil
        )
      } catch is CancellationError {
        return PolishResult(text: trimmed, usedLLM: false, error: L("已取消", "Cancelled"), usage: nil)
      } catch {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("Apple 智能整理失败：\(error.localizedDescription)", "Apple Intelligence failed: \(error.localizedDescription)"),
          usage: nil
        )
      }
    }
    #endif
    return PolishResult(
      text: trimmed,
      usedLLM: false,
      error: L("当前系统不支持 Apple 智能（需要 macOS 26 及以上）", "Apple Intelligence requires macOS 26 or later."),
      usage: nil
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
    let terms = settings.dictationTerms(limit: 30)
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

  private static func jsonInt(_ value: Any?) -> Int? {
    guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
      return nil
    }
    return (0...1_000_000_000).contains(num.doubleValue) ? num.intValue : nil
  }

  private static func jsonDouble(_ value: Any?) -> Double? {
    guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
      return nil
    }
    return num.doubleValue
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
