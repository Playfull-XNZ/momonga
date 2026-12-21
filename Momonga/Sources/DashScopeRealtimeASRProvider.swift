import Foundation

// Alibaba Cloud DashScope WebSocket Real-time ASR protocol (Paraformer / Fun-ASR / Qwen3-ASR).
// Endpoint: wss://dashscope.aliyuncs.com/api-ws/v1/inference
final class DashScopeRealtimeASRSession: WebSocketASRSession, ASRSession, @unchecked Sendable {
  private let settings: AppSettings
  private let apiKey: String
  private let taskID: String

  private var taskStartedContinuation: CheckedContinuation<Void, Error>?
  private var taskStarted: Result<Void, Error>?

  // The server can revise its most recent sentence. Keep its prefix separately
  // so each partial result needs only one join, independent of sentence count.
  private var committedPrefix = ""
  private var committedText = ""
  private var lastCommittedSentenceKey: String?
  private var lastCommittedText: String?
  private var currentPartial: String = ""
  private var accumulatedSentenceUsageMs: Int?

  init(settings: AppSettings, credential: (KeychainAccount) -> String = KeychainStore.get) {
    self.settings = settings
    self.apiKey = credential(settings.dashscopeAccount)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.taskID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    super.init(provider: .dashscope)
  }

  func start() async throws {
    try await start(handshakeTimeout: 15)
  }

  func start(handshakeTimeout: TimeInterval) async throws {
    guard !apiKey.isEmpty else {
      throw NSError(
        domain: "DashScopeASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("请先在“设置 › 听写 › 识别”中填写阿里云百炼 API Key。", "Enter your Alibaba DashScope API Key in Settings › Dictation › Recognition first.")]
      )
    }

    guard let service = settings.dashscopeService else {
      throw URLError(.badURL)
    }
    let url = service.url

    let model = settings.dashscopeASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
      throw NSError(
        domain: "DashScopeASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("请先在“设置 › 听写 › 识别”中填写阿里云百炼模型名称。", "Enter an Alibaba DashScope model name in Settings › Dictation › Recognition first.")]
      )
    }
    if model.lowercased().contains("qwen3-asr") {
      throw NSError(
        domain: "DashScopeASR",
        code: -8,
        userInfo: [NSLocalizedDescriptionKey: L("当前实时通道支持 paraformer-realtime-v2 与 fun-asr-realtime；使用 Qwen3-ASR 请在“OpenAI 兼容”的“阿里云百炼”中选择 qwen3-asr-flash。", "This streaming endpoint supports paraformer-realtime-v2 and fun-asr-realtime. For Qwen3-ASR, select qwen3-asr-flash under OpenAI-Compatible › Alibaba DashScope.")]
      )
    }

    var req = URLRequest(url: url)
    req.timeoutInterval = 15
    req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

