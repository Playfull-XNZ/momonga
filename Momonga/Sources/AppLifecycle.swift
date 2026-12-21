import Foundation

/// What the settings window shows about the app's own lifecycle: the result of the last
/// update, why 小飞鼠 is or is not running in the background, how this Mac switches input
/// methods, and uninstalling. Views observe this object and never touch system state.
@MainActor final class AppLifecycle: ObservableObject {
  static let shared = AppLifecycle()

  /// Shown once after an update or a rollback. Cleared when the window closes or the
  /// user checks for updates again.
  @Published private(set) var updateOutcome: AppUpdate.Outcome?
  @Published private(set) var dictationEnabled = false
  /// nil until the login item has been read once.
  @Published private(set) var loginItem: LoginItem.Status?

  /// One line that explains background running, for the window and the guide.
  var residencyReason: String { Residency.reason(dictation: dictationEnabled, loginItem: loginItem) }

  func show(_ outcome: AppUpdate.Outcome) { updateOutcome = outcome }
  func dismissUpdateOutcome() { updateOutcome = nil }
  func dictationChanged(_ enabled: Bool) { dictationEnabled = enabled }
  func loginItemChanged(_ status: LoginItem.Status) { loginItem = status }

  // MARK: Switching input methods

  /// Read again whenever the app becomes active, since the user may have changed it.
  @Published private(set) var switchShortcut = SwitchShortcut.current()
  /// Keeps when the app's own request last enabled 小飞鼠: this Mac's own defaults. Tests and
  /// renders replace both, since a test binary's defaults land in the real home folder.
  var defaults = UserDefaults.standard
  var loginSession = LoginSession.current
  /// nil if the app never enabled 小飞鼠, for example on a Mac updated from an earlier version.
  var inputMethodEnabledAt: Date? { defaults.object(forKey: Self.enabledKey) as? Date }
  /// One line that teaches the shortcut this Mac really uses, or the input menu. Until the next
  /// login after the app enabled 小飞鼠 on macOS 27, it says that a restart adds 小飞鼠 there.
  var switchShortcutDescription: String {
    loginSession.needsRestart(enabledAt: inputMethodEnabledAt) ? switchShortcut.restartDescription : switchShortcut.description
  }

  static let enabledKey = "inputMethodEnabledAt"

  func refreshSwitchShortcut(_ read: () -> SwitchShortcut = SwitchShortcut.current) {
    let value = read()
    if value != switchShortcut { switchShortcut = value }
  }

  /// Called when a request from the guide or the 输入 page has just made 小飞鼠 enabled.
  func inputMethodEnabled(at time: Date = Date()) {
    objectWillChange.send()
    defaults.set(time, forKey: Self.enabledKey)
  }

  // MARK: Uninstall

  @Published private(set) var uninstalling = false
  /// Set by the app delegate at launch.
  var uninstaller: Uninstaller?
  /// Set by the app delegate. Stops dictation and background work, or says why it cannot yet.
  var prepareUninstall: () -> String? = { nil }
  /// Set by the app delegate. Shows what is left, if anything, then quits.
  var finishUninstall: (Uninstaller.Report) -> Void = { _ in }

  /// Whether Squirrel may still use ~/Library/Rime, so the UI can word the choice.
  var rimeIsShared: Bool { uninstaller?.squirrelInstalled ?? false }

  /// Remove everything 小飞鼠 installed, move it to the Trash and quit. `rime` decides what
  /// happens to ~/Library/Rime. Returns a line saying why it cannot start now, if so.
  @discardableResult
  func uninstall(rime: Uninstaller.Rime = .ownFiles) -> String? {
    guard !uninstalling, let uninstaller else { return nil }
    if let reason = prepareUninstall() { return reason }
    uninstalling = true
    Task {
      let report = await Task.detached(priority: .userInitiated) { uninstaller.run(rime: rime) }.value
      finishUninstall(report)
    }
    return nil
  }
}

/// When 小飞鼠 keeps running without a window. Typing never needs the app, because the
/// input method runs by itself. Dictation keeps it in the background, with a menu bar icon
/// so that this is visible. With dictation off it quits once its windows are closed and
/// work that would be lost has finished: a download, an update that has not committed yet
/// or an input method repair.
struct Residency: Equatable {
  enum Next: Equatable { case stay, wait, quit }

  var dictation: Bool
  var windowOpen: Bool
  var unfinishedWork: Bool

  var next: Next {
    if dictation || windowOpen { return .stay }
    return unfinishedWork ? .wait : .quit
  }

  static func showsMenuBarIcon(dictation: Bool) -> Bool { dictation }

  static func reason(dictation: Bool, loginItem: LoginItem.Status?) -> String {
    guard dictation else {
      return L("听写关闭时，关闭窗口即退出小飞鼠，进行中的下载会先完成。打字不受影响。",
               "While dictation is off, closing this window quits Momonga once any download finishes. Typing still works.")
    }
    switch loginItem {
    case .needsApproval:
      return L("听写开启时，小飞鼠在后台等待快捷键，菜单栏显示图标。登录时启动还需在系统“登录项”中允许。",
               "While dictation is on, Momonga waits in the background for the shortcut, with an icon in the menu bar. Allow it in Login Items to open it at login.")
    case .off:
      // Removed in System Settings, or a copy that cannot be a login item.
      return L("听写开启时，小飞鼠在后台等待快捷键，菜单栏显示图标。",
               "While dictation is on, Momonga waits in the background for the shortcut, with an icon in the menu bar.")
    case .on, nil: break
    }
    return L("听写开启时，小飞鼠随登录启动，在后台等待快捷键，菜单栏显示图标。",
             "While dictation is on, Momonga opens at login and waits in the background for the shortcut, with an icon in the menu bar.")
  }
}
