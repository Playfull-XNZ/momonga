import Darwin
import Foundation

func L(_ zh: String, _ en: String) -> String { en }

// Install, repair, update, login item, residency and uninstall rules, run against a
// temporary home folder. Every system call is replaced: nothing here registers, enables
// or selects an input source, or touches login items, the Keychain or a real app.
@main enum LifecycleTests {
  static func main() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    precondition(home.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path),
                 "Run with HOME inside the test folder")
    try await InstallerChecks.run(root.appendingPathComponent("installer"))
    try await UpdateChecks.run(root.appendingPathComponent("updates"))
    print("Lifecycle checks passed")
  }
}

/// Bundles with just enough structure for the installer. The fake verifier reads their identity.
enum Fixture {
  static let team = "TESTTEAM"

  static func bundle(_ url: URL, version: String, build: Int, binary: String, team: String = team) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    let info: [String: Any] = ["CFBundleShortVersionString": version, "CFBundleVersion": String(build),
                               "CFBundleExecutable": binary, "TestTeam": team]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
      .write(to: url.appendingPathComponent("Contents/Info.plist"))
    let executable = url.appendingPathComponent("Contents/MacOS/" + binary)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
  }

  static func info(_ bundle: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")) else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  }

  static func version(_ bundle: URL) -> String? { info(bundle)?["CFBundleShortVersionString"] as? String }

  /// A damaged signature is simulated with a marker file.
  static func identity(_ bundle: URL) throws -> ReleaseVerifier.Identity {
    guard !FileManager.default.fileExists(atPath: bundle.appendingPathComponent("Contents/damaged").path),
          let info = info(bundle), let team = info["TestTeam"] as? String,
          let version = info["CFBundleShortVersionString"] as? String,
          let build = (info["CFBundleVersion"] as? String).flatMap(Int.init) else {
      throw ReleaseVerifier.rejected("invalid signature")
    }
    return .init(team: team, version: version, build: build, development: false, architecture: .current)
  }

  static func quarantine(_ url: URL) {
    let value = "0083;00000000;Safari;"
    precondition(setxattr(url.path, "com.apple.quarantine", value, value.utf8.count, 0, XATTR_NOFOLLOW) == 0)
  }

  static func isQuarantined(_ url: URL) -> Bool {
    getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
  }
}

enum InstallerChecks {
  final class Log: @unchecked Sendable {
    var stops = 0, registrations = 0, extracts = 0, launches = 0, idleChecks = 0
    var running = false
    var restartsAfterStop = false
  }

  static func system(_ log: Log, newVersion: String = "2.0.0", build: Int = 18,
                     development: Bool = false) -> InputMethodInstaller.System {
    InputMethodInstaller.System(
      verify: { bundle, _, _ in
        let id = try Fixture.identity(bundle)
        return development && bundle.pathExtension == "app" && bundle.lastPathComponent == "小飞鼠.app"
          ? .init(team: id.team, version: id.version, build: id.build, development: true, architecture: id.architecture) : id
      },
      extract: { stage, _ in
        log.extracts += 1
        let ime = stage.appendingPathComponent("Momonga.app")
        try Fixture.bundle(ime, version: newVersion, build: build, binary: "MomongaIME")
        // Archives downloaded with a browser pass their quarantine on to extracted files.
        for path in ["", "Contents", "Contents/MacOS/MomongaIME", "Contents/Info.plist"] {
          Fixture.quarantine(ime.appendingPathComponent(path))
        }
        return ime
      },
      savedZhong: { false },
      isRunning: { _ in log.running },
      stop: { _ in
        log.stops += 1
        log.running = log.restartsAfterStop && log.stops == 1
        return true
      },
      launch: { _ in log.launches += 1; log.running = true },
      isRegistered: { true },
      register: { _ in log.registrations += 1; return true }
    )
  }

  static func stages(_ home: URL) -> [String] {
    let support = home.appendingPathComponent("Library/Application Support/Momonga")
    return ((try? FileManager.default.contentsOfDirectory(atPath: support.path)) ?? []).filter { $0.hasPrefix(".install-") }
  }

