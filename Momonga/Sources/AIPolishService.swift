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
  static func polish(
    rawText: String,
    settings: AppSettings,
    modeOverride: PolishMode? = nil,
    frontAppBundleID: String? = nil,
    fromDictationASR: Bool = false
  ) async -> PolishResult {
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    let activeMode = modeOverride ?? settings.polishMode
    guard !trimmed.isEmpty, activeMode != .raw else {
      return PolishResult(text: trimmed, usedLLM: false, error: nil, usage: nil)
    }

    guard settings.canSendPolish else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("本地听写已关闭云端整理。", "Cloud polish is disabled for local dictation."), usage: nil)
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
      return await polishWithOpenAIOAuth(
        trimmed: trimmed,
        settings: settings,
        activeMode: activeMode,
        frontAppBundleID: frontAppBundleID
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
    let endpoint = serviceEndpoint.url

    let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L("请先在“AI 整理”中填写模型名称。", "Enter a model name under AI Polish first."),
        usage: nil
      )
    }

    let systemPrompt = settings.effectiveSystemPrompt(mode: activeMode, frontAppBundleID: frontAppBundleID)
    let lowerModel = model.lowercased()
    let isOpenAIReasoning = settings.llmProvider == .openai && (
      lowerModel.hasPrefix("o1") || lowerModel.hasPrefix("o3") ||
      lowerModel.hasPrefix("o4") || lowerModel.hasPrefix("gpt-5")
    )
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
      body["think"] = false
    }

    guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("请求编码失败", "Failed to encode request"), usage: nil)
    }

    var req = URLRequest(url: endpoint)
    req.httpMethod = "POST"
    req.timeoutInterval = (settings.llmProvider == .ollama || serviceEndpoint.isLoopback) ? 30.0 : 15.0
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !apiKey.isEmpty {
      req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    if settings.llmProvider == .openrouter {
      req.setValue("Momonga", forHTTPHeaderField: "X-Title")
    }
    req.httpBody = jsonData

    do {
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
    } catch {
      return PolishResult(text: trimmed, usedLLM: false, error: error.localizedDescription, usage: nil)
    }
  }

  static func fetchOllamaModels(baseURL: String, allowRemote: Bool = true) async -> Result<[String], Error> {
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
    if !allowRemote && !modelsEndpoint.isLoopback {
      return .failure(NSError(
        domain: "AIPolishService",
        code: -5,
        userInfo: [NSLocalizedDescriptionKey: L("当前仅允许本机 Ollama 地址", "Only loopback Ollama URLs are allowed while cloud polish is off")]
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

    if let tagsEndpoint = ServiceEndpoint("\(rootBase)/api/tags"),
       (allowRemote || tagsEndpoint.isLoopback) {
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

  private static func polishWithOpenAIOAuth(
    trimmed: String,
    settings: AppSettings,
    activeMode: PolishMode,
    frontAppBundleID: String?
  ) async -> PolishResult {
    let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectiveModel = model.isEmpty ? LLMProviderPreset.openai.defaultModel : model
    let systemPrompt = settings.effectiveSystemPrompt(mode: activeMode, frontAppBundleID: frontAppBundleID)

    var accessToken: String
    do {
      accessToken = try await OpenAIOAuthManager.validAccessToken()
    } catch {
      return PolishResult(text: trimmed, usedLLM: false, error: error.localizedDescription, usage: nil)
    }

    guard let endpoint = URL(string: "https://api.openai.com/v1/responses") else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("服务地址无效", "Invalid service URL"), usage: nil)
    }

    let body: [String: Any] = [
      "model": effectiveModel,
      "instructions": systemPrompt,
      "input": [
        ["role": "user", "content": trimmed]
      ],
      "store": false,
      "stream": true
    ]
    guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("请求编码失败", "Failed to encode request"), usage: nil)
    }

    func buildRequest(token: String) -> URLRequest {
      var req = URLRequest(url: endpoint)
      req.httpMethod = "POST"
      req.timeoutInterval = 30.0
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
      req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      req.httpBody = jsonData
      return req
    }

    do {
      var (bytes, resp) = try await ServiceTransport.session.bytes(for: buildRequest(token: accessToken))
      if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
        // Retry once with a forced refresh in case the access token was revoked server-side before expiry.
        do {
          accessToken = try await OpenAIOAuthManager.forceRefreshAccessToken()
          (bytes, resp) = try await ServiceTransport.session.bytes(for: buildRequest(token: accessToken))
        } catch {
          return PolishResult(text: trimmed, usedLLM: false, error: error.localizedDescription, usage: nil)
        }
      }
      guard let http = resp as? HTTPURLResponse else {
        return PolishResult(text: trimmed, usedLLM: false, error: L("无效响应", "Invalid response"), usage: nil)
      }
      guard (200...299).contains(http.statusCode) else {
        var errData = Data()
        for try await byte in bytes {
          errData.append(byte)
          if errData.count >= 4096 { break }
        }
        if let detail = extractAPIErrorMessage(from: errData) {
          return PolishResult(
            text: trimmed,
            usedLLM: false,
            error: L("ChatGPT 请求失败（\(http.statusCode)）：\(detail)", "ChatGPT request failed (\(http.statusCode)): \(detail)"),
            usage: nil
          )
        }
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("ChatGPT 请求失败（\(http.statusCode)）", "ChatGPT request failed (\(http.statusCode))"),
          usage: nil
        )
      }

      var stream = ResponseStream()
      for try await line in bytes.lines {
        stream.consume(line)
        if stream.ended { break }
      }
      guard let rawOut = stream.completedText else {
        if let errMsg = stream.errorMessage, !errMsg.isEmpty {
          return PolishResult(
            text: trimmed,
            usedLLM: false,
            error: L("ChatGPT 整理失败：\(errMsg)", "ChatGPT polish failed: \(errMsg)"),
            usage: nil
          )
        }
        return incompleteResult(trimmed)
      }
      let inputTokens = stream.inputTokens
      let outputTokens = stream.outputTokens
      let cachedTokens = stream.cachedTokens
      let pTok = inputTokens ?? max(1, Int(Double(systemPrompt.count + trimmed.count) * 0.7))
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
    } catch {
      return PolishResult(text: trimmed, usedLLM: false, error: error.localizedDescription, usage: nil)
    }
  }

  static func incompleteResult(_ original: String) -> PolishResult {
    PolishResult(text: original, usedLLM: false, error: L("整理未完成，已保留识别原文。", "Polish was incomplete. Kept the original transcript."), usage: nil)
  }

  static func completedChatText(_ object: [String: Any]) -> String? {
    guard let choice = (object["choices"] as? [[String: Any]])?.first,
          choice["finish_reason"] as? String == "stop",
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
            let type = ev["type"] as? String else { ended = true; return }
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

      let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
      let instructions = buildCompactAppleIntelligenceInstructions(
        settings: settings,
        activeMode: activeMode,
        frontAppBundleID: frontAppBundleID
      )
      let session = LanguageModelSession(model: model, instructions: instructions)
      let options = GenerationOptions(temperature: settings.llmTemperature)

      do {
        let content = try await withThrowingTaskGroup(of: String.self) { group in
          group.addTask {
            let response = try await session.respond(to: trimmed, options: options)
            return response.content
          }
          group.addTask {
            try await Task.sleep(for: .seconds(20))
            throw URLError(.timedOut)
          }
          guard let first = try await group.next() else { throw URLError(.timedOut) }
          group.cancelAll()
          return first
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
    guard text.contains("<think>") || text.contains("</think>") else { return text }
    var result = text
    while let start = result.range(of: "<think>"),
          let end = result.range(of: "</think>", range: start.upperBound..<result.endIndex) {
      result.removeSubrange(start.lowerBound..<end.upperBound)
    }
    // Some local/hosted reasoning servers put "<think>" in the prompt template and only emit "...reasoning...</think>answer".
    if !result.contains("<think>"), let orphanClose = result.range(of: "</think>") {
      result.removeSubrange(result.startIndex..<orphanClose.upperBound)
    }
    // Only strip an unclosed <think> if it begins the response (avoid truncating literal "<think>" in user dictation).
    let trimmedLeading = result.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmedLeading.hasPrefix("<think>"), let open = result.range(of: "<think>") {
      result.removeSubrange(open.lowerBound..<result.endIndex)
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
