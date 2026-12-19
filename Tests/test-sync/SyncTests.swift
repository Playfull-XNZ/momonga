import Foundation

enum SquirrelApp {
  static let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
  static let userDir = root.appendingPathComponent("user", isDirectory: true)
}

final class SquirrelApplicationDelegate {
  final class Panel { var isVisible = false }
  final class Rime {
    var busy = false
    var starts = true
    var calls = 0
    func is_maintenance_mode() -> Bool { busy }
    func sync_user_data() -> Bool { calls += 1; return starts }
  }
  var panel: Panel? = Panel()
  let rimeAPI = Rime()
  var suppressDeployNotifications = false
}

@main
enum SyncTests {
  static let fm = FileManager.default
  static let user = SquirrelApp.userDir
  static let directory = SquirrelApp.root.appendingPathComponent("sync", isDirectory: true)
  static let location = RimeSyncLocation(installationId: "local", syncDir: directory, userDir: user)
  static let export = directory.appendingPathComponent("local/wanxiang.userdb.txt")
  static let remote = directory.appendingPathComponent("peer/wanxiang.userdb.txt")
  static let dbFile = user.appendingPathComponent("wanxiang.userdb/000001.ldb")

  static func put(_ url: URL, _ text: String = "sample") throws {
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url, options: .atomic)
  }

  static func scanTests() throws {
    let missing = try? RimeSyncSnapshot.read(location)
    precondition(missing == nil && !fm.fileExists(atPath: directory.path))
    try put(directory.appendingPathComponent("local/installation.yaml"))
    let empty = try RimeSyncSnapshot.read(location)
    precondition(empty.confirmsExport(after: empty))
    try put(dbFile)
    try put(remote)
    try put(export)
    let placeholder = directory.appendingPathComponent("peer/.other.userdb.txt.icloud")
    try put(placeholder)
    var downloads: [URL] = []
    let pending = try? RimeSyncSnapshot.read(location, download: { downloads.append($0) })
    precondition(pending == nil && downloads.map(\.lastPathComponent) == [placeholder.lastPathComponent])
    try fm.removeItem(at: placeholder)
    for state: RimeSyncSnapshot.Availability in [.download, .conflict, .unavailable, .uploading] {
      downloads.removeAll()
      let blocked = try? RimeSyncSnapshot.read(location, download: { downloads.append($0) },
        inspect: { url, own in
          if state == .uploading { return own ? .uploading : .ready }
          return url.path == remote.path ? state : .ready
        })
      precondition(blocked == nil && downloads.count == (state == .download ? 1 : 0))
    }
    let snapshot = try RimeSyncSnapshot.read(location)
    precondition(!snapshot.confirmsExport(after: snapshot))
    try put(export, "new export")
    let newer = try RimeSyncSnapshot.read(location)
    precondition(newer.confirmsExport(after: snapshot))
    var progress = RimeSyncProgress()
    let now = Date()
    progress.complete(snapshot, at: now)
    precondition(!progress.needsSync(newer, at: now))
    try put(dbFile, "new local")
    let local = try RimeSyncSnapshot.read(location)
    precondition(!progress.needsSync(local, at: now))
    precondition(progress.needsSync(local, at: now.addingTimeInterval(901)))
    try fm.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: dbFile.path)
    let later = try RimeSyncSnapshot.read(location)
    precondition(snapshot.checkpoint(afterExport: later).local != later.local)
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12)], ofItemAtPath: dbFile.path)
    let rotated = try RimeSyncSnapshot.read(location)
    precondition(snapshot.checkpoint(afterExport: rotated).local == rotated.local)
    var date = now
    for delay: Double in [300, 600, 1200, 2400, 3600, 3600] {
      progress.fail(at: date)
      precondition(progress.completedAt == now && !progress.canCheck(at: date))
      date.addTimeInterval(delay)
      precondition(progress.retryAfter == date && progress.needsSync(newer, at: date))
    }
    progress.complete(newer, at: date)
    precondition(progress.retryAfter == nil)
    progress.fail(at: date)
    precondition(progress.retryAfter == date.addingTimeInterval(300))
  }

  @MainActor
  static func wait(_ condition: () -> Bool) async throws {
    let end = Date().addingTimeInterval(3)
    while !condition() {
      precondition(Date() < end, "Sync test timed out")
      try await Task.sleep(nanoseconds: 10_000_000)
    }
  }

  @MainActor
  static func gates() async throws {
    let delegate = SquirrelApplicationDelegate()
    for flags in 1..<32 {
      delegate.panel?.isVisible = flags & 1 != 0
      delegate.rimeAPI.busy = flags & 2 != 0
      let sync = SquirrelICloudSync(delegate: delegate, idle: { flags & 4 == 0 },
        isDeploying: { flags & 8 != 0 }, isDictationActive: { flags & 16 != 0 })
      precondition(sync.timeoutForTest == 60)
      sync.checkAndSyncIfNeeded()
      precondition(!sync.checking && delegate.rimeAPI.calls == 0)
    }
    delegate.panel?.isVisible = false
    delegate.rimeAPI.busy = false
    let lock = user.appendingPathComponent(SquirrelICloudSync.lockFileName)
    let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
    let sync = SquirrelICloudSync(delegate: delegate, idle: { true })
    sync.checkAndSyncIfNeeded()
    try await wait { !sync.checking }
    precondition(delegate.rimeAPI.calls == 0 && sync.progress.retryAfter == nil)
    close(fd)
    try fm.removeItem(at: lock)
    try fm.createSymbolicLink(at: lock, withDestinationURL: user.appendingPathComponent("installation.yaml"))
    sync.checkAndSyncIfNeeded()
    try await wait { !sync.checking }
    precondition(delegate.rimeAPI.calls == 0 && sync.progress.retryAfter != nil)
    try fm.removeItem(at: lock)
    var preparing = false
    let reentrant = SquirrelICloudSync(delegate: delegate, idle: { true },
      isDictationActive: { preparing }, prepareForSync: { preparing = true })
    reentrant.checkAndSyncIfNeeded()
    try await wait { !reentrant.checking }
    precondition(preparing && delegate.rimeAPI.calls == 0)
  }

  @MainActor
  static func lifecycleTests() async throws {
    for scenario in ["refused", "failure", "timeout", "no-start", "no-export", "maintenance", "stopped", "complete"] {
      let delegate = SquirrelApplicationDelegate()
      delegate.rimeAPI.starts = scenario != "refused"
      let sync = SquirrelICloudSync(delegate: delegate, timeout: scenario == "complete" ? 2 : 0.6,
                                   idle: { true })
      sync.checkAndSyncIfNeeded()
      try await wait { delegate.rimeAPI.calls == 1 }
      if scenario != "refused" {
        precondition(sync.isAwaitingCompletion && delegate.suppressDeployNotifications)
        if scenario != "no-start" { sync.observeDeployment("start") }
        if scenario != "no-export" { try put(export, "export " + scenario) }
        if scenario == "maintenance" { delegate.rimeAPI.busy = true }
        if scenario == "stopped" { sync.stop() }
        if scenario == "complete" {
          let late = directory.appendingPathComponent("other/late.userdb.txt")
          try put(late, "old mtime but newly arrived")
          try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12)], ofItemAtPath: late.path)
        }
        if scenario != "timeout" { sync.observeDeployment(scenario == "failure" ? "failure" : "success") }
      }
      try await wait { !sync.isAwaitingCompletion }
      precondition(!delegate.suppressDeployNotifications)
      if scenario == "complete" {
        precondition(sync.progress.completedAt != nil && sync.progress.retryAfter == nil)
        let after = try RimeSyncSnapshot.read(location)
        precondition(sync.progress.needsSync(after, at: Date()))
      } else {
        sync.observeDeployment("success")
        precondition(sync.progress.completedAt == nil && sync.progress.confirmed == nil)
        if scenario != "stopped" {
          precondition(sync.progress.retryAfter != nil)
          sync.checkAndSyncIfNeeded()
          precondition(delegate.rimeAPI.calls == 1)
        }
      }
    }
  }

  @MainActor
  static func manualSyncTests() async throws {
    // Explicit sync also supports librime's default directory without iCloud.
    try fm.removeItem(at: user.appendingPathComponent("installation.yaml"))
    let lock = user.appendingPathComponent(SquirrelICloudSync.lockFileName)
    let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
    defer { close(fd) }
    let delegate = SquirrelApplicationDelegate()
    var dictating = false
    var preparations = 0
    var completions = 0
    let sync = SquirrelICloudSync(delegate: delegate, idle: { false },
      isDictationActive: { dictating }, prepareForSync: { preparations += 1 },
      onLibrimeSyncEnded: { completions += 1 })
    sync.requestManualSync(quiet: true)
    sync.requestManualSync(quiet: false)
    precondition(preparations == 0 && delegate.rimeAPI.calls == 0)
    dictating = true
    precondition(flock(fd, LOCK_UN) == 0)
    try await Task.sleep(nanoseconds: 320_000_000)
    precondition(preparations == 0 && delegate.rimeAPI.calls == 0)
    dictating = false
    try await wait { delegate.rimeAPI.calls == 1 }
    precondition(sync.isLibrimeSyncActive && !delegate.suppressDeployNotifications)
    precondition(preparations == 1 && flock(fd, LOCK_EX | LOCK_NB) != 0)
    sync.requestManualSync(quiet: true)
    sync.observeDeployment("start")
    delegate.rimeAPI.busy = true
    sync.observeDeployment("success")
    precondition(completions == 1 && !sync.isAwaitingCompletion && delegate.rimeAPI.calls == 1)
    precondition(flock(fd, LOCK_EX | LOCK_NB) != 0)
    delegate.rimeAPI.busy = false
    try await wait { flock(fd, LOCK_EX | LOCK_NB) == 0 }
    precondition(flock(fd, LOCK_UN) == 0)

    for scenario in ["blocked", "stopped", "refused", "timeout", "failure", "success"] {
      let client = SquirrelApplicationDelegate()
      client.panel?.isVisible = scenario == "blocked"
      client.rimeAPI.starts = scenario != "refused"
      var busy = false
      let manual = SquirrelICloudSync(delegate: client, timeout: 0.4, idle: { false },
        isDictationActive: { busy }, prepareForSync: { busy = scenario == "stopped" })
      manual.requestManualSync(quiet: true)
      if scenario == "stopped" {
        manual.stop()
        busy = false
        try await Task.sleep(nanoseconds: 300_000_000)
      } else if scenario == "blocked" {
        try await wait { !manual.manualQueued }
      } else if scenario != "refused" {
        precondition(client.suppressDeployNotifications && flock(fd, LOCK_EX | LOCK_NB) != 0)
        manual.observeDeployment("start")
        if scenario != "timeout" { manual.observeDeployment(scenario) }
        try await wait { !manual.isAwaitingCompletion }
      }
      precondition(client.rimeAPI.calls == (["blocked", "stopped"].contains(scenario) ? 0 : 1))
      precondition(!client.suppressDeployNotifications && manual.progress.retryAfter == nil)
      precondition(!manual.checking && !manual.manualQueued && flock(fd, LOCK_EX | LOCK_NB) == 0)
      precondition(flock(fd, LOCK_UN) == 0)
    }
  }

  @MainActor
  static func main() async throws {
    try put(user.appendingPathComponent("installation.yaml"),
            "installation_id: local\nsync_dir: \"\(directory.path)\"\n")
    try scanTests()
    try await gates()
    try await lifecycleTests()
    try await manualSyncTests()
    print("Sync tests passed")
  }
}

extension SquirrelICloudSync {
  var checking: Bool { checkID != nil }
  var manualQueued: Bool { pendingManual != nil }
  var timeoutForTest: TimeInterval { timeout }
}
