import Foundation

enum Download {
  typealias Progress = @Sendable (Int64, Int64) -> Void
  /// Give up when the speed over the first `after` seconds stays below `below` bytes per second.
  struct Slow: Equatable {
    let below: Double
    let after: TimeInterval
  }
  /// Fetches one source into `destination`: (source, destination, size, when to give up for
  /// slowness, or nil for never, progress).
  typealias Fetch = (URL, URL, Int64, Slow?, @escaping Progress) async throws -> Void
  /// Files smaller than this never switch sources for slowness.
  static let comparedFrom: Int64 = 5_000_000

  static var invalid: NSError {
    UpdateArchive.error(L("下载的文件和预期不一致，请稍后再试。", "The downloaded file isn’t what Momonga expects. Try again later."))
  }

  /// The streaming downloader with `trusted` hosts. A partial file stays between sources and the
  /// caller decides what happens to it.
  static func stream(trusted: @escaping @Sendable (URL?) -> Bool) -> Fetch {
    { url, destination, size, slow, progress in
      try await StreamingFileDownloader(expectedSize: size, slowerThan: slow?.below, slowWindow: slow?.after ?? 10,
                                        trusted: trusted)
        .download(from: url, to: destination, keep: true, onProgress: progress)
    }
  }

  /// One file with a known size and digest, from the first source that delivers exactly those
  /// bytes. A source that fails, sends no first byte for 10 s or sends other bytes hands over to
  /// the next one. For a file of `comparedFrom` bytes or more, so does one slower than
  /// `slowBytesPerSecond` over its first 10 s; the next one then has about 5 s to beat it, and the
  /// faster of the two finishes the file, without switching again. A connection that is cut continues from the same source first (`StreamingFileDownloader`).
  /// What arrived is continued by the next source, which the digest makes safe; if the joined file
  /// doesn't match, that source starts again from zero, so wrong bytes are never kept. Offline,
  /// the first failure is the answer. With `keep`, a failed download leaves its partial file for
  /// the next call. Returns the index of the source that delivered.
  @discardableResult
  static func file(from sources: [URL], to destination: URL, size: Int64, digest: String, keep: Bool = false,
                   comparedFrom: Int64 = comparedFrom, fetch: Fetch,
                   onProgress: @escaping Progress = { _, _ in }) async throws -> Int {
    let fm = FileManager.default
    let partial = destination.appendingPathExtension("part")
    func partialSize() -> Int64 { ((try? fm.attributesOfItem(atPath: partial.path))?[.size] as? Int64) ?? 0 }
    defer { if !keep { try? fm.removeItem(at: partial) } }
    var failure: Error = invalid
    var fastestSlow: (index: Int, rate: Double)?
    var plan = Array(sources.indices)
    var final = false
    var step = 0
    while step < plan.count {
      let index = plan[step]
      step += 1
      let slow: Slow? = final || size < comparedFrom ? nil
        : index < sources.count - 1 ? Slow(below: StreamingFileDownloader.slowBytesPerSecond, after: 10)
        : fastestSlow.map { Slow(below: $0.rate, after: 5) }
      // A continued file that doesn't match gets one more try from zero from the same source.
      for _ in 0..<2 {
        let continued = partialSize() > 0
        do {
          try await fetch(sources[index], destination, size, slow, onProgress)
        } catch is CancellationError {
          throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
          throw CancellationError()
        } catch let error as URLError where error.code == .notConnectedToInternet {
          throw error
        } catch let slow as StreamingFileDownloader.TooSlow {
          if slow.bytesPerSecond > fastestSlow?.rate ?? -1 { fastestSlow = (index, slow.bytesPerSecond) }
          failure = slow
          break
        } catch {
          failure = error
          break
        }
        do {
          try await Task.detached { try UpdateArchive.verify(destination, size: size, digest: digest) }.value
          return index
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          try? fm.removeItem(at: destination)
          failure = invalid
          if !continued { break }
        }
      }
      // Every source was tried: the fastest slow one finishes the file.
      if step == plan.count, !final, let fastestSlow {
        plan.append(fastestSlow.index)
        final = true
      }
    }
    throw failure
  }

