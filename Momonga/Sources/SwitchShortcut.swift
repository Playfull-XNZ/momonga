import Foundation

/// How this Mac switches input methods, read from the user's own settings, so hints teach
/// the shortcut that really works. When no shortcut is on, the hint points to the input
/// menu in the menu bar, which always works.
struct SwitchShortcut: Equatable, Sendable {
  /// "Select the previous input source", then "Select next source in Input menu", as shown
  /// in menus, for example "⌃Space". Disabled or unreadable shortcuts are left out.
  var keys: [String]
  /// The 🌐 key is set to change the input source.
  var globe: Bool

  /// One line for the guide and the input page.
  var description: String {
    guard !ways.isEmpty else {
      return L("点菜单栏里的输入法图标即可切换输入法。", "Use the input menu in the menu bar to switch input methods.")
    }
    return L("按 \(ways.joined(separator: " 或 ")) 切换输入法。", "Press \(ways.joined(separator: " or ")) to switch input methods.")
  }

  /// The line in place of `description` while 小飞鼠 waits for the next login to show up in
  /// the input menu and in switching. See `LoginSession`. It always follows 小飞鼠已启用, so it
  /// doesn't name 小飞鼠 again.
  var restartDescription: String {
    guard !ways.isEmpty else {
      return L("重启 Mac 后会出现在菜单栏的输入法菜单里。", "Restart your Mac to see it in the input menu in the menu bar.")
    }
    return L("重启 Mac 后会出现在菜单栏和 \(ways.joined(separator: " 或 ")) 切换里。",
             "Restart your Mac to see it in the menu bar and in \(ways.joined(separator: " or ")) switching.")
  }

  /// The first shortcut, then 🌐.
  private var ways: [String] {
    var ways = Array(keys.prefix(1))
    if globe { ways.append("🌐") }
    return ways
  }

  init(keys: [String], globe: Bool) {
    self.keys = keys
    self.globe = globe
  }

  /// `hotKeys` is AppleSymbolicHotKeys in com.apple.symbolichotkeys and `fnUsage` is
  /// AppleFnUsageType in com.apple.HIToolbox. A shortcut missing from the table has its
  /// macOS default. 🌐 counts only when it is explicitly set to change the input source.
  init(hotKeys: [String: Any]?, fnUsage: Int?) {
    keys = [("60", Self.previousDefault), ("61", Self.nextDefault)].compactMap { id, fallback in
      Self.shortcut(hotKeys?[id], default: fallback)
    }
    globe = fnUsage == 1
  }

  static func current() -> SwitchShortcut {
    let hotKeys = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString)
    let fn = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString)
    return SwitchShortcut(hotKeys: hotKeys as? [String: Any], fnUsage: (fn as? NSNumber)?.intValue)
  }

  // Character, virtual key code and Cocoa modifier flags: ⌃Space and ⌃⌥Space.
  static let previousDefault = [32, 49, 262_144]
  static let nextDefault = [32, 49, 786_432]

  static func shortcut(_ entry: Any?, default fallback: [Int]) -> String? {
    guard let entry else { return render(fallback) }
    guard let table = entry as? [String: Any] else { return nil }
    if let enabled = table["enabled"] as? NSNumber, !enabled.boolValue { return nil }
    guard let value = table["value"] as? [String: Any] else { return render(fallback) }
    guard (value["type"] as? String ?? "standard") == "standard",
          let parameters = value["parameters"] as? [NSNumber] else { return nil }
    return render(parameters.map(\.intValue))
  }

  /// Modifiers in the order macOS menus use, then the key.
  static func render(_ parameters: [Int]) -> String? {
    guard parameters.count >= 3, let key = keyName(character: parameters[0], code: parameters[1]) else { return nil }
    let flags = parameters[2]
    let modifiers = [(1 << 23, "fn"), (1 << 18, "⌃"), (1 << 19, "⌥"), (1 << 17, "⇧"), (1 << 20, "⌘")]
      .filter { flags & $0.0 != 0 }.map(\.1).joined()
    return modifiers + key
  }

  private static func keyName(character: Int, code: Int) -> String? {
    let named: [Int: String] = [
      49: L("空格", "Space"), 36: "↩", 48: "⇥", 51: "⌫", 53: "⎋", 117: "⌦",
      123: "←", 124: "→", 125: "↓", 126: "↑",
      122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
      98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]
    if let name = named[code] { return name }
    guard (33...126).contains(character), let scalar = Unicode.Scalar(character) else { return nil }
    return String(Character(scalar)).uppercased()
  }
}

/// macOS 27 adds an input source to the input menu and to switching only when a login session
/// starts. One first enabled during the session types normally but stays out of both until the
/// user logs in again, and restarting the system's agents doesn't help.
struct LoginSession {
  /// When this user logged in. nil when there is no record of it.
  var start: Date?
  var system: OperatingSystemVersion

  /// A login session outlives the app, so it is read once.
  static let current = LoginSession(start: consoleLogin(), system: ProcessInfo.processInfo.operatingSystemVersion)

  /// Whether hints should say that 小飞鼠 appears after a restart. `enabledAt` is when the app's
  /// own request last enabled it: nil if it never did, as after an update, or when 小飞鼠 was
  /// already on. Without a known start the usual hint stays.
  func needsRestart(enabledAt: Date?) -> Bool {
    guard system.majorVersion >= 27, let enabledAt, let start else { return false }
    return enabledAt > start
  }

  /// When `user` last logged in at the console, from the system's login records that `who`
  /// reads. loginwindow writes the record at login, so the newest one is this session's.
  static func consoleLogin(user: String = NSUserName()) -> Date? {
    func text<Field>(_ field: Field) -> String {
      withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    setutxent()
    defer { endutxent() }
    var latest: Date?
    while let record = getutxent()?.pointee {
      guard Int32(record.ut_type) == USER_PROCESS, text(record.ut_line) == "console", text(record.ut_user) == user else { continue }
      let time = Date(timeIntervalSince1970: TimeInterval(record.ut_tv.tv_sec) + TimeInterval(record.ut_tv.tv_usec) / 1_000_000)
      latest = max(latest ?? time, time)
    }
    return latest
  }
}
