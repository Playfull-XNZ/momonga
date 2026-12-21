import Foundation
import ServiceManagement

extension LoginItem {
  /// The login item of this copy of 小飞鼠.
  init() {
    self.init(home: FileManager.default.homeDirectoryForCurrentUser, app: Bundle.main.bundleURL, system: .live)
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