  static func run(_ root: URL) async throws {
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let app = root.appendingPathComponent("小飞鼠.app")
    try Fixture.bundle(app, version: "2.0.0", build: 18, binary: "Momonga")

    // V2-T6-1: an install that started from 1.3.8 or 1.4.1 keeps its old input method
    // when the new app is dragged over the old one. It must be replaced from the app.
    for old in [("1.3.8", 14), ("1.4.1", 17)] {
      let home = root.appendingPathComponent("home-" + old.0)
      let log = Log()
      let installer = InputMethodInstaller(home: home, app: app, system: system(log))
      try Fixture.bundle(installer.imeURL, version: old.0, build: old.1, binary: "MomongaIME")
      log.running = true
      _ = try installer.prepare()
      precondition(Fixture.version(installer.imeURL) == "2.0.0", "Kept the \(old.0) input method")
      precondition(log.stops == 1 && log.extracts == 1 && log.launches == 1 && log.registrations == 1)
      precondition(!Fixture.isQuarantined(installer.imeURL)
                   && !Fixture.isQuarantined(installer.imeURL.appendingPathComponent("Contents/MacOS/MomongaIME")))
      precondition(stages(home).isEmpty)
      // A matching copy is left alone.
      _ = try installer.prepare()
      precondition(log.extracts == 1 && log.stops == 1)
    }

    // At launch: outdated, damaged and rebuilt copies are replaced; nothing else is touched.
    func launchCheck(_ name: String, installed: (version: String, build: Int)?, damaged: Bool = false,
                     running: Bool = false, idleAfter: Int = 0, development: Bool = false,
                     expected: InputMethodInstaller.Repair, replaced: Bool) async throws -> Log {
      let home = root.appendingPathComponent("launch-" + name)
      let log = Log()
      let installer = InputMethodInstaller(home: home, app: app, system: system(log, development: development))
      if let installed {
        try Fixture.bundle(installer.imeURL, version: installed.version, build: installed.build, binary: "MomongaIME")
        if damaged { try Data().write(to: installer.imeURL.appendingPathComponent("Contents/damaged")) }
      }
      log.running = running
      let result = await installer.repair(mayRestart: {
        log.idleChecks += 1
        return log.idleChecks > idleAfter
      }, poll: .zero, attempts: 5)
      precondition(result == expected, "\(name): \(result)")
      precondition((Fixture.version(installer.imeURL) == "2.0.0" && log.extracts == 1) == replaced, name)
      precondition(stages(home).isEmpty, name)
      return log
    }
    _ = try await launchCheck("missing", installed: nil, expected: .notInstalled, replaced: false)
    _ = try await launchCheck("current", installed: ("2.0.0", 18), expected: .current, replaced: false)
    _ = try await launchCheck("old", installed: ("1.4.1", 17), expected: .replaced(previous: "1.4.1"), replaced: true)
    _ = try await launchCheck("newer", installed: ("2.1.0", 19), expected: .replaced(previous: "2.1.0"), replaced: true)
    _ = try await launchCheck("rebuilt", installed: ("2.0.0", 17), expected: .replaced(previous: "2.0.0"), replaced: true)
    _ = try await launchCheck("damaged", installed: ("2.0.0", 18), damaged: true,
                              expected: .replaced(previous: "2.0.0"), replaced: true)
    _ = try await launchCheck("development", installed: ("1.4.1", 17), development: true, expected: .skipped, replaced: false)
    // A running copy is only quit at a quiet moment, then started again.
    let quiet = try await launchCheck("typing", installed: ("1.4.1", 17), running: true, idleAfter: 2,
                                      expected: .replaced(previous: "1.4.1"), replaced: true)
    precondition(quiet.idleChecks == 3 && quiet.stops == 1 && quiet.launches == 1 && quiet.running)
    let busy = try await launchCheck("busy", installed: ("1.4.1", 17), running: true, idleAfter: 99,
                                     expected: .busy, replaced: false)
    precondition(busy.stops == 0 && busy.launches == 0 && Fixture.version(root.appendingPathComponent(
      "launch-busy/Library/Input Methods/Momonga.app")) == "1.4.1")

    // A quarantined copy that already matches only loses its quarantine.
    let home = root.appendingPathComponent("launch-quarantined")
    let log = Log()
    let installer = InputMethodInstaller(home: home, app: app, system: system(log))
    try Fixture.bundle(installer.imeURL, version: "2.0.0", build: 18, binary: "MomongaIME")
    Fixture.quarantine(installer.imeURL)
    let cleared = await installer.repair(mayRestart: { true })
    precondition(cleared == .current && !Fixture.isQuarantined(installer.imeURL))
    precondition(log.extracts == 0 && log.stops == 0)

    // Never replace something at that path that is not this user's folder.
    let linked = root.appendingPathComponent("launch-linked")
    let target = InputMethodInstaller(home: linked, app: app, system: system(Log()))
    try fm.createDirectory(at: target.imeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: target.imeURL, withDestinationURL: root.appendingPathComponent("launch-old"))
    if case .failed = await target.repair(mayRestart: { true }) {} else { preconditionFailure("Followed a symlink") }
    precondition((try? target.prepare()) == nil)
    print("Installer: outdated, damaged and rebuilt input methods are replaced at a quiet moment, quarantine removed")
  }
}

