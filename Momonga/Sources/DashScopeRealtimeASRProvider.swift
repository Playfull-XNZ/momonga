import Foundation

// Alibaba Cloud DashScope WebSocket Real-time ASR protocol (Paraformer / Fun-ASR / Qwen3-ASR).
// Endpoint: wss://dashscope.aliyuncs.com/api-ws/v1/inference
final class DashScopeRealtimeASRSession: ServiceTransport, ASRSession, URLSessionWebSocketDelegate, @unchecked Sendable {
  var onPartialText: ((String) -> Void)?
  var onError: ((Error) -> Void)?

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
  private var receiveLoopActive = false
  private var taskFailedError: Error?

  // The server can revise its most recent sentence. Keep its prefix separately
  // so each partial result needs only one join, independent of sentence count.
  private var committedPrefix = ""
  private var committedText = ""
  private var lastCommittedSentenceKey: String?
  private var lastCommittedText: String?
  private var currentPartial: String = ""
  private var finalUsageDurationMs: Int?
  private var accumulatedSentenceUsageMs: Int = 0
  private var hasSentenceUsage = false

  init(settings: AppSettings, credential: (KeychainAccount) -> String = KeychainStore.get) {
    self.settings = settings
    self.apiKey = credential(settings.dashscopeAccount)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.taskID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    super.init()
  }

  func start() async throws {
    try await start(handshakeTimeout: 15)
  }

  func start(handshakeTimeout: TimeInterval) async throws {
    guard !apiKey.isEmpty else {
      throw NSError(
        domain: "DashScopeASR",
        code: -2,
        userInfo: [NSLocalizedDescriptionKey: L("请先在“语音识别”中填写阿里云百炼 API Key。", "Enter your Alibaba DashScope API Key under Speech Recognition first.")]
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
        userInfo: [NSLocalizedDescriptionKey: L("请先在“语音识别”中填写阿里云百炼模型名称。", "Enter an Alibaba DashScope model name under Speech Recognition first.")]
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

    let cfg = ServiceTransport.ephemeralConfiguration(for: service, requestTimeout: 15, resourceTimeout: 240)
    let urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    let wsTask = urlSession.webSocketTask(with: req)

    do {
      // 1. Open WebSocket handshake (bounded to 15s)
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
          DispatchQueue.global().asyncAfter(deadline: .now() + handshakeTimeout) { [weak self] in
            self?.resolveOpen(error: URLError(.timedOut))
          }
        }
      } onCancel: { [weak self] in
        self?.cancel()
      }

      // 2. Start receive loop before sending run-task so task-started/task-failed cannot race
      startReceiveLoop()

      // 3. Send run-task JSON command
      let runTaskJSON = try buildRunTaskJSON(model: model)
      try await send(.string(runTaskJSON), using: wsTask)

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
    wsTask?.send(.data(pcm16kMono)) { [weak self] error in
      if let error { self?.resolveFinal(error: error) }
    }
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    defer { cleanup() }
    let earlyResult: ASRResult? = try lock.withLock {
      if isCancelled { throw CancellationError() }
      if let error = taskFailedError { throw error }
      if isFinished {
        return ASRResult(
          text: combinedTextLocked().trimmingCharacters(in: .whitespacesAndNewlines),
          serverAudioDurationMs: resolvedDurationMsLocked()
        )
      }
      return nil
    }
    if let earlyResult { return earlyResult }

    let finishDeadline = ProcessInfo.processInfo.systemUptime + 20.0
    let wsTask = lock.withLock { task }
    do {
      if !finalChunk.isEmpty {
        let chunkSize = 6400
        let base = finalChunk.startIndex
        let total = finalChunk.count
        if total > chunkSize {
          var offset = 0
          while offset < total {
            let remaining = finishDeadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw URLError(.timedOut) }
            let end = min(total, offset + chunkSize)
            try await send(.data(Data(finalChunk[(base + offset)..<(base + end)])), using: wsTask, timeout: min(6.0, remaining))
            offset = end
          }
        } else {
          let remaining = finishDeadline - ProcessInfo.processInfo.systemUptime
          guard remaining > 0 else { throw URLError(.timedOut) }
          try await send(.data(finalChunk), using: wsTask, timeout: min(6.0, remaining))
        }
      }
      let finishRemaining = finishDeadline - ProcessInfo.processInfo.systemUptime
      guard finishRemaining > 0 else { throw URLError(.timedOut) }
      try await send(.string(buildFinishTaskJSON()), using: wsTask, timeout: min(6.0, finishRemaining))
    } catch {
      let (cancelled, recorded) = lock.withLock { (isCancelled, taskFailedError) }
      if cancelled || Task.isCancelled || error is CancellationError {
        throw CancellationError()
      }
      if let recorded {
        throw recorded
      }
      throw error
    }

    let waitTimeout = max(1.0, min(15.0, finishDeadline - ProcessInfo.processInfo.systemUptime))
    return try await waitForFinal(timeout: waitTimeout)
  }