  /// What `operation` returns, or `URLError(.timedOut)` once `seconds` have passed.
  static func within<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask { try await operation() }
      group.addTask {
        try await Task.sleep(for: .seconds(seconds))
        throw URLError(.timedOut)
      }
      defer { group.cancelAll() }
      return try await group.next()!
    }
  }

  /// A small document such as a release list, at most `limit` bytes, from a trusted host.
  static func data(from url: URL, limit: Int, timeout: TimeInterval = 10, headers: [String: String] = [:],
                   trusted: @escaping @Sendable (URL?) -> Bool) async throws -> Data {
    guard trusted(url) else { throw invalid }
    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.setValue("Momonga/1.2", forHTTPHeaderField: "User-Agent")
    for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
    let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: Redirects(trusted: trusted))
    // A refused redirect arrives as the redirect itself.
    guard let http = response as? HTTPURLResponse, trusted(http.url), !(300...399).contains(http.statusCode) else {
      throw invalid
    }
    guard (200...299).contains(http.statusCode) else {
      if [502, 503, 504].contains(http.statusCode) { throw URLError(.resourceUnavailable) }
      throw NSError(domain: "MomongaUpdater", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey:
        L("下载失败 (HTTP \(http.statusCode))", "Download failed (HTTP \(http.statusCode))")])
    }
    guard http.expectedContentLength <= limit else { throw invalid }
    var data = Data()
    for try await byte in bytes {
      data.append(byte)
      if data.count > limit { throw invalid }
    }
    return data
  }

  private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let trusted: @Sendable (URL?) -> Bool
    init(trusted: @escaping @Sendable (URL?) -> Bool) { self.trusted = trusted }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
      completionHandler(trusted(request.url) ? request : nil)
    }
  }
}

// MARK: - Resumable Streaming Downloader

