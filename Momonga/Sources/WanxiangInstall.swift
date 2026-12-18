import Foundation

/// Only reviewed releases may supply executable Lua or a new grammar model.
/// Nightly releases are restricted to known data tables.
struct WanxiangInstall: Sendable {
  static let schemaAPI = "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/tags/v18.4.1"
  static let schemaDigest = "sha256:505f97a4cf66fc53a309c94107e76cec276492d0539b81f5ae189421d842b6de"
  static let grammarDigest = "sha256:8faf066988a00fdd31e0d80f231e0b8db8ea78f3412b3214c700fd3ebb53af0e"
  static let grammarName = "wanxiang-lts-zh-hans.gram"
  static let tables = Set(["abbrev", "cuoyin", "diming", "duoyin", "en", "jichu", "mingren", "mixed",
                           "t9_abbrev", "yiren", "zi"].map { $0 + ".dict.yaml" })

  let root: URL
  let stage: URL
  var files: [String: URL] = [:]
  var hasSchema = false
  var nightlyDate: Date?
  var grammarDate: Date?

  private static func schemaFile(_ path: String) -> Bool {
    if ["version.txt", "default.yaml", "custom_phrase.dict.yaml"].contains(path) { return true }
    if path.hasPrefix("wanxiang"), path.hasSuffix(".yaml"), !path.contains("/"), !path.hasSuffix(".custom.yaml") { return true }
    let parts = path.split(separator: "/")
    switch parts.count {
    case 2:
      return (parts[0] == "dicts" && tables.contains(String(parts[1])))
        || (path.hasPrefix("opencc/wanxiang_") && path.hasSuffix(".json"))
    case 3:
      if path.hasPrefix("lua/wanxiang/") { return path.hasSuffix(".lua") }
      if path.hasPrefix("lua/data/") { return path.hasSuffix(".txt") || path.hasSuffix(".bin") }
      if path.hasPrefix("opencc/wanxiang/") { return path.hasSuffix(".ocd2") || path.hasSuffix(".txt") }
      return false
    default: return false
    }
  }

  mutating func prepare(_ kind: CloudUpdateKind, download: URL, asset: RemoteAssetInfo) throws {
    let dir = stage.appendingPathComponent(kind.rawValue)
    let invalid = UpdateArchive.error(L("万象更新清单不匹配，请检查版本", "Wanxiang update manifest mismatch"))
    switch kind {
    case .wanxiangDicts:
      let paths = try UpdateArchive.extract(download, to: dir, maxBytes: 256 << 20, maxEntries: 64) {
        guard Self.tables.contains($0) else { throw invalid }
        return true
      }
      guard Set(paths) == Self.tables, let date = asset.updatedAt else { throw invalid }
      for path in paths { files["dicts/" + path] = dir.appendingPathComponent(path) }
      nightlyDate = date
    case .wanxiangSchema:
      guard asset.digest == Self.schemaDigest else { throw invalid }
      let paths = try UpdateArchive.extract(download, to: dir, maxBytes: 256 << 20, maxEntries: 512, allow: Self.schemaFile)
      let version = try String(contentsOf: dir.appendingPathComponent("version.txt"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard paths.contains("wanxiang.schema.yaml"), paths.contains("wanxiang.dict.yaml"),
            paths.contains("custom_phrase.dict.yaml"), asset.versionLabel == "v" + version else { throw invalid }
      for path in paths {
        // The nightly channel owns existing tables. Schema updates only seed missing ones.
        if path.hasPrefix("dicts/"), files[path] != nil { continue }
        files[path] = dir.appendingPathComponent(path)
      }
      hasSchema = true
    case .wanxiangGrammar:
      guard asset.digest == Self.grammarDigest, let date = asset.updatedAt else { throw invalid }
      files[Self.grammarName] = download
      grammarDate = date
    case .momongaApp: throw invalid
    }
  }

  private func validateDestination(_ path: String) throws {
    var url = root
    for component in [""] + path.components(separatedBy: "/") {
      if !component.isEmpty { url.appendPathComponent(component) }
      var status = stat()
      if lstat(url.path, &status) == 0 {
        let expected = url.path == root.appendingPathComponent(path).path ? S_IFREG : S_IFDIR
        guard status.st_mode & S_IFMT == expected else {
          throw UpdateArchive.error(L("更新目标含有链接或无效文件", "Linked or invalid update destination"))
        }
      } else if errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
  }

  struct Rollback: Sendable {
    var backups: [(target: URL, old: URL?)] = []

    func restore() throws {
      let fm = FileManager.default
      var failed = false
      for (target, old) in backups.reversed() {
        do {
          if let old {
            try WanxiangInstall.replace(old, target)
          } else if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
          }
        } catch { failed = true }
      }
      if failed { throw UpdateArchive.error(L("还原失败，已保留备份目录", "Rollback failed. Backups retained.")) }
    }
  }

  private static func replace(_ src: URL, _ dst: URL) throws {
    let fm = FileManager.default
    let parent = dst.deletingLastPathComponent()
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    let tmp = parent.appendingPathComponent(".momonga-" + UUID().uuidString)
    defer { try? fm.removeItem(at: tmp) }
    try fm.copyItem(at: src, to: tmp)
    guard rename(tmp.path, dst.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }

  func commit(_ rollback: inout Rollback) throws -> [String: String] {
    let fm = FileManager.default
    let backup = stage.appendingPathComponent("backup")
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    var entries = files
    for path in entries.keys {
      try validateDestination(path)
      let seed = path == "custom_phrase.dict.yaml" || path.hasPrefix("opencc/wanxiang/Custom_")
        || path == "lua/data/predict.userdb.txt" || (path.hasPrefix("dicts/") && nightlyDate == nil)
      if seed && fm.fileExists(atPath: root.appendingPathComponent(path).path) { entries[path] = nil }
    }
    if hasSchema { try validateDestination("personal.dict.yaml") }
    for path in entries.keys.sorted() {
      let dst = root.appendingPathComponent(path)
      var old: URL?
      if fm.fileExists(atPath: dst.path) {
        let saved = backup.appendingPathComponent(path)
        try fm.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: dst, to: saved)
        old = saved
      }
      try Self.replace(entries[path]!, dst)
      rollback.backups.append((dst, old))
    }
    if hasSchema {
      let personal = root.appendingPathComponent("personal.dict.yaml")
      if !fm.fileExists(atPath: personal.path) { rollback.backups.append((personal, nil)) }
      try RimeConfigManager.shared.integrateWanxiang(at: root)
    }
    var hashes = [String: String]()
    if nightlyDate != nil {
      for name in Self.tables {
        let relative = "dicts/" + name
        let digest = try UpdateArchive.sha256(root.appendingPathComponent(relative))
        guard let source = files[relative], try UpdateArchive.sha256(source) == digest else {
          throw UpdateArchive.error(L("词典安装校验失败", "Installed dictionary verification failed"))
        }
        hashes[name] = digest
      }
    }
    return hashes
  }
}
