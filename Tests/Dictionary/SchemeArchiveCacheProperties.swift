import Foundation

enum SchemeArchiveCacheProperties {
  static func run(home: URL) async throws {
    let fm = FileManager.default
    let root = home.appendingPathComponent("archives-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let directory = root.appendingPathComponent("downloads/cache")
    let cache = SchemeArchiveCache(directory: directory)
    let schema = directory.appendingPathComponent("wanxiangSchema.zip")
    let source = root.appendingPathComponent("first.zip")
    let newer = root.appendingPathComponent("next.zip")
    let output = root.appendingPathComponent("stage.zip")
    let a = Data(repeating: 1, count: 1_048_579), b = Data(repeating: 2, count: a.count)
    try a.write(to: source)
    try b.write(to: newer)
    let first = RemoteAssetInfo(versionLabel: "../../unsafe", updatedAt: nil,
      downloadURL: URL(string: "https://example.invalid/releases/other.zip")!,
      sizeBytes: Int64(a.count), releasePageURL: nil, digest: try UpdateArchive.sha256(source))
    var second = first
    second.digest = try UpdateArchive.sha256(newer)

    func check(_ kind: CloudUpdateKind, _ asset: RemoteAssetInfo, expected: Data?) async throws {
      // Recreate the cache between operations, as on a retry after restarting the app.
      let cached = try await cache.contains(kind, asset: asset)
      precondition(cached == (expected != nil) && !fm.fileExists(atPath: output.path))
      let found = try await SchemeArchiveCache(directory: directory).materialize(kind, asset: asset, at: output)
      precondition(found == (expected != nil))
      if let expected {
        let actual = try Data(contentsOf: output)
        precondition(actual == expected)
        try fm.removeItem(at: output)
      } else {
        precondition(!fm.fileExists(atPath: output.path))
      }
    }

    // First installation stopped after the schema. Resume only matching packages.
    try await cache.store(source, for: .wanxiangSchema, asset: first)
    try await check(.wanxiangSchema, first, expected: a)
    try await check(.wanxiangDicts, first, expected: nil)
    try await check(.wanxiangSchema, second, expected: nil)
    for kind in [CloudUpdateKind.wanxiangDicts, .icePinyin, .wanxiangGrammar, .momongaApp, .switchScheme] {
      try await cache.store(source, for: kind, asset: first)
      try await check(kind, first, expected: kind == .icePinyin || kind == .wanxiangDicts ? a : nil)
    }
    let files = try fm.contentsOfDirectory(atPath: directory.path)
    precondition(Set(files) == ["wanxiangSchema.zip", "wanxiangDicts.zip", "icePinyin.zip"])

    // Invalid writes and stale cleanup cannot replace or delete the last valid package.
    do {
      try await cache.store(newer, for: .wanxiangSchema, asset: first)
      preconditionFailure("Mismatched download accepted")
    } catch is CocoaError {}
    try await check(.wanxiangSchema, first, expected: a)
    try await cache.store(newer, for: .wanxiangSchema, asset: second)
    await cache.remove(.wanxiangSchema, asset: first)
    let hit = try await cache.materialize(.wanxiangSchema, asset: second, at: output)
    try a.write(to: schema)
    let staged = try Data(contentsOf: output)
    precondition(hit && staged == b)
    try fm.removeItem(at: output)
    try await check(.wanxiangSchema, second, expected: nil)
    try Data([0]).write(to: schema)
    try await check(.wanxiangSchema, first, expected: nil)
    try await cache.store(source, for: .wanxiangSchema, asset: first)
    var missingDigest = first
    missingDigest.digest = nil
    try await check(.wanxiangSchema, missingDigest, expected: nil)

    // A pre-existing destination and links at either end must leave unrelated files intact.
    try b.write(to: output)
    let overwritten = try await cache.materialize(.wanxiangSchema, asset: first, at: output)
    let preserved = try Data(contentsOf: output)
    precondition(!overwritten && preserved == b)
    try fm.removeItem(at: output)
    try fm.createSymbolicLink(at: output, withDestinationURL: newer)
    let followedOutput = try await cache.materialize(.wanxiangSchema, asset: first, at: output)
    precondition(!followedOutput)
    do {
      try await cache.store(output, for: .wanxiangSchema, asset: second)
      preconditionFailure("Source link followed")
    } catch is CocoaError {}
    try fm.removeItem(at: output)
    try fm.removeItem(at: schema)
    try fm.createSymbolicLink(at: schema, withDestinationURL: source)
    try await check(.wanxiangSchema, first, expected: nil)
    await cache.remove(.wanxiangSchema, asset: first)
    do {
      try await cache.store(newer, for: .wanxiangSchema, asset: second)
      preconditionFailure("Cache link replaced")
    } catch is CocoaError {}
    let link = try fm.destinationOfSymbolicLink(atPath: schema.path)
    precondition(link == source.path)
    try fm.removeItem(at: schema)
    try await cache.store(source, for: .wanxiangSchema, asset: first)
    let alias = root.appendingPathComponent("alias")
    try fm.createSymbolicLink(at: alias, withDestinationURL: directory)
    let redirected = SchemeArchiveCache(directory: alias)
    let followedCache = try await redirected.materialize(.wanxiangSchema, asset: first, at: output)
    precondition(!followedCache)
    let escaped = alias.appendingPathComponent("new-parent/cache")
    do {
      try await SchemeArchiveCache(directory: escaped).store(newer, for: .icePinyin, asset: second)
      preconditionFailure("Created a cache inside an unrelated directory")
    } catch is CocoaError {}
    precondition(!fm.fileExists(atPath: escaped.deletingLastPathComponent().path))
    await redirected.remove(.wanxiangSchema, asset: first)
    do {
      try await redirected.store(newer, for: .wanxiangSchema, asset: second)
      preconditionFailure("Cache directory link followed")
    } catch is CocoaError {}

    let replacement = second
    try await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      do {
        try await cache.store(newer, for: .wanxiangSchema, asset: replacement)
        preconditionFailure("Cancelled store succeeded")
      } catch is CancellationError {}
      do {
        _ = try await cache.materialize(.wanxiangSchema, asset: first, at: output)
        preconditionFailure("Cancelled read treated as a miss")
      } catch is CancellationError {}
      await cache.remove(.wanxiangSchema, asset: first)
    }.value
    try await check(.wanxiangSchema, first, expected: a)
    await cache.remove(.wanxiangSchema, asset: first)
    try await check(.wanxiangSchema, first, expected: nil)
    try await check(.wanxiangDicts, first, expected: a)
    let remaining = try fm.contentsOfDirectory(atPath: directory.path)
    let sourceBytes = try Data(contentsOf: source), newerBytes = try Data(contentsOf: newer)
    precondition(Set(remaining) == ["wanxiangDicts.zip", "icePinyin.zip"] && sourceBytes == a && newerBytes == b)
    print("Scheme archives: interrupted installation, replacement, cancellation and path isolation passed")
  }
}
