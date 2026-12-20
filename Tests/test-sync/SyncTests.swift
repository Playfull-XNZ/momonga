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
    precondition(empty.local.isEmpty && empty.remote.isEmpty)
    let journal = dbFile.deletingLastPathComponent().appendingPathComponent("000002.log")
    try put(dbFile)
    try put(journal)
    try put(remote)
    try put(export)
    let placeholder = directory.appendingPathComponent("peer/.other.userdb.txt.icloud")
    try put(placeholder)
    try RimeSyncSafety.validate(userDir: user, syncDir: directory)
    var downloads: [URL] = []
    let pending = try? RimeSyncSnapshot.read(location, download: { downloads.append($0) })
    precondition(pending == nil && downloads.map(\.lastPathComponent) == [placeholder.lastPathComponent])
    try fm.removeItem(at: placeholder)
    for state: RimeSyncSnapshot.Availability in [.download, .conflict, .unavailable] {
      downloads.removeAll()
      let blocked = try? RimeSyncSnapshot.read(location, download: { downloads.append($0) },
        inspect: { $0.path == remote.path ? state : .ready })
      precondition(blocked == nil && downloads.count == (state == .download ? 1 : 0))
    }
    // This Mac's own export folder is librime's to write. It is never inspected or counted.
    let own = directory.appendingPathComponent("local")
    let snapshot = try RimeSyncSnapshot.read(location, inspect: { url in
      precondition(!url.path.hasPrefix(own.path + "/") && url.path != own.path, "Inspected this Mac's own export")
      return .ready
    })
    precondition(snapshot.remote.keys.sorted() == ["peer/wanxiang.userdb.txt"] && snapshot.local.count == 2)
    var progress = RimeSyncProgress()
    let now = Date()
    progress.complete(snapshot, at: now)
    try put(export, "new export")
    let exported = try RimeSyncSnapshot.read(location)
    precondition(!progress.needsSync(exported, at: now.addingTimeInterval(901)))
    // The deployer rewrites its databases before it reports success.
    try put(dbFile, "rotated by the sync")
    try fm.setAttributes([.modificationDate: now.addingTimeInterval(-1)], ofItemAtPath: dbFile.path)
    try fm.removeItem(at: journal)
    let rotated = try RimeSyncSnapshot.read(location)
    precondition(rotated.local != snapshot.local && !progress.needsSync(rotated, at: now.addingTimeInterval(901)))
    // Typing afterwards counts once the quiet period has passed.
    try fm.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: dbFile.path)
    let typed = try RimeSyncSnapshot.read(location)
    precondition(!progress.needsSync(typed, at: now.addingTimeInterval(899)))
    precondition(progress.needsSync(typed, at: now.addingTimeInterval(901)))
    // A restored dictionary keeps its old date and still counts.
    try fm.setAttributes([.modificationDate: now.addingTimeInterval(-1)], ofItemAtPath: dbFile.path)
    let yaml = user.appendingPathComponent("personal.dict.yaml")
    try put(yaml, "restored")
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12)], ofItemAtPath: yaml.path)
    let restored = try RimeSyncSnapshot.read(location)
    precondition(progress.needsSync(restored, at: now.addingTimeInterval(901)))
    try fm.removeItem(at: yaml)
    // Another Mac's export counts at once, whatever its date.
    try put(remote, "peer update")
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12)], ofItemAtPath: remote.path)
    let newer = try RimeSyncSnapshot.read(location)
    precondition(progress.needsSync(newer, at: now))
    precondition(!progress.needsSync(rotated, at: now.addingTimeInterval(86399)))
    precondition(progress.needsSync(rotated, at: now.addingTimeInterval(86400)))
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
  // librime rewrites its export on every pass. Another Mac's export with the
  // same words under a new date must not start a pass here, or two Macs would
  // keep starting each other's sync for as long as both are awake.
  static func peerRewrites() throws {
    let words = try String(contentsOf: remote, encoding: .utf8)
    var progress = RimeSyncProgress()
    let now = Date()
    progress.complete(try RimeSyncSnapshot.read(location), at: now)
    try put(remote, words)
    let later = now.addingTimeInterval(120)
    try fm.setAttributes([.modificationDate: later], ofItemAtPath: remote.path)
    let rewritten = try RimeSyncSnapshot.read(location)
    precondition(!progress.needsSync(rewritten, at: now.addingTimeInterval(180)),
                 "Another Mac's unchanged export started a sync")
    // New words count even when the size and the date stay the same.
    try put(remote, String(words.dropLast()) + "!")
    try fm.setAttributes([.modificationDate: later], ofItemAtPath: remote.path)
    let edited = try RimeSyncSnapshot.read(location)
    precondition(progress.needsSync(edited, at: now.addingTimeInterval(180)))
  }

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
    let sync = SquirrelICloudSync(delegate: delegate, idle: { true })
    let paused = user.appendingPathComponent(".momonga-auto-sync-paused")
    try put(paused, "")
    sync.checkAndSyncIfNeeded()
    try await wait { !sync.checking }
    precondition(delegate.rimeAPI.calls == 0 && sync.progress.retryAfter == nil)
    try fm.removeItem(at: paused)
    let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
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
  static func linkSafety() async throws {
    // librime copies even unlisted *.txt and *.yaml files into its device
    // backup. No sync entry point may forward a linked file to librime.
    let outside = SquirrelApp.root.appendingPathComponent("outside.txt")
    try put(outside, "synthetic")
    let redirected = SquirrelApp.root.appendingPathComponent("redirected")
    try fm.createSymbolicLink(at: redirected, withDestinationURL: directory)
    defer { try? fm.removeItem(at: redirected) }
    let fresh = directory.appendingPathComponent("new-folder")
    try RimeSyncSafety.validate(userDir: user, syncDir: fresh)
    precondition(!fm.fileExists(atPath: fresh.path))
    for target in [redirected, redirected.appendingPathComponent("new-folder")] {
      do {
        try RimeSyncSafety.validate(userDir: user, syncDir: target)
        preconditionFailure("Accepted a redirected sync destination")
      } catch RimeSyncSafety.Issue.symbolicLink {}
    }
    for link in [
      user.appendingPathComponent("note.txt"), user.appendingPathComponent(".extra.yaml"),
      user.appendingPathComponent("other.userdb"), dbFile.deletingLastPathComponent().appendingPathComponent("LOCK"),
      directory.appendingPathComponent("anotherDevice"), directory.appendingPathComponent("peer/other.userdb.txt"),
      directory.appendingPathComponent("local/personal.dict.yaml")
    ] {
      try fm.createSymbolicLink(at: link, withDestinationURL: outside)
      defer { try? fm.removeItem(at: link) }
      for quiet in [nil, true, false] {
        let delegate = SquirrelApplicationDelegate()
        let sync = SquirrelICloudSync(delegate: delegate, idle: { true })
        if let quiet { sync.requestManualSync(quiet: quiet) }
        else { sync.checkAndSyncIfNeeded() }
        try await wait { delegate.rimeAPI.calls > 0 || (!sync.checking && !sync.manualQueued) }
        precondition(delegate.rimeAPI.calls == 0, "Followed a link during sync: \(link.lastPathComponent)")
      }
    }
    precondition((try? String(contentsOf: outside, encoding: .utf8)) == "synthetic")

    // A user-requested menu sync remains available after removing a link,
    // even if auto-sync has since been paused.
    let paused = user.appendingPathComponent(".momonga-auto-sync-paused")
    try put(paused, "")
    defer { try? fm.removeItem(at: paused) }
    let delegate = SquirrelApplicationDelegate()
    let sync = SquirrelICloudSync(delegate: delegate, idle: { false })
    sync.requestManualSync(quiet: true)
    try await wait { !sync.manualQueued }
    precondition(delegate.rimeAPI.calls == 0)
    sync.requestManualSync(quiet: false)
    try await wait { !sync.manualQueued }
    precondition(delegate.rimeAPI.calls == 1)
    sync.observeDeployment("start")
    sync.observeDeployment("success")
    precondition(!sync.checking)
  }

  @MainActor
  static func lifecycleTests() async throws {
    let lock = user.appendingPathComponent(SquirrelICloudSync.lockFileName)
    for scenario in ["refused", "failure", "timeout", "no-start", "stopped", "maintenance", "complete"] {
      let delegate = SquirrelApplicationDelegate()
      delegate.rimeAPI.starts = scenario != "refused"
      var ended = 0
      let sync = SquirrelICloudSync(delegate: delegate, timeout: 0.6, idle: { true },
                                   onLibrimeSyncEnded: { ended += 1 })
      sync.checkAndSyncIfNeeded()
      try await wait { delegate.rimeAPI.calls == 1 }
      if scenario != "refused" {
        precondition(sync.isLibrimeSyncActive && delegate.suppressDeployNotifications)
        if scenario != "no-start" { sync.observeDeployment("start") }
        try put(export, "export " + scenario)
        if scenario == "maintenance" { delegate.rimeAPI.busy = true }
        if scenario == "stopped" { sync.stop() }
        if scenario == "complete" {
          let late = directory.appendingPathComponent("other/late.userdb.txt")
          try put(late, "old mtime but newly arrived")
          try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12)], ofItemAtPath: late.path)
        }
        if scenario != "timeout" { sync.observeDeployment(scenario == "failure" ? "failure" : "success") }
      }
      try await wait { !sync.isLibrimeSyncActive }
      precondition(!delegate.suppressDeployNotifications)
      if scenario == "complete" || scenario == "maintenance" {
        // librime's success completes the pass. Uploading the export is iCloud's job.
        precondition(sync.progress.completedAt != nil && sync.progress.retryAfter == nil && ended == 1)
        let after = try RimeSyncSnapshot.read(location)
        // A peer file that arrived during the pass starts another one.
        precondition(sync.progress.needsSync(after, at: Date()) == (scenario == "complete"))
        if scenario == "maintenance" {
          // The write lock stays with librime until its maintenance ends.
          let fd = open(lock.path, O_RDWR | O_NOFOLLOW)
          precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) != 0)
          delegate.rimeAPI.busy = false
          try await wait { flock(fd, LOCK_EX | LOCK_NB) == 0 }
          close(fd)
        }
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
    let yaml = user.appendingPathComponent("installation.yaml")
    let original = try String(contentsOf: yaml, encoding: .utf8)
    // librime takes a tilde literally. Never validate an expanded path and
    // then invoke the exporter with a relative path to a different folder.
    for path in ["~/sync", "relative", "/", directory.appendingPathComponent("missing").path] {
      let text = "installation_id: local\nsync_dir: \"\(path)\"\n"
      try put(yaml, text)
      let config = RimeSyncConfiguration(at: yaml)
      precondition(config.path == path && config.directory == nil)
      let delegate = SquirrelApplicationDelegate()
      let sync = SquirrelICloudSync(delegate: delegate)
      sync.requestManualSync(quiet: false)
      try await wait { !sync.manualQueued }
      precondition(delegate.rimeAPI.calls == 0)
      let repaired = RimeSyncConfiguration.updating(text, directory: directory.path)
      precondition(repaired == original)
    }

    // Explicit sync also supports librime's default directory without iCloud.
    try fm.removeItem(at: yaml)
    let local = user.appendingPathComponent("sync")
    try fm.createSymbolicLink(at: local, withDestinationURL: directory)
    let denied = SquirrelApplicationDelegate()
    let redirected = SquirrelICloudSync(delegate: denied)
    redirected.requestManualSync(quiet: false)
    try await wait { !redirected.manualQueued }
    precondition(denied.rimeAPI.calls == 0)
    try fm.removeItem(at: local)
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
    let paused = user.appendingPathComponent(".momonga-auto-sync-paused")
    sync.requestManualSync(quiet: true)
    try put(paused, "")
    precondition(flock(fd, LOCK_UN) == 0)
    try await wait { !sync.manualQueued }
    precondition(preparations == 0 && delegate.rimeAPI.calls == 0)
    try fm.removeItem(at: paused)
    precondition(flock(fd, LOCK_EX | LOCK_NB) == 0)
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
    precondition(completions == 1 && !sync.isLibrimeSyncActive && delegate.rimeAPI.calls == 1)
    precondition(flock(fd, LOCK_EX | LOCK_NB) != 0)
    delegate.rimeAPI.busy = false
    try await wait { flock(fd, LOCK_EX | LOCK_NB) == 0 }
    precondition(flock(fd, LOCK_UN) == 0)

    let unstarted = ["blocked", "cancelled", "stopped", "refused"]
    for scenario in unstarted + ["timeout", "failure", "success"] {
      let client = SquirrelApplicationDelegate()
      client.panel?.isVisible = scenario == "blocked"
      client.rimeAPI.starts = scenario != "refused"
      var busy = false
      let manual = SquirrelICloudSync(delegate: client, timeout: 0.4, idle: { false },
        isDictationActive: { busy }, prepareForSync: { busy = scenario == "stopped" })
      manual.requestManualSync(quiet: true)
      if scenario == "cancelled" || scenario == "stopped" {
        if scenario == "stopped" { try await wait { busy } }
        manual.stop()
        busy = false
        try await Task.sleep(nanoseconds: 300_000_000)
      }
      try await wait { !manual.manualQueued }
      if !unstarted.contains(scenario) {
        precondition(client.suppressDeployNotifications && flock(fd, LOCK_EX | LOCK_NB) != 0)
        manual.observeDeployment("start")
        if scenario != "timeout" { manual.observeDeployment(scenario) }
        try await wait { !manual.isLibrimeSyncActive }
      }
      precondition(client.rimeAPI.calls == (["blocked", "cancelled", "stopped"].contains(scenario) ? 0 : 1))
      precondition(!client.suppressDeployNotifications && manual.progress.retryAfter == nil)
      precondition(!manual.checking && !manual.manualQueued && flock(fd, LOCK_EX | LOCK_NB) == 0)
      precondition(flock(fd, LOCK_UN) == 0)
    }
  }

  static func configuration() throws {
    let root = SquirrelApp.root.appendingPathComponent("quoted", isDirectory: true)
    let yaml = root.appendingPathComponent("installation.yaml")
    for name in ["plain", "资料 #1", "Mac's", #"a"b"#, #"a\b"#, "trailing "] {
      let dir = root.appendingPathComponent(name, isDirectory: true)
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      let single = "'" + dir.path.replacingOccurrences(of: "'", with: "''") + "'"
      let double = "\"" + dir.path.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"") + "\""
      for newline in ["\n", "\r\n"] {
        let id = "installation_id : '中文' # device"
        let untouched = "other: 'untouched # value'"
        for keys in [[id], ["installation_id: old", id, "sync_dir: /old", "sync_dir : /stale"]] {
          let text = ([untouched] + keys).joined(separator: newline)
          let updated = RimeSyncConfiguration.updating(text, directory: dir.path)
          precondition(updated.hasPrefix(untouched + newline + id + newline))
          precondition(updated.components(separatedBy: newline).count == 4)
          precondition(RimeSyncConfiguration.updating(updated, directory: dir.path) == updated)
          try put(yaml, updated)
          let read = SquirrelICloudSync.testConfiguration(root)
          precondition(read?.installationId == "中文" && read?.syncDir.path == dir.path)
        }
      }
      for path in [double, single] {
        try put(yaml, "installation_id: '中文' # id\nsync_dir: \(path) # location\n")
        let config = SquirrelICloudSync.testConfiguration(root)
        guard config?.syncDir.path == dir.path && config?.installationId == "中文" else {
          throw NSError(domain: "Quoted sync folder \(name) failed to resolve", code: 1)
        }
      }
    }
    for id in ["'   '", "' .hidden'", "' .. '", "''", "'.'", "'..'", "'../peer'", "id/peer"] {
      try put(yaml, "installation_id: \(id)\nsync_dir: \(root.path)\n")
      precondition(SquirrelICloudSync.testConfiguration(root) == nil)
    }
    // A copied Mac keeps its folder line, comments and line endings under one new ID.
    let folder = root.appendingPathComponent("资料 #1", isDirectory: true).path
    for newline in ["\n", "\r\n"] {
      let lines = ["# kept", "installation_id: 'copied' # device", "sync_dir: '\(folder)' # location",
                   "installation_id : copied", "rime_version: 1.13.1"]
      let renewed = RimeSyncConfiguration.renewingID(lines.joined(separator: newline) + newline, directory: folder)
      let kept = renewed.components(separatedBy: newline)
      precondition(Array(kept.prefix(3)) == [lines[0], lines[2], lines[4]] && kept.count == 5 && kept[4].isEmpty)
      try put(yaml, renewed)
      let read = SquirrelICloudSync.testConfiguration(root)
      precondition(read?.syncDir.path == folder && read?.installationId != "copied")
      precondition(UUID(uuidString: read?.installationId ?? "") != nil && !renewed.contains("\r\n") == (newline == "\n"))
    }
  }

  @MainActor
  static func main() async throws {
    try put(user.appendingPathComponent("installation.yaml"),
            "installation_id: local\nsync_dir: \"\(directory.path)\"\n")
    try await Task.detached { try configuration() }.value
    try scanTests()
    try peerRewrites()
    try await gates()
    try await linkSafety()
    try await lifecycleTests()
    try await manualSyncTests()
    print("Sync tests passed")
  }
}

extension SquirrelICloudSync {
  static func testConfiguration(_ user: URL) -> RimeSyncLocation? { readSyncConfig(userDir: user) }
  var checking: Bool { checkID != nil }
  var manualQueued: Bool { pendingManual != nil }
  var timeoutForTest: TimeInterval { timeout }
}
