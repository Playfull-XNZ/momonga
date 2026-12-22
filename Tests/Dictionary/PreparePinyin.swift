import Foundation

@main
enum PreparePinyin {
  static let cache = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
  static let work = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
  static let output = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
  /// Roots to make. "new-…" roots start as a new install: the app seeds the folder at
  /// its first launch, before any scheme arrives; "with-lm" and "new-lm" are 万象 with 长句增强 and,
  /// on Apple silicon, its language model. "off:DIR", "on:DIR" and "update:DIR" change the Rime
  /// folder DIR, made earlier, as the app does when 长句增强 is turned off or on and when a 词库
  /// update comes. Default: the roots the controller suite loads.
  static let roots = CommandLine.arguments.count > 4
    ? Array(CommandLine.arguments.dropFirst(4)) : ["base", "with-model", "momonga_ice"]
  static let fm = FileManager.default

  /// One of the steps above, in place: the app's manager works only on its home's Rime folder.
  static func change(_ step: String, _ folder: URL, base: RemoteAssetInfo?, grammar: RemoteAssetInfo?,
                     lm: RemoteAssetInfo?) throws {
    let home = work.appendingPathComponent("change-" + UUID().uuidString)
    let root = home.appendingPathComponent("Library/Rime")
    try fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.moveItem(at: folder, to: root)
    defer { try? fm.moveItem(at: root, to: folder) }
    var batch = WanxiangInstall(root: root, stage: home.appendingPathComponent("stage"))
    switch step {
    case "off": return try WanxiangInstall.removeGrammar(at: root)
    case "on":
      try batch.prepare(.wanxiangGrammar, download: grammar!.downloadURL, asset: grammar!)
      if let lm { batch.files[WanxiangInstall.modelName] = lm.downloadURL }
    case "update": try batch.prepare(.wanxiangSchema, download: base!.downloadURL, asset: base!)
    default: throw UpdateArchive.error("Unknown step \(step)")
    }
    var rollback = WanxiangInstall.Rollback()
    _ = try batch.commit(&rollback, manager: RimeConfigManager(home: home))
  }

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

  static func install(_ name: String, scheme: PinyinScheme?, files: [(CloudUpdateKind, RemoteAssetInfo)],
                      languageModel: RemoteAssetInfo? = nil) throws {
    let home = work.appendingPathComponent(name)
    let root = home.appendingPathComponent("Library/Rime")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    try PersonalDictionary.empty.write(to: root.appendingPathComponent("personal.dict.yaml"),
                                       atomically: true, encoding: .utf8)
    if name.hasPrefix("new-") { RimeConfigManager(home: home).seedNewInstall() }
    if let scheme {
      var batch = WanxiangInstall(root: root, stage: home.appendingPathComponent("stage"))
      batch.selection = scheme
      for (kind, source) in files {
        try batch.prepare(kind, download: source.downloadURL, asset: source)
      }
      // As the app adds it: the checked download goes in as it is.
      if let languageModel { batch.files[WanxiangInstall.modelName] = languageModel.downloadURL }
      var rollback = WanxiangInstall.Rollback()
      _ = try batch.commit(&rollback, manager: RimeConfigManager(home: home))
      if name.hasPrefix("new-") {
        // V2-T5-7: personal words take their readings from this scheme's own dictionaries.
        let expected = ["银行": "yin hang", "重庆": "chong qing", "音乐": "yin yue"]
        let found = RimeConfigManager(home: home).phraseReadings(Set(expected.keys))
        guard found == expected else { throw UpdateArchive.error("Readings from \(scheme.id): \(found)") }
        print("Readings from \(scheme.id): 银行 yin hang, 重庆 chong qing, 音乐 yin yue")
      }
    }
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
    // A step needs what it installs: "on" the grammar and the model, "update" the base.
    let wanted = Set(roots.map { String($0.prefix { $0 != ":" }) })
    let base = wanted.isDisjoint(with: ["base", "with-model", "new-base", "new-with-model", "with-lm", "new-lm", "update"]) ? nil
      : try asset(WanxiangInstall.baseURL, version: WanxiangInstall.version, size: WanxiangInstall.baseSize,
                  digest: WanxiangInstall.schemaDigest)
    let model = wanted.isDisjoint(with: ["with-model", "new-with-model", "with-lm", "new-lm", "on"]) ? nil
      : try asset(URL(string: "https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/\(WanxiangInstall.grammarName)")!,
                  version: "LTS", size: 383_924_268, digest: WanxiangInstall.grammarDigest)
    let lm = wanted.isDisjoint(with: ["with-lm", "new-lm", "on"]) || !WanxiangInstall.languageModel ? nil
      : try asset(WanxiangInstall.modelSources[0], version: "v1", size: WanxiangInstall.modelSize,
                  digest: WanxiangInstall.modelDigest)
    let ice = wanted.isDisjoint(with: ["momonga_ice", "new-ice"]) ? nil
      : try asset(IcePinyin.url, version: IcePinyin.version, size: IcePinyin.size, digest: IcePinyin.digest)
    for name in roots {
      switch name {
      case "base", "new-base": try install(name, scheme: .wanxiang, files: [(.wanxiangSchema, base!)])
      case "with-model", "new-with-model":
        try install(name, scheme: .wanxiang, files: [(.wanxiangSchema, base!), (.wanxiangGrammar, model!)])
      case "with-lm", "new-lm":
        try install(name, scheme: .wanxiang, files: [(.wanxiangSchema, base!), (.wanxiangGrammar, model!)], languageModel: lm)
      case "momonga_ice", "new-ice": try install(name, scheme: .ice, files: [(.icePinyin, ice!)])
      case "first-start":
        // The app's own copy, set up before the input method has ever run.
        let home = work.appendingPathComponent(name), root = home.appendingPathComponent("Library/Rime")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let manager = RimeConfigManager(home: home)
        manager.seedNewInstall()
        let stage = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MOMONGA_STAGE"] ?? "dist/stage")
        let resources = stage.appendingPathComponent("小飞鼠.app/Contents/Resources")
        let source = RemoteAssetInfo(versionLabel: WanxiangInstall.version, updatedAt: nil, downloadURL: WanxiangInstall.baseURL,
                                     sizeBytes: WanxiangInstall.baseSize, releasePageURL: nil, digest: WanxiangInstall.schemaDigest)
        try WanxiangUpdateManager.installBundled(
          resources.appendingPathComponent("rime-wanxiang-base.zip"), asset: source,
          ime: stage.appendingPathComponent("Momonga.app"), root: root,
          words: resources.appendingPathComponent(WanxiangInstall.wordsFile), manager: manager)
        try fm.moveItem(at: root, to: output.appendingPathComponent(name))
      case "new-bundled": try install(name, scheme: nil, files: [])
      case let step where step.contains(":"):
        let colon = step.firstIndex(of: ":")!
        try change(String(step[..<colon]), URL(fileURLWithPath: String(step[step.index(after: colon)...])),
                   base: base, grammar: model, lm: lm)
      default: throw UpdateArchive.error("Unknown test root \(name)")
      }
    }
  }
}
