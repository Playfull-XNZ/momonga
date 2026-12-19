import AppKit
import Carbon
import Darwin
import Foundation
import os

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

struct RimeSettingsSnapshot: Equatable, Sendable {
  var appearance = CandidateAppearance()
  var isAppearanceAtDefault: Bool { appearance == CandidateAppearance() }

  // squirrel.custom.yaml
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
  static let shared: RimeConfigManager = {
    let manager = RimeConfigManager()
    manager.migrateAppearanceIfNeeded()
    return manager
  }()
  enum ResetScope: Sendable { case all }

  // Reserve the writer during restore and reset. Ordinary appearance edits
  // do not wait on dictionary installs, sync or input method deployment.
  private static let restoring = OSAllocatedUnfairLock(initialState: false)
  private var appearanceFile: URL { CandidateAppearance.url(in: home) }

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
  private let imePIDProvider: (@Sendable () -> Int32?)?
  private let syncNotifier: (@Sendable () -> Void)?
  private var settingsFile: URL { home.appendingPathComponent("Library/Application Support/Momonga/settings.json") }

  init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
       request: @escaping @Sendable () async -> Bool = { await RimeConfigManager.requestDeployment() },
       imePIDProvider: (@Sendable () -> Int32?)? = nil,
       syncNotifier: (@Sendable () -> Void)? = nil) {
    self.home = home
    self.request = request
    self.imePIDProvider = imePIDProvider
    self.syncNotifier = syncNotifier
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

  // Import only the controls previously exposed in the companion. Leave
  // themes, layout switches, colors and schema-specific styles untouched.
  private func importedAppearance(from text: String) -> CandidateAppearance? {
    let values = yamlValues(in: text)
    func value(_ key: String) -> String? { values[key].map(unquoteYAMLScalar) }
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
      hideMenuStatusIcon: icon != true, hideStatusPopup: popup == nil || popup == "never"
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
    let appearance: CandidateAppearance
    let frontend, defaults, compiled, wanxiang, ice: Data
    let selection: PinyinScheme?
    let useIce: Bool
  }

  // One immutable entry per manager. A timestamp or file size alone misses rapid rewrites.
  private let snapshotCache = OSAllocatedUnfairLock<(SnapshotSource, RimeSettingsSnapshot)?>(initialState: nil)

  func loadSnapshot() -> RimeSettingsSnapshot {
    func read(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }
    let compiled = read(rimeDir.appendingPathComponent("build/default.yaml"))
    let cached = snapshotCache.withLock { $0 }
    lazy var buildDefText = String(data: compiled, encoding: .utf8) ?? ""
    let selection = cached?.0.compiled == compiled ? cached?.0.selection : PinyinScheme.compiledSelection(in: buildDefText)
    let scheme = selection?.verified(at: rimeDir)
    let useIce = scheme == .ice || (scheme == nil && IcePinyin.isInstalled(at: rimeDir) && !isWanxiangInstalled())
    let input = SnapshotSource(appearance: CandidateAppearance.load(in: home),
                               frontend: read(frontendConfigURL), defaults: read(defaultCustomURL),
                               compiled: compiled, wanxiang: read(wanxiangCustomURL),
                               ice: useIce ? read(iceCustomURL) : Data(), selection: selection, useIce: useIce)
    if let cached, cached.0 == input { return cached.1 }

    var snap = RimeSettingsSnapshot(appearance: input.appearance)
    let sqText = String(data: input.frontend, encoding: .utf8) ?? ""
    snap.asciiModeApps = asciiApps(in: sqText)
    let defaults = yamlValues(in: String(data: input.defaults, encoding: .utf8) ?? "")
    let wxText = String(data: input.wanxiang, encoding: .utf8) ?? ""
    let wx = yamlValues(in: wxText)
    let schemeText = useIce ? String(data: input.ice, encoding: .utf8) ?? "" : wxText
    let active = useIce ? yamlValues(in: schemeText) : wx

    func action(_ key: String) -> AsciiSwitchAction {
      let value = defaults["ascii_composer/switch_key/" + key]
        ?? readCompiledYAMLValue(in: buildDefText, section: "switch_key", key: key) ?? ""
      return AsciiSwitchAction(rawValue: value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))) ?? .commitCode
    }
    snap.shiftLAction = action("Shift_L")
    snap.shiftRAction = action("Shift_R")
    snap.capsLockAction = action("Caps_Lock")
    if let v = defaults["menu/page_size"] ?? readCompiledYAMLValue(in: buildDefText, section: "menu", key: "page_size"),
       let n = Int(v) { snap.pageSize = max(3, min(10, n)) }

    snap.pagingKeyPreset = detectPagingPreset(in: schemeText)
    if let v = active["switches/@3/reset"] { snap.emojiEnabled = v == "1" }
    if let v = wx["switches/@5/reset"] { snap.contextReorderEnabled = v == "1" }
    if let v = wx["translator/enable_correction"] { snap.enableCorrection = v == "true" }
    if let v = wx["translator/contextual_suggestions"] { snap.contextualSuggestions = v != "false" }
    if let n = wx["user_dict_guard/min_commits"].flatMap(Int.init) { snap.userDictGuardMinCommits = n }
    snap.backtickMiddleDot = wx["'punctuator/half_shape/`'"]?.contains("·") == true
    snapshotCache.withLock { [snap] in $0 = (input, snap) }
    return snap
  }

  func saveAndReload(_ snap: RimeSettingsSnapshot, replacing settings: AppSettings? = nil,
                     resetting reset: ResetScope? = nil) async -> Bool {
    await RimeMutations.shared.run {
      do {
        var files = try self.patchedFiles(snap, resetting: reset)
        if let settings { files[self.settingsFile] = try JSONEncoder().encode(settings) }
        if reset == .all {
          try await self.commitWithSafetyBackup(files, appearance: CandidateAppearance())
        } else {
          try await self.commit(files)
        }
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

  private func patchedFiles(_ snap: RimeSettingsSnapshot, resetting reset: ResetScope?) throws -> [URL:Data] {
    let fm = FileManager.default
    let resetAllSchemes = reset == .all

    let frontend = try readText(frontendConfigURL, fallback: "patch:\n")
    let defaults: [(String, String?)] = [
      ("menu/page_size", String(snap.pageSize)),
      ("ascii_composer/switch_key/Shift_L", snap.shiftLAction.rawValue),
      ("ascii_composer/switch_key/Shift_R", snap.shiftRAction.rawValue),
      ("ascii_composer/switch_key/Caps_Lock", snap.capsLockAction.rawValue)
    ]
    let defText = try applying(defaults, to: readText(defaultCustomURL, fallback: "patch:\n"))
    var result: [URL: Data] = [defaultCustomURL: Data(defText.utf8)]
    if asciiApps(in: frontend) != snap.asciiModeApps.sorted() {
      result[frontendConfigURL] = Data(try applying([], to: frontend, asciiApps: snap.asciiModeApps).utf8)
    }
    let activeScheme = PinyinScheme.deployed(at: rimeDir)

    // Patch momonga_ice.custom.yaml when Rime Ice is active (or installed alone, or during full reset if present)
    let iceInstalled = IcePinyin.isInstalled(at: rimeDir)
    let wanxiangInstalled = isWanxiangInstalled()
    let shouldPatchIce = activeScheme == .ice
      || (activeScheme == nil && iceInstalled && !wanxiangInstalled)
      || (resetAllSchemes && (fm.fileExists(atPath: iceCustomURL.path) || iceInstalled))
    if shouldPatchIce {
      var iceText = try readText(iceCustomURL, fallback: "patch:\n")
      iceText = try applying([("switches/@3/reset", snap.emojiEnabled ? "1" : "0")], to: iceText)
      iceText = syncPagingBindings(in: iceText, preset: snap.pagingKeyPreset)
      result[iceCustomURL] = Data(iceText.utf8)
    }

    // Patch wanxiang.custom.yaml only when Wanxiang is active/present (or during full reset if present)
    let hasWanxiangCustom = fm.fileExists(atPath: wanxiangCustomURL.path)
    let shouldPatchWanxiang = activeScheme == .wanxiang
      || (activeScheme == nil && (wanxiangInstalled || hasWanxiangCustom))
      || (resetAllSchemes && (wanxiangInstalled || hasWanxiangCustom))
    if shouldPatchWanxiang {
      var wxText = try readText(wanxiangCustomURL, fallback: "patch:\n")
      var edits: [(String, String?)] = [
        ("switches/@3/reset", snap.emojiEnabled ? "1" : "0"),
        ("switches/@5/reset", snap.contextReorderEnabled ? "1" : "0"),
        ("translator/enable_correction", String(snap.enableCorrection)),
        ("translator/contextual_suggestions", String(snap.contextualSuggestions))
      ]
      if supportsWordGuard { edits.append(("user_dict_guard/min_commits", String(snap.userDictGuardMinCommits))) }
      let wxValues = yamlValues(in: wxText)
      let oldDot = wxValues["'punctuator/half_shape/`'"]?.contains("·") ?? false
      if snap.backtickMiddleDot != oldDot {
        let source = try readText(rimeDir.appendingPathComponent("wanxiang.schema.yaml"), fallback: "")
        let rawAlphabet = (wxValues["speller/alphabet"]
          ?? yamlValues(in: source)["alphabet"]
          ?? "zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA1234567890`;/\\")
          .trimmingCharacters(in: .whitespaces)
        let alphabet = unquoteYAMLScalar(rawAlphabet)
        let value = alphabet.replacingOccurrences(of: "`", with: "") + (snap.backtickMiddleDot ? "" : "`")
        edits.append(("speller/alphabet", "'" + value.replacingOccurrences(of: "'", with: "''") + "'"))
      }
      if snap.backtickMiddleDot {
        edits.append(("'punctuator/half_shape/`'", "'·'"))
        edits.append(("'punctuator/full_shape/`'", "'·'"))
        edits.append(("recognizer/patterns/wanxiang_reverse", "\"\""))
      } else if oldDot {
        edits.append(("'punctuator/half_shape/`'", nil))
        edits.append(("'punctuator/full_shape/`'", nil))
        edits.append(("recognizer/patterns/wanxiang_reverse", nil))
      }
      wxText = try syncPagingBindings(in: applying(edits, to: wxText), preset: snap.pagingKeyPreset)
      if resetAllSchemes && !fm.fileExists(atPath: rimeDir.appendingPathComponent(WanxiangInstall.grammarName).path) {
        if let patched = try? PinyinScheme.configuringGrammar(in: wxText, installed: false) {
          wxText = patched
        }
      }
      result[wanxiangCustomURL] = Data(wxText.utf8)
    }

    return result
  }

  @discardableResult
  func withRimeDirectoryLock<T>(_ body: () throws -> T) throws -> T {
    try RimeDirectoryLock.withLock(at: rimeDir, body)
  }

  @discardableResult
  static func withRimeDirectoryLock<T>(at directory: URL, _ body: () throws -> T) throws -> T {
    try RimeDirectoryLock.withLock(at: directory, body)
  }

  func deploy() async -> Bool { await request() }

  private func validateYAML(_ data: Data, for url: URL) async throws {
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
          validator.arguments = ["--validate-yaml", file.path, kind]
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

  private func commitWithSafetyBackup(_ files: [URL: Data], appearance: CandidateAppearance?) async throws {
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

  private func commit(_ files: [URL:Data], appearance: CandidateAppearance? = nil) async throws {
    for (url, data) in files where url.pathExtension == "yaml" {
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
    do {
      if let writeError { throw writeError }
      if files.keys.contains(where: { $0.pathExtension == "yaml" }) {
        sent = true
        guard await deploy() else { throw UpdateArchive.error(L("输入法未确认部署", "Deployment was not confirmed")) }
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
  }

  func triggerSync() -> Bool {
    guard inputMethodPID() != nil else { return false }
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

  static let emptyPersonal = "---\nname: personal\nversion: \"1\"\nsort: by_weight\n...\n"

  static func integratedDictionary(_ source: String) throws -> String {
    // Only the YAML header can contain imports. Never tokenize the dictionary body.
    var rest = source[...]
    var header: Substring?
    var inList = false
    var ended = false
    var imported = false
    var listIndent: Substring?
    while !rest.isEmpty {
      let line = rest.prefix { !$0.isNewline }
      if line.trimmingCharacters(in: .whitespaces) == "..." {
        ended = true
        break
      }
      guard line.endIndex < source.endIndex else { break }
      rest = source[source.index(after: line.endIndex)...]
      if line.hasPrefix("import_tables:") {
        guard header == nil else { throw CocoaError(.fileReadCorruptFile) }
        header = line
        inList = true
      } else if inList {
        let item = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
        if item.isEmpty { continue }
        guard item.hasPrefix("- ") else { inList = false; continue }
        listIndent = line.prefix { $0 == " " }
        let name = item.dropFirst().trimmingCharacters(in: .whitespaces)
        if ["personal", "'personal'", "\"personal\""].contains(name) { imported = true }
      }
    }
    guard ended, let header else { throw CocoaError(.fileReadCorruptFile) }
    let field = header.dropFirst("import_tables:".count).prefix { $0 != "#" }
    let value = field.trimmingCharacters(in: .whitespaces)
    var result = source
    if value.isEmpty {
      if imported { return source }
      let newline = String(source[header.endIndex])
      result.insert(contentsOf: newline + (listIndent ?? "  ") + "- personal", at: header.endIndex)
    } else {
      guard value.first == "[", value.last == "]", let end = field.lastIndex(of: "]") else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let items = value.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
      if items.split(separator: ",").contains(where: {
        ["personal", "'personal'", "\"personal\""].contains($0.trimmingCharacters(in: .whitespaces))
      }) { return source }
      let separator = items.isEmpty || items.hasSuffix(",") ? "" : ", "
      result.insert(contentsOf: separator + "personal", at: end)
    }
    return result
  }

  func integratePinyin(at root: URL, scheme: PinyinScheme) throws {
    guard root.standardizedFileURL.path == rimeDir.standardizedFileURL.path else { throw CocoaError(.fileWriteNoPermission) }
    try RimeDirectoryLock.withLock(at: root) {
      let fm = FileManager.default
      let personal = root.appendingPathComponent("personal.dict.yaml")
      if !fm.fileExists(atPath: personal.path) {
        // Honour edits made before installing Wanxiang, including an intentionally empty list.
        let settings = (try? JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: settingsFile))) ?? AppSettings()
        let initial = try personalDictionary(settings.dictationTerms(), existing: nil)
        try Data(initial.text.utf8).write(to: personal, options: .withoutOverwriting)
      }
      let file = root.appendingPathComponent(scheme.id + ".dict.yaml")
      let text = try String(contentsOf: file, encoding: .utf8)
      let result = try Self.integratedDictionary(text)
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
        let val = unquoteYAMLScalar(stripYAMLInlineComment(String(trimmed.dropFirst("sync_dir:".count))))
        if !val.isEmpty {
          return (val as NSString).expandingTildeInPath
        }
      }
    }
    return nil
  }

  func iCloudSyncDirectoryURL() -> URL {
    let defaultURL = home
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
      let cloudRoot = home
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
      NSWorkspace.shared.open(cloudRoot)
    }
  }

  @discardableResult
  func enableICloudSync() -> Bool {
    guard inputMethodPID() != nil else { return false }
    let fm = FileManager.default
    let target = iCloudSyncDirectoryURL()
    let cloudDocsRoot = home
      .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    if target.standardizedFileURL.path.hasPrefix(cloudDocsRoot.standardizedFileURL.path) {
      guard fm.ubiquityIdentityToken != nil, fm.fileExists(atPath: cloudDocsRoot.path) else {
        return false
      }
    }
    do {
      try fm.createDirectory(at: rimeDir, withIntermediateDirectories: true)
      try fm.createDirectory(at: target, withIntermediateDirectories: true)
      try withRimeDirectoryLock {
        var text = (try? String(contentsOf: installationYAMLURL, encoding: .utf8)) ?? ""
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        func isValidInstallIDLine(_ rawLine: String) -> Bool {
          let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
          guard trimmed.hasPrefix("installation_id:") else { return false }
          let id = unquoteYAMLScalar(stripYAMLInlineComment(String(trimmed.dropFirst("installation_id:".count))))
          return !id.isEmpty && !id.hasPrefix(".") && !id.contains("/")
        }
        let installIDIndices = lines.indices.filter {
          lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("installation_id:")
        }
        if let validIdx = installIDIndices.last(where: { isValidInstallIDLine(lines[$0]) }) {
          for dup in installIDIndices.reversed() where dup != validIdx {
            lines.remove(at: dup)
          }
        } else {
          let newInstallIDLine = "installation_id: \(yamlDoubleQuoted(UUID().uuidString.lowercased()))"
          if let firstIdx = installIDIndices.first {
            lines[firstIdx] = newInstallIDLine
            for dup in installIDIndices.dropFirst().reversed() {
              lines.remove(at: dup)
            }
          } else {
            lines.append(newInstallIDLine)
          }
        }
        let newLine = "sync_dir: \(yamlDoubleQuoted(target.path))"
        let syncDirIndices = lines.indices.filter {
          lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("sync_dir:")
        }
        if let firstIdx = syncDirIndices.first {
          lines[firstIdx] = newLine
          for dup in syncDirIndices.dropFirst().reversed() {
            lines.remove(at: dup)
          }
        } else {
          lines.append(newLine)
        }
        text = lines.joined(separator: "\n") + "\n"
        try text.write(to: installationYAMLURL, atomically: true, encoding: .utf8)
        guard configuredSyncDirPath() == target.path else {
          throw CocoaError(.fileWriteUnknown)
        }
      }
    } catch {
      return false
    }
    return triggerSync()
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

  private static let appearancePath = "app/CandidateAppearance.json"

  func exportBackup(to destinationZipURL: URL) -> Result<Int, Error> {
    writeBackup(to: destinationZipURL, safety: false)
  }

  private func writeBackup(to destinationZipURL: URL, safety: Bool) -> Result<Int, Error> {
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
      func collectFiles() throws {
        for name in Self.backupRimeFilenames {
          let src = rimeDir.appendingPathComponent(name)
          if try copyRegularFile(from: src, to: rimeStage.appendingPathComponent(name)) {
            count += 1
          }
        }
        if try copyRegularFile(from: settingsFile, to: appStage.appendingPathComponent("settings.json")) {
          count += 1
        }
        let hasFiles = count > 0
        let appearance = try Self.restoring.withLock { busy in
          guard !busy || safety else { throw CocoaError(.fileWriteNoPermission) }
          guard hasFiles || FileManager.default.fileExists(atPath: appearanceFile.path) else { throw CocoaError(.fileNoSuchFile) }
          return CandidateAppearance.load(in: home)
        }
        // Always include defaults so a new archive never reactivates dormant YAML.
        let data = try JSONEncoder().encode(appearance)
        try data.write(to: stage.appendingPathComponent(Self.appearancePath), options: .atomic)
        count += 1
      }
      if fm.fileExists(atPath: rimeDir.path) {
        try withRimeDirectoryLock { try collectFiles() }
      } else {
        try collectFiles()
      }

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

  static let backupPaths = Set(backupRimeFilenames.map { "rime/" + $0 } + ["app/settings.json", appearancePath, "rime/installation.yaml"])

  private func createSafetyBackup() -> Bool {
    let dir = settingsFile.deletingLastPathComponent().appendingPathComponent("Backups")
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      if !([settingsFile, appearanceFile] + Self.backupRimeFilenames.map { rimeDir.appendingPathComponent($0) }).contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { return true }
      let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
      _ = try writeBackup(to: dir.appendingPathComponent("before-\(stamp)-\(UUID().uuidString).zip"), safety: true).get()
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
    return (try? PinyinScheme.removingSelection(in: text)) ?? text
  }

  private func decodedBackupSettings(at url: URL) throws -> AppSettings {
    let data = try Data(contentsOf: url)
    guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          raw["dictationEnabled"] is Bool else { throw CocoaError(.fileReadCorruptFile) }
    return try JSONDecoder().decode(AppSettings.self, from: data)
  }

  private func backupAppearance(in unpack: URL) throws -> CandidateAppearance? {
    let file = unpack.appendingPathComponent(Self.appearancePath)
    if FileManager.default.fileExists(atPath: file.path) {
      guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16_384 else {
        throw CocoaError(.fileReadCorruptFile)
      }
      return try JSONDecoder().decode(CandidateAppearance.self, from: Data(contentsOf: file)).normalized
    }
    let legacy = unpack.appendingPathComponent("rime/squirrel.custom.yaml")
    guard FileManager.default.fileExists(atPath: legacy.path) else { return nil }
    return importedAppearance(from: try String(contentsOf: legacy, encoding: .utf8))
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
    if let appearance = try backupAppearance(in: unpack), appearance != CandidateAppearance.load(in: home) {
      details.append(L("将恢复候选栏和状态提示的外观设置", "Restore candidate bar and input status preferences"))
    }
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
      if next.usesLocalRecognition && next.polishMode != .raw && !next.isLocalPolish {
        next.polishMode = .raw
      }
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
          imported.dictationEnabled = false
          if imported.usesLocalRecognition && imported.polishMode != .raw && !imported.isLocalPolish {
            imported.polishMode = .raw
          }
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
        let appearance = try self.backupAppearance(in: unpack)
        guard !files.isEmpty || appearance != nil else { throw CocoaError(.fileReadCorruptFile) }
        try await self.commitWithSafetyBackup(files, appearance: appearance)
        let count = files.count + (fm.fileExists(atPath: unpack.appendingPathComponent(Self.appearancePath).path) ? 1 : 0)
        return .success((count, files[self.settingsFile] != nil))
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
      func isEnabledSource(_ id: String) -> Bool {
        let filter: [String: Any] = [kTISPropertyInputSourceID as String: id]
        guard let list = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else {
          return false
        }
        return list.contains { src in
          guard let enPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled) else {
            return false
          }
          return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(enPtr).takeUnretainedValue())
        }
      }
      return Self.installState(isEnabledSource)
    }
  }

  static func installState(_ enabled: (String) -> Bool) -> IMKInstallState {
    enabled(imkBundleID) && (enabled(imkHansID) || enabled(imkHantID)) ? .ready : .installedDisabled
  }

  // HIToolbox may acknowledge registration before the parent appears in its catalog.
  // A second successful registration during that interval can create a duplicate entry.
  struct SourceRegistration {
    private var requested = false

    mutating func attempt(allowed: Bool, known: Bool, register: () -> Bool) {
      guard allowed, !known, !requested else { return }
      requested = register()
    }
  }

  static func installBundle(_ extracted: URL, at target: URL, stopRunning: () -> Bool) throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: target.path) else {
      try fm.moveItem(at: extracted, to: target)
      return
    }
    guard stopRunning() else { throw POSIXError(.EBUSY) }
    _ = try fm.replaceItemAt(target, withItemAt: extracted)
  }

  private static func stopForInstallation(at target: URL) -> Bool {
    let expected = target.standardizedFileURL.path
    func matching() -> [NSRunningApplication] {
      runOnMainSync {
        NSRunningApplication.runningApplications(withBundleIdentifier: imkBundleID)
          .filter { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == expected }
      }
    }
    let running = matching()
    if running.isEmpty { return true }
    runOnMainSync { for app in running { _ = app.terminate() } }
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    while ProcessInfo.processInfo.systemUptime < deadline {
      if matching().isEmpty { return true }
      Thread.sleep(forTimeInterval: 0.1)
    }
    return matching().isEmpty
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

  /// Installs embedded `Momonga.app` (if missing or corrupt) into `~/Library/Input Methods/Momonga.app`
  /// via atomic swap from outside `Input Methods/`, registers with LaunchServices & Carbon TIS only
  /// when needed, clears the IME crash-loop guard, and enables & selects `Momonga.Hans` with async retry.
  func installAndEnableEmbeddedIMK() -> Result<IMKInstallState, Error> {
    let fm = FileManager.default
    let inputMethodsDir = home.appendingPathComponent("Library/Input Methods", isDirectory: true)
    let appSupportDir = home.appendingPathComponent("Library/Application Support/Momonga", isDirectory: true)

    do {
      try fm.createDirectory(at: inputMethodsDir, withIntermediateDirectories: true)

      let exists = fm.fileExists(atPath: imeAppURL.path)
      let needsInstall: Bool
      if !exists {
        needsInstall = true
      } else if !fm.isExecutableFile(atPath: imeBinPath) {
        needsInstall = true
      } else if (try? ReleaseVerifier.verify(imeAppURL, ime: true, allowDevelopment: true, assess: false)) == nil,
                (try? ReleaseVerifier.verify(Bundle.main.bundleURL, ime: false, allowDevelopment: true, assess: false)) != nil {
        needsInstall = true
      } else {
        needsInstall = false
      }

      var didInstallBundle = false
      if needsInstall {
        try fm.createDirectory(at: appSupportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stage = appSupportDir.appendingPathComponent(".install-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let extractedApp = try TrustedUpdate.extractEmbeddedIME(to: stage)
        try Self.installBundle(extractedApp, at: imeAppURL) {
          Self.stopForInstallation(at: imeAppURL)
        }
        didInstallBundle = true
      } else if exists {
        let bundleMode = ((try? fm.attributesOfItem(atPath: imeAppURL.path))?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        let binMode = ((try? fm.attributesOfItem(atPath: imeBinPath))?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        if (bundleMode & 0o055) != 0o055 || (binMode & 0o055) != 0o055 {
          try ReleaseVerifier.normalizeBundlePermissions(imeAppURL)
        }
      }

      func sourceForOnMain(_ id: String) -> TISInputSource? {
        let q: [String: Any] = [kTISPropertyInputSourceID as String: id]
        let matches = TISCreateInputSourceList(q as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource]
        return matches?.first(where: isEnabledOnMain) ?? matches?.first
      }

      func isEnabledOnMain(_ src: TISInputSource) -> Bool {
        guard let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue())
      }

      let hasRegisteredSource: Bool = Self.runOnMainSync {
        sourceForOnMain(Self.imkBundleID) != nil
          && (sourceForOnMain(Self.imkHansID) != nil || sourceForOnMain(Self.imkHantID) != nil)
      }

      // Register with LaunchServices only when freshly installed/updated or missing from TIS.
      // Never invoke `lsregister -u` on the live Momonga input method bundle ID.
      if didInstallBundle || !hasRegisteredSource {
        let lsreg = Process()
        lsreg.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
        lsreg.arguments = ["-f", imeAppURL.path]
        lsreg.standardOutput = FileHandle.nullDevice
        lsreg.standardError = FileHandle.nullDevice
        try lsreg.run()
        lsreg.waitUntilExit()
        guard lsreg.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
      }

      // Clear any stale IME crash-loop marker before enabling/selecting so MomongaIME starts cleanly.
      Self.clearIMELaunchGuard()

      let dirURL = URL(fileURLWithPath: imeAppURL.path, isDirectory: true)
      var registration = SourceRegistration()
      func attemptEnableAndSelect(allowRegister: Bool) -> Bool {
        Self.runOnMainSync {
          // Only call TISRegisterInputSource when parent bundle is not yet discovered in TIS;
          // calling it when parent is already discovered creates duplicate menu icons on macOS 27.
          registration.attempt(allowed: allowRegister, known: sourceForOnMain(Self.imkBundleID) != nil) {
            TISRegisterInputSource(dirURL as CFURL) == noErr
          }
          guard let bundleSrc = sourceForOnMain(Self.imkBundleID) else {
            return false
          }
          if !isEnabledOnMain(bundleSrc) {
            guard TISEnableInputSource(bundleSrc) == noErr, isEnabledOnMain(bundleSrc) else { return false }
          }
          let hans = sourceForOnMain(Self.imkHansID)
          let hant = sourceForOnMain(Self.imkHantID)
          if let hant, isEnabledOnMain(hant), hans.map({ !isEnabledOnMain($0) }) ?? true {
            return TISSelectInputSource(hant) == noErr
          } else if let hans {
            _ = TISEnableInputSource(hans)
            return TISSelectInputSource(hans) == noErr
          }
          return false
        }
      }

      var readyAndSelected = attemptEnableAndSelect(allowRegister: didInstallBundle || !hasRegisteredSource)
      // macOS HIToolbox populates TIS catalogs and enabled sources asynchronously after
      // lsregister / TISRegisterInputSource; retry with a bounded poll (~2.4s) off main thread.
      if !readyAndSelected && !Thread.isMainThread {
        for attempt in 0..<16 {
          Thread.sleep(forTimeInterval: 0.15)
          readyAndSelected = attemptEnableAndSelect(allowRegister: attempt == 4)
          if readyAndSelected { break }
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
    if let imePIDProvider { return imePIDProvider() }
    let expectedPath = imeAppURL.standardizedFileURL.path
    return NSRunningApplication
      .runningApplications(withBundleIdentifier: Self.imkBundleID)
      .first(where: { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == expectedPath })?
      .processIdentifier
  }

  // MARK: - Line-preserving YAML patch helpers

  private func yamlDoubleQuoted(_ value: String) -> String {
    let escaped = value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\n", with: "\\n")
      .replacingOccurrences(of: "\r", with: "\\r")
      .replacingOccurrences(of: "\t", with: "\\t")
    return "\"\(escaped)\""
  }

  private func unquoteYAMLScalar(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && trimmed.count >= 2 {
      return String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
    }
    if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count >= 2 {
      let inner = trimmed.dropFirst().dropLast()
      var out = ""
      out.reserveCapacity(inner.count)
      var idx = inner.startIndex
      while idx < inner.endIndex {
        let ch = inner[idx]
        if ch == "\\" {
          let next = inner.index(after: idx)
          if next < inner.endIndex {
            let esc = inner[next]
            switch esc {
            case "\\": out.append("\\")
            case "\"": out.append("\"")
            case "n": out.append("\n")
            case "r": out.append("\r")
            case "t": out.append("\t")
            case "/": out.append("/")
            default:
              out.append("\\")
              out.append(esc)
            }
            idx = inner.index(after: next)
            continue
          }
        }
        out.append(ch)
        idx = inner.index(after: idx)
      }
      return out
    }
    return trimmed
  }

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

  private func isEmptyPatchHeaderLine(_ line: String) -> Bool {
    guard line.hasPrefix("patch:") else { return false }
    let rest = stripYAMLInlineComment(String(line.dropFirst("patch:".count)))
    return rest == "{}"
  }

  /// Detects existing child indentation under `patch:` (e.g. 2 or 4 spaces), defaulting to 2 spaces.
  private func patchChildIndent(in lines: [String]) -> String {
    guard let patchIdx = lines.firstIndex(where: { isPatchHeaderLine($0) }) else { return "  " }
    for idx in lines.indices.dropFirst(patchIdx + 1) {
      let line = lines[idx]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      let spaces = line.prefix { $0 == " " }.count
      if spaces == 0 { break }
      return String(repeating: " ", count: spaces)
    }
    return "  "
  }

  private func patchBlockRange(in lines: [String]) -> Range<Int>? {
    guard let patchIdx = lines.firstIndex(where: { isPatchHeaderLine($0) }) else { return nil }
    var end = patchIdx + 1
    while end < lines.count {
      let line = lines[end]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !line.hasPrefix(" ") && !line.hasPrefix("\t") {
        break
      }
      end += 1
    }
    return (patchIdx + 1)..<end
  }

  // Rime accepts slash paths and nested patch maps, including additive maps.
  // Never interpret a field inside a preset or an unrelated map as active.
  private struct PatchKeys {
    static let maps: Set<String> = ["style", "style/+", "menu", "menu/+", "status_icon", "status_icon/+"]
    private var section: String?
    private var childIndent: Int?

    mutating func resolve(_ raw: String, value: Substring) -> String {
      if raw.hasPrefix("app_options/") { section = nil; return raw }
      let indent = raw.prefix(while: { $0 == " " }).count
      let name = raw.dropFirst(indent)
      if name.isEmpty || name.first == "#" { return raw }
      if indent > 0 && section == nil { return raw }
      let key = name.trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
      if indent == 0 {
        section = nil
        childIndent = nil
        if Self.maps.contains(key) {
          let tail = value.drop(while: { $0.isWhitespace })
          if tail.isEmpty || tail.first == "#" { section = String(key.prefix { $0 != "/" }) }
          return key
        }
        if key.hasPrefix("style/") || key == "menu/page_size" ||
            key == "status_icon/show" || key == "show_notifications_when" { return key }
      } else if let section {
        if childIndent == nil { childIndent = indent }
        if indent == childIndent { return section + "/" + key }
      }
      return raw
    }
  }

  private func asciiApps(in text: String) -> [String] {
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    guard let range = patchBlockRange(in: lines) else { return [] }
    let indent = patchChildIndent(in: lines)
    var apps = Set<String>()
    for line in lines[range] where line.hasPrefix(indent) {
      let raw = line.dropFirst(indent.count)
      guard raw.first != " ", let colon = raw.firstIndex(of: ":"),
            let (id, enabled) = asciiMode(String(raw[..<colon]), raw[raw.index(after: colon)...]) else { continue }
      if enabled { apps.insert(id) } else { apps.remove(id) }
    }
    return apps.sorted()
  }

  private func yamlValues(in text: String) -> [String: String] {
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    let range = patchBlockRange(in: lines)
    let indent = range == nil ? " " : patchChildIndent(in: lines)
    var values = [String: String]()
    var paths = PatchKeys()
    for index in range ?? lines.indices {
      let line = lines[index]
      guard line.hasPrefix(indent), let colon = line.firstIndex(of: ":") else { continue }
      let key = String(line[..<colon].dropFirst(indent.count))
      // Patch assignments use last-write wins. A plain schema uses the first nested match.
      let name = range == nil ? String(key.drop(while: { $0.isWhitespace }))
        : paths.resolve(key, value: line[line.index(after: colon)...])
      if name.isEmpty || name.first == " " || name.first == "#" { continue }
      if range == nil && values[name] != nil { continue }
      values[name] = stripYAMLInlineComment(String(line[line.index(after: colon)...]))
    }
    return values
  }

  // Apply a transaction in one pass, preserving the first occurrence of a key and
  // the insertion order produced by prepending each missing key to the map.
  private func applying(_ changes: [(String, String?)], to text: String, asciiApps: [String]? = nil) throws -> String {
    let edits = Dictionary(uniqueKeysWithValues: changes)
    let editsMenu = edits.keys.contains("menu/page_size")
    let newline = (editsMenu || asciiApps != nil) && text.contains("\r\n") ? "\r\n" : "\n"
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    // Appending a second patch key can silently shadow the user's entire map.
    let headers = lines.filter { $0.hasPrefix("patch:") || $0.hasPrefix("\"patch\":") || $0.hasPrefix("'patch':") }
    guard headers.count <= 1, headers.allSatisfy({ isPatchHeaderLine($0) || isEmptyPatchHeaderLine($0) }) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    if let empty = lines.firstIndex(where: isEmptyPatchHeaderLine) {
      let suffix = lines[empty].drop(while: { $0 != "#" })
      lines[empty] = suffix.isEmpty ? "patch:" : "patch: " + suffix
    }
    if !lines.contains(where: isPatchHeaderLine) { lines.insert("patch:", at: 0) }
    guard let range = patchBlockRange(in: lines) else { return text }
    let indent = patchChildIndent(in: lines)
    let apps = Set((asciiApps ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    var missing = apps
    var seen = Set<String>()
    var paths = PatchKeys()
    var groups = Set<String>()
    var updated = try lines[range].compactMap { line -> String? in
      guard line.hasPrefix(indent), let colon = line.firstIndex(of: ":") else { return line }
      let key = paths.resolve(String(line[..<colon].dropFirst(indent.count)), value: line[line.index(after: colon)...])
      if editsMenu && (key == "menu" || key == "menu/+") {
        let value = stripYAMLInlineComment(String(line[line.index(after: colon)...]))
        guard value.isEmpty || value == "{}" else { throw CocoaError(.fileReadCorruptFile) }
        groups.insert(line)
      }
      if asciiApps != nil, key.first != " ", let (app, enabled) = asciiMode(key, line[line.index(after: colon)...]) {
        if missing.remove(app) != nil { return "\(indent)app_options/\(app)/ascii_mode: true" }
        return enabled || apps.contains(app) ? nil : line
      }
      guard let value = edits[key] else { return line }
      guard seen.insert(key).inserted, let value else { return nil }
      return "\(line[..<colon]): \(value)"
    }
    let added = changes.reversed().compactMap { key, value -> String? in
      guard !seen.contains(key), let value else { return nil }
      return "\(indent)\(key): \(value)"
    }
    let rules = missing.sorted().map { "\(indent)app_options/\($0)/ascii_mode: true" }
    // A "menu:" map replaces earlier "menu/..." patches. Add missing paths
    // after the last parent map and keep an emptied map from becoming null.
    var insertion = 0
    if !groups.isEmpty {
      for header in updated.indices where groups.contains(updated[header]) {
        insertion = insertionIndex(in: updated, after: header, indent: indent.count)
        if insertion == header + 1, let colon = updated[header].firstIndex(of: ":") {
          let end = updated[header].index(after: colon)
          if stripYAMLInlineComment(String(updated[header][end...])).isEmpty {
            updated[header].insert(contentsOf: " {}", at: end)
          }
        }
      }
    }
    updated.insert(contentsOf: added + rules, at: insertion)
    if !updated.contains(where: { !stripYAMLInlineComment($0).isEmpty }) {
      // Removing the last app rule must leave a valid Rime patch map.
      let header = range.lowerBound - 1
      let end = lines[header].index(lines[header].startIndex, offsetBy: "patch:".count)
      lines[header].insert(contentsOf: " {}", at: end)
    }
    lines.replaceSubrange(range, with: updated)
    return lines.joined(separator: newline)
  }

  /// Keep trailing blank lines, comments and the next top-level map in place.
  private func insertionIndex(in lines: [String], after header: Int, indent: Int = 0) -> Int {
    var position = header + 1
    for i in lines.indices.dropFirst(position) {
      let line = lines[i]
      let text = line.trimmingCharacters(in: .whitespaces)
      if text.isEmpty || text.hasPrefix("#") { continue }
      if line.prefix(while: { $0.isWhitespace }).count <= indent { break }
      position = i + 1
    }
    return position
  }

  private func asciiMode(_ key: String, _ value: Substring) -> (String, Bool)? {
    let name = key.trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
    let prefix = "app_options/", suffix = "/ascii_mode"
    guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
    let id = name.dropFirst(prefix.count).dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
    guard !id.isEmpty, !id.contains("/"),
          let enabled = Bool(unquoteYAMLScalar(stripYAMLInlineComment(String(value))).lowercased()) else { return nil }
    return (id, enabled)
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

  private func pagingLines(for preset: RimePagingKeyPreset, itemIndent: String) -> [String] {
    switch preset {
    case .arrows:
      return [
        "\(itemIndent)- {when: has_menu, accept: Down, send: Page_Down}",
        "\(itemIndent)- {when: has_menu, accept: Up, send: Page_Up}",
      ]
    case .commaPeriod:
      return [
        "\(itemIndent)- {when: has_menu, accept: period, send: Page_Down}",
        "\(itemIndent)- {when: has_menu, accept: comma, send: Page_Up}",
      ]
    case .brackets:
      return [
        "\(itemIndent)- {when: has_menu, accept: bracketright, send: Page_Down}",
        "\(itemIndent)- {when: has_menu, accept: bracketleft, send: Page_Up}",
      ]
    case .tab:
      return [
        "\(itemIndent)- {when: has_menu, accept: Tab, send: Page_Down}",
        "\(itemIndent)- {when: has_menu, accept: Shift+Tab, send: Page_Up}",
      ]
    case .minusEqualOnly:
      return []
    }
  }

  private func syncPagingBindings(in text: String, preset: RimePagingKeyPreset) -> String {
    let hadTrailingNewline = text.hasSuffix("\n")
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if hadTrailingNewline, lines.last == "" { lines.removeLast() }

    if let headerIdx = lines.firstIndex(where: {
      let t = $0.trimmingCharacters(in: .whitespaces)
      return t == "key_binder/bindings/+:" || (t.hasPrefix("key_binder/bindings/+:") && stripYAMLInlineComment(String(t.dropFirst("key_binder/bindings/+:".count))).isEmpty)
    }) {
      let headerPrefix = String(lines[headerIdx].prefix { $0 == " " || $0 == "\t" })
      let headerIndent = headerPrefix.count
      var endIdx = headerIdx + 1
      var preserved: [String] = []
      var detectedItemIndent: String?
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
          if detectedItemIndent == nil && t.hasPrefix("-") {
            detectedItemIndent = String(l.prefix { $0 == " " || $0 == "\t" })
          }
          if !isManagedPagingLine(l) {
            preserved.append(l)
          }
          endIdx += 1
        } else {
          break
        }
      }
      let itemIndent = detectedItemIndent ?? (headerPrefix + "  ")
      let newItems = pagingLines(for: preset, itemIndent: itemIndent)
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
    } else if preset != .minusEqualOnly {
      if let empty = lines.firstIndex(where: { isEmptyPatchHeaderLine($0) }) {
        lines[empty] = "patch:"
      }
      if lines.firstIndex(where: { isPatchHeaderLine($0) }) == nil {
        lines.insert("patch:", at: 0)
      }
      let indent = patchChildIndent(in: lines)
      let newItems = pagingLines(for: preset, itemIndent: indent + "  ")
      if let patchIdx = lines.firstIndex(where: { isPatchHeaderLine($0) }) {
        lines.insert(contentsOf: ["\(indent)key_binder/bindings/+:"] + newItems, at: insertionIndex(in: lines, after: patchIdx))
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
