import AppKit
import Carbon
import Foundation

enum ExternalIMEIconStyle: String, CaseIterable, Identifiable, Sendable {
  case momonga
  case zhong
  var id: String { rawValue }
  var label: String {
    switch self {
    case .momonga: return L("小飞鼠", "Momonga")
    case .zhong: return "中"
    }
  }
}

enum AsciiSwitchAction: String, CaseIterable, Identifiable, Sendable {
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

enum RimePagingKeyPreset: String, CaseIterable, Identifiable, Sendable {
  case arrows = "arrows"
  case commaPeriod = "comma_period"
  case brackets = "brackets"
  case tab = "tab"
  case minusEqualOnly = "minus_equal"

  var id: String { rawValue }
  var displayName: String {
    switch self {
    case .arrows: return L("方向键 ↑ / ↓", "Arrow Keys ↑ / ↓")
    case .commaPeriod: return L("逗号句号 , / .", "Comma / Period , / .")
    case .brackets: return L("方括号 [ / ]", "Brackets [ / ]")
    case .tab: return "Tab / ⇧Tab"
    case .minusEqualOnly: return L("仅 - / =", "- / = Only")
    }
  }
}

struct RimeFontOption: Hashable, Identifiable {
  let postScriptName: String
  let displayName: String
  var id: String { postScriptName }
}

struct RimeSettingsSnapshot: Equatable, Sendable {
  // squirrel.custom.yaml
  var hideMenuStatusIcon: Bool = true       // status_icon/show: false
  var hideStatusPopup: Bool = true          // show_notifications_when: never
  var capsuleEnabled: Bool = true           // style/capsule: true
  var capsulePlacement: String = "auto"     // auto | below | inline_right
  var capsuleWidth: Int = 397
  var capsuleHeight: Int = 28
  var fontFace: String = "PingFangSC-Regular"
  var fontPoint: Int = 16
  var capsuleShowChevron: Bool = true
  var asciiModeApps: [String] = []          // app_options/<bundleID>/ascii_mode: true

  // default.custom.yaml
  var pageSize: Int = 7                     // menu/page_size: 7
  var shiftLAction: AsciiSwitchAction = .commitCode
  var shiftRAction: AsciiSwitchAction = .commitCode
  var capsLockAction: AsciiSwitchAction = .commitCode

  // wanxiang.custom.yaml
  var pagingKeyPreset: RimePagingKeyPreset = .arrows
  var emojiEnabled: Bool = true             // switches/@3/reset: 1
  var contextReorderEnabled: Bool = false   // switches/@5/reset: 0
  var enableCorrection: Bool = false        // translator/enable_correction: false
  var contextualSuggestions: Bool = true    // translator/contextual_suggestions: true
  var userDictGuardMinCommits: Int = 3      // user_dict_guard/min_commits: 3
  var backtickMiddleDot: Bool = false       // punctuator/half_shape/`: '·'
}

final class RimeConfigManager: Sendable {
  static let shared = RimeConfigManager()
  private static let managedBlockBegin = "# BEGIN SQUIRREL_APP_TERMS"
  private static let managedBlockEnd = "# END SQUIRREL_APP_TERMS"

  private let rimeDir: URL
  private let frontendConfigURL: URL
  private let defaultCustomURL: URL
  private let wanxiangCustomURL: URL
  private let iceCustomURL: URL
  private let installationYAMLURL: URL
  private let personalDictURL: URL
  private let imeAppURL: URL
  private let imeBinPath: String

  private let home: URL
  private let request: @Sendable () async -> Bool
  private var settingsFile: URL { home.appendingPathComponent("Library/Application Support/Momonga/settings.json") }

  init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
       request: @escaping @Sendable () async -> Bool = { await RimeConfigManager.requestDeployment() }) {
    self.home = home
    self.request = request
    rimeDir = home.appendingPathComponent("Library/Rime", isDirectory: true)
    frontendConfigURL = rimeDir.appendingPathComponent("squirrel.custom.yaml")
    defaultCustomURL = rimeDir.appendingPathComponent("default.custom.yaml")
    wanxiangCustomURL = rimeDir.appendingPathComponent("wanxiang.custom.yaml")
    iceCustomURL = rimeDir.appendingPathComponent("momonga_ice.custom.yaml")
    installationYAMLURL = rimeDir.appendingPathComponent("installation.yaml")
    personalDictURL = rimeDir.appendingPathComponent("personal.dict.yaml")
    imeAppURL = home.appendingPathComponent("Library/Input Methods/Momonga.app", isDirectory: true)
    imeBinPath = imeAppURL.appendingPathComponent("Contents/MacOS/MomongaIME").path
  }

  func loadSnapshot() -> RimeSettingsSnapshot {
    var snap = RimeSettingsSnapshot()
    let sqText = (try? String(contentsOf: frontendConfigURL, encoding: .utf8)) ?? ""
    let defText = (try? String(contentsOf: defaultCustomURL, encoding: .utf8)) ?? ""
    let buildDefText = (try? String(contentsOf: rimeDir.appendingPathComponent("build/default.yaml"), encoding: .utf8)) ?? ""
    let activeScheme = PinyinScheme.deployed(at: rimeDir)
    let wxText = (try? String(contentsOf: wanxiangCustomURL, encoding: .utf8)) ?? ""
    let iceText = (try? String(contentsOf: iceCustomURL, encoding: .utf8)) ?? ""

    if let v = readYAMLValue(in: sqText, key: "status_icon/show") {
      snap.hideMenuStatusIcon = (v == "false")
    }
    if let v = readYAMLValue(in: sqText, key: "show_notifications_when") {
      snap.hideStatusPopup = (v == "never")
    }
    if let v = readYAMLValue(in: sqText, key: "style/capsule") {
      snap.capsuleEnabled = (v != "false")
    }
    if let v = readYAMLValue(in: sqText, key: "style/capsule_placement") {
      let clean = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
      snap.capsulePlacement = (clean == "right") ? "inline_right" : clean
    }
    if let v = readYAMLValue(in: sqText, key: "style/capsule_width"), let n = Int(v) {
      snap.capsuleWidth = max(240, min(600, n))
    }
    if let v = readYAMLValue(in: sqText, key: "style/capsule_height"), let n = Int(v) {
      snap.capsuleHeight = max(22, min(48, n))
    }
    if let v = readYAMLValue(in: sqText, key: "style/font_face") {
      let clean = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
      if !clean.isEmpty { snap.fontFace = clean }
    }
    if let v = readYAMLValue(in: sqText, key: "style/font_point"), let n = Int(v) {
      snap.fontPoint = max(12, min(28, n))
    }
    if let v = readYAMLValue(in: sqText, key: "style/capsule_show_chevron") {
      snap.capsuleShowChevron = (v != "false")
    }

    var asciiAppStates: [String: Bool] = [:]
    for line in sqText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      if let parsed = parseAppOptionAsciiMode(from: line) {
        asciiAppStates[parsed.bundleID] = parsed.enabled
      }
    }
    snap.asciiModeApps = asciiAppStates.compactMap { $0.value ? $0.key : nil }.sorted()

