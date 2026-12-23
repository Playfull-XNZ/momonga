import Foundation

/// A single streaming request. Transport state and provider transcript updates
/// share the same lock. Never resume a continuation or call the client under it.
class WebSocketASRSession: ServiceTransport, URLSessionWebSocketDelegate, @unchecked Sendable {
  enum Provider: String {
    case doubao = "DoubaoASR"
    case dashscope = "DashScopeASR"
  }

  var onPartialText: ((String) -> Void)?
  var onError: ((Error) -> Void)?

  let lock = NSLock()
  private(set) var isCancelled = false
  var isFinished: Bool { terminal != nil }
  private let provider: Provider
  private enum Phase { case idle, opening, ready, finishing }
  private var phase: Phase = .idle
  private var session: URLSession?
  private var task: URLSessionWebSocketTask?
  private var receiveLoopActive = false
  private var openContinuation: CheckedContinuation<Void, Error>?
  private var terminal: Result<ASRResult, Error>?
  private var waiters: [CheckedContinuation<ASRResult, Error>] = []
  /// The developer edition's record of the dictation this stream belongs to.
  private let devRecord = DeveloperArchive.shared.current
  private var devOpened = Date()

  init(provider: Provider) {
    self.provider = provider
    super.init()
  }

  func open(
    _ request: URLRequest, service: ServiceEndpoint, timeout: TimeInterval,
    initial: () throws -> URLSessionWebSocketTask.Message,
    receive: @escaping @Sendable (URLSessionWebSocketTask.Message) -> Void
  ) async throws {
    // Reserve this single-use session before creating a socket. A second start
    // must never run cleanup on the connection belonging to the first caller.
    try lock.withLock {
      guard phase == .idle, !isCancelled, !isFinished else { throw CancellationError() }
      phase = .opening
    }
    let config = ServiceTransport.ephemeralConfiguration(for: service, requestTimeout: 15, resourceTimeout: 240)
    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    let socket = session.webSocketTask(with: request)
    devOpened = Date()
    DeveloperArchive.shared.noteSecrets(of: request)
    devLog("network", "WebSocket \(provider.rawValue) open \(request.url?.host ?? "?")\(request.url?.path ?? "")")
    do {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
          let accepted = lock.withLock {
            guard !isCancelled, !isFinished else { return false }
            self.session = session
            task = socket
            openContinuation = cont
            return true
          }
          guard accepted else {
            session.invalidateAndCancel()
            cont.resume(throwing: CancellationError())
            return
          }
          socket.resume()
          DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.resolveOpen(.failure(URLError(.timedOut)))
          }
        }
      } onCancel: { [weak self] in
        self?.cancel()
      }

      // Register the receive loop before sending so immediate errors and task-started are visible.
      startReceiveLoop(receive)
      // Sharing can be revoked during the handshake. Build the first packet only now.
      try await send(initial(), using: socket)
      if provider == .doubao { try markReady() }
    } catch {
      cleanup()
      throw error
    }
  }

  private func startReceiveLoop(_ receive: @escaping @Sendable (URLSessionWebSocketTask.Message) -> Void) {
    let socket = lock.withLock { () -> URLSessionWebSocketTask? in
      receiveLoopActive = !isCancelled && !isFinished && task != nil
      return receiveLoopActive ? task : nil
    }
    socket?.receive { [weak self] result in
      guard let self else { return }
      switch result {
      case .failure(let error):
        self.lock.withLock { self.receiveLoopActive = false }
        self.startupFailed(error)
        self.fail(error)
      case .success(let message):
        if let record = self.devRecord {
          switch message {
          case .string(let text): record.reply(text)
          case .data(let data): record.reply("<binary \(data.count) bytes> " + String(decoding: (GzipCodec.decompress(data.dropFirst(min(12, data.count))) ?? Data()).prefix(64 * 1024), as: UTF8.self))
          @unknown default: break
          }
        }
        receive(message)
        self.startReceiveLoop(receive)
      }
    }
  }

  func markReady() throws {
    try lock.withLock {
      if case .failure(let error) = resultLocked() { throw error }
      phase = .ready
    }
  }

  func sendAudio(_ pcm: Data, encode: (Data) -> Data) {
    guard !pcm.isEmpty else { return }
    let socket = lock.withLock { !isCancelled && !isFinished && phase == .ready ? task : nil }
    socket?.send(.data(encode(pcm))) { [weak self] error in
      if let error { self?.fail(error) }
    }
  }

  // Doubao flags its last audio packet, including empty audio. DashScope
  // sends only nonempty audio packets, followed by a separate finish command.
  func finishStream(
    _ finalChunk: Data, encode: (Data, Bool) -> Data,
    finishCommand: (() throws -> String)? = nil
  ) async throws -> ASRResult {
    // Only the owner sends the terminal packet. Overlapping finish calls
    // observe that result without closing the socket underneath the sender.
    let (early, socket) = try lock.withLock { () -> (Result<ASRResult, Error>?, URLSessionWebSocketTask?) in
      if let result = resultLocked() {
        phase = .finishing
        return (result, nil)
      }
      if phase == .finishing { return (nil, nil) }
      guard phase == .ready, let task else { throw URLError(.notConnectedToInternet) }
      phase = .finishing
      return (nil, task)
    }
    if let early {
      cleanup()
      return try early.get()
    }
    guard let socket else { return try await waitForFinal(timeout: 21) }
    defer { cleanup() }

    let deadline = ProcessInfo.processInfo.systemUptime + 20
    func sendPacket(_ packet: URLSessionWebSocketTask.Message) async throws {
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      guard remaining > 0 else { throw URLError(.timedOut) }
      try await send(packet, using: socket, timeout: min(6, remaining))
    }

    do {
      var remaining = finalChunk
      let chunkSize = 6400 // 200 ms at 16 kHz, 16-bit mono
      while remaining.count > chunkSize {
        try await sendPacket(.data(encode(remaining.prefix(chunkSize), false)))
        remaining = remaining.dropFirst(chunkSize)
      }
      if let finishCommand {
        if !remaining.isEmpty { try await sendPacket(.data(encode(remaining, false))) }
        try await sendPacket(.string(try finishCommand()))
      } else {
        try await sendPacket(.data(encode(remaining, true)))
      }
    } catch {
      if Task.isCancelled || error is CancellationError { cancel() }
      else { fail(error) }
      return try await waitForFinal()
    }

    return try await waitForFinal(timeout: max(1, min(15, deadline - ProcessInfo.processInfo.systemUptime)))
  }

  private func resultLocked() -> Result<ASRResult, Error>? {
    isCancelled ? .failure(CancellationError()) : terminal
  }

  func waitForFinal(timeout: TimeInterval = 15) async throws -> ASRResult {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let early = lock.withLock {
          let result = resultLocked()
          if result == nil { waiters.append(continuation) }
          return result
        }
        if let early {
          continuation.resume(with: early)
          return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
          self?.fail(URLError(.timedOut))
        }
      }
    } onCancel: { [weak self] in
      self?.cancel()
    }
  }

  func fail(_ error: Error) {
    complete { .failure(error) }
  }

  func complete(_ makeResultLocked: () -> Result<ASRResult, Error>) {
    lock.lock()
    guard !isFinished else {
      lock.unlock()
      return
    }
    let result = isCancelled ? .failure(CancellationError()) : makeResultLocked()
    terminal = result
    let pending = waiters
    waiters = []
    let notify = pending.isEmpty && !isCancelled && phase != .finishing
    lock.unlock()

    for continuation in pending { continuation.resume(with: result) }
    if notify, case .failure(let error) = result, !(error is CancellationError) {
      DispatchQueue.main.async { [weak self] in
        guard let self, self.lock.withLock({ !self.isCancelled && self.phase != .finishing }) else { return }
        self.onError?(error)
      }
    }
  }

  // DashScope has an additional task-started acknowledgement after the WebSocket handshake.
  func startupFailed(_ error: Error) {}

  private func resolveOpen(_ result: Result<Void, Error>) {
    let pending = lock.withLock {
      defer { openContinuation = nil }
      return openContinuation
    }
    pending?.resume(with: result)
  }

  func cancel() {
    lock.withLock { isCancelled = true }
    let error = CancellationError()
    resolveOpen(.failure(error))
    startupFailed(error)
    fail(error)
    cleanup()
  }

  func cleanup() {
    let (socket, session) = lock.withLock {
      defer { task = nil; self.session = nil }
      return (task, self.session)
    }
    socket?.cancel(with: .normalClosure, reason: nil)
    session?.invalidateAndCancel()
  }

  func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
    let ms = Int(Date().timeIntervalSince(devOpened) * 1000)
    devLog("network", "WebSocket \(provider.rawValue) connected \(ms)ms")
    devRecord?.merge("recognition", ["connect_ms": ms])
    resolveOpen(.success(()))
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
    reason: Data?
  ) {
    let detail = reason.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let suffix = detail.isEmpty ? "" : L("：\(detail)", ": \(detail)")
    let message = L("识别连接已关闭（\(closeCode.rawValue)）\(suffix)", "Recognition connection closed (\(closeCode.rawValue))\(suffix)")
    closed(NSError(domain: provider.rawValue, code: closeCode.rawValue, userInfo: [NSLocalizedDescriptionKey: message]))
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error {
      var detail = error.localizedDescription
      if let http = task.response as? HTTPURLResponse {
        let (header, label) = provider == .doubao ? ("X-Tt-Logid", "Logid") : ("X-Request-Id", "Request-Id")
        let id = http.value(forHTTPHeaderField: header) ?? ""
        detail = "HTTP \(http.statusCode)" + (id.isEmpty ? "" : " (\(label): \(id))") + " — \(detail)"
      }
      closed(NSError(domain: provider.rawValue, code: -3, userInfo: [NSLocalizedDescriptionKey: detail]))
    } else if provider == .doubao {
      let info = [NSLocalizedDescriptionKey: L("服务连接提前断开", "Connection closed unexpectedly")]
      closed(NSError(domain: provider.rawValue, code: -3, userInfo: info), finalError: URLError(.networkConnectionLost))
    } else {
      let info = [NSLocalizedDescriptionKey: L("识别连接意外中断", "Recognition connection interrupted")]
      closed(NSError(domain: provider.rawValue, code: -6, userInfo: info))
    }
  }

  private func closed(_ error: Error, finalError: Error? = nil) {
    // Every connection ends here twice, also after a complete result. Only a close before that is news.
    if !lock.withLock({ isFinished }) {
      devLog("network", "WebSocket \(provider.rawValue) closed after \(Int(Date().timeIntervalSince(devOpened) * 1000))ms: \(error.localizedDescription)")
    }
    resolveOpen(.failure(error))
    startupFailed(error)
    // A final frame may still be buffered when the server closes the connection.
    let drain = lock.withLock { receiveLoopActive && !isFinished && !isCancelled }
    if drain {
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { [weak self] in
        self?.fail(finalError ?? error)
      }
    } else {
      fail(finalError ?? error)
    }
  }
}
