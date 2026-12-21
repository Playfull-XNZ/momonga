import AppKit

/// Start an already enabled input method without borrowing the user's keyboard.
/// The deployment request still needs its own acknowledgement from this process.
@MainActor
enum InputMethodStartup {
  enum Failure: LocalizedError {
    case notInstalled, disabled, unverified, unavailable

    var errorDescription: String? {
      switch self {
      case .notInstalled:
        return L("请在“设置 › 输入”中修复小飞鼠。", "Repair Momonga in Settings › Input.")
      case .disabled:
        return L("请在“设置 › 输入”中启用小飞鼠。", "Enable Momonga in Settings › Input.")
      case .unverified:
        return L("无法验证输入法，请重新安装小飞鼠。", "Could not verify Momonga Input Method. Reinstall Momonga.")
      case .unavailable:
        return L("启动输入法失败，已保留设置，请重试。", "Could not start Momonga. Your choices are saved. Try again.")
      }
    }
  }

  /// What runs under the input method's identifier.
  enum Copy: Equatable {
    case installed(Int32)
    /// macOS started the installed bundle from App Translocation while it was quarantined.
    case translocated
  }

  static func ensureRunning() async throws -> Int32 {
    let manager = RimeConfigManager()
    let ime = manager.imeAppURL
    return try await ensureRunning(state: manager.imkInstallState, running: {
      let apps = NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseVerifier.imeID)
        .filter { !$0.isTerminated && !InputIconInstaller.hasExited($0.processIdentifier) }
      guard let app = apps.first else { return nil }
      guard apps.count == 1, app.processIdentifier > 1 else { throw Failure.unverified }
      if app.bundleURL?.standardizedFileURL.path == ime.path { return .installed(app.processIdentifier) }
      guard InputMethodInstaller.isTranslocated(app.bundleURL, of: ime) else { throw Failure.unverified }
      return .translocated
    }, restart: {
      _ = await InputMethodInstaller.repairInBackground { await WanxiangUpdateManager.shared.mayRestartNow(bridge: $0) }.value
    }, verify: {
      let studio = Bundle.main.bundleURL
      func check() async throws -> InputIconInstaller.Directory {
        try await Task.detached(priority: .userInitiated) {
          guard ime.resolvingSymlinksInPath().path == ime.path,
                let directory = try? InputIconInstaller.Directory(ime),
                let owner = try? ReleaseVerifier.verify(studio, ime: false, allowDevelopment: true, assess: false),
                (try? ReleaseVerifier.verify(ime, ime: true, allowDevelopment: owner.development, assess: false)) == owner
          else { throw Failure.unverified }
          return directory
        }.value
      }
      let installed: InputIconInstaller.Directory
      do { installed = try await check() } catch {
        // A copy left by an older or damaged install is first replaced from this app.
        let repair = InputMethodInstaller.repairInBackground { await WanxiangUpdateManager.shared.mayRestartNow(bridge: $0) }
        guard case .replaced = await repair.value else { throw error }
        installed = try await check()
      }
      return { ime.resolvingSymlinksInPath().path == ime.path && (try? InputIconInstaller.Directory(ime)) == installed }
    }, launch: { configuration in
      let app = try await NSWorkspace.shared.openApplication(at: ime, configuration: configuration)
      return app.processIdentifier
    }, wait: { try await Task.sleep(for: .milliseconds(100)) })
  }

  static func ensureRunning(
    state: () -> RimeConfigManager.IMKInstallState, running: () throws -> Copy?,
    restart: () async -> Void, verify: () async throws -> () -> Bool,
    launch: (NSWorkspace.OpenConfiguration) async throws -> Int32, wait: () async throws -> Void
  ) async throws -> Int32 {
    func requireEnabled() throws {
      switch state() {
      case .notInstalled: throw Failure.notInstalled
      case .installedDisabled: throw Failure.disabled
      case .ready: break
      }
    }

    // A translocated copy is ours, started before its quarantine was removed. The launch
    // repair quits it at a quiet moment and starts the installed copy in its place.
    func current() async throws -> Int32? {
      guard let copy = try running() else { return nil }
      if case .installed(let pid) = copy { return pid }
      await restart()
      try Task.checkCancellation()
      switch try running() {
      case .installed(let pid): return pid
      case .translocated: throw Failure.unavailable
      case nil: return nil
      }
    }

    try Task.checkCancellation()
    if let pid = try await current() { return pid }
    try requireEnabled()
    let unchanged = try await verify()
    // The system may have launched the IME, or the user disabled or updated it during verification.
    try Task.checkCancellation()
    try requireEnabled()
    guard unchanged() else { throw Failure.unverified }
    if let pid = try await current() { return pid }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    configuration.addsToRecentItems = false
    configuration.promptsUserIfNeeded = false
    configuration.createsNewApplicationInstance = false
    configuration.allowsRunningApplicationSubstitution = false
    let expected: Int32
    do { expected = try await launch(configuration) }
    catch is CancellationError { throw CancellationError() }
    catch { throw Failure.unavailable }
    guard expected > 1 else { throw Failure.unavailable }
    // Launch Services can return before NSRunningApplication publishes the new PID.
    for attempt in 0...20 {
      try Task.checkCancellation()
      if let copy = try running() {
        try requireEnabled()
        guard copy != .translocated else { throw Failure.unavailable }
        guard copy == .installed(expected), unchanged() else { throw Failure.unverified }
        return expected
      }
      if attempt < 20 { try await wait() }
    }
    throw Failure.unavailable
  }
}
