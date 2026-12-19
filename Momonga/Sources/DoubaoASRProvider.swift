import Foundation

// Volcengine Doubao Streaming ASR 2.0 (SeedASR / SAUC v3 binary WebSocket protocol).
// Endpoint: wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async
// Resource IDs: volc.seedasr.sauc.duration (hourly) / volc.seedasr.sauc.concurrent (concurrent)
final class DoubaoASRSession: ServiceTransport, ASRSession, URLSessionWebSocketDelegate, @unchecked Sendable {
  var onPartialText: ((String) -> Void)?
  var onError: ((Error) -> Void)?

  private let settings: AppSettings
  private let apiKey: String
  private let appKey: String
  private let accessKey: String

  private var session: URLSession?
  private var task: URLSessionWebSocketTask?
  private var openContinuation: CheckedContinuation<Void, Error>?
  private var finalContinuation: CheckedContinuation<ASRResult, Error>?
  private var latestText: String = ""
  private var serverAudioDurationMs: Int?
  private var terminalError: Error?
  private var isFinished = false
  private var isCancelled = false
  private var receiveLoopActive = false
  private let lock = NSLock()

  init(settings: AppSettings, credential: (KeychainAccount) -> String = KeychainStore.get) {
    self.settings = settings
    self.apiKey = credential(settings.doubaoAccount(.doubaoApiKey))
    self.appKey = credential(settings.doubaoAccount(.doubaoAppKey))
    self.accessKey = credential(settings.doubaoAccount(.doubaoAccessKey))
    super.init()
  }

  func start() async throws {
    try await start(handshakeTimeout: 15)
  }

  func start(handshakeTimeout: TimeInterval) async throws {
    guard let service = settings.doubaoService else {
      throw NSError(domain: "DoubaoASR", code: -1, userInfo: [NSLocalizedDescriptionKey: L("豆包语音服务地址无效", "Invalid Doubao Speech endpoint URL")])
    }
    let url = service.url

    var req = URLRequest(url: url)
    req.timeoutInterval = 15
    req.setValue(settings.doubaoResourceID.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "X-Api-Resource-Id")
    req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "X-Api-Connect-Id")

    switch settings.doubaoAuthMode {
    case .apiKey:
      guard !apiKey.isEmpty else {
        throw NSError(domain: "DoubaoASR", code: -2, userInfo: [NSLocalizedDescriptionKey: L("请先在“语音识别”中填写豆包 API Key。", "Enter your Doubao API Key under Speech Recognition first.")])
      }
      req.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
    case .appAndAccessKey:
      guard !appKey.isEmpty && !accessKey.isEmpty else {
        throw NSError(domain: "DoubaoASR", code: -2, userInfo: [NSLocalizedDescriptionKey: L("请先在“语音识别”中填写 App Key 与 Access Key。", "Enter your App Key and Access Key under Speech Recognition first.")])
      }
      req.setValue(appKey, forHTTPHeaderField: "X-Api-App-Key")
      req.setValue(accessKey, forHTTPHeaderField: "X-Api-Access-Key")
    }

    let cfg = ServiceTransport.ephemeralConfiguration(for: service, requestTimeout: 15, resourceTimeout: 240)
    let urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    let wsTask = urlSession.webSocketTask(with: req)

    do {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
          let cancelled = self.lock.withLock { () -> Bool in
            if self.isCancelled { return true }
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

      // Start receive loop BEFORE sending Full Client Request so immediate 0x0F error frames cannot be missed.
      startReceiveLoop()
      let initFrame = try buildFullClientRequestFrame()
      try await send(.data(initFrame), using: wsTask)
    } catch {
      cleanup()
      throw error
    }
  }

