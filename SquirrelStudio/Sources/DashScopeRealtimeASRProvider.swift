import Foundation

// Alibaba Cloud DashScope WebSocket Real-time ASR protocol (Paraformer / Fun-ASR / Qwen3-ASR).
// Endpoint: wss://dashscope.aliyuncs.com/api-ws/v1/inference
final class DashScopeRealtimeASRSession: NSObject, ASRSession, URLSessionWebSocketDelegate {
  var onPartialText: ((String) -> Void)?

  private static let defaultEndpoint = "wss://dashscope.aliyuncs.com/api-ws/v1/inference"

  private let settings: AppSettings
  private let apiKey: String
  private let taskID: String

  private let lock = NSLock()
  private var session: URLSession?
  private var task: URLSessionWebSocketTask?
  private var openContinuation: CheckedContinuation<Void, Error>?
  private var taskStartedContinuation: CheckedContinuation<Void, Error>?
  private var finalContinuation: CheckedContinuation<ASRResult, Error>?

  private var isTaskStarted = false
  private var isFinished = false
  private var isCancelled = false
  private var taskFailedError: Error?

  private var committedSegments: [String] = []
  private var currentPartial: String = ""
  private var finalUsageDurationMs: Int?
  private var accumulatedSentenceUsageMs: Int = 0
  private var hasSentenceUsage = false

  init(settings: AppSettings) {
    self.settings = settings
    self.apiKey = KeychainStore.get(.dashscopeApiKey)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.taskID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    super.init()
  }

  func start() async throws {
    guard !apiKey.isEmpty else {
      throw NSError(
        domain: "DashScopeASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("请先在「识别」中填写阿里云百炼 API Key", "Enter your Alibaba DashScope API Key in Recognition first.")]
      )
    }

    let rawEndpoint = settings.dashscopeASREndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    let endpointString = rawEndpoint.isEmpty ? Self.defaultEndpoint : rawEndpoint
    guard let url = URL(string: endpointString),
          let scheme = url.scheme?.lowercased(),
          (scheme == "ws" || scheme == "wss"),
          url.host != nil else {
      throw NSError(
        domain: "DashScopeASR",
        code: -1,
        userInfo: [NSLocalizedDescriptionKey: L("阿里云百炼服务地址无效：\(endpointString)", "Invalid Alibaba DashScope endpoint URL: \(endpointString)")]
      )
    }

    let model = settings.dashscopeASRModel.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty else {
      throw NSError(
        domain: "DashScopeASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("请先在「识别」中填写阿里云百炼模型名称", "Enter an Alibaba DashScope model name in Recognition first.")]
      )
    }
    if model.lowercased().contains("qwen3-asr") {
      throw NSError(
        domain: "DashScopeASR",
        code: -8,
        userInfo: [NSLocalizedDescriptionKey: L("当前实时通道支持 paraformer-realtime-v2 与 fun-asr-realtime；使用 Qwen3-ASR 请在「其他云端 › 阿里云百炼」中选择 qwen3-asr-flash", "This streaming endpoint supports paraformer-realtime-v2 and fun-asr-realtime. For Qwen3-ASR, select qwen3-asr-flash under Other Cloud › DashScope.")]
      )
    }

    var req = URLRequest(url: url)
    req.timeoutInterval = 15
    req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

    let cfg = URLSessionConfiguration.default
    cfg.waitsForConnectivity = false
    let urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    let wsTask = urlSession.webSocketTask(with: req)

    do {
      // 1. Open WebSocket handshake
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
          let cancelled = lock.withLock { () -> Bool in
            if isCancelled { return true }
            self.session = urlSession
            self.task = wsTask
            self.openContinuation = cont
            return false
          }
          if cancelled {
            urlSession.invalidateAndCancel()
            cont.resume(throwing: CancellationError())
            return
          }
          wsTask.resume()
        }
      } onCancel: { [weak self] in
        self?.cancel()
      }

      // 2. Start receive loop before sending run-task so task-started/task-failed cannot race
      startReceiveLoop()

      // 3. Send run-task JSON command
      let runTaskJSON = try buildRunTaskJSON(model: model)
      try await sendText(runTaskJSON)

