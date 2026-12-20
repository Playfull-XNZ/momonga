import AppKit
import CoreServices
import Darwin
import Foundation

extension InputMethodInstaller {
  /// The input method of the current user, installed from this copy of 小飞鼠.
  init() {
    self.init(home: FileManager.default.homeDirectoryForCurrentUser, app: Bundle.main.bundleURL, system: .live)
  }
}

extension InputMethodInstaller.System {
  static let live = Self(
    verify: { try ReleaseVerifier.verify($0, ime: $1, allowDevelopment: $2, assess: false) },
    extract: { try TrustedUpdate.extractEmbeddedIME(to: $0, zhong: $1) },
    savedZhong: { InputIconChoice.savedZhong() },
    isRunning: { !InputMethodInstaller.running(at: $0).isEmpty },
    stop: { InputMethodInstaller.stopRunning(at: $0) },
    launch: { try? ReleaseVerifier.run("/usr/bin/open", ["-g", $0.path]) },
    isRegistered: { InputMethodInstaller.onMain { InputMethodActivation.isRegistered } },
    register: { LSRegisterURL($0 as CFURL, true) == noErr }
  )
}

extension InputMethodInstaller {
  /// One repair at a time. Starting dictation waits for it before refusing an unverified copy.
  @MainActor private(set) static var repairing: Task<Repair, Never>?
  @MainActor private(set) static var lastRepair: Repair?

  @MainActor @discardableResult
  static func repairInBackground(mayRestart: @escaping @MainActor @Sendable () async -> Bool) -> Task<Repair, Never> {
    if let repairing { return repairing }
    let installer = InputMethodInstaller()
    let task = Task { () -> Repair in
      let result = await installer.repair(mayRestart: mayRestart)
      lastRepair = result
      repairing = nil
      return result
    }
    repairing = task
    return task
  }

  static func running(at target: URL) -> [NSRunningApplication] {
    let expected = target.standardizedFileURL.path
    return onMain {
      NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseVerifier.imeID).filter {
        !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == expected
          && !(kill($0.processIdentifier, 0) == -1 && errno == ESRCH)
      }
    }
  }

  /// Ask politely first, then send SIGTERM like the update swapper does.
  static func stopRunning(at target: URL) -> Bool {
    func wait(_ seconds: TimeInterval) -> Bool {
      let deadline = ProcessInfo.processInfo.systemUptime + seconds
      while ProcessInfo.processInfo.systemUptime < deadline {
        if running(at: target).isEmpty { return true }
        Thread.sleep(forTimeInterval: 0.1)
      }
      return running(at: target).isEmpty
    }
    let apps = running(at: target)
    if apps.isEmpty { return true }
    onMain { for app in apps { _ = app.terminate() } }
    if wait(3) { return true }
    for app in running(at: target) where app.processIdentifier > 1 { kill(app.processIdentifier, SIGTERM) }
    return wait(2)
  }
}
