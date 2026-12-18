import Foundation

enum ProviderTests {
  @MainActor
  static func run() async throws {
    try verifyRightModifiers()
    try verifyDictationVocabulary()
    try await verifyDestinations()
    verifyPolish()
    try await verifyFinalResults()
    await verifyCredentials()
  }

  private static func verifyRightModifiers() throws {
    var settings = AppSettings()
    settings.triggerMode = .toggle
    for key in [HotKeySpec.rightCommandSpec, .rightOptionSpec] {
      settings.hotKey = key
      precondition(settings.effectiveTrigger(for: key) == .hold)
      let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
      precondition(decoded.onlyHoldShortcuts && decoded.effectiveTrigger(for: key) == .hold)
      precondition(decoded.triggerMode == .toggle)
    }
    settings.hotKey = .fnSpec
    precondition(settings.effectiveTrigger(for: .fnSpec) == .toggle)
    settings.hotKey = .defaultSpec
    precondition(settings.effectiveTrigger(for: .defaultSpec) == .toggle)

    var gesture = RightModifierGesture()
    func update(_ time: TimeInterval, held: Bool = true, flags: Bool = false,
                idle: TimeInterval = 30) -> RightModifierGesture.Action {
      gesture.update(held: held, otherFlags: flags, now: time, keyIdle: idle)
    }
    precondition(update(0) == .none)
    precondition(update(0.15, held: false) == .none)
    precondition(update(1.0) == .none)
    precondition(update(1.2, idle: 0.01) == .none)
    precondition(update(1.5) == .none)
    precondition(update(1.6, held: false) == .none)
    precondition(update(2.0) == .none)
    precondition(update(2.299) == .none)
    precondition(update(2.31) == .press)
    precondition(update(2.6, idle: 0.1) == .cancel)
    precondition(update(2.7, held: false) == .none)
    precondition(update(3.0, flags: true) == .none)
    precondition(update(3.5) == .none)
    precondition(update(3.6, held: false) == .none)
    precondition(update(4.0) == .none)
    precondition(update(4.31) == .press)
    precondition(update(4.8, held: false) == .release)
  }

  private static func verifyDictationVocabulary() throws {
    func doubaoWords(_ settings: AppSettings) throws -> [String] {
      let session = DoubaoASRSession(settings: settings, credential: { _ in "" })
      let frame = try session.buildFullClientRequestFrame()
      let payload = try JSONSerialization.jsonObject(with: frame.dropFirst(8)) as? [String: Any]
      let request = payload?["request"] as? [String: Any]
      let corpus = request?["corpus"] as? [String: Any]
      guard let context = corpus?["context"] as? String else { return [] }
      let words = try JSONDecoder().decode([String: [[String: String]]].self, from: Data(context.utf8))
      return words["hotwords"]?.compactMap { $0["word"] } ?? []
    }

    func reload(_ settings: AppSettings) throws -> AppSettings {
      try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    }

    let defaults = ["小飞鼠", "Momonga", "ChatGPT", "Claude", "GitHub", "macOS", "Apple Silicon", "SwiftUI"]
    var settings = AppSettings()
    precondition(settings.personalTerms == defaults && settings.dictationTerms() == defaults)
    for term in defaults {
      var edited = settings
      edited.personalTerms.removeAll { $0 == term }
      edited.allowCloudVocabulary = true
      let saved = try reload(edited)
      let remaining = defaults.filter { $0 != term }
      precondition(saved.personalTerms == remaining && saved.dictationTerms() == remaining)
      let words = try doubaoWords(saved)
      precondition(words == remaining)
    }
    settings.personalTerms.removeAll()
    settings = try reload(settings)
    precondition(settings.personalTerms.isEmpty && settings.dictationTerms().isEmpty)

    let personal = [" 小飞鼠 ", "Momonga", "  MoMoNgA ", "小飞鼠", " ", " Example ", "example"] + (1...100).map { "Term\($0)" }
    settings.personalTerms = personal
    let expected = ["小飞鼠", "Momonga", "Example"] + (1...100).map { "Term\($0)" }
    for limit in [30, 40, 50, 100] {
      precondition(settings.dictationTerms(limit: limit) == Array(expected.prefix(limit)))
    }
    let saved = try reload(settings)
    precondition(saved.personalTerms == personal)

    settings.polishMode = .light
    settings.llmProvider = .appleIntelligence
    precondition(settings.effectiveSystemPrompt().contains("小飞鼠, Momonga, Example"))
    precondition(settings.effectiveSystemPrompt(mode: .raw).isEmpty)
    settings.llmProvider = .openai
    let disabled = try doubaoWords(settings)
    precondition(disabled.isEmpty && settings.cloudTerms.isEmpty)
    precondition(!settings.effectiveSystemPrompt().contains("Momonga"))
    settings.allowCloudVocabulary = true
    let enabled = try doubaoWords(settings)
    precondition(enabled == Array(expected.prefix(50)))
    precondition(settings.effectiveSystemPrompt().contains("小飞鼠, Momonga, Example"))
    let probe = try doubaoWords(settings.connectionProbe)
    precondition(probe.isEmpty)
  }

