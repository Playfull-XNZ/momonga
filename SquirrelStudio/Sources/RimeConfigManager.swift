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
  var backtickMiddleDot: Bool = true        // punctuator/half_shape/`: '·'
}

final class RimeConfigManager: Sendable {
  static let shared = RimeConfigManager()
  private static let managedBlockBegin = "# BEGIN SQUIRREL_APP_TERMS"
  private static let managedBlockEnd = "# END SQUIRREL_APP_TERMS"

  private let rimeDir: URL
  private let squirrelCustomURL: URL
  private let defaultCustomURL: URL
  private let wanxiangCustomURL: URL
  private let installationYAMLURL: URL
  private let personalDictURL: URL
  private let squirrelAppURL: URL
  private let squirrelBinPath: String

  private init() {
    let home = FileManager.default.homeDirectoryForCurrentUser
    rimeDir = home.appendingPathComponent("Library/Rime", isDirectory: true)
    squirrelCustomURL = rimeDir.appendingPathComponent("squirrel.custom.yaml")
    defaultCustomURL = rimeDir.appendingPathComponent("default.custom.yaml")
    wanxiangCustomURL = rimeDir.appendingPathComponent("wanxiang.custom.yaml")
    installationYAMLURL = rimeDir.appendingPathComponent("installation.yaml")
    personalDictURL = rimeDir.appendingPathComponent("personal.dict.yaml")
    squirrelAppURL = home.appendingPathComponent("Library/Input Methods/Momonga.app", isDirectory: true)
    squirrelBinPath = squirrelAppURL.appendingPathComponent("Contents/MacOS/MomongaIME").path
  }

  func loadSnapshot() -> RimeSettingsSnapshot {
    var snap = RimeSettingsSnapshot()
    let sqText = (try? String(contentsOf: squirrelCustomURL, encoding: .utf8)) ?? ""
    let defText = (try? String(contentsOf: defaultCustomURL, encoding: .utf8)) ?? ""
    let wxText = (try? String(contentsOf: wanxiangCustomURL, encoding: .utf8)) ?? ""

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
      let clean = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
      snap.capsulePlacement = (clean == "right") ? "inline_right" : clean
    }
    if let v = readYAMLValue(in: sqText, key: "style/capsule_width"), let n = Int(v) {
      snap.capsuleWidth = n
    }
    if let v = readYAMLValue(in: sqText, key: "style/capsule_height"), let n = Int(v) {
      snap.capsuleHeight = n
    }
    if let v = readYAMLValue(in: sqText, key: "style/font_face") {
      let clean = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
      if !clean.isEmpty { snap.fontFace = clean }
    }
    if let v = readYAMLValue(in: sqText, key: "style/font_point"), let n = Int(v) {
      snap.fontPoint = n
    }
    if let v = readYAMLValue(in: sqText, key: "style/capsule_show_chevron") {
      snap.capsuleShowChevron = (v != "false")
    }

    var asciiAppStates: [String: Bool] = [:]
    for line in sqText.components(separatedBy: "\n") {
      if let parsed = parseAppOptionAsciiMode(from: line) {
        asciiAppStates[parsed.bundleID] = parsed.enabled
      }
    }
    snap.asciiModeApps = asciiAppStates.compactMap { $0.value ? $0.key : nil }.sorted()