  func sendAudioChunk(_ pcm16kMono: Data) {
    let (active, wsTask) = lock.withLock { (!isCancelled && !isFinished, task) }
    guard !pcm16kMono.isEmpty, active else { return }
    let frame = buildAudioFrame(pcm: pcm16kMono, isLast: false)
    wsTask?.send(.data(frame)) { [weak self] error in
      if let error { self?.resolveFinal(text: nil, error: error) }
    }
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    defer { cleanup() }
    let earlyResult: ASRResult? = try lock.withLock {
      if isCancelled { throw CancellationError() }
      if let error = terminalError { throw error }
      if isFinished {
        return ASRResult(
          text: latestText.trimmingCharacters(in: .whitespacesAndNewlines),
          serverAudioDurationMs: serverAudioDurationMs
        )
      }
      return nil
    }
    if let earlyResult { return earlyResult }

    // Chunk oversized pre-buffer audio into 6400B (200ms) packets under a single overall finish deadline.
    let finishDeadline = ProcessInfo.processInfo.systemUptime + 20.0
    let chunkSize = 6400
    let wsTask = lock.withLock { task }
    let base = finalChunk.startIndex
    let total = finalChunk.count
    do {
      if total > chunkSize {
        var offset = 0
        while offset + chunkSize < total {
          let remaining = finishDeadline - ProcessInfo.processInfo.systemUptime
          guard remaining > 0 else { throw URLError(.timedOut) }
          let slice = Data(finalChunk[(base + offset)..<(base + offset + chunkSize)])
          try await send(.data(buildAudioFrame(pcm: slice, isLast: false)), using: wsTask, timeout: min(6.0, remaining))
          offset += chunkSize
        }
        let remaining = finishDeadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw URLError(.timedOut) }
        let tail = Data(finalChunk[(base + offset)..<(base + total)])
        try await send(.data(buildAudioFrame(pcm: tail, isLast: true)), using: wsTask, timeout: min(6.0, remaining))
      } else {
        let remaining = finishDeadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw URLError(.timedOut) }
        try await send(.data(buildAudioFrame(pcm: finalChunk, isLast: true)), using: wsTask, timeout: min(6.0, remaining))
      }
    } catch {
      let (cancelled, recorded) = lock.withLock { (isCancelled, terminalError) }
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
            let trimmed = latestText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let err = terminalError {
              return .failed(err)
            }
            return .finished(ASRResult(
              text: trimmed,
              serverAudioDurationMs: serverAudioDurationMs
            ))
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

        // Hard timeout so UI never hangs if network stalls after final packet
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
          self?.resolveFinal(text: nil, error: URLError(.timedOut))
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
    resolveFinal(text: nil, error: CancellationError())
    cleanup()
  }

  // MARK: - Connection Test (used by Settings GUI)

  static func testConnection(settings: AppSettings) async -> Result<String, Error> {
    let probe = DoubaoASRSession(settings: settings.connectionProbe)
    do {
      try await probe.start()
      // Send 200ms silence as final packet to verify full roundtrip
      let silence = Data(repeating: 0, count: 6400)
      _ = try await probe.finish(finalChunk: silence)
      return .success(L("连接成功", "Connected"))
    } catch {
      probe.cancel()
      return .failure(error)
    }
  }

  // MARK: - URLSessionWebSocketDelegate

  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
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
      domain: "DoubaoASR",
      code: Int(closeCode.rawValue),
      userInfo: [NSLocalizedDescriptionKey: L("识别连接已关闭（\(closeCode.rawValue)）\(suffix)", "Recognition connection closed (\(closeCode.rawValue))\(suffix)")]
    )
    resolveOpen(error: closeErr)
    resolveTransportClosure(error: closeErr)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let err = error {
      var detail = err.localizedDescription
      if let http = task.response as? HTTPURLResponse {
        let logID = http.value(forHTTPHeaderField: "X-Tt-Logid") ?? ""
        detail = "HTTP \(http.statusCode)" + (logID.isEmpty ? "" : " (Logid: \(logID))") + " — \(detail)"
      }
      let wrapped = NSError(domain: "DoubaoASR", code: -3, userInfo: [NSLocalizedDescriptionKey: detail])
      resolveOpen(error: wrapped)
      resolveTransportClosure(error: wrapped)
    } else {
      resolveOpen(error: NSError(domain: "DoubaoASR", code: -3, userInfo: [NSLocalizedDescriptionKey: L("服务连接提前断开", "Connection closed unexpectedly")]))
      resolveTransportClosure(error: URLError(.networkConnectionLost))
    }
  }

  private func resolveTransportClosure(error: Error) {
    // If a receive() loop is active, allow buffered final frames to drain briefly before failing.
    let activeLoop = lock.withLock { receiveLoopActive && !isFinished && !isCancelled }
    if activeLoop {
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { [weak self] in
        self?.resolveFinal(text: nil, error: error)
      }
    } else {
      resolveFinal(text: nil, error: error)
    }
  }

  // MARK: - Frame Encoding (SAUC v3 Binary Protocol)

  func buildFullClientRequestFrame() throws -> Data {
    var requestObj: [String: Any] = [
      "model_name": "bigmodel",
      "enable_itn": true,
      "enable_punc": settings.doubaoAutoPunctuation,
      "enable_ddc": settings.shouldEnableDoubaoDDC,
      "show_utterances": true
    ]
    if settings.doubaoEnableNonstream && (settings.doubaoService?.url.path ?? "").contains("bigmodel_async") {
      requestObj["enable_nonstream"] = true
    }

    var corpus: [String: Any] = [:]
    let tableID = settings.doubaoBoostingTableID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !tableID.isEmpty {
      corpus["boosting_table_id"] = tableID
    }
    let hotwords = settings.cloudTerms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .prefix(50)
      .map { ["word": $0] }
    if !hotwords.isEmpty,
       let ctxData = try? JSONSerialization.data(withJSONObject: ["hotwords": hotwords]),
       let ctxStr = String(data: ctxData, encoding: .utf8) {
      corpus["context"] = ctxStr
    }
    if !corpus.isEmpty {
      requestObj["corpus"] = corpus
    }

    let payloadObj: [String: Any] = [
      "user": ["uid": "momonga_client"],
      "audio": [
        "format": "pcm",
        "codec": "raw",
        "rate": 16000,
        "bits": 16,
        "channel": 1
      ],
      "request": requestObj
    ]
    let jsonData = try JSONSerialization.data(withJSONObject: payloadObj, options: [])

    // 4-byte header:
    // Byte 0: 0x11 (v1, 4-byte header)
    // Byte 1: 0x10 (Full Client Request, no sequence)
    // Byte 2: 0x10 (JSON serialization, no compression)
    // Byte 3: 0x00 (reserved)
    var frame = Data([0x11, 0x10, 0x10, 0x00])
    var lengthBE = UInt32(jsonData.count).bigEndian
    withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
    frame.append(jsonData)
    return frame
  }

  private func buildAudioFrame(pcm: Data, isLast: Bool) -> Data {
    // Byte 1: 0x20 (audio chunk) or 0x22 (last audio chunk, no sequence)
    // Byte 2: 0x00 (raw bytes, no compression)
    let byte1: UInt8 = isLast ? 0x22 : 0x20
    var frame = Data([0x11, byte1, 0x00, 0x00])
    var lengthBE = UInt32(pcm.count).bigEndian
    withUnsafeBytes(of: &lengthBE) { frame.append(contentsOf: $0) }
    frame.append(pcm)
    return frame
  }

  // MARK: - Receive Loop & Frame Decoding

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
        self.resolveFinal(text: nil, error: err)
      case .success(let message):
        switch message {
        case .data(let data):
          self.handleServerBinaryFrame(data)
        case .string(let str):
          if let d = str.data(using: .utf8) {
            self.parseResponseJSON(d, isLastPacket: false)
          }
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

  func handleServerBinaryFrame(_ rawData: Data) {
    let data = rawData.startIndex == 0 ? rawData : Data(rawData)
    guard data.count >= 2 else { return }
    let msgType = (data[1] >> 4) & 0x0F
    let flags = data[1] & 0x0F
    let headerSizeBytes = Int(data[0] & 0x0F) * 4
    guard headerSizeBytes >= 4, headerSizeBytes <= data.count else {
      if msgType == 0x0F || (msgType == 0x09 && flags & 0x02 != 0) {
        resolveFinal(text: nil, error: URLError(.cannotParseResponse))
      }
      return
    }
    let compression = data[2] & 0x0F
    var offset = headerSizeBytes

    if msgType == 0x0F {
      // Server error frame: [4B error code][4B msg size][utf8 msg]
      guard offset + 8 <= data.count else {
        resolveFinal(text: nil, error: URLError(.cannotParseResponse))
        return
      }
      let errCode = readUInt32BE(data, at: offset)
      offset += 4
      let msgLen = Int(readUInt32BE(data, at: offset))
      offset += 4
      let end = min(data.count, offset + msgLen)
      let raw = data[offset..<end]
      let decoded = (compression == 0x01 ? GzipCodec.decompress(Data(raw)) : Data(raw)) ?? Data(raw)
      let msgStr = String(data: decoded, encoding: .utf8) ?? "Server error \(errCode)"
      let err = NSError(domain: "DoubaoASR", code: Int(errCode), userInfo: [NSLocalizedDescriptionKey: L("豆包语音错误（\(errCode)）：\(msgStr)", "Doubao Speech error (\(errCode)): \(msgStr)")])
      resolveFinal(text: nil, error: err)
      return
    }

    guard msgType == 0x09 else { return } // Full Server Response
    let hasSequence = (flags & 0x01) != 0
    let isLast = (flags & 0x02) != 0
    if hasSequence {
      offset += 4
    }
    guard offset + 4 <= data.count else {
      if isLast { resolveFinal(text: nil, error: URLError(.cannotParseResponse)) }
      return
    }
    let payloadLen = Int(readUInt32BE(data, at: offset))
    offset += 4
    guard payloadLen <= data.count - offset else {
      if isLast { resolveFinal(text: nil, error: URLError(.cannotParseResponse)) }
      return
    }
    let slice = Data(data[offset..<(offset + payloadLen)])
    let jsonData: Data
    if compression == 0x01 {
      guard let decompressed = GzipCodec.decompress(slice) else {
        if isLast { resolveFinal(text: nil, error: URLError(.cannotDecodeContentData)) }
        return
      }
      jsonData = decompressed
    } else {
      jsonData = slice
    }
    parseResponseJSON(jsonData, isLastPacket: isLast)
  }

  func parseResponseJSON(_ jsonData: Data, isLastPacket: Bool) {
    guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
      if isLastPacket {
        resolveFinal(text: nil, error: URLError(.cannotParseResponse))
      }
      return
    }

    var parsedDurationMs: Int?
    if let audioInfo = obj["audio_info"] as? [String: Any],
       let ms = Self.parseDurationMs(from: audioInfo["duration"]) {
      parsedDurationMs = ms
    }
    let resultObj = obj["result"] as? [String: Any]
    if (parsedDurationMs == nil || parsedDurationMs == 0),
       let additions = resultObj?["additions"] as? [String: Any],
       let ms = Self.parseDurationMs(from: additions["duration"]),
       ms > 0 || parsedDurationMs == nil {
      parsedDurationMs = ms
    }

    let trimmed = (resultObj?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let emit = lock.withLock {
      guard !isFinished, !isCancelled else { return false }
      if let ms = parsedDurationMs, ms > 0 || serverAudioDurationMs == nil {
        serverAudioDurationMs = ms
      }
      guard let trimmed, !trimmed.isEmpty else { return false }
      latestText = trimmed
      return true
    }
    if emit, let trimmed {
      DispatchQueue.main.async { [weak self] in self?.onPartialText?(trimmed) }
    }
    if isLastPacket {
      if let final = resultObj?["text"] as? String {
        resolveFinal(text: final, error: nil)
      } else if resultObj != nil || obj["audio_info"] != nil {
        // Silence / no-speech final packet (e.g. short accidental press or silence connection probe)
        let fallback = lock.withLock { latestText }
        resolveFinal(text: fallback, error: nil)
      } else {
        resolveFinal(text: nil, error: URLError(.cannotParseResponse))
      }
    }
  }

  private static func parseDurationMs(from value: Any?) -> Int? {
    guard let ms = ASRResult.number(value), (0...86_400_000).contains(ms) else { return nil }
    return Int(ms.rounded())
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

  private func resolveFinal(text: String?, error: Error?) {
    let (cont, finalStr, durationMs, notifyError) = lock.withLock { () -> (CheckedContinuation<ASRResult, Error>?, String, Int?, Bool) in
      guard !isFinished else { return (nil, "", nil, false) }
      isFinished = true
      terminalError = error
      if let text { latestText = text }
      let c = finalContinuation
      finalContinuation = nil
      let str = (text ?? latestText).trimmingCharacters(in: .whitespacesAndNewlines)
      let shouldNotify = (error != nil && c == nil && !isCancelled && !(error is CancellationError))
      return (c, str, serverAudioDurationMs, shouldNotify)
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

  private func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
    let b0 = UInt32(data[offset]) << 24
    let b1 = UInt32(data[offset + 1]) << 16
    let b2 = UInt32(data[offset + 2]) << 8
    let b3 = UInt32(data[offset + 3])
    return b0 | b1 | b2 | b3
  }
}
