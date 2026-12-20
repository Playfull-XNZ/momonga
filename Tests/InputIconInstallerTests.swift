import Foundation

@MainActor
enum InputIconInstallerTests {
  private typealias Installer = InputIconInstaller
  private typealias Inventory = Installer.Inventory

  static func run() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    checkTranslocation(in: root)
    checkChoices()
    try checkExit()
    try checkRegistration(in: root)
    for scenario in Scenario.allCases { try await checkExchange(scenario, in: root) }
    print("Input icons: registration, idle gate, atomic exchange, restart and rollback passed")
  }

  private static func checkTranslocation(in root: URL) {
    let uuid = UUID().uuidString
    let suffix = "AppTranslocation/\(uuid)/d/Momonga.app"
    precondition(Installer.isTranslocatedBundle(root.appendingPathComponent(suffix), temporary: root))
    for path in ["extra/" + suffix, suffix + "/extra", "AppTranslocation/fake/d/Momonga.app",
                 "AppTranslocation/\(uuid)/d/Other.app", "AppTranslocation/\(uuid)/x/Momonga.app"] {
      precondition(!Installer.isTranslocatedBundle(root.appendingPathComponent(path), temporary: root))
    }
  }

  private static func checkChoices() {
    typealias Choice = InputIconChoice
    let suite = "app.momonga.test.icons." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    precondition(Choice.allCases == [.momonga, .zhong])
    precondition(Choice.load(installedZhong: false, in: defaults) == .momonga)
    precondition(!Choice.savedZhong(in: defaults))
    // Both starting icons, all four-action sequences and app relaunches.
    for initial in Choice.allCases {
      for sequence in 0..<16 {
        defaults.removePersistentDomain(forName: suite)
        initial.save(replacing: initial, in: defaults, boot: "A")
        var current = initial
        for step in 0..<4 {
          let next: Choice = sequence & (1 << step) == 0 ? .momonga : .zhong
          let pending = next.save(replacing: current, in: defaults, boot: "A")
          precondition(pending == (initial.usesZhong != next.usesZhong))
          precondition(Choice.savedZhong(in: defaults) == next.usesZhong)
          current = Choice.load(installedZhong: next.usesZhong, in: defaults, boot: "A")
          precondition(current == next && current.needsRestart(in: defaults, boot: "A") == pending)
        }
        let rebooted = Choice.load(installedZhong: current.usesZhong, in: defaults, boot: "B")
        precondition(rebooted == current && !rebooted.needsRestart(in: defaults, boot: "B"))
      }
    }
    // External restoration to the default component invalidates stale preferences.
    Choice.zhong.save(replacing: .momonga, in: defaults)
    let restored = Choice.load(installedZhong: false, in: defaults)
    precondition(restored == .momonga && !Choice.savedZhong(in: defaults) && !restored.needsRestart(in: defaults))
  }

  private static func checkExit() throws {
    precondition(!Installer.hasExited(0) && !Installer.hasExited(-1) && !Installer.hasExited(getpid()))
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try child.run()
    let pid = child.processIdentifier
    child.waitUntilExit()
    precondition(Installer.hasExited(pid))
  }

  // A matched pair of cached icons is expected before reboot. A different
  // installation, mixed modes, changed keyboard or duplicate ID still fails.
  private static func checkRegistration(in root: URL) throws {
    let icon = root.appendingPathComponent("rime-zhong.pdf")
    let parent = ReleaseVerifier.imeID
    let hans = parent + ".Hans", hant = parent + ".Hant"
    let records: [Inventory.Source] = [(parent, true, nil), (hans, true, icon), (hant, false, icon), ("ABC", true, nil)]
    func snapshot(_ sources: [Inventory.Source], _ selected: String = "ABC") -> Inventory? {
      try? Inventory(selected: selected, sources: sources, expectedIcon: icon)
    }
    let initial = snapshot(records)
    precondition(initial != nil && snapshot(records.reversed()) == initial)
    precondition(snapshot(records, hans) != initial)
    precondition(snapshot(records + [records[1]]) == nil && snapshot(records + [records[0]]) == nil)
    precondition(snapshot(Array(records.dropFirst())) == nil)
    var changed = records
    changed[2].enabled = true
    precondition(snapshot(changed, hant) != nil && snapshot(changed) != initial)
    changed[1].enabled = false
    precondition(snapshot(changed, hant) != nil && snapshot(changed) != initial)
    let old = root.appendingPathComponent("rime-momonga.pdf")
    var cached = records
    cached[1].icon = old
    cached[2].icon = old
    precondition(snapshot(cached) == initial)
    let reverse = try Inventory(selected: "ABC", sources: records, expectedIcon: old)
    precondition(reverse == initial)
    for invalid in [root.appendingPathComponent("other.pdf"), root.appendingPathComponent("other/rime-zhong.pdf")] {
      cached[1].icon = invalid
      cached[2].icon = invalid
      precondition(snapshot(cached) == nil)
    }
    for index in 1...2 {
      var stale = records
      stale[index].icon = root.appendingPathComponent("rime-momonga.pdf")
      precondition(snapshot(stale) == nil)
      stale[index].icon = nil
      precondition(snapshot(stale) == nil)
    }
  }

  private enum Scenario: CaseIterable {
    case success, busy, cancelled, stopFailed, stageLost, autoRelaunch, unhealthy
    case busyDuringRollback, rollbackStopFailed, rollbackRelaunch, restoreFailed, externalInstall
  }

  // Only disposable directories are exchanged. All process and system calls are simulated.
  private static func checkExchange(_ scenario: Scenario, in root: URL) async throws {
    let fm = FileManager.default
    let dir = root.appendingPathComponent(String(describing: scenario))
    let live = dir.appendingPathComponent("live")
    let staged = dir.appendingPathComponent("staged")
    for (url, data) in [(live, "old"), (staged, "new")] {
      try fm.createDirectory(at: url, withIntermediateDirectories: true)
      try Data(data.utf8).write(to: url.appendingPathComponent("payload"))
    }
    let original = try Installer.Directory(live)
    let next = try Installer.Directory(staged)
    precondition(Installer.current(at: live) == nil)
    var log = [String]()
    let operation = Task { @MainActor in
      if scenario == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
      try await Installer.exchange(at: live, original: original, staged: staged, canRestart: {
        log.append("idle")
        return scenario != .busy && !(scenario == .busyDuringRollback && log.count > 1)
      }, reserve: {
        // Only the before/after directory identity changes, never a real instance lock.
        let current = try? Installer.Directory(live)
        if scenario == .autoRelaunch || (scenario == .rollbackRelaunch && current == next) { return .alreadyLocked }
        return .acquired([])
      }, stop: { rollback in
        log.append(rollback ? "stopNew" : "stopOld")
        if scenario == .stopFailed || (rollback && scenario == .rollbackStopFailed) { throw POSIXError(.EBUSY) }
        if scenario == .stageLost { try fm.removeItem(at: staged) }
      }, start: { changed in
        log.append(changed ? "new" : "old")
        let bytes = try Data(contentsOf: live.appendingPathComponent("payload"))
        precondition(bytes == Data((changed ? "new" : "old").utf8))
        if scenario == .externalInstall {
          try fm.moveItem(at: live, to: dir.appendingPathComponent("displaced"))
          try fm.createDirectory(at: live, withIntermediateDirectories: false)
        }
        if changed && scenario != .success || scenario == .restoreFailed { throw POSIXError(.EIO) }
      })
    }
    let succeeded = (try? await operation.value) != nil
    precondition(succeeded == (scenario == .success))
    let after = try Installer.Directory(live)
    if scenario == .externalInstall {
      let backup = try Installer.Directory(staged)
      precondition(after != next && after != original && backup == original)
    } else if [.busyDuringRollback, .rollbackStopFailed, .rollbackRelaunch].contains(scenario) {
      let backup = try Installer.Directory(staged)
      precondition(after == next && backup == original, "Must not move a busy or unconfirmed running component")
    } else {
      precondition(after == (succeeded ? next : original))
    }
    switch scenario {
    case .success, .externalInstall: precondition(log == ["idle", "stopOld", "new"])
    case .busy, .cancelled: precondition(log == ["idle"])
    case .stopFailed: precondition(log == ["idle", "stopOld"])
    case .stageLost, .autoRelaunch: precondition(log == ["idle", "stopOld", "old"])
    case .unhealthy, .restoreFailed: precondition(log == ["idle", "stopOld", "new", "idle", "stopNew", "old"])
    case .busyDuringRollback: precondition(log == ["idle", "stopOld", "new", "idle"])
    case .rollbackStopFailed, .rollbackRelaunch: precondition(log == ["idle", "stopOld", "new", "idle", "stopNew"])
    }
  }
}