    try await open(req, service: service, timeout: handshakeTimeout,
                   initial: { .string(try buildRunTaskJSON(model: model)) }) { [weak self] message in
      switch message {
      case .string(let text): self?.handleServerJSON(Data(text.utf8))
      case .data(let data): self?.handleServerJSON(data)
      @unknown default: break
      }
    }
    do {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
          let early = lock.withLock { () -> Result<Void, Error>? in
            if isCancelled { return .failure(CancellationError()) }
            if let taskStarted { return taskStarted }
            taskStartedContinuation = cont
            return nil
          }
          if let early {
            cont.resume(with: early)
            return
          }
          DispatchQueue.global().asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.startupFailed(NSError(
              domain: "DashScopeASR", code: -5,
              userInfo: [NSLocalizedDescriptionKey: L("阿里云百炼响应超时，请稍后重试", "Alibaba DashScope timed out. Please try again.")]
            ))
          }
        }
      } onCancel: { [weak self] in
        self?.cancel()
      }
      try markReady()
    } catch {
      cleanup()
      throw error
    }
  }

  override func startupFailed(_ error: Error) {
    resolveTaskStarted(.failure(error))
  }

  private func resolveTaskStarted(_ result: Result<Void, Error>) {
    let pending = lock.withLock { () -> CheckedContinuation<Void, Error>? in
      guard taskStarted == nil else { return nil }
      taskStarted = result
      defer { taskStartedContinuation = nil }
      return taskStartedContinuation
    }
    pending?.resume(with: result)
  }

  func sendAudioChunk(_ pcm16kMono: Data) {
    sendAudio(pcm16kMono) { $0 }
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    try await finishStream(finalChunk, encode: { pcm, _ in pcm }, finishCommand: buildFinishTaskJSON)
  }

  // MARK: - Connection Test (used by Settings GUI)

  static func testConnection(settings: AppSettings) async -> Result<String, Error> {
    let probe = DashScopeRealtimeASRSession(settings: settings.connectionProbe)
    do {
      try await probe.start()
      // Send 200ms of 16kHz 16-bit mono PCM silence + clean finish-task
      let silence = Data(repeating: 0, count: 6400)
      _ = try await probe.finish(finalChunk: silence)
      let model = settings.dashscopeASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
      return .success(L("连接成功 · \(model)", "Connected · \(model)"))
    } catch {
      probe.cancel()
      return .failure(error)
    }
  }

  // MARK: - Protocol Encoding

  private func buildRunTaskJSON(model: String) throws -> String {
    let message: [String: Any] = [
      "header": [
        "action": "run-task",
        "task_id": taskID,
        "streaming": "duplex"
      ],
      "payload": [
        "task_group": "audio",
        "task": "asr",
        "function": "recognition",
        "model": model,
        "parameters": [
          "format": "pcm",
          "sample_rate": 16000,
          "disfluency_removal_enabled": false,
          "punctuation_prediction_enabled": true
        ],
        "input": [String: Any]()
      ]
    ]
    let data = try JSONSerialization.data(withJSONObject: message, options: [])
    guard let json = String(data: data, encoding: .utf8) else {
      throw NSError(domain: "DashScopeASR", code: -7, userInfo: [NSLocalizedDescriptionKey: L("启动识别请求失败", "Failed to start recognition request")])
    }
    return json
  }

  private func buildFinishTaskJSON() throws -> String {
    let message: [String: Any] = [
      "header": [
        "action": "finish-task",
        "task_id": taskID,
        "streaming": "duplex"
      ],
      "payload": [
        "input": [String: Any]()
      ]
    ]
    let data = try JSONSerialization.data(withJSONObject: message, options: [])
    guard let json = String(data: data, encoding: .utf8) else {
      throw NSError(domain: "DashScopeASR", code: -7, userInfo: [NSLocalizedDescriptionKey: L("结束识别请求失败", "Failed to finish recognition request")])
    }
    return json
  }

  // MARK: - Receive Loop & Event Handling

  func handleServerJSON(_ data: Data) {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let header = obj["header"] as? [String: Any],
          let event = header["event"] as? String else {
      return
    }

    let payload = obj["payload"] as? [String: Any]

    switch event {
    case "task-started":
      resolveTaskStarted(.success(()))

    case "result-generated":
      let emitText: String? = lock.withLock {
        guard !isFinished, !isCancelled else { return nil }
        let updated = applySentenceLocked(payload, final: false)
        if let durationMs = Self.extractUsageDurationMs(from: payload) {
          accumulatedSentenceUsageMs = (accumulatedSentenceUsageMs ?? 0) + durationMs
        }
        guard updated else { return nil }
        let text = combinedTextLocked()
        return text.isEmpty ? nil : text
      }

      if let textToEmit = emitText {
        DispatchQueue.main.async { [weak self] in
          self?.onPartialText?(textToEmit)
        }
      }

    case "task-finished":
      complete {
        applySentenceLocked(payload, final: true)
        let duration = Self.extractUsageDurationMs(from: payload) ?? accumulatedSentenceUsageMs
        return .success(ASRResult(text: combinedTextLocked(), serverAudioDurationMs: duration))
      }

    case "task-failed":
      let codeStr = (header["error_code"] as? String) ?? "unknown"
      let msgStr = (header["error_message"] as? String) ?? L("识别任务失败", "Recognition task failed")
      let err = NSError(
        domain: "DashScopeASR",
        code: -10,
        userInfo: [NSLocalizedDescriptionKey: L("阿里云百炼错误（\(codeStr)）：\(msgStr)", "Alibaba DashScope error (\(codeStr)): \(msgStr)")]
      )
      startupFailed(err)
      fail(err)

    default:
      break
    }
  }

  private static func extractUsageDurationMs(from payload: [String: Any]?) -> Int? {
    guard let payload = payload else { return nil }
    let usage = (payload["usage"] as? [String: Any])
      ?? ((payload["output"] as? [String: Any])?["usage"] as? [String: Any])
    guard let usage = usage,
          let sec = ASRResult.number(usage["duration"]),
          (0...86_400).contains(sec) else {
      return nil
    }
    return Int((sec * 1000.0).rounded())
  }

  private static func sentenceKey(from sentence: [String: Any]) -> String? {
    if let sid = sentence["sentence_id"] {
      if let num = sid as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
        return "id:\(num.int64Value)"
      }
      if let str = sid as? String, !str.isEmpty {
        return "id:\(str)"
      }
    }
    if let begin = sentence["begin_time"] as? NSNumber, CFGetTypeID(begin) != CFBooleanGetTypeID() {
      return "begin:\(begin.int64Value)"
    }
    return nil
  }

  @discardableResult
  private func applySentenceLocked(_ payload: [String: Any]?, final: Bool) -> Bool {
    guard let output = payload?["output"] as? [String: Any],
          let sentence = output["sentence"] as? [String: Any],
          let text = sentence["text"] as? String else { return false }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let key = Self.sentenceKey(from: sentence)
    let revising = key != nil && key == lastCommittedSentenceKey
    let ended = (sentence["sentence_end"] as? Bool) == true
    if ended || (final && revising) {
      // Deduplicate the unnumbered terminal echo, not two separately spoken repetitions.
      let echo = final && key == nil && currentPartial.isEmpty && trimmed == lastCommittedText
      if !trimmed.isEmpty && !echo {
        if !revising { committedPrefix = committedText }
        committedText = ASRTranscript.joinSegment(committedPrefix, trimmed)
        lastCommittedText = trimmed
        lastCommittedSentenceKey = key
      }
      currentPartial = ""
    } else if !final || !trimmed.isEmpty {
      currentPartial = trimmed
    }
    return true
  }

  private func combinedTextLocked() -> String {
    ASRTranscript.joinSegment(committedText, currentPartial)
  }
}
