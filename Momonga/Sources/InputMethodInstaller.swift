import AppKit
import CoreServices
import Darwin
import Foundation

/// Installs ~/Library/Input Methods/Momonga.app from the signed copy inside the app.
/// Input source registration and approval stay with InputMethodActivation.
struct InputMethodInstaller: Sendable {
  enum PreparationError: Error, Equatable { case registration, unverifiedComponent }

  /// Everything that reaches outside the file system. Tests replace it.
  struct System: Sendable {
    var verify: @Sendable (_ bundle: URL, _ ime: Bool, _ allowDevelopment: Bool) throws -> ReleaseVerifier.Identity
    var extract: @Sendable (_ stage: URL, _ zhong: Bool) throws -> URL
    var savedZhong: @Sendable () -> Bool
    /// Quit the copies running from this bundle. False if one keeps running.
    var stop: @Sendable (_ ime: URL) -> Bool
    var isRegistered: @Sendable () -> Bool
    var register: @Sendable (_ ime: URL) -> Bool
  }

  let home: URL
  let app: URL
  let system: System

  init(home: URL = FileManager.default.homeDirectoryForCurrentUser, app: URL = Bundle.main.bundleURL,
       system: System = .live) {
    self.home = home
    self.app = app
    self.system = system
  }

  var imeURL: URL { home.appendingPathComponent("Library/Input Methods/Momonga.app", isDirectory: true) }
  private var binary: URL { imeURL.appendingPathComponent("Contents/MacOS/MomongaIME") }
  private var supportDir: URL { home.appendingPathComponent("Library/Application Support/Momonga", isDirectory: true) }

  /// Verify and stage the signed bundle, without requesting approval here.
  /// The main actor requests approval only after the installed copy is verified.
  func prepare() throws -> URL {
    let fm = FileManager.default
    let studio = try system.verify(app, false, true)
    guard imeURL.resolvingSymlinksInPath().path == imeURL.standardizedFileURL.path else {
      throw CocoaError(.fileReadInvalidFileName)
    }
    try fm.createDirectory(at: imeURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let exists = fm.fileExists(atPath: imeURL.path)
    func verifyInstalled() throws {
      let installed = try system.verify(imeURL, true, studio.development)
      guard installed.team == studio.team else {
        throw ReleaseVerifier.rejected(L("输入法与应用的签名团队不一致。", "Input method and app publishers differ."))
      }
    }
    // Never modify or replace an unverified, pre-existing input method.
    if exists {
      do { try verifyInstalled() }
      catch { throw PreparationError.unverifiedComponent }
    }
    let didInstallBundle = !exists || !fm.isExecutableFile(atPath: binary.path)
    if didInstallBundle {
      try fm.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let stage = supportDir.appendingPathComponent(".install-" + UUID().uuidString, isDirectory: true)
      try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? fm.removeItem(at: stage) }
      // Use the signed payload when the executable is missing or unusable.
      let extractedApp = try system.extract(stage, system.savedZhong())
      try Self.installBundle(extractedApp, at: imeURL) {
        exists && system.stop(imeURL)
      }
      try verifyInstalled()
    }
    guard fm.isExecutableFile(atPath: binary.path) else { throw CocoaError(.executableNotLoadable) }
    if didInstallBundle || !system.isRegistered() {
      guard system.register(imeURL) else { throw PreparationError.registration }
    }
    Self.clearLaunchGuard()
    return imeURL
  }

  static func installBundle(_ extracted: URL, at target: URL, stopRunning: () -> Bool) throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: target.path) else {
      try fm.moveItem(at: extracted, to: target)
      return
    }
    guard stopRunning() else { throw POSIXError(.EBUSY) }
    _ = try fm.replaceItemAt(target, withItemAt: extracted)
  }

  /// The input method skips startup after repeated crashes. A new bundle starts clean.
  static func clearLaunchGuard() {
    let launchLog = FileManager.default.temporaryDirectory.appendingPathComponent("momonga_ime_launch.json")
    try? FileManager.default.removeItem(at: launchLog)
  }

  static func onMain<T>(_ work: () -> T) -> T {
    if Thread.isMainThread { return work() }
    return DispatchQueue.main.sync(execute: work)
  }
}

extension InputMethodInstaller.System {
  static let live = Self(
    verify: { try ReleaseVerifier.verify($0, ime: $1, allowDevelopment: $2, assess: false) },
    extract: { try TrustedUpdate.extractEmbeddedIME(to: $0, zhong: $1) },
    savedZhong: { InputIconChoice.savedZhong() },
    stop: { InputMethodInstaller.stopRunning(at: $0) },
    isRegistered: { InputMethodInstaller.onMain { InputMethodActivation.isRegistered } },
    register: { LSRegisterURL($0 as CFURL, true) == noErr }
  )
}

extension InputMethodInstaller {
  static func stopRunning(at target: URL) -> Bool {
    let expected = target.standardizedFileURL.path
    func matching() -> [NSRunningApplication] {
      onMain {
        NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseVerifier.imeID)
          .filter { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == expected }
      }
    }
    let running = matching()
    if running.isEmpty { return true }
    onMain { for app in running { _ = app.terminate() } }
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    while ProcessInfo.processInfo.systemUptime < deadline {
      if matching().isEmpty { return true }
      Thread.sleep(forTimeInterval: 0.1)
    }
    return matching().isEmpty
  }
}
