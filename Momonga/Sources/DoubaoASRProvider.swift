import Foundation

// Volcengine Doubao Streaming ASR 2.0 (SeedASR / SAUC v3 binary WebSocket protocol).
// Endpoint: wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async
// Resource IDs: volc.seedasr.sauc.duration (hourly) / volc.seedasr.sauc.concurrent (concurrent)
final class DoubaoASRSession: WebSocketASRSession, ASRSession, @unchecked Sendable {
  private let settings: AppSettings
  private let consent: DictationConsent
  private let context: String?
  private let apiKey: String
  private let appKey: String
  private let accessKey: String

  private var latestText: String = ""
  private var serverAudioDurationMs: Int?

  init(settings: AppSettings, consent: DictationConsent = .init(), context: String? = nil,
       credential: (KeychainAccount) -> String = KeychainStore.get) {
    self.settings = settings
    self.consent = consent
    self.context = context
    self.apiKey = credential(settings.doubaoAccount(.doubaoApiKey))
    self.appKey = credential(settings.doubaoAccount(.doubaoAppKey))
    self.accessKey = credential(settings.doubaoAccount(.doubaoAccessKey))
    super.init(provider: .doubao)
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
        throw NSError(domain: "DoubaoASR", code: -2, userInfo: [NSLocalizedDescriptionKey: L("请先在“设置 › 听写 › 识别”中填写豆包 API Key。", "Enter your Doubao API Key in Settings › Dictation › Recognition first.")])
      }
      req.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
    case .appAndAccessKey:
      guard !appKey.isEmpty && !accessKey.isEmpty else {
        throw NSError(domain: "DoubaoASR", code: -2, userInfo: [NSLocalizedDescriptionKey: L("请先在“设置 › 听写 › 识别”中填写 App Key 与 Access Key。", "Enter your App Key and Access Key in Settings › Dictation › Recognition first.")])
      }
      req.setValue(appKey, forHTTPHeaderField: "X-Api-App-Key")
      req.setValue(accessKey, forHTTPHeaderField: "X-Api-Access-Key")
    }

    try await open(req, service: service, timeout: handshakeTimeout,
                   initial: { .data(try buildFullClientRequestFrame()) }) { [weak self] message in
      switch message {
      case .data(let data): self?.handleServerBinaryFrame(data)
      case .string(let text): self?.parseResponseJSON(Data(text.utf8), isLastPacket: false)
      @unknown default: break
      }
    }
  }

  func sendAudioChunk(_ pcm16kMono: Data) {
    sendAudio(pcm16kMono) { buildAudioFrame(pcm: $0, isLast: false) }
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    try await finishStream(finalChunk, encode: buildAudioFrame)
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

  // MARK: - Frame Encoding (SAUC v3 Binary Protocol)

  func buildFullClientRequestFrame() throws -> Data {
    var requestObj: [String: Any] = [
      "model_name": "bigmodel",
      "enable_itn": true,
      "enable_punc": settings.doubaoAutoPunctuation,
      "enable_ddc": consent.allowsPolish && settings.shouldEnableDoubaoDDC,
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
    let authorized = consent.applying(to: settings)
    let hotwords = authorized.cloudTerms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .prefix(50)
      .map { ["word": $0] }
    // `context` holds words or earlier text, as documented; `speechContext` is nil when words go.
    // Earlier text is dialog history, up to 800 tokens; 150 characters fit.
    var contextObj: [String: Any] = [:]
    if !hotwords.isEmpty {
      contextObj["hotwords"] = hotwords
    } else if let context = authorized.speechContext(context) {
      contextObj = ["context_type": "dialog_ctx", "context_data": [["text": context]]]
    }
    if !contextObj.isEmpty,
       let ctxData = try? JSONSerialization.data(withJSONObject: contextObj),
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

  func handleServerBinaryFrame(_ rawData: Data) {
    let data = rawData.startIndex == 0 ? rawData : Data(rawData)
    guard data.count >= 2 else { return }
    let msgType = (data[1] >> 4) & 0x0F
    let flags = data[1] & 0x0F
    let headerSizeBytes = Int(data[0] & 0x0F) * 4
    guard headerSizeBytes >= 4, headerSizeBytes <= data.count else {
      if msgType == 0x0F || (msgType == 0x09 && flags & 0x02 != 0) {
        fail(URLError(.cannotParseResponse))
      }
      return
    }
    let compression = data[2] & 0x0F
    var offset = headerSizeBytes

    if msgType == 0x0F {
      // Server error frame: [4B error code][4B msg size][utf8 msg]
      guard offset + 8 <= data.count else {
        fail(URLError(.cannotParseResponse))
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
      fail(err)
      return
    }

    guard msgType == 0x09 else { return } // Full Server Response
    let hasSequence = (flags & 0x01) != 0
    let isLast = (flags & 0x02) != 0
    if hasSequence {
      offset += 4
    }
    guard offset + 4 <= data.count else {
      if isLast { fail(URLError(.cannotParseResponse)) }
      return
    }
    let payloadLen = Int(readUInt32BE(data, at: offset))
    offset += 4
    guard payloadLen <= data.count - offset else {
      if isLast { fail(URLError(.cannotParseResponse)) }
      return
    }
    let slice = Data(data[offset..<(offset + payloadLen)])
    let jsonData: Data
    if compression == 0x01 {
      guard let decompressed = GzipCodec.decompress(slice) else {
        if isLast { fail(URLError(.cannotDecodeContentData)) }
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
        fail(URLError(.cannotParseResponse))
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
      // A silent final packet may contain only audio metadata.
      guard resultObj != nil || obj["audio_info"] != nil else {
        fail(URLError(.cannotParseResponse))
        return
      }
      // An empty final text keeps what was already recognized.
      complete {
        .success(ASRResult(text: trimmed.flatMap { $0.isEmpty ? nil : $0 } ?? latestText,
                           serverAudioDurationMs: serverAudioDurationMs))
      }
    }
  }

  private static func parseDurationMs(from value: Any?) -> Int? {
    guard let ms = ASRResult.number(value), (0...86_400_000).contains(ms) else { return nil }
    return Int(ms.rounded())
  }

  private func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
    let b0 = UInt32(data[offset]) << 24
    let b1 = UInt32(data[offset + 1]) << 16
    let b2 = UInt32(data[offset + 2]) << 8
    let b3 = UInt32(data[offset + 3])
    return b0 | b1 | b2 | b3
  }
}