  private static func verifyDestinations() async throws {
    let decoder = JSONDecoder()
    for json in [#"{"asrProvider":"unsupported"}"#, #"{"llmProvider":"unsupported"}"#,
                 #"{"maxHistoryCount":-1}"#] {
      precondition((try? decoder.decode(AppSettings.self, from: Data(json.utf8))) == nil)
    }
    var settings = AppSettings()
    settings.personalTerms = ["SyntheticVocabulary"]
    precondition(settings.doubaoAccount(.doubaoApiKey) == .doubaoApiKey)
    precondition(settings.compatibleASRAccount == .asrApiKey("groq"))
    precondition(settings.polishAccount == .llmApiKey("openai"))
    precondition(ServiceEndpoint("http://example.test") == nil)
    precondition(ServiceEndpoint("https://user@example.test") == nil)
    precondition(ServiceEndpoint("ws://example.test", webSocket: true) == nil)
    precondition(ServiceEndpoint("http://localhost:11434/v1")?.isLoopback == true)

    let official = settings.doubaoAccount(.doubaoApiKey)
    settings.doubaoEndpoint = "wss://example.test/v1"
    let custom = settings.doubaoAccount(.doubaoApiKey)
    precondition(custom != .invalid && custom != official)
    settings.doubaoEndpoint = "wss://example.test:7443/v1"
    precondition(settings.doubaoAccount(.doubaoApiKey) != custom)
    let changed = DoubaoASRSession(settings: settings, credential: { $0 == official ? "mock" : "" })
    do {
      try await changed.start()
      preconditionFailure("A changed origin cannot use the default key")
    } catch {
      precondition((error as NSError).code == -2)
    }
    settings.openAIASRBaseURL = "https://example.test/v1"
    settings.llmBaseURL = "https://example.test/v1"
    precondition(settings.compatibleASRAccount != .asrApiKey("groq"))
    precondition(settings.polishAccount != .llmApiKey("openai"))
    settings.polishMode = .light
    precondition(!settings.effectiveSystemPrompt().contains("SyntheticVocabulary"))
    settings.allowCloudVocabulary = true
    precondition(settings.effectiveSystemPrompt().contains("SyntheticVocabulary"))
    let probe = DoubaoASRSession(settings: settings.connectionProbe, credential: { _ in "" })
    let frame = try probe.buildFullClientRequestFrame()
    precondition(!String(decoding: frame.dropFirst(8), as: UTF8.self).contains("SyntheticVocabulary"))

    settings.asrProvider = .openAICompatible
    settings.openAIASRBaseURL = "http://localhost:1234/v1"
    precondition(!settings.canSendPolish)
    settings.allowCloudPolishForLocalASR = true
    precondition(settings.canSendPolish)
    settings.allowCloudPolishForLocalASR = false
    settings.asrProvider = .appleSpeech
    let local = await AIPolishService.polish(rawText: "original", settings: settings)
    precondition(local.text == "original" && !local.usedLLM)
    settings.normalizeProviders()
    precondition(settings.polishMode == .raw)
    settings.llmProvider = .asrBuiltIn
    settings.polishMode = .light
    settings.switchPolishMode(to: .light)
    precondition(settings.polishMode == .raw && settings.llmProvider != .asrBuiltIn)
    settings.llmProvider = .asrBuiltIn
    settings.polishMode = .light
    let restored = try decoder.decode(AppSettings.self, from: JSONEncoder().encode(settings))
    precondition(restored.polishMode == .raw && restored.llmProvider != .asrBuiltIn)

    var portable = AppSettings()
    portable.asrProvider = .qwenMLX
    portable.allowCloudPolishForLocalASR = true
    let imported = try decoder.decode(AppSettings.self, from: JSONEncoder().encode(portable))
    #if arch(arm64)
    precondition(imported.asrProvider == .qwenMLX)
    #else
    precondition(imported.asrProvider == .appleSpeech && !imported.allowCloudPolishForLocalASR)
    #endif
  }

