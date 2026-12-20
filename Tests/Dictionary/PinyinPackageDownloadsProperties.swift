import Foundation

@MainActor
enum PinyinPackageDownloadsProperties {
  typealias Downloads = PinyinPackageDownloads

  @MainActor private final class Fixture {
    var assets: [CloudUpdateKind: RemoteAssetInfo] = [:]
    var lookups = 0
    var transfers: [CloudUpdateKind: Int] = [:]
    var failure: (CloudUpdateKind, URLError.Code)?
    var hold = false
    let paused = AsyncStream.makeStream(of: (Downloads.Progress, CheckedContinuation<Void, Never>).self)

    func resolve(_ scheme: PinyinScheme) throws -> Downloads.Packages {
      lookups += 1
      if lookups == 1 { throw URLError(.timedOut) }
      return scheme.steps(installed: false, downloadGrammar: false).map { ($0, assets[$0]!) }
    }

    func fetch(_ asset: RemoteAssetInfo, to url: URL, progress: @escaping Downloads.Progress) async throws {
      let kind = CloudUpdateKind(rawValue: asset.versionLabel)!
      transfers[kind, default: 0] += 1
      progress(asset.sizeBytes / 2, asset.sizeBytes)
      progress(1, asset.sizeBytes)
      if hold {
        await withCheckedContinuation { paused.continuation.yield((progress, $0)) }
      }
      if let failure, failure.0 == kind { throw URLError(failure.1) }
      try Data(repeating: 7, count: Int(asset.sizeBytes)).write(to: url, options: .withoutOverwriting)
    }
  }

  static func run(home: URL) async throws {
    let fixture = Fixture()
    let root = home.appendingPathComponent("preload-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("fixture")
    for kind in [CloudUpdateKind.wanxiangSchema, .wanxiangDicts, .icePinyin] {
      let count = kind == .wanxiangDicts ? 24 : 8
      try Data(repeating: 7, count: count).write(to: source)
      fixture.assets[kind] = RemoteAssetInfo(versionLabel: kind.rawValue, updatedAt: nil,
        downloadURL: URL(string: "https://example.invalid/" + kind.rawValue)!,
        sizeBytes: Int64(count), releasePageURL: nil, digest: try UpdateArchive.sha256(source))
    }
    let cache = SchemeArchiveCache(directory: root.appendingPathComponent("cache"))
    let downloads = Downloads(cache: cache, assets: { try await fixture.resolve($0) },
      fetch: { try await fixture.fetch($0, to: $1, progress: $2) })
    var states: [PinyinScheme: [Downloads.State]] = [:]
    downloads.onChange = { states[$0, default: []].append($1) }

    // A metadata timeout is retried. A permanent second-file failure preserves the schema.
    fixture.failure = (.wanxiangDicts, .badServerResponse)
    let first = downloads.start(.wanxiang)
    precondition(downloads.start(.wanxiang) == first)
    do { _ = try await first.value; preconditionFailure() }
    catch let error as URLError { precondition(error.code == .badServerResponse) }
    precondition(fixture.lookups == 2 && fixture.transfers == [.wanxiangSchema: 1, .wanxiangDicts: 1])
    guard case .failed = states[.wanxiang]?.last else { preconditionFailure() }
    fixture.failure = nil
    states.removeAll()
    let completed = try await downloads.start(.wanxiang).value
    precondition(completed.count == 2 && fixture.transfers == [.wanxiangSchema: 1, .wanxiangDicts: 2])
    precondition(states[.wanxiang] == [.fetching(nil), .fetching(0.25), .fetching(0.625), .fetching(0.99), .ready])
    _ = try await downloads.start(.wanxiang).value
    precondition(fixture.lookups == 4 && fixture.transfers == [.wanxiangSchema: 1, .wanxiangDicts: 2])

    // A broken network has a finite retry budget and produces one terminal notification.
    fixture.failure = (.icePinyin, .networkConnectionLost)
    do { _ = try await downloads.start(.ice).value; preconditionFailure() }
    catch let error as URLError { precondition(error.code == .networkConnectionLost) }
    precondition(fixture.transfers[.icePinyin] == 3 && states[.ice]?.count == 3)
    guard case .failed = states[.ice]?.last else { preconditionFailure() }

    // Deliberately complete a cancelled transport after its replacement has started.
    fixture.failure = nil
    fixture.hold = true
    var held = fixture.paused.stream.makeAsyncIterator()
    let timeout = Task {
      try await Task.sleep(for: .seconds(5))
      fixture.paused.continuation.finish()
    }
    defer { timeout.cancel() }
    let obsolete = downloads.start(.ice)
    guard let (oldProgress, resumeOld) = await held.next() else { preconditionFailure("Download did not start") }
    downloads.cancel(.ice)
    states.removeAll()
    let replacement = downloads.start(.ice)
    guard let (_, resumeNew) = await held.next() else { preconditionFailure("Replacement did not start") }
    fixture.hold = false
    let snapshot = states[.ice]
    oldProgress(Int64.max, 8)
    resumeOld.resume()
    do { _ = try await obsolete.value; preconditionFailure() } catch is CancellationError {}
    precondition(states[.ice] == snapshot && downloads.start(.ice) == replacement)
    precondition(!FileManager.default.fileExists(atPath: cache.directory.appendingPathComponent("icePinyin.zip").path))
    _ = try await downloads.start(.wanxiang).value
    precondition(states[.wanxiang]?.last == .ready && states[.ice] == snapshot)
    resumeNew.resume()
    _ = try await replacement.value
    oldProgress(Int64.max, 8)
    precondition(states[.ice]?.last == .ready)
    let pending = PinyinScheme.allCases.map { downloads.start($0) }
    downloads.cancelAll()
    for task in pending {
      do { _ = try await task.value; preconditionFailure() } catch is CancellationError {}
    }
    print("Scheme downloads: coalescing, progress, bounded retries, cancellation and cache reuse passed")
  }
}
