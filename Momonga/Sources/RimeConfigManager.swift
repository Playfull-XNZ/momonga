import AppKit
import Carbon
import Darwin
import Foundation
import os

enum AsciiSwitchAction: String, CaseIterable, Identifiable, Sendable, Codable {
  case commitCode = "commit_code"
  case commitText = "commit_text"
  case inlineAscii = "inline_ascii"
  case clear = "clear"
  case noop = "noop"

  var id: String { rawValue }
  var displayName: String {
    switch self {
    case .commitCode: return L("输入字母并切换", "Commit & Switch")
    case .commitText: return L("选词并切换", "Select & Switch")
    case .inlineAscii: return L("行内临时英文", "Inline English")
    case .clear: return L("清空并切换", "Clear & Switch")
    case .noop: return L("不切换", "Disabled")
    }
  }
}

struct RimeSettingsSnapshot: Equatable, Sendable {
  var appearance = CandidateAppearance()
  var isAppearanceAtDefault: Bool { appearance == CandidateAppearance() }

  // squirrel.custom.yaml
  var asciiModeApps: [String] = []          // app_options/<bundleID>/ascii_mode: true

  // default.custom.yaml
  var shiftLAction: AsciiSwitchAction = .commitCode
  var shiftRAction: AsciiSwitchAction = .commitCode
  var capsLockAction: AsciiSwitchAction = .commitCode

  enum Target: Hashable, Sendable { case scheme(PinyinScheme), bundled }
  var target: Target?
  var supportsPinyinOptions: Bool { target != nil }
  var fuzzyPinyin: Set<FuzzyPinyinPair> = []
  var canEditFuzzyPinyin = true
  var asciiPunctuation = false
  /// 全角字符: numbers and letters typed as they are come out full width (１２３, ＡＢＣ), in
  /// Chinese and in English, and so does English punctuation. Chinese words and punctuation stay
  /// as they are. Off by default.
  var fullShape = false
  /// 拼音方式 and 繁体字: one setting each for both 词库, written to 万象's and 雾凇's files.
  /// The built-in pinyin reads them from there and stays full pinyin and simplified.
  /// A nil layout: the target's spelling rules are the user's own.
  var pinyinLayout: PinyinLayout? = .full
  var traditional = false

  // wanxiang.custom.yaml
  var emojiEnabled: Bool = false            // Rime Ice defaults to on
  var contextReorderEnabled: Bool = false   // switches/@5/reset: 0
  /// 拼音容错 in the target 词库: 万象's translator/enable_correction, or 雾凇's typo rules
  /// at the front of the speller/algebra/+ list. Off in both by default.
  var enableCorrection: Bool = false
  var contextualSuggestions: Bool = false   // translator/contextual_suggestions: false
  var backtickMiddleDot: Bool = false       // punctuator/half_shape/`: '·'
}

final class RimeConfigManager: Sendable {
  static let shared: RimeConfigManager = {
    let manager = RimeConfigManager()
    manager.migrateAppearanceIfNeeded()
    #if !MOMONGA_TESTS
    manager.seedNewInstall()
    Task.detached(priority: .utility) {
      await manager.repairFilter()
      await manager.repairWanxiangPatch()
      await manager.repairBundledPatch()
      await manager.regenerateIceSchema()
      await manager.recomposeWanxiangSpelling()
      await manager.addExtraWords()
    }
    #endif
    return manager
  }()
  enum ResetScope: Sendable { case inputMethod, all }

  // Reserve the writer during restore and reset. Ordinary appearance edits
  // do not wait on dictionary installs, sync or input method deployment.
  static let restoring = OSAllocatedUnfairLock(initialState: false)
  let appearanceFile: URL

  let rimeDir: URL
  private let compiledDefaultURL: URL
  private let frontendConfigURL: URL
  private let defaultCustomURL: URL
  private let wanxiangCustomURL: URL
  private let wanxiangSchemaURL: URL
  private let iceCustomURL: URL
  private let bundledCustomURL: URL
  private let installationYAMLURL: URL
  private let personalDictURL: URL
  let imeAppURL: URL
  private let imeBinPath: String

  let home: URL
  // nil: the input method isn't running. It deploys saved files when it next starts.
  private let request: @Sendable () async -> Bool?
  private let imePIDProvider: (@Sendable () -> Int32?)?
  private let syncNotifier: (@Sendable () -> Void)?
  var settingsFile: URL { home.appendingPathComponent("Library/Application Support/Momonga/settings.json") }