  private static func verifyPolish() {
    let delta = #"data: {"type":"response.output_text.delta","delta":"draft"}"#
    for terminal in ["", "response.incomplete", "response.failed", "response.refusal.done", "error"] {
      var stream = AIPolishService.ResponseStream()
      stream.consume(delta)
      if !terminal.isEmpty { stream.consume("data: {\"type\":\"\(terminal)\"}") }
      precondition(stream.completedText == nil)
    }
    var stream = AIPolishService.ResponseStream()
    stream.consume(delta)
    stream.consume(#"data: {"type":"response.completed","response":{"output":[{"content":[{"text":"full"}]}]}}"#)
    precondition(stream.completedText == "full")
    // Skip reasoning items/parts while keeping output_text, handle [DONE], and surface response.failed errors.
    var reasoningStream = AIPolishService.ResponseStream()
    reasoningStream.consume("data: ")
    reasoningStream.consume(#"data: {"type":"response.completed","response":{"output":[{"type":"reasoning","content":[{"type":"summary_text","text":"hidden"}]},{"type":"message","content":[{"type":"output_text","text":"visible"}]}]}}"#)
    reasoningStream.consume("data: [DONE]")
    precondition(reasoningStream.completedText == "visible")
    var doneOnlyStream = AIPolishService.ResponseStream()
    doneOnlyStream.consume("data: [DONE]")
    precondition(doneOnlyStream.ended && doneOnlyStream.completedText == nil)
    var failedStream = AIPolishService.ResponseStream()
    failedStream.consume(#"data: {"type":"response.failed","response":{"error":{"message":"rate limit"}}}"#)
    precondition(failedStream.completedText == nil && failedStream.errorMessage == "rate limit")
    // stripThinkingTags handles paired tags, orphan leading </think>, and preserves mid-sentence literal <think>.
    precondition(AIPolishService.stripThinkingTags("<think>draft</think>hello") == "hello")
    precondition(AIPolishService.stripThinkingTags("draft reasoning</think>hello") == "hello")
    precondition(AIPolishService.stripThinkingTags("Use <think> tag in XML") == "Use <think> tag in XML")
    // ServiceEndpoint rejects percent-encoded host tricks and brackets IPv6 hosts in origin.
    precondition(ServiceEndpoint("https://example.com%2f@evil.test/v1") == nil)
    precondition(ServiceEndpoint("http://[::1]:11434/v1")?.origin == "http://[::1]:11434")
    // PricingCatalog scopes built-in LLM rules by provider, marks local custom as free, and formats rates cleanly.
    precondition(PricingCatalog.builtInLLMRule(provider: .openrouter, modelID: "deepseek-chat") == nil)
    precondition(PricingCatalog.builtInLLMRule(provider: .deepseek, modelID: "deepseek-chat") != nil)
    var localCustom = AppSettings()
    localCustom.llmProvider = .custom
    localCustom.llmBaseURL = "http://127.0.0.1:11434/v1"
    localCustom.llmModel = "qwen3:8b"
    let localUsage = PricingCatalog.computeLLMUsage(
      settings: localCustom, promptTokens: 100, cachedPromptTokens: nil,
      completionTokens: 50, isEstimatedTokens: false, reportedCostUSD: nil
    )
    precondition(localUsage.costMicros == 0 && localUsage.accuracy == .exact)
    precondition(PricingCatalog.trimRate(0.07) == "0.07" && PricingCatalog.trimRate(0.0004) == "0.0004")
    for reason in ["length", "content_filter", "", "stop"] {
      let object: [String: Any] = ["choices": [["finish_reason": reason, "message": ["content": "text"]]]]
      precondition(AIPolishService.completedChatText(object) == (reason == "stop" ? "text" : nil))
    }
    precondition(AIPolishService.completedChatText(["choices": [["finish_reason": "stop", "message": ["content": " "]]]]) == nil)
  }

  private static func verifyFinalResults() async throws {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let stopped = session.dataTask(with: URL(fileURLWithPath: "/dev/null"))
    for error: Error? in [nil, URLError(.networkConnectionLost)] {
      let doubao = DoubaoASRSession(settings: AppSettings(), credential: { _ in "" })
      doubao.parseResponseJSON(Data(#"{"result":{"text":"preview"}}"#.utf8), isLastPacket: false)
      doubao.urlSession(session, task: stopped, didCompleteWithError: error)
      let dash = DashScopeRealtimeASRSession(settings: AppSettings(), credential: { _ in "" })
      dash.handleServerJSON(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"preview"}}}}"#.utf8))
      dash.urlSession(session, task: stopped, didCompleteWithError: error)
      let first = try? await doubao.waitForFinal()
      let second = try? await dash.waitForFinal()
      precondition(first == nil && second == nil)
    }
    for complete in [false, true] {
      let doubao = DoubaoASRSession(settings: AppSettings(), credential: { _ in "" })
      doubao.parseResponseJSON(Data(#"{"result":{"text":"preview"}}"#.utf8), isLastPacket: false)
      let dash = DashScopeRealtimeASRSession(settings: AppSettings(), credential: { _ in "" })
      dash.handleServerJSON(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"preview"}}}}"#.utf8))
      if complete {
        doubao.parseResponseJSON(Data(#"{"result":{"text":"final"}}"#.utf8), isLastPacket: true)
        dash.handleServerJSON(Data(#"{"header":{"event":"task-finished"},"payload":{"output":{"sentence":{"text":"final","sentence_end":true}}}}"#.utf8))
        let first = try await doubao.waitForFinal()
        let second = try await dash.waitForFinal()
        precondition(first.text == "final" && second.text == "final")
      } else {
        let timeout = try? await doubao.waitForFinal(timeout: 0.001)
        dash.handleServerJSON(Data(#"{"header":{"event":"task-failed"}}"#.utf8))
        let failed = try? await dash.finish(finalChunk: Data())
        precondition(timeout == nil && failed == nil)
      }
    }
  }

  @MainActor
  private static func verifyCredentials() async {
    let official = KeychainAccount.llmApiKey("openai")
    let custom = KeychainAccount.scoped(official.rawValue, "https://example.test")
    let fallback: (KeychainAccount) -> String? = { $0 == .legacyLLMApiKey ? "sample" : nil }
    precondition(KeychainStore.credential(for: official, read: fallback) == "sample")
    precondition(KeychainStore.credential(for: custom, read: fallback).isEmpty)
    precondition(KeychainStore.credential(for: .llmApiKey("custom"), read: fallback).isEmpty)
    let denied = KeychainStore.credential(for: official) { account in
      if account == official { throw CocoaError(.fileReadNoPermission) }
      return fallback(account)
    }
    precondition(denied.isEmpty)
    let session = OpenAIOAuthSession(accessToken: "test", refreshToken: "test", expiresAt: .distantPast, clientID: "test")
    var saved = false
    var mayDelete = false
    var continuation: CheckedContinuation<OpenAIOAuthSession, Never>?
    let manager = OpenAIOAuthManager(session: session, save: { _ in saved = true; return true },
                                     remove: { mayDelete }, refresh: { _ in
      await withCheckedContinuation { continuation = $0 }
    }, revoke: { _ in })
    manager.signOut()
    precondition(manager.isSignedIn && manager.lastError != nil)
    mayDelete = true
    let refresh = Task { try await manager.accessToken() }
    let deadline = Date().addingTimeInterval(3)
    while continuation == nil {
      precondition(Date() < deadline, "Refresh did not start")
      await Task.yield()
    }
    manager.signOut()
    continuation?.resume(returning: session)
    let token = try? await refresh.value
    precondition(token == nil && !manager.isSignedIn && !saved)

    // UsageLedgerStore deduplicates unpricedCount per session when both ASR and LLM are unpriced.
    let ledgerFile = FileManager.default.temporaryDirectory.appendingPathComponent("momonga-ledger-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: ledgerFile) }
    let ledger = UsageLedgerStore(url: ledgerFile)
    let unknownASR = ASRUsage(
      providerID: "custom", modelID: "m1", recordedAudioMs: 1000, billedAudioMs: 1000,
      audioInputTokens: nil, textInputTokens: nil, textOutputTokens: nil,
      costMicros: nil, currency: .usd, accuracy: .unknown
    )
    let unknownLLM = LLMUsage(
      providerID: "custom", modelID: "m2", promptTokens: 10, cachedPromptTokens: nil,
      completionTokens: 5, isEstimatedTokens: false,
      costMicros: nil, currency: .usd, accuracy: .unknown
    )
    ledger.record(UsageMetrics(asr: unknownASR, llm: unknownLLM, fxRateUSDToCNY: 7.2))
    let today = ledger.todaySummary(in: .cny)
    precondition(today.sessions == 1 && today.unpricedCount == 1)
  }
}
