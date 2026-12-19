import Foundation

@main
enum PreparePinyin {
  static let cache = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
  static let work = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
  static let output = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
  static let fm = FileManager.default

  // Only cache verified downloads. Verify a private snapshot on cache hits too.
  static func asset(_ url: URL, version: String, size: Int64, digest: String) throws -> RemoteAssetInfo {
    let name = url.lastPathComponent
    let stored = cache.appendingPathComponent(name)
    let file = work.appendingPathComponent(name)
    let cached = fm.fileExists(atPath: stored.path)
    if cached {
      let info = try stored.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard info.isRegularFile == true, info.isSymbolicLink == false else {
        throw UpdateArchive.error("Invalid fixture cache entry \(name)")
      }
      try fm.copyItem(at: stored, to: file)
    } else {
      print("Downloading \(name) (\(size) bytes)")
      let download = Process()
      download.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
      download.arguments = ["-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
                            "--retry", "3", "--max-time", "300", "--max-filesize", String(size),
                            "--output", file.path, url.absoluteString]
      try download.run()
      download.waitUntilExit()
      guard download.terminationStatus == 0 else { throw UpdateArchive.error("Failed to download \(name)") }
    }
    do {
      try UpdateArchive.verify(file, size: size, digest: digest)
    } catch {
      throw UpdateArchive.error("Invalid \(name) for \(version). \(error.localizedDescription)")
    }
    if !cached {
      let temp = cache.appendingPathComponent(UUID().uuidString)
      defer { try? fm.removeItem(at: temp) }
      try fm.copyItem(at: file, to: temp)
      guard rename(temp.path, stored.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    print("Verified \(name) \(version) \(digest)")
    return RemoteAssetInfo(versionLabel: version, updatedAt: Date(), downloadURL: file,
                           sizeBytes: size, releasePageURL: nil, digest: digest)
  }

  static func install(_ name: String, scheme: PinyinScheme, files: [(CloudUpdateKind, RemoteAssetInfo)]) throws {
    let home = work.appendingPathComponent(name)
    let root = home.appendingPathComponent("Library/Rime")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    try RimeConfigManager.emptyPersonal.write(to: root.appendingPathComponent("personal.dict.yaml"),
                                              atomically: true, encoding: .utf8)
    var batch = WanxiangInstall(root: root, stage: home.appendingPathComponent("stage"))
    batch.selection = scheme
    for (kind, source) in files {
      try batch.prepare(kind, download: source.downloadURL, asset: source)
    }
    var rollback = WanxiangInstall.Rollback()
    _ = try batch.commit(&rollback, manager: RimeConfigManager(home: home))
    try fm.moveItem(at: root, to: output.appendingPathComponent(name))
  }

  static func main() {
    do { try prepare() }
    catch {
      fputs("Pinyin test fixtures failed. \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }

  static func prepare() throws {
    let tag = URL(string: WanxiangInstall.schemaAPI)!.lastPathComponent
    let base = try asset(URL(string: "https://github.com/amzxyz/rime-wanxiang/releases/download/\(tag)/rime-wanxiang-base.zip")!,
                         version: tag, size: 26_093_027, digest: WanxiangInstall.schemaDigest)
    let model = try asset(URL(string: "https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/\(WanxiangInstall.grammarName)")!,
                          version: "LTS", size: 383_924_268, digest: WanxiangInstall.grammarDigest)
    let ice = try asset(IcePinyin.url, version: IcePinyin.version, size: IcePinyin.size, digest: IcePinyin.digest)
    try install("base", scheme: .wanxiang, files: [(.wanxiangSchema, base)])
    try install("with-model", scheme: .wanxiang, files: [(.wanxiangSchema, base), (.wanxiangGrammar, model)])
    try install("momonga_ice", scheme: .ice, files: [(.icePinyin, ice)])
  }
}
