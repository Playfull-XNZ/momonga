import Foundation

// OpenAI-compatible /audio/transcriptions multipart/form-data ASR client.
// Supports Groq, OpenAI (gpt-transcribe, and whisper-1 / gpt-4o-*-transcribe until 2027-02-26), SiliconFlow, DashScope compatible-mode, and custom endpoints.
final class OpenAICompatibleASRSession: ASRSession, @unchecked Sendable {
  var onPartialText: ((String) -> Void)?

  private let settings: AppSettings
  private let consent: DictationConsent
  private let context: String?
  private let apiKey: String
  private let lock = NSLock()
  private var collectedPCM = Data()
  private var isCancelled = false
  private var activeTask: URLSessionDataTask?
  private var activeSession: URLSession?

  init(settings: AppSettings, consent: DictationConsent = .init(), context: String? = nil,
       credential: (KeychainAccount) -> String = KeychainStore.get) {
    self.settings = settings
    self.consent = consent
    self.context = context
    self.apiKey = credential(settings.compatibleASRAccount)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func start() async throws {
    _ = try resolveEndpoint()

    let model = settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("请先在“设置 › 听写 › 识别”中填写模型名称。", "Enter a model name in Settings › Dictation › Recognition first.")]
      )
    }

    if settings.openAIASRPreset.requiresAPIKey && apiKey.isEmpty {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -3,
        userInfo: [NSLocalizedDescriptionKey: L(
          "请先在“设置 › 听写 › 识别”中填写 \(settings.openAIASRPreset.shortName) API Key。",
          "Enter your \(settings.openAIASRPreset.shortName) API Key in Settings › Dictation › Recognition first."
        )]
      )
    }

    try lock.withLock {
      if isCancelled || Task.isCancelled {
        throw CancellationError()
      }
      collectedPCM = Data()
    }
  }

  func sendAudioChunk(_ pcm16kMono: Data) {
    guard !pcm16kMono.isEmpty else { return }
    lock.withLock {
      if !isCancelled {
        collectedPCM.append(pcm16kMono)
      }
    }
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    let (cancelled, pcm) = lock.withLock { () -> (Bool, Data) in
      if isCancelled {
        collectedPCM = Data()
        return (true, Data())
      }
      if !finalChunk.isEmpty {
        collectedPCM.append(finalChunk)
      }
      let snapshot = collectedPCM
      collectedPCM = Data()
      return (false, snapshot)
    }

    if cancelled {
      throw CancellationError()
    }
    if pcm.isEmpty {
      return ASRResult(text: "")
    }

    let endpoint = try resolveEndpoint()
    let model = settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("请先在“设置 › 听写 › 识别”中填写模型名称。", "Enter a model name in Settings › Dictation › Recognition first.")]
      )
    }

    let wavData = WAVEncoder.encode(pcm16Mono: pcm)
    let timeouts = Self.timeouts(pcmBytes: pcm.count)

    var req = URLRequest(url: endpoint.url)
    req.httpMethod = "POST"
    req.timeoutInterval = timeouts.reply
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    if !apiKey.isEmpty {
      req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
    if usesDashScopeChatAudio {
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try buildDashScopeChatAudioBody(wavData: wavData, model: model)
    } else {
      let boundary = "Boundary-\(UUID().uuidString)"
      req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
      req.httpBody = buildMultipartBody(wavData: wavData, model: model, boundary: boundary)
    }

    let data: Data
    let response: URLResponse
    let started = Date()
    let record = DeveloperArchive.shared.current
    do {
      (data, response) = try await sendWithRetry(req, endpoint: endpoint, total: timeouts.total)
      let status = (response as? HTTPURLResponse)?.statusCode
      DeveloperArchive.logRequest(req, started: started, status: status, body: data)
      record?.merge("recognition", ["http_status": status ?? 0, "ms": Int(Date().timeIntervalSince(started) * 1000)])
      record?.reply(String(decoding: data, as: UTF8.self))
    } catch {
      DeveloperArchive.logRequest(req, started: started, status: nil, body: nil, error: error)
      let cancelled = lock.withLock { isCancelled }
      if cancelled {
        throw CancellationError()
      }
      throw error
    }

    guard let http = response as? HTTPURLResponse else {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -4,
        userInfo: [NSLocalizedDescriptionKey: L("服务器返回无效响应", "Invalid server response")]
      )
    }

    guard (200...299).contains(http.statusCode) else {
      let detail = Self.extractErrorMessage(from: data) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: http.statusCode,
        userInfo: [NSLocalizedDescriptionKey: "\(settings.openAIASRPreset.shortName) HTTP \(http.statusCode): \(detail)"]
      )
    }

    if usesDashScopeChatAudio {
      return try parseDashScopeChatAudioResponse(data)
    }
    return try parseTranscriptionResponse(data)
  }

  func cancel() {
    let (task, session) = lock.withLock { () -> (URLSessionDataTask?, URLSession?) in
      isCancelled = true
      collectedPCM = Data()
      let t = activeTask
      let s = activeSession
      activeTask = nil
      activeSession = nil
      return (t, s)
    }
    task?.cancel()
    session?.invalidateAndCancel()
  }

  // MARK: - Connection Test (used by Settings GUI)

  static func testConnection(settings: AppSettings) async -> Result<String, Error> {
    let probe = OpenAICompatibleASRSession(settings: settings.connectionProbe)
    do {
      try await probe.start()
      // Send 0.3s of 16kHz 16-bit mono silence (16000 * 2 * 0.3 = 9600 bytes).
      // HTTP 200 with empty text is a valid, successful roundtrip.
      let silence = Data(repeating: 0, count: 9600)
      _ = try await probe.finish(finalChunk: silence)
      let model = settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
      return .success(L("连接成功 · \(model)", "Connected · \(model)"))
    } catch {
      probe.cancel()
      return .failure(error)
    }
  }

  // MARK: - Request Building & Transport

  private var usesDashScopeChatAudio: Bool {
    settings.compatibleASRUsesChatAudio
  }

  /// A long recording takes longer to send and to transcribe: the wait for a reply, and for the
  /// whole request, grow with the audio (16 kHz, 16-bit mono).
  static func timeouts(pcmBytes: Int) -> (reply: TimeInterval, total: TimeInterval) {
    let seconds = Double(pcmBytes) / 32_000
    return (30 + seconds / 10, 60 + seconds / 2)
  }

  private func resolveEndpoint() throws -> ServiceEndpoint {
    let base = settings.effectiveOpenAIASRBaseURL
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard !base.isEmpty else {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: L("请先在“设置 › 听写 › 识别”中填写接口地址。", "Enter an endpoint URL in Settings › Dictation › Recognition first.")]
      )
    }
    let endpointString: String
    if usesDashScopeChatAudio {
      endpointString = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
    } else {
      endpointString = base.hasSuffix("/audio/transcriptions") ? base : "\(base)/audio/transcriptions"
    }
    guard let endpoint = ServiceEndpoint(endpointString) else {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: L("接口地址无效：\(base)", "Invalid endpoint URL: \(base)")]
      )
    }
    return endpoint
  }

  func buildDashScopeChatAudioBody(wavData: Data, model: String) throws -> Data {
    var messages: [[String: Any]] = []
    let terms = consent.applying(to: settings).cloudTerms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .prefix(40)
    // Qwen3-ASR reads its system message as background text, not as instructions.
    var background = terms.isEmpty ? [] : [terms.joined(separator: ", ")]
    if let context = consent.applying(to: settings).speechContext(context) {
      background.append("前文：" + context)
    }
    if !background.isEmpty {
      messages.append([
        "role": "system",
        "content": [["type": "text", "text": background.joined(separator: "\n")]]
      ])
    }
    let dataURI = "data:audio/wav;base64,\(wavData.base64EncodedString())"
    messages.append([
      "role": "user",
      "content": [[
        "type": "input_audio",
        "input_audio": ["data": dataURI]
      ]]
    ])

    var asrOptions: [String: Any] = ["enable_itn": true]
    let language = settings.openAIASRLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    if !language.isEmpty {
      asrOptions["language"] = language
    }

    let payload: [String: Any] = [
      "model": model,
      "messages": messages,
      "stream": false,
      "asr_options": asrOptions
    ]
    return try JSONSerialization.data(withJSONObject: payload)
  }

  private func parseDashScopeChatAudioResponse(_ data: Data) throws -> ASRResult {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let choices = obj["choices"] as? [[String: Any]],
          let finishReason = (choices.first?["finish_reason"] as? String)?.lowercased(),
          ["stop", "end_turn", "eos", "length"].contains(finishReason),
          let message = choices.first?["message"] as? [String: Any] else {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -6,
        userInfo: [NSLocalizedDescriptionKey: L("识别服务返回内容无法识别", "Unable to read recognition response")]
      )
    }

    let rawText: String
    if let contentStr = message["content"] as? String {
      rawText = contentStr
    } else if let parts = message["content"] as? [[String: Any]] {
      rawText = parts.compactMap { $0["text"] as? String }.joined()
    } else {
      rawText = ""
    }

    var serverAudioDurationMs: Int?
    if let usage = obj["usage"] as? [String: Any],
       let sec = ASRResult.number(usage["seconds"]), (0...86_400).contains(sec) {
      serverAudioDurationMs = Int((sec * 1000.0).rounded())
    }

    return ASRResult(
      text: rawText.trimmingCharacters(in: .whitespacesAndNewlines),
      serverAudioDurationMs: serverAudioDurationMs
    )
  }

  func buildMultipartBody(wavData: Data, model: String, boundary: String) -> Data {
    var body = Data(capacity: wavData.count + 1024)

    func appendField(name: String, value: String) {
      body.append(Data("--\(boundary)\r\n".utf8))
      body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
      body.append(Data("\(value)\r\n".utf8))
    }

    // 1. Audio file field
    body.append(Data("--\(boundary)\r\n".utf8))
    body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8))
    body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
    body.append(wavData)
    body.append(Data("\r\n".utf8))

    // 2. Model field
    appendField(name: "model", value: model)

    // 3. Response format: verbose_json for Groq & OpenAI whisper-1 (to extract duration);
    // json for gpt-transcribe, gpt-4o-*-transcribe, SiliconFlow, DashScope, and custom endpoints.
    let lowerModel = model.lowercased()
    let useVerboseJSON = (settings.openAIASRPreset == .groq)
      || (settings.openAIASRPreset == .openai && lowerModel == "whisper-1")
    appendField(name: "response_format", value: useVerboseJSON ? "verbose_json" : "json")

    // 4. Optional language hint. GPT-Transcribe takes a list instead and rejects both together.
    let language = settings.openAIASRLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
    if !language.isEmpty {
      appendField(name: lowerModel.hasPrefix("gpt-transcribe") ? "languages[]" : "language", value: language)
    }

    // 5. Optional prompt: hotwords (capped at 40 terms), then the text before the cursor, which the
    // model reads as what was said just before. Whisper keeps only the end of a long prompt.
    if settings.openAIASRPreset.supportsPromptHotwords {
      let authorized = consent.applying(to: settings)
      let terms = authorized.cloudTerms
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
        .prefix(40)
      var prompt = terms.isEmpty ? [] : [terms.joined(separator: ", ")]
      if let context = authorized.speechContext(context) {
        prompt.append(lowerModel.contains("whisper") ? String(context.suffix(CursorContext.whisperLimit)) : context)
      }
      if !prompt.isEmpty {
        appendField(name: "prompt", value: prompt.joined(separator: "\n"))
      }
    }

    body.append(Data("--\(boundary)--\r\n".utf8))
    return body
  }

  /// A dropped connection or a busy gateway gets one more try. Timeouts and other errors are
  /// reported at once, so a stalled service never doubles the wait.
  private func sendWithRetry(_ request: URLRequest, endpoint: ServiceEndpoint,
                             total: TimeInterval) async throws -> (Data, URLResponse) {
    do {
      let reply = try await performRequest(request, endpoint: endpoint, total: total)
      guard let http = reply.1 as? HTTPURLResponse, [502, 503, 504].contains(http.statusCode) else { return reply }
    } catch let error as URLError where [.networkConnectionLost, .cannotConnectToHost].contains(error.code) {}
    try await Task.sleep(for: .milliseconds(300))
    return try await performRequest(request, endpoint: endpoint, total: total)
  }

  private func performRequest(_ request: URLRequest, endpoint: ServiceEndpoint,
                              total: TimeInterval) async throws -> (Data, URLResponse) {
    let cfg = ServiceTransport.ephemeralConfiguration(for: endpoint, requestTimeout: request.timeoutInterval,
                                                      resourceTimeout: total)
    let session = URLSession(configuration: cfg, delegate: ServiceTransport(), delegateQueue: nil)
    defer {
      session.finishTasksAndInvalidate()
    }

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, URLResponse), Error>) in
        let started: Bool = lock.withLock {
          if isCancelled { return false }
          activeSession = session
          let task = session.dataTask(with: request) { [weak self] data, response, error in
            self?.lock.withLock {
              self?.activeTask = nil
              self?.activeSession = nil
            }
            if let error = error {
              cont.resume(throwing: error)
            } else if let data = data, let response = response {
              cont.resume(returning: (data, response))
            } else {
              cont.resume(throwing: NSError(
                domain: "OpenAICompatibleASR",
                code: -5,
                userInfo: [NSLocalizedDescriptionKey: L("未收到服务器响应", "No response from server")]
              ))
            }
          }
          activeTask = task
          task.resume()
          return true
        }
        if !started {
          cont.resume(throwing: CancellationError())
        }
      }
    } onCancel: { [weak self] in
      self?.cancel()
    }
  }

  // MARK: - Response Parsing

  private func parseTranscriptionResponse(_ data: Data) throws -> ASRResult {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -6,
        userInfo: [NSLocalizedDescriptionKey: L("识别服务返回内容无法识别", "Unable to read recognition response")]
      )
    }

    guard let rawText = obj["text"] as? String else {
      throw NSError(
        domain: "OpenAICompatibleASR",
        code: -7,
        userInfo: [NSLocalizedDescriptionKey: L("识别服务未返回文本", "No text returned by recognition service")]
      )
    }

    var serverAudioDurationMs: Int?
    if let durSec = ASRResult.number(obj["duration"]), (0...86_400).contains(durSec) {
      serverAudioDurationMs = Int((durSec * 1000.0).rounded())
    }

    if let usage = obj["usage"] as? [String: Any],
       let sec = ASRResult.number(usage["seconds"]), (0...86_400).contains(sec) {
      let usageMs = Int((sec * 1000.0).rounded())
      if usageMs > 0 || serverAudioDurationMs == nil {
        serverAudioDurationMs = usageMs
      }
    }

    return ASRResult(
      text: rawText.trimmingCharacters(in: .whitespacesAndNewlines),
      serverAudioDurationMs: serverAudioDurationMs
    )
  }

  private static func extractErrorMessage(from data: Data) -> String? {
    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let errObj = obj["error"] as? [String: Any],
         let msg = errObj["message"] as? String,
         !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return msg.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      if let msg = obj["error"] as? String,
         !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return msg.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      if let msg = obj["message"] as? String,
         !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return msg.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      if let msg = obj["detail"] as? String,
         !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return msg.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    if let text = String(data: data, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines),
       !text.isEmpty {
      return String(text.prefix(200))
    }
    return nil
  }
}
