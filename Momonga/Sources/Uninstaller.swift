import Darwin
import Foundation

/// Removes what 小飞鼠 put on this Mac, including what 1.3.8 to 1.4.1 left behind: the input
/// method and dictation palette bundles and their input sources, the login item and the old
/// LaunchAgent, Keychain items, preferences, caches and update leftovers. The app goes to the
/// Trash last. The iCloud sync folder stays, because other Macs may still use it.
/// ~/Library/Rime may be shared with Squirrel, so the caller decides what happens to it.
/// The system calls live in UninstallerLive.swift, which the isolated tests never compile.
struct Uninstaller: Sendable {
  enum Rime: Sendable, Equatable {
    /// Leave ~/Library/Rime as it is.
    case keep
    /// Remove only what is named after Momonga: its schema and dictionaries, its typing
    /// history, build output and state files. Shared settings and 万象 files stay.
    case ownFiles
    /// Move the whole folder to the Trash, including anything Squirrel keeps there.
    case everything
  }

  struct Report: Equatable, Sendable {
    /// One line per thing that is left, each saying what to do about it.
    var failures: [String] = []
    /// What macOS keeps by its own rules, not a failure of the uninstall (V2.1-PAL-22).
    var notes: [String] = []
    var trashedApp = false
  }

  struct System: Sendable {
    /// Switch away from Momonga's input sources and turn them off. True when none stays on.
    var leaveInputSources: @Sendable () -> Bool
    /// Whether a new process still sees 小飞鼠 and 小飞鼠听写 turned on; nil without an answer.
    var listedInputSources: @Sendable () -> (ime: Bool?, palette: Bool?)
    /// Quit the input method and the palette. True when neither still runs.
    var stopProcesses: @Sendable () -> Bool
    var loginItem: LoginItem.System
    /// Delete the Keychain items of `keychainService`. True when none is left.
    var deleteKeychainItems: @Sendable () -> Bool
    var removeDefaults: @Sendable ([String]) -> Void
    var trash: @Sendable (URL) throws -> Void
  }

  static let keychainService = "app.momonga.studio"
  static let domains = ["app.momonga.studio", "app.momonga.inputmethod.Momonga", "app.momonga.inputmethod.DictationPalette"]
  static let squirrelBundleID = "im.rime.inputmethod.Squirrel"

  let home: URL
  let app: URL
  let temporary: URL
  let system: System
  /// The library that holds the system's Input Methods folder: /Library, or a test folder.
  let systemLibrary: URL

  init(home: URL, app: URL, temporary: URL, system: System,
       systemLibrary: URL = URL(fileURLWithPath: "/Library", isDirectory: true)) {
    self.home = home
    self.app = app
    self.temporary = temporary
    self.system = system
    self.systemLibrary = systemLibrary
  }

  private var library: URL { home.appendingPathComponent("Library", isDirectory: true) }
  var rimeFolder: URL { library.appendingPathComponent("Rime", isDirectory: true) }

  /// Files and folders that only 小飞鼠 uses.
  var ownedItems: [URL] {
    var items = ["Input Methods/Momonga.app", "Input Methods/MomongaDictation.app", "Application Support/Momonga",
                 "HTTPStorages/app.momonga.studio", "HTTPStorages/app.momonga.studio.binarycookies",
                 "WebKit/app.momonga.studio", "Saved Application State/app.momonga.studio.savedState"]
      .map { library.appendingPathComponent($0) }
    items += Self.domains.map { library.appendingPathComponent("Caches/\($0)") }
    items += Self.children(of: library.appendingPathComponent("Application Support"), prefix: ".momonga-")
    items += Self.children(of: app.deletingLastPathComponent(), prefix: ".momonga-update-")
    items += Self.children(of: temporary, prefix: "momonga")
    return items
  }

  func rimeItems(_ choice: Rime) -> [URL] {
    switch choice {
    case .keep: return []
    case .everything: return [rimeFolder]
    case .ownFiles:
      // Momonga's filter stays while 万象's or the built-in pinyin's file, which stay, lists it.
      let listing = ["wanxiang.custom.yaml", "luna_pinyin_simp.custom.yaml"].contains {
        MomongaFilter.listed(in: (try? String(contentsOf: rimeFolder.appendingPathComponent($0), encoding: .utf8)) ?? "")
      }
      let filter = listing ? [] : [rimeFolder.appendingPathComponent(MomongaFilter.path)]
      return Self.children(of: rimeFolder, prefix: "momonga") + Self.children(of: rimeFolder, prefix: ".momonga")
        + Self.children(of: rimeFolder.appendingPathComponent("build"), prefix: "momonga") + filter
    }
  }

