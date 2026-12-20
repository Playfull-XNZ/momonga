import AppKit
import Carbon
import Security

enum InputIconInstaller {
  static func current(at ime: URL) -> Bool? {
    try? ReleaseVerifier.usesZhongIcon(in: ime)
  }

  // UI preflight only. Full verification of both components precedes any mutation.
  @MainActor static func verifiedCurrent(at ime: URL, app: URL = Bundle.main.bundleURL) -> Bool? {
    do {
      let studio = try Signature(app, id: ReleaseVerifier.studioID)
      let installed = try Signature(ime, id: ReleaseVerifier.imeID)
      guard studio.identity == installed.identity,
            ReleaseVerifier.hasIconVariants(in: app, development: studio.identity.development),
            let choice = current(at: ime) else { return nil }
      _ = try Inventory.read(at: ime, zhong: choice)
      if let active = try running(at: ime), !installed.matches(pid: active.processIdentifier) { return nil }
      return choice
    } catch { return nil }
  }

  private static var invalid: NSError {
    ReleaseVerifier.rejected(L("未能确认输入法图标和输入源。", "Could not verify the input method icon and input sources."))
  }

  private static var busy: NSError {
    ReleaseVerifier.rejected(L("请在输入或更新结束后再更换图标。", "Finish typing or updating before changing the icon."))
  }

  static func replace(at ime: URL, zhong: Bool, app: URL = Bundle.main.bundleURL,
                      canRestart: @escaping @MainActor () async -> Bool) async throws {
    let fm = FileManager.default
    let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
    let expected = library.appendingPathComponent("Input Methods/Momonga.app").path
    guard ime.isFileURL, ime.standardizedFileURL.path == expected, ime.resolvingSymlinksInPath().path == expected else {
      throw invalid
    }
    let original = try Directory(ime)
    let identity = try ReleaseVerifier.verify(app, ime: false, allowDevelopment: true, assess: false)
    guard try ReleaseVerifier.verify(ime, ime: true, allowDevelopment: identity.development, assess: false) == identity,
          let old = current(at: ime) else { throw invalid }
    let inventory = try await Inventory.read(at: ime, zhong: old)
    let installed = try Signature(ime, id: ReleaseVerifier.imeID)
    if let pid = try await running(at: ime)?.processIdentifier, !installed.matches(pid: pid) { throw invalid }
    guard old != zhong else { return }

    // Never put a second discoverable input method under Library/Input Methods.
    let work = library.appendingPathComponent("Application Support/.momonga-icon-\(UUID().uuidString)")
    try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let scratch = try Directory(work)
    var prepared = false
    defer {
      // Extraction has not reached a process or a registered path yet.
      if !prepared, (try? Directory(work)) == scratch { try? fm.removeItem(at: work) }
    }
    let staged = try ReleaseVerifier.extractIconIME(from: app, identity: identity, to: work,
                                                    zhong: zhong, assess: !identity.development)
    let next = try Directory(staged)
    let replacement = try Signature(staged, id: ReleaseVerifier.imeID)
    guard installed.hash != replacement.hash else { throw invalid }
    prepared = true
    let cache = library.appendingPathComponent("Caches/").appendingPathComponent(ReleaseVerifier.imeID)
    do {
      try await exchange(at: ime, original: original, staged: staged, canRestart: canRestart,
                         reserve: { IMKEndpoint.ime.acquireInstanceLock(in: cache) },
                         stop: { rollback in
        if !rollback, try Inventory.read(at: ime, zhong: old) != inventory { throw invalid }
        try await stop(at: ime, expected: rollback ? replacement : installed, canRestart: canRestart)
      }, start: { changed in
        try await start(at: ime, zhong: changed ? zhong : old, inventory: inventory,
                        expected: changed ? replacement : installed)
      })
    } catch {
      // An unconfirmed rollback leaves the previous component intact in private storage.
      if (try? Directory(ime)) == original, (try? Directory(staged)) == next,
         (try? Directory(work)) == scratch, await inactiveBackup(at: ime, expected: installed) {
        try? fm.removeItem(at: work)
      }
      throw error
    }
    guard await inactiveBackup(at: ime, expected: replacement), try Directory(ime) == next,
          try Directory(staged) == original, try Directory(work) == scratch else { throw invalid }
    try? fm.removeItem(at: work)
  }

  @MainActor private static func inactiveBackup(at ime: URL, expected: Signature) -> Bool {
    guard let app = try? running(at: ime) else { return false }
    return expected.matches(pid: app.processIdentifier)
  }

