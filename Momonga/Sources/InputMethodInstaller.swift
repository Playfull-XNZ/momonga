import Darwin
import Foundation

/// Installs and repairs ~/Library/Input Methods/Momonga.app from the signed copy inside
/// the app. Input source registration and approval stay with InputMethodActivation: a
/// replaced bundle keeps the user's enabled sources and current selection.
/// The 小飞鼠听写 palette (MomongaDictation.app, next to it in Input Methods) is installed and
/// updated from the app the same way. The person turns it on in the dictation settings.
/// The system calls live in InputMethodInstallerLive.swift, which isolated tests never compile.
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

  /// What the install of the 小飞鼠听写 palette found and did.
  enum PaletteInstall: Equatable {
    case current
    case installed
    /// Something else is at that path. It is left alone.
    case foreign
    /// The running copy was not asked to quit, or did not quit. The next launch tries again.
    case busy
    case failed(String)
  }

  /// Everything that reaches outside the file system. Tests replace it.
  struct System: Sendable {
    var verify: @Sendable (_ bundle: URL, _ ime: Bool, _ allowDevelopment: Bool) throws -> ReleaseVerifier.Identity
    var extract: @Sendable (_ stage: URL, _ zhong: Bool) throws -> URL
    var savedZhong: @Sendable () -> Bool
    /// A copy of this bundle runs, from its path or from App Translocation.
    var isRunning: @Sendable (_ ime: URL) -> Bool
    /// The running copy is one macOS started from App Translocation.
    var isTranslocated: @Sendable (_ ime: URL) -> Bool
    /// Quit the copies running from this bundle. False if one keeps running.
    var stop: @Sendable (_ ime: URL) -> Bool
    var launch: @Sendable (_ ime: URL) -> Void
    var isRegistered: @Sendable () -> Bool
    /// Refresh LaunchServices for the bundle. This never registers an input source again.
    var register: @Sendable (_ ime: URL) -> Bool
    var verifyPalette: @Sendable (_ bundle: URL, _ allowDevelopment: Bool) throws -> ReleaseVerifier.Identity
    /// A copy of the palette runs from this bundle.
    var isPaletteRunning: @Sendable (_ palette: URL) -> Bool
    /// Ask the palette copies running from this bundle to quit, and never force them: macOS bans
    /// an input method that dies abnormally too often. False if one keeps running.
    var stopPalette: @Sendable (_ palette: URL) -> Bool
  }

  let home: URL
  let app: URL
  let system: System

  init(home: URL, app: URL, system: System) {
    self.home = home
    self.app = app
    self.system = system
  }

  var imeURL: URL { home.appendingPathComponent("Library/Input Methods/Momonga.app", isDirectory: true) }
  var paletteURL: URL { home.appendingPathComponent("Library/Input Methods/MomongaDictation.app", isDirectory: true) }
  var embeddedPalette: URL { app.appendingPathComponent("Contents/Resources/MomongaDictation.app", isDirectory: true) }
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
    let current = exists && matches(studio) && !system.isTranslocated(imeURL)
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
    // A running palette that differs is replaced at the next launch, at a quiet moment.
    installPalette(studio, mayStop: false)
    return imeURL
  }

  /// At every launch: an installed copy that is older or newer than this app, damaged, or
  /// built for another processor is replaced from the app. This also covers installs that
  /// started from 1.3.8, 1.3.9 or 1.4.1 and were updated by dragging the new app over the
  /// old one. A running copy is only quit once `mayRestart` reports a quiet moment. Its
  /// `bridge` argument says whether that copy can be asked over the bridge (`answersBridge`).
  /// A copy that macOS still runs from App Translocation is restarted the same way, from a
  /// fresh bundle without quarantine, even when the installed one already matches.
  /// The palette is brought to this app's version first, once the input method is installed.
  func repair(mayRestart: @Sendable (_ bridge: Bool) async -> Bool, poll: Duration = .seconds(2), attempts: Int = 300) async -> Repair {
    guard let studio = try? system.verify(app, false, true), !studio.development else { return .skipped }
    let exists: Bool
    do { exists = try checkTarget() } catch { return .failed(error.localizedDescription) }
    guard exists else { return .notInstalled }
    if paletteNeedsInstall(studio) {
      // The palette is idle whenever the input method is: it only serves a dictation.
      var quiet = !system.isPaletteRunning(paletteURL)
      if !quiet { quiet = await mayRestart(true) }
      installPalette(studio, mayStop: quiet)
    }
    if matches(studio) && !system.isTranslocated(imeURL) {
      if Self.isQuarantined(imeURL) { Self.removeQuarantine(at: imeURL) }
      return .current
    }
    let previous = (try? system.verify(imeURL, true, studio.development))?.version
      ?? (NSDictionary(contentsOf: imeURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String)
    let bridge = Self.answersBridge(previous)
    do {
      return try await withStage { stage in
        let extracted = try system.extract(stage, iconChoice())
        var tries = 0
        while system.isRunning(imeURL), !(await mayRestart(bridge)) {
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

  /// Whether the palette in Input Methods is missing or differs from this app's.
  func paletteNeedsInstall(_ studio: ReleaseVerifier.Identity) -> Bool {
    guard case .owned = paletteTarget() else { return paletteTarget() == .absent }
    return (try? system.verifyPalette(paletteURL, studio.development)) != studio
  }

  private enum PaletteTarget: Equatable { case absent, owned, foreign }

  /// Only a folder of this user that carries the palette's identifier is ever replaced.
  private func paletteTarget() -> PaletteTarget {
    var info = stat()
    guard lstat(paletteURL.path, &info) == 0 else { return .absent }
    guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
          NSDictionary(contentsOf: paletteURL.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"] as? String
            == ReleaseVerifier.paletteID else { return .foreign }
    return .owned
  }

  /// Install the palette from the app, or replace a copy that does not match it. A running copy
  /// is only asked to quit when `mayStop` says the moment is quiet. This never registers,
  /// enables or selects its input source: the person turns it on in the dictation settings.
  @discardableResult
  func installPalette(_ studio: ReleaseVerifier.Identity, mayStop: Bool) -> PaletteInstall {
    let target = paletteTarget()
    guard target != .foreign else { return .foreign }
    if target == .owned, (try? system.verifyPalette(paletteURL, studio.development)) == studio {
      if Self.isQuarantined(paletteURL) { Self.removeQuarantine(at: paletteURL) }
      return .current
    }
    guard (try? system.verifyPalette(embeddedPalette, studio.development)) == studio else {
      return .failed(L("内置听写组件与应用签名版本不一致", "Embedded dictation palette does not match the companion app"))
    }
    if target == .owned, system.isPaletteRunning(paletteURL) {
      guard mayStop, system.stopPalette(paletteURL) else { return .busy }
    }
    do {
      return try withStage { stage in
        let copy = stage.appendingPathComponent("MomongaDictation.app", isDirectory: true)
        try FileManager.default.copyItem(at: embeddedPalette, to: copy)
        guard try system.verifyPalette(copy, studio.development) == studio else { throw POSIXError(.EPERM) }
        try FileManager.default.createDirectory(at: paletteURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // macOS may have started it again meanwhile. Then it stays for the next launch.
        try Self.installBundle(copy, at: paletteURL) { !system.isPaletteRunning(paletteURL) }
        guard try system.verifyPalette(paletteURL, studio.development) == studio else { throw POSIXError(.EPERM) }
        Self.removeQuarantine(at: paletteURL)
        _ = system.register(paletteURL)
        return .installed
      }
    } catch POSIXError.EBUSY {
      return .busy
    } catch {
      return .failed(error.localizedDescription)
    }
  }

  /// Gatekeeper runs a quarantined bundle from a read-only mirror at
  /// /var/folders/…/AppTranslocation/<UUID>/d/<name>.app. macOS reports that path for the
  /// process, so a copy there with the input method's identifier is the installed one.
  static func isTranslocated(_ running: URL?, of target: URL) -> Bool {
    guard let running, running.isFileURL else { return false }
    var parts = running.standardizedFileURL.pathComponents
    if parts.starts(with: ["/", "private"]) { parts.remove(at: 1) }
    guard parts.starts(with: ["/", "var", "folders"]), parts.count > 7 else { return false }
    let tail = Array(parts.suffix(4))
    return tail[0] == "AppTranslocation" && UUID(uuidString: tail[1]) != nil && tail[2] == "d"
      && tail[3] == target.lastPathComponent
  }

  static func isInstalledCopy(_ running: URL?, of target: URL) -> Bool {
    running?.standardizedFileURL.path == target.standardizedFileURL.path || isTranslocated(running, of: target)
  }

  /// 2.0.0 moved the bridge from /tmp/app.momonga.imk-<uid> to the per-user temporary folder,
  /// where this app asks whether the input method is busy. An older copy listens at the old
  /// path, and a copy whose version can't be read may not listen at all: neither ever answers.
  static func answersBridge(_ version: String?) -> Bool {
    guard let version else { return false }
    return AppUpdate.compare(version, "2.0.0") >= 0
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

  /// Asks once for the input method to start and waits until it runs, at most `limit`. Never
  /// waits on the request itself, which may not return.
  @MainActor static func startInBackground(running: () -> Bool, open: () -> Void, limit: Duration = .seconds(2),
                                           poll: Duration = .milliseconds(50)) async -> Bool {
    if running() { return true }
    open()
    let clock = ContinuousClock(), deadline = clock.now + limit
    while clock.now < deadline {
      try? await Task.sleep(for: min(poll, deadline - clock.now))
      if running() { return true }
    }
    return running()
  }

  static func onMain<T>(_ work: () -> T) -> T {
    if Thread.isMainThread { return work() }
    return DispatchQueue.main.sync(execute: work)
  }
}