  init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
       request: @escaping @Sendable () async -> Bool? = { await RimeConfigManager.requestDeployment() },
       imePIDProvider: (@Sendable () -> Int32?)? = nil,
       syncNotifier: (@Sendable () -> Void)? = nil) {
    self.home = home
    self.request = request
    self.imePIDProvider = imePIDProvider
    self.syncNotifier = syncNotifier
    appearanceFile = CandidateAppearance.url(in: home)
    rimeDir = home.appendingPathComponent("Library/Rime", isDirectory: true)
    compiledDefaultURL = rimeDir.appendingPathComponent("build/default.yaml")
    frontendConfigURL = rimeDir.appendingPathComponent("squirrel.custom.yaml")
    defaultCustomURL = rimeDir.appendingPathComponent("default.custom.yaml")
    wanxiangCustomURL = rimeDir.appendingPathComponent("wanxiang.custom.yaml")
    wanxiangSchemaURL = rimeDir.appendingPathComponent("wanxiang.schema.yaml")
    iceCustomURL = rimeDir.appendingPathComponent("momonga_ice.custom.yaml")
    bundledCustomURL = rimeDir.appendingPathComponent("luna_pinyin_simp.custom.yaml")
    installationYAMLURL = rimeDir.appendingPathComponent("installation.yaml")
    personalDictURL = rimeDir.appendingPathComponent("personal.dict.yaml")
    imeAppURL = home.appendingPathComponent("Library/Input Methods/Momonga.app", isDirectory: true)
    imeBinPath = imeAppURL.appendingPathComponent("Contents/MacOS/MomongaIME").path
  }

  // Import only the controls previously exposed in the companion. Leave
  // themes, layout switches, colors and schema-specific styles untouched.
  func importedAppearance(from text: String) -> CandidateAppearance? {
    let values = RimePatchText.values(in: text)
    func value(_ key: String) -> String? { values[key].map(YAMLScalar.unquote) }
    let defaults = CandidateAppearance()
    let placement = value("style/capsule_placement")
    let width = value("style/capsule_width").flatMap(Int.init)
    let height = value("style/capsule_height").flatMap(Int.init)
    let font = value("style/font_face")
    let size = value("style/font_point").flatMap(Int.init)
    let arrow = value("style/capsule_show_chevron").flatMap(Bool.init)
    let icon = value("status_icon/show").flatMap(Bool.init)
    let popup = value("show_notifications_when")
    guard placement != nil || width != nil || height != nil || font != nil ||
          size != nil || arrow != nil || icon != nil || popup != nil else { return nil }
    return CandidateAppearance(
      capsulePlacement: placement ?? defaults.capsulePlacement,
      capsuleWidth: width ?? defaults.capsuleWidth, capsuleHeight: height ?? defaults.capsuleHeight,
      fontFace: font ?? defaults.fontFace, fontPoint: size ?? defaults.fontPoint,
      capsuleShowChevron: arrow ?? defaults.capsuleShowChevron,
      hideMenuStatusIcon: icon.map { !$0 } ?? defaults.hideMenuStatusIcon,
      hideStatusPopup: popup.map { $0 == "never" } ?? defaults.hideStatusPopup
    ).normalized
  }

  func migrateAppearanceIfNeeded() {
    // Record even an empty first run. Removing the JSON later restores defaults.
    let directory = appearanceFile.deletingLastPathComponent()
    let marker = directory.appendingPathComponent(".appearance-migrated")
    let fm = FileManager.default
    guard !fm.fileExists(atPath: marker.path) else { return }
    do {
      if !fm.fileExists(atPath: appearanceFile.path), fm.fileExists(atPath: frontendConfigURL.path) {
        let source = try String(contentsOf: frontendConfigURL, encoding: .utf8)
        if let appearance = importedAppearance(from: source), !saveAppearance(appearance) { return }
      }
      try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try Data().write(to: marker, options: .withoutOverwriting)
    } catch {
      // Retry failed migrations at the next launch. Built-in defaults remain usable.
    }
  }

  private func notifyAppearanceChange() {
    #if !MOMONGA_TESTS
    if home == FileManager.default.homeDirectoryForCurrentUser { CandidateAppearance.notifyChange() }
    #endif
  }

  func saveAppearance(_ appearance: CandidateAppearance) -> Bool {
    let saved = Self.restoring.withLock { busy in
      guard !busy else { return false }
      do {
        try appearance.save(in: home)
        return true
      } catch { return false }
    }
    if saved { notifyAppearanceChange() }
    return saved
  }

  private struct SnapshotSource: Equatable, Sendable {
    let frontend, defaults, compiled, wanxiang, alternate, ice: Data
    let selection: PinyinScheme?
    let bundledDefault: Bool
    let target: RimeSettingsSnapshot.Target?
  }

  // The Rime files and appearance JSON change independently. Compare bytes, not timestamps.
  private typealias CacheEntry = (source: SnapshotSource, appearance: Data?, snapshot: RimeSettingsSnapshot)
  private let snapshotCache = OSAllocatedUnfairLock<CacheEntry?>(initialState: nil)

  // The bundled schema list also includes non-Pinyin layouts. Only manage
  // its Simplified Pinyin entry, never a custom or unknown schema.
  private func target(_ selection: PinyinScheme?, bundled: Bool) -> RimeSettingsSnapshot.Target? {
    if let deployed = selection?.verified(at: rimeDir) { return .scheme(deployed) }
    if bundled, FileManager.default.fileExists(atPath: rimeDir.appendingPathComponent("build/luna_pinyin_simp.schema.yaml").path) {
      return .bundled
    }
    return nil
  }

  private func bundledDefault(in text: String) -> Bool {
    let start = "schema_list:\n  - schema: luna_pinyin_simp\n"
    return text.hasPrefix(start) || text.contains("\n" + start)
  }

  /// Settings as they apply to `target`, which need not be active. A scheme that is
  /// still downloading reads its own file, and the keys librime will use after switching.
  func snapshot(for target: RimeSettingsSnapshot.Target?) -> RimeSettingsSnapshot {
    let current = loadSnapshot()
    guard target != current.target else { return current }
    func read(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }
    let alternate = target == .bundled ? read(bundledCustomURL) : target == .scheme(.ice) ? read(iceCustomURL) : Data()
    var wanxiang = read(wanxiangCustomURL)
    // Installing 万象 adds the new-install settings, so show them before it arrives.
    if target == .scheme(.wanxiang), !FileManager.default.fileExists(atPath: wanxiangSchemaURL.path),
       let seeded = try? RimeDefaults.seeding(RimeDefaults.wanxiang(schema: ""), into: String(decoding: wanxiang, as: UTF8.self)) {
      wanxiang = Data(seeded.utf8)
    }
    let input = SnapshotSource(frontend: read(frontendConfigURL), defaults: read(defaultCustomURL), compiled: Data(),
                               wanxiang: wanxiang, alternate: alternate, ice: read(iceCustomURL),
                               selection: nil, bundledDefault: false, target: target)
    var snap = parseSnapshot(input, compiled: keyboardSeed(for: target))
    snap.appearance = current.appearance
    return snap
  }

  // Use the unpatched base file, never build/default.yaml (which contains the
  // user's edits). A pre-existing default.yaml remains shared across schemes.
  private func keyboardSeed(for target: RimeSettingsSnapshot.Target?) -> String {
    if let original = try? String(contentsOf: rimeDir.appendingPathComponent("default.yaml"), encoding: .utf8) {
      return original
    }
    guard let target else { return "" }
    if target == .scheme(.wanxiang) {
      return "ascii_composer:\n  switch_key:\n    Caps_Lock: clear"
    }
    return (try? String(contentsOf: imeAppURL.appendingPathComponent("Contents/SharedSupport/default.yaml"), encoding: .utf8))
      ?? "ascii_composer:\n  switch_key:\n    Shift_L: inline_ascii\n    Shift_R: commit_text\n    Caps_Lock: clear"
  }

  /// What 恢复默认 restores: the settings a new install starts with.
  func inputDefaults(for target: RimeSettingsSnapshot.Target?) -> RimeSettingsSnapshot {
    var defaults = RimeSettingsSnapshot()
    defaults.target = target
    defaults.emojiEnabled = target != .bundled
    defaults.backtickMiddleDot = true
    return defaults
  }

  /// 鼠须管 keeps its settings and learned words in the same Rime folder as Momonga.
  static let squirrelBundleID = "im.rime.inputmethod.Squirrel"

  /// The installed 鼠须管, found by its bundle identifier whatever the app is called,
  /// in the user's or the system's Input Methods folder.
  func installedSquirrel() -> URL? {
    #if MOMONGA_TESTS
    let system = home.appendingPathComponent("System/Library", isDirectory: true)
    #else
    let system = URL(fileURLWithPath: "/Library", isDirectory: true)
    #endif
    return Uninstaller.installedSquirrel(home: home, systemLibrary: system)
  }

  /// A folder no input method has used yet gets the new-install settings in every 词库.
  /// Squirrel or an earlier Momonga leaves `user.yaml` behind, and that folder keeps what it has.
  func seedNewInstall() {
    let fm = FileManager.default
    guard !fm.fileExists(atPath: rimeDir.appendingPathComponent("user.yaml").path),
          !fm.fileExists(atPath: installationYAMLURL.path) else { return }
    try? withRimeDirectoryLock {
      let groups = [(defaultCustomURL, RimeDefaults.keys.map { [$0] }), (bundledCustomURL, [RimeDefaults.bundledMiddleDot, [RimeDefaults.filter]])]
      for (url, groups) in groups {
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { continue }
        let before = try readText(url, fallback: "")
        let after = try RimeDefaults.seeding(groups, into: before)
        guard after != before else { continue }
        // The filter first: a listed filter librime-lua can't find empties every menu.
        if MomongaFilter.listed(in: after), let data = MomongaFilter.update(at: rimeDir) {
          let filter = rimeDir.appendingPathComponent(MomongaFilter.path)
          try FileManager.default.createDirectory(at: filter.deletingLastPathComponent(), withIntermediateDirectories: true)
          try data.write(to: filter, options: .atomic)
        }
        try after.write(to: url, atomically: true, encoding: .utf8)
      }
    }
  }

  /// Writes Momonga's filter (`MomongaFilter`) when a 词库's file lists it and
  /// the one in the Rime folder is missing or from another release. nil: nothing to change.
  @discardableResult
  func repairFilter() async -> SaveOutcome? {
    await RimeMutations.shared.run {
      let listing = [self.wanxiangCustomURL, self.bundledCustomURL, self.rimeDir.appendingPathComponent("momonga_ice.schema.yaml")].contains {
        (try? String(contentsOf: $0, encoding: .utf8)).map(MomongaFilter.listed) == true
      }
      guard listing, let data = MomongaFilter.update(at: self.rimeDir) else { return nil }
      do { return try await self.commit([self.rimeDir.appendingPathComponent(MomongaFilter.path): data]) ? .applied : .deferred }
      catch { return .failed }
    }
  }

  /// Applies `RimeDefaults.freeingShiftSpace` and `listingFilter` to a 万象 installed
  /// before Momonga had them. nil: nothing to change.
  @discardableResult
  func repairWanxiangPatch() async -> SaveOutcome? {
    await RimeMutations.shared.run {
      guard let schema = try? String(contentsOf: self.wanxiangSchemaURL, encoding: .utf8),
            let before = try? self.readText(self.wanxiangCustomURL, fallback: ""),
            let after = try? RimeDefaults.listingFilter(in: RimeDefaults.freeingShiftSpace(in: before, schema: schema)),
            after != before
      else { return nil }
      do { return try await self.commit([self.wanxiangCustomURL: Data(after.utf8)]) ? .applied : .deferred }
      catch { return .failed }
    }
  }

  /// Lists Momonga's filter in the built-in pinyin's file of a folder set up before it had it,
  /// for the list of learned words. nil: nothing to change, or no such file.
  @discardableResult
  func repairBundledPatch() async -> SaveOutcome? {
    await RimeMutations.shared.run {
      guard FileManager.default.fileExists(atPath: self.bundledCustomURL.path),
            let before = try? self.readText(self.bundledCustomURL, fallback: ""),
            let after = try? RimeDefaults.listingFilter(in: before), after != before
      else { return nil }
      do { return try await self.commit([self.bundledCustomURL: Data(after.utf8)]) ? .applied : .deferred }
      catch { return .failed }
    }
  }

  /// Rebuilds a 雾凇 schema installed before 拼音容错 became a setting, which still has the
  /// rules, and deploys it. The setting starts off there too. nil: nothing to change.
  @discardableResult
  func regenerateIceSchema() async -> SaveOutcome? {
    await RimeMutations.shared.run {
      let url = self.rimeDir.appendingPathComponent("momonga_ice.schema.yaml")
      guard let before = try? String(contentsOf: url, encoding: .utf8),
            let after = IcePinyin.schema(from: before)?.text, after != before
      else { return nil }
      do { return try await self.commit([url: Data(after.utf8)]) ? .applied : .deferred }
      catch { return .failed }
    }
  }

  /// Writes 万象's spelling rules as Momonga writes them now for the installed release, and
  /// deploys them. An install from before 2.0 has upstream's typo rules even with 拼音容错
  /// off; this leaves them out. Rules of the user's own stay. nil: nothing to change.
  @discardableResult
  func recomposeWanxiangSpelling() async -> SaveOutcome? {
    await RimeMutations.shared.run {
      guard self.isWanxiangInstalled(),
            let before = try? self.readText(self.wanxiangCustomURL, fallback: "patch:\n"),
            let after = try? PinyinSpelling.recomposingWanxiang(before, algebra: self.wanxiangAlgebra()),
            after != before
      else { return nil }
      do { return try await self.commit([self.wanxiangCustomURL: Data(after.utf8)]) ? .applied : .deferred }
      catch { return .failed }
    }
  }

  /// Gives a 万象 installed by an earlier version the extra words, or this version's copy of
  /// them, and deploys them. nil: nothing to change.
  @discardableResult
  func addExtraWords(from bundled: URL? = WanxiangInstall.bundledWords) async -> SaveOutcome? {
    await RimeMutations.shared.run {
      let main = self.rimeDir.appendingPathComponent("wanxiang.dict.yaml")
      let table = self.rimeDir.appendingPathComponent(WanxiangInstall.wordsFile)
      guard self.isWanxiangInstalled(), let bundled, let words = try? Data(contentsOf: bundled),
            let before = try? String(contentsOf: main, encoding: .utf8),
            let after = try? PersonalDictionary.integrated(before, table: WanxiangInstall.wordsTable),
            after != before || (try? Data(contentsOf: table)) != words
      else { return nil }
      do { return try await self.commit([main: Data(after.utf8), table: words]) ? .applied : .deferred }
      catch { return .failed }
    }
  }

  /// The installed `wanxiang_algebra.yaml`, which 万象's spelling rules come from.
  func wanxiangAlgebra() -> String? {
    try? String(contentsOf: rimeDir.appendingPathComponent(WanxiangAlgebra.fileName), encoding: .utf8)
  }

  func loadSnapshot() -> RimeSettingsSnapshot {
    func read(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }
    let compiled = read(compiledDefaultURL)
    let cached = snapshotCache.withLock { $0 }
    lazy var buildDefText = String(data: compiled, encoding: .utf8) ?? ""
    let unchanged = cached?.source.compiled == compiled
    let selection = unchanged ? cached?.source.selection : PinyinScheme.compiledSelection(in: buildDefText)
    let bundled = unchanged ? cached?.source.bundledDefault == true : selection == nil && bundledDefault(in: buildDefText)
    let active = target(selection, bundled: bundled)
    let useIce = active == .scheme(.ice) || (active == nil && IcePinyin.isInstalled(at: rimeDir) && !isWanxiangInstalled())
    let ice = read(iceCustomURL)
    let input = SnapshotSource(frontend: read(frontendConfigURL), defaults: read(defaultCustomURL),
                               compiled: compiled, wanxiang: read(wanxiangCustomURL),
                               alternate: useIce ? ice : active == .bundled ? read(bundledCustomURL) : Data(), ice: ice,
                               selection: selection, bundledDefault: bundled, target: useIce ? .scheme(.ice) : active)
    let bytes = try? CandidateAppearance.contents(of: appearanceFile)
    var snap: RimeSettingsSnapshot
    if let cached, cached.source == input {
      if cached.appearance == bytes { return cached.snapshot }
      snap = cached.snapshot
    } else {
      snap = parseSnapshot(input, compiled: buildDefText)
    }
    if let cached, cached.appearance == bytes {
      snap.appearance = cached.snapshot.appearance
    } else {
      snap.appearance = (try? bytes.map(CandidateAppearance.decode)) ?? CandidateAppearance()
    }
    snapshotCache.withLock { [snap] in $0 = (input, bytes, snap) }
    return snap
  }

  private func parseSnapshot(_ input: SnapshotSource, compiled buildDefText: String) -> RimeSettingsSnapshot {
    var snap = RimeSettingsSnapshot()
    snap.target = input.target
    let useAlternate = input.target == .scheme(.ice) || input.target == .bundled
    let sqText = String(data: input.frontend, encoding: .utf8) ?? ""
    snap.asciiModeApps = RimePatchText.asciiApps(in: sqText)
    let defaults = RimePatchText.values(in: String(data: input.defaults, encoding: .utf8) ?? "")
    let wxText = String(data: input.wanxiang, encoding: .utf8) ?? ""
    let wx = RimePatchText.values(in: wxText)
    let schemeText = useAlternate ? String(data: input.alternate, encoding: .utf8) ?? "" : wxText
    let active = useAlternate ? RimePatchText.values(in: schemeText) : wx

    lazy var fallback = compiledDefaults(in: buildDefText)
    func action(_ key: String) -> AsciiSwitchAction {
      let value = defaults["ascii_composer/switch_key/" + key] ?? fallback[key] ?? ""
      return AsciiSwitchAction(rawValue: value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))) ?? .commitCode
    }
    snap.shiftLAction = action("Shift_L")
    snap.shiftRAction = action("Shift_R")
    snap.capsLockAction = action("Caps_Lock")

    let ice = input.target == .scheme(.ice)
    let iceValues = ice ? active : RimePatchText.values(in: String(decoding: input.ice, as: UTF8.self))
    let iceSpelling = PinyinSpelling.ice(iceValues)
    let wanxiangSpelling = PinyinSpelling.wanxiang(wx)?.spelling
    switch input.target {
    case .scheme(.ice):
      snap.canEditFuzzyPinyin = iceSpelling != nil
      snap.fuzzyPinyin = iceSpelling?.pairs ?? []
      snap.pinyinLayout = iceSpelling?.layout
      snap.traditional = iceValues[TraditionalCharacters.iceKey] == "1"
    case .scheme(.wanxiang):
      snap.canEditFuzzyPinyin = wanxiangSpelling != nil
      snap.fuzzyPinyin = wanxiangSpelling?.pairs ?? []
      snap.pinyinLayout = wanxiangSpelling?.layout
      snap.traditional = wx[TraditionalCharacters.wanxiangKey] == "1"
    case .bundled, nil:
      let list = FuzzyPinyinPair.decode(active[FuzzyPinyinPair.patchKey])
      snap.canEditFuzzyPinyin = list != nil
      snap.fuzzyPinyin = list?.pairs ?? []
      // A choice made here waits in the 词库 files.
      snap.pinyinLayout = wanxiangSpelling?.layout ?? iceSpelling?.layout
      snap.traditional = (wx[TraditionalCharacters.wanxiangKey] ?? iceValues[TraditionalCharacters.iceKey]) == "1"
    }
    snap.asciiPunctuation = active[input.target == .bundled ? TypingSwitches.bundledAsciiPunct : TypingSwitches.asciiPunct] == "1"
    snap.fullShape = input.target.map { active[Self.fullShapeKey($0)] == "1" } ?? false
    if input.target != .bundled {
      snap.emojiEnabled = active["switches/@3/reset"].map { $0 == "1" } ?? ice
    }
    if let v = wx["switches/@5/reset"] { snap.contextReorderEnabled = v == "1" }
    if ice { snap.enableCorrection = iceSpelling?.correction == true }
    else if let v = wx[PinyinSpelling.wanxiangCorrectionKey] { snap.enableCorrection = v == "true" }
    if let v = wx["translator/contextual_suggestions"] { snap.contextualSuggestions = v != "false" }
    snap.backtickMiddleDot = wx["'punctuator/half_shape/`'"]?.contains("·") == true
    return snap
  }

  /// `deferred`: the files are saved, and the input method applies them when it next starts.
  enum SaveOutcome: Equatable, Sendable { case applied, deferred, failed }

  func save(_ snap: RimeSettingsSnapshot, replacing settings: AppSettings? = nil,
            resetting reset: ResetScope? = nil) async -> SaveOutcome {
    await RimeMutations.shared.run {
      do {
        var files = try self.patchedFiles(snap, resetting: reset)
        if files.isEmpty && settings == nil { return await self.deploy() ? .applied : .failed }
        if let settings { files[self.settingsFile] = try JSONEncoder().encode(settings) }
        if reset == .all {
          try await self.commitWithSafetyBackup(files, appearance: CandidateAppearance())
          return .applied
        }
        return try await self.commit(files) ? .applied : .deferred
      } catch { return .failed }
    }
  }

  func saveAndReload(_ snap: RimeSettingsSnapshot, replacing settings: AppSettings? = nil,
                     resetting reset: ResetScope? = nil) async -> Bool {
    await save(snap, replacing: settings, resetting: reset) != .failed
  }

  private func readText(_ url: URL, fallback: String) throws -> String {
    guard FileManager.default.fileExists(atPath: url.path) else { return fallback }
    return try String(contentsOf: url, encoding: .utf8)
  }

  // Resolve all three fallbacks in one pass. A key's first nonempty value wins.
  private func compiledDefaults(in text: String) -> [String: String] {
    var values = [String: String]()
    var switches = Int.max
    for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      let indent = line.prefix { $0 == " " }.count
      if indent <= switches { switches = trimmed == "switch_key:" ? indent : .max }
      guard indent > switches, let colon = trimmed.firstIndex(of: ":") else { continue }
      let key = String(trimmed[..<colon])
      guard ["Shift_L", "Shift_R", "Caps_Lock"].contains(key), values[key] == nil else { continue }
      let value = YAMLScalar.withoutComment(String(trimmed[trimmed.index(after: colon)...]))
      if !value.isEmpty { values[key] = value }
      if values.count == 3 { break }
    }
    return values
  }

  /// Writes `snap.target`'s own file, which need not be the active scheme, so a
  /// scheme that is still downloading starts with the choices made in the guide.
  private func patchedFiles(_ snap: RimeSettingsSnapshot, resetting reset: ResetScope?) throws -> [URL:Data] {
    let fm = FileManager.default
    let resetAllSchemes = reset == .all

    let current = snapshot(for: snap.target)
    func changed<T: Equatable>(_ key: KeyPath<RimeSettingsSnapshot, T>) -> Bool {
      reset != nil || snap[keyPath: key] != current[keyPath: key]
    }

    let frontend = try readText(frontendConfigURL, fallback: "patch:\n")
    var defaults: [(String, String?)] = []
    if changed(\.shiftLAction) { defaults.append(("ascii_composer/switch_key/Shift_L", snap.shiftLAction.rawValue)) }
    if changed(\.shiftRAction) { defaults.append(("ascii_composer/switch_key/Shift_R", snap.shiftRAction.rawValue)) }
    if changed(\.capsLockAction) { defaults.append(("ascii_composer/switch_key/Caps_Lock", snap.capsLockAction.rawValue)) }
    if reset != nil { defaults.append(RimeDefaults.pageSize) }
    var result: [URL: Data] = [:]
    if !defaults.isEmpty || fm.fileExists(atPath: defaultCustomURL.path) {
      let source = try readText(defaultCustomURL, fallback: "patch:\n")
      result[defaultCustomURL] = Data(try RimePatchText.applying(defaults, to: source).utf8)
    }
    if RimePatchText.asciiApps(in: frontend) != snap.asciiModeApps.sorted() {
      result[frontendConfigURL] = Data(try RimePatchText.applying([], to: frontend, asciiApps: snap.asciiModeApps).utf8)
    }

    /// 英文标点 and 全角字符 in a 词库's file. A key is written to turn its switch on, and to turn it
    /// off only where one was written before, so a new install's files stay as they were.
    func switchEdits(_ values: [String: String], for target: RimeSettingsSnapshot.Target) -> [(String, String?)] {
      var edits: [(String, String?)] = []
      let punctuation = target == .bundled ? TypingSwitches.bundledAsciiPunct : TypingSwitches.asciiPunct
      if changed(\.asciiPunctuation) && (snap.asciiPunctuation || values[punctuation] != nil) {
        edits.append((punctuation, snap.asciiPunctuation ? "1" : "0"))
      }
      let shape = Self.fullShapeKey(target)
      if changed(\.fullShape) && (snap.fullShape || values[shape] != nil) {
        edits.append((shape, snap.fullShape ? "1" : "0"))
      }
      return edits
    }

    if snap.target == .bundled || (resetAllSchemes && fm.fileExists(atPath: bundledCustomURL.path)) {
      let source = try readText(bundledCustomURL, fallback: "patch:\n")
      let values = RimePatchText.values(in: source)
      var edits = switchEdits(values, for: .bundled)
      let key = FuzzyPinyinPair.patchKey
      if let old = FuzzyPinyinPair.decode(values[key]) {
        if old.pairs != snap.fuzzyPinyin { edits.append((key, FuzzyPinyinPair.encode(snap.fuzzyPinyin))) }
      } else if !snap.fuzzyPinyin.isEmpty {
        throw CocoaError(.fileWriteUnknown)
      }
      edits += reset != nil ? RimeDefaults.bundledMiddleDot : []
      if !edits.isEmpty { result[bundledCustomURL] = Data(try RimePatchText.applying(edits, to: source).utf8) }
    }

    // 拼音方式 and 繁体字 are one setting for both 词库, so a change goes to both files, even one
    // whose 词库 isn't installed yet. The other file keeps its own 模糊拼音 and 拼音容错.
    // `canEditFuzzyPinyin` tells what the draft was made from: false while the row showed 自定义
    // for rules of the user's own, which a layout picked there replaces. A draft made before the
    // user wrote such rules still has the layout it showed then, and that goes nowhere.
    let takesOver = !snap.canEditFuzzyPinyin && snap.pinyinLayout != nil
    let layoutChanged = snap.pinyinLayout != nil && changed(\.pinyinLayout)
      && (current.pinyinLayout != nil || takesOver || reset != nil)
    let traditionalChanged = changed(\.traditional)
    /// The spelling to write: the snapshot's in the target's file, where anything but taking over
    /// needs Momonga's rules. In the other file only a layout changes. Rules of the user's own stay
    /// there, and through 恢复默认.
    func spelling(_ old: PinyinSpelling?, target: Bool, correction: Bool) throws -> PinyinSpelling? {
      guard target else {
        guard var old, layoutChanged, let layout = snap.pinyinLayout else { return nil }
        old.layout = layout
        return old
      }
      guard let old else {
        if takesOver, let layout = snap.pinyinLayout {
          return PinyinSpelling(layout: layout, pairs: snap.fuzzyPinyin, correction: correction)
        }
        if !snap.fuzzyPinyin.isEmpty || correction { throw CocoaError(.fileWriteUnknown) }
        return nil
      }
      return PinyinSpelling(layout: snap.pinyinLayout ?? old.layout, pairs: snap.fuzzyPinyin, correction: correction)
    }
    func traditionalEdit(_ values: [String: String], key: String) -> [(String, String?)] {
      let value = snap.traditional ? "1" : nil
      return traditionalChanged && values[key] != value ? [(key, value)] : []
    }

    let hasIceCustom = fm.fileExists(atPath: iceCustomURL.path)
    let iceTarget = snap.target == .scheme(.ice) || (resetAllSchemes && (hasIceCustom || IcePinyin.isInstalled(at: rimeDir)))
    if iceTarget || layoutChanged || traditionalChanged {
      let iceText = try readText(iceCustomURL, fallback: "patch:\n")
      let values = RimePatchText.values(in: iceText)
      var edits = iceTarget ? switchEdits(values, for: .scheme(.ice)) : []
      if let new = try spelling(PinyinSpelling.ice(values), target: iceTarget, correction: snap.enableCorrection) {
        edits += new.iceEdits(values)
      }
      if iceTarget && changed(\.emojiEnabled) {
        edits.append(("switches/@3/reset", (resetAllSchemes || snap.emojiEnabled) ? "1" : "0"))
      }
      edits += traditionalEdit(values, key: TraditionalCharacters.iceKey)
      var patched = try RimePatchText.applying(edits, to: iceText)
      if resetAllSchemes {
        // 长句增强's patch stays while its model's files are here, as in 万象's file.
        let model = LanguageModel.available && !LanguageModel.installed(at: rimeDir).isEmpty
        if let text = try? PinyinScheme.ice.configuringLanguageModel(in: patched, installed: model) { patched = text }
      }
      if !edits.isEmpty || (iceTarget && hasIceCustom) {
        result[iceCustomURL] = Data(patched.utf8)
      }
    }

    let hasWanxiangCustom = fm.fileExists(atPath: wanxiangCustomURL.path)
    let wanxiangTarget = snap.target == .scheme(.wanxiang) || (resetAllSchemes && (isWanxiangInstalled() || hasWanxiangCustom))
    if wanxiangTarget || layoutChanged || traditionalChanged {
      var wxText = try readText(wanxiangCustomURL, fallback: "patch:\n")
      let wxValues = RimePatchText.values(in: wxText)
      var edits: [(String, String?)] = []
      if wanxiangTarget {
        if changed(\.emojiEnabled) { edits.append(("switches/@3/reset", (resetAllSchemes || snap.emojiEnabled) ? "1" : "0")) }
        if changed(\.contextReorderEnabled) { edits.append(("switches/@5/reset", snap.contextReorderEnabled ? "1" : "0")) }
        if changed(\.enableCorrection) { edits.append((PinyinSpelling.wanxiangCorrectionKey, String(snap.enableCorrection))) }
        if changed(\.contextualSuggestions) { edits.append(("translator/contextual_suggestions", String(snap.contextualSuggestions))) }
        edits += switchEdits(wxValues, for: .scheme(.wanxiang))
      }
      let old = PinyinSpelling.wanxiang(wxValues)?.spelling
      if let new = try spelling(old, target: wanxiangTarget, correction: wanxiangTarget ? snap.enableCorrection : old?.correction == true) {
        edits += new.wanxiangEdits(wxValues, fix: wanxiangAlgebra().flatMap(WanxiangAlgebra.fixIndex))
      }
      edits += traditionalEdit(wxValues, key: TraditionalCharacters.wanxiangKey)
      if wanxiangTarget && changed(\.backtickMiddleDot) {
        let schema = try readText(wanxiangSchemaURL, fallback: "")
        edits += RimeDefaults.wanxiangMiddleDot(snap.backtickMiddleDot,
                                                alphabet: RimeDefaults.wanxiangAlphabet(custom: wxValues, schema: schema))
      }
      wxText = try RimePatchText.applying(edits, to: wxText)
      if resetAllSchemes {
        // No grammar; 长句增强's patch stays while its model's files are here.
        let model = LanguageModel.available && !LanguageModel.installed(at: rimeDir).isEmpty
        if let patched = try? PinyinScheme.configuringLanguageModel(
          in: PinyinScheme.configuringGrammar(in: wxText, installed: false), installed: model) {
          wxText = patched
        }
      }
      if !edits.isEmpty || (wanxiangTarget && hasWanxiangCustom) {
        result[wanxiangCustomURL] = Data(wxText.utf8)
      }
    }

    return result
  }

  /// Where each 词库 lists librime's full_shape switch.
  static func fullShapeKey(_ target: RimeSettingsSnapshot.Target) -> String {
    switch target {
    case .scheme(.wanxiang): TypingSwitches.wanxiangFullShape
    case .scheme(.ice): TypingSwitches.iceFullShape
    case .bundled: TypingSwitches.bundledFullShape
    }
  }

  @discardableResult
  func withRimeDirectoryLock<T>(_ body: () throws -> T) throws -> T {
    try RimeDirectoryLock.withLock(at: rimeDir, body)
  }

  func deploy() async -> Bool { await request() == true }

  private func validateYAML(_ data: Data, for url: URL) async throws {
    guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
    let kind: String?
    let contents: Data
    if url.lastPathComponent.hasSuffix(".dict.yaml") {
      // Only the header is YAML. The body may contain private words.
      let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      guard let end = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "..." }) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      contents = Data(lines[...end].joined(separator: "\n").utf8)
      kind = String(url.lastPathComponent.dropLast(".dict.yaml".count))
    } else if url.lastPathComponent.hasSuffix(".schema.yaml") {
      // A whole schema only has to parse.
      contents = data
      kind = nil
    } else {
      contents = data
      kind = "patch"
    }
    let binPath = imeBinPath
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      DispatchQueue.global(qos: .userInitiated).async {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
          try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
          defer { try? fm.removeItem(at: dir) }
          let file = dir.appendingPathComponent("config.yaml")
          try contents.write(to: file, options: .withoutOverwriting)
          let validator = Process()
          validator.executableURL = URL(fileURLWithPath: binPath)
          validator.arguments = ["--validate-yaml", file.path] + (kind.map { [$0] } ?? [])
          validator.standardOutput = FileHandle.nullDevice
          validator.standardError = FileHandle.nullDevice
          try validator.run()
          validator.waitUntilExit()
          guard validator.terminationStatus == 0 else {
            cont.resume(throwing: CocoaError(.fileReadCorruptFile))
            return
          }
          cont.resume(returning: ())
        } catch {
          cont.resume(throwing: error)
        }
      }
    }
  }

  func commitWithSafetyBackup(_ files: [URL: Data], appearance: CandidateAppearance?) async throws {
    // The caller holds RimeMutations.shared. Reserve writes until the entire
    // transaction finishes, including rollback, without holding a lock across await.
    Self.restoring.withLock { $0 = true }
    defer { Self.restoring.withLock { $0 = false } }
    let backedUp = await Task.detached(priority: .userInitiated) { self.createSafetyBackup() }.value
    guard backedUp else {
      throw UpdateArchive.error(L("无法创建安全备份，已取消操作", "Could not create a safety backup. Operation canceled."))
    }
    if files.isEmpty, let appearance {
      try appearance.save(in: home)
      notifyAppearanceChange()
      return
    }
    try await commit(files, appearance: appearance)
  }

  /// Returns false when the input method isn't running. Saved files stay in place,
  /// and the input method deploys them when it starts.
  @discardableResult
  private func commit(_ files: [URL:Data], appearance: CandidateAppearance? = nil) async throws -> Bool {
    let files = withFilter(files)
    // An untouched file is not part of this change. Never let it block the save.
    for (url, data) in files where url.pathExtension == "yaml" && (try? Data(contentsOf: url)) != data {
      try await validateYAML(data, for: url)
    }

    // Hold the cross-process Rime directory lock during filesystem mutations only,
    // releasing before awaiting IME deployment so MomongaIME can never deadlock.
    let (previous, written, writeError): ([URL: Data], [URL], Error?) = try await RimeDirectoryLock.withLockAsync(at: rimeDir) {
      let fm = FileManager.default
      var previous: [URL: Data] = [:]
      for (url, _) in files {
        if fm.fileExists(atPath: url.path) {
          let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
          guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
          previous[url] = try Data(contentsOf: url)
        }
      }
      var written = [URL]()
      do {
        for (url, data) in files where previous[url] != data {
          let previousMtime = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
          try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
          try data.write(to: url, options: .atomic)
          if url.pathExtension == "yaml", let previousMtime {
            let now = Date()
            if previousMtime.timeIntervalSince1970.rounded(.down) >= now.timeIntervalSince1970.rounded(.down) {
              try? fm.setAttributes([.modificationDate: previousMtime.addingTimeInterval(1)], ofItemAtPath: url.path)
            }
          }
          written.append(url)
        }
        return (previous, written, nil)
      } catch {
        return (previous, written, error)
      }
    }

    var sent = false
    var deployed = true
    do {
      if let writeError { throw writeError }
      if files.keys.contains(where: { $0.pathExtension == "yaml" }) {
        sent = true
        switch await request() {
        case true?: break
        case nil:
          // librime compares file times at startup and deploys these changes then.
          sent = false
          deployed = false
        case false?:
          throw UpdateArchive.error(L("输入法尚未确认更改", "The input method hasn’t confirmed the changes."))
        }
      }
      // Publish appearance last. A failed atomic write leaves the old preferences
      // intact and rolls back the YAML/settings transaction below.
      if let appearance {
        try appearance.save(in: home)
        notifyAppearanceChange()
      }
    } catch {
      var failed: Bool = (try? await RimeDirectoryLock.withLockAsync(at: rimeDir) {
        let fm = FileManager.default
        var restoreFailed = false
        for url in written.reversed() {
          do {
            if let old = previous[url] {
              let writtenMtime = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
              try old.write(to: url, options: .atomic)
              if url.pathExtension == "yaml",
                 let writtenMtime,
                 writtenMtime.timeIntervalSince1970.rounded(.down) >= Date().timeIntervalSince1970.rounded(.down) {
                try? fm.setAttributes([.modificationDate: writtenMtime.addingTimeInterval(1)], ofItemAtPath: url.path)
              }
            } else {
              try fm.removeItem(at: url)
            }
          } catch { restoreFailed = true }
        }
        return restoreFailed
      }) ?? true
      if sent && !written.isEmpty { if !(await deploy()) { failed = true } }
      if failed { throw UpdateArchive.error(L("恢复原文件失败，请检查备份", "Could not restore original files. Check your backup.")) }
      throw error
    }
    return deployed
  }

  /// A file that lists Momonga's filter goes with the filter, or librime-lua empties every menu.
  private func withFilter(_ files: [URL: Data]) -> [URL: Data] {
    var files = files
    let filter = rimeDir.appendingPathComponent(MomongaFilter.path)
    if files[filter] == nil,
       files.contains(where: { $0.key.pathExtension == "yaml" && MomongaFilter.listed(in: String(decoding: $0.value, as: UTF8.self)) }),
       let data = MomongaFilter.update(at: rimeDir) {
      files[filter] = data
    }
    return files
  }

  private func triggerSync() -> Bool {
    guard inputMethodPID() != nil, syncState().enabled else { return false }
    if let syncNotifier {
      syncNotifier()
      return true
    }
    DistributedNotificationCenter.default().postNotificationName(
      .init("MomongaSyncNotification"),
      object: "quiet",
      userInfo: nil,
      deliverImmediately: true
    )
    return true
  }

  func openRimeDirectory() {
    NSWorkspace.shared.open(rimeDir)
  }

  func integratePinyin(at root: URL, scheme: PinyinScheme) throws {
    guard root.standardizedFileURL.path == rimeDir.standardizedFileURL.path else { throw CocoaError(.fileWriteNoPermission) }
    try RimeDirectoryLock.withLock(at: root) {
      let fm = FileManager.default
      let personal = root.appendingPathComponent("personal.dict.yaml")
      if !fm.fileExists(atPath: personal.path) {
        // Honour edits made before installing Wanxiang, including an intentionally empty list.
        let settings = (try? JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: settingsFile))) ?? AppSettings()
        let initial = try PersonalDictionary.text(for: settings.dictationTerms(), existing: nil, lookup: phraseReadings)
        try Data(initial.text.utf8).write(to: personal, options: .withoutOverwriting)
      } else {
        // Words saved before this scheme arrived now take their readings from its dictionaries.
        let saved = try String(contentsOf: personal, encoding: .utf8)
        let refreshed = try PersonalDictionary.refreshed(saved, lookup: phraseReadings)
        if refreshed != saved { try refreshed.write(to: personal, atomically: true, encoding: .utf8) }
      }
      let file = root.appendingPathComponent(scheme.id + ".dict.yaml")
      let text = try String(contentsOf: file, encoding: .utf8)
      let result = try PersonalDictionary.integrated(text)
      if text != result {
        let previousMtime = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date
        try result.write(to: file, atomically: true, encoding: .utf8)
        if let previousMtime,
           previousMtime.timeIntervalSince1970.rounded(.down) >= Date().timeIntervalSince1970.rounded(.down) {
          try? fm.setAttributes([.modificationDate: previousMtime.addingTimeInterval(1)], ofItemAtPath: file.path)
        }
      }
    }
  }

  enum TermSync: Equatable, Sendable {
    case saved(included: Int, skipped: Int, hasScheme: Bool)
    /// Saved while the input method wasn't running. It loads the words when it starts.
    case deferred(included: Int)
    case missingValidator, failure
    /// The pinyin the user typed for a word can't be its reading.
    case invalidReading
  }

  /// Writes `terms` into the personal dictionary. `readings` holds pinyin the user typed, by
  /// word; a nil reading returns the word to the one from the dictionaries.
  func syncTermsToPersonalDict(_ terms: [String], readings: [String: String?] = [:]) async -> TermSync {
    await RimeMutations.shared.run {
      do { return try await self.writeTerms(terms, readings: readings) }
      catch { return FileManager.default.isExecutableFile(atPath: self.imeBinPath) ? .failure : .missingValidator }
    }
  }

  /// The pinyin a word has in the personal dictionary.
  func personalReading(for term: String) -> PersonalDictionary.Reading? {
    guard let word = PersonalDictionary.clean(term),
          let text = try? String(contentsOf: personalDictURL, encoding: .utf8) else { return nil }
    return PersonalDictionary.readings(in: text)[word]
  }

  /// Phrase lists that give a word its reading: 万象's, then 雾凇's. Not the tables of
  /// single characters or of common mistakes: a lone character keeps its most common reading.
  func phraseReadings(_ phrases: Set<String>) -> [String: String] {
    let files = ["dicts/jichu", "dicts/diming", "dicts/mingren", "dicts/yiren", "momonga_ice/cn_dicts/base",
                 "momonga_ice/cn_dicts/ext", "momonga_ice/cn_dicts/tencent", "momonga_ice/cn_dicts/others"]
    return PersonalDictionary.readings(of: phrases, in: files.map { rimeDir.appendingPathComponent($0 + ".dict.yaml") })
  }

  /// Which of `texts` the 词库's dictionaries have: 万象's and 雾凇's phrase lists, and the
  /// built-in pinyin's word list in the input method.
  func listedPhrases(_ texts: Set<String>) -> Set<String> {
    let builtIn = imeAppURL.appendingPathComponent("Contents/SharedSupport/essay.txt")
    return Set(phraseReadings(texts).keys).union(LearnedTerms.words(texts, inWordList: builtIn))
  }

  private func writeTerms(_ terms: [String], readings: [String: String?]) async throws -> TermSync {
    let existingOnDisk = FileManager.default.fileExists(atPath: personalDictURL.path)
      ? try String(contentsOf: personalDictURL, encoding: .utf8) : nil
    let output = try PersonalDictionary.text(for: terms, existing: existingOnDisk, changes: readings, lookup: phraseReadings)
    var changes = [URL: Data]()
    var hasScheme = false
    if output.text != existingOnDisk { changes[personalDictURL] = Data(output.text.utf8) }
    for scheme in PinyinScheme.allCases {
      let main = rimeDir.appendingPathComponent(scheme.id + ".dict.yaml")
      guard FileManager.default.fileExists(atPath: main.path) else { continue }
      hasScheme = true
      let text = try String(contentsOf: main, encoding: .utf8)
      let integrated = try PersonalDictionary.integrated(text)
      if integrated != text { changes[main] = Data(integrated.utf8) }
    }
    let deployed = changes.isEmpty ? true : try await commit(changes)
    let skipped = terms.count - output.count
    if !deployed && skipped == 0 { return .deferred(included: output.count) }
    return .saved(included: output.count, skipped: skipped, hasScheme: hasScheme)
  }

  private var autoSyncPauseFile: URL { rimeDir.appendingPathComponent(".momonga-auto-sync-paused") }
  private var syncReceipt: URL { rimeDir.appendingPathComponent(".momonga-sync-confirmation.json") }
  private var cloudRoot: URL {
    home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
  }

  var suggestedSyncFolder: URL { cloudRoot.appendingPathComponent("Momonga", isDirectory: true) }

  // This is the user's confirmation in Momonga, never a macOS permission grant.
  private struct SyncConfirmation: Codable {
    let path: String
    let device: String
    let date: Date
  }

  struct SyncState: Equatable, Sendable {
    let path: String?
    let device: String?
    let paused: Bool
    let accessible: Bool
    let confirmed: Date?

    var enabled: Bool { !paused && accessible && device != nil }
    var syncsProfile: Bool { enabled && confirmed != nil }
    var folder: URL? {
      guard let path, path.hasPrefix("/"), path != "/" else { return nil }
      return URL(fileURLWithPath: path, isDirectory: true)
    }
  }

  func syncState() -> SyncState {
    let config = RimeSyncConfiguration(at: installationYAMLURL)
    let receipt = (try? Data(contentsOf: syncReceipt)).flatMap { try? JSONDecoder().decode(SyncConfirmation.self, from: $0) }
    let confirmed = receipt?.path == config.path && receipt?.device == config.installationID ? receipt?.date : nil
    let fm = FileManager.default
    let accessible = config.directory.map { fm.isReadableFile(atPath: $0.path) && fm.isWritableFile(atPath: $0.path) } ?? false
    return SyncState(path: config.path, device: config.installationID, paused: fm.fileExists(atPath: autoSyncPauseFile.path),
                     accessible: accessible, confirmed: confirmed)
  }

  func withProfile<T>(at expected: SyncState, _ operation: (URL, URL) throws -> T) throws -> T {
    guard expected.syncsProfile, let folder = expected.folder else { throw SyncFailure.inactive }
    return try RimeDirectoryLock.withLock(at: rimeDir, wait: false) {
      guard syncState() == expected else { throw SyncFailure.changed }
      return try operation(rimeDir, folder)
    }
  }

  /// Keeps a reset or import on this Mac, or lets the next sync share it.
  func keepProfileLocal(_ keep: Bool) throws {
    try RimeDirectoryLock.withLock(at: rimeDir) { try ProfileSync.keepLocal(root: rimeDir, keep) }
  }

  /// Gives this Mac its own word-sync ID after settings sync found the Rime
  /// folder copied from another Mac. The confirmation moves to the new ID.
  func renewSyncIdentity(from expected: SyncState) throws {
    try RimeDirectoryLock.withLock(at: rimeDir) {
      guard syncState() == expected, let path = expected.path, let date = expected.confirmed else { throw SyncFailure.changed }
      let old = try String(contentsOf: installationYAMLURL, encoding: .utf8)
      try RimeSyncConfiguration.renewingID(old, directory: path).write(to: installationYAMLURL, atomically: true, encoding: .utf8)
      do {
        let config = RimeSyncConfiguration(at: installationYAMLURL)
        guard config.path == path, let device = config.installationID, device != expected.device else { throw SyncFailure.access }
        try JSONEncoder().encode(SyncConfirmation(path: path, device: device, date: date)).write(to: syncReceipt, options: .atomic)
      } catch {
        try? old.write(to: installationYAMLURL, atomically: true, encoding: .utf8)
        throw error
      }
    }
  }

  func syncDisplayPath(_ folder: URL) -> String {
    if folder.path == cloudRoot.appendingPathComponent("RimeSync").path {
      return L("iCloud 云盘中的原同步文件夹", "Existing folder in iCloud Drive")
    }
    let root = cloudRoot.path + "/"
    guard folder.path.hasPrefix(root) else { return folder.path }
    return L("iCloud 云盘 / ", "iCloud Drive / ") + String(folder.path.dropFirst(root.count))
  }

  enum SyncAction: Sendable { case connect(URL), pause, disconnect, request }
  enum SyncOutcome { case saved, requested, deferred }
  enum SyncFailure: Error { case changed, noCloud, chooseFolder, inactive, access }

  @discardableResult
  func changeSync(_ action: SyncAction, from expected: SyncState) throws -> SyncOutcome {
    return try RimeDirectoryLock.withLock(at: rimeDir, wait: false) {
      let current = syncState()
      guard current.path == expected.path, current.device == expected.device,
            current.paused == expected.paused, current.confirmed == expected.confirmed else { throw SyncFailure.changed }
      switch action {
      case .request:
        guard current.enabled, let folder = current.folder else { throw SyncFailure.access }
        try RimeSyncSafety.validate(userDir: rimeDir, syncDir: folder)
        guard triggerSync() else {
          if current.syncsProfile { return .deferred }
          throw SyncFailure.inactive
        }
        return .requested
      case .pause:
        try Data().write(to: autoSyncPauseFile, options: .atomic)
        return .saved
      case .disconnect:
        // Withdraw this Mac's name from the folder. Documents and merged results stay.
        if let folder = current.folder { try? ProfileSync.leave(root: rimeDir, folder: folder) }
        let old = try String(contentsOf: installationYAMLURL, encoding: .utf8)
        try RimeSyncConfiguration.disconnecting(old).write(to: installationYAMLURL, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: syncReceipt)
        return .saved
      case .connect(let folder):
        return try connectSyncFolder(folder, wasPaused: current.paused)
      }
    }
  }

  private func connectSyncFolder(_ target: URL, wasPaused: Bool) throws -> SyncOutcome {
    let fm = FileManager.default
    let pid = inputMethodPID()
    let path = target.path
    guard target.isFileURL, path.hasPrefix("/"), !target.pathComponents.contains(".."), !target.pathComponents.contains("."),
          path != "/", path != home.path, path != cloudRoot.path,
          !path.hasPrefix(rimeDir.path + "/") || path == rimeDir.appendingPathComponent("sync").path,
          path != rimeDir.path, !rimeDir.path.hasPrefix(path + "/"),
          !path.contains("\n"), !path.contains("\r") else { throw SyncFailure.chooseFolder }
    if path.hasPrefix(cloudRoot.path + "/") {
      guard fm.ubiquityIdentityToken != nil, fm.fileExists(atPath: cloudRoot.path) else { throw SyncFailure.noCloud }
    }
    try RimeSyncSafety.validate(userDir: rimeDir, syncDir: target)
    let old = fm.fileExists(atPath: installationYAMLURL.path)
      ? try String(contentsOf: installationYAMLURL, encoding: .utf8) : nil
    let text = RimeSyncConfiguration.updating(old ?? "", directory: path)
    let priorReceipt = fm.fileExists(atPath: syncReceipt.path) ? try Data(contentsOf: syncReceipt) : nil
    let existed = fm.fileExists(atPath: path)
    // Never recreate a disconnected volume or missing cloud provider hierarchy.
    if !existed { try fm.createDirectory(at: target, withIntermediateDirectories: false) }
    var written = false, confirmed = false, resumed = false
    do {
      guard fm.isReadableFile(atPath: path), fm.isWritableFile(atPath: path) else { throw SyncFailure.access }
      if text != old {
        try text.write(to: installationYAMLURL, atomically: true, encoding: .utf8)
        written = true
      }
      let config = RimeSyncConfiguration(at: installationYAMLURL)
      guard config.path == path, let device = config.installationID else { throw SyncFailure.access }
      let receipt = SyncConfirmation(path: path, device: device, date: Date())
      try JSONEncoder().encode(receipt).write(to: syncReceipt, options: .atomic)
      confirmed = true
      if wasPaused {
        try fm.removeItem(at: autoSyncPauseFile)
        resumed = true
      }
      // An inactive input method picks up the saved folder on its next idle check.
      guard let pid else { return .deferred }
      guard inputMethodPID() == pid, triggerSync() else { throw SyncFailure.inactive }
      return .requested
    } catch {
      if resumed { try Data().write(to: autoSyncPauseFile, options: .atomic) }
      if written {
        if let old { try old.write(to: installationYAMLURL, atomically: true, encoding: .utf8) }
        else { try fm.removeItem(at: installationYAMLURL) }
      }
      if confirmed {
        if let priorReceipt { try priorReceipt.write(to: syncReceipt, options: .atomic) }
        else { try fm.removeItem(at: syncReceipt) }
      }
      if !existed { _ = rmdir(path) }
      throw error
    }
  }

  // MARK: - Input Method State

  enum IMKInstallState: Equatable {
    case notInstalled
    case installedDisabled
    case ready
  }

  private static let imkBundleID = InputMethodActivation.bundleID
  static let inputModeIDs = InputMethodActivation.modeIDs

  static func runOnMainSync<T>(_ work: () -> T) -> T {
    if Thread.isMainThread { return work() }
    return DispatchQueue.main.sync(execute: work)
  }

  #if MOMONGA_TESTS
  /// Offscreen renders show this state instead of reading the installed input method.
  nonisolated(unsafe) static var testInstallState: IMKInstallState?
  #endif

  func imkInstallState() -> IMKInstallState {
    #if MOMONGA_TESTS
    if let state = Self.testInstallState { return state }
    #endif
    var directory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: imeBinPath, isDirectory: &directory),
          !directory.boolValue, FileManager.default.isExecutableFile(atPath: imeBinPath) else {
      return .notInstalled
    }
    return Self.runOnMainSync {
      InputMethodActivation.isEnabled ? .ready : .installedDisabled
    }
  }

  func isWanxiangInstalled() -> Bool {
    let fm = FileManager.default
    let schema = rimeDir.appendingPathComponent("wanxiang.schema.yaml")
    let dicts = rimeDir.appendingPathComponent("dicts", isDirectory: true)
    guard fm.fileExists(atPath: schema.path),
          let items = try? fm.contentsOfDirectory(atPath: dicts.path) else {
      return false
    }
    let main = rimeDir.appendingPathComponent("wanxiang.dict.yaml")
    guard let text = try? String(contentsOf: main, encoding: .utf8), !text.isEmpty,
          fm.fileExists(atPath: rimeDir.appendingPathComponent("custom_phrase.dict.yaml").path),
          fm.fileExists(atPath: personalDictURL.path),
          (try? PersonalDictionary.integrated(text)) == text else { return false }
    return items.contains { $0.hasSuffix(".dict.yaml") }
  }

  func inputMethodPID() -> Int32? {
    if let imePIDProvider { return imePIDProvider() }
    let expectedPath = imeAppURL.standardizedFileURL.path
    return NSRunningApplication
      .runningApplications(withBundleIdentifier: Self.imkBundleID)
      .first(where: { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == expectedPath })?
      .processIdentifier
  }
}
