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
          error: L("豆包内置仅在语音转写时生效；重新整理请选择其他模型。", "Doubao Built-in only applies during live dictation. Choose another model to re-polish."),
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

    let apiKey = KeychainStore.get(settings.llmProvider.keychainAccount)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if settings.llmProvider.requiresAPIKey && apiKey.isEmpty {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L(
          "请先在「整理」中填写 \(settings.llmProvider.displayName) API Key。",
          "Enter your \(settings.llmProvider.displayName) API Key in Polish first."
        ),
        usage: nil
      )
    }

    let base = settings.effectiveLLMBaseURL
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let endpointString = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
    guard !base.isEmpty, let endpoint = URL(string: endpointString) else {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L("请先在「整理」中填写有效的接口地址。", "Enter a valid endpoint URL in Polish first."),
        usage: nil
      )
    }

    let model = settings.llmModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
      return PolishResult(
        text: trimmed,
        usedLLM: false,
        error: L("请先在「整理」中填写模型名称。", "Enter a model name in Polish first."),
        usage: nil
      )
    }

    let systemPrompt = settings.effectiveSystemPrompt(mode: activeMode, frontAppBundleID: frontAppBundleID)
    var body: [String: Any] = [
      "model": model,
      "temperature": settings.llmTemperature,
      "messages": [
        ["role": "system", "content": systemPrompt],
        ["role": "user", "content": trimmed]
      ]
    ]
    if settings.llmProvider == .openrouter {
      body["usage"] = ["include": true]
    }
    if settings.llmProvider == .ollama && model.lowercased().contains("qwen3") {
      body["think"] = false
    }

    guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
      return PolishResult(text: trimmed, usedLLM: false, error: L("请求编码失败", "Failed to encode request"), usage: nil)
    }

    var req = URLRequest(url: endpoint)
    req.httpMethod = "POST"
    req.timeoutInterval = settings.llmProvider == .ollama ? 30.0 : 15.0
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if !apiKey.isEmpty {
      req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    if settings.llmProvider == .openrouter {
      req.setValue("Momonga", forHTTPHeaderField: "X-Title")
    }
    req.httpBody = jsonData

    do {
      let (data, resp) = try await URLSession.shared.data(for: req)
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
            let choices = obj["choices"] as? [[String: Any]],
            let msg = choices.first?["message"] as? [String: Any],
            let content = msg["content"] as? String else {
        return PolishResult(text: trimmed, usedLLM: false, error: L("服务返回内容无法识别", "Unable to read server response"), usage: nil)
      }

      let cleaned = stripThinkingTags(content).trimmingCharacters(in: .whitespacesAndNewlines)
      let finalText = cleaned.isEmpty ? trimmed : cleaned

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
      if let cost = jsonDouble(usageObj?["cost"]) {
        reportedCostUSD = cost
      } else if let costStr = usageObj?["cost"] as? String, let cost = Double(costStr) {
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
        completionTokens = max(1, Int(Double(cleaned.count) * 0.7))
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

  static func fetchOllamaModels(baseURL: String) async -> Result<[String], Error> {
    let rawBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    let effective = rawBase.isEmpty ? LLMProviderPreset.ollama.defaultBaseURL : rawBase
    let normalizedBase = effective.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

    guard !normalizedBase.isEmpty, let modelsURL = URL(string: "\(normalizedBase)/models") else {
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
      let names = try await requestModelList(url: modelsURL, parser: parseOpenAIModels(from:))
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

    if let tagsURL = URL(string: "\(rootBase)/api/tags") {
      do {
        let names = try await requestModelList(url: tagsURL, parser: parseOllamaTags(from:))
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

    let accessToken: String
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

    var req = URLRequest(url: endpoint)
    req.httpMethod = "POST"
    req.timeoutInterval = 30.0
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    req.httpBody = jsonData

    do {
      let (bytes, resp) = try await URLSession.shared.bytes(for: req)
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

      var deltaBuffer = ""
      var completedFallbackText = ""
      var inputTokens: Int?
      var cachedTokens: Int?
      var outputTokens: Int?
      var streamError: String?

      for try await rawLine in bytes.lines {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("data:") else { continue }
        let payloadStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payloadStr == "[DONE]" || payloadStr.isEmpty { continue }
        guard let d = payloadStr.data(using: .utf8),
              let ev = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let evType = ev["type"] as? String else {
          continue
        }

        switch evType {
        case "response.output_text.delta":
          if let delta = ev["delta"] as? String {
            deltaBuffer += delta
          }
        case "response.output_text.done":
          if deltaBuffer.isEmpty, let txt = ev["text"] as? String {
            completedFallbackText = txt
          }
        case "response.completed":
          if let responseObj = ev["response"] as? [String: Any] {
            if let usageObj = responseObj["usage"] as? [String: Any] {
              inputTokens = jsonInt(usageObj["input_tokens"])
              outputTokens = jsonInt(usageObj["output_tokens"])
              if let details = usageObj["input_tokens_details"] as? [String: Any] {
                cachedTokens = jsonInt(details["cached_tokens"])
              }
            }
            if deltaBuffer.isEmpty && completedFallbackText.isEmpty,
               let outputs = responseObj["output"] as? [[String: Any]] {
              var collected = ""
              for outItem in outputs {
                if let contentList = outItem["content"] as? [[String: Any]] {
                  for c in contentList {
                    if let txt = c["text"] as? String { collected += txt }
                  }
                }
              }
              completedFallbackText = collected
            }
          }
        case "response.failed":
          if let responseObj = ev["response"] as? [String: Any],
             let errObj = responseObj["error"] as? [String: Any],
             let msg = errObj["message"] as? String {
            streamError = msg
          } else {
            streamError = L("ChatGPT 响应失败", "ChatGPT request failed")
          }
        case "error":
          if let errObj = ev["error"] as? [String: Any], let msg = errObj["message"] as? String {
            streamError = msg
          } else if let msg = ev["message"] as? String {
            streamError = msg
          }
        default:
          break
        }
      }

      if let streamError {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: streamError,
          usage: nil
        )
      }

      let rawOut = (deltaBuffer.isEmpty ? completedFallbackText : deltaBuffer)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if rawOut.isEmpty {
        return PolishResult(
          text: trimmed,
          usedLLM: false,
          error: L("ChatGPT 未返回有效文本", "ChatGPT returned no text"),
          usage: nil
        )
      }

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
          detail: L("请在「系统设置 › Apple 智能与 Siri」中开启", "Turn on in System Settings › Apple Intelligence & Siri."),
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
        let response = try await session.respond(to: trimmed, options: options)
        let cleaned = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalText = cleaned.isEmpty ? trimmed : cleaned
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
    let terms = settings.personalTerms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .prefix(30)
    if !terms.isEmpty {
      parts.append("专有名词拼写参考：" + terms.joined(separator: ", "))
    }
    return parts.joined(separator: "\n\n")
  }

  // MARK: - Private Helpers

  static func stripThinkingTags(_ text: String) -> String {
    guard text.contains("<think>") else { return text }
    var result = text
    while let start = result.range(of: "<think>"),
          let end = result.range(of: "</think>", range: start.upperBound..<result.endIndex) {
      result.removeSubrange(start.lowerBound..<end.upperBound)
    }
    // Handle an unclosed leading <think> block if a reasoning model hit max tokens
    if let open = result.range(of: "<think>") {
      result.removeSubrange(open.lowerBound..<result.endIndex)
    }
    return result
  }

  private static func requestModelList(
    url: URL,
    parser: (Data) -> [String]?
  ) async throws -> [String] {
    var req = URLRequest(url: url, timeoutInterval: 5.0)
    req.httpMethod = "GET"
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, resp) = try await URLSession.shared.data(for: req)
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
    return num.intValue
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
