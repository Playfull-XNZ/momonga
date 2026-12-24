import AppKit
import Carbon

/// Makes 小飞鼠 the current input source after the user enabled it, but never while they are in
/// another app. Selected by code while a text field elsewhere has the focus, macOS may not
/// connect 小飞鼠 to that field, and every key comes out as a plain letter until another app is
/// brought forward. With the guide or System Settings in front, the next field entered is fine.
@MainActor
final class InputMethodSelection {
  struct System {
    /// Bundle identifier of the app in front.
    var front: @MainActor () -> String?
    /// Identifier of the current input source.
    var current: @MainActor () -> String?
    /// Reports each app that comes to the front. Returns how to stop.
    var watch: @MainActor (_ activated: @escaping @MainActor (String?) -> Void) -> @MainActor () -> Void
    var select: @MainActor () -> Void
  }

  private let own: Set<String>
  private let system: System
  private var stop: (@MainActor () -> Void)?

  init(companion: String, system: System) {
    own = [companion, "com.apple.systempreferences"]
    self.system = system
  }

  /// Selects now, or as soon as 小飞鼠 or System Settings is in front again. A source chosen in
  /// the meantime is the user's own choice and stays.
  func request() {
    stop?()
    stop = nil
    let front = system.front()
    if let front, own.contains(front) { return system.select() }
    devLog("setup", "select: waiting, \(front ?? "no app") is in front")
    let before = system.current()
    stop = system.watch { [weak self] app in
      guard let self, stop != nil, let app, own.contains(app) else { return }
      stop?()
      stop = nil
      guard system.current() == before else { return devLog("setup", "select: another input source was chosen") }
      system.select()
    }
  }
}

extension InputMethodSelection.System {
  static func live(select: @escaping @MainActor () -> Void) -> Self {
    .init(
      front: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
      current: {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String
      },
      watch: { activated in
        let center = NSWorkspace.shared.notificationCenter
        let token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
          let app = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
          MainActor.assumeIsolated { activated(app) }
        }
        return { center.removeObserver(token) }
      },
      select: select)
  }
}