    if let v = readYAMLValue(in: defText, key: "menu/page_size") ?? readCompiledYAMLValue(in: buildDefText, section: "menu", key: "page_size"),
       let n = Int(v) {
      snap.pageSize = max(3, min(10, n))
    }
    if let v = readYAMLValue(in: defText, key: "ascii_composer/switch_key/Shift_L") ?? readCompiledYAMLValue(in: buildDefText, section: "switch_key", key: "Shift_L"),
       let a = AsciiSwitchAction(rawValue: v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))) {
      snap.shiftLAction = a
    }
    if let v = readYAMLValue(in: defText, key: "ascii_composer/switch_key/Shift_R") ?? readCompiledYAMLValue(in: buildDefText, section: "switch_key", key: "Shift_R"),
       let a = AsciiSwitchAction(rawValue: v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))) {
      snap.shiftRAction = a
    }
    if let v = readYAMLValue(in: defText, key: "ascii_composer/switch_key/Caps_Lock") ?? readCompiledYAMLValue(in: buildDefText, section: "switch_key", key: "Caps_Lock"),
       let a = AsciiSwitchAction(rawValue: v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))) {
      snap.capsLockAction = a
    }

    let useIceText = (activeScheme == .ice)
      || (activeScheme == nil && IcePinyin.isInstalled(at: rimeDir) && !isWanxiangInstalled())
    let schemeText = useIceText ? iceText : wxText
    snap.pagingKeyPreset = detectPagingPreset(in: schemeText)
    if let v = readYAMLValue(in: schemeText, key: "switches/@3/reset") {
      snap.emojiEnabled = (v == "1")
    }
    if let v = readYAMLValue(in: wxText, key: "switches/@5/reset") {
      snap.contextReorderEnabled = (v == "1")
    }
    if let v = readYAMLValue(in: wxText, key: "translator/enable_correction") {
      snap.enableCorrection = (v == "true")
    }
    if let v = readYAMLValue(in: wxText, key: "translator/contextual_suggestions") {
      snap.contextualSuggestions = (v != "false")
    }
    if let v = readYAMLValue(in: wxText, key: "user_dict_guard/min_commits"), let n = Int(v) {
      snap.userDictGuardMinCommits = n
    }
    if let v = readYAMLValue(in: wxText, key: "'punctuator/half_shape/`'") {
      snap.backtickMiddleDot = v.contains("·")
    } else {
      snap.backtickMiddleDot = false
    }

    return snap
  }

  func saveAndReload(_ snap: RimeSettingsSnapshot, replacing settings: AppSettings? = nil, resetAllSchemes: Bool = false) async -> Bool {
    await RimeMutations.shared.run {
      do {
        var files = try self.patchedFiles(snap, resetAllSchemes: resetAllSchemes)
        if let settings { files[self.settingsFile] = try JSONEncoder().encode(settings) }
        try await self.commit(files)
        return true
      } catch { return false }
    }
  }

  private func readText(_ url: URL, fallback: String) throws -> String {
    guard FileManager.default.fileExists(atPath: url.path) else { return fallback }
    return try String(contentsOf: url, encoding: .utf8)
  }

  private func readCompiledYAMLValue(in text: String, section: String, key: String) -> String? {
    guard !text.isEmpty else { return nil }
    var inSection = false
    var sectionIndent = -1
    for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      let indent = line.prefix { $0 == " " }.count
      if inSection && indent <= sectionIndent {
        inSection = false
      }
      if !inSection {
        if trimmed == "\(section):" {
          inSection = true
          sectionIndent = indent
        }
        continue
      }
      let prefix = "\(key):"
      if trimmed.hasPrefix(prefix) {
        let rest = String(trimmed.dropFirst(prefix.count))
        let clean = stripYAMLInlineComment(rest)
        if !clean.isEmpty { return clean }
      }
    }
    return nil
  }

  private func patchedFiles(_ snap: RimeSettingsSnapshot, resetAllSchemes: Bool = false) throws -> [URL:Data] {
    let fm = FileManager.default

    // 1. Patch squirrel.custom.yaml cleanly preserving all color schemes & comments
    var sqText = try readText(frontendConfigURL, fallback: "patch:\n")
    sqText = upsertPatchKey(in: sqText, key: "status_icon/show", value: snap.hideMenuStatusIcon ? "false" : "true")
    sqText = upsertPatchKey(in: sqText, key: "show_notifications_when", value: snap.hideStatusPopup ? "never" : "appropriate")
    sqText = upsertPatchKey(in: sqText, key: "style/capsule", value: snap.capsuleEnabled ? "true" : "false")
    if snap.capsuleEnabled {
      // Capsule layout requires linear candidates and inline preedit.
      sqText = upsertPatchKey(in: sqText, key: "style/candidate_list_layout", value: "linear")
      sqText = upsertPatchKey(in: sqText, key: "style/inline_preedit", value: "true")
    }
    let placementValue = (snap.capsulePlacement == "right") ? "inline_right" : snap.capsulePlacement
    sqText = upsertPatchKey(in: sqText, key: "style/capsule_placement", value: placementValue)
    sqText = upsertPatchKey(in: sqText, key: "style/capsule_width", value: "\(snap.capsuleWidth)")
    sqText = upsertPatchKey(in: sqText, key: "style/capsule_height", value: "\(snap.capsuleHeight)")
    sqText = upsertPatchKey(in: sqText, key: "style/font_face", value: "\"\(snap.fontFace)\"")
    sqText = upsertPatchKey(in: sqText, key: "style/font_point", value: "\(snap.fontPoint)")
    sqText = upsertPatchKey(in: sqText, key: "style/capsule_show_chevron", value: snap.capsuleShowChevron ? "true" : "false")
    sqText = syncAsciiModeApps(in: sqText, apps: snap.asciiModeApps)

    // 2. Patch default.custom.yaml (page_size & Shift/CapsLock switch actions)
    var defText = try readText(defaultCustomURL, fallback: "patch:\n")
    defText = upsertPatchKey(in: defText, key: "menu/page_size", value: "\(snap.pageSize)")
    defText = upsertPatchKey(in: defText, key: "ascii_composer/switch_key/Shift_L", value: snap.shiftLAction.rawValue)
    defText = upsertPatchKey(in: defText, key: "ascii_composer/switch_key/Shift_R", value: snap.shiftRAction.rawValue)
    defText = upsertPatchKey(in: defText, key: "ascii_composer/switch_key/Caps_Lock", value: snap.capsLockAction.rawValue)

    var result: [URL: Data] = [frontendConfigURL: Data(sqText.utf8), defaultCustomURL: Data(defText.utf8)]
    let activeScheme = PinyinScheme.deployed(at: rimeDir)

    // 3. Patch momonga_ice.custom.yaml when Rime Ice is active (or installed alone, or during full reset if present)
    let iceInstalled = IcePinyin.isInstalled(at: rimeDir)
    let wanxiangInstalled = isWanxiangInstalled()
    let shouldPatchIce = activeScheme == .ice
      || (activeScheme == nil && iceInstalled && !wanxiangInstalled)
      || (resetAllSchemes && (fm.fileExists(atPath: iceCustomURL.path) || iceInstalled))
    if shouldPatchIce {
      var iceText = try readText(iceCustomURL, fallback: "patch:\n")
      iceText = upsertPatchKey(in: iceText, key: "switches/@3/reset", value: snap.emojiEnabled ? "1" : "0")
      iceText = syncPagingBindings(in: iceText, preset: snap.pagingKeyPreset)
      result[iceCustomURL] = Data(iceText.utf8)
    }

    // 4. Patch wanxiang.custom.yaml only when Wanxiang is active/present (or during full reset if present)
    let hasWanxiangCustom = fm.fileExists(atPath: wanxiangCustomURL.path)
    let shouldPatchWanxiang = activeScheme == .wanxiang
      || (activeScheme == nil && (wanxiangInstalled || hasWanxiangCustom))
      || (resetAllSchemes && (wanxiangInstalled || hasWanxiangCustom))
    if shouldPatchWanxiang {
      var wxText = try readText(wanxiangCustomURL, fallback: "patch:\n")
      wxText = upsertPatchKey(in: wxText, key: "switches/@3/reset", value: snap.emojiEnabled ? "1" : "0")
      wxText = upsertPatchKey(in: wxText, key: "switches/@5/reset", value: snap.contextReorderEnabled ? "1" : "0")
      wxText = upsertPatchKey(in: wxText, key: "translator/enable_correction", value: snap.enableCorrection ? "true" : "false")
      wxText = upsertPatchKey(in: wxText, key: "translator/contextual_suggestions", value: snap.contextualSuggestions ? "true" : "false")
      if supportsWordGuard {
        wxText = upsertPatchKey(in: wxText, key: "user_dict_guard/min_commits", value: "\(snap.userDictGuardMinCommits)")
      }
      let oldDot = readYAMLValue(in: wxText, key: "'punctuator/half_shape/`'")?.contains("·") ?? false
      if snap.backtickMiddleDot != oldDot {
        let source = try readText(rimeDir.appendingPathComponent("wanxiang.schema.yaml"), fallback: "")
        let rawAlphabet = (readYAMLValue(in: wxText, key: "speller/alphabet")
          ?? readYAMLValue(in: source, key: "alphabet")
          ?? "zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA1234567890`;/\\")
          .trimmingCharacters(in: .whitespaces)
        let alphabet: String
        if rawAlphabet.hasPrefix("'") && rawAlphabet.hasSuffix("'") && rawAlphabet.count >= 2 {
          alphabet = String(rawAlphabet.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        } else {
          alphabet = rawAlphabet.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        }
        let value = alphabet.replacingOccurrences(of: "`", with: "") + (snap.backtickMiddleDot ? "" : "`")
        wxText = upsertPatchKey(in: wxText, key: "speller/alphabet", value: "'" + value.replacingOccurrences(of: "'", with: "''") + "'")
      }
      if snap.backtickMiddleDot {
        wxText = upsertPatchKey(in: wxText, key: "'punctuator/half_shape/`'", value: "'·'")
        wxText = upsertPatchKey(in: wxText, key: "'punctuator/full_shape/`'", value: "'·'")
        wxText = upsertPatchKey(in: wxText, key: "recognizer/patterns/wanxiang_reverse", value: "\"\"")
      } else if oldDot {
        wxText = removePatchKey(in: wxText, key: "'punctuator/half_shape/`'")
        wxText = removePatchKey(in: wxText, key: "'punctuator/full_shape/`'")
        wxText = removePatchKey(in: wxText, key: "recognizer/patterns/wanxiang_reverse")
      }
      wxText = syncPagingBindings(in: wxText, preset: snap.pagingKeyPreset)
      if resetAllSchemes && !fm.fileExists(atPath: rimeDir.appendingPathComponent(WanxiangInstall.grammarName).path) {
        if let patched = try? PinyinScheme.configuringGrammar(in: wxText, installed: false) {
          wxText = patched
        }
      }
      result[wanxiangCustomURL] = Data(wxText.utf8)
    }

    return result
  }

  func deploy() async -> Bool { await request() }

  private func validateYAML(_ data: Data, for url: URL) throws {
    guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else { throw CocoaError(.fileReadCorruptFile) }
    let kind: String
    let contents: Data
    if url.lastPathComponent.hasSuffix(".dict.yaml") {
      // Only the header is YAML. The body may contain private words.
      let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      guard let end = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "..." }) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      contents = Data(lines[...end].joined(separator: "\n").utf8)
      kind = String(url.lastPathComponent.dropLast(".dict.yaml".count))
    } else {
      contents = data
      kind = "patch"
    }
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: dir) }
    let file = dir.appendingPathComponent("config.yaml")
    try contents.write(to: file, options: .withoutOverwriting)
    let validator = Process()
    validator.executableURL = URL(fileURLWithPath: imeBinPath)
    validator.arguments = ["--validate-yaml", file.path, kind]
    validator.standardError = FileHandle.nullDevice
    try validator.run()
    validator.waitUntilExit()
    guard validator.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
  }

  private func commit(_ files: [URL:Data]) async throws {
    let fm = FileManager.default
    var previous: [URL:Data] = [:]
    for (url, data) in files {
      if url.pathExtension == "yaml" { try validateYAML(data, for: url) }
      if fm.fileExists(atPath: url.path) {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        previous[url] = try Data(contentsOf: url)
      }
    }
    var written = [URL]()
    var sent = false
    do {
      for (url, data) in files where previous[url] != data {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        written.append(url)
      }
      if files.keys.contains(where: { $0.pathExtension == "yaml" }) {
        sent = true
        guard await deploy() else { throw UpdateArchive.error(L("输入法未确认部署", "Deployment was not confirmed")) }
      }
    } catch {
      var failed = false
      for url in written.reversed() {
        do {
          if let old = previous[url] {
            let writtenMtime = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            try old.write(to: url, options: .atomic)
            if url.pathExtension == "yaml",
               let writtenMtime,
               writtenMtime.timeIntervalSince1970.rounded(.down) >= Date().timeIntervalSince1970.rounded(.down) {
              try? fm.setAttributes([.modificationDate: writtenMtime.addingTimeInterval(1)], ofItemAtPath: url.path)
            }
          } else {
            try fm.removeItem(at: url)
          }
        } catch { failed = true }
      }
      if sent && !written.isEmpty { if !(await deploy()) { failed = true } }
      if failed { throw UpdateArchive.error(L("恢复原文件失败，请检查备份", "Could not restore original files. Check your backup.")) }
      throw error
    }
  }

  func triggerSync() -> Bool {
    guard inputMethodPID() != nil else { return false }
    return runInputMethod(arg: "--sync-quiet")
  }

  func openRimeDirectory() {
    NSWorkspace.shared.open(rimeDir)
  }

  static let emptyPersonal = "---\nname: personal\nversion: \"1\"\nsort: by_weight\n...\n"

  static func integratedDictionary(_ source: String) throws -> String {
    let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    guard let end = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "..." }),
          let imports = lines[..<end].firstIndex(where: { $0.hasPrefix("import_tables:") }) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    let headerLine = lines[imports]
    let headerAfterKey = String(headerLine.dropFirst("import_tables:".count))
    let headerNoComment = String(headerAfterKey.prefix { $0 != "#" }).trimmingCharacters(in: .whitespaces)
    if headerNoComment.hasPrefix("[") && headerNoComment.hasSuffix("]") {
      let inner = headerNoComment.dropFirst().dropLast()
      let items = inner.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
      }
      if items.contains("personal") { return source }
      let commentOffset = headerLine.firstIndex(of: "#") ?? headerLine.endIndex
      guard let closeBracket = headerLine[..<commentOffset].lastIndex(of: "]") else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let insertion = items.filter({ !$0.isEmpty }).isEmpty ? "personal" : ", personal"
      var result = source
      result.insert(contentsOf: insertion, at: closeBracket)
      return result
    }
    if lines[imports..<end].contains(where: {
      $0.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces) == "- personal"
    }) { return source }
    var result = source
    let newline = lines[imports].endIndex
    result.insert(contentsOf: String(source[newline]) + "  - personal", at: newline)
    return result
  }

  func integratePinyin(at root: URL, scheme: PinyinScheme) throws {
    guard root.standardizedFileURL.path == rimeDir.standardizedFileURL.path else { throw CocoaError(.fileWriteNoPermission) }
    let personal = root.appendingPathComponent("personal.dict.yaml")
    if !FileManager.default.fileExists(atPath: personal.path) {
      // Honour edits made before installing Wanxiang, including an intentionally empty list.
      let settings = (try? JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: settingsFile))) ?? AppSettings()
      let initial = try personalDictionary(settings.dictationTerms(), existing: nil)
      try Data(initial.text.utf8).write(to: personal, options: .withoutOverwriting)
    }
    let file = root.appendingPathComponent(scheme.id + ".dict.yaml")
    let text = try String(contentsOf: file, encoding: .utf8)
    let result = try Self.integratedDictionary(text)
    if text != result { try result.write(to: file, atomically: true, encoding: .utf8) }
  }

  var supportsWordGuard: Bool {
    FileManager.default.fileExists(atPath: rimeDir.appendingPathComponent("lua/user_dict_guard.lua").path)
      && ["wanxiang.custom.yaml", "wanxiang.schema.yaml"].contains { name in
        let text = try? String(contentsOf: rimeDir.appendingPathComponent(name), encoding: .utf8)
        return text?.split(separator: "\n").contains { $0.contains("lua_") && $0.contains("user_dict_guard") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") } == true
      }
  }

  func syncTermsToPersonalDict(_ terms: [String]) async -> Int {
    await RimeMutations.shared.run {
      do { return try await self.writeTerms(terms) } catch { return -1 }
    }
  }

  private func writeTerms(_ terms: [String]) async throws -> Int {
    let existingOnDisk = FileManager.default.fileExists(atPath: personalDictURL.path)
      ? try String(contentsOf: personalDictURL, encoding: .utf8) : nil
    let output = try personalDictionary(terms, existing: existingOnDisk)
    var changes = [URL: Data]()
    if output.text != existingOnDisk { changes[personalDictURL] = Data(output.text.utf8) }
    for scheme in PinyinScheme.allCases {
      let main = rimeDir.appendingPathComponent(scheme.id + ".dict.yaml")
      guard FileManager.default.fileExists(atPath: main.path) else { continue }
      let text = try String(contentsOf: main, encoding: .utf8)
      let integrated = try Self.integratedDictionary(text)
      if integrated != text { changes[main] = Data(integrated.utf8) }
    }
    if !changes.isEmpty { try await commit(changes) }
    return output.count
  }

  private func personalDictionary(_ terms: [String], existing existingOnDisk: String?) throws -> (text: String, count: Int) {
    let baseText = existingOnDisk ?? Self.emptyPersonal

    var rawLines = baseText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if rawLines.last == "" {
      rawLines.removeLast()
    }

    let beginIdx = rawLines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == Self.managedBlockBegin }
    let endIdx: Int? = beginIdx.flatMap { start in
      guard start + 1 < rawLines.count else { return nil }
      return rawLines[(start + 1)...].firstIndex { $0.trimmingCharacters(in: .whitespaces) == Self.managedBlockEnd }
    }

    let prefixLines: [String]
    let suffixLines: [String]
    let hasManagedBlock: Bool
    if let begin = beginIdx, let end = endIdx {
      prefixLines = Array(rawLines[..<begin])
      suffixLines = Array(rawLines[(end + 1)...])
      hasManagedBlock = true
    } else {
      prefixLines = rawLines
      suffixLines = []
      hasManagedBlock = false
    }

    let outsideWords = extractDictWords(from: prefixLines + suffixLines)
    var seenManaged = Set<String>()
    var managedEntries: [String] = []

    for term in terms {
      let clean = term
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\t", with: " ")
      guard !clean.contains(where: \.isNewline), !clean.isEmpty, !outsideWords.contains(clean), !seenManaged.contains(clean) else { continue }
      guard let code = rimeCode(for: clean) else { continue }
      seenManaged.insert(clean)
      managedEntries.append("\(clean)\t\(code)\t1000")
    }

    guard beginIdx == nil || endIdx != nil else { throw CocoaError(.fileReadCorruptFile) }
    if !hasManagedBlock && managedEntries.isEmpty { return (baseText, 0) }
    let block = managedEntries.isEmpty ? [] : [Self.managedBlockBegin] + managedEntries + [Self.managedBlockEnd]
    return ((prefixLines + block + suffixLines).joined(separator: "\n") + "\n", managedEntries.count)
  }

  private func configuredSyncDirPath() -> String? {
    guard let text = try? String(contentsOf: installationYAMLURL, encoding: .utf8) else { return nil }
    for rawLine in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("sync_dir:") {
        let val = stripYAMLInlineComment(String(trimmed.dropFirst("sync_dir:".count)))
          .trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        if !val.isEmpty {
          return (val as NSString).expandingTildeInPath
        }
      }
    }
    return nil
  }

  func iCloudSyncDirectoryURL() -> URL {
    let defaultURL = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/RimeSync", isDirectory: true)
    if let configured = configuredSyncDirPath() {
      return URL(fileURLWithPath: configured, isDirectory: true)
    }
    return defaultURL
  }

  func isICloudSyncEnabled() -> Bool {
    guard let configured = configuredSyncDirPath() else { return false }
    return FileManager.default.fileExists(atPath: configured)
  }

  func iCloudSyncDisplayPath() -> String {
    let path = iCloudSyncDirectoryURL().path
    let marker = "Library/Mobile Documents/com~apple~CloudDocs/"
    if let range = path.range(of: marker) {
      return L("iCloud 云盘 / ", "iCloud Drive / ") + String(path[range.upperBound...])
    }
    return path
  }

  func iCloudSyncStatus() -> String {
    isICloudSyncEnabled() ? L("已启用", "Enabled") : L("未启用", "Off")
  }

  func openICloudSyncDirectory() {
    let url = iCloudSyncDirectoryURL()
    if FileManager.default.fileExists(atPath: url.path) {
      NSWorkspace.shared.open(url)
    } else {
      let cloudRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
      NSWorkspace.shared.open(cloudRoot)
    }
  }

  @discardableResult
  func enableICloudSync() -> Bool {
    let fm = FileManager.default
    let target = iCloudSyncDirectoryURL()
    let cloudDocsRoot = fm.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    if target.standardizedFileURL.path.hasPrefix(cloudDocsRoot.standardizedFileURL.path) {
      guard fm.ubiquityIdentityToken != nil, fm.fileExists(atPath: cloudDocsRoot.path) else {
        return false
      }
    }
    do {
      try fm.createDirectory(at: rimeDir, withIntermediateDirectories: true)
      try fm.createDirectory(at: target, withIntermediateDirectories: true)
    } catch {
      return false
    }
    var text = (try? String(contentsOf: installationYAMLURL, encoding: .utf8)) ?? ""
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    let newLine = "sync_dir: \"\(target.path)\""
    if let idx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("sync_dir:") }) {
      lines[idx] = newLine
    } else {
      if lines.last == "" { lines.removeLast() }
      lines.append(newLine)
    }
    text = lines.joined(separator: "\n") + "\n"
    do { try text.write(to: installationYAMLURL, atomically: true, encoding: .utf8) } catch { return false }
    return triggerSync()
  }

  // MARK: - Curated installed macOS Chinese fonts

  func availableCandidateFonts(including currentFont: String) -> [RimeFontOption] {
    let candidates: [RimeFontOption] = [
      RimeFontOption(postScriptName: "PingFangSC-Regular", displayName: L("苹方 · 常规", "PingFang SC Regular")),
      RimeFontOption(postScriptName: "PingFangSC-Medium", displayName: L("苹方 · 中等", "PingFang SC Medium")),
      RimeFontOption(postScriptName: "HiraginoSansGB-W3", displayName: L("冬青黑体", "Hiragino Sans GB")),
      RimeFontOption(postScriptName: "STHeitiSC-Light", displayName: L("华文黑体", "Heiti SC")),
      RimeFontOption(postScriptName: "STSongti-SC-Regular", displayName: L("宋体", "Songti SC")),
      RimeFontOption(postScriptName: "STKaitiSC-Regular", displayName: L("楷体", "Kaiti SC")),
      RimeFontOption(postScriptName: "LXGWWenKai-Regular", displayName: L("霞鹜文楷", "LXGW WenKai")),
      RimeFontOption(postScriptName: "MiSans-Regular", displayName: "MiSans"),
      RimeFontOption(postScriptName: "SourceHanSansSC-Regular", displayName: L("思源黑体", "Source Han Sans")),
    ]
    var installed = candidates.filter { NSFont(name: $0.postScriptName, size: 14) != nil }
    if installed.isEmpty {
      installed.append(RimeFontOption(postScriptName: "PingFangSC-Regular", displayName: L("苹方 · 常规", "PingFang SC Regular")))
    }
    let trimmed = currentFont.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty && !installed.contains(where: { $0.postScriptName == trimmed }) {
      installed.insert(RimeFontOption(postScriptName: trimmed, displayName: trimmed), at: 0)
    }
    return installed
  }

  // MARK: - External macOS Input Source Icon (小飞鼠 Logo / 中)

  private func bundledIconPDFURL(for style: ExternalIMEIconStyle) -> URL? {
    let filename = style == .momonga ? "rime-momonga.pdf" : "rime-zhong.pdf"
    if let url = Bundle.main.resourceURL?.appendingPathComponent(filename),
       FileManager.default.fileExists(atPath: url.path) {
      return url
    }
    let imeFallback = imeAppURL.appendingPathComponent("Contents/Resources/\(filename)")
    return FileManager.default.fileExists(atPath: imeFallback.path) ? imeFallback : nil
  }

  func currentExternalIconStyle() -> ExternalIMEIconStyle {
    let plistURL = imeAppURL.appendingPathComponent("Contents/Info.plist")
    if let plist = NSDictionary(contentsOf: plistURL),
       let modeDict = plist["ComponentInputModeDict"] as? [String: Any],
       let modeList = modeDict["tsInputModeListKey"] as? [String: Any],
       let hans = modeList["app.momonga.inputmethod.Momonga.Hans"] as? [String: Any],
       let iconFile = hans["tsInputModeMenuIconFileKey"] as? String {
      if iconFile == "rime-zhong.pdf" { return .zhong }
      if iconFile == "rime-momonga.pdf" { return .momonga }
    }
    let installedPDF = imeAppURL.appendingPathComponent("Contents/Resources/rime.pdf")
    guard let liveData = try? Data(contentsOf: installedPDF) else { return .momonga }
    if let zhongURL = bundledIconPDFURL(for: .zhong),
       let zhongData = try? Data(contentsOf: zhongURL),
       liveData == zhongData {
      return .zhong
    }
    return .momonga
  }

  // Signed input source resources are immutable after packaging.

  private static let backupRimeFilenames: [String] = [
    "squirrel.custom.yaml",
    "default.custom.yaml",
    "wanxiang.custom.yaml",
    "momonga_ice.custom.yaml",
    "personal.dict.yaml",
  ]

  func exportBackup(to destinationZipURL: URL) -> Result<Int, Error> {
    let fm = FileManager.default
    let stage = fm.temporaryDirectory.appendingPathComponent("momonga-backup-\(UUID().uuidString)", isDirectory: true)
    let rimeStage = stage.appendingPathComponent("rime", isDirectory: true)
    let appStage = stage.appendingPathComponent("app", isDirectory: true)
    defer { try? fm.removeItem(at: stage) }

    do {
      try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      try fm.createDirectory(at: rimeStage, withIntermediateDirectories: true)
      try fm.createDirectory(at: appStage, withIntermediateDirectories: true)

      func copyRegularFile(from src: URL, to dst: URL) throws -> Bool {
        guard fm.fileExists(atPath: src.path) else { return false }
        let resolved = src.resolvingSymlinksInPath()
        let vals = try resolved.resourceValues(forKeys: [.isRegularFileKey])
        guard vals.isRegularFile == true else { return false }
        let bytes = try Data(contentsOf: resolved)
        try bytes.write(to: dst, options: .atomic)
        return true
      }

      var count = 0
      for name in Self.backupRimeFilenames {
        let src = rimeDir.appendingPathComponent(name)
        if try copyRegularFile(from: src, to: rimeStage.appendingPathComponent(name)) {
          count += 1
        }
      }
      let settingsSrc = home
        .appendingPathComponent("Library/Application Support/Momonga/settings.json")
      if try copyRegularFile(from: settingsSrc, to: appStage.appendingPathComponent("settings.json")) {
        count += 1
      }

      guard count > 0 else { throw CocoaError(.fileNoSuchFile) }
      let temp = destinationZipURL.deletingLastPathComponent().appendingPathComponent(".momonga-" + UUID().uuidString + ".zip")
      defer { try? fm.removeItem(at: temp) }
      let zipProc = Process()
      zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
      zipProc.arguments = ["-c", "-k", "--sequesterRsrc", stage.path, temp.path]
      try zipProc.run()
      zipProc.waitUntilExit()
      guard zipProc.terminationStatus == 0 else {
        return .failure(NSError(domain: "MomongaBackup", code: -1, userInfo: [NSLocalizedDescriptionKey: L("无法生成备份压缩包", "Failed to create backup archive")]))
      }
      let check = stage.appendingPathComponent("verify")
      try UpdateArchive.extractBackup(temp, to: check, allowedPaths: Self.backupPaths)
      for path in Self.backupPaths where fm.fileExists(atPath: stage.appendingPathComponent(path).path) {
        guard fm.contentsEqual(atPath: stage.appendingPathComponent(path).path, andPath: check.appendingPathComponent(path).path) else { throw CocoaError(.fileReadCorruptFile) }
      }
      try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
      guard rename(temp.path, destinationZipURL.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
      return .success(count)
    } catch {
      return .failure(error)
    }
  }

  static let backupPaths = Set(backupRimeFilenames.map { "rime/" + $0 } + ["app/settings.json", "rime/installation.yaml"])

  func createSafetyBackup() -> Bool {
    let dir = settingsFile.deletingLastPathComponent().appendingPathComponent("Backups")
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      if !([settingsFile] + Self.backupRimeFilenames.map { rimeDir.appendingPathComponent($0) }).contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return true }
      let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
      _ = try exportBackup(to: dir.appendingPathComponent("before-\(stamp)-\(UUID().uuidString).zip")).get()
      pruneSafetyBackups(in: dir, keepNewest: 10)
      return true
    } catch { return false }
  }

  private func pruneSafetyBackups(in dir: URL, keepNewest: Int) {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else { return }
    let zips = items.filter { $0.lastPathComponent.hasPrefix("before-") && $0.pathExtension == "zip" }
    guard zips.count > keepNewest else { return }
    let sorted = zips.sorted { a, b in
      let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      return da > db
    }
    for old in sorted.dropFirst(keepNewest) {
      try? fm.removeItem(at: old)
    }
  }

  struct BackupPreview: Sendable {
    let url: URL
    let digest: String
    let details: String
    let hasAppSettings: Bool
  }

  private func isSchemeInstalled(_ scheme: PinyinScheme) -> Bool {
    switch scheme {
    case .wanxiang: return isWanxiangInstalled()
    case .ice: return IcePinyin.isInstalled(at: rimeDir)
    }
  }

  private func profileOrigin(_ profile: PolishModeProfile) -> String? {
    if profile.llmProvider == .asrBuiltIn || profile.llmProvider == .appleIntelligence { return nil }
    if profile.llmProvider == .openai && profile.openAIAuthMode == .chatGPTOAuth { return "https://api.openai.com:443" }
    let trimmed = profile.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    let raw = trimmed.isEmpty ? profile.llmProvider.defaultBaseURL : trimmed
    return ServiceEndpoint(raw)?.origin
  }

  private func sanitizeBackupDefaultCustom(_ text: String) -> String {
    guard let backupScheme = PinyinScheme.selectedInPatch(text),
          !isSchemeInstalled(backupScheme) else {
      return text
    }
    let fallbackScheme = PinyinScheme.deployed(at: rimeDir)
      ?? PinyinScheme.allCases.first(where: isSchemeInstalled)
    if let fallbackScheme,
       let rewritten = try? fallbackScheme.selecting(in: text) {
      return rewritten
    }
    // Strip schema_list so Rime keeps the local default schema instead of an uninstalled one.
    var out = [String]()
    var skippingNested = false
    for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      let uncommented = stripYAMLInlineComment(trimmed)
      if skippingNested {
        if uncommented.isEmpty || uncommented.hasPrefix("- ") || uncommented.hasPrefix("-") { continue }
        skippingNested = false
      }
      if let colon = uncommented.firstIndex(of: ":") {
        let keyPart = String(uncommented[..<colon]).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        if keyPart == "schema_list" {
          let valPart = String(uncommented[uncommented.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
          if valPart.isEmpty { skippingNested = true }
          continue
        }
      }
      out.append(line)
    }
    if let patchIdx = out.firstIndex(where: { isPatchHeaderLine($0) }) {
      var hasPatchContent = false
      for idx in out.indices.dropFirst(patchIdx + 1) {
        let line = out[idx]
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.hasPrefix("#") { continue }
        if !line.hasPrefix(" ") && !line.hasPrefix("\t") { break }
        hasPatchContent = true
        break
      }
      if !hasPatchContent {
        out[patchIdx] = out[patchIdx].replacingOccurrences(of: "patch:", with: "patch: {}")
      }
    }
    return out.joined(separator: "\n")
  }

  private func decodedBackupSettings(at url: URL) throws -> AppSettings {
    let data = try Data(contentsOf: url)
    guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          raw["dictationEnabled"] is Bool else { throw CocoaError(.fileReadCorruptFile) }
    return try JSONDecoder().decode(AppSettings.self, from: data)
  }

  func previewBackup(from url: URL, current: AppSettings) throws -> BackupPreview {
    let fm = FileManager.default
    let unpack = fm.temporaryDirectory.appendingPathComponent("momonga-preview-" + UUID().uuidString)
    defer { try? fm.removeItem(at: unpack) }
    let attributes = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
    guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
          let size = attributes.fileSize, size <= 65 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
    let digest = try UpdateArchive.sha256(url)
    try UpdateArchive.extractBackup(url, to: unpack, allowedPaths: Self.backupPaths)
    guard try UpdateArchive.sha256(url) == digest else { throw CocoaError(.fileReadCorruptFile) }
    let src = unpack.appendingPathComponent("app/settings.json")
    let hasAppSettings = fm.fileExists(atPath: src.path)
    var details = [String]()
    let defSrc = unpack.appendingPathComponent("rime/default.custom.yaml")
    if let defText = try? String(contentsOf: defSrc, encoding: .utf8),
       let backupScheme = PinyinScheme.selectedInPatch(defText),
       !isSchemeInstalled(backupScheme) {
      details.append(L(
        "备份中的拼音方案（\(backupScheme.title)）尚未安装，导入时将保留当前拼音方案",
        "Backup Pinyin scheme (\(backupScheme.title)) is not installed; keeping your current scheme"
      ))
    }
    if hasAppSettings {
      var next = try decodedBackupSettings(at: src)
      next.allowCloudVocabulary = false
      next.allowCloudPolishForLocalASR = false
      next.normalizeProviders()
      for (label, before, after) in [
        (L("音频", "Audio"), current.audioDestination, next.audioDestination),
        (L("转写文本", "Transcript"), current.transcriptDestination, next.transcriptDestination),
        (L("豆包语音", "Doubao"), current.doubaoService?.origin, next.doubaoService?.origin),
        (L("阿里云百炼", "DashScope"), current.dashscopeService?.origin, next.dashscopeService?.origin),
        (L("OpenAI 兼容识别", "OpenAI-Compatible ASR"), ServiceEndpoint(current.effectiveOpenAIASRBaseURL)?.origin, ServiceEndpoint(next.effectiveOpenAIASRBaseURL)?.origin),
        (L("AI 整理服务", "AI Polish"), ServiceEndpoint(current.effectiveLLMBaseURL)?.origin, ServiceEndpoint(next.effectiveLLMBaseURL)?.origin)
      ] where before != after {
        details.append("\(label)  \(before ?? "—") → \(after ?? "—")")
      }
      for mode in PolishMode.allCases where mode != .raw {
        let beforeP = current.polishModeProfiles[mode.rawValue].flatMap(profileOrigin)
        let afterP = next.polishModeProfiles[mode.rawValue].flatMap(profileOrigin)
        if beforeP != afterP, let afterP {
          details.append("\(mode.title)  \(beforeP ?? "—") → \(afterP)")
        }
        let beforeL = current.localPolishModeProfiles[mode.rawValue].flatMap(profileOrigin)
        let afterL = next.localPolishModeProfiles[mode.rawValue].flatMap(profileOrigin)
        if beforeL != afterL, let afterL {
          details.append("\(mode.title)  \(beforeL ?? "—") → \(afterL)")
        }
      }
      if next.momongaReleaseRepo != current.momongaReleaseRepo {
        let kept = current.momongaReleaseRepo.isEmpty ? L("空", "(none)") : current.momongaReleaseRepo
        details.append(L("将忽略备份中的更新源，保留 ", "Keep existing release source ") + kept)
      }
    }
    return BackupPreview(url: url, digest: digest, details: details.joined(separator: "\n"), hasAppSettings: hasAppSettings)
  }

  func restoreBackup(_ preview: BackupPreview) async -> Result<(filesRestored: Int, restoredAppSettings: Bool), Error> {
    await RimeMutations.shared.run {
      let fm = FileManager.default
      let work = fm.temporaryDirectory.appendingPathComponent("momonga-restore-" + UUID().uuidString)
      defer { try? fm.removeItem(at: work) }
      do {
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let copy = work.appendingPathComponent("backup.zip")
        let unpack = work.appendingPathComponent("files")
        let info = try preview.url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize,
              size <= 65 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        try fm.copyItem(at: preview.url, to: copy)
        guard try copy.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try UpdateArchive.sha256(copy) == preview.digest else {
          throw UpdateArchive.error(L("备份已更改，请重新选择", "Backup changed. Select it again."))
        }
        try UpdateArchive.extractBackup(copy, to: unpack, allowedPaths: Self.backupPaths)
        var files = [URL:Data]()
        for name in Self.backupRimeFilenames {
          let src = unpack.appendingPathComponent("rime/" + name)
          if fm.fileExists(atPath: src.path) {
            if name == "default.custom.yaml", let raw = try? String(contentsOf: src, encoding: .utf8) {
              files[self.rimeDir.appendingPathComponent(name)] = Data(self.sanitizeBackupDefaultCustom(raw).utf8)
            } else if name == "wanxiang.custom.yaml", let raw = try? String(contentsOf: src, encoding: .utf8) {
              let hasGrammar = fm.fileExists(atPath: self.rimeDir.appendingPathComponent(WanxiangInstall.grammarName).path)
              let reconciled = (try? PinyinScheme.configuringGrammar(in: raw, installed: hasGrammar)) ?? raw
              files[self.rimeDir.appendingPathComponent(name)] = Data(reconciled.utf8)
            } else {
              files[self.rimeDir.appendingPathComponent(name)] = try Data(contentsOf: src)
            }
          }
        }
        // Never import device identity, absolute sync paths, or network consent.
        let src = unpack.appendingPathComponent("app/settings.json")
        if fm.fileExists(atPath: src.path) {
          var imported = try self.decodedBackupSettings(at: src)
          imported.allowCloudVocabulary = false
          imported.allowCloudPolishForLocalASR = false
          imported.dictationEnabled = false
          let current = fm.fileExists(atPath: self.settingsFile.path)
            ? try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: self.settingsFile)) : AppSettings()
          imported.autoCopyOnFallback = current.autoCopyOnFallback
          imported.autoCheckUpdates = current.autoCheckUpdates
          imported.autoUpdateWanxiangDicts = current.autoUpdateWanxiangDicts
          imported.qwenPythonPath = current.qwenPythonPath
          imported.momongaReleaseRepo = current.momongaReleaseRepo
          imported.persistHistoryToDisk = current.persistHistoryToDisk
          imported.normalizeProviders()
          files[self.settingsFile] = try JSONEncoder().encode(imported)
        }
        guard !files.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        guard self.createSafetyBackup() else { throw UpdateArchive.error(L("安全备份失败，导入已取消", "Could not create a safety backup. Import canceled.")) }
        try await self.commit(files)
        return .success((files.count, files[self.settingsFile] != nil))
      } catch { return .failure(error) }
    }
  }

  // MARK: - Setup Guide / Embedded IMK Installer

  enum IMKInstallState: Equatable {
    case notInstalled
    case installedDisabled
    case ready
  }

  private static let imkBundleID = "app.momonga.inputmethod.Momonga"
  private static let imkHansID = "app.momonga.inputmethod.Momonga.Hans"
  private static let imkHantID = "app.momonga.inputmethod.Momonga.Hant"

  static func runOnMainSync<T>(_ work: () -> T) -> T {
    if Thread.isMainThread { return work() }
    return DispatchQueue.main.sync(execute: work)
  }

  static func clearIMELaunchGuard() {
    let launchLog = FileManager.default.temporaryDirectory.appendingPathComponent("momonga_ime_launch.json")
    try? FileManager.default.removeItem(at: launchLog)
  }

  func imkInstallState() -> IMKInstallState {
    guard FileManager.default.fileExists(atPath: imeAppURL.path) else {
      return .notInstalled
    }
    return Self.runOnMainSync {
      for id in [Self.imkHansID, Self.imkHantID] {
        let filter: [String: Any] = [kTISPropertyInputSourceID as String: id]
        if let list = TISCreateInputSourceList(filter as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource],
           let src = list.first,
           let enPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled),
           CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(enPtr).takeUnretainedValue()) {
          return .ready
        }
      }
      return .installedDisabled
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
          (try? Self.integratedDictionary(text)) == text else { return false }
    return items.contains { $0.hasSuffix(".dict.yaml") }
  }

  func hasEmbeddedIMKArchive() -> Bool {
    embeddedIMKArchiveURL() != nil
  }

  private func embeddedIMKArchiveURL() -> URL? {
    if let url = Bundle.main.resourceURL?.appendingPathComponent("MomongaIME.zip"),
       FileManager.default.fileExists(atPath: url.path) {
      return url
    }
    return nil
  }

  /// Installs embedded `Momonga.app` (if missing) into `~/Library/Input Methods/Momonga.app`,
  /// registers with LaunchServices & Carbon TIS, enables & selects `Momonga.Hans`, and refreshes system indicator daemons.
  func installAndEnableEmbeddedIMK() -> Result<IMKInstallState, Error> {
    let fm = FileManager.default
    let inputMethodsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods", isDirectory: true)


    do {
      try fm.createDirectory(at: inputMethodsDir, withIntermediateDirectories: true)
      if !fm.fileExists(atPath: imeAppURL.path) {
        let stage = fm.temporaryDirectory.appendingPathComponent("momonga-ime-install-" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        let extractedApp = try TrustedUpdate.extractEmbeddedIME(to: stage)
        try fm.copyItem(at: extractedApp, to: imeAppURL)

      }

      // Register with LaunchServices so imklaunchagent discovers the bundle cleanly
      let lsreg = Process()
      lsreg.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
      lsreg.arguments = ["-f", imeAppURL.path]
      lsreg.standardOutput = FileHandle.nullDevice
      lsreg.standardError = FileHandle.nullDevice
      try lsreg.run()
      lsreg.waitUntilExit()

      guard lsreg.terminationStatus == 0 else { throw CocoaError(.executableLoad) }

      // Register & enable with Carbon TIS on main thread (HIToolbox requires main queue)
      let dirURL = URL(fileURLWithPath: imeAppURL.path, isDirectory: true)
      let targetIDToRetry: String? = Self.runOnMainSync {
        _ = TISRegisterInputSource(dirURL as CFURL)

        func sourceFor(_ id: String) -> TISInputSource? {
          let q: [String: Any] = [kTISPropertyInputSourceID as String: id]
          return (TISCreateInputSourceList(q as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource])?.first
        }
        func isEnabled(_ src: TISInputSource) -> Bool {
          guard let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled) else { return false }
          return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue())
        }

        if let bundleSrc = sourceFor(Self.imkBundleID) {
          _ = TISEnableInputSource(bundleSrc)
        }
        let hans = sourceFor(Self.imkHansID)
        let hant = sourceFor(Self.imkHantID)
        if let hant, isEnabled(hant), hans.map({ !isEnabled($0) }) ?? true {
          return TISSelectInputSource(hant) == noErr ? nil : Self.imkHantID
        } else if let hans {
          _ = TISEnableInputSource(hans)
          return TISSelectInputSource(hans) == noErr ? nil : Self.imkHansID
        }
        return nil
      }

      // macOS HIToolbox updates enabled input sources asynchronously after TISEnableInputSource;
      // retry selection once after a brief settle delay when running off the main thread.
      if let retryID = targetIDToRetry, !Thread.isMainThread {
        Thread.sleep(forTimeInterval: 0.25)
        Self.runOnMainSync {
          let q: [String: Any] = [kTISPropertyInputSourceID as String: retryID]
          if let src = (TISCreateInputSourceList(q as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource])?.first {
            _ = TISSelectInputSource(src)
          }
        }
      }

      return .success(imkInstallState())
    } catch {
      return .failure(error)
    }
  }

  func openKeyboardInputSourcesSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
      NSWorkspace.shared.open(url)
    }
  }

  func inputMethodPID() -> Int32? {
    let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "app.momonga.inputmethod.Momonga" }
    return apps.first?.processIdentifier
  }

  private func runInputMethod(arg: String) -> Bool {
    guard FileManager.default.isExecutableFile(atPath: imeBinPath) else { return false }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: imeBinPath)
    proc.arguments = [arg]
    do {
      try proc.run()
      return true
    } catch {
      return false
    }
  }

  // MARK: - Line-preserving YAML patch helpers

  private func stripYAMLInlineComment(_ raw: String) -> String {
    var inSingle = false
    var inDouble = false
    var escaped = false
    var idx = raw.startIndex
    while idx < raw.endIndex {
      let ch = raw[idx]
      if escaped {
        escaped = false
      } else if ch == "\\" && inDouble {
        escaped = true
      } else if ch == "'" && !inDouble {
        inSingle.toggle()
      } else if ch == "\"" && !inSingle {
        inDouble.toggle()
      } else if ch == "#" && !inSingle && !inDouble {
        return String(raw[..<idx]).trimmingCharacters(in: .whitespaces)
      }
      idx = raw.index(after: idx)
    }
    return raw.trimmingCharacters(in: .whitespaces)
  }

  private func isPatchHeaderLine(_ line: String) -> Bool {
    guard line.hasPrefix("patch:") else { return false }
    let rest = line.dropFirst("patch:".count).trimmingCharacters(in: .whitespaces)
    return rest.isEmpty || rest.hasPrefix("#")
  }

  private func readYAMLValue(in text: String, key: String) -> String? {
    let prefix = "  \(key):"
    for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
      if line.hasPrefix(prefix) {
        let rest = String(line.dropFirst(prefix.count))
        return stripYAMLInlineComment(rest)
      }
    }
    return nil
  }

  private func upsertPatchKey(in text: String, key: String, value: String) -> String {
    let prefix = "  \(key):"
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    for i in lines.indices {
      if lines[i].hasPrefix(prefix) {
        lines[i] = "  \(key): \(value)"
        return lines.joined(separator: "\n")
      }
    }
    if let empty = lines.firstIndex(where: {
      $0.hasPrefix("patch:") && stripYAMLInlineComment(String($0.dropFirst("patch:".count))) == "{}"
    }) {
      lines[empty] = "patch:"
    }
    if let patchIdx = lines.firstIndex(where: { isPatchHeaderLine($0) }) {
      lines.insert("  \(key): \(value)", at: patchIdx + 1)
    } else {
      lines.insert("patch:", at: 0)
      lines.insert("  \(key): \(value)", at: 1)
    }
    return lines.joined(separator: "\n")
  }

  private func removePatchKey(in text: String, key: String) -> String {
    let prefix = "  \(key):"
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").filter { !$0.hasPrefix(prefix) }
    if let patchIdx = lines.firstIndex(where: { isPatchHeaderLine($0) }) {
      var hasPatchEntry = false
      for idx in lines.indices.dropFirst(patchIdx + 1) {
        let l = lines[idx]
        let t = l.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.hasPrefix("#") { continue }
        if !l.hasPrefix(" ") && !l.hasPrefix("\t") { break }
        hasPatchEntry = true
        break
      }
      if !hasPatchEntry {
        lines[patchIdx] = lines[patchIdx].replacingOccurrences(of: "patch:", with: "patch: {}")
      }
    }
    return lines.joined(separator: "\n")
  }

  private func parseAppOptionAsciiMode(from line: String) -> (bundleID: String, enabled: Bool)? {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
    guard let colonIdx = trimmed.firstIndex(of: ":") else { return nil }

    let rawKey = trimmed[..<colonIdx]
      .trimmingCharacters(in: .whitespaces)
      .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    guard rawKey.hasPrefix("app_options/"), rawKey.hasSuffix("/ascii_mode") else { return nil }

    let start = rawKey.index(rawKey.startIndex, offsetBy: "app_options/".count)
    let end = rawKey.index(rawKey.endIndex, offsetBy: -"/ascii_mode".count)
    guard start < end else { return nil }
    let bundleID = String(rawKey[start..<end]).trimmingCharacters(in: .whitespaces)
    guard !bundleID.isEmpty, !bundleID.contains("/") else { return nil }

    var rawVal = String(trimmed[trimmed.index(after: colonIdx)...])
    if let commentRange = rawVal.range(of: "#") {
      rawVal = String(rawVal[..<commentRange.lowerBound])
    }
    let normalizedVal = rawVal
      .trimmingCharacters(in: .whitespaces)
      .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
      .lowercased()

    switch normalizedVal {
    case "true": return (bundleID, true)
    case "false": return (bundleID, false)
    default: return nil
    }
  }

  private func syncAsciiModeApps(in text: String, apps: [String]) -> String {
    let desiredApps = Array(Set(
      apps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
          .filter { !$0.isEmpty }
    )).sorted()
    let desiredSet = Set(desiredApps)

    let hadTrailingNewline = text.hasSuffix("\n")
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if hadTrailingNewline, lines.last == "" {
      lines.removeLast()
    }

    var existingTrueSeen = Set<String>()
    var keptLines: [String] = []

    for line in lines {
      if let parsed = parseAppOptionAsciiMode(from: line) {
        if parsed.enabled {
          if desiredSet.contains(parsed.bundleID), !existingTrueSeen.contains(parsed.bundleID) {
            existingTrueSeen.insert(parsed.bundleID)
            keptLines.append("  app_options/\(parsed.bundleID)/ascii_mode: true")
          }
          continue
        } else {
          // If the user explicitly added this app to auto-English, upgrade `: false` -> `: true` in place
          // instead of emitting a duplicate YAML key; otherwise preserve `: false` untouched.
          if desiredSet.contains(parsed.bundleID), !existingTrueSeen.contains(parsed.bundleID) {
            existingTrueSeen.insert(parsed.bundleID)
            keptLines.append("  app_options/\(parsed.bundleID)/ascii_mode: true")
          } else {
            keptLines.append(line)
          }
          continue
        }
      }
      keptLines.append(line)
    }

    let toInsert = desiredApps.filter { !existingTrueSeen.contains($0) }
    if !toInsert.isEmpty {
      let newEntries = toInsert.map { "  app_options/\($0)/ascii_mode: true" }

      if keptLines.firstIndex(where: { isPatchHeaderLine($0) }) == nil {
        keptLines.insert("patch:", at: 0)
      }

      if let lastAppOptionIdx = keptLines.lastIndex(where: {
        ($0.hasPrefix(" ") || $0.hasPrefix("\t"))
          && $0.trimmingCharacters(in: .whitespaces).hasPrefix("app_options/")
      }) {
        keptLines.insert(contentsOf: newEntries, at: lastAppOptionIdx + 1)
      } else if let patchIdx = keptLines.firstIndex(where: { isPatchHeaderLine($0) }) {
        var insertIdx = patchIdx + 1
        var lastContentIdx = patchIdx
        while insertIdx < keptLines.count {
          let l = keptLines[insertIdx]
          let t = l.trimmingCharacters(in: .whitespaces)
          if t.isEmpty || t.hasPrefix("#") {
            insertIdx += 1
          } else if l.hasPrefix(" ") || l.hasPrefix("\t") {
            lastContentIdx = insertIdx
            insertIdx += 1
          } else {
            break
          }
        }
        keptLines.insert(contentsOf: newEntries, at: lastContentIdx + 1)
      }
    }

    let result = keptLines.joined(separator: "\n")
    return hadTrailingNewline ? result + "\n" : result
  }

  // MARK: - Paging key bindings helpers (wanxiang.custom.yaml)

  private func detectPagingPreset(in text: String) -> RimePagingKeyPreset {
    let lines = text.components(separatedBy: "\n")
    var hasArrows = false
    var hasCommaPeriod = false
    var hasBrackets = false
    var hasTab = false

    for line in lines {
      let t = line.trimmingCharacters(in: .whitespaces)
      guard !t.hasPrefix("#"), t.contains("Page_Down") else { continue }
      if t.contains("accept: Down") { hasArrows = true }
      if t.contains("accept: period") { hasCommaPeriod = true }
      if t.contains("accept: bracketright") { hasBrackets = true }
      if t.contains("accept: Tab") { hasTab = true }
    }
    if hasArrows { return .arrows }
    if hasCommaPeriod { return .commaPeriod }
    if hasBrackets { return .brackets }
    if hasTab { return .tab }
    return .minusEqualOnly
  }

  private func isManagedPagingLine(_ line: String) -> Bool {
    let t = line.trimmingCharacters(in: .whitespaces)
    guard t.hasPrefix("- "), t.contains("when: has_menu") else { return false }
    let downMatch = t.contains("send: Page_Down") && (
      t.contains("accept: Down") || t.contains("accept: period") ||
      t.contains("accept: bracketright") || t.contains("accept: Tab")
    )
    let upMatch = t.contains("send: Page_Up") && (
      t.contains("accept: Up") || t.contains("accept: comma") ||
      t.contains("accept: bracketleft") || t.contains("accept: Shift+Tab")
    )
    return downMatch || upMatch
  }

  private func pagingLines(for preset: RimePagingKeyPreset) -> [String] {
    switch preset {
    case .arrows:
      return [
        "    - {when: has_menu, accept: Down, send: Page_Down}",
        "    - {when: has_menu, accept: Up, send: Page_Up}",
      ]
    case .commaPeriod:
      return [
        "    - {when: has_menu, accept: period, send: Page_Down}",
        "    - {when: has_menu, accept: comma, send: Page_Up}",
      ]
    case .brackets:
      return [
        "    - {when: has_menu, accept: bracketright, send: Page_Down}",
        "    - {when: has_menu, accept: bracketleft, send: Page_Up}",
      ]
    case .tab:
      return [
        "    - {when: has_menu, accept: Tab, send: Page_Down}",
        "    - {when: has_menu, accept: Shift+Tab, send: Page_Up}",
      ]
    case .minusEqualOnly:
      return []
    }
  }

  private func syncPagingBindings(in text: String, preset: RimePagingKeyPreset) -> String {
    let hadTrailingNewline = text.hasSuffix("\n")
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if hadTrailingNewline, lines.last == "" { lines.removeLast() }

    let newItems = pagingLines(for: preset)

    if let headerIdx = lines.firstIndex(where: {
      let t = $0.trimmingCharacters(in: .whitespaces)
      return t == "key_binder/bindings/+:" || (t.hasPrefix("key_binder/bindings/+:") && stripYAMLInlineComment(String(t.dropFirst("key_binder/bindings/+:".count))).isEmpty)
    }) {
      let headerIndent = lines[headerIdx].prefix { $0 == " " || $0 == "\t" }.count
      var endIdx = headerIdx + 1
      var preserved: [String] = []
      while endIdx < lines.count {
        let l = lines[endIdx]
        let t = l.trimmingCharacters(in: .whitespaces)
        if t.isEmpty {
          // Consume blank line only if a list item follows at >= headerIndent; otherwise stop before section break.
          var lookahead = endIdx + 1
          while lookahead < lines.count && lines[lookahead].trimmingCharacters(in: .whitespaces).isEmpty {
            lookahead += 1
          }
          if lookahead < lines.count {
            let nextLine = lines[lookahead]
            let nextTrim = nextLine.trimmingCharacters(in: .whitespaces)
            let nextIndent = nextLine.prefix { $0 == " " || $0 == "\t" }.count
            if (nextIndent > headerIndent || (nextIndent == headerIndent && nextTrim.hasPrefix("-"))) && nextTrim.hasPrefix("-") {
              preserved.append(l)
              endIdx += 1
              continue
            }
          }
          break
        }
        let indent = l.prefix { $0 == " " || $0 == "\t" }.count
        // Only consume lines belonging to this list: deeper-indented items/comments,
        // or same-indent `- ` sequence items. Never swallow outer 0/2-space comments!
        let belongsToList = indent > headerIndent || (indent == headerIndent && t.hasPrefix("-"))
        if belongsToList {
          if !isManagedPagingLine(l) {
            preserved.append(l)
          }
          endIdx += 1
        } else {
          break
        }
      }
      let hasNonCommentPreserved = preserved.contains {
        let t = $0.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && !t.hasPrefix("#")
      }
      if !hasNonCommentPreserved && newItems.isEmpty {
        lines.removeSubrange(headerIdx..<endIdx)
      } else {
        let combined = preserved + newItems
        lines.replaceSubrange((headerIdx + 1)..<endIdx, with: combined)
      }
    } else if !newItems.isEmpty {
      if let empty = lines.firstIndex(where: {
        $0.hasPrefix("patch:") && stripYAMLInlineComment(String($0.dropFirst("patch:".count))) == "{}"
      }) {
        lines[empty] = "patch:"
      }
      if lines.firstIndex(where: { isPatchHeaderLine($0) }) == nil {
        lines.insert("patch:", at: 0)
      }
      if let patchIdx = lines.firstIndex(where: { isPatchHeaderLine($0) }) {
        var insertIdx = patchIdx + 1
        var lastContentIdx = patchIdx
        while insertIdx < lines.count {
          let l = lines[insertIdx]
          let t = l.trimmingCharacters(in: .whitespaces)
          if t.isEmpty || t.hasPrefix("#") {
            insertIdx += 1
          } else if l.hasPrefix(" ") || l.hasPrefix("\t") {
            lastContentIdx = insertIdx
            insertIdx += 1
          } else {
            break
          }
        }
        lines.insert(contentsOf: ["  key_binder/bindings/+:"] + newItems, at: lastContentIdx + 1)
      }
    }

    let result = lines.joined(separator: "\n")
    return hadTrailingNewline ? result + "\n" : result
  }

  // MARK: - Personal dictionary helpers

  private func extractDictWords(from lines: [String]) -> Set<String> {
    var words = Set<String>()
    let startIdx: Int
    if let endMarker = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "..." }) {
      startIdx = endMarker + 1
    } else {
      startIdx = 0
    }
    var inFrontMatter = false
    for line in lines[startIdx...] {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed == "---" {
        inFrontMatter = true
        continue
      }
      if trimmed == "..." {
        inFrontMatter = false
        continue
      }
      if inFrontMatter || trimmed.isEmpty || trimmed.hasPrefix("#") {
        continue
      }
      if let first = trimmed.split(separator: "\t", maxSplits: 1).first {
        let word = String(first).trimmingCharacters(in: .whitespaces)
        if !word.isEmpty {
          words.insert(word)
        }
      }
    }
    return words
  }

  private func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    return (0x4E00...0x9FFF).contains(v)
      || (0x3400...0x4DBF).contains(v)
      || (0x20000...0x2A6DF).contains(v)
      || (0x2A700...0x2B73F).contains(v)
      || (0x2B740...0x2B81F).contains(v)
      || (0x2B820...0x2CEAF).contains(v)
      || (0xF900...0xFAFF).contains(v)
      || (0x2F800...0x2FA1F).contains(v)
  }

  private func rimeCode(for term: String) -> String? {
    let hasCJK = term.unicodeScalars.contains(where: isCJKScalar)
    if !hasCJK {
      // Pure ASCII / Latin terms: strip diacritics and keep lowercase ASCII letters (e.g. ChatGPT -> chatgpt, Café -> cafe).
      let base = term.applyingTransform(.stripDiacritics, reverse: false) ?? term
      let code = base.lowercased().filter { $0.isASCII && $0.isLetter }
      return code.isEmpty ? nil : code
    }

    // Chinese or mixed Chinese+English terms: segment contiguous CJK vs non-CJK runs so
    // CJK syllables and ASCII tokens are cleanly space-separated with only lowercase [a-z].
    var tokens: [String] = []
    var segment = ""
    var segmentIsCJK: Bool? = nil

    func flushSegment() {
      guard !segment.isEmpty, let isCJK = segmentIsCJK else { return }
      let converted: String
      if isCJK {
        let latin = segment.applyingTransform(.toLatin, reverse: false) ?? segment
        // Normalize Mandarin ü (NFD `u` + U+0308 + optional tone mark) to Rime's `v` at the scalar level before stripping tones.
        let scalars = Array(latin.decomposedStringWithCanonicalMapping.unicodeScalars)
        var vScalars = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
          if (scalars[i] == "u" || scalars[i] == "U"),
             i + 1 < scalars.count, scalars[i + 1].value == 0x0308 {
            vScalars.append("v")
            i += 2
          } else {
            vScalars.append(scalars[i])
            i += 1
          }
        }
        let vNormalized = String(vScalars)
        converted = vNormalized.applyingTransform(.stripDiacritics, reverse: false) ?? vNormalized
      } else {
        converted = segment.applyingTransform(.stripDiacritics, reverse: false) ?? segment
      }

      var current = ""
      for scalar in converted.lowercased().unicodeScalars {
        if scalar.value >= 97 && scalar.value <= 122 {
          current.unicodeScalars.append(scalar)
        } else if !current.isEmpty {
          tokens.append(current)
          current = ""
        }
      }
      if !current.isEmpty {
        tokens.append(current)
      }
      segment = ""
    }

    for scalar in term.unicodeScalars {
      let cjk = isCJKScalar(scalar)
      if let prev = segmentIsCJK, prev != cjk {
        flushSegment()
      }
      segmentIsCJK = cjk
      segment.unicodeScalars.append(scalar)
    }
    flushSegment()

    let code = tokens.joined(separator: " ")
    return code.isEmpty ? nil : code
  }
}