    if let v = readYAMLValue(in: defText, key: "menu/page_size"), let n = Int(v) {
      snap.pageSize = max(3, min(10, n))
    }
    if let v = readYAMLValue(in: defText, key: "ascii_composer/switch_key/Shift_L"),
       let a = AsciiSwitchAction(rawValue: v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))) {
      snap.shiftLAction = a
    }
    if let v = readYAMLValue(in: defText, key: "ascii_composer/switch_key/Shift_R"),
       let a = AsciiSwitchAction(rawValue: v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))) {
      snap.shiftRAction = a
    }
    if let v = readYAMLValue(in: defText, key: "ascii_composer/switch_key/Caps_Lock"),
       let a = AsciiSwitchAction(rawValue: v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))) {
      snap.capsLockAction = a
    }

    snap.pagingKeyPreset = detectPagingPreset(in: wxText)
    if let v = readYAMLValue(in: wxText, key: "switches/@3/reset") {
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

  func saveAndReload(_ snap: RimeSettingsSnapshot) -> Bool {
    try? FileManager.default.createDirectory(at: rimeDir, withIntermediateDirectories: true)

    // 1. Patch squirrel.custom.yaml cleanly preserving all color schemes & comments
    var sqText = (try? String(contentsOf: squirrelCustomURL, encoding: .utf8)) ?? "patch:\n"
    sqText = upsertPatchKey(in: sqText, key: "status_icon/show", value: snap.hideMenuStatusIcon ? "false" : "true")
    sqText = upsertPatchKey(in: sqText, key: "show_notifications_when", value: snap.hideStatusPopup ? "never" : "appropriate")
    sqText = upsertPatchKey(in: sqText, key: "style/capsule", value: snap.capsuleEnabled ? "true" : "false")
    if snap.capsuleEnabled {
      // Dynamic capsule requires linear layout & inline preedit (base squirrel.yaml defaults to stacked).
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
    try? sqText.write(to: squirrelCustomURL, atomically: true, encoding: .utf8)

    // 2. Patch default.custom.yaml (page_size & Shift/CapsLock switch actions)
    var defText = (try? String(contentsOf: defaultCustomURL, encoding: .utf8)) ?? "patch:\n"
    defText = upsertPatchKey(in: defText, key: "menu/page_size", value: "\(snap.pageSize)")
    defText = upsertPatchKey(in: defText, key: "ascii_composer/switch_key/Shift_L", value: snap.shiftLAction.rawValue)
    defText = upsertPatchKey(in: defText, key: "ascii_composer/switch_key/Shift_R", value: snap.shiftRAction.rawValue)
    defText = upsertPatchKey(in: defText, key: "ascii_composer/switch_key/Caps_Lock", value: snap.capsLockAction.rawValue)
    try? defText.write(to: defaultCustomURL, atomically: true, encoding: .utf8)

    // 3. Patch wanxiang.custom.yaml cleanly
    var wxText = (try? String(contentsOf: wanxiangCustomURL, encoding: .utf8)) ?? "patch:\n"
    wxText = upsertPatchKey(in: wxText, key: "switches/@3/reset", value: snap.emojiEnabled ? "1" : "0")
    wxText = upsertPatchKey(in: wxText, key: "switches/@5/reset", value: snap.contextReorderEnabled ? "1" : "0")
    wxText = upsertPatchKey(in: wxText, key: "translator/enable_correction", value: snap.enableCorrection ? "true" : "false")
    wxText = upsertPatchKey(in: wxText, key: "translator/contextual_suggestions", value: snap.contextualSuggestions ? "true" : "false")
    wxText = upsertPatchKey(in: wxText, key: "user_dict_guard/min_commits", value: "\(snap.userDictGuardMinCommits)")
    if snap.backtickMiddleDot {
      wxText = upsertPatchKey(in: wxText, key: "speller/alphabet", value: "'zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA;/\\'")
      wxText = upsertPatchKey(in: wxText, key: "'punctuator/half_shape/`'", value: "'·'")
      wxText = upsertPatchKey(in: wxText, key: "'punctuator/full_shape/`'", value: "'·'")
      wxText = upsertPatchKey(in: wxText, key: "recognizer/patterns/wanxiang_reverse", value: "\"\"")
    } else {
      wxText = upsertPatchKey(in: wxText, key: "speller/alphabet", value: "'zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA`;/\\'")
      wxText = removePatchKey(in: wxText, key: "'punctuator/half_shape/`'")
      wxText = removePatchKey(in: wxText, key: "'punctuator/full_shape/`'")
      wxText = removePatchKey(in: wxText, key: "recognizer/patterns/wanxiang_reverse")
    }
    wxText = syncPagingBindings(in: wxText, preset: snap.pagingKeyPreset)
    try? wxText.write(to: wanxiangCustomURL, atomically: true, encoding: .utf8)

    return triggerSquirrel(arg: "--reload")
  }

  func deploy() -> Bool {
    triggerSquirrel(arg: "--reload")
  }

  func triggerSync() -> Bool {
    guard squirrelRunningPID() != nil else { return false }
    return triggerSquirrel(arg: "--sync-quiet")
  }

  func openRimeDirectory() {
    NSWorkspace.shared.open(rimeDir)
  }

  func syncTermsToPersonalDict(_ terms: [String]) -> Int {
    let existingOnDisk = try? String(contentsOf: personalDictURL, encoding: .utf8)
    let baseText = existingOnDisk
      ?? "# 在末尾追加词语、带调拼音、词频，用 Tab 分隔。保存后重新部署。\n---\nname: personal\nversion: \"1\"\nsort: by_weight\n...\n"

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
      guard !clean.isEmpty, !outsideWords.contains(clean), !seenManaged.contains(clean) else { continue }
      guard let code = rimeCode(for: clean) else { continue }
      seenManaged.insert(clean)
      managedEntries.append("\(clean)\t\(code)\t1000")
    }

    if !hasManagedBlock && managedEntries.isEmpty {
      return 0
    }

    let newLines: [String]
    if hasManagedBlock {
      if managedEntries.isEmpty {
        newLines = prefixLines + suffixLines
      } else {
        newLines = prefixLines + [Self.managedBlockBegin] + managedEntries + [Self.managedBlockEnd] + suffixLines
      }
    } else {
      newLines = prefixLines + [Self.managedBlockBegin] + managedEntries + [Self.managedBlockEnd]
    }

    let out = newLines.joined(separator: "\n") + "\n"
    if out != existingOnDisk {
      try? FileManager.default.createDirectory(at: rimeDir, withIntermediateDirectories: true)
      try? out.write(to: personalDictURL, atomically: true, encoding: .utf8)
      _ = triggerSquirrel(arg: "--reload")
    }
    return managedEntries.count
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
    isICloudSyncEnabled() ? L("已开启", "Enabled") : L("未开启", "Off")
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
    let target = iCloudSyncDirectoryURL()
    do {
      try FileManager.default.createDirectory(at: rimeDir, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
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
    try? text.write(to: installationYAMLURL, atomically: true, encoding: .utf8)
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
    let imeFallback = squirrelAppURL.appendingPathComponent("Contents/Resources/\(filename)")
    return FileManager.default.fileExists(atPath: imeFallback.path) ? imeFallback : nil
  }

  func currentExternalIconStyle() -> ExternalIMEIconStyle {
    let plistURL = squirrelAppURL.appendingPathComponent("Contents/Info.plist")
    if let plist = NSDictionary(contentsOf: plistURL),
       let modeDict = plist["ComponentInputModeDict"] as? [String: Any],
       let modeList = modeDict["tsInputModeListKey"] as? [String: Any],
       let hans = modeList["app.momonga.inputmethod.Momonga.Hans"] as? [String: Any],
       let iconFile = hans["tsInputModeMenuIconFileKey"] as? String {
      if iconFile == "rime-zhong.pdf" { return .zhong }
      if iconFile == "rime-momonga.pdf" { return .momonga }
    }
    let installedPDF = squirrelAppURL.appendingPathComponent("Contents/Resources/rime.pdf")
    guard let liveData = try? Data(contentsOf: installedPDF) else { return .momonga }
    if let zhongURL = bundledIconPDFURL(for: .zhong),
       let zhongData = try? Data(contentsOf: zhongURL),
       liveData == zhongData {
      return .zhong
    }
    return .momonga
  }

  func applyExternalIconStyle(_ style: ExternalIMEIconStyle) -> Bool {
    guard let sourcePDF = bundledIconPDFURL(for: style) else { return false }
    guard FileManager.default.fileExists(atPath: squirrelAppURL.path) else { return false }

    let resourcesDir = squirrelAppURL.appendingPathComponent("Contents/Resources", isDirectory: true)
    let installedPDF = resourcesDir.appendingPathComponent("rime.pdf")
    let targetFilename = style == .momonga ? "rime-momonga.pdf" : "rime-zhong.pdf"

    do {
      let data = try Data(contentsOf: sourcePDF)
      try data.write(to: installedPDF, options: .atomic)
      // Install both distinct PDFs inside Momonga.app so Info.plist can switch URLs cleanly,
      // defeating any filename-keyed icon cache in TextInputMenuAgent / TextInputSwitcher / CursorUIViewService.
      for variant in ExternalIMEIconStyle.allCases {
        if let src = bundledIconPDFURL(for: variant),
           let vData = try? Data(contentsOf: src) {
          let vName = variant == .momonga ? "rime-momonga.pdf" : "rime-zhong.pdf"
          try? vData.write(to: resourcesDir.appendingPathComponent(vName), options: .atomic)
        }
      }

      // Point all InputMode icon keys in Momonga.app/Contents/Info.plist to the distinct filename
      let plistURL = squirrelAppURL.appendingPathComponent("Contents/Info.plist")
      if let plistData = try? Data(contentsOf: plistURL),
         var plist = try? PropertyListSerialization.propertyList(from: plistData, options: .mutableContainersAndLeaves, format: nil) as? [String: Any],
         var modeDict = plist["ComponentInputModeDict"] as? [String: Any],
         var modeList = modeDict["tsInputModeListKey"] as? [String: Any] {
        let iconKeys = [
          "tsInputModeMenuIconFileKey",
          "tsInputModeAlternateMenuIconFileKey",
          "tsInputModePaletteIconFileKey",
        ]
        for modeID in ["app.momonga.inputmethod.Momonga.Hans", "app.momonga.inputmethod.Momonga.Hant"] {
          if var entry = modeList[modeID] as? [String: Any] {
            for k in iconKeys { entry[k] = targetFilename }
            modeList[modeID] = entry
          }
        }
        modeDict["tsInputModeListKey"] = modeList
        plist["ComponentInputModeDict"] = modeDict
        let out = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try out.write(to: plistURL, options: .atomic)
      }
    } catch {
      return false
    }

    // Re-sign ~/Library/Input Methods/Momonga.app with bundled entitlements
    let entURL = Bundle.main.resourceURL?.appendingPathComponent("squirrel.entitlements")
    let signProc = Process()
    signProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    var signArgs = ["--force", "--deep", "--sign", "-"]
    if let e = entURL, FileManager.default.fileExists(atPath: e.path) {
      signArgs += ["--entitlements", e.path]
    }
    signArgs.append(squirrelAppURL.path)
    signProc.arguments = signArgs
    signProc.standardOutput = FileHandle.nullDevice
    signProc.standardError = FileHandle.nullDevice
    try? signProc.run()
    signProc.waitUntilExit()
    guard signProc.terminationStatus == 0 else { return false }

    // Re-register with Carbon TIS on main thread (HIToolbox TIS* APIs require the main queue)
    let dirURL = URL(fileURLWithPath: squirrelAppURL.path, isDirectory: true)
    Self.runOnMainSync {
      _ = TISRegisterInputSource(dirURL as CFURL)
    }

    // Clear squirrel_launch.json before an intentional MomongaIME restart so rapid icon toggles
    // never trip SquirrelApplicationDelegate.problematicLaunchDetected() (<2s loop guard).
    Self.clearIMELaunchGuard()

    // Clear TextInputSwitcher cache & refresh all three macOS input indicator daemons:
    //   - TextInputMenuAgent  (menu bar icon)
    //   - TextInputSwitcher   (center-screen HUD)
    //   - CursorUIViewService (cursor-attached blue bubble; XPC service ignores SIGTERM so use -9)
    let switcherCache = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Caches/com.apple.tiswitcher.cache")
    try? FileManager.default.removeItem(at: switcherCache)

    for args in [["-x", "MomongaIME"], ["-x", "TextInputMenuAgent"], ["-x", "TextInputSwitcher"], ["-9", "-x", "CursorUIViewService"]] {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
      proc.arguments = args
      proc.standardOutput = FileHandle.nullDevice
      proc.standardError = FileHandle.nullDevice
      try? proc.run()
      proc.waitUntilExit()
    }
    return true
  }

  // MARK: - One-click Config Backup & Restore (excludes Keychain secrets)

  private static let backupRimeFilenames: [String] = [
    "squirrel.custom.yaml",
    "default.custom.yaml",
    "wanxiang.custom.yaml",
    "installation.yaml",
    "personal.dict.yaml",
  ]

  func exportBackup(to destinationZipURL: URL) -> Result<Int, Error> {
    let fm = FileManager.default
    let stage = fm.temporaryDirectory.appendingPathComponent("momonga-backup-\(UUID().uuidString)", isDirectory: true)
    let rimeStage = stage.appendingPathComponent("rime", isDirectory: true)
    let appStage = stage.appendingPathComponent("app", isDirectory: true)
    defer { try? fm.removeItem(at: stage) }

    do {
      try fm.createDirectory(at: rimeStage, withIntermediateDirectories: true)
      try fm.createDirectory(at: appStage, withIntermediateDirectories: true)

      var count = 0
      for name in Self.backupRimeFilenames {
        let src = rimeDir.appendingPathComponent(name)
        if fm.fileExists(atPath: src.path) {
          try fm.copyItem(at: src, to: rimeStage.appendingPathComponent(name))
          count += 1
        }
      }
      let settingsSrc = fm.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Momonga/settings.json")
      if fm.fileExists(atPath: settingsSrc.path) {
        try fm.copyItem(at: settingsSrc, to: appStage.appendingPathComponent("settings.json"))
        count += 1
      }

      if fm.fileExists(atPath: destinationZipURL.path) {
        try fm.removeItem(at: destinationZipURL)
      }
      let zipProc = Process()
      zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
      zipProc.arguments = ["-c", "-k", "--sequesterRsrc", stage.path, destinationZipURL.path]
      try zipProc.run()
      zipProc.waitUntilExit()
      guard zipProc.terminationStatus == 0 else {
        return .failure(NSError(domain: "MomongaBackup", code: -1, userInfo: [NSLocalizedDescriptionKey: L("无法生成备份压缩包", "Failed to create backup archive")]))
      }
      return .success(count)
    } catch {
      return .failure(error)
    }
  }

  func restoreBackup(from zipURL: URL) -> Result<(filesRestored: Int, restoredAppSettings: Bool), Error> {
    let fm = FileManager.default
    let unpack = fm.temporaryDirectory.appendingPathComponent("momonga-restore-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: unpack) }

    do {
      try fm.createDirectory(at: unpack, withIntermediateDirectories: true)
      let unzipProc = Process()
      unzipProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
      unzipProc.arguments = ["-x", "-k", zipURL.path, unpack.path]
      try unzipProc.run()
      unzipProc.waitUntilExit()
      guard unzipProc.terminationStatus == 0 else {
        return .failure(NSError(domain: "MomongaBackup", code: -2, userInfo: [NSLocalizedDescriptionKey: L("无法解压所选备份文件", "Failed to extract backup archive")]))
      }

      let rimeStage = unpack.appendingPathComponent("rime", isDirectory: true)
      let appStage = unpack.appendingPathComponent("app", isDirectory: true)
      let hasAnyRime = Self.backupRimeFilenames.contains { fm.fileExists(atPath: rimeStage.appendingPathComponent($0).path) }
      let hasAppSettings = fm.fileExists(atPath: appStage.appendingPathComponent("settings.json").path)
      guard hasAnyRime || hasAppSettings else {
        return .failure(NSError(domain: "MomongaBackup", code: -3, userInfo: [NSLocalizedDescriptionKey: L("备份包中未找到有效的配置文件", "No valid configuration files found in backup")]))
      }

      // Automatic pre-restore safety snapshot
      let backupsDir = fm.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Momonga/Backups", isDirectory: true)
      try? fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
      let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
      _ = exportBackup(to: backupsDir.appendingPathComponent("pre-restore-\(stamp).zip"))

      var restored = 0
      try fm.createDirectory(at: rimeDir, withIntermediateDirectories: true)
      for name in Self.backupRimeFilenames {
        let src = rimeStage.appendingPathComponent(name)
        if fm.fileExists(atPath: src.path) {
          let dst = rimeDir.appendingPathComponent(name)
          let data = try Data(contentsOf: src)
          try data.write(to: dst, options: .atomic)
          restored += 1
        }
      }

      var restoredSettings = false
      let appSrc = appStage.appendingPathComponent("settings.json")
      if fm.fileExists(atPath: appSrc.path) {
        let appDir = fm.homeDirectoryForCurrentUser
          .appendingPathComponent("Library/Application Support/Momonga", isDirectory: true)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        let data = try Data(contentsOf: appSrc)
        try data.write(to: appDir.appendingPathComponent("settings.json"), options: .atomic)
        restored += 1
        restoredSettings = true
      }

      _ = triggerSquirrel(arg: "--reload")
      return .success((restored, restoredSettings))
    } catch {
      return .failure(error)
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

  static func runOnMainSync<T>(_ work: () -> T) -> T {
    if Thread.isMainThread { return work() }
    return DispatchQueue.main.sync(execute: work)
  }

  static func clearIMELaunchGuard() {
    let launchLog = FileManager.default.temporaryDirectory.appendingPathComponent("squirrel_launch.json")
    try? FileManager.default.removeItem(at: launchLog)
  }

  func imkInstallState() -> IMKInstallState {
    guard FileManager.default.fileExists(atPath: squirrelAppURL.path) else {
      return .notInstalled
    }
    return Self.runOnMainSync {
      let filter: [String: Any] = [kTISPropertyInputSourceID as String: Self.imkHansID]
      if let list = TISCreateInputSourceList(filter as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource],
         let src = list.first,
         let enPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled),
         CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(enPtr).takeUnretainedValue()) {
        return .ready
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
    var freshlyInstalled = false

    do {
      try fm.createDirectory(at: inputMethodsDir, withIntermediateDirectories: true)
      if !fm.fileExists(atPath: squirrelAppURL.path) {
        guard let zipURL = embeddedIMKArchiveURL() else {
          throw NSError(
            domain: "MomongaInstaller",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: L("未找到内置输入法安装包", "Embedded input method package not found")]
          )
        }
        let stage = fm.temporaryDirectory.appendingPathComponent("momonga-ime-install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-xk", zipURL.path, stage.path]
        unzip.standardOutput = FileHandle.nullDevice
        unzip.standardError = FileHandle.nullDevice
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
          throw NSError(
            domain: "MomongaInstaller",
            code: Int(unzip.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: L("解压输入法失败", "Failed to extract input method bundle")]
          )
        }

        let extractedApp = stage.appendingPathComponent("Momonga.app", isDirectory: true)
        guard fm.fileExists(atPath: extractedApp.path) else {
          throw NSError(
            domain: "MomongaInstaller",
            code: -2,
            userInfo: [NSLocalizedDescriptionKey: L("安装包内缺少 Momonga.app", "Momonga.app missing in archive")]
          )
        }

        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", extractedApp.path]
        xattr.standardOutput = FileHandle.nullDevice
        xattr.standardError = FileHandle.nullDevice
        try? xattr.run()
        xattr.waitUntilExit()

        try fm.copyItem(at: extractedApp, to: squirrelAppURL)
        freshlyInstalled = true
      }

      // Register with LaunchServices so imklaunchagent discovers the bundle cleanly
      let lsreg = Process()
      lsreg.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
      lsreg.arguments = ["-f", squirrelAppURL.path]
      lsreg.standardOutput = FileHandle.nullDevice
      lsreg.standardError = FileHandle.nullDevice
      try? lsreg.run()
      lsreg.waitUntilExit()

      if freshlyInstalled {
        let killAgent = Process()
        killAgent.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        killAgent.arguments = ["-x", "imklaunchagent"]
        killAgent.standardOutput = FileHandle.nullDevice
        killAgent.standardError = FileHandle.nullDevice
        try? killAgent.run()
        killAgent.waitUntilExit()
        Thread.sleep(forTimeInterval: 0.45)
      }

      // Register & enable with Carbon TIS on main thread (HIToolbox requires main queue)
      let dirURL = URL(fileURLWithPath: squirrelAppURL.path, isDirectory: true)
      Self.runOnMainSync {
        _ = TISRegisterInputSource(dirURL as CFURL)

        for id in [Self.imkBundleID, Self.imkHansID] {
          let q: [String: Any] = [kTISPropertyInputSourceID as String: id]
          if let list = TISCreateInputSourceList(q as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource],
             let src = list.first {
            _ = TISEnableInputSource(src)
            if id == Self.imkHansID {
              _ = TISSelectInputSource(src)
            }
          }
        }
      }

      // Refresh macOS input indicator daemons
      for args in [["-x", "TextInputMenuAgent"], ["-x", "TextInputSwitcher"], ["-9", "-x", "CursorUIViewService"]] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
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

  func squirrelRunningPID() -> Int32? {
    let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "app.momonga.inputmethod.Momonga" }
    return apps.first?.processIdentifier
  }

  private func triggerSquirrel(arg: String) -> Bool {
    guard FileManager.default.isExecutableFile(atPath: squirrelBinPath) else { return false }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: squirrelBinPath)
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
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed == "patch:" { return true }
    if trimmed.hasPrefix("patch:") {
      let rest = trimmed.dropFirst("patch:".count).trimmingCharacters(in: .whitespaces)
      return rest.isEmpty || rest.hasPrefix("#")
    }
    return false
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
    let lines = text.components(separatedBy: "\n").filter { !$0.hasPrefix(prefix) }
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
        let indent = l.prefix { $0 == " " || $0 == "\t" }.count
        // Only consume lines belonging to this list: deeper-indented items/comments,
        // or same-indent `- ` sequence items. Never swallow outer 0/2-space comments!
        let belongsToList = (indent > headerIndent && (!t.isEmpty || true))
          || (indent == headerIndent && t.hasPrefix("-"))
        if t.isEmpty {
          // Stop before blank separator lines so following sections stay intact
          break
        }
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
      if lines.firstIndex(where: { isPatchHeaderLine($0) }) == nil {
        lines.insert("patch:", at: 0)
      }
      lines.append("  key_binder/bindings/+:")
      lines.append(contentsOf: newItems)
    }

    let result = lines.joined(separator: "\n")
    return hadTrailingNewline ? result + "\n" : result
  }

  // MARK: - Personal dictionary helpers

  private func extractDictWords(from lines: [String]) -> Set<String> {
    var words = Set<String>()
    var inFrontMatter = false
    for line in lines {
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
        converted = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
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