      // 4. Wait briefly for task-started event (or fail cleanly on task-failed / timeout)
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
          enum StartState {
            case cancelled
            case failed(Error)
            case started
            case waiting
          }
          let state: StartState = lock.withLock {
            if isCancelled { return .cancelled }
            if let err = taskFailedError { return .failed(err) }
            if isTaskStarted { return .started }
            taskStartedContinuation = cont
            return .waiting
          }
          switch state {
          case .cancelled:
            cont.resume(throwing: CancellationError())
            return
          case .failed(let err):
            cont.resume(throwing: err)
            return
          case .started:
            cont.resume()
            return
          case .waiting:
            break
          }

          DispatchQueue.global().asyncAfter(deadline: .now() + 8.0) { [weak self] in
            self?.resolveTaskStarted(
              error: NSError(
                domain: "DashScopeASR",
                code: -5,
                userInfo: [NSLocalizedDescriptionKey: L("阿里云百炼响应超时，请稍后重试", "Alibaba DashScope timed out. Please try again.")]
              )
            )
          }
        }
      } onCancel: { [weak self] in
        self?.cancel()
      }
    } catch {
      cleanup()
      throw error
    }
  }

  func sendAudioChunk(_ pcm16kMono: Data) {
    let (active, wsTask) = lock.withLock { (!isCancelled && !isFinished && isTaskStarted, task) }
    guard !pcm16kMono.isEmpty, active else { return }
    wsTask?.send(.data(pcm16kMono)) { _ in }
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    let cancelled = lock.withLock { isCancelled }
    if cancelled { return ASRResult(text: "") }

    defer { cleanup() }

    if !finalChunk.isEmpty {
      try? await sendBinary(finalChunk)
    }

    do {
      let finishJSON = try buildFinishTaskJSON()
      try await sendText(finishJSON)
    } catch {
      let (text, durationMs, failedErr, alreadyFinished) = lock.withLock {
        (
          combinedTextLocked().trimmingCharacters(in: .whitespacesAndNewlines),
          resolvedDurationMsLocked(),
          taskFailedError,
          isFinished
        )
      }
      if !text.isEmpty || (alreadyFinished && failedErr == nil) {
        return ASRResult(text: text, serverAudioDurationMs: durationMs)
      }
      throw failedErr ?? error
    }

    let result: ASRResult = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        enum FinishState {
          case failed(Error)
          case finished(ASRResult)
          case waiting
        }
        let state: FinishState = lock.withLock {
          if isCancelled {
            return .finished(ASRResult(text: ""))
          }
          if isFinished {
            let text = combinedTextLocked().trimmingCharacters(in: .whitespacesAndNewlines)
            let durationMs = resolvedDurationMsLocked()
            if let err = taskFailedError, text.isEmpty {
              return .failed(err)
            }
            return .finished(ASRResult(text: text, serverAudioDurationMs: durationMs))
          }
          finalContinuation = cont
          return .waiting
        }
        switch state {
        case .failed(let err):
          cont.resume(throwing: err)
          return
        case .finished(let res):
          cont.resume(returning: res)
          return
        case .waiting:
          break
        }

        // Hard timeout (6s) so UI never stalls if server fails to emit task-finished
        DispatchQueue.global().asyncAfter(deadline: .now() + 6.0) { [weak self] in
          self?.resolveFinal(error: nil)
        }
      }
    } onCancel: { [weak self] in
      self?.cancel()
    }

    return ASRResult(
      text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
      serverAudioDurationMs: result.serverAudioDurationMs
    )
  }

  func cancel() {
    lock.withLock { isCancelled = true }
    resolveOpen(error: CancellationError())
    resolveTaskStarted(error: CancellationError())
    resolveFinal(overrideText: "", error: nil)
    cleanup()
  }

  // MARK: - Connection Test (used by Settings GUI)

  static func testConnection(settings: AppSettings) async -> Result<String, Error> {
    let probe = DashScopeRealtimeASRSession(settings: settings)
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

  // MARK: - URLSessionWebSocketDelegate

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didOpenWithProtocol protocol: String?
  ) {
    resolveOpen(error: nil)
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
    reason: Data?
  ) {
    let reasonText = reason.flatMap { String(data: $0, encoding: .utf8) }?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let suffix = (reasonText?.isEmpty == false) ? L("：\(reasonText!)", ": \(reasonText!)") : ""
    let closeErr = NSError(
      domain: "DashScopeASR",
      code: Int(closeCode.rawValue),
      userInfo: [NSLocalizedDescriptionKey: L("识别连接已关闭（\(closeCode.rawValue)）\(suffix)", "Recognition connection closed (\(closeCode.rawValue))\(suffix)")]
    )
    resolveOpen(error: closeErr)
    resolveTaskStarted(error: closeErr)

    let hasText = lock.withLock { !combinedTextLocked().isEmpty }
    if closeCode == .normalClosure || hasText {
      resolveFinal(error: nil)
    } else {
      resolveFinal(error: closeErr)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let err = error {
      var detail = err.localizedDescription
      if let http = task.response as? HTTPURLResponse {
        let reqID = http.value(forHTTPHeaderField: "X-Request-Id") ?? ""
        detail = "HTTP \(http.statusCode)" + (reqID.isEmpty ? "" : " (Request-Id: \(reqID))") + " — \(detail)"
      }
      let wrapped = NSError(domain: "DashScopeASR", code: -3, userInfo: [NSLocalizedDescriptionKey: detail])
      resolveOpen(error: wrapped)
      resolveTaskStarted(error: wrapped)
      let hasText = lock.withLock { !combinedTextLocked().isEmpty }
      resolveFinal(error: hasText ? nil : wrapped)
    } else {
      let closedErr = NSError(
        domain: "DashScopeASR",
        code: -6,
        userInfo: [NSLocalizedDescriptionKey: L("识别连接意外中断", "Recognition connection interrupted")]
      )
      resolveOpen(error: closedErr)
      resolveTaskStarted(error: closedErr)
      resolveFinal(error: nil)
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

  private func startReceiveLoop() {
    let wsTask = lock.withLock { task }

    wsTask?.receive { [weak self] result in
      guard let self = self else { return }
      switch result {
      case .failure(let err):
        self.resolveTaskStarted(error: err)
        let hasText = self.lock.withLock { !self.combinedTextLocked().isEmpty }
        self.resolveFinal(error: hasText ? nil : err)
      case .success(let message):
        switch message {
        case .string(let str):
          if let data = str.data(using: .utf8) {
            self.handleServerJSON(data)
          }
        case .data(let data):
          self.handleServerJSON(data)
        @unknown default:
          break
        }
        let shouldContinue = self.lock.withLock { !self.isCancelled && !self.isFinished }
        if shouldContinue {
          self.startReceiveLoop()
        }
      }
    }
  }

  private func handleServerJSON(_ data: Data) {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let header = obj["header"] as? [String: Any],
          let event = header["event"] as? String else {
      return
    }

    let payload = obj["payload"] as? [String: Any]

    switch event {
    case "task-started":
      resolveTaskStarted(error: nil)

    case "result-generated":
      let emitText: String? = lock.withLock {
        var resultText: String?
        if let output = payload?["output"] as? [String: Any],
           let sentence = output["sentence"] as? [String: Any],
           let text = sentence["text"] as? String {
          let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
          let isSentenceEnd = (sentence["sentence_end"] as? Bool) ?? false
          if isSentenceEnd {
            if !trimmed.isEmpty {
              committedSegments.append(trimmed)
            }
            currentPartial = ""
          } else {
            currentPartial = trimmed
          }
          let combined = combinedTextLocked()
          if !combined.isEmpty {
            resultText = combined
          }
        }

        if let durationMs = Self.extractUsageDurationMs(from: payload) {
          accumulatedSentenceUsageMs += durationMs
          hasSentenceUsage = true
        }
        return resultText
      }

      if let textToEmit = emitText {
        DispatchQueue.main.async { [weak self] in
          self?.onPartialText?(textToEmit)
        }
      }

    case "task-finished":
      lock.withLock {
        if let output = payload?["output"] as? [String: Any],
           let sentence = output["sentence"] as? [String: Any],
           let text = sentence["text"] as? String {
          let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
          let isSentenceEnd = (sentence["sentence_end"] as? Bool) ?? false
          if isSentenceEnd {
            if !trimmed.isEmpty {
              committedSegments.append(trimmed)
            }
            currentPartial = ""
          } else if !trimmed.isEmpty {
            currentPartial = trimmed
          }
        }
        if let durationMs = Self.extractUsageDurationMs(from: payload) {
          finalUsageDurationMs = durationMs
        }
      }
      resolveFinal(error: nil)

    case "task-failed":
      let codeStr = (header["error_code"] as? String) ?? "unknown"
      let msgStr = (header["error_message"] as? String) ?? L("识别任务失败", "Recognition task failed")
      let err = NSError(
        domain: "DashScopeASR",
        code: -10,
        userInfo: [NSLocalizedDescriptionKey: L("阿里云百炼错误（\(codeStr)）：\(msgStr)", "Alibaba DashScope error (\(codeStr)): \(msgStr)")]
      )
      let hasText = lock.withLock { () -> Bool in
        taskFailedError = err
        return !combinedTextLocked().isEmpty
      }
      resolveTaskStarted(error: err)
      resolveFinal(error: hasText ? nil : err)

    default:
      break
    }
  }

  private static func extractUsageDurationMs(from payload: [String: Any]?) -> Int? {
    guard let payload = payload else { return nil }
    let usage = (payload["usage"] as? [String: Any])
      ?? ((payload["output"] as? [String: Any])?["usage"] as? [String: Any])
    guard let usage = usage,
          let sec = parseDouble(usage["duration"]),
          sec >= 0 else {
      return nil
    }
    return Int((sec * 1000.0).rounded())
  }

  private static func parseDouble(_ value: Any?) -> Double? {
    guard let value = value else { return nil }
    if let num = value as? NSNumber {
      if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
      let d = num.doubleValue
      return d.isFinite ? d : nil
    }
    if let str = value as? String,
       let d = Double(str.trimmingCharacters(in: .whitespacesAndNewlines)),
       d.isFinite {
      return d
    }
    return nil
  }

  private func combinedTextLocked() -> String {
    var parts = committedSegments
    if !currentPartial.isEmpty {
      parts.append(currentPartial)
    }
    var out = ""
    for part in parts where !part.isEmpty {
      if let lastChar = out.last, let firstChar = part.first,
         lastChar.isASCII, firstChar.isASCII,
         !lastChar.isWhitespace, !firstChar.isWhitespace {
        out.append(" ")
      }
      out.append(part)
    }
    return out
  }

  private func resolvedDurationMsLocked() -> Int? {
    if let finalMs = finalUsageDurationMs {
      return finalMs
    }
    if hasSentenceUsage {
      return accumulatedSentenceUsageMs
    }
    return nil
  }

  // MARK: - Transport & Continuation Resolution

  private func sendText(_ text: String) async throws {
    let wsTask = lock.withLock { task }
    guard let wsTask = wsTask else {
      throw NSError(domain: "DashScopeASR", code: -4, userInfo: [NSLocalizedDescriptionKey: L("语音识别连接未建立", "Speech recognition not connected")])
    }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      wsTask.send(.string(text)) { err in
        if let err = err {
          cont.resume(throwing: err)
        } else {
          cont.resume()
        }
      }
    }
  }

  private func sendBinary(_ data: Data) async throws {
    let wsTask = lock.withLock { task }
    guard let wsTask = wsTask else {
      throw NSError(domain: "DashScopeASR", code: -4, userInfo: [NSLocalizedDescriptionKey: L("语音识别连接未建立", "Speech recognition not connected")])
    }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      wsTask.send(.data(data)) { err in
        if let err = err {
          cont.resume(throwing: err)
        } else {
          cont.resume()
        }
      }
    }
  }

  private func resolveOpen(error: Error?) {
    let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
      let c = openContinuation
      openContinuation = nil
      return c
    }
    if let err = error {
      cont?.resume(throwing: err)
    } else {
      cont?.resume()
    }
  }

  private func resolveTaskStarted(error: Error?) {
    let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
      // Once task-started has already fired, later close events must not poison taskFailedError.
      if isTaskStarted {
        return nil
      }
      if error == nil {
        isTaskStarted = true
      } else if taskFailedError == nil {
        taskFailedError = error
      }
      let c = taskStartedContinuation
      taskStartedContinuation = nil
      return c
    }
    if let err = error {
      cont?.resume(throwing: err)
    } else {
      cont?.resume()
    }
  }

  private func resolveFinal(overrideText: String? = nil, error: Error?) {
    let (cont, finalStr, durationMs) = lock.withLock { () -> (CheckedContinuation<ASRResult, Error>?, String, Int?) in
      isFinished = true
      let c = finalContinuation
      finalContinuation = nil
      let str = (overrideText ?? combinedTextLocked()).trimmingCharacters(in: .whitespacesAndNewlines)
      return (c, str, resolvedDurationMsLocked())
    }
    if let err = error {
      cont?.resume(throwing: err)
    } else {
      cont?.resume(returning: ASRResult(text: finalStr, serverAudioDurationMs: durationMs))
    }
  }

  private func cleanup() {
    let (wsTask, urlSession) = lock.withLock { () -> (URLSessionWebSocketTask?, URLSession?) in
      let t = task
      let s = session
      task = nil
      session = nil
      return (t, s)
    }
    wsTask?.cancel(with: .normalClosure, reason: nil)
    urlSession?.invalidateAndCancel()
  }
}
