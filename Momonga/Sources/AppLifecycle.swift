import Foundation

/// What the settings window shows about the app's own lifecycle: the result of the last
/// update and why 小飞鼠 is or is not running in the background. Views observe this object
/// and never touch the underlying system state.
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
    if loginItem == .needsApproval {
      return L("听写开启时，小飞鼠在后台等待快捷键，菜单栏显示图标。登录时启动还需在系统“登录项”中允许。",
               "While dictation is on, Momonga waits in the background for the shortcut, with an icon in the menu bar. Allow it in Login Items to open it at login.")
    }
    return L("听写开启时，小飞鼠随登录启动，在后台等待快捷键，菜单栏显示图标。",
             "While dictation is on, Momonga opens at login and waits in the background for the shortcut, with an icon in the menu bar.")
  }
}