  struct Directory: Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ url: URL) throws {
      var info = stat()
      guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
        throw invalid
      }
      device = info.st_dev
      inode = info.st_ino
    }
  }

  // After stopping the IME, cancellation must not interrupt either activation or recovery.
  static func exchange(at ime: URL, original: Directory, staged: URL,
                       canRestart: @escaping @MainActor () async -> Bool,
                       reserve: @escaping @Sendable () -> IMKEndpoint.InstanceLock,
                       stop: @escaping @MainActor (_ rollback: Bool) async throws -> Void,
                       start: @escaping @MainActor (_ changed: Bool) async throws -> Void) async throws {
    let next = try Directory(staged)
    guard next != original, next.device == original.device else { throw invalid }
    guard await canRestart() else { throw busy }
    guard try Directory(ime) == original, try Directory(staged) == next else { throw invalid }
    try Task.checkCancellation()
    try await Task.detached {
      func swap(_ live: Directory, _ other: Directory) throws {
        // macOS may relaunch the IME between termination and rename. Exclude
        // another IMK server for the duration of the filesystem operation only.
        let lock = reserve()
        guard case .acquired = lock else { throw busy }
        defer { lock.release() }
        guard try Directory(ime) == live, try Directory(staged) == other else { throw invalid }
        guard renamex_np(ime.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
      }
      try await stop(false)
      do {
        try swap(original, next)
      } catch {
        if (try? Directory(ime)) == original { try await start(false) }
        throw error
      }
      do {
        try await start(true)
        guard try Directory(ime) == next else { throw invalid }
      } catch {
        // Never move a running bundle out from under a composing or unresponsive IME.
        guard try Directory(ime) == next, try Directory(staged) == original else { throw invalid }
        guard await canRestart() else { throw busy }
        try await stop(true)
        try swap(next, original)
        try await start(false)
        throw error
      }
    }.value
  }

  struct Inventory: Equatable {
    let selected: String
    let registered: [String]
    let enabled: [String]

    typealias Source = (id: String, enabled: Bool, icon: URL?)

    init(selected: String, sources: [Source], expectedIcon: URL) throws {
      let parent = ReleaseVerifier.imeID
      let modes = sources.filter { $0.id.hasPrefix(parent + ".") }
      let enabled = sources.filter(\.enabled).map(\.id).sorted()
      // Text Input Sources can cache the previous icon until reboot. Require
      // a consistent pair from this installation, and verify the selected
      // artwork separately against the signed files on disk.
      let folder = expectedIcon.deletingLastPathComponent().standardizedFileURL
      let icons = modes.compactMap(\.icon)
      guard sources.filter({ $0.id == parent }).count == 1,
            modes.map(\.id).sorted() == RimeConfigManager.inputModeIDs.sorted(),
            icons.count == modes.count, let icon = icons.first,
            icons.allSatisfy({ $0.isFileURL && $0.standardizedFileURL.path == icon.standardizedFileURL.path }),
            icon.deletingLastPathComponent().standardizedFileURL.path == folder.path,
            ["rime-momonga.pdf", "rime-zhong.pdf"].contains(icon.lastPathComponent),
            enabled.contains(parent), modes.contains(where: \.enabled) else { throw invalid }
      self.selected = selected
      self.registered = sources.map(\.id).sorted()
      self.enabled = enabled
    }

    @MainActor static func read(at ime: URL, zhong: Bool) throws -> Inventory {
      func id(_ source: TISInputSource) -> String? {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
      }
      guard let active = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), let selected = id(active),
            let all = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] else { throw invalid }
      let expected = ime.appendingPathComponent("Contents/Resources/rime-\(zhong ? "zhong" : "momonga").pdf")
      let sources: [Source] = all.compactMap { source in
        guard let key = id(source) else { return nil }
        let enabled = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled).map {
          CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque($0).takeUnretainedValue())
        } ?? false
        guard key.hasPrefix(ReleaseVerifier.imeID + ".") else { return (key, enabled, nil) }
        let icon = TISGetInputSourceProperty(source, kTISPropertyIconImageURL).map {
          Unmanaged<CFURL>.fromOpaque($0).takeUnretainedValue() as URL
        }
        return (key, enabled, icon)
      }
      return try Inventory(selected: selected, sources: sources, expectedIcon: expected)
    }
  }

  // Both artworks have the same bundle ID, team and version. Only the signed
  // CodeDirectory distinguishes their running executables after an exchange.
  private struct Signature {
    let hash: Data
    let identity: (team: String, version: String, build: String, development: Bool)

    init(_ bundle: URL, id: String) throws {
      var code: SecStaticCode?
      var fields: CFDictionary?
      guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &fields) == errSecSuccess,
            let info = fields as NSDictionary?, info[kSecCodeInfoIdentifier] as? String == id,
            let hash = info[kSecCodeInfoUnique] as? Data, !hash.isEmpty,
            let team = info[kSecCodeInfoTeamIdentifier] as? String, !team.isEmpty,
            let cert = (info[kSecCodeInfoCertificates] as? [SecCertificate])?.first,
            let name = SecCertificateCopySubjectSummary(cert) as String?,
            name.hasPrefix("Apple Development:") || name.hasPrefix("Developer ID Application:"),
            let plist = info[kSecCodeInfoPList] as? [String: Any],
            let version = plist["CFBundleShortVersionString"] as? String,
            let build = plist["CFBundleVersion"] as? String else { throw invalid }
      self.hash = hash
      identity = (team, version, build, name.hasPrefix("Apple Development:"))
    }

    func matches(pid: pid_t) -> Bool {
      var process: SecCode?
      var binary: SecStaticCode?
      var fields: CFDictionary?
      let attributes = [kSecGuestAttributePid: pid] as CFDictionary
      guard pid > 1, SecCodeCopyGuestWithAttributes(nil, attributes, [], &process) == errSecSuccess, let process,
            SecCodeCheckValidity(process, [], nil) == errSecSuccess,
            SecCodeCopyStaticCode(process, [], &binary) == errSecSuccess, let binary,
            SecCodeCopySigningInformation(binary, [], &fields) == errSecSuccess else { return false }
      return (fields as NSDictionary?)?[kSecCodeInfoUnique] as? Data == hash
    }
  }

  static func isTranslocatedBundle(_ url: URL, temporary: URL = FileManager.default.temporaryDirectory) -> Bool {
    let base = temporary.resolvingSymlinksInPath().appendingPathComponent("AppTranslocation")
    let path = url.resolvingSymlinksInPath().standardizedFileURL
    let root = path.deletingLastPathComponent().deletingLastPathComponent()
    return path.lastPathComponent == "Momonga.app" && path.deletingLastPathComponent().lastPathComponent == "d"
      && UUID(uuidString: root.lastPathComponent) != nil && root.deletingLastPathComponent().path == base.path
  }

  // Used only by onboarding. An unrelated copy with the same bundle ID must
  // not satisfy the running check, even if it has the same display version.
  @MainActor static func hasTranslocatedIME(at ime: URL) -> Bool {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseVerifier.imeID)
      .filter { !$0.isTerminated }
    guard apps.count == 1, let app = apps.first, let running = app.bundleURL,
          isTranslocatedBundle(running),
          app.executableURL?.standardizedFileURL.path == running.appendingPathComponent("Contents/MacOS/MomongaIME").standardizedFileURL.path,
          let installed = try? Signature(ime, id: ReleaseVerifier.imeID),
          let studio = try? Signature(Bundle.main.bundleURL, id: ReleaseVerifier.studioID),
          installed.identity.team == studio.identity.team,
          let actual = try? Signature(running, id: ReleaseVerifier.imeID),
          actual.identity == installed.identity, actual.hash == installed.hash,
          installed.matches(pid: app.processIdentifier), !app.isTerminated else { return false }
    return true
  }

  // NSRunningApplication can keep a terminated IME in its cache. Signal zero
  // only checks PID existence. Permission errors never count as an exit.
  static func hasExited(_ pid: pid_t) -> Bool {
    pid > 1 && Darwin.kill(pid, 0) == -1 && errno == ESRCH
  }

  @MainActor private static func running(at ime: URL) throws -> NSRunningApplication? {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseVerifier.imeID)
      .filter { !$0.isTerminated && !hasExited($0.processIdentifier) }
    guard let app = apps.first else { return nil }
    guard apps.count == 1, app.bundleURL?.standardizedFileURL.path == ime.path else { throw invalid }
    return app
  }

  @MainActor private static func stop(at ime: URL, expected: Signature,
                                     canRestart: @MainActor () async -> Bool) async throws {
    guard let app = try running(at: ime) else { return }
    let pid = app.processIdentifier
    guard pid > 1, await canRestart(), expected.matches(pid: pid),
          try running(at: ime)?.processIdentifier == pid,
          !app.isTerminated, app.terminate() else { throw busy }
    for _ in 0..<50 {
      if hasExited(pid) { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    // Do not kill a slow responder or a replacement launched by macOS.
    guard hasExited(pid), try running(at: ime) == nil else { throw busy }
  }

  private static func start(at ime: URL, zhong: Bool, inventory: Inventory, expected: Signature) async throws {
    guard current(at: ime) == zhong else { throw invalid }
    let registered = LSRegisterURL(ime as CFURL, true) == noErr
    if try await running(at: ime) == nil { try ReleaseVerifier.run("/usr/bin/open", ["-g", ime.path]) }
    guard registered else { throw invalid }
    let binary = ime.appendingPathComponent("Contents/MacOS/MomongaIME")
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(200))
      if let pid = try await running(at: ime)?.processIdentifier,
         (try? await Inventory.read(at: ime, zhong: zhong)) == inventory,
         expected.matches(pid: pid),
         (try? ReleaseVerifier.run(binary.path, ["--health-check"])) != nil,
         try await running(at: ime)?.processIdentifier == pid,
         expected.matches(pid: pid),
         (try? await Inventory.read(at: ime, zhong: zhong)) == inventory { return }
    }
    throw invalid
  }
}
