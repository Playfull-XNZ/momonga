import Foundation

/// Only reviewed releases may supply executable Lua. Nightly releases are restricted to known data
/// tables. 长句增强's language model is pinned file by file (`LanguageModel`).
struct WanxiangInstall: Sendable {
  /// The pinned base. It brings its own dictionaries, so a first install needs nothing else.
  static let version = "v18.4.1"
  static let baseURL = URL(string: "https://github.com/amzxyz/rime-wanxiang/releases/download/\(version)/rime-wanxiang-base.zip")!
  static let baseSize: Int64 = 26_093_027
  static let schemaDigest = "sha256:505f97a4cf66fc53a309c94107e76cec276492d0539b81f5ae189421d842b6de"
  /// 长句增强 before the language model: 万象's grammar for librime's octagram plugin, which this
  /// version has neither of. Its file is only ever deleted, and only where Momonga installed it
  /// (`retireGrammar`).
  static let grammarName = "wanxiang-lts-zh-hans.gram"
  private static let schemaReceipt = ".momonga-wanxiang-files.json"
  private static let versionFile = ".momonga-wanxiang-version.txt"
  private static let coreFiles = ["wanxiang.schema.yaml", "wanxiang.dict.yaml"]
  static let tables = Set(["abbrev", "cuoyin", "diming", "duoyin", "en", "jichu", "mingren", "mixed",
                           "t9_abbrev", "yiren", "zi"].map { $0 + ".dict.yaml" })

  /// The base inside the app, so a new install needs no download.
  static let bundledBase = Bundle.main.url(forResource: "rime-wanxiang-base", withExtension: "zip")
  /// Whole words 万象 lacks, made by scripts/extra-words.py. The app brings its own copy.
  static let wordsTable = "momonga_words"
  static let wordsFile = wordsTable + ".dict.yaml"
  static let bundledWords = Bundle.main.url(forResource: wordsTable, withExtension: "dict.yaml")

  let root: URL
  let stage: URL
  var words = Self.bundledWords
  var files: [String: URL] = [:]
  var hasSchema = false
  var selection: PinyinScheme?
  var installingIce = false
  var nightlyDate: Date?
  /// The form of 长句增强's language model this batch installs.
  var modelForm: LanguageModel.Form?

