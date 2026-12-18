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
  var selection: PinyinScheme?
  var installingIce = false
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
    case .icePinyin:
      let ice = try IcePinyin.prepare(archive: download, at: dir)
      guard files.keys.allSatisfy({ ice[$0] == nil }) else { throw invalid }
      files.merge(ice) { first, _ in first }
      installingIce = true
    case .momongaApp, .switchScheme: throw invalid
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

  private func preparePatches(_ entries: inout [String: URL]) throws {
    let fm = FileManager.default
    func exists(_ path: String) -> Bool {
      entries[path] != nil || fm.fileExists(atPath: root.appendingPathComponent(path).path)
    }
    func edit(_ path: String, transform: (String) throws -> String) throws {
      try validateDestination(path)
      let url = root.appendingPathComponent(path)
      let before = exists(path) ? try String(contentsOf: url, encoding: .utf8) : ""
      let after = try transform(before)
      guard before != after else { return }
      let updated = stage.appendingPathComponent(path)
      try after.write(to: updated, atomically: true, encoding: .utf8)
      // librime records source mtimes at one-second resolution.
      if let previous = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
         previous.timeIntervalSince1970.rounded(.down) >= Date().timeIntervalSince1970.rounded(.down) {
        try fm.setAttributes([.modificationDate: previous.addingTimeInterval(1)], ofItemAtPath: updated.path)
      }
      entries[path] = updated
    }
    if let selection {
      guard exists(selection.id + ".schema.yaml"), exists(selection.id + ".dict.yaml") else {
        throw UpdateArchive.error(L("拼音方案尚未安装", "Pinyin scheme is not installed"))
      }
      try edit("default.custom.yaml", transform: selection.selecting)
    }
    if hasSchema || grammarDate != nil || selection == .wanxiang {
      let installed = exists(Self.grammarName)
      try edit("wanxiang.custom.yaml") { try PinyinScheme.configuringGrammar(in: $0, installed: installed) }
    }
  }

  func commit(_ rollback: inout Rollback, manager: RimeConfigManager = .shared) throws -> [String: String] {
    let fm = FileManager.default
    let backup = stage.appendingPathComponent("backup")
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    var entries = files
    try preparePatches(&entries)
    for path in entries.keys {
      try validateDestination(path)
      let seed = path == "custom_phrase.dict.yaml" || path.hasPrefix("opencc/wanxiang/Custom_")
        || path == "lua/data/predict.userdb.txt" || (path.hasPrefix("dicts/") && nightlyDate == nil)
      if seed && fm.fileExists(atPath: root.appendingPathComponent(path).path) { entries[path] = nil }
    }
    if hasSchema || installingIce { try validateDestination("personal.dict.yaml") }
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
    if hasSchema || installingIce {
      let personal = root.appendingPathComponent("personal.dict.yaml")
      if !fm.fileExists(atPath: personal.path) { rollback.backups.append((personal, nil)) }
      if hasSchema { try manager.integratePinyin(at: root, scheme: .wanxiang) }
      if installingIce { try manager.integratePinyin(at: root, scheme: .ice) }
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

  /// Removes only files owned by the optional Wanxiang grammar model and patches `wanxiang.custom.yaml`.
  static func removeGrammar(at root: URL) throws {
    let fm = FileManager.default
    func ensureRegularOrMissing(_ url: URL) throws {
      var st = stat()
      if lstat(url.path, &st) == 0 {
        guard st.st_mode & S_IFMT == S_IFREG else {
          throw UpdateArchive.error(L("更新目标含有链接或无效文件", "Linked or invalid target file"))
        }
      } else if errno != ENOENT {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }

    let gram = root.appendingPathComponent(grammarName)
    let customURL = root.appendingPathComponent("wanxiang.custom.yaml")
    try ensureRegularOrMissing(gram)
    try ensureRegularOrMissing(customURL)

    // Patch wanxiang.custom.yaml BEFORE removing the grammar file so a YAML error never leaves a broken state.
    if fm.fileExists(atPath: customURL.path) || fm.fileExists(atPath: root.appendingPathComponent("wanxiang.schema.yaml").path) {
      let existed = fm.fileExists(atPath: customURL.path)
      let before = existed ? try String(contentsOf: customURL, encoding: .utf8) : ""
      let after = try PinyinScheme.configuringGrammar(in: before, installed: false)
      if before != after {
        let previousMtime = existed
          ? (try? customURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
          : nil
        try after.write(to: customURL, atomically: true, encoding: .utf8)
        if let previousMtime,
           previousMtime.timeIntervalSince1970.rounded(.down) >= Date().timeIntervalSince1970.rounded(.down) {
          try? fm.setAttributes([.modificationDate: previousMtime.addingTimeInterval(1)], ofItemAtPath: customURL.path)
        }
      }
    }

    if fm.fileExists(atPath: gram.path) {
      try fm.removeItem(at: gram)
    }
  }

  /// Removes an inactive scheme's managed data/build files without touching user customizations,
  /// `custom_phrase.dict.yaml`, `personal.dict.yaml`, `predict.userdb.txt`, `Custom_*`, or `*.userdb`.
  static func removeInactiveScheme(_ scheme: PinyinScheme, at root: URL) throws {
    let fm = FileManager.default
    guard let active = PinyinScheme.deployed(at: root), active != scheme else {
      throw UpdateArchive.error(L("请先切换至其他拼音方案后再卸载。", "Switch to another Pinyin scheme before uninstalling."))
    }
    func removeIfPresent(_ relPath: String) throws {
      let url = root.appendingPathComponent(relPath)
      var st = stat()
      guard lstat(url.path, &st) == 0 else {
        if errno == ENOENT { return }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      if st.st_mode & S_IFMT == S_IFLNK { return }
      try fm.removeItem(at: url)
    }
    func removeEmptyDir(_ relPath: String) {
      let url = root.appendingPathComponent(relPath)
      var st = stat()
      guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return }
      if let items = try? fm.contentsOfDirectory(atPath: url.path), items.isEmpty {
        try? fm.removeItem(at: url)
      }
    }
    switch scheme {
    case .ice:
      for path in IcePinyin.ownedPaths { try removeIfPresent(path) }
      try removeIfPresent("momonga_ice")
      removeEmptyDir("opencc")
      let buildDir = root.appendingPathComponent("build")
      if let items = try? fm.contentsOfDirectory(atPath: buildDir.path) {
        for item in items where item.hasPrefix("momonga_ice") {
          try removeIfPresent("build/" + item)
        }
      }
    case .wanxiang:
      try removeIfPresent("version.txt")
      try removeIfPresent("default.yaml")
      try removeIfPresent(grammarName)
      if let top = try? fm.contentsOfDirectory(atPath: root.path) {
        for item in top where item.hasPrefix("wanxiang") && item.hasSuffix(".yaml") && !item.hasSuffix(".custom.yaml") {
          try removeIfPresent(item)
        }
      }
      for table in tables { try removeIfPresent("dicts/" + table) }
      removeEmptyDir("dicts")
      try removeIfPresent("lua/wanxiang")
      let luaDataDir = root.appendingPathComponent("lua/data")
      if let items = try? fm.contentsOfDirectory(atPath: luaDataDir.path) {
        for item in items where item != "predict.userdb.txt" {
          try removeIfPresent("lua/data/" + item)
        }
      }
      removeEmptyDir("lua/data")
      removeEmptyDir("lua")
      let openccWanxiangDir = root.appendingPathComponent("opencc/wanxiang")
      if let items = try? fm.contentsOfDirectory(atPath: openccWanxiangDir.path) {
        for item in items where !item.hasPrefix("Custom_") {
          try removeIfPresent("opencc/wanxiang/" + item)
        }
      }
      removeEmptyDir("opencc/wanxiang")
      if let openccItems = try? fm.contentsOfDirectory(atPath: root.appendingPathComponent("opencc").path) {
        for item in openccItems where item.hasPrefix("wanxiang_") && item.hasSuffix(".json") {
          try removeIfPresent("opencc/" + item)
        }
      }
      removeEmptyDir("opencc")
      let buildDir = root.appendingPathComponent("build")
      if let items = try? fm.contentsOfDirectory(atPath: buildDir.path) {
        for item in items where item.hasPrefix("wanxiang") {
          try removeIfPresent("build/" + item)
        }
      }
    }
  }
}