enum UpdateChecks {
  static func run(_ root: URL) async throws {
    let fm = FileManager.default
    let app = root.appendingPathComponent("Applications/小飞鼠.app")
    let home = root.appendingPathComponent("home")
    let temporary = root.appendingPathComponent("tmp")
    for folder in [app, home.appendingPathComponent("Library/Application Support/Momonga"), temporary] {
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    func backdate(_ url: URL, _ age: TimeInterval) throws {
      try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }
    func stage(_ state: String?, failedAt: String? = nil, from: String? = "2.0.0", age: TimeInterval = 0) throws -> UUID {
      let id = UUID()
      let appStage = TrustedUpdate.Swap.directory(for: app, id: id)
      let imeStage = TrustedUpdate.Swap.imeStageDirectory(in: home, id: id)
      for folder in [appStage, imeStage] {
        try fm.createDirectory(at: folder.appendingPathComponent("failed.app/Contents"), withIntermediateDirectories: true)
      }
      if let state { try Data((state + "\n").utf8).write(to: appStage.appendingPathComponent("state")) }
      if let failedAt { try Data((failedAt + "\n").utf8).write(to: appStage.appendingPathComponent("failed-at")) }
      var record = ["application": app.path]
      if let from { record["fromVersion"] = from }
      try PropertyListEncoder().encode(record).write(to: appStage.appendingPathComponent("transaction.plist"))
      for folder in [appStage, imeStage] { try backdate(folder, age) }
      return id
    }
    func exists(_ id: UUID) -> (app: Bool, ime: Bool) {
      (fm.fileExists(atPath: TrustedUpdate.Swap.directory(for: app, id: id).path),
       fm.fileExists(atPath: TrustedUpdate.Swap.imeStageDirectory(in: home, id: id).path))
    }

    // V2-T6-3: after a rollback both stage folders, each holding a full copy, stayed behind
    // and the restored app said nothing about the failed update.
    let rolledBack = try stage("rolled-back", failedAt: "launching")
    let running = try stage("launching")
    let interrupted = try stage("switching", age: 3600)
    let older = try stage("rolled-back", failedAt: "switching", from: "1.4.1")
    let own = try stage("launching", age: 3600)
    let outcome = AppUpdate.sweep(app: app, home: home, temporary: temporary, except: own, version: "2.0.0")
    precondition(outcome == .restored(version: "2.0.0", reason: AppUpdate.reason(failedAt: "launching", restored: true)))
    precondition(outcome?.message.contains("2.0.0") == true && outcome?.succeeded == false)
    for id in [rolledBack, interrupted, older] { precondition(exists(id) == (false, false)) }
    for id in [running, own] { precondition(exists(id) == (true, true)) }

    let unrecovered = try stage("recovery-required", failedAt: "switching")
    let partial = AppUpdate.sweep(app: app, home: home, temporary: temporary, except: own, version: "2.0.0")
    precondition(partial == .restored(version: "2.0.0", reason: AppUpdate.reason(failedAt: "switching", restored: false)))
    precondition(exists(unrecovered) == (false, false))
    precondition(AppUpdate.sweep(app: app, home: home, temporary: temporary, except: own, version: "2.0.0") == nil)

    // Leftovers of interrupted downloads, installs and swaps go once they are clearly abandoned.
    let support = home.appendingPathComponent("Library/Application Support/Momonga")
    let orphan = TrustedUpdate.Swap.imeStageDirectory(in: home, id: UUID())
    let leftovers = [orphan, support.appendingPathComponent(".install-" + UUID().uuidString),
                     temporary.appendingPathComponent("momonga-update-" + UUID().uuidString)]
    let recent = [support.appendingPathComponent(".install-" + UUID().uuidString),
                  temporary.appendingPathComponent("momonga-update-" + UUID().uuidString)]
    for folder in leftovers + recent { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    for folder in leftovers { try backdate(folder, 3600) }
    let unrelated = support.appendingPathComponent("settings.json")
    try Data("{}".utf8).write(to: unrelated)
    try backdate(unrelated, 3600)
    _ = AppUpdate.sweep(app: app, home: home, temporary: temporary, except: own, version: "2.0.0")
    precondition(leftovers.allSatisfy { !fm.fileExists(atPath: $0.path) })
    precondition((recent + [unrelated]).allSatisfy { fm.fileExists(atPath: $0.path) } && exists(running) == (true, true))

    // The version the swapper launched reports success once the transaction commits.
    let committing = TrustedUpdate.Swap.directory(for: app, id: own)
    async let updated = AppUpdate.awaitTransaction(own, app: app, version: "2.0.1", poll: .milliseconds(10))
    try await Task.sleep(for: .milliseconds(50))
    try fm.removeItem(at: committing)
    let committed = await updated
    precondition(committed == .updated(version: "2.0.1"))
    precondition(AppUpdate.Outcome.updated(version: "2.0.1").message == "Updated to 2.0.1")
    try Data("recovering\n".utf8).write(to: TrustedUpdate.Swap.directory(for: app, id: running).appendingPathComponent("state"))
    let rolling = await AppUpdate.awaitTransaction(running, app: app, poll: .milliseconds(10))
    precondition(rolling == nil)
    print("Updates: rollbacks reported once, stage folders swept, unfinished swaps kept, commits reported")
    try blockers(root.appendingPathComponent("blockers"))
  }

  // V2-T6-4: a standard account, a copy run from a disk image and a development build all got
  // "Install a signed release". Each now gets a reason and what to do instead.
  static func blockers(_ root: URL) throws {
    let fm = FileManager.default
    let applications = root.appendingPathComponent("Applications")
    let app = applications.appendingPathComponent("小飞鼠.app")
    let home = root.appendingPathComponent("home")
    let inputMethods = home.appendingPathComponent("Library/Input Methods")
    for folder in [app, inputMethods] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    func blocker(_ app: URL = app, signed: Bool = true, ime: Bool = true) -> TrustedUpdate.Blocker? {
      TrustedUpdate.selfUpdateBlocker(app: app, home: home, signed: { _ in signed }, verifiedIME: { _ in ime })
    }
    precondition(blocker() == nil)
    precondition(blocker(signed: false) == .unsigned && blocker(ime: false) == .inputMethod)
    let translocated = root.appendingPathComponent("AppTranslocation/\(UUID().uuidString)/d/小飞鼠.app")
    try fm.createDirectory(at: translocated, withIntermediateDirectories: true)
    precondition(blocker(translocated) == .notInApplications)
    if getuid() != 0 {
      for (folder, expected) in [(applications, TrustedUpdate.Blocker.noPermission), (app, .noPermission),
                                 (inputMethods, .inputMethodFolder)] {
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        precondition(blocker() == expected, "\(folder.lastPathComponent)")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
      }
    }
    precondition(blocker() == nil)
    let cases: [TrustedUpdate.Blocker] = [.notInApplications, .noPermission, .inputMethodFolder, .unsigned, .inputMethod]
    precondition(Set(cases.map(\.message)).count == cases.count)
    precondition(TrustedUpdate.Blocker.noPermission.message.contains("administrator"))
    precondition(TrustedUpdate.Blocker.notInApplications.message.contains("Applications"))
    print("Updates: blocked installs say why and what to do instead")
  }
}