  func waitForFinal(timeout: TimeInterval = 15) async throws -> ASRResult {
    let result: ASRResult = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { cont in
        enum FinishState {
          case failed(Error)
          case finished(ASRResult)
          case waiting
        }
        let state: FinishState = lock.withLock {
          if isCancelled {
            return .failed(CancellationError())
          }
          if isFinished {
            let text = combinedTextLocked().trimmingCharacters(in: .whitespacesAndNewlines)
            let durationMs = resolvedDurationMsLocked()
            if let err = taskFailedError {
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
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
          self?.resolveFinal(error: URLError(.timedOut))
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
    resolveFinal(error: CancellationError())
    cleanup()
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
    resolveTransportClosure(error: closeErr)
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
      resolveTransportClosure(error: wrapped)
    } else {
      let closedErr = NSError(
        domain: "DashScopeASR",
        code: -6,
        userInfo: [NSLocalizedDescriptionKey: L("识别连接意外中断", "Recognition connection interrupted")]
      )
      resolveOpen(error: closedErr)
      resolveTaskStarted(error: closedErr)
      resolveTransportClosure(error: closedErr)
    }
  }

  private func resolveTransportClosure(error: Error) {
    let activeLoop = lock.withLock { receiveLoopActive && !isFinished && !isCancelled }
    if activeLoop {
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { [weak self] in
        self?.resolveFinal(error: error)
      }
    } else {
      resolveFinal(error: error)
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
    let wsTask = lock.withLock { () -> URLSessionWebSocketTask? in
      receiveLoopActive = (task != nil)
      return task
    }

    wsTask?.receive { [weak self] result in
      guard let self = self else { return }
      switch result {
      case .failure(let err):
        self.lock.withLock { self.receiveLoopActive = false }
        self.resolveTaskStarted(error: err)
        self.resolveFinal(error: err)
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
        let shouldContinue = self.lock.withLock { () -> Bool in
          let cont = !self.isCancelled && !self.isFinished
          if !cont { self.receiveLoopActive = false }
          return cont
        }
        if shouldContinue {
          self.startReceiveLoop()
        }
      }
    }
  }

  func handleServerJSON(_ data: Data) {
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
        guard !isFinished, !isCancelled else { return nil }
        let updated = applySentenceLocked(payload, final: false)
        if let durationMs = Self.extractUsageDurationMs(from: payload) {
          accumulatedSentenceUsageMs += durationMs
          hasSentenceUsage = true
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
      resolveFinal(error: nil, payload: payload)

    case "task-failed":
      let codeStr = (header["error_code"] as? String) ?? "unknown"
      let msgStr = (header["error_message"] as? String) ?? L("识别任务失败", "Recognition task failed")
      let err = NSError(
        domain: "DashScopeASR",
        code: -10,
        userInfo: [NSLocalizedDescriptionKey: L("阿里云百炼错误（\(codeStr)）：\(msgStr)", "Alibaba DashScope error (\(codeStr)): \(msgStr)")]
      )
      resolveTaskStarted(error: err)
      resolveFinal(error: err)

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
      } else if taskFailedError == nil && !isFinished {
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

  private func resolveFinal(error: Error?, payload: [String: Any]? = nil) {
    let (cont, finalStr, durationMs, notifyError) = lock.withLock { () -> (CheckedContinuation<ASRResult, Error>?, String, Int?, Bool) in
      guard !isFinished else { return (nil, "", nil, false) }
      if let payload {
        applySentenceLocked(payload, final: true)
        finalUsageDurationMs = Self.extractUsageDurationMs(from: payload)
      }
      isFinished = true
      taskFailedError = error
      let c = finalContinuation
      finalContinuation = nil
      let str = combinedTextLocked().trimmingCharacters(in: .whitespacesAndNewlines)
      let shouldNotify = (error != nil && c == nil && !isCancelled && !(error is CancellationError))
      return (c, str, resolvedDurationMsLocked(), shouldNotify)
    }
    if let err = error {
      cont?.resume(throwing: err)
      if notifyError {
        DispatchQueue.main.async { [weak self] in
          self?.onError?(err)
        }
      }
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