/// Streams one file to `<destination>.part` and moves it into place once it has the expected size.
/// A connection that drops after delivering bytes continues from what is on disk with a range
/// request, while it keeps making progress within `patience`, so sleep or a Wi-Fi change costs only
/// what was in flight. A request fails after `idleTimeout` seconds without data; there is no
/// overall time limit. With `slowerThan`, a source that sends nothing for 10 s, or whose speed
/// over `slowWindow` stays below that many bytes per second, fails early with `TooSlow` so the
/// caller can switch to the next one. An answer that ends early without an error is a cut too. The partial file
/// never outlives the call, unless `keep` is set: then a partial file from an earlier call is
/// continued, and one that fails stays for the next. Every address on the way, redirects
/// included, must be `trusted`.
final class StreamingFileDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  static let idleTimeout: TimeInterval = 30
  static let impatientTimeout: TimeInterval = 10
  /// Below this, the next source is tried. Outside mainland China ModelScope can be this slow
  /// while GitHub and Hugging Face are fast; inside it, ModelScope is well above it.
  static let slowBytesPerSecond: Double = 1_000_000

  struct TooSlow: LocalizedError {
    let bytesPerSecond: Double
    var errorDescription: String? { L("下载速度过慢", "Download too slow") }
  }

  /// Downloads stay on HTTPS; the tests use a plain server on this Mac.
  static let https: @Sendable (URL?) -> Bool = { url in
    #if MOMONGA_TESTS
    if url?.scheme == "http" && url?.host == "127.0.0.1" { return true }
    #endif
    return url?.scheme == "https"
  }

  private let expectedSize: Int64
  private let slowerThan: Double?
  private let slowWindow: TimeInterval
  private let patience: TimeInterval
  private let trusted: @Sendable (URL?) -> Bool

  init(expectedSize: Int64, slowerThan: Double?, slowWindow: TimeInterval = 10, patience: TimeInterval = 120,
       trusted: @escaping @Sendable (URL?) -> Bool = StreamingFileDownloader.https) {
    self.expectedSize = expectedSize
    self.slowerThan = slowerThan
    self.slowWindow = slowWindow
    self.patience = patience
    self.trusted = trusted
  }

  convenience init(expectedSize: Int64, giveUpWhenSlow: Bool, slowWindow: TimeInterval = 10) {
    self.init(expectedSize: expectedSize, slowerThan: giveUpWhenSlow ? Self.slowBytesPerSecond : nil, slowWindow: slowWindow)
  }

  private let lock = NSLock()
  private var cancelled = false
  private var task: URLSessionDataTask?
  private var continuation: CheckedContinuation<Void, Error>?
  private var failure: Error?
  private var handle: FileHandle?
  private var written: Int64 = 0
  private var attemptStart = Date()
  private var attemptBytes: Int64 = 0
  private var onProgress: (@Sendable (Int64, Int64) -> Void)?

  func download(
    from url: URL,
    to destination: URL,
    keep: Bool = false,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    let fm = FileManager.default
    let partial = destination.appendingPathExtension("part")
    let kept = keep ? ((try? fm.attributesOfItem(atPath: partial.path))?[.size] as? Int64) ?? -1 : -1
    if kept < 0 || kept > expectedSize {
      try? fm.removeItem(at: partial)
      guard fm.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        throw Download.invalid
      }
    }
    defer { if !keep { try? fm.removeItem(at: partial) } }
    guard trusted(url) else { throw Download.invalid }
    self.onProgress = onProgress
    let start = max(kept, 0)
    lock.withLock { written = start }
    var lastProgress = Date()
    var shortAnswers = 0
    while start < expectedSize {
      let before = lock.withLock { written }
      do {
        try await attempt(url, partial: partial)
        let now = lock.withLock { written }
        if now >= expectedSize { break }
        // It ended early without an error: continue while each answer brings more.
        shortAnswers += 1
        guard now > before, shortAnswers <= 5 else { break }
        lastProgress = Date()
      } catch let error as URLError {
        let now = lock.withLock { written }
        if now > before { lastProgress = Date() }
        // A source that never delivered is unreachable: say so at once instead of waiting.
        guard now > start, Date().timeIntervalSince(lastProgress) < patience else { throw error }
        try await Task.sleep(for: .seconds(2))
      }
    }
    guard lock.withLock({ written }) == expectedSize else { throw Download.invalid }
    try? fm.removeItem(at: destination)
    try fm.moveItem(at: partial, to: destination)
  }

  private func attempt(_ url: URL, partial: URL) async throws {
    let file = try FileHandle(forWritingTo: partial)
    defer { try? file.close() }
    let offset = Int64(try file.seekToEnd())
    var request = URLRequest(url: url)
    request.setValue("Momonga/1.2", forHTTPHeaderField: "User-Agent")
    if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = slowerThan == nil ? Self.idleTimeout : Self.impatientTimeout
    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        lock.lock()
        if cancelled {
          lock.unlock()
          cont.resume(throwing: CancellationError())
          return
        }
        continuation = cont
        failure = nil
        handle = file
        written = offset
        attemptStart = Date()
        attemptBytes = 0
        let task = session.dataTask(with: request)
        self.task = task
        lock.unlock()
        task.resume()
      }
    } onCancel: {
      self.cancel()
    }
  }

  func cancel() {
    let task = lock.withLock { () -> URLSessionDataTask? in
      cancelled = true
      return self.task
    }
    task?.cancel()
  }

  private func stop(_ task: URLSessionTask, _ error: Error) {
    lock.withLock { if failure == nil { failure = error } }
    task.cancel()
  }

  private static func rangeStart(_ response: HTTPURLResponse) -> Int64? {
    guard let range = response.value(forHTTPHeaderField: "Content-Range"), range.hasPrefix("bytes ") else { return nil }
    return Int64(range.dropFirst(6).prefix { $0 != "-" })
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    guard trusted(request.url) else {
      stop(task, Download.invalid)
      return completionHandler(nil)
    }
    completionHandler(request)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse, trusted(http.url) else {
      stop(dataTask, Download.invalid)
      return completionHandler(.cancel)
    }
    let offset = lock.withLock { written }
    if http.statusCode == 200 {
      // The whole file is coming again: start it over.
      do { try lock.withLock { try handle?.truncate(atOffset: 0); written = 0 } }
      catch {
        stop(dataTask, error)
        return completionHandler(.cancel)
      }
    } else if http.statusCode != 206 || Self.rangeStart(http) != offset {
      let error = [502, 503, 504].contains(http.statusCode) ? URLError(.resourceUnavailable) as Error
        : UpdateArchive.downloadError(status: http.statusCode, received: 0, total: 0, limit: expectedSize,
                                      domain: "MomongaUpdater", oversized: Download.invalid) ?? Download.invalid
      stop(dataTask, error)
      return completionHandler(.cancel)
    }
    // A length that doesn't end exactly at the expected size is another file: stop before its body.
    let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
    let end = lock.withLock({ written }) + http.expectedContentLength
    guard http.expectedContentLength < 0 || end == expectedSize, total == nil || total == expectedSize else {
      stop(dataTask, Download.invalid)
      return completionHandler(.cancel)
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let file = lock.withLock { handle }
    do { try file?.write(contentsOf: data) }
    catch { return stop(dataTask, error) }
    let (total, slow) = lock.withLock { () -> (Int64, Double?) in
      written += Int64(data.count)
      attemptBytes += Int64(data.count)
      let elapsed = Date().timeIntervalSince(attemptStart)
      let rate = Double(attemptBytes) / max(elapsed, 0.001)
      guard let slowerThan, elapsed >= slowWindow, rate < slowerThan else { return (written, nil) }
      return (written, rate)
    }
    if total > expectedSize { return stop(dataTask, Download.invalid) }
    if let slow { return stop(dataTask, TooSlow(bytesPerSecond: slow)) }
    onProgress?(total, expectedSize)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let (cont, failure, cancelled) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?, Bool) in
      defer {
        continuation = nil
        self.task = nil
        handle = nil
      }
      return (continuation, self.failure, self.cancelled)
    }
    if cancelled { cont?.resume(throwing: CancellationError()) }
    else if let failure { cont?.resume(throwing: failure) }
    else if let error { cont?.resume(throwing: error) }
    else { cont?.resume() }
  }
}
