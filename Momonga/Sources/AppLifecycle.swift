import AppKit
import Foundation

/// Quitting on purpose. macOS doesn't quit while a sheet or modal window is open that keeps it
/// from terminating (`preventsApplicationTerminationWhenModal`, on by default): `NSApp.terminate`
/// just returns and ⌘Q does nothing. The uninstall confirmation is such a sheet, still open when
/// the uninstall ends, so that is lifted first.
enum AppQuit {
  @MainActor static func now(_ windows: [NSWindow]? = nil, terminate: @MainActor () -> Void = { NSApp.terminate(nil) }) {
    for window in windows ?? NSApp.windows { window.preventsApplicationTerminationWhenModal = false }
    terminate()
  }
}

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

  /// Read again whenever the app becomes active, since the user may have changed it. The guide
  /// and the 输入 page show its `description` once 小飞鼠 is enabled.
  @Published private(set) var switchShortcut = SwitchShortcut.current()

  func refreshSwitchShortcut(_ read: () -> SwitchShortcut = SwitchShortcut.current) {
    let value = read()
    if value != switchShortcut { switchShortcut = value }
  }

  /// Set by the app delegate. Quits 小飞鼠 and opens it again. Returns only if that fails.
  var reopen: () async -> Void = {}

  // MARK: Uninstall

  @Published private(set) var uninstalling = false
  /// Set by the app delegate at launch.
  var uninstaller: Uninstaller?
  /// Set by the app delegate. Stops dictation and background work, or says why it cannot yet.
  var prepareUninstall: () -> String? = { nil }
  /// Set by the app delegate. Shows what is left, if anything, then quits.
  var finishUninstall: (Uninstaller.Report) -> Void = { _ in }

  /// Set once the uninstall has run; the confirmation sheet closes on it (`UninstallConfirmation`).
  @Published private(set) var uninstallFinished = false
  /// The app's windows, for the sheet the closing alert waits for. Tests replace it.
  var windows: () -> [NSWindow] = { NSApp?.windows ?? [] }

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
      // V2.1-PAL-40: the closing alert waits until AppKit has ended the confirmation sheet. Ending
      // it from AppKit doesn't hold: SwiftUI, still presenting it, puts it back (builds 52 and 53).
      // So SwiftUI closes it, and AppKit's end comes after its closing animation, some 260 ms after
      // SwiftUI's own onDismiss.
      let parent = windows().first { $0.attachedSheet != nil }
      let ended = parent.map { NotificationCenter.default.notifications(named: NSWindow.didEndSheetNotification, object: $0) }
      uninstallFinished = true
      if let ended, parent?.attachedSheet != nil {
        for await _ in ended { break }
      }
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