  static func installedVersion(at root: URL) -> String {
    // Legacy releases wrote version.txt in the shared Rime directory. Ignore
    // it after uninstall so an unrelated version cannot block reinstallation.
    guard coreFiles.allSatisfy({ FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) })
    else { return "" }
    for name in [versionFile, "version.txt"] {
      let url = root.appendingPathComponent(name)
      var info = stat()
      if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 1024,
         let value = try? String(contentsOf: url, encoding: .utf8) {
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    return ""
  }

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

  // These files share directories with user data and other schemes. Only a
  // previously installed, byte-identical copy is safe to remove.
  private static func auxiliaryFile(_ path: String) -> Bool {
    let parts = path.components(separatedBy: "/")
    guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }),
          schemaFile(path), !coreFiles.contains(path), !path.hasPrefix("dicts/"),
          path != "version.txt", path != "custom_phrase.dict.yaml", !path.hasSuffix(".userdb.txt"),
          parts.last?.hasPrefix("Custom_") == false else { return false }
    return true
  }

  mutating func prepare(_ kind: CloudUpdateKind, download: URL, asset: RemoteAssetInfo) throws {
    let dir = stage.appendingPathComponent(kind.rawValue)
    let invalid = UpdateArchive.error(L("万象的更新文件和预期不一致，请稍后再试。", "The Wanxiang update files aren’t what Momonga expects. Try again later."))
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
      if let words {
        let main = dir.appendingPathComponent("wanxiang.dict.yaml")
        let text = try PersonalDictionary.integrated(String(contentsOf: main, encoding: .utf8), table: Self.wordsTable)
        try text.write(to: main, atomically: true, encoding: .utf8)
        files[Self.wordsFile] = words
      }
      hasSchema = true
    case .wanxiangGrammar:
      // 长句增强: one form of the language model, checked file by file.
      switch asset.digest {
      case LanguageModel.gguf.digest?:
        files[LanguageModel.gguf.path] = download
        modelForm = .cpu
      case LanguageModel.archiveDigest?:
        files.merge(try LanguageModel.unpack(download, into: dir)) { _, new in new }
        modelForm = .neuralEngine
      default: throw invalid
      }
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
    var root: URL?
    var backups: [(target: URL, old: URL?)] = []

    func restore() throws {
      let execute: () throws -> Void = {
        let fm = FileManager.default
        let newestBuildMtime = root.flatMap { WanxiangInstall.newestBuildModificationDate(at: $0) }
        var failed = false
        for (target, old) in backups.reversed() {
          do {
            if let old {
              try WanxiangInstall.replace(
                old,
                target,
                forceFreshMtime: true,
                minimumFloorDate: newestBuildMtime
              )
            } else if fm.fileExists(atPath: target.path) {
              try fm.removeItem(at: target)
            }
          } catch { failed = true }
        }
        if failed { throw UpdateArchive.error(L("还原失败，已保留备份目录", "Rollback failed. Backups retained.")) }
      }
      if let lockRoot = root {
        try RimeDirectoryLock.withLock(at: lockRoot, execute)
      } else {
        try execute()
      }
    }
  }

  private static func newestBuildModificationDate(at root: URL) -> Date? {
    let fm = FileManager.default
    let buildDir = root.appendingPathComponent("build", isDirectory: true)
    guard let items = try? fm.contentsOfDirectory(
      at: buildDir,
      includingPropertiesForKeys: [.contentModificationDateKey]
    ) else { return nil }
    return items.compactMap {
      try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }.max()
  }

  private static func isLibrimeTrackedExtension(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    return ext == "yaml" || ext == "gram"
  }

  private static func replace(
    _ src: URL,
    _ dst: URL,
    forceFreshMtime: Bool = false,
    minimumFloorDate: Date? = nil
  ) throws {
    let fm = FileManager.default
    let parent = dst.deletingLastPathComponent()
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    let existingDstMtime = (try? fm.attributesOfItem(atPath: dst.path)[.modificationDate]) as? Date
    let tmp = parent.appendingPathComponent(".momonga-" + UUID().uuidString)
    defer { try? fm.removeItem(at: tmp) }
    try fm.copyItem(at: src, to: tmp)
    if isLibrimeTrackedExtension(dst) {
      let now = Date()
      if forceFreshMtime {
        // Ensure restored files are strictly newer than both their replaced copy and any
        // compiled artifacts in build/ so librime recompiles instead of reusing broken binaries.
        let floor = [existingDstMtime, minimumFloorDate].compactMap { $0 }.max()
        let bumped = floor.map { max(now, $0.addingTimeInterval(2)) } ?? now
        try? fm.setAttributes([.modificationDate: bumped], ofItemAtPath: tmp.path)
      } else {
        let floor = [existingDstMtime, minimumFloorDate].compactMap { $0 }.max()
        let srcMtime = (try? fm.attributesOfItem(atPath: tmp.path)[.modificationDate]) as? Date
        if let floor, floor.timeIntervalSince1970.rounded(.down) >= now.timeIntervalSince1970.rounded(.down) {
          try? fm.setAttributes([.modificationDate: floor.addingTimeInterval(1)], ofItemAtPath: tmp.path)
        } else if let srcMtime, srcMtime < now {
          try? fm.setAttributes([.modificationDate: now], ofItemAtPath: tmp.path)
        }
      }
    }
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
      if let previous = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date,
         previous.timeIntervalSince1970.rounded(.down) >= Date().timeIntervalSince1970.rounded(.down) {
        try fm.setAttributes([.modificationDate: previous.addingTimeInterval(1)], ofItemAtPath: updated.path)
      }
      entries[path] = updated
    }
    if let selection {
      guard exists(selection.id + ".schema.yaml"), exists(selection.id + ".dict.yaml") else {
        throw UpdateArchive.error(L("这个词库还没有装好。", "This dictionary isn’t installed yet."))
      }
      try edit("default.custom.yaml", transform: selection.selecting)
    }
    // The grammar stays off. 长句增强's patch goes with the model's files: those this batch brings, or a
    // form already in place. It is one setting for both 词库, each with its lines in its own file.
    let model = LanguageModel.available && (modelForm != nil || !LanguageModel.installed(at: root).isEmpty)
    // A model batch writes 万象's file only where 万象 is: with 雾凇 alone there is none.
    if hasSchema || selection == .wanxiang || (modelForm != nil && exists("wanxiang.schema.yaml")) {
      let schemaURL = root.appendingPathComponent("wanxiang.schema.yaml")
      let schema = (try? String(contentsOf: entries["wanxiang.schema.yaml"] ?? schemaURL, encoding: .utf8)) ?? ""
      let algebraURL = root.appendingPathComponent(WanxiangAlgebra.fileName)
      let algebra = try? String(contentsOf: entries[WanxiangAlgebra.fileName] ?? algebraURL, encoding: .utf8)
      // A first install starts with the new-install settings. Updates leave the file to the user.
      let firstInstall = hasSchema && !fm.fileExists(atPath: schemaURL.path)
      try edit("wanxiang.custom.yaml") { text in
        var text = try PinyinScheme.configuringGrammar(in: text, installed: false)
        text = try PinyinScheme.configuringLanguageModel(in: text, installed: model)
        if firstInstall { text = try RimeDefaults.seeding(RimeDefaults.wanxiang(schema: schema), into: text) }
        text = try RimeDefaults.listingFilter(in: RimeDefaults.freeingShiftSpace(in: text, schema: schema))
        // Spelling rules follow the release's own, which can move them, and keep the choices made.
        return try PinyinSpelling.recomposingWanxiang(text, algebra: algebra)
      }
    }
    if exists(PinyinScheme.ice.id + ".schema.yaml") && (installingIce || selection == .ice || modelForm != nil) {
      try edit(PinyinScheme.ice.customFile) { try PinyinScheme.ice.configuringLanguageModel(in: $0, installed: model) }
    }
    // A file that lists Momonga's filter goes with the filter, or librime-lua empties every menu.
    let listing = ["wanxiang.custom.yaml", "momonga_ice.schema.yaml"].contains { path in
      (try? String(contentsOf: entries[path] ?? root.appendingPathComponent(path), encoding: .utf8)).map(MomongaFilter.listed) == true
    }
    if listing, let data = MomongaFilter.update(at: root) {
      try validateDestination(MomongaFilter.path)
      let staged = stage.appendingPathComponent(MomongaFilter.path)
      try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: staged, options: .atomic)
      entries[MomongaFilter.path] = staged
    }
  }

  func commit(_ rollback: inout Rollback, manager: RimeConfigManager = .shared) throws -> [String: String] {
    rollback.root = root
    return try RimeDirectoryLock.withLock(at: root) {
      let fm = FileManager.default
      let backup = stage.appendingPathComponent("backup")
      try fm.createDirectory(at: backup, withIntermediateDirectories: true)
      var entries = files
      try preparePatches(&entries)
      if hasSchema { entries[Self.versionFile] = entries.removeValue(forKey: "version.txt") }
      for path in entries.keys {
        try validateDestination(path)
        let seed = path == "default.yaml" || path == "custom_phrase.dict.yaml" || path.hasPrefix("opencc/wanxiang/Custom_")
          || path == "lua/data/predict.userdb.txt" || (path.hasPrefix("dicts/") && nightlyDate == nil)
        if seed && fm.fileExists(atPath: root.appendingPathComponent(path).path) { entries[path] = nil }
      }
      if hasSchema {
        try validateDestination(Self.schemaReceipt)
        let previous = root.appendingPathComponent(Self.schemaReceipt)
        var receipt = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: previous))) ?? [:]
        for (path, source) in entries where Self.auxiliaryFile(path) {
          receipt[path] = try UpdateArchive.sha256(source)
        }
        // Use the same backup and rollback as the files this receipt describes.
        let receiptURL = stage.appendingPathComponent(Self.schemaReceipt)
        try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
        entries[Self.schemaReceipt] = receiptURL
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
      // What the plugin last said was about the model's files before these.
      if modelForm != nil { try Self.unlinkRegular(LanguageModel.statusPath, in: root) }
      if hasSchema || installingIce {
        // Integrating can also rewrite the personal words with readings from the new dictionaries.
        let personal = root.appendingPathComponent("personal.dict.yaml")
        if !fm.fileExists(atPath: personal.path) {
          rollback.backups.append((personal, nil))
        } else if entries["personal.dict.yaml"] == nil {
          let saved = backup.appendingPathComponent("personal.dict.yaml")
          try fm.copyItem(at: personal, to: saved)
          rollback.backups.append((personal, saved))
        }
        if hasSchema { try manager.integratePinyin(at: root, scheme: .wanxiang) }
        if installingIce { try manager.integratePinyin(at: root, scheme: .ice) }
      }
      var hashes = [String: String]()
      if nightlyDate != nil {
        for name in Self.tables {
          let relative = "dicts/" + name
          let digest = try UpdateArchive.sha256(root.appendingPathComponent(relative))
          guard let source = files[relative], try UpdateArchive.sha256(source) == digest else {
            throw UpdateArchive.error(L("词库没能通过安装检查，请重试。", "The dictionary didn’t pass the install check. Try again."))
          }
          hashes[name] = digest
        }
      }
      return hashes
    }
  }

  /// Turns 长句增强 off: takes its lines out of `wanxiang.custom.yaml` and `momonga_ice.custom.yaml`
  /// first, so a YAML error never leaves a patch without its files, then removes both forms of the
  /// language model, the plugin's status, and 2.0's grammar when Momonga installed it (`grammar`).
  /// Nothing else.
  static func removeBoost(at root: URL, grammar: Bool = false) throws {
    try RimeDirectoryLock.withLock(at: root) {
      let fm = FileManager.default
      let customURL = root.appendingPathComponent("wanxiang.custom.yaml")
      try ensureRegularOrMissing(customURL)
      if fm.fileExists(atPath: customURL.path) || fm.fileExists(atPath: root.appendingPathComponent("wanxiang.schema.yaml").path) {
        try patchCustom("wanxiang.custom.yaml", at: root) {
          try PinyinScheme.configuringLanguageModel(in: PinyinScheme.configuringGrammar(in: $0, installed: false), installed: false)
        }
      }
      let iceCustom = root.appendingPathComponent(PinyinScheme.ice.customFile)
      if fm.fileExists(atPath: iceCustom.path) {
        try ensureRegularOrMissing(iceCustom)
        try patchCustom(PinyinScheme.ice.customFile, at: root) { try PinyinScheme.ice.configuringLanguageModel(in: $0, installed: false) }
      }
      try removeModel(except: nil, at: root)
      if grammar { try unlinkRegular(grammarName, in: root) }
    }
  }

  /// 2.0's 长句增强 at the first start of this version: the grammar goes off in `wanxiang.custom.yaml`,
  /// then its file goes. Only for the file Momonga installed, which the caller knows.
  static func retireGrammar(at root: URL) throws {
    try RimeDirectoryLock.withLock(at: root) {
      let customURL = root.appendingPathComponent("wanxiang.custom.yaml")
      try ensureRegularOrMissing(customURL)
      if FileManager.default.fileExists(atPath: customURL.path) {
        try patchCustom("wanxiang.custom.yaml", at: root) { try PinyinScheme.configuringGrammar(in: $0, installed: false) }
      }
      try unlinkRegular(grammarName, in: root)
    }
  }

  /// Removes the language model's files but those of `kept`, and with all of them the plugin's
  /// status. Only these known paths, only regular files, with unlink: the input method may still
  /// have them mapped, and keeps them until it lets go. Empty folders go too.
  static func removeModel(except kept: LanguageModel.Form?, at root: URL) throws {
    try RimeDirectoryLock.withLock(at: root) {
      for form in LanguageModel.Form.allCases where form != kept {
        for file in LanguageModel.files(form) { try unlinkRegular(file.path, in: root) }
      }
      if kept == nil { try unlinkRegular(LanguageModel.statusPath, in: root) }
      for dir in modelFolders where realParents(dir, in: root) { _ = rmdir(root.appendingPathComponent(dir).path) }
    }
  }

  /// The folders of the model's files, innermost first. rmdir only removes them empty.
  private static let modelFolders = ["lm_rerank/gpt2_ane.mlmodelc/weights", "lm_rerank/gpt2_ane.mlmodelc/analytics",
                                     "lm_rerank/gpt2_ane.mlmodelc", LanguageModel.folder]

  private static func ensureRegularOrMissing(_ url: URL) throws {
    var st = stat()
    if lstat(url.path, &st) == 0 {
      guard st.st_mode & S_IFMT == S_IFREG else {
        throw UpdateArchive.error(L("更新目标含有链接或无效文件", "Linked or invalid target file"))
      }
    } else if errno != ENOENT {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }

  /// Whether every folder between `root` and `path` is a folder, not a link to one elsewhere.
  private static func realParents(_ path: String, in root: URL) -> Bool {
    var url = root
    for part in path.split(separator: "/").dropLast() {
      url.appendPathComponent(String(part))
      var st = stat()
      guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return false }
    }
    return true
  }

  /// unlink for a regular file at `path` in `root`, reached through real folders only; a missing
  /// one is fine, anything else at that path stays.
  private static func unlinkRegular(_ path: String, in root: URL) throws {
    guard realParents(path, in: root) else { return }
    let url = root.appendingPathComponent(path)
    var st = stat()
    guard lstat(url.path, &st) == 0 else {
      if errno == ENOENT || errno == ENOTDIR { return }
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    guard st.st_mode & S_IFMT == S_IFREG else { return }
    if unlink(url.path) != 0 && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  }

  /// Rewrites a 词库's file (`name`) when `transform` changes it, newer than before by librime's
  /// one-second clock.
  private static func patchCustom(_ name: String, at root: URL, _ transform: (String) throws -> String) throws {
    let fm = FileManager.default
    let customURL = root.appendingPathComponent(name)
    let existed = fm.fileExists(atPath: customURL.path)
    let before = existed ? try String(contentsOf: customURL, encoding: .utf8) : ""
    let after = try transform(before)
    guard before != after else { return }
    let previousMtime = existed ? ((try? fm.attributesOfItem(atPath: customURL.path)[.modificationDate]) as? Date) : nil
    try after.write(to: customURL, atomically: true, encoding: .utf8)
    if let previousMtime,
       previousMtime.timeIntervalSince1970.rounded(.down) >= Date().timeIntervalSince1970.rounded(.down) {
      try? fm.setAttributes([.modificationDate: previousMtime.addingTimeInterval(1)], ofItemAtPath: customURL.path)
    }
  }

  /// Removes an inactive scheme's managed data/build files without touching user customizations,
  /// `custom_phrase.dict.yaml`, `personal.dict.yaml`, `predict.userdb.txt`, `Custom_*`, or `*.userdb`.
  static func removeInactiveScheme(_ scheme: PinyinScheme, at root: URL) throws {
    try RimeDirectoryLock.withLock(at: root) {
      let fm = FileManager.default
      guard let active = PinyinScheme.deployed(at: root), active != scheme else {
        throw UpdateArchive.error(L("请先换用另一个词库再卸载。", "Switch to the other dictionary before uninstalling this one."))
      }
      func regularDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
      }

      func removeFile(_ path: String, digest: String? = nil) throws {
        let url = root.appendingPathComponent(path)
        var parent = url.deletingLastPathComponent()
        while parent.path != root.path {
          guard parent.path != "/", regularDirectory(parent) else { return }
          parent.deleteLastPathComponent()
        }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
          if errno == ENOENT { return }
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { return }
        if let digest, try UpdateArchive.sha256(url) != digest { return }
        try fm.removeItem(at: url)
      }

      // Momonga's filter goes with the last 词库 that lists it. The files named stay; 万象's
      // only counts while 万象 does.
      func removeFilter(unlessListedIn paths: [String]) throws {
        let listing = paths.contains {
          MomongaFilter.listed(in: (try? String(contentsOf: root.appendingPathComponent($0), encoding: .utf8)) ?? "")
        }
        if !listing, MomongaFilter.update(at: root) == nil { try removeFile(MomongaFilter.path) }
      }

      switch scheme {
      case .ice:
        for path in IcePinyin.ownedPaths { try removeFile(path) }
        try removeFilter(unlessListedIn: ["wanxiang.custom.yaml", "luna_pinyin_simp.custom.yaml"])
        if regularDirectory(root.appendingPathComponent("lua")) { _ = rmdir(root.appendingPathComponent("lua").path) }
      case .wanxiang:
        try removeFilter(unlessListedIn: ["momonga_ice.schema.yaml", "luna_pinyin_simp.custom.yaml"])
        // 长句增强's language model stays: 雾凇, the 词库 in use, has it too.
        try removeFile(versionFile)
        try removeFile(wordsFile)
        for path in coreFiles { try removeFile(path) }
        for table in tables { try removeFile("dicts/" + table) }
        let receipt = root.appendingPathComponent(schemaReceipt)
        var info = stat()
        if lstat(receipt.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
           let installed = try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: receipt)) {
          for (path, digest) in installed where auxiliaryFile(path) {
            try removeFile(path, digest: digest)
          }
          try removeFile(schemaReceipt)
        }
      }
      let ids = scheme == .ice ? [scheme.id, "momonga_ice_en"] : [scheme.id]
      for id in ids {
        for suffix in [".schema.yaml", ".prism.bin", ".table.bin", ".reverse.bin"] {
          try removeFile("build/" + id + suffix)
        }
      }
      // rmdir never removes a file, symlink or nonempty directory. Leave custom files intact.
      let dirs = scheme == .ice
        ? ["momonga_ice/cn_dicts", "momonga_ice/en_dicts", "momonga_ice", "opencc"]
        : ["dicts", "lua/wanxiang", "lua/data", "lua", "opencc/wanxiang", "opencc"]
      for dir in dirs {
        let url = root.appendingPathComponent(dir)
        if regularDirectory(url.deletingLastPathComponent()) { _ = rmdir(url.path) }
      }
    }
  }
}
