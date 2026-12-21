import Foundation

/// What the settings window shows about the app's own lifecycle: the result of the last
/// update, the login item, how this Mac switches input methods, and uninstalling. Views
/// observe this object and never touch system state.
@MainActor final class AppLifecycle: ObservableObject {
  static let shared = AppLifecycle()

  /// Shown once after an update or a rollback. Cleared when the window closes or the
  /// user checks for updates again.
  @Published private(set) var updateOutcome: AppUpdate.Outcome?
  /// nil until the login item has been read once.
  @Published private(set) var loginItem: LoginItem.Status?

  func show(_ outcome: AppUpdate.Outcome) { updateOutcome = outcome }
  func dismissUpdateOutcome() { updateOutcome = nil }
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
/// input method runs by itself. Dictation keeps it in the background, waiting for the
/// shortcut. With dictation off it quits once its windows are closed and work that would be
/// lost has finished: a download, an update that has not committed yet or an input method
/// repair.
struct Residency: Equatable {
  enum Next: Equatable { case stay, wait, quit }

  var dictation: Bool
  var windowOpen: Bool
  var unfinishedWork: Bool

  var next: Next {
    if dictation || windowOpen { return .stay }
    return unfinishedWork ? .wait : .quit
  }
}
