import AppKit
import CoreServices
import Darwin
import Foundation

/// Installs and repairs ~/Library/Input Methods/Momonga.app from the signed copy inside
/// the app. Input source registration and approval stay with InputMethodActivation: a
/// replaced bundle keeps the user's enabled sources and current selection.
struct InputMethodInstaller: Sendable {
  enum PreparationError: Error, Equatable { case registration, unverifiedComponent }

  /// What the launch-time check found and did.
  enum Repair: Equatable {
    /// No copy is installed. The guide installs it with the user.
    case notInstalled
    case current
    /// Development and unsigned builds leave the installed copy alone.
    case skipped
    /// A running copy never became idle. Try again later.
    case busy
    case replaced(previous: String?)
    case failed(String)
  }

  /// Everything that reaches outside the file system. Tests replace it.
  struct System: Sendable {
    var verify: @Sendable (_ bundle: URL, _ ime: Bool, _ allowDevelopment: Bool) throws -> ReleaseVerifier.Identity
    var extract: @Sendable (_ stage: URL, _ zhong: Bool) throws -> URL
    var savedZhong: @Sendable () -> Bool
    var isRunning: @Sendable (_ ime: URL) -> Bool
    /// Quit the copies running from this bundle. False if one keeps running.
    var stop: @Sendable (_ ime: URL) -> Bool
    var launch: @Sendable (_ ime: URL) -> Void
    var isRegistered: @Sendable () -> Bool
    /// Refresh LaunchServices for the bundle. This never registers an input source again.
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

  /// For the guide and the input page: install the app's copy, or replace one that does not
  /// match this app, then make sure LaunchServices knows it. Approval is requested later.
  func prepare() throws -> URL {
    let fm = FileManager.default
    let studio = try system.verify(app, false, true)
    guard imeURL.resolvingSymlinksInPath().path == imeURL.standardizedFileURL.path else {
      throw CocoaError(.fileReadInvalidFileName)
    }
    try fm.createDirectory(at: imeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let exists = try checkTarget()
    let current = exists && matches(studio)
    if current {
      if Self.isQuarantined(imeURL) { Self.removeQuarantine(at: imeURL) }
    } else {
      try withStage { stage in try install(try system.extract(stage, iconChoice()), studio) }
    }
    guard fm.isExecutableFile(atPath: binary.path) else { throw CocoaError(.executableNotLoadable) }
    if !current || !system.isRegistered() {
      guard system.register(imeURL) else { throw PreparationError.registration }
    }
    Self.clearLaunchGuard()
    return imeURL
  }

  /// At every launch: an installed copy that is older or newer than this app, damaged, or
  /// built for another processor is replaced from the app. This also covers installs that
  /// started from 1.3.8, 1.3.9 or 1.4.1 and were updated by dragging the new app over the
  /// old one. A running copy is only quit once `mayRestart` reports a quiet moment.
  func repair(mayRestart: @Sendable () async -> Bool, poll: Duration = .seconds(2), attempts: Int = 300) async -> Repair {
    guard let studio = try? system.verify(app, false, true), !studio.development else { return .skipped }
    let exists: Bool
    do { exists = try checkTarget() } catch { return .failed(error.localizedDescription) }
    guard exists else { return .notInstalled }
    if matches(studio) {
      if Self.isQuarantined(imeURL) { Self.removeQuarantine(at: imeURL) }
      return .current
    }
    let previous = (try? system.verify(imeURL, true, studio.development))?.version
      ?? (NSDictionary(contentsOf: imeURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String)
    do {
      return try await withStage { stage in
        let extracted = try system.extract(stage, iconChoice())
        var tries = 0
        while system.isRunning(imeURL), !(await mayRestart()) {
          tries += 1
          if tries >= attempts { return .busy }
          try await Task.sleep(for: poll)
        }
        try install(extracted, studio)
        _ = system.register(imeURL)
        return .replaced(previous: previous)
      }
    } catch {
      return .failed(error.localizedDescription)
    }
  }

  private func matches(_ studio: ReleaseVerifier.Identity) -> Bool {
    FileManager.default.isExecutableFile(atPath: binary.path)
      && (try? system.verify(imeURL, true, studio.development)) == studio
  }

  /// False if nothing is installed. Only a folder owned by this user is ever replaced.
  private func checkTarget() throws -> Bool {
    var info = stat()
    guard lstat(imeURL.path, &info) == 0 else { return false }
    guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw PreparationError.unverifiedComponent }
    return true
  }

  /// The installed copy carries the user's icon choice, including one waiting for a restart.
  private func iconChoice() -> Bool {
    (try? ReleaseVerifier.usesZhongIcon(in: imeURL)) ?? system.savedZhong()
  }

  private func withStage<T>(_ body: (URL) async throws -> T) async throws -> T {
    let stage = try makeStage()
    defer { try? FileManager.default.removeItem(at: stage) }
    return try await body(stage)
  }

  private func withStage<T>(_ body: (URL) throws -> T) throws -> T {
    let stage = try makeStage()
    defer { try? FileManager.default.removeItem(at: stage) }
    return try body(stage)
  }

  private func makeStage() throws -> URL {
    let fm = FileManager.default
    try fm.createDirectory(at: supportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let stage = supportDir.appendingPathComponent(".install-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return stage
  }

  /// A running copy is quit, replaced and started again, so typing pauses for about a second.
  private func install(_ extracted: URL, _ studio: ReleaseVerifier.Identity) throws {
    let wasRunning = system.isRunning(imeURL)
    try Self.installBundle(extracted, at: imeURL) { system.stop(imeURL) }
    // macOS may start the old copy again while it is being replaced.
    if system.isRunning(imeURL) { _ = system.stop(imeURL) }
    guard try system.verify(imeURL, true, studio.development) == studio else {
      throw ReleaseVerifier.rejected(L("内置输入法与应用签名版本不一致", "Embedded input method does not match the companion app"))
    }
    Self.removeQuarantine(at: imeURL)
    Self.clearLaunchGuard()
    if wasRunning { system.launch(imeURL) }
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

  static let quarantineAttribute = "com.apple.quarantine"

  static func isQuarantined(_ bundle: URL) -> Bool {
    [bundle, bundle.appendingPathComponent("Contents/MacOS/MomongaIME")].contains {
      getxattr($0.path, quarantineAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }
  }

  /// Only for a copy whose signature has been verified. The embedded archive passes a
  /// download's quarantine on to every extracted file, and Gatekeeper would then
  /// translocate or block the input method when macOS starts it.
  @discardableResult
  static func removeQuarantine(at bundle: URL) -> Int {
    var removed = 0
    func strip(_ url: URL) {
      if removexattr(url.path, quarantineAttribute, XATTR_NOFOLLOW) == 0 { removed += 1 }
    }
    strip(bundle)
    let walker = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil)
    while let url = walker?.nextObject() as? URL { strip(url) }
    return removed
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
