import AVFoundation
import CoreGraphics
import Foundation
import os
import zlib

enum ProviderTests {
  @MainActor
  static func run() async throws {
    try await verifyCloudConsent()
    await verifyChoicesStayPut()
    try await verifyAuditFixes()
    try verifyModelNames()
    verifyPolishFailures()
    verifyCatalog()
    try await verifyDashScope()
    verifyReadiness()
    verifyRecordingLimits()
    try await AudioLifecycleTests.run()
    verifyPCMLayouts()
    verifyDelivery()
    try await verifyBatchRequests()
    try await verifyStreamingProperties()
    try verifyRightModifiers()
    try verifyDictationVocabulary()
    try await verifyCursorContext()
    try await verifyDestinations()
    verifyPolish()
    try await verifyFinalResults()
    try await verifyStreamingCancellation()
    try await verifyTimeoutAndProviders()
    await verifyCredentials()
  }

  /// Changing one choice never rewrites another behind the user's back.
  @MainActor static func verifyChoicesStayPut() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: root, imePIDProvider: { nil }),
                                     testStore: SettingsStore(base: root))
    owner.settings.dictationEnabled = true
    owner.settings.hasCompletedOnboarding = true
    owner.settings.asrProvider = .dashscopeRealtime
    owner.settings.polishMode = .smart
    owner.settings.llmProvider = .deepseek

    // Choosing local recognition keeps the chosen polish service.
    owner.updateSettings { $0.asrProvider = .appleSpeech }
    precondition(owner.settings.polishMode == .smart && owner.settings.llmProvider == .deepseek)

    // Doubao's built-in cleanup stays chosen when the engine changes and says why it is not applied.
    owner.updateSettings { $0.asrProvider = .doubao; $0.polishMode = .light; $0.llmProvider = .asrBuiltIn }
    owner.updateSettings { $0.asrProvider = .appleSpeech }
    precondition(owner.settings.polishMode == .light && owner.settings.llmProvider == .asrBuiltIn)
    let skipped = await AIPolishService.polish(rawText: "原文", settings: owner.settings)
    precondition(skipped.text == "原文" && !skipped.usedLLM && skipped.error != nil)

    // Returning to the cloud picks the last cloud service, even after leaving the page.
    precondition(owner.settings.lastCloudASRProvider == .doubao)
    owner.updateSettings { $0.asrProvider = .openAICompatible }
    owner.updateSettings { $0.asrProvider = .qwenMLX }
    let reloaded = try! JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(owner.settings))
    precondition(reloaded.lastCloudASRProvider == .openAICompatible)

    // Each service keeps its own address and model when switching away and back.
    owner.updateSettings { $0.selectPolishService(.custom); $0.llmBaseURL = "https://proxy.example.test/v1"; $0.llmModel = "m1" }
    owner.updateSettings { $0.selectPolishService(.ollama) }
    precondition(owner.settings.llmBaseURL == LLMProviderPreset.ollama.defaultBaseURL)
    owner.updateSettings { $0.llmBaseURL = "http://127.0.0.1:9999/v1" }
    owner.updateSettings { $0.selectPolishService(.custom) }
    precondition(owner.settings.llmBaseURL == "https://proxy.example.test/v1" && owner.settings.llmModel == "m1")
    owner.updateSettings { $0.selectPolishService(.ollama) }
    precondition(owner.settings.llmBaseURL == "http://127.0.0.1:9999/v1")
    owner.updateSettings { $0.selectCompatibleASRPreset(.custom); $0.openAIASRBaseURL = "https://asr.example.test/v1" }
    owner.updateSettings { $0.selectCompatibleASRPreset(.groq) }
    precondition(owner.settings.effectiveOpenAIASRBaseURL == OpenAIASRPreset.groq.defaultBaseURL)
    owner.updateSettings { $0.selectCompatibleASRPreset(.custom) }
    precondition(owner.settings.openAIASRBaseURL == "https://asr.example.test/v1")
  }

  /// V2.1-MN-1: every default model name, the page it was checked on and when. A name a
  /// service retired makes a new person's polish or speech fail out of the box, so check these
  /// pages again before each release and update the date.
  static let modelNames: [(service: String, name: String, checked: String, page: String)] = [
    ("openai polish", "gpt-6-luna", "2026-12-24", "https://developers.openai.com/api/docs/deprecations"),
    ("deepseek", "deepseek-flash", "2026-12-24", "https://api-docs.deepseek.com/quick_start/pricing"),
    ("dashscope polish", "qwen3.8-flash", "2026-12-24", "https://help.aliyun.com/zh/model-studio/models"),
    ("gemini", "gemini-3.5-flash-lite", "2026-12-24", "https://ai.google.dev/gemini-api/docs/deprecations"),
    ("volc-ark", "doubao-seed-2-0-mini-260428", "2026-12-24", "https://docs.volcengine.com/docs/82379/1350667"),
    ("openrouter", "google/gemini-3.5-flash-lite", "2026-12-24", "https://openrouter.ai/api/v1/models"),
    ("openai speech", "gpt-transcribe", "2026-12-24", "https://developers.openai.com/api/docs/models/gpt-transcribe"),
    ("groq", "whisper-large-v3-turbo", "2026-12-24", "https://console.groq.com/docs/deprecations"),
    // Ends 2027-03-01; its successor qwen-audio-3.1-asr-flash needs another request format.
    ("dashscope speech", "qwen3-asr-flash", "2026-12-24", "https://help.aliyun.com/zh/model-studio/product-updates/"),
    // Not checked: the pages need JavaScript and the model list needs a key.
    ("siliconflow", "FunAudioLLM/SenseVoiceSmall", "unchecked", "https://docs.siliconflow.cn/cn/api-reference/audio/create-audio-transcriptions"),
  ]

  /// V2.1-PN-2: a failed polish names its cause from the reply's status and code, never from the
  /// service's text. Codes from each service's error reference, read 2026-12-24:
  /// OpenAI platform.openai.com/docs/guides/error-codes; DeepSeek api-docs.deepseek.com/quick_start/error_codes;
  /// 阿里云百炼 help.aliyun.com/zh/model-studio/error-code; 火山方舟 volcengine.com/docs/82379/1299023;
  /// Gemini ai.google.dev/gemini-api/docs/api-errors and /troubleshooting; OpenRouter openrouter.ai/docs/api-reference/errors.
  static func verifyPolishFailures() {
    func error(_ fields: String) -> String { #"{"error":{"message":"Secret sk-abc123 https://x.test/very/long","# + fields + "}}" }
    let cases: [(String, Int, String, PolishFailure)] = [
      // DeepSeek: the status alone.
      ("deepseek", 401, error(#""type":"authentication_error","code":"invalid_request_error""#), .invalidKey),
      ("deepseek", 402, error(#""type":"unknown_error","code":"invalid_request_error""#), .noBalance),
      ("deepseek", 429, error(#""type":"rate_limit_error""#), .rateLimited),
      ("deepseek", 503, error(#""type":"server_error""#), .serverError),
      ("deepseek", 400, error(#""type":"invalid_request_error""#), .other(400)),
      ("deepseek", 422, error(#""type":"invalid_request_error""#), .other(422)),
      // OpenAI: billing codes come with 429.
      ("openai", 401, error(#""type":"invalid_request_error","code":"invalid_api_key""#), .invalidKey),
      ("openai", 429, error(#""type":"insufficient_quota","code":"credit_balance_exhausted""#), .noBalance),
      ("openai", 429, error(#""type":"insufficient_quota","code":"project_spend_limit_exceeded""#), .noBalance),
      ("openai", 429, error(#""type":"rate_limit_error","code":"slow_down""#), .rateLimited),
      ("openai", 404, error(#""type":"invalid_request_error","code":"model_not_found""#), .noModel),
      ("openai", 403, error(#""type":"request_forbidden","code":"unsupported_country_region_territory""#), .forbidden),
      ("openai", 500, error(#""type":"server_error""#), .serverError),
      // 阿里云百炼: arrears come as 400, the free tier as 403.
      ("dashscope", 401, error(#""type":"invalid_request_error","code":"invalid_api_key""#), .invalidKey),
      ("dashscope", 401, #"{"code":"InvalidApiKey","message":"Invalid API-key provided."}"#, .invalidKey),
      ("dashscope", 400, error(#""type":"Arrearage","code":"Arrearage""#), .noBalance),
      ("dashscope", 403, #"{"code":"AllocationQuota.FreeTierOnly","message":"The free tier of the model has been exhausted."}"#, .noBalance),
      ("dashscope", 429, error(#""type":"insufficient_quota","code":"insufficient_quota""#), .noBalance),
      ("dashscope", 429, #"{"code":"Throttling.AllocationQuota","message":"Allocated quota exceeded"}"#, .noBalance),
      ("dashscope", 429, #"{"code":"Throttling.RateQuota","message":"Requests rate limit exceeded"}"#, .rateLimited),
      ("dashscope", 404, error(#""type":"invalid_request_error","code":"model_not_found""#), .noModel),
      ("dashscope", 403, error(#""type":"AccessDenied","code":"AccessDenied""#), .forbidden),
      // 火山方舟: arrears as 403, usage limits and free trials as 429, overload is not the person's rate.
      ("volc_ark", 401, error(#""type":"Unauthorized","code":"AuthenticationError""#), .invalidKey),
      ("volc_ark", 401, error(#""type":"Unauthorized","code":"InvalidAccountStatus""#), .forbidden),
      ("volc_ark", 403, error(#""type":"Forbidden","code":"AccountOverdueError""#), .noBalance),
      ("volc_ark", 429, error(#""type":"TooManyRequests","code":"SetLimitExceeded""#), .noBalance),
      ("volc_ark", 429, error(#""type":"TooManyRequests","code":"QuotaExceeded""#), .noBalance),
      ("volc_ark", 429, error(#""type":"TooManyRequests","code":"AccountQuotaExceeded""#), .noBalance),
      ("volc_ark", 429, error(#""type":"TooManyRequests","code":"RateLimitExceeded.EndpointRPMExceeded""#), .rateLimited),
      ("volc_ark", 429, error(#""type":"TooManyRequests","code":"ServerOverloaded""#), .serverError),
      ("volc_ark", 404, error(#""type":"NotFound","code":"ModelNotOpen""#), .noModel),
      ("volc_ark", 404, error(#""type":"NotFound","code":"InvalidEndpointOrModel.NotFound""#), .noModel),
      ("volc_ark", 404, error(#""type":"NotFound","code":"PathNotFound""#), .other(404)),
      ("volc_ark", 403, error(#""type":"Forbidden","code":"AccessDenied""#), .forbidden),
      // Gemini wraps the error in a list and puts the number in `code`.
      ("gemini", 429, #"[{"error":{"code":429,"message":"Resource has been exhausted","status":"RESOURCE_EXHAUSTED"}}]"#, .rateLimited),
      ("gemini", 403, #"[{"error":{"code":403,"message":"Your project has been denied access","status":"PERMISSION_DENIED"}}]"#, .forbidden),
      ("gemini", 404, #"[{"error":{"code":404,"message":"models/x is not found","status":"NOT_FOUND"}}]"#, .noModel),
      ("gemini", 402, error(#""code":"payment_required""#), .noBalance),
      ("gemini", 429, error(#""code":"quota_exceeded""#), .noBalance),
      // OpenRouter
      ("openrouter", 401, error(#""code":401"#), .invalidKey),
      ("openrouter", 402, error(#""code":402"#), .noBalance),
      ("openrouter", 403, error(#""code":403,"metadata":{"error_type":"content_policy_violation"}"#), .forbidden),
      ("openrouter", 429, error(#""code":429"#), .rateLimited),
      ("openrouter", 502, error(#""code":502"#), .serverError),
      ("openrouter", 503, error(#""code":503,"metadata":{"error_type":"provider_overloaded"}"#), .serverError),
      // A wrong address answers with a web page.
      ("custom", 404, "<html><body>Not Found</body></html>", .other(404)),
      ("custom", 405, "", .other(405)),
    ]
    for (service, status, body, expected) in cases {
      let got = PolishFailure.http(status, body: Data(body.utf8))
      precondition(got == expected, "\(service) \(status) \(body): \(got)")
    }
    let transport: [(Error, PolishFailure)] = [
      (URLError(.notConnectedToInternet), .offline), (URLError(.dataNotAllowed), .offline),
      (URLError(.cannotFindHost), .cannotConnect), (URLError(.cannotConnectToHost), .cannotConnect),
      (URLError(.secureConnectionFailed), .cannotConnect), (URLError(.serverCertificateUntrusted), .cannotConnect),
      (URLError(.timedOut), .timeout), (URLError(.networkConnectionLost), .other(nil)),
      (NSError(domain: "x", code: 1), .other(nil)),
    ]
    for (error, expected) in transport {
      precondition(PolishFailure.transport(error) == expected, "\(error): \(PolishFailure.transport(error))")
    }
    // Every line, with every service's name, fits one row of the notice pill, and nothing the
    // service sent can reach it.
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      for line in PolishFailure.everyLine {
        precondition(PolishFailure.width(line) <= HUDMetrics.maxPillWidth - 24, "Too wide: \(line) \(PolishFailure.width(line))")
        precondition(!line.contains("sk-") && !line.contains("http") && !line.contains("Secret"), line)
        precondition(line.hasSuffix(L("，已填入原文", " Original text inserted.")), line)
        // No space between Chinese words, nor doubled.
        precondition(!line.contains("  ") && line.range(of: #"\p{Han} \p{Han}"#, options: .regularExpression) == nil, line)
      }
    }
    L10n.shared.apply(preference: .system)
    precondition(PolishFailure.rateLimited.line(service: "Apple 智能") == L("Apple 智能请求过于频繁，已填入原文",
                                                                            "Too many requests to Apple 智能. Original text inserted."))
    precondition(PolishFailure.noKey.line(service: "通义千问") == L("未设置通义千问 API Key，已填入原文",
                                                                 "通义千问 API key is not set. Original text inserted."))
    precondition(PolishFailure.cannotConnect.line(service: "DeepSeek") == L("无法连接 DeepSeek，已填入原文",
                                                                         "Can't connect to DeepSeek. Original text inserted."))
    precondition(PolishFailure.noBalance.line(service: "DeepSeek") == L("DeepSeek 账户余额或额度不足，已填入原文",
                                                                         "Insufficient DeepSeek balance or quota. Original text inserted."))
  }

  static func verifyModelNames() throws {
    let defaults: [String: String] = [
      "openai polish": LLMProviderPreset.openai.defaultModel, "deepseek": LLMProviderPreset.deepseek.defaultModel,
      "dashscope polish": LLMProviderPreset.dashscope.defaultModel, "gemini": LLMProviderPreset.gemini.defaultModel,
      "volc-ark": LLMProviderPreset.volcArk.defaultModel, "openrouter": LLMProviderPreset.openrouter.defaultModel,
      "openai speech": OpenAIASRPreset.openai.defaultModel, "groq": OpenAIASRPreset.groq.defaultModel,
      "dashscope speech": OpenAIASRPreset.dashscope.defaultModel, "siliconflow": OpenAIASRPreset.siliconflow.defaultModel,
    ]
    precondition(Set(defaults.keys) == Set(modelNames.map(\.service)))
    for entry in modelNames {
      precondition(defaults[entry.service] == entry.name, "\(entry.service): the default is not the checked name")
    }
    precondition(AppSettings().llmModel == "gpt-6-luna")
    // Retired or retiring names are no longer offered.
    let offered = LLMProviderPreset.allCases.flatMap(\.recommendedModels) + OpenAIASRPreset.openai.recommendedModels
    for gone in ["deepseek-chat", "qwen-turbo", "qwen-flash", "qwen-plus", "gpt-4.1-mini", "gpt-4.1-nano", "gpt-4o-mini",
                 "gemini-2.5-flash-lite", "gemini-2.5-flash", "doubao-seed-1-6-flash", "doubao-1-5-lite-32k-250115",
                 "whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe"] {
      precondition(!offered.contains { $0 == gone || $0.hasSuffix("/" + gone) }, gone)
    }

    // The request body for each service's defaults: thinking off where the service documents how,
    // no temperature for OpenAI's reasoning models, and nothing extra for a name typed in.
    let chat = ServiceEndpoint("https://example.test/v1/chat/completions")!
    func body(_ provider: LLMProviderPreset, _ model: String) throws -> (body: [String: Any], timeout: TimeInterval) {
      var s = AppSettings()
      s.llmProvider = provider
      let request = AIPolishService.completionRequest(endpoint: chat, settings: s, model: model, systemPrompt: "s", text: "t", apiKey: "")!
      return (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any], request.timeoutInterval)
    }
    func extra(_ b: [String: Any]) -> String {
      let fields = b.filter { !["model", "messages", "temperature"].contains($0.key) }
      let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
      return String(decoding: data, as: UTF8.self)
    }
    let expected: [(LLMProviderPreset, String, temperature: Bool, extra: String)] = [
      (.openai, "gpt-6-luna", false, #"{"reasoning_effort":"none"}"#),
      (.deepseek, "deepseek-flash", true, #"{"thinking":{"type":"disabled"}}"#),
      // A saved name from before: no longer documented, served by deepseek-flash.
      (.deepseek, "deepseek-chat", true, #"{"thinking":{"type":"disabled"}}"#),
      (.dashscope, "qwen3.8-flash", true, #"{"enable_thinking":false}"#),
      (.gemini, "gemini-3.5-flash-lite", true, "{}"),
      (.volcArk, "doubao-seed-2-0-mini-260428", true, #"{"thinking":{"type":"disabled"}}"#),
      (.openrouter, "google/gemini-3.5-flash-lite", true, "{}"),
      (.openrouter, "openai/gpt-6-luna", false, #"{"reasoning":{"effort":"none"}}"#),
      (.openrouter, "deepseek/deepseek-v4.1-flash", true, #"{"reasoning":{"effort":"none"}}"#),
      // Typed in under another service: nothing it could reject.
      (.custom, "gpt-6-luna", false, "{}"),
      (.custom, "deepseek-flash", true, "{}"),
      (.custom, "qwen3.8-flash", true, "{}"),
      (.openai, "gpt-6-luna-pro", false, "{}"),
    ]
    for (provider, model, temperature, fields) in expected {
      let (b, _) = try body(provider, model)
      precondition((b["temperature"] != nil) == temperature, "\(provider) \(model): temperature")
      precondition(extra(b) == fields, "\(provider) \(model): \(extra(b))")
    }
    for preset in LLMProviderPreset.allCases where ![.asrBuiltIn, .appleIntelligence, .ollama, .custom].contains(preset) {
      for model in preset.recommendedModels {
        precondition(expected.contains { $0.0 == preset && $0.1 == model }, "\(preset) \(model) has no expected body")
      }
    }
    // With thinking off a default waits as long as any quick model; the same name thinking waits longer.
    for (provider, model) in [(LLMProviderPreset.openai, "gpt-6-luna"), (.deepseek, "deepseek-flash")] {
      let off = try body(provider, model).timeout, custom = try body(.custom, model).timeout
      precondition(off < custom, "\(provider) \(model): timeout \(off) vs \(custom)")
    }

    // GPT-Transcribe takes its language hint as a list and rejects the single field.
    var speech = AppSettings()
    speech.asrProvider = .openAICompatible
    speech.openAIASRPreset = .openai
    speech.openAIASRLanguage = "zh"
    for (model, field) in [("gpt-transcribe", "languages[]"), ("whisper-1", "language")] {
      let batch = OpenAICompatibleASRSession(settings: speech, credential: { _ in "mock" })
      let text = String(decoding: batch.buildMultipartBody(wavData: Data([0, 1]), model: model, boundary: "B"), as: UTF8.self)
      precondition(text.contains("name=\"\(field)\"\r\n\r\nzh\r\n"), model)
      precondition(text.components(separatedBy: "name=\"language").count == 2, "\(model): both language fields")
      precondition(text.contains("name=\"response_format\"\r\n\r\n\(model == "whisper-1" ? "verbose_json" : "json")\r\n"))
    }
  }

  /// Requests reach the service in a form it accepts, local network services included.
  static func verifyAuditFixes() async throws {
    // Reasoning models reject a custom temperature on any service that relays them. Every other
    // model gets the one fixed temperature, whatever an earlier version saved in the settings or
    // in a polish mode's profile.
    precondition(AIPolishService.temperature == 0.2)
    let chat = ServiceEndpoint("https://example.test/v1/chat/completions")!
    let saved = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"llmTemperature":0.9,"polishMode":"smart","llmProvider":"deepseek","polishModeProfiles":{"light":{"llmProvider":"openrouter","llmTemperature":1.5}}}"#.utf8))
    for (provider, model, sendsTemperature) in [(LLMProviderPreset.custom, "gpt-5-mini", false), (.openrouter, "openai/o4-mini", false),
                                                (.openrouter, "openai/gpt-5", false), (.openai, "o3", false),
                                                (.openrouter, "anthropic/claude-sonnet-4", true), (.deepseek, "deepseek-chat", true)] {
      var s = saved
      if provider == .openrouter { s.switchPolishMode(to: .light) }
      precondition(s.llmProvider == (provider == .openrouter ? .openrouter : .deepseek))
      s.llmProvider = provider
      let request = AIPolishService.completionRequest(endpoint: chat, settings: s, model: model, systemPrompt: "s", text: "t", apiKey: "")!
      let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
      precondition((body["temperature"] as? Double) == (sendsTemperature ? 0.2 : nil), "\(provider) \(model)")
    }

    // Plain http and ws reach this Mac and the local network, never the internet. The local network
    // is still another device: it is not shown as this Mac, and no proxy carries the request.
    for address in ["http://192.168.1.20:11434/v1", "http://10.0.0.2/v1", "http://172.20.1.1/v1", "http://169.254.3.4/v1",
                    "http://mini.local:8000/v1", "http://[fd12::1]:8000/v1"] {
      let lan = ServiceEndpoint(address)
      precondition(lan?.isLocalNetwork == true && lan?.isLoopback == false, address)
      precondition(ServiceTransport.ephemeralConfiguration(for: lan!).connectionProxyDictionary?.isEmpty == true)
    }
    precondition(ServiceEndpoint("ws://192.168.1.20:9000/asr", webSocket: true)?.isLocalNetwork == true)
    for address in ["http://8.8.8.8/v1", "http://172.32.0.1/v1", "http://example.test/v1", "http://local/v1", "http://[2001:db8::1]/v1"] {
      precondition(ServiceEndpoint(address) == nil, address)
    }
    precondition(ServiceEndpoint("https://example.test/v1")?.isLocalNetwork == false)
    var lanPolish = AppSettings()
    lanPolish.llmProvider = .ollama
    lanPolish.llmBaseURL = "http://192.168.1.20:11434/v1"
    lanPolish.polishMode = .light
    precondition(!lanPolish.isLocalPolish && lanPolish.transcriptDestination.contains("192.168.1.20"))

    // An empty final from Doubao keeps the text already recognized; a silent session stays empty.
    let doubao = DoubaoASRSession(settings: AppSettings(), credential: { _ in "" })
    doubao.parseResponseJSON(Data(#"{"result":{"text":"二 D"}}"#.utf8), isLastPacket: false)
    doubao.parseResponseJSON(Data(#"{"result":{"text":""},"audio_info":{"duration":900}}"#.utf8), isLastPacket: true)
    let kept = try await doubao.waitForFinal()
    precondition(kept.text == "二 D" && kept.serverAudioDurationMs == 900)

    // A dropped connection or busy gateway gets exactly one more try; other errors none.
    let gate = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: gate, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: gate) }
    let server = Process()
    let out = Pipe()
    let control = Pipe()
    server.standardInput = control
    server.standardOutput = out
    server.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    server.arguments = ["python3", "-I", "-u", "Tests/VoiceServer.py", gate.path]
    try server.run()
    defer {
      control.fileHandleForWriting.closeFile()
      server.waitUntilExit()
      precondition(server.terminationStatus == 0)
    }
    let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    for (fixture, text, attempts) in [("drop-once", "2D", 2), ("busy-once", "2D", 2), ("denied", nil, 1)] {
      var s = AppSettings()
      s.asrProvider = .openAICompatible
      s.openAIASRPreset = .custom
      s.openAIASRBaseURL = "http://127.0.0.1:\(port)/batch/\(fixture)"
      s.openAIASRModel = "fixture"
      let batch = OpenAICompatibleASRSession(settings: s, credential: { _ in "" })
      try await batch.start()
      let result = try? await batch.finish(finalChunk: Data(repeating: 0, count: 3200))
      let count = try String(contentsOf: gate.appendingPathComponent("\(fixture).count"), encoding: .utf8)
      precondition(result?.text == text && count == "\(attempts)", fixture)
    }
  }

  /// One catalog lists every engine and polish service, and each entry maps to exactly one setting.
  static func verifyCatalog() {
    for choice in ServiceChoice.engines {
      var s = AppSettings()
      s.chooseEngine(choice.id)
      precondition(s.engineChoice == choice, choice.id)
      precondition((choice.group == .cloud) == (s.speechPrice != nil && choice.billingURL != nil), choice.id)
      precondition(choice.group != .local || (choice.priceLabel == L("免费", "Free") && s.usesLocalRecognition))
    }
    for choice in ServiceChoice.polishServices {
      var s = AppSettings()
      s.choosePolishService(choice.id)
      precondition(s.polishServiceChoice == choice, choice.id)
    }
    // 获取密钥: every cloud service that takes a key names the https page that hands out its keys,
    // and a provider names the same page wherever it asks for its key. Local engines, custom
    // services and services that need no key name none.
    for choice in ServiceChoice.engines + ServiceChoice.polishServices {
      if choice.group == .cloud && choice.fields.contains(.apiKey) {
        precondition(choice.keyPageURL?.scheme == "https" && choice.keyPageURL?.host != nil, choice.id)
      } else {
        precondition(choice.keyPageURL == nil, choice.id)
      }
    }
    precondition(ServiceChoice.engine("dashscope")?.keyPageURL == ServiceChoice.polishService("dashscope")?.keyPageURL)
    precondition(ServiceChoice.engine("openai")?.keyPageURL == ServiceChoice.polishService("openai")?.keyPageURL)
    for kind in ASRProviderKind.allCases {
      for preset in OpenAIASRPreset.allCases {
        var s = AppSettings()
        s.asrProvider = kind
        s.openAIASRPreset = preset
        precondition(ServiceChoice.engine(s.engineChoice.id) != nil)
      }
    }
    for provider in LLMProviderPreset.allCases {
      for auth in OpenAIAuthMode.allCases {
        var s = AppSettings()
        s.llmProvider = provider
        s.openAIAuthMode = auth
        _ = s.polishServiceChoice
      }
    }
    // The main menu offers at most two local engines: Apple speech and the recommended model.
    let mainLocal = ServiceChoice.engines.filter { $0.group == .local && !$0.isAdvanced }
    precondition(mainLocal.map(\.id) == ["apple", ServiceChoice.recommendedModelID] && mainLocal[1].isRecommended)
    precondition(ServiceChoice.engines.filter(\.isAdvanced).count == QwenModelOption.catalog.count - 1)
    // History rows and the overlay call Apple's speech what the engine menu does.
    var apple = AppSettings()
    apple.chooseEngine("apple")
    let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      precondition(apple.activeASRDisplayName == apple.engineChoice.name, apple.activeASRDisplayName)
    }
    L10n.shared.apply(preference: saved)
    precondition(ServiceChoice.polishService("chatgpt")?.zh == "使用 ChatGPT 继续"
                 && ServiceChoice.polishService("chatgpt")?.en == "Continue with ChatGPT")
    precondition(ServiceChoice.engine("doubao")?.priceLabel == L("约 ¥0.017/分钟", "~¥0.017/min"))
    precondition(ServiceChoice.engine("custom")?.priceLabel == "" && ServiceChoice.engine("siliconflow")?.priceLabel == L("免费", "Free"))
    // Groq and OpenAI are priced by model, and a model without a known price has none.
    func price(_ id: String, _ model: String) -> ServiceChoice.Price? { ServiceChoice.engine(id)!.price(model: model) }
    let usd = ServiceChoice.Price.Currency.usd
    precondition(price("groq", "whisper-large-v3") == ServiceChoice.Price(perMinute: 0.111 / 60, currency: usd))
    precondition(price("groq", " whisper-large-v3-turbo ") == ServiceChoice.Price(perMinute: 0.04 / 60, currency: usd))
    precondition(price("openai", "gpt-4o-transcribe") == ServiceChoice.Price(perMinute: 0.006, currency: usd))
    precondition(price("openai", "gpt-4o-mini-transcribe") == ServiceChoice.Price(perMinute: 0.003, currency: usd))
    precondition(price("openai", "whisper-1") == nil && price("groq", "") == nil && price("groq", "distil-whisper") == nil)
    // The other services keep one price whatever the model.
    precondition(price("doubao", "any") == ServiceChoice.engine("doubao")!.price && price("doubao", "any") != nil)
    precondition(price("siliconflow", "TeleAI/TeleSpeechASR")?.perMinute == 0)
    // 阿里云百炼 is priced by model (V2-W6-3, V2-W19-1): qwen3-asr-flash 0.00022 CNY/s, Paraformer
    // realtime v2 0.00024 CNY/s, Fun-ASR realtime 0.00033 CNY/s. A model it doesn't list has none.
    let cny = ServiceChoice.Price.Currency.cny
    precondition(price("dashscope", "qwen3-asr-flash") == ServiceChoice.Price(perMinute: 0.792 / 60, currency: cny))
    precondition(price("dashscope", "paraformer-realtime-v2") == ServiceChoice.Price(perMinute: 0.864 / 60, currency: cny))
    precondition(price("dashscope", "fun-asr-realtime") == ServiceChoice.Price(perMinute: 0.00033 * 60, currency: cny))
    precondition(price("dashscope", "x") == nil && ServiceChoice.engine("dashscope")?.price == nil)
    precondition(price("apple", "") == nil && price("custom", "whisper-1") == nil)
    var switching = AppSettings()
    switching.chooseEngine("groq")
    switching.openAIASRBaseURL = "https://proxy.example.test/v1"
    switching.chooseEngine("doubao")
    switching.chooseEngine("custom")
    switching.chooseEngine("groq")
    precondition(switching.openAIASRBaseURL == "https://proxy.example.test/v1" && switching.asrProvider == .openAICompatible)
  }

  /// V2-W19-1: 阿里云百炼 is one engine. Its model decides how it connects: the realtime models stream
  /// over its WebSocket, qwen3-asr-flash is uploaded through its compatible path when you stop. Every
  /// model reads the same key, follows the same address, says where audio goes the same way and shows
  /// its own price. What 2.0.0 saved for 百炼 Qwen3-ASR still works and crashes nothing.
  @MainActor static func verifyDashScope() async throws {
    let bailian = ServiceChoice.engines.filter { $0.zh.contains("百炼") || $0.id.hasPrefix("dashscope") }
    precondition(bailian.map(\.id) == ["dashscope"] && bailian[0].fields == [.apiKey, .model] && bailian[0].group == .cloud)
    precondition(DashScopeModel.all.first == AppSettings().dashscopeASRModel)

    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: root, imePIDProvider: { nil }),
                                     testStore: SettingsStore(base: root))
    let keychain = KeychainStore.testRead
    let language = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    defer {
      KeychainStore.testRead = keychain
      L10n.shared.apply(preference: language)
    }
    let cny = ServiceChoice.Price.Currency.cny
    let perSecond = ["paraformer-realtime-v2": 0.00024, "fun-asr-realtime": 0.00033, "qwen3-asr-flash": 0.00022]
    let perMinute = ["paraformer-realtime-v2": "0.014", "fun-asr-realtime": "0.02", "qwen3-asr-flash": "0.013"]
    precondition(Set(perSecond.keys) == Set(DashScopeModel.all) && DashScopeModel.all.count == 3)
    for model in DashScopeModel.all {
      // Chosen from the menu after another compatible service, the last 百炼 model comes back.
      var s = AppSettings()
      s.chooseEngine("groq")
      s.dashscopeASRModel = model
      s.chooseEngine("dashscope")
      let live = model != "qwen3-asr-flash"
      precondition(DashScopeModel.streams(model) == live && s.engineChoice.id == "dashscope" && s.usesDashScope, model)
      precondition(s.asrProvider == (live ? .dashscopeRealtime : .openAICompatible) && s.asrProvider.isStreaming == live, model)
      precondition(live || (s.openAIASRPreset == .dashscope && s.openAIASRModel == model), model)
      precondition(s.speechModel == model && s.dashscopeASRModel == model, model)
      // Both connections read the realtime models' key: on 百炼's own address, the one 2.0.0 saved.
      precondition(s.requiredSpeechAccounts == [s.dashscopeAccount] && s.dashscopeAccount == .dashscopeApiKey, model)
      var asked: [KeychainAccount] = []
      KeychainStore.testRead = { asked.append($0); return .value("w19-key") }
      let session = owner.makeASRSession(for: s)
      precondition(live ? session is DashScopeRealtimeASRSession : session is OpenAICompatibleASRSession, model)
      precondition(asked == [.dashscopeApiKey], "\(model) read \(asked)")
      // The price follows the model, on the page's usage line too.
      precondition(s.speechPrice == ServiceChoice.Price(perMinute: perSecond[model]! * 60, currency: cny), model)
      for language in [AppLanguage.zhHans, .en] {
        L10n.shared.apply(preference: language)
        let label = L("约 ¥\(perMinute[model]!)/分钟", "~¥\(perMinute[model]!)/min")
        precondition(s.speechPrice?.label == label, "\(model): \(s.speechPrice?.label ?? "none")")
        precondition(DictationUsage.speech(s.engineChoice, model: s.speechModel, ms: 0).hasSuffix(label), model)
        // Audio goes to 阿里云百炼 at dashscope.aliyuncs.com, which history and the overlay name as the menu does.
        precondition(DestinationLine.audio(s.audioDestinationDisplay)
          == L("音频会发送到阿里云百炼（dashscope.aliyuncs.com）。", "Audio is sent to Alibaba DashScope (dashscope.aliyuncs.com)."), model)
        precondition(s.activeASRDisplayName == s.engineChoice.name, model)
      }
      let host = live ? s.dashscopeService?.url.host : ServiceEndpoint(s.effectiveOpenAIASRBaseURL)?.url.host
      precondition(host == "dashscope.aliyuncs.com", model)
    }

    // One 服务地址 sets the region for every model: qwen3-asr-flash goes to the compatible path on
    // the same host and port, a proxy's path prefix kept, and an address saved for 2.0.0's separate
    // entry is ignored. The key stays scoped to that address, so a key for Beijing never reaches another host.
    for (address, compatible) in [
      (AppSettings.defaultDashscopeEndpoint, OpenAIASRPreset.dashscope.defaultBaseURL),
      ("wss://dashscope-intl.aliyuncs.com/api-ws/v1/inference", "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"),
      ("wss://proxy.example.test:8443/bailian/api-ws/v1/inference/", "https://proxy.example.test:8443/bailian/compatible-mode/v1"),
      ("ws://192.168.1.20:8080/api-ws/v1/inference", "http://192.168.1.20:8080/compatible-mode/v1"),
      ("https://not-a-socket.example.test/v1", ""),
    ] {
      var live = AppSettings()
      live.dictationEnabled = true
      live.dashscopeASREndpoint = address
      live.chooseDashScopeModel("fun-asr-realtime")
      var upload = live
      upload.openAIASRProviderBaseURLs["dashscope"] = "https://elsewhere.example.test/v1"
      upload.chooseDashScopeModel("qwen3-asr-flash")
      precondition(upload.effectiveOpenAIASRBaseURL == compatible, "\(address): \(upload.effectiveOpenAIASRBaseURL)")
      precondition(upload.compatibleASRAccount == live.dashscopeAccount && upload.requiredSpeechAccounts == live.requiredSpeechAccounts)
      precondition((live.dashscopeAccount == .dashscopeApiKey) == (address == AppSettings.defaultDashscopeEndpoint), address)
      precondition(upload.audioDestinationDisplay == live.audioDestinationDisplay && upload.usesLocalRecognition == live.usesLocalRecognition)
      // A 服务地址 being typed in 高级 still applies after switching between the two kinds of model.
      for s in [live, upload] { precondition(ProviderEndpoint.dashscope.accepts(s, original: address), address) }
    }

    // End to end against a local 百炼 stand-in: one address and key serve both connections.
    let gate = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: gate, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: gate) }
    let server = Process()
    let out = Pipe()
    let control = Pipe()
    server.standardInput = control
    server.standardOutput = out
    server.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    server.arguments = ["python3", "-I", "-u", "Tests/VoiceServer.py", gate.path]
    try server.run()
    defer {
      control.fileHandleForWriting.closeFile()
      server.waitUntilExit()
      precondition(server.terminationStatus == 0)
    }
    let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    for model in DashScopeModel.all {
      var s = AppSettings()
      s.dashscopeASREndpoint = "ws://127.0.0.1:\(port)/dashscope/3200"
      s.chooseDashScopeModel(model)
      let account = s.dashscopeAccount
      precondition(account != .dashscopeApiKey && account != .invalid)
      // VoiceServer.py checks the uploaded request's key and model.
      KeychainStore.testRead = { $0 == account ? .value("w19-key") : .notFound }
      let session = owner.makeASRSession(for: s)
      try await session.start()
      let result = try await session.finish(finalChunk: Data(repeating: 0, count: 3200))
      precondition(result.text == "2D" && result.serverAudioDurationMs == 1200, model)
    }

    // What 2.0.0 saved for 百炼 Qwen3-ASR reads as 阿里云百炼 with qwen3-asr-flash, keeps dictation
    // on and keeps its key. The old menu ID chooses nothing, and its old minutes count for nothing.
    let saved = #"{"dictationEnabled":true,"asrProvider":"openai_compatible","openAIASRPreset":"dashscope","openAIASRModel":"qwen3-asr-flash","openAIASRBaseURL":"https://dashscope.aliyuncs.com/compatible-mode/v1"}"#
    let old = try JSONDecoder().decode(AppSettings.self, from: Data(saved.utf8))
    precondition(old.dictationEnabled && old.engineChoice.id == "dashscope" && old.speechModel == "qwen3-asr-flash")
    precondition(old.compatibleASRAccount == .dashscopeApiKey && owner.makeASRSession(for: old) is OpenAICompatibleASRSession)
    var unchanged = old
    unchanged.chooseEngine("dashscope-qwen")
    precondition(unchanged == old && ServiceChoice.engine("dashscope-qwen") == nil)
    let month = UsageStats.Month(speechMs: ["dashscope-qwen": 60_000, "dashscope": 60_000])
    precondition(UsageStats.estimate(month, models: ["dashscope-qwen": "qwen3-asr-flash", "dashscope": "qwen3-asr-flash"])
      == [cny: 0.00022 * 60])
    // A hand-edited realtime connection with qwen3-asr-flash still makes a session (百炼 then reports
    // the model it refuses), and choosing 百炼 from the menu routes the model properly.
    var stray = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"asrProvider":"dashscope_realtime","dashscopeASRModel":"qwen3-asr-flash"}"#.utf8))
    precondition(stray.engineChoice.id == "dashscope" && owner.makeASRSession(for: stray) is DashScopeRealtimeASRSession)
    stray.chooseEngine("dashscope")
    precondition(stray.asrProvider == .openAICompatible && stray.speechModel == "qwen3-asr-flash")
  }

  @MainActor static func verifyReadiness() {
    typealias R = DictationReadiness
    // New and unreadable settings start on a local engine, never on a service that needs a key.
    let blank = try! JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
    for fresh in [AppSettings(), blank] {
      precondition(fresh.asrProvider == AppSettings.defaultEngine && fresh.asrProvider.isLocal)
    }
    precondition(AppSettings.defaultEngine == (ASRProviderKind.supportsMLX ? .qwenMLX : .appleSpeech))
    // 1.x started everyone on Doubao. Only someone who never set it up moves to the local engine, and only once.
    for (enabled, key) in [(false, false), (true, false), (false, true)] {
      var old = try! JSONDecoder().decode(AppSettings.self, from: Data(#"{"asrProvider":"doubao"}"#.utf8))
      precondition(old.settingsVersion == 1)
      old.dictationEnabled = enabled
      old.upgradeFrom1x(hasKey: { _ in key })
      precondition(old.settingsVersion == 2 && old.asrProvider == (enabled || key ? .doubao : AppSettings.defaultEngine))
    }
    var chosen = AppSettings()
    chosen.asrProvider = .doubao
    var reread = try! JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(chosen))
    reread.upgradeFrom1x(hasKey: { _ in false })
    precondition(reread.settingsVersion == 2 && reread.asrProvider == .doubao)
    // A model that is no longer offered reads as the recommended one; an offered one is kept.
    for (stored, read) in [("someone/removed-model", ServiceChoice.recommendedModelID),
                           ("mlx-community/Qwen3-ASR-0.6B-4bit", "mlx-community/Qwen3-ASR-0.6B-4bit")] {
      let json = Data(#"{"qwenModelID":"\#(stored)"}"#.utf8)
      precondition(try! JSONDecoder().decode(AppSettings.self, from: json).qwenModelID == read)
    }

    // Apple's speech covers only a missing local model, and only when it is ready itself.
    var qwen = AppSettings()
    qwen.asrProvider = .qwenMLX
    qwen.qwenModelID = ServiceChoice.recommendedModelID
    for model in [true, false] {
      for apple in [true, false] {
        let engine = qwen.effectiveEngine(modelReady: { $0 == qwen.qwenModelID && model },
                                          appleReady: { $0 == qwen.appleSpeechLocale && apple })
        precondition(engine == (!model && apple ? .appleSpeech : .qwenMLX))
      }
    }
    // While Apple stands in, words show as they're heard, though the chosen engine doesn't stream:
    // the live text row follows the engine that runs, as the session does.
    precondition(!qwen.asrProvider.isStreaming
      && qwen.effectiveEngine(modelReady: { _ in false }, appleReady: { _ in true }).isStreaming)
    for kind in ASRProviderKind.allCases where kind != .qwenMLX {
      var other = qwen
      other.asrProvider = kind
      precondition(other.effectiveEngine(modelReady: { _ in false }, appleReady: { _ in true }) == kind)
    }

    func check(_ s: AppSettings, engine: ASRProviderKind? = nil, local: R.Local = .init(),
               keys: [KeychainAccount] = [], signedIn: Bool = false) -> R {
      R.evaluate(s, engine: engine ?? s.asrProvider, local: local, hasKey: keys.contains, signedIn: signedIn)
    }
    let size = QwenModelOption.option(for: ServiceChoice.recommendedModelID)!.estimatedSize
    precondition(check(qwen, local: .init(installed: false)) == .needsDownload(size: size) && size.contains("1.7 GB"))
    precondition(check(qwen, local: .init(installed: false, progress: 0.425)) == .downloading(percent: 42))
    precondition(check(qwen) == .ready && check(qwen, engine: .appleSpeech) == .ready)
    var apple = AppSettings()
    apple.asrProvider = .appleSpeech
    precondition(check(apple, local: .init(supported: false, installed: false)) == .unsupported)
    precondition(check(apple, local: .init(installed: false)) == .needsDownload(size: nil))
    precondition(check(apple, local: .init(installed: false, progress: 1)) == .downloading(percent: 100))

    // A cloud service without its key is not ready.
    var doubao = AppSettings()
    doubao.asrProvider = .doubao
    let apiKey = doubao.doubaoAccount(.doubaoApiKey)
    precondition(check(doubao) == .needsKey(.recognition) && check(doubao, keys: [apiKey]) == .ready)
    doubao.doubaoAuthMode = .appAndAccessKey
    let appKey = doubao.doubaoAccount(.doubaoAppKey), accessKey = doubao.doubaoAccount(.doubaoAccessKey)
    precondition(check(doubao, keys: [appKey]) == .needsKey(.recognition) && check(doubao, keys: [appKey, accessKey]) == .ready)
    doubao.doubaoEndpoint = "http://example.com/asr"
    precondition(check(doubao, keys: [appKey, accessKey]) == .needsKey(.recognition))
    var custom = AppSettings()
    custom.asrProvider = .openAICompatible
    custom.openAIASRPreset = .custom
    custom.openAIASRBaseURL = "http://127.0.0.1:8000/v1"
    precondition(check(custom) == .ready)

    // Polish needs its own key or sign-in only while it is on; recognition problems come first.
    var polish = qwen
    polish.polishMode = .light
    polish.llmProvider = .openai
    polish.openAIAuthMode = .chatGPTOAuth
    precondition(check(polish) == .needsSignIn && check(polish, signedIn: true) == .ready)
    precondition(check(polish, local: .init(installed: false)) == .needsDownload(size: size))
    polish.openAIAuthMode = .apiKey
    precondition(check(polish, signedIn: true) == .needsKey(.polish) && check(polish, keys: [polish.polishAccount]) == .ready)
    polish.llmProvider = .ollama
    precondition(check(polish) == .ready)
    polish.llmProvider = .deepseek
    polish.polishMode = .raw
    precondition(check(polish) == .ready)

    let states: [R] = [.ready, .needsKey(.recognition), .needsKey(.polish), .needsSignIn,
                       .needsDownload(size: size), .needsDownload(size: nil), .downloading(percent: 7), .unsupported]
    precondition(Set(states.map(\.message)).count == states.count)

    // The sidebar once said 「听写已就绪」 for a service without a key. An address that cannot be
    // parsed has no key to look up, so this never reads the Keychain.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: root, imePIDProvider: { nil }),
                                     testStore: SettingsStore(base: root))
    owner.micAuthStatus = .authorized
    owner.settings.dictationEnabled = true
    owner.settings.polishMode = .raw
    owner.settings.asrProvider = .doubao
    owner.settings.doubaoEndpoint = "http://example.com/asr"
    let notice = SidebarNotice.dictation(owner)
    precondition(owner.readiness == .needsKey(.recognition))
    precondition(notice == SidebarNotice(text: owner.readiness.message, tone: .attention, page: .dictation))
    precondition(notice?.text != R.ready.message)
    owner.settings.dictationEnabled = false
    precondition(SidebarNotice.dictation(owner) == nil, "Dictation that is off is not a problem")
  }

  /// Each engine gets the longest recording it can take. What decides is what runs: the engine,
  /// and for a service that receives the whole recording, how it is sent and the model, never
  /// which entry of the menu it came from.
  private static func verifyRecordingLimits() {
    func limit(_ kind: ASRProviderKind, preset: OpenAIASRPreset = .groq, model: String? = nil) -> TimeInterval {
      var s = AppSettings()
      s.asrProvider = kind
      s.openAIASRPreset = preset
      s.openAIASRModel = model ?? preset.defaultModel
      return RecordingLimit.duration(for: s)
    }
    for kind in [ASRProviderKind.appleSpeech, .doubao, .dashscopeRealtime] { precondition(limit(kind) == 30 * 60) }
    precondition(limit(.qwenMLX) == 10 * 60)
    for preset in [OpenAIASRPreset.groq, .siliconflow, .custom] {
      precondition(limit(.openAICompatible, preset: preset) == 10 * 60, preset.rawValue)
    }
    precondition(limit(.openAICompatible, preset: .openai, model: "whisper-1") == 10 * 60)
    for model in ["gpt-transcribe", "gpt-4o-transcribe", "gpt-4o-mini-transcribe", " GPT-4o-Mini-Transcribe "] {
      precondition(limit(.openAICompatible, preset: .openai, model: model) == 5 * 60, model)
      precondition(limit(.openAICompatible, preset: .custom, model: model) == 5 * 60, "custom " + model)
    }
    precondition(limit(.openAICompatible, preset: .openai) == 5 * 60, "OpenAI's default model")
    // 百炼 sends the audio inside the request, whatever the model; Qwen3-ASR is as short elsewhere.
    precondition(limit(.openAICompatible, preset: .dashscope) == 3 * 60)
    precondition(limit(.openAICompatible, preset: .dashscope, model: "other") == 3 * 60)
    precondition(limit(.openAICompatible, preset: .custom, model: "qwen3-asr-flash") == 3 * 60)
    precondition(limit(.openAICompatible, preset: .custom, model: "whisper-large-v3") == 10 * 60)
    // 阿里云百炼 is one engine with two kinds of model, so its limit follows the model.
    var dashscope = AppSettings()
    dashscope.chooseEngine("dashscope")
    for model in DashScopeModel.all {
      dashscope.chooseDashScopeModel(model)
      precondition(dashscope.engineChoice.id == "dashscope", model)
      precondition(RecordingLimit.duration(for: dashscope) == (DashScopeModel.streams(model) ? 30 : 3) * 60, model)
    }
    for kind in ASRProviderKind.allCases {
      for preset in OpenAIASRPreset.allCases {
        let value = limit(kind, preset: preset)
        precondition(value >= 3 * 60 && value.truncatingRemainder(dividingBy: 60) == 0, "\(kind) \(preset)")
      }
    }
    // The bubble says the real limit, the silence, and counts down the last minute.
    let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    let end = Date()
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      precondition(RecordingLimit.reached(30 * 60) == L("已录满 30 分钟", "Reached the 30-minute limit"))
      precondition(RecordingLimit.reached(5 * 60) == L("已录满 5 分钟", "Reached the 5-minute limit"))
      precondition(RecordingLimit.reached(3 * 60) == L("已录满 3 分钟", "Reached the 3-minute limit"))
      precondition(RecordingLimit.silenced == L("30 秒没有声音，已停止", "Stopped after 30 seconds of silence"))
      precondition(RecordingLimit.remaining(until: end, at: end.addingTimeInterval(-61)) == nil)
      precondition(RecordingLimit.remaining(until: end, at: end.addingTimeInterval(-60)) == L("还能说 60 秒", "60 s left"))
      precondition(RecordingLimit.remaining(until: end, at: end.addingTimeInterval(-9.6)) == L("还能说 10 秒", "10 s left"))
      precondition(RecordingLimit.remaining(until: end, at: end.addingTimeInterval(-1)) == L("还能说 1 秒", "1 s left"))
      precondition(RecordingLimit.remaining(until: end, at: end) == nil)
    }
    L10n.shared.apply(preference: saved)
    // A long recording waits longer for its reply and for the whole upload: ten minutes, six.
    let short = OpenAICompatibleASRSession.timeouts(pcmBytes: 0)
    precondition(short.reply == 30 && short.total == 60)
    let tenMinutes = OpenAICompatibleASRSession.timeouts(pcmBytes: 600 * 32_000)
    precondition(tenMinutes.reply == 90 && tenMinutes.total == 360)
  }

  @MainActor static func verifyCloudConsent() async throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: root) }
    let store = SettingsStore(base: root)
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: root, imePIDProvider: { nil }), testStore: store)
    owner.settings.dictationEnabled = true
    owner.settings.asrProvider = .appleSpeech
    owner.settings.polishMode = .smart
    owner.settings.llmProvider = .deepseek
    owner.settings.llmBaseURL = "https://a.example.test/v1"
    owner.settings.allowCloudVocabulary = true
    owner.settings.personalTerms = ["测试词Example"]

    // 03. A menu action names the saved profile, even with local ASR and polish off.
    // Switching its destination while the menu is open invalidates the action.
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      var settings = owner.settings
      settings.switchPolishMode(to: .raw)
      settings.llmBaseURL = "https://b.example.test/v1"
      let choice = PolishChoice(mode: .smart, settings: settings)
      precondition(choice.title.contains(language == .en ? "Smart Polish" : "智能整理"))
      precondition(choice.title.contains("a.example.test"))
      precondition(choice.resolve(in: settings)?.allowCloudVocabulary == false)
      settings.polishModeProfiles["smart"]?.llmBaseURL = settings.llmBaseURL
      precondition(choice.resolve(in: settings) == nil)
      settings.llmProvider = .appleIntelligence
      settings.polishMode = .light
      let local = PolishChoice(mode: .light, settings: settings)
      precondition(local.title.contains(language == .en ? "This Mac only" : "仅本机"))
      settings.dictationEnabled = false
      precondition(local.resolve(in: settings) == nil)
    }
    L10n.shared.apply(preference: .system)

    // 04. A grant to one cloud service cannot follow an endpoint edit.
    owner.updateSettings { $0.llmBaseURL += "/" }
    precondition(owner.settings.allowCloudVocabulary)
    owner.updateSettings { $0.llmBaseURL = "https://b.example.test/v1" }
    let grantLeaked = owner.settings.allowCloudVocabulary || store.loadSettings().allowCloudVocabulary
    precondition(owner.settings.vocabularyDestination.contains("b.example.test"))
    for preset in [OpenAIASRPreset.groq, .dashscope] {
      owner.updateSettings {
        $0.asrProvider = .openAICompatible
        $0.openAIASRPreset = preset
        $0.openAIASRBaseURL = "https://asr.example.test/v1"
        $0.allowCloudVocabulary = true
      }
      let captured = owner.settings
      let consent = owner.requestConsent
      let asr = OpenAICompatibleASRSession(settings: captured, consent: consent, credential: { _ in "mock" })
      try await asr.start()
      func includesTerms(_ batch: OpenAICompatibleASRSession) throws -> Bool {
        let data = preset == .dashscope
          ? try batch.buildDashScopeChatAudioBody(wavData: Data([0]), model: "mock")
          : batch.buildMultipartBody(wavData: Data([0]), model: "mock", boundary: "mock")
        return data.range(of: Data("测试词Example".utf8)) != nil
      }
      let before = try includesTerms(asr)
      owner.isRecording = true
      owner.updateSettings { $0.allowCloudVocabulary = false }
      let revoked = try includesTerms(asr)
      precondition(!consent.applying(to: captured).effectiveSystemPrompt().contains("测试词Example"))
      owner.updateSettings { $0.allowCloudVocabulary = true }
      let regranted = try includesTerms(asr)
      let fresh = try includesTerms(OpenAICompatibleASRSession(settings: owner.settings, consent: owner.requestConsent, credential: { _ in "mock" }))
      precondition(before && !revoked && !regranted && fresh)
      owner.isRecording = false
      owner.isProcessing = true
      owner.updateSettings { $0.switchPolishMode(to: .raw) }
      owner.updateSettings { $0.switchPolishMode(to: .smart) }
      precondition(consent.applying(to: captured).polishMode == .raw)
      precondition(owner.requestConsent.applying(to: owner.settings).polishMode == .smart)
      precondition(!owner.settings.allowCloudVocabulary)
      owner.isProcessing = false
    }
    owner.updateSettings { $0.asrProvider = .doubao }
    owner.updateSettings { $0.allowCloudVocabulary = true }
    let stream = DoubaoASRSession(settings: owner.settings, consent: owner.requestConsent, credential: { _ in "mock" })
    let word = Data("测试词Example".utf8)
    let initial = try stream.buildFullClientRequestFrame()
    owner.updateSettings { $0.doubaoEndpoint = "wss://asr.example.test/v1" }
    let later = try stream.buildFullClientRequestFrame()
    precondition(initial.range(of: word) != nil && later.range(of: word) == nil && !owner.settings.allowCloudVocabulary)

    // 05. A corrupt history file was copied on every launch and survived Clear History.
    let bytes = Data("invalid-private-history".utf8)
    let untouched = store.appSupportDir.appendingPathComponent("history-unreadable-note.json")
    try bytes.write(to: untouched)
    try bytes.write(to: store.historyURL)
    for _ in 0..<2 { precondition(store.loadHistory().isEmpty) }
    precondition(store.hasHistoryCopies)
    let oldCopy = store.appSupportDir.appendingPathComponent("history-unreadable-\(UUID().uuidString).json")
    try bytes.write(to: oldCopy)
    owner.clearHistory()
    let leftovers = try files.contentsOfDirectory(atPath: store.appSupportDir.path).filter {
      $0.hasPrefix("history-unreadable-") && $0 != untouched.lastPathComponent
    }
    print("Consent: shared after endpoint edit \(grantLeaked), retained corrupt files \(leftovers.count)")
    precondition(!grantLeaked && leftovers.isEmpty && !files.fileExists(atPath: store.historyURL.path))
    precondition((try? Data(contentsOf: untouched)) == bytes)
    try bytes.write(to: oldCopy)
    let record = DictationRecord(rawText: "原文 raw", finalText: "原文 raw", appName: "Test", appBundleID: "example.test",
                                 delivered: true, providerName: "Demo", polishMode: .raw, durationMs: 1)
    owner.history = [record]
    precondition(store.saveHistory(owner.history))
    owner.updateSettings { $0.persistHistoryToDisk = false }
    precondition(store.hasHistoryCopies && owner.savedHistoryCount == 1 && files.fileExists(atPath: store.historyURL.path))
    owner.deleteSavedHistory()
    precondition(!store.hasHistoryCopies && owner.history.count == 1 && !files.fileExists(atPath: store.historyURL.path))
    owner.updateSettings { $0.persistHistoryToDisk = true }
    owner.clearPolishError(for: record.id)
    precondition(store.loadHistory().isEmpty)
    try files.createDirectory(at: oldCopy, withIntermediateDirectories: false)
    owner.clearHistory()
    precondition(owner.hasHistoryCopies && owner.history.isEmpty && owner.storageError != nil)
    try files.removeItem(at: oldCopy)
    owner.clearHistory()
    precondition(!owner.hasHistoryCopies)
  }

  private static func verifyDelivery() {
    let chunks = [2, 4, 6, 8].map { Data(repeating: UInt8($0), count: $0) }
    for secure in [false, true] {
      let gate = AudioStreamGate()
      for blocked in [secure, !secure, secure] {
        let sink = Sink()
        precondition(gate.beginSession(secureInput: blocked) == !blocked)
        gate.setASR(sink)
        gate.ingestChunk(chunks[0])
        precondition(gate.markReadyAndFlush() == !blocked)
        gate.ingestChunk(chunks[1])
        let result = gate.stopAndDrainPreBuffer()
        precondition(result.queued.isEmpty && sink.chunks == (blocked ? [] : Array(chunks.prefix(2))))
      }
    }
    for limit in 0...20 {
      let gate = AudioStreamGate(limit: limit)
      for cut in 0...chunks.count {
        for start in [false, true] {
          let sink = Sink()
          gate.ingestChunk(Data([0]))
          gate.beginSession()
          chunks.prefix(cut).forEach(gate.ingestChunk)
          precondition(!gate.markReadyAndFlush())
          gate.setASR(sink)
          let bytes = chunks.prefix(cut).reduce(0) { $0 + $1.count }
          let ready = start && bytes <= limit
          if start { precondition(gate.markReadyAndFlush() == ready) }
          chunks.dropFirst(cut).forEach(gate.ingestChunk)
          let end = gate.stopAndDrainPreBuffer()
          precondition(end.wasReady == ready && sink.chunks == (ready ? chunks : []))
          let buffered = ready ? 0 : [2, 6, 12, 20].filter { $0 <= limit }.count
          precondition(end.queued == Array(chunks.prefix(buffered)) && end.overflow == (!ready && limit < 20))
          precondition(!gate.markReadyAndFlush() && gate.stopAndDrainPreBuffer().queued.isEmpty)
        }
      }
    }
  }

  private static func verifyBatchRequests() async throws {
    for preset in OpenAIASRPreset.allCases {
      var settings = AppSettings()
      settings.openAIASRPreset = preset
      settings.openAIASRBaseURL = "https://example.test/v1"
      let cancelled = OpenAICompatibleASRSession(settings: settings, credential: { _ in "mock" })
      for _ in 0..<2 {
        cancelled.cancel()
        do {
          try await cancelled.start()
          preconditionFailure("A cancelled batch session restarted")
        } catch is CancellationError {}
      }
      guard preset != .dashscope else { continue } // DashScope uses JSON.
      for count in [0, 1, 39, 40, 41] {
        settings.personalTerms = (0..<count).map { "Term\($0)" }
        for allowed in [false, true] {
          settings.allowCloudVocabulary = allowed
          for probe in [false, true] {
            let batch = OpenAICompatibleASRSession(settings: probe ? settings.connectionProbe : settings, credential: { _ in "mock" })
            let body = batch.buildMultipartBody(wavData: Data([0, 1]), model: "whisper-1", boundary: "TESTBOUNDARY")
            let text = String(decoding: body, as: UTF8.self)
            let expected = allowed && !probe && preset != .siliconflow && count > 0
            precondition(text.contains("name=\"prompt\"") == expected && text.contains("Term0") == expected)
            if expected {
              let prompt = settings.personalTerms.prefix(40).joined(separator: ", ")
              precondition(text.contains("name=\"prompt\"\r\n\r\n\(prompt)\r\n"))
            }
          }
        }
      }
    }
  }

  private static func verifyPCMLayouts() {
    let target = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    // Fixed-point samples are exactly representable in all input formats.
    let signal: [Int32] = [0, 1, -257, 1024, -2048, 1536, 51]
    let energy = signal.reduce(0.0) { $0 + Double($1 * $1) }
    let rms = (sqrt(energy / Double(signal.count)) / 32768 - 0.003) * 10
    for channels: UInt32 in [1, 2, 8, 33] {
      let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)!
      for planar in [false, true] {
        for (width, bits, high) in [(2,16,false), (3,24,false), (4,24,false), (4,24,true), (4,32,false), (4,0,false)] {
          for big in [false, true] where bits != 0 || !big {
            var flags = bits == 0 ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger
            if high { flags |= kAudioFormatFlagIsAlignedHigh }
            if bits == 0 || bits == width * 8 { flags |= kAudioFormatFlagIsPacked }
            if planar { flags |= kAudioFormatFlagIsNonInterleaved }
            if big { flags |= kAudioFormatFlagIsBigEndian }
            let stride = UInt32(width) * (planar ? 1 : channels)
            var desc = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
              mFormatFlags: flags, mBytesPerPacket: stride, mFramesPerPacket: 1, mBytesPerFrame: stride,
              mChannelsPerFrame: channels, mBitsPerChannel: UInt32(bits == 0 ? 32 : bits), mReserved: 0)
            let format = AVAudioFormat(streamDescription: &desc, channelLayout: layout)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(signal.count))!
            precondition(AudioRecorder.computeRMS(buffer: buffer) == 0)
            buffer.frameLength = buffer.frameCapacity
            let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            for audio in list { memset(audio.mData!, 0, Int(audio.mDataByteSize)) }
            // Only the last input carries speech. The meter must not dilute it across silent channels.
            let last = Int(channels) - 1
            let base = list[planar ? last : 0].mData!
            for (i, sample) in signal.enumerated() {
              let offset = i * Int(stride) + (planar ? 0 : last * width)
              let raw = bits == 0 ? (Float(sample) / 32768).bitPattern : UInt32(bitPattern: sample) << ((high ? 32 : bits) - 16)
              for byte in 0..<width {
                let value = UInt8(truncatingIfNeeded: raw >> ((big ? width - byte - 1 : byte) * 8))
                base.storeBytes(of: value, toByteOffset: offset + byte, as: UInt8.self)
              }
            }
            let measured = AudioRecorder.computeRMS(buffer: buffer)!
            precondition(abs(Double(measured) - rms) < 0.00001, "Meter mismatch \(format), \(measured)")
            let mixed = AudioRecorder.downmixToMonoFloat(buffer, targetFormat: target)!
            precondition(mixed.frameLength == buffer.frameLength)
            for (i, sample) in signal.enumerated() {
              let expected = Float(sample) / 32768 / Float(channels)
              precondition(abs(mixed.floatChannelData![0][i] - expected) < 0.000001, "Mix mismatch \(format)")
            }
          }
        }
      }
    }
  }

  private static func verifyStreamingProperties() async throws {
    func packet(_ text: String, _ id: Int?, ended: Bool, final: Bool) throws -> Data {
      var sentence: [String: Any] = ["sentence_end": ended, "text": text]
      if let id { sentence["sentence_id"] = id }
      return try JSONSerialization.data(withJSONObject: [
        "header": ["event": final ? "task-finished" : "result-generated"],
        "payload": ["output": ["sentence": sentence], "usage": ["duration": final ? 5 : 1]]
      ])
    }
    for key in [nil, 0, 3] as [Int?] {
      for (word, expected) in [("again", "Hello again"), ("2D", "Hello 2D"), (".", "Hello."), ("世界", "Hello世界")] {
        for repeats in [0, 1, 5] {
          let session = DashScopeRealtimeASRSession(settings: AppSettings(), credential: { _ in "" })
          session.handleServerJSON(try packet("Hello", 7, ended: true, final: false))
          if key != nil { session.handleServerJSON(try packet("mistake", key, ended: true, final: false)) }
          for _ in 0..<repeats {
            session.handleServerJSON(try packet("partial", key, ended: false, final: false))
          }
          session.handleServerJSON(try packet(word, key, ended: true, final: false))
          session.handleServerJSON(try packet(word, key, ended: true, final: true))
          for terminal in [false, true] {
            session.handleServerJSON(try packet("late", 19, ended: true, final: terminal))
            let result = try await session.waitForFinal()
            precondition(result.text == expected && result.serverAudioDurationMs == 5000)
          }
        }
      }
    }
    let body = Data(#"{"result":{"text":"2D"},"audio_info":{"duration":1200}}"#.utf8)
    for compressed in [false, true] {
      for sequence in [false, true] {
        let payload = compressed ? gzipCompress(body) : body
        var frame = Data([0x11, sequence ? 0x93 : 0x92, compressed ? 0x11 : 0x10, 0])
        if sequence { frame.append(Data(repeating: 0xFF, count: 4)) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        // A terminal frame can be identified from byte 2. Every shorter-than-declared
        // prefix must fail immediately, even when the Data slice has a nonzero startIndex.
        let padded = Data([0]) + frame
        for length in 2...frame.count {
          let session = DoubaoASRSession(settings: AppSettings(), credential: { _ in "" })
          session.handleServerBinaryFrame(padded[1...length])
          if length == frame.count {
            session.parseResponseJSON(Data(#"{"audio_info":{"duration":20}}"#.utf8), isLastPacket: true)
            let result = try await session.waitForFinal()
            precondition(result.text == "2D" && result.serverAudioDurationMs == 1200)
          } else {
            do {
              _ = try await session.waitForFinal(timeout: 0.1)
              preconditionFailure("Accepted truncated packet at \(length)")
            } catch let error as URLError {
              precondition(error.code == .cannotParseResponse, "Unexpected error at \(length): \(error)")
            }
          }
        }
      }
    }
  }

  // Right ⌥ and right ⌘ used to be hold-only. They follow the trigger mode now, like every shortcut.
  private static func verifyRightModifiers() throws {
    var settings = AppSettings()
    settings.triggerMode = .toggle
    for key in [HotKeySpec.rightCommandSpec, .rightOptionSpec] {
      settings.hotKey = key
      let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
      precondition(decoded.hotKeys == [key] && decoded.triggerMode == .toggle)
      var router = HotKeyRouter()
      precondition(router.register([key]) { _, _ in preconditionFailure("Modifiers never use Carbon") }.isEmpty)
      let flags = CGEventFlags(rawValue: key == .rightCommandSpec ? CGEventFlags.maskCommand.rawValue | 0x10
                                                                    : CGEventFlags.maskAlternate.rawValue | 0x40)
      precondition(router.update(flags: flags, now: 1, keyIdle: 30, source: .event).isEmpty)
      let tap = router.update(flags: [], now: 1.1, keyIdle: 30, source: .event)
      precondition(tap == [.press(key, 1), .release(key, 1.1)])
      var session = DictationShortcutSession.idle
      precondition(session.press(key, mode: decoded.triggerMode, now: 1) == .start)
      precondition(session.release(key, now: 1.1, hasText: false, cancelled: false) == .lock && session.handsFree)
    }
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

    let defaults = ["小飞鼠", "Momonga"]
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

  /// V2-D4-1: what each engine and AI 整理 gets of the text before the cursor, with and without
  /// consent, too long, empty, from secure input (nil), after the service changed, and again on a retry.
  @MainActor private static func verifyCursorContext() async throws {
    let context = "下周和青隼科技的林砚开会，"
    let long = String(repeating: "前", count: 90) + String(repeating: "后", count: 60)
    func multipart(_ s: AppSettings, model: String, context: String?, consent: DictationConsent = .init()) throws -> String {
      let asr = OpenAICompatibleASRSession(settings: s, consent: consent, context: context, credential: { _ in "mock" })
      let body = asr.buildMultipartBody(wavData: Data([0]), model: model, boundary: "B")
      let text = String(decoding: body, as: UTF8.self)
      guard let start = text.range(of: "name=\"prompt\"\r\n\r\n") else { return "" }
      return text[start.upperBound...].components(separatedBy: "\r\n")[0]
    }
    func qwenSystem(_ s: AppSettings, context: String?, consent: DictationConsent = .init()) throws -> String {
      let asr = OpenAICompatibleASRSession(settings: s, consent: consent, context: context, credential: { _ in "mock" })
      let body = try JSONSerialization.jsonObject(with: asr.buildDashScopeChatAudioBody(wavData: Data([0]), model: "qwen3-asr-flash")) as! [String: Any]
      let messages = body["messages"] as! [[String: Any]]
      guard messages.first?["role"] as? String == "system" else { return "" }
      return ((messages[0]["content"] as! [[String: Any]])[0]["text"] as? String) ?? ""
    }
    func doubaoContext(_ s: AppSettings, context: String?, consent: DictationConsent = .init()) throws -> [String: Any] {
      let frame = try DoubaoASRSession(settings: s, consent: consent, context: context, credential: { _ in "" }).buildFullClientRequestFrame()
      let payload = try JSONSerialization.jsonObject(with: frame.dropFirst(8)) as? [String: Any]
      let corpus = (payload?["request"] as? [String: Any])?["corpus"] as? [String: Any]
      guard let raw = corpus?["context"] as? String else { return [:] }
      return try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] ?? [:]
    }

    var s = AppSettings()
    s.personalTerms = ["小飞鼠"]
    s.allowCloudVocabulary = true
    s.asrProvider = .openAICompatible
    s.openAIASRPreset = .openai
    s.openAIASRBaseURL = OpenAIASRPreset.openai.defaultBaseURL
    precondition(!s.allowCursorContext && s.speechContext(context) == nil, "Off by default")
    precondition(try! multipart(s, model: "gpt-4o-mini-transcribe", context: context) == "小飞鼠")
    s.allowCursorContext = true
    // After the dictionary words; Whisper gets only the end of a long one.
    precondition(try! multipart(s, model: "gpt-4o-mini-transcribe", context: context) == "小飞鼠\n" + context)
    precondition(try! multipart(s, model: "gpt-4o-mini-transcribe", context: long) == "小飞鼠\n" + long)
    precondition(try! multipart(s, model: "whisper-1", context: long) == "小飞鼠\n" + String(long.suffix(CursorContext.whisperLimit)))
    for none in [nil, ""] as [String?] {
      precondition(try! multipart(s, model: "whisper-1", context: none) == "小飞鼠")
    }
    s.openAIASRPreset = .groq
    s.openAIASRBaseURL = OpenAIASRPreset.groq.defaultBaseURL
    precondition(try! multipart(s, model: "whisper-large-v3-turbo", context: context) == "小飞鼠\n" + context)
    // SiliconFlow ignores a prompt, and an engine on this Mac never gets it.
    s.openAIASRPreset = .siliconflow
    s.openAIASRBaseURL = OpenAIASRPreset.siliconflow.defaultBaseURL
    precondition(try! multipart(s, model: "FunAudioLLM/SenseVoiceSmall", context: context).isEmpty)
    s.openAIASRPreset = .custom
    s.openAIASRBaseURL = "http://127.0.0.1:9000/v1"
    precondition(s.speechContext(context) == nil && (try! multipart(s, model: "whisper-1", context: context)) == "小飞鼠")
    for engine in [ASRProviderKind.appleSpeech, .qwenMLX, .dashscopeRealtime] {
      var local = s
      local.asrProvider = engine
      precondition(local.speechContext(context) == nil)
    }
    s.openAIASRPreset = .dashscope
    s.openAIASRBaseURL = OpenAIASRPreset.dashscope.defaultBaseURL
    precondition(try! qwenSystem(s, context: context) == "小飞鼠\n前文：" + context)
    s.allowCloudVocabulary = false
    precondition(try! qwenSystem(s, context: context) == "前文：" + context)
    s.allowCursorContext = false
    precondition(try! qwenSystem(s, context: context).isEmpty)

    // Doubao takes words or earlier text, as documented, never both: shared words win.
    s.asrProvider = .doubao
    s.allowCloudVocabulary = true
    precondition(try! doubaoContext(s, context: context)["context_data"] == nil)
    s.allowCursorContext = true
    precondition(!s.speechTakesContext && s.speechContext(context) == nil)
    let words = try! doubaoContext(s, context: context)
    precondition(words.keys.sorted() == ["hotwords"] && (words["hotwords"] as? [[String: String]]) == [["word": "小飞鼠"]])
    precondition(!s.hasCursorContextConsumer, "Only the engine would use it, and it gets the words")
    s.allowCloudVocabulary = false
    let doubao = try! doubaoContext(s, context: context)
    precondition(doubao.keys.sorted() == ["context_data", "context_type"] && doubao["context_type"] as? String == "dialog_ctx")
    precondition((doubao["context_data"] as? [[String: String]]) == [["text": context]])
    s.allowCloudVocabulary = true
    s.personalTerms = [" "]
    precondition((try! doubaoContext(s, context: context))["context_type"] as? String == "dialog_ctx", "No words to share")
    s.personalTerms = ["小飞鼠"]
    s.allowCloudVocabulary = false
    precondition(try! doubaoContext(s, context: nil).isEmpty)
    precondition(try! doubaoContext(s.connectionProbe, context: context).isEmpty)

    // Consent taken back while a dictation runs stops it for that dictation; the next asks again.
    // Changing the service takes it back like the dictionary's.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: root, imePIDProvider: { nil }),
                                     testStore: SettingsStore(base: root))
    owner.settings = s
    owner.settings.allowCursorContext = true
    owner.settings.allowCloudVocabulary = false
    owner.settings.dictationEnabled = true
    owner.settings.polishMode = .smart
    owner.settings.llmProvider = .deepseek
    owner.settings.llmBaseURL = LLMProviderPreset.deepseek.defaultBaseURL
    precondition(owner.settings.hasCursorContextConsumer)
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      let line = owner.settings.cursorContextDestination
      precondition(line.contains("150") && line.contains("api.deepseek.com") && line.contains("openspeech.bytedance.com"))
    }
    L10n.shared.apply(preference: .system)
    let captured = owner.settings, consent = owner.requestConsent
    let session = DoubaoASRSession(settings: captured, consent: consent, context: context, credential: { _ in "" })
    let first = try session.buildFullClientRequestFrame()
    precondition(first.range(of: Data("林砚".utf8)) != nil)
    // A retry sends the same request again. Two builds may order the JSON keys differently, also
    // in `corpus.context`, which is JSON inside a string.
    func request(_ frame: Data) -> NSDictionary {
      var whole = try! JSONSerialization.jsonObject(with: frame.dropFirst(8)) as! [String: Any]
      var request = whole["request"] as! [String: Any], corpus = request["corpus"] as! [String: Any]
      corpus["context"] = try! JSONSerialization.jsonObject(with: Data((corpus["context"] as! String).utf8))
      request["corpus"] = corpus
      whole["request"] = request
      return whole as NSDictionary
    }
    precondition(request(try! session.buildFullClientRequestFrame()) == request(first))
    owner.isRecording = true
    owner.updateSettings { $0.doubaoEndpoint = "wss://asr.example.test/v1" }
    precondition(!owner.settings.allowCursorContext && !owner.requestConsent.applying(to: owner.settings).allowCursorContext)
    precondition(try! session.buildFullClientRequestFrame().range(of: Data("林砚".utf8)) == nil)
    precondition(consent.applying(to: captured).polishContext(context) == nil)
    owner.updateSettings { $0.allowCursorContext = true }
    precondition(try! session.buildFullClientRequestFrame().range(of: Data("林砚".utf8)) == nil, "A new grant never reaches a running dictation")
    precondition(owner.requestConsent.applying(to: owner.settings).polishContext(context) == context)
    owner.updateSettings { $0.llmBaseURL = "https://other.example.test/v1" }
    precondition(!owner.settings.allowCursorContext, "A new AI 整理 address needs fresh consent")
    owner.isRecording = false
    owner.updateSettings { $0.allowCursorContext = true }
    owner.updateSettings { $0.polishMode = .raw; $0.asrProvider = .appleSpeech }
    precondition(!owner.settings.hasCursorContextConsumer && !owner.settings.allowCursorContext)
    // V2-REV-2: given while Doubao got the shared words, the card named only AI 整理. Doubao
    // would get the text once the words stop, so that takes the grant back.
    owner.updateSettings {
      $0.asrProvider = .doubao; $0.allowCloudVocabulary = true; $0.personalTerms = ["小飞鼠"]
      $0.polishMode = .smart; $0.llmProvider = .deepseek; $0.llmBaseURL = LLMProviderPreset.deepseek.defaultBaseURL
    }
    owner.updateSettings { $0.allowCursorContext = true }
    precondition(owner.settings.allowCloudVocabulary && owner.settings.allowCursorContext
      && !owner.settings.cursorContextDestination.contains(owner.settings.audioDestinationDisplay))
    owner.updateSettings { $0.allowCloudVocabulary = false }
    precondition(!owner.settings.allowCursorContext, "Doubao gets the text without having been named")
    owner.updateSettings { $0.allowCursorContext = true }
    owner.updateSettings { $0.personalTerms = ["小飞鼠", "林砚"] }
    precondition(owner.settings.allowCursorContext, "Named services alone keep the grant")

    // AI 整理: on this Mac without asking, a cloud one only with consent, never when off or built in.
    var p = AppSettings()
    p.polishMode = .light
    p.llmProvider = .appleIntelligence
    precondition(p.polishContext(context) == context && p.polishContext("") == nil && p.polishContext(nil) == nil)
    p.llmProvider = .ollama
    p.llmBaseURL = LLMProviderPreset.ollama.defaultBaseURL
    precondition(p.isLocalPolish && p.polishContext(context) == context)
    p.llmProvider = .deepseek
    p.llmBaseURL = LLMProviderPreset.deepseek.defaultBaseURL
    precondition(p.polishContext(context) == nil)
    p.allowCursorContext = true
    precondition(p.polishContext(context) == context)
    p.polishMode = .raw
    precondition(p.polishContext(context) == nil)
    p.polishMode = .light
    p.llmProvider = .asrBuiltIn
    precondition(p.polishContext(context) == nil)
    let prompt = AIPolishService.withContext("基础提示", context)
    precondition(prompt.hasPrefix("基础提示\n\n") && prompt.hasSuffix("\n" + context) && prompt.contains("仅供参考"))
    precondition(AIPolishService.withContext("基础提示", nil) == "基础提示")
    let chat = ServiceEndpoint("https://api.deepseek.com/chat/completions")!
    let request = AIPolishService.completionRequest(endpoint: chat, settings: p, model: "deepseek-chat",
                                                    systemPrompt: prompt, text: "地点在三楼", apiKey: "")!
    let messages = (try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])["messages"] as! [[String: String]]
    precondition(messages[0]["content"]!.hasSuffix(context) && messages[1]["content"] == "地点在三楼", "The context is never text to clean")

    // Echoes: cleaned text may not add 8 characters in a row from the context that weren't said.
    precondition(CursorContext.echoes(context + "地点在三楼。", raw: "地点在三楼", context: context))
    precondition(CursorContext.echoes("青隼科技的林砚开会，地点在三楼。", raw: "地点在三楼", context: context))
    precondition(!CursorContext.echoes("林砚说地点在三楼。", raw: "林砚说地点在三楼", context: context))
    precondition(!CursorContext.echoes("下周和青隼科技的林砚开会。", raw: "下周和青隼科技的林砚开会", context: context),
                 "Saying it again is not an echo")
    precondition(!CursorContext.echoes(context, raw: "", context: nil))
    // Speech: the recording decides. Nobody spoke: what stands in the context goes.
    func heard(_ text: String, spoke: Bool = true, seconds: Double = 3) -> String {
      CursorContext.trimmingEcho(text, context: context, spoke: spoke, seconds: seconds)
    }
    precondition(heard(context, spoke: false).isEmpty)
    precondition(heard(context + "地点在三楼。", spoke: false) == "地点在三楼。")
    precondition(heard("地点在三楼。" + context, spoke: false) == "地点在三楼。")
    precondition(heard("林砚，地点在三楼。", spoke: false) == "林砚，地点在三楼。")
    // Somebody spoke: the same sentence said again stays, short or long, and so does a new
    // sentence that starts with 9 characters of the context.
    precondition(heard("青隼科技的林砚", seconds: 1) == "青隼科技的林砚")
    precondition(heard(context, seconds: 2) == context)
    precondition(heard("下周和青隼科技的林砚说好了", seconds: 2) == "下周和青隼科技的林砚说好了")
    precondition(heard(context + context, seconds: 1) == context + context, "Nothing would be left")
    // More than the recording could hold: the repeated start or end goes.
    let sixty = String(repeating: "前文很长", count: 15)
    precondition(sixty.count == 60)
    precondition(CursorContext.trimmingEcho(sixty + "地点在三楼", context: sixty + "。", spoke: true, seconds: 3) == "地点在三楼")
    precondition(CursorContext.trimmingEcho("地点在三楼" + sixty, context: sixty, spoke: true, seconds: 3) == "地点在三楼")
    precondition(heard(context + "地点在三楼。", seconds: 0.5) == "地点在三楼。")
    precondition(CursorContext.spokenUnits("用 SwiftUI 写 3 个 app，OK") == 7)
    precondition(CursorContext.trimmingEcho("地点在三楼。", context: nil, spoke: false, seconds: 0) == "地点在三楼。")
    precondition(heard("", spoke: false).isEmpty)
    print("Cursor context: engines, AI 整理, consent and echoes passed")
  }

  private static func verifyDestinations() async throws {
    let decoder = JSONDecoder()
    // One bad value resets only that field; a field that picks a service leaves its feature off instead.
    func decode(_ json: String) -> AppSettings { try! decoder.decode(AppSettings.self, from: Data(json.utf8)) }
    let kept = #""dictationEnabled":true,"polishMode":"smart","maxHistoryCount":7,"personalTerms":["Kept"]"#
    let badEngine = decode("{\(kept),\"llmProvider\":\"deepseek\",\"asrProvider\":\"unsupported\"}")
    precondition(!badEngine.dictationEnabled && badEngine.asrProvider.isLocal && badEngine.polishMode == .smart &&
                 badEngine.maxHistoryCount == 7 && badEngine.personalTerms == ["Kept"])
    let badEndpoint = decode(#"{"dictationEnabled":true,"asrProvider":"openai_compatible","openAIASRBaseURL":7}"#)
    precondition(!badEndpoint.dictationEnabled)
    let badPolish = decode("{\(kept),\"asrProvider\":\"doubao\",\"llmProvider\":\"unsupported\"}")
    precondition(badPolish.dictationEnabled && badPolish.asrProvider == .doubao && badPolish.polishMode == .raw &&
                 badPolish.isLocalPolish && badPolish.personalTerms == ["Kept"])
    let badCount = decode(#"{"dictationEnabled":true,"polishMode":"smart","llmProvider":"deepseek","asrProvider":"doubao","maxHistoryCount":-1,"llmTemperature":"hot"}"#)
    precondition(badCount.dictationEnabled && badCount.maxHistoryCount == 100 &&
                 badCount.polishMode == .smart && badCount.llmProvider == .deepseek)
    let badProfile = decode(#"{"polishModeProfiles":{"smart":{"llmProvider":"gone"},"light":{"llmProvider":"deepseek"}}}"#)
    precondition(badProfile.polishModeProfiles.keys.sorted() == ["light"])
    precondition(decode(#"{"futureSetting":{"x":1},"hotKey":"bad","soundFeedbackEnabled":false}"#).soundFeedbackEnabled == false)
    // The input method switches when the text goes in. Only live text, which needs the field from
    // the first word, switches it on press. Settings that are now fixed behaviour (switch timing,
    // polish temperature, idle release) are read past when an earlier version saved them, and not
    // written back.
    let oldTiming = decode(#"{"switchTiming":"switch_first","llmTemperature":0.9,"qwenIdleUnloadMinutes":0,"asrProvider":"doubao","dictationEnabled":true}"#)
    let resaved = String(decoding: try JSONEncoder().encode(oldTiming), as: UTF8.self)
    precondition(oldTiming.dictationEnabled && !oldTiming.showsLiveText)
    for removed in ["switchTiming", "llmTemperature", "qwenIdleUnloadMinutes"] {
      precondition(!resaved.contains(removed), "\(removed) was saved again")
    }
    var live = oldTiming
    live.inlineLivePreview = true
    precondition(live.showsLiveText)
    live.asrProvider = .openAICompatible
    precondition(!live.showsLiveText, "An engine that doesn't stream has no live text to switch for")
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

    settings.asrProvider = .appleSpeech
    settings.polishMode = .raw
    let local = await AIPolishService.polish(rawText: "original", settings: settings)
    precondition(local.text == "original" && !local.usedLLM)
    settings.llmProvider = .asrBuiltIn
    settings.polishMode = .light
    settings.switchPolishMode(to: .light)
    settings.normalizeProviders()
    precondition(settings.polishMode == .light && settings.llmProvider == .asrBuiltIn && !settings.shouldEnableDoubaoDDC)
    let restored = try decoder.decode(AppSettings.self, from: JSONEncoder().encode(settings))
    precondition(restored.polishMode == .light && restored.llmProvider == .asrBuiltIn && !restored.shouldEnableDoubaoDDC)
    let builtInElsewhere = await AIPolishService.polish(rawText: "original", settings: settings)
    precondition(builtInElsewhere.text == "original" && !builtInElsewhere.usedLLM && builtInElsewhere.error != nil)

    var portable = AppSettings()
    portable.asrProvider = .qwenMLX
    portable.polishMode = .light
    portable.llmProvider = .openai
    let imported = try decoder.decode(AppSettings.self, from: JSONEncoder().encode(portable))
    #if arch(arm64)
    precondition(imported.asrProvider == .qwenMLX)
    #else
    precondition(imported.asrProvider == .appleSpeech && imported.polishMode == .light)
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

    // Ignore SSE comments, keepalive pings, and non-JSON data lines without aborting stream.
    var keepaliveStream = AIPolishService.ResponseStream()
    keepaliveStream.consume(": keepalive")
    keepaliveStream.consume("event: ping")
    keepaliveStream.consume("data: ")
    keepaliveStream.consume("data: ping")
    precondition(!keepaliveStream.ended)
    keepaliveStream.consume(#"data: {"type":"response.completed","response":{"output":[{"type":"message","content":[{"type":"output_text","text":"alive"}]}]}}"#)
    precondition(keepaliveStream.completedText == "alive")

    // stripThinkingTags strips leading <think> blocks ONLY; orphan </think> without opening <think> must NOT strip user text.
    precondition(AIPolishService.stripThinkingTags("<think>draft</think>hello") == "hello")
    precondition(AIPolishService.stripThinkingTags("  \n<think>draft</think>remove the </think> tag") == "remove the </think> tag")
    precondition(AIPolishService.stripThinkingTags("remove the </think> tag") == "remove the </think> tag")
    precondition(AIPolishService.stripThinkingTags("draft reasoning</think>hello") == "draft reasoning</think>hello")
    precondition(AIPolishService.stripThinkingTags("Use <think> tag in XML") == "Use <think> tag in XML")
    precondition(AIPolishService.stripThinkingTags("<think>unclosed reasoning") == "")
    for count in 0...8 {
      for space in ["", " ", "\n\t", "　"] {
        let prefix = String(repeating: space + "<think>draft</think>", count: count)
        for answer in ["中文", "x <think>y</think>", "</think>", "👩‍💻"] {
          let text = AIPolishService.stripThinkingTags(prefix + answer)
          precondition(text == answer && AIPolishService.stripThinkingTags(text) == text)
        }
      }
    }

    // ServiceEndpoint rejects percent-encoded host tricks and brackets IPv6 hosts in origin.
    precondition(ServiceEndpoint("https://example.com%2f@evil.test/v1") == nil)
    precondition(ServiceEndpoint("http://[::1]:11434/v1")?.origin == "http://[::1]:11434")
    for reason in ["length", "content_filter", "", "stop"] {
      let object: [String: Any] = ["choices": [["finish_reason": reason, "message": ["content": "text"]]]]
      precondition(AIPolishService.completedChatText(object) == (reason == "stop" ? "text" : nil))
    }
    for accepted in ["STOP", "end_turn", "eos"] {
      let object: [String: Any] = ["choices": [["finish_reason": accepted, "message": ["content": "ok"]]]]
      precondition(AIPolishService.completedChatText(object) == "ok")
    }
    precondition(AIPolishService.completedChatText(["choices": [["finish_reason": "stop", "message": ["content": " "]]]]) == nil)
  }

  @MainActor private static func verifyStreamingCancellation() async throws {
    for provider in [WebSocketASRSession.Provider.doubao, .dashscope] {
      // The first terminal packet wins. An explicit cancel also suppresses
      // queued notifications and prevents later readers seeing old text.
      for sequence in 0..<81 {
        let session = WebSocketASRSession(provider: provider)
        var errors = 0
        session.onError = { _ in errors += 1 }
        let events = [1, 3, 9, 27].map { sequence / $0 % 3 }
        for (index, event) in events.enumerated() {
          switch event {
          case 0: session.complete { .success(ASRResult(text: String(index))) }
          case 1: session.fail(URLError(index == 0 ? .timedOut : .networkConnectionLost))
          default: session.cancel()
          }
        }
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        let cancelled = events.contains(2)
        precondition(errors == (!cancelled && events.first == 1 ? 1 : 0))
        do {
          let result = try await session.waitForFinal(timeout: 1)
          precondition(!cancelled && events.first == 0 && result.text == "0")
        } catch is CancellationError { precondition(cancelled) }
        catch let error as URLError { precondition(!cancelled && events.first == 1 && error.code == .timedOut) }
      }
      for cancel in [true, false] {
        let stream = WebSocketASRSession(provider: provider)
        var errors = 0
        stream.onError = { _ in errors += 1 }
        stream.fail(URLError(.networkConnectionLost))
        if cancel { stream.cancel() }
        stream.fail(URLError(.timedOut))
        await withCheckedContinuation { continuation in
          DispatchQueue.main.async { continuation.resume() }
        }
        precondition(errors == (cancel ? 0 : 1))
        do {
          _ = try await stream.waitForFinal()
          preconditionFailure("A failed stream produced a transcript")
        } catch is CancellationError { precondition(cancel) }
        catch let error as URLError { precondition(!cancel && error.code == .networkConnectionLost) }
      }

      let stream = WebSocketASRSession(provider: provider)
      let waits = (0..<4).map { _ in Task { try await stream.waitForFinal(timeout: 1) } }
      waits[0].cancel()
      for wait in waits {
        do {
          _ = try await wait.value
          preconditionFailure("A waiter survived cancellation of this request")
        } catch is CancellationError {}
      }
    }
  }

  private static func verifyFinalResults() async throws {
    // Overlapping waits used to replace a pending continuation. The first timeout
    // must release every observer, and subsequent waits must see that same error.
    for count in [2, 4] {
      for useDoubao in [false, true] {
        let doubao = DoubaoASRSession(settings: AppSettings(), credential: { _ in "" })
        let dash = DashScopeRealtimeASRSession(settings: AppSettings(), credential: { _ in "" })
        let check: @Sendable () async throws -> Void = {
          do {
            if useDoubao { _ = try await doubao.waitForFinal(timeout: 0.03) }
            else { _ = try await dash.waitForFinal(timeout: 0.03) }
            preconditionFailure("Missing timeout")
          } catch let error as URLError { precondition(error.code == .timedOut) }
        }
        try await AsyncTimeout.run(seconds: 2) {
          try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<count { group.addTask(operation: check) }
            try await group.waitForAll()
          }
          try await check()
        }
      }
    }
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

    // Doubao empty-speech / silence final packet returns "" cleanly instead of throwing parse error.
    let doubaoSilent = DoubaoASRSession(settings: AppSettings(), credential: { _ in "" })
    doubaoSilent.parseResponseJSON(Data(#"{"audio_info":{"duration":200}}"#.utf8), isLastPacket: true)
    let silentRes = try await doubaoSilent.waitForFinal()
    precondition(silentRes.text.isEmpty && silentRes.serverAudioDurationMs == 200)

    // Doubao malformed / truncated final packets fail immediately instead of stalling until timeout.
    let doubaoMalformed = DoubaoASRSession(settings: AppSettings(), credential: { _ in "" })
    doubaoMalformed.parseResponseJSON(Data("not-json".utf8), isLastPacket: true)
    var malformedCaught = false
    do {
      _ = try await doubaoMalformed.waitForFinal(timeout: 5.0)
    } catch let err as URLError where err.code == .cannotParseResponse {
      malformedCaught = true
    }
    precondition(malformedCaught)

    let doubaoTruncated = DoubaoASRSession(settings: AppSettings(), credential: { _ in "" })
    doubaoTruncated.handleServerBinaryFrame(Data([0x11, 0x92, 0x10, 0x00, 0x00, 0x00, 0x00, 0x63, 0x7B, 0x7D]))
    var truncatedCaught = false
    do {
      _ = try await doubaoTruncated.waitForFinal(timeout: 5.0)
    } catch let err as URLError where err.code == .cannotParseResponse {
      truncatedCaught = true
    }
    precondition(truncatedCaught)

    // Pre-cancelled OpenAI-compatible ASR session must throw CancellationError on start().
    var compatSettings = AppSettings()
    compatSettings.openAIASRPreset = .custom
    compatSettings.openAIASRBaseURL = "http://127.0.0.1:9000/v1"
    compatSettings.openAIASRModel = "whisper-1"
    let preCancelled = OpenAICompatibleASRSession(settings: compatSettings, credential: { _ in "" })
    preCancelled.cancel()
    var compatCancelled = false
    do {
      try await preCancelled.start()
    } catch is CancellationError {
      compatCancelled = true
    }
    precondition(compatCancelled)

    // DashScope deduplicates final sentence repeated in task-finished (with and without sentence_id)
    // and does not insert a space before ASCII punctuation.
    let dashDedupID = DashScopeRealtimeASRSession(settings: AppSettings(), credential: { _ in "" })
    dashDedupID.handleServerJSON(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"Hello world","sentence_end":true}}}}"#.utf8))
    dashDedupID.handleServerJSON(Data(#"{"header":{"event":"task-finished"},"payload":{"output":{"sentence":{"sentence_id":1,"text":"Hello world","sentence_end":true}}}}"#.utf8))
    let dedupIDRes = try await dashDedupID.waitForFinal()
    precondition(dedupIDRes.text == "Hello world")

    let dashDedupText = DashScopeRealtimeASRSession(settings: AppSettings(), credential: { _ in "" })
    dashDedupText.handleServerJSON(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":"Hello","sentence_end":true}}}}"#.utf8))
    dashDedupText.handleServerJSON(Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"text":".","sentence_end":true}}}}"#.utf8))
    dashDedupText.handleServerJSON(Data(#"{"header":{"event":"task-finished"},"payload":{"output":{"sentence":{"text":".","sentence_end":true}}}}"#.utf8))
    let dedupTextRes = try await dashDedupText.waitForFinal()
    precondition(dedupTextRes.text == "Hello.")

    // AppleLocalASRSession ASCII boundary join inserts space between words, never before punctuation.
    precondition(ASRTranscript.joinSegment("Hello world", "How are you") == "Hello world How are you")
    precondition(ASRTranscript.joinSegment("Hello", ".") == "Hello.")
    precondition(ASRTranscript.joinSegment("你好", "世界") == "你好世界")
  }

  private static func gzipCompress(_ input: Data) -> Data {
    var stream = z_stream()
    let rc = deflateInit2_(
      &stream,
      Z_DEFAULT_COMPRESSION,
      Z_DEFLATED,
      MAX_WBITS + 16,
      8,
      Z_DEFAULT_STRATEGY,
      ZLIB_VERSION,
      Int32(MemoryLayout<z_stream>.size)
    )
    precondition(rc == Z_OK)
    defer { deflateEnd(&stream) }
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    input.withUnsafeBytes { rawPtr in
      stream.next_in = UnsafeMutablePointer(mutating: rawPtr.bindMemory(to: Bytef.self).baseAddress)
      stream.avail_in = uInt(input.count)
      var status: Int32 = Z_OK
      repeat {
        buf.withUnsafeMutableBytes { outPtr in
          stream.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
          stream.avail_out = uInt(outPtr.count)
          status = deflate(&stream, Z_FINISH)
        }
        let produced = buf.count - Int(stream.avail_out)
        if produced > 0 { out.append(buf, count: produced) }
      } while status == Z_OK
      precondition(status == Z_STREAM_END)
    }
    return out
  }

  private static func verifyTimeoutAndProviders() async throws {
    let early = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await AsyncTimeout.run(seconds: 1, operation: { () -> Bool in
        preconditionFailure("Already-cancelled request started work")
      })
    }
    do { _ = try await early.value; preconditionFailure("Expected cancellation before launch") }
    catch is CancellationError {}
    // 1. Non-blocking detached timeout invokes onTimeout BEFORE resuming the caller, even when
    // the underlying async task ignores cancellation.
    let timeoutFired = LockBox(false)
    let start = ProcessInfo.processInfo.systemUptime
    var timedOut = false
    var cleanupCompletedBeforeResume = false
    do {
      _ = try await AsyncTimeout.run(
        seconds: 0.05,
        onTimeout: {
          usleep(20_000)
          timeoutFired.set(true)
        },
        operation: { () async throws -> String in
          // Intentionally ignore cooperative cancellation (simulates a stuck XPC call).
          await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + 3.0) {
              cont.resume(returning: "too-late")
            }
          }
        }
      )
    } catch let err as URLError where err.code == .timedOut {
      timedOut = true
      cleanupCompletedBeforeResume = timeoutFired.get()
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    precondition(timedOut && cleanupCompletedBeforeResume && elapsed < 2.0)

    // 2. Fast operation resolves normally before timeout.
    let fast = try await AsyncTimeout.run(seconds: 2.0) { "fast-ok" }
    precondition(fast == "fast-ok")

    // Cancel before, during and after publication. The losing callback must
    // never resume twice or run cleanup after a successful return.
    for iteration in 0..<180 {
      let cleanups = OSAllocatedUnfairLock(initialState: 0)
      let raced = Task {
        try await AsyncTimeout.run(seconds: iteration % 3 == 0 ? 0 : 1, onTimeout: {
          cleanups.withLock { $0 += 1 }
        }) {
          if iteration % 2 == 0 { await Task.yield() }
          return iteration
        }
      }
      if iteration % 4 != 0 {
        if iteration % 5 == 0 { await Task.yield() }
        raced.cancel()
      }
      switch await raced.result {
      case .success(let result):
        precondition(result == iteration && cleanups.withLock { $0 } == 0)
      case .failure(is CancellationError):
        precondition(raced.isCancelled && cleanups.withLock { $0 } <= 1)
      case .failure(let error):
        precondition((error as? URLError)?.code == .timedOut && cleanups.withLock { $0 } == 1)
      }
    }

    // 3. Cooperative SHA-256 cancellation interrupts immediately via isCancelled callback.
    let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("momonga-hash-\(UUID().uuidString).bin")
    defer { try? FileManager.default.removeItem(at: tmpFile) }
    try Data(repeating: 0xAB, count: 2 * 1024 * 1024).write(to: tmpFile)
    var hashCancelled = false
    do {
      _ = try UpdateArchive.sha256(tmpFile, isCancelled: { true })
    } catch is CancellationError {
      hashCancelled = true
    }
    precondition(hashCancelled)

    // 4. GzipCodec enforces maxOutputBytes cap on decompressed output.
    for size in [1, 512, 16_383, 16_384, 16_385, 32_768, 40_000] {
      let body = Data(repeating: 0x41, count: size)
      let zipped = gzipCompress(body)
      for cap in [size - 1, size, size + 1, 32_768] {
        precondition(GzipCodec.decompress(zipped, maxOutputBytes: cap) == (cap >= size ? body : nil))
      }
      precondition(GzipCodec.decompress(zipped.dropLast()) == nil)
      for rate: UInt32 in [16_000, 44_100] {
        let pcm = body + body
        let wav = WAVEncoder.encode(pcm16Mono: pcm, sampleRate: rate)
        func field(_ offset: Int) -> UInt32 {
          wav.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        precondition(field(4) == wav.count - 8 && field(24) == rate && field(28) == rate * 2)
        precondition(field(40) == pcm.count && wav.dropFirst(44) == pcm)
      }
    }
    for invalid: Any in [true, false, "", "1e9999", Double.infinity, "nan", NSNull()] {
      precondition(ASRResult.number(invalid) == nil)
    }

    // Only an authentication failure can invalidate a saved session.
    for code in ["invalid_grant", "INVALID_CLIENT", "refresh_token_reused"] {
      for field in ["message", "error_description"] {
        let body = try JSONSerialization.data(withJSONObject: ["error": code, field: "Retry later"])
        for status in [400, 401, 403, 408, 409, 429, 500, 502, 503, 504] {
          let result = OpenAIOAuthManager.classifyTokenError(statusCode: status, data: body)
          precondition(result.isPermanentAuthFailure == [400, 401, 403].contains(status))
        }
      }
    }

    // 5. OAuth HTTP 400 invalid_grant / invalid_client with human-readable error_description is
    // classified as permanent auth failure so revoked sessions are cleared cleanly.
    let revokedBody = Data(#"{"error":"invalid_grant","error_description":"The refresh token has been revoked."}"#.utf8)
    let revoked = OpenAIOAuthManager.classifyTokenError(statusCode: 400, data: revokedBody)
    precondition(revoked.isPermanentAuthFailure && revoked.detail == "The refresh token has been revoked.")
    let badClientBody = Data(#"{"error":"invalid_client","error_description":"Unknown client"}"#.utf8)
    precondition(OpenAIOAuthManager.classifyTokenError(statusCode: 400, data: badClientBody).isPermanentAuthFailure)
    let transientBody = Data(#"{"error":"temporarily_unavailable","error_description":"Please retry"}"#.utf8)
    precondition(!OpenAIOAuthManager.classifyTokenError(statusCode: 400, data: transientBody).isPermanentAuthFailure)

    // 6. Backward-compatible partial-JSON decoding for PolishModeProfile, AppSettings, DictationRecord.
    let decoder = JSONDecoder()

    let partialProfile = try decoder.decode(
      PolishModeProfile.self,
      from: Data(#"{"llmProvider":"deepseek"}"#.utf8)
    )
    precondition(
      partialProfile.llmProvider == .deepseek
        && partialProfile.llmModel == LLMProviderPreset.deepseek.defaultModel
        && partialProfile.llmBaseURL == LLMProviderPreset.deepseek.defaultBaseURL
        && !partialProfile.contextAwarePolish
    )

    let missingModelSettings = try decoder.decode(
      AppSettings.self,
      from: Data(#"{"llmProvider":"deepseek"}"#.utf8)
    )
    precondition(missingModelSettings.llmModel == LLMProviderPreset.deepseek.defaultModel)
    let fresh = AppSettings()
    precondition(!fresh.contextAwarePolish && !missingModelSettings.contextAwarePolish)
    let legacy = try decoder.decode(AppSettings.self, from: Data(#"{"qwenPythonPath":"/usr/bin/python3","contextAwarePolish":true}"#.utf8))
    let legacyJSON = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
    precondition(legacy.contextAwarePolish && !legacyJSON.contains("qwenPythonPath"))

    let legacyRecord = try decoder.decode(
      DictationRecord.self,
      from: Data(#"{"rawText":"hi","finalText":"hi","delivered":false,"failReason":"err"}"#.utf8)
    )
    precondition(legacyRecord.failReason == "err" && legacyRecord.failDetail == nil)
    let pricedRecord = try decoder.decode(
      DictationRecord.self,
      from: Data(#"{"rawText":"hi","finalText":"hi","usage":{"asr":{"costMicros":5,"currency":"USD"}}}"#.utf8)
    )
    let pricedJSON = String(decoding: try JSONEncoder().encode(pricedRecord), as: UTF8.self)
    precondition(pricedRecord.finalText == "hi" && !pricedJSON.contains("usage"))
    let detailedRecord = DictationRecord(
      rawText: "a", finalText: "a", appName: "App", appBundleID: "com.test",
      delivered: false, failReason: "err", failDetail: "detail",
      providerName: "p", polishMode: .raw, durationMs: 10
    )
    let roundtripped = try decoder.decode(DictationRecord.self, from: JSONEncoder().encode(detailedRecord))
    precondition(roundtripped.failDetail == "detail")
  }

  private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    func get() -> Value { lock.withLock { value } }
  }

  @MainActor
  private static func verifyCredentials() async {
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
  }
}
