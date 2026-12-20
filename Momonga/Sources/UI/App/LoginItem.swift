import Foundation
import ServiceManagement

/// Opens 小飞鼠 at login while dictation is on, and only then. Typing never needs the app:
/// macOS loads the input method by itself. Versions before 2.0 wrote a LaunchAgent instead.
struct LoginItem: Sendable {
  enum Status: Equatable, Sendable { case on, needsApproval, off }

  struct System: Sendable {
    var status: @Sendable () -> Status
    var register: @Sendable () throws -> Void
    var unregister: @Sendable () throws -> Void
    /// What the last successful change applied, so a choice made in System Settings stands.
    var applied: @Sendable () -> Bool?
    var remember: @Sendable (Bool?) -> Void
  }

  static let legacyLabel = "app.momonga.studio"
  static let appliedKey = "loginItemFollowsDictation"

  let home: URL
  let app: URL
  let system: System

  init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
       app: URL = Bundle.main.bundleURL, system: System = .live) {
    self.home = home
    self.app = app
    self.system = system
  }

  var legacyAgent: URL {
    home.appendingPathComponent("Library/LaunchAgents/\(Self.legacyLabel).plist")
  }

  /// Remove the LaunchAgent that 1.x wrote. Only a plain file that names our label goes,
  /// and it is not unloaded: `launchctl bootout` would also quit a copy that launchd started.
  @discardableResult
  func removeLegacyAgent() -> Bool {
    let url = legacyAgent
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
          values.isRegularFile == true, values.isSymbolicLink != true,
          let data = try? Data(contentsOf: url),
          let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
          plist["Label"] as? String == Self.legacyLabel else { return false }
    return (try? FileManager.default.removeItem(at: url)) != nil
  }

  /// Make launch at login follow dictation. When the person changes the login item in
  /// System Settings, that choice stands until they turn dictation on or off again.
  /// A failed change is not remembered, so the next launch or toggle tries again.
  @discardableResult
  func follow(dictation: Bool) -> Status {
    let current = system.status()
    guard system.applied() != dictation else { return current }
    do {
      if dictation {
        // A copy run from a disk image or a translocated folder would vanish later.
        guard Self.isLasting(app) else { return current }
        if current == .off { try system.register() }
      } else if current != .off {
        try system.unregister()
      }
      system.remember(dictation)
    } catch {
      return system.status()
    }
    return system.status()
  }

  /// Remove the login item for good, for example when 小飞鼠 is uninstalled.
  func remove() throws {
    if system.status() != .off { try system.unregister() }
    system.remember(nil)
  }

  /// False for a copy that Gatekeeper translocated or that runs from a disk image.
  static func isLasting(_ app: URL) -> Bool {
    let readOnly = (try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    return !readOnly && !app.resolvingSymlinksInPath().path.contains("/AppTranslocation/")
  }
}

extension LoginItem.System {
  static let live = LoginItem.System(
    status: {
      switch SMAppService.mainApp.status {
      case .enabled: .on
      case .requiresApproval: .needsApproval
      default: .off
      }
    },
    register: { try SMAppService.mainApp.register() },
    unregister: { try SMAppService.mainApp.unregister() },
    applied: { UserDefaults.standard.object(forKey: LoginItem.appliedKey) as? Bool },
    remember: { value in
      if let value { UserDefaults.standard.set(value, forKey: LoginItem.appliedKey) }
      else { UserDefaults.standard.removeObject(forKey: LoginItem.appliedKey) }
    }
  )
}
