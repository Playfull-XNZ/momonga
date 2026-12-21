import Foundation

/// Prepares verified packages independently of an installation or a change of input scheme.
@MainActor
final class PinyinPackageDownloads {
  typealias Packages = [(CloudUpdateKind, RemoteAssetInfo)]
  typealias Progress = @MainActor @Sendable (Int64, Int64) -> Void
  typealias Fetch = @Sendable (RemoteAssetInfo, URL, @escaping Progress) async throws -> Void
  enum State: Equatable { case fetching(Double?), ready, failed(String) }

  private struct Job {
    let id: UUID
    let task: Task<Packages, Error>
    var transfer: UUID?
    var fraction = 0.0
  }

  var onChange: @MainActor (PinyinScheme, State) -> Void = { _, _ in }
  private var jobs: [PinyinScheme: Job] = [:]
  private let cache: SchemeArchiveCache
  private let assets: @Sendable (PinyinScheme) async throws -> Packages
  private let fetch: Fetch

  init(cache: SchemeArchiveCache, assets: @escaping @Sendable (PinyinScheme) async throws -> Packages,
       fetch: @escaping Fetch) {
    self.cache = cache
    self.assets = assets
    self.fetch = fetch
  }

  nonisolated static func failureMessage(_ error: Error) -> String {
    switch (error as? URLError)?.code {
    case .notConnectedToInternet, .networkConnectionLost:
      return L("网络已断开，已下载的文件会保留。联网后可重试。", "You’re offline. Completed downloads are saved. Retry when connected.")
    case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .resourceUnavailable:
      return L("暂时无法连接下载服务器，请稍后重试。", "Can’t reach the download server. Try again later.")
    default:
      return L("未能下载或验证词库，请重试。", "Couldn’t download or verify the Pinyin dictionary. Try again.")
    }
  }

  @discardableResult
  func start(_ scheme: PinyinScheme) -> Task<Packages, Error> {
    if let job = jobs[scheme], !job.task.isCancelled { return job.task }
    let id = UUID()
    let task = Task {
      do {
        let packages = try await download(scheme)
        try Task.checkCancellation()
        guard jobs[scheme]?.id == id else { throw CancellationError() }
        jobs[scheme] = nil
        onChange(scheme, .ready)
        return packages
      } catch {
        guard jobs[scheme]?.id == id else { throw CancellationError() }
        jobs[scheme] = nil
        try Task.checkCancellation()
        onChange(scheme, .failed(Self.failureMessage(error)))
        throw error
      }
    }
    jobs[scheme] = Job(id: id, task: task)
    onChange(scheme, .fetching(nil))
    return task
  }

  func cancel(_ scheme: PinyinScheme) {
    jobs.removeValue(forKey: scheme)?.task.cancel()
  }

  func cancelAll() {
    for scheme in PinyinScheme.allCases { cancel(scheme) }
  }

  private func download(_ scheme: PinyinScheme) async throws -> Packages {
    let packages = try await retry { try await assets(scheme) }
    try Task.checkCancellation()
    let expected = scheme.steps(installed: false, downloadGrammar: false)
    guard packages.count == expected.count, Set(packages.map { $0.0 }) == Set(expected),
          packages.allSatisfy({ $0.1.sizeBytes > 0 && $0.1.digest != nil }) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let fm = FileManager.default
    let stage = fm.temporaryDirectory.appendingPathComponent("momonga-pinyin-" + UUID().uuidString)
    try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: stage) }
    let total = packages.reduce(0.0) { $0 + Double($1.1.sizeBytes) }
    var completed = 0.0
    for (kind, asset) in packages {
      try Task.checkCancellation()
      let size = Double(asset.sizeBytes)
      if try await !cache.contains(kind, asset: asset) {
        let base = completed
        let downloaded = try await retry {
          // Each attempt has a fresh path and callback token. A late delegate must
          // not advance a retry or a new job started after cancellation.
          let transfer = UUID()
          let destination = stage.appendingPathComponent(transfer.uuidString + ".zip")
          jobs[scheme]?.transfer = transfer
          defer { if jobs[scheme]?.transfer == transfer { jobs[scheme]?.transfer = nil } }
          try await fetch(asset, destination) { [weak self] written, _ in
            guard let self, self.jobs[scheme]?.transfer == transfer, written > 0 else { return }
            self.progress(scheme, (base + min(Double(written), size)) / total)
          }
          return destination
        }
        try Task.checkCancellation()
        try await cache.store(downloaded, for: kind, asset: asset)
      }
      try Task.checkCancellation()
      completed += size
      progress(scheme, completed / total)
    }
    return packages
  }

  private func progress(_ scheme: PinyinScheme, _ value: Double) {
    let fraction = min(value, 0.99)
    guard let job = jobs[scheme], !job.task.isCancelled, fraction > job.fraction else { return }
    jobs[scheme]?.fraction = fraction
    onChange(scheme, .fetching(fraction))
  }

  private func retry<T>(_ action: @MainActor () async throws -> T) async throws -> T {
    var retries = 0
    while true {
      try Task.checkCancellation()
      do { return try await action() }
      catch let error as URLError where retries < 2 {
        switch error.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
             .dnsLookupFailed, .notConnectedToInternet, .resourceUnavailable:
          retries += 1
          try await Task.sleep(for: .milliseconds(400 * retries))
        default: throw error
        }
      }
    }
  }
}
