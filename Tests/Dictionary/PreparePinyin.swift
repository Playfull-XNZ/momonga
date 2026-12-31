import Foundation

@main
enum PreparePinyin {
  static let cache = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
  static let work = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
  static let output = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
  /// Roots to make. "new-…" roots start as a new install: the app seeds the folder at
  /// its first launch, before any scheme arrives; "with-model" and "new-with-model" are 万象 with
  /// 长句增强, which on Apple silicon is its language model in the form the plugin runs on the CPU
  /// ("with-lm" and "new-lm" are the same); "ice-with-model" and "new-ice-lm" are 雾凇 with 长句增强,
  /// turned on once 雾凇 is in use, as the app does. "off:DIR", "on:DIR" and "update:DIR" change the Rime
  /// folder DIR, made earlier, as the app does when 长句增强 is turned off or on and when a 词库
  /// update comes; "ice:DIR" and "wanxiang:DIR" as when a person switches to that 词库, which installs
  /// first where it isn't there, and "reinstall-ice:DIR" as when 雾凇 is installed again. Default: the
  /// roots the controller suite loads.
  static let roots = CommandLine.arguments.count > 4
    ? Array(CommandLine.arguments.dropFirst(4)) : ["base", "with-model", "momonga_ice"]
  static let fm = FileManager.default

  /// One of the steps above, in place: the app's manager works only on its home's Rime folder.
  static func change(_ step: String, _ folder: URL, base: RemoteAssetInfo?, lm: RemoteAssetInfo?,
                     ice: RemoteAssetInfo? = nil) throws {
    let home = work.appendingPathComponent("change-" + UUID().uuidString)
    let root = home.appendingPathComponent("Library/Rime")
    try fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.moveItem(at: folder, to: root)
    defer { try? fm.moveItem(at: root, to: folder) }
    var batch = WanxiangInstall(root: root, stage: home.appendingPathComponent("stage"))
    switch step {
    case "off": return try WanxiangInstall.removeBoost(at: root)
    case "on":
      guard let lm else { throw UpdateArchive.error("长句增强 needs Apple silicon") }
      try batch.prepare(.wanxiangGrammar, download: lm.downloadURL, asset: lm)
    case "update": try batch.prepare(.wanxiangSchema, download: base!.downloadURL, asset: base!)
    case "ice", "wanxiang":
      let scheme: PinyinScheme = step == "ice" ? .ice : .wanxiang
      batch.selection = scheme
      if !fm.fileExists(atPath: root.appendingPathComponent(scheme.id + ".schema.yaml").path) {
        let (kind, asset) = scheme == .ice ? (CloudUpdateKind.icePinyin, ice!) : (.wanxiangSchema, base!)
        try batch.prepare(kind, download: asset.downloadURL, asset: asset)
      }
    case "reinstall-ice": try batch.prepare(.icePinyin, download: ice!.downloadURL, asset: ice!)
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

  static func install(_ name: String, scheme: PinyinScheme?, files: [(CloudUpdateKind, RemoteAssetInfo)]) throws {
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
    // A step needs what it installs: "on" the model, "update" and "wanxiang" the base, "ice" and
    // "reinstall-ice" 雾凇.
    let wanted = Set(roots.map { String($0.prefix { $0 != ":" }) })
    let boosted: Set = ["with-model", "new-with-model", "with-lm", "new-lm"]
    let iceBoosted: Set = ["ice-with-model", "new-ice-lm"]
    let base = wanted.isDisjoint(with: boosted.union(["base", "new-base", "update", "wanxiang"])) ? nil
      : try asset(WanxiangInstall.baseURL, version: WanxiangInstall.version, size: WanxiangInstall.baseSize,
                  digest: WanxiangInstall.schemaDigest)
    let lm = wanted.isDisjoint(with: boosted.union(iceBoosted).union(["on"])) || !LanguageModel.available ? nil
      : try asset(LanguageModel.ggufURL, version: "v1", size: LanguageModel.gguf.size, digest: LanguageModel.gguf.digest)
    let ice = wanted.isDisjoint(with: iceBoosted.union(["momonga_ice", "new-ice", "ice", "reinstall-ice"])) ? nil
      : try asset(IcePinyin.url, version: IcePinyin.version, size: IcePinyin.size, digest: IcePinyin.digest)
    for name in roots {
      switch name {
      case "base", "new-base": try install(name, scheme: .wanxiang, files: [(.wanxiangSchema, base!)])
      case let boost where boosted.contains(boost):
        // As the app installs 长句增强: the checked model goes in with the 词库.
        var files: [(CloudUpdateKind, RemoteAssetInfo)] = [(.wanxiangSchema, base!)]
        if let lm { files.append((.wanxiangGrammar, lm)) }
        try install(name, scheme: .wanxiang, files: files)
      case "momonga_ice", "new-ice": try install(name, scheme: .ice, files: [(.icePinyin, ice!)])
      case let boost where iceBoosted.contains(boost):
        // 雾凇 first, then 长句增强 from its row: the app's second batch, with no selection.
        try install(name, scheme: .ice, files: [(.icePinyin, ice!)])
        if lm != nil { try change("on", output.appendingPathComponent(name), base: base, lm: lm) }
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
                   base: base, lm: lm, ice: ice)
      default: throw UpdateArchive.error("Unknown test root \(name)")
      }
    }
  }
}