  /// Every step runs even when an earlier one fails. Input sources come first, so the
  /// system does not start the input method again while its files go.
  func run(rime: Rime) -> Report {
    var report = Report()
    func left(_ zh: String, _ en: String) { report.failures.append(L(zh, en)) }

    // This process's list of input sources is stale: on macOS 27 it goes on showing 小飞鼠 on
    // while it has left the input menu (test Mac, 2.0.28). A new process decides, at the end.
    _ = system.leaveInputSources()
    if !system.stopProcesses() {
      left("输入法仍在运行，注销并重新登录后会退出。", "The input method is still running. It quits when you log out and back in.")
    }
    let login = LoginItem(home: home, app: app, system: system.loginItem)
    login.removeLegacyAgent()
    do { try login.remove() } catch {
      left("没能移除登录项，请在“登录项”里删除小飞鼠。", "The login item could not be removed. Remove Momonga from Login Items.")
    }
    if !system.deleteKeychainItems() {
      left("钥匙串里还有小飞鼠的密钥，可在“钥匙串访问”里搜索 momonga 删除。",
           "Some Momonga keys remain. Search for “momonga” in Keychain Access to delete them.")
    }
    system.removeDefaults(Self.domains)
    var stuck: [String] = []
    for item in ownedItems + (rime == .everything ? [] : rimeItems(rime)) where Self.exists(item) {
      do { try FileManager.default.removeItem(at: item) } catch { stuck.append(display(item)) }
    }
    // The typing folder may hold files the person made, so it goes to the Trash, not away.
    if rime == .everything, Self.exists(rimeFolder) {
      do { try system.trash(rimeFolder) } catch { stuck.append(display(rimeFolder)) }
    }
    if !stuck.isEmpty {
      left("这些文件没能删除，可以手动移到废纸篓：\(stuck.joined(separator: "、"))",
           "These could not be deleted. Move them to the Trash yourself: \(stuck.joined(separator: ", "))")
    }
    // Asked with the app's own binary, so before it goes to the Trash (V2.1-PAL-29).
    let listed = system.listedInputSources()
    // Without an answer there is no note: this process's own view is the stale one (V2.1-PAL-33).
    if listed.ime == true { report.notes.append(Self.inputSourceNote) }
    if listed.palette == true { report.notes.append(Self.paletteSourceNote) }
    do {
      try system.trash(app)
      report.trashedApp = true
    } catch {
      left("小飞鼠没能移到废纸篓，请把它从“应用程序”拖到废纸篓。",
           "Momonga could not be moved to the Trash. Drag it from Applications to the Trash.")
    }
    return report
  }

  /// The alert after an uninstall, always shown: failures say what is left; a note alone is not
  /// presented as a failure; a clean uninstall says just that, with no text (V2.1-PAL-32).
  static func alert(_ report: Report) -> (title: String, text: String) {
    if !report.failures.isEmpty {
      return (L("小飞鼠已卸载，还有几项没能删除", "Momonga is uninstalled, but a few items are left"),
              (report.failures + report.notes).joined(separator: "\n"))
    }
    return (L("小飞鼠已卸载", "Momonga is uninstalled"), report.notes.joined(separator: "\n"))
  }

  /// Only when a new process still sees 小飞鼠 on; otherwise the alert says nothing more.
  static var inputSourceNote: String { L(
    "macOS 仍把小飞鼠列为输入法。可在“系统设置”>“键盘”>“文字输入”中点按“编辑…”将其移除。",
    "macOS still lists Momonga as an input method. Remove it in System Settings > Keyboard > Text Input by clicking Edit….") }

  /// 小飞鼠听写 is not in that list, so there is nothing to click; its files are gone.
  static var paletteSourceNote: String { L(
    "macOS 仍把小飞鼠听写列为输入法。它的文件已删除，不会再打开。",
    "macOS still lists “小飞鼠听写” as an input method. Its files are deleted, so it won’t open again.") }

  /// Whether Squirrel is installed, under any name, and may still use ~/Library/Rime.
  var squirrelInstalled: Bool { Self.installedSquirrel(home: home, systemLibrary: systemLibrary) != nil }

  /// The installed Squirrel, found by its bundle identifier whatever the app is called, in the
  /// user's or the system's Input Methods folder. Setup asks the same question with this check.
  static func installedSquirrel(home: URL, systemLibrary: URL) -> URL? {
    for library in [home.appendingPathComponent("Library", isDirectory: true), systemLibrary] {
      let folder = library.appendingPathComponent("Input Methods", isDirectory: true)
      let apps = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
      if let app = apps.first(where: {
        NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"] as? String
          == squirrelBundleID
      }) { return app }
    }
    return nil
  }

  private func display(_ url: URL) -> String {
    let path = url.path, root = home.path
    return path.hasPrefix(root + "/") ? "~" + path.dropFirst(root.count) : path
  }

  private static func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  private static func children(of folder: URL, prefix: String) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    return names.filter { $0.hasPrefix(prefix) }.sorted().map { folder.appendingPathComponent($0) }
  }
}
