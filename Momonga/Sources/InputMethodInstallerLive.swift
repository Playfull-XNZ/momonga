import AppKit
import Carbon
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
    isTranslocated: { ime in
      InputMethodInstaller.running(at: ime).contains { InputMethodInstaller.isTranslocated($0.bundleURL, of: ime) }
    },
    stop: { InputMethodInstaller.stopRunning(at: $0) },
    launch: { try? ReleaseVerifier.run("/usr/bin/open", ["-g", $0.path]) },
    isRegistered: { InputMethodInstaller.onMain { InputMethodActivation.isRegistered } },
    register: { LSRegisterURL($0 as CFURL, true) == noErr },
    verifyPalette: { try ReleaseVerifier.verifyPalette($0, allowDevelopment: $1, assess: false) },
    isPaletteRunning: { !InputMethodInstaller.running(at: $0, bundleID: ReleaseVerifier.paletteID).isEmpty },
    stopPalette: { InputMethodInstaller.stopRunning(at: $0, bundleID: ReleaseVerifier.paletteID, force: false) }
  )
}

extension InputMethodInstaller {
  /// One repair at a time. Starting dictation waits for it before refusing an unverified copy.
  @MainActor private(set) static var repairing: Task<Repair, Never>?
  @MainActor private(set) static var lastRepair: Repair?

  @MainActor @discardableResult
  static func repairInBackground(mayRestart: @escaping @MainActor @Sendable (_ bridge: Bool) async -> Bool) -> Task<Repair, Never> {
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

  /// Copies running from this bundle, including one macOS started from App Translocation.
  static func running(at target: URL, bundleID: String = ReleaseVerifier.imeID) -> [NSRunningApplication] {
    onMain {
      NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter {
        !$0.isTerminated && isInstalledCopy($0.bundleURL, of: target)
          && !(kill($0.processIdentifier, 0) == -1 && errno == ESRCH)
      }
    }
  }

  /// Ask politely first, then send SIGTERM like the update swapper does. Without `force` only
  /// the request to quit is sent.
  static func stopRunning(at target: URL, bundleID: String = ReleaseVerifier.imeID, force: Bool = true) -> Bool {
    func wait(_ seconds: TimeInterval) -> Bool {
      let deadline = ProcessInfo.processInfo.systemUptime + seconds
      while ProcessInfo.processInfo.systemUptime < deadline {
        if running(at: target, bundleID: bundleID).isEmpty { return true }
        Thread.sleep(forTimeInterval: 0.1)
      }
      return running(at: target, bundleID: bundleID).isEmpty
    }
    let apps = running(at: target, bundleID: bundleID)
    if apps.isEmpty { return true }
    onMain { for app in apps { _ = app.terminate() } }
    if wait(3) { return true }
    guard force else { return false }
    for app in running(at: target, bundleID: bundleID) where app.processIdentifier > 1 { kill(app.processIdentifier, SIGTERM) }
    return wait(2)
  }
}

extension InputMethodSetup.Launch {
  /// The copy installed in ~/Library/Input Methods, started without activating it.
  static let live = Self(
    running: { !InputMethodInstaller.running(at: InputMethodInstaller().imeURL).isEmpty },
    start: {
      let ime = InputMethodInstaller().imeURL
      guard ime.resolvingSymlinksInPath().path == ime.standardizedFileURL.path,
            FileManager.default.isExecutableFile(atPath: ime.appendingPathComponent("Contents/MacOS/MomongaIME").path)
      else { return false }
      return await InputMethodInstaller.startInBackground(running: { !InputMethodInstaller.running(at: ime).isEmpty }, open: {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        NSWorkspace.shared.openApplication(at: ime, configuration: configuration) { _, _ in }
      })
    })
}
