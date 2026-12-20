import Foundation

enum ProfileSyncTests {
  private struct Mac {
    let root: URL
    let folder: URL
    var snapshot = RimeSettingsSnapshot(target: .scheme(.wanxiang))
    var terms = AppSettings.defaultPersonalTerms

    func plan(_ choice: ProfileSync.Choice? = nil) throws -> ProfileSync.Plan {
      try ProfileSync.exchange(root: root, folder: folder, snapshot: snapshot,
                               defaults: RimeSettingsSnapshot(target: snapshot.target),
                               terms: terms, choice: choice)
    }

    @discardableResult
    mutating func sync(_ choice: ProfileSync.Choice? = nil) throws -> [ProfileSync.Conflict] {
      let result = try plan(choice)
      snapshot = result.snapshot
      terms = result.terms
      try ProfileSync.acknowledge(result, root: root, folder: folder)
      return result.conflicts
    }
  }

  private static func reject(_ operation: () throws -> Void) {
    do { try operation(); preconditionFailure("Unexpected profile sync success") } catch {}
  }

  static func run() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("共享")
    let files = ProfileFiles(folder: folder)
    var first = Mac(root: root.appendingPathComponent("A"), folder: folder)
    var second = Mac(root: root.appendingPathComponent("B"), folder: folder)
    var third = Mac(root: root.appendingPathComponent("C"), folder: folder)
    for url in [first.root, second.root, third.root, folder] {
      try fm.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func hideCloud() throws -> [String: Data] {
      let docs = try files.read()
      for id in docs.keys { try fm.removeItem(at: folder.appendingPathComponent("Momonga-\(id).json")) }
      return docs
    }
    func restoreCloud(_ docs: [String: Data]) throws {
      for (id, data) in docs { try files.write(data, device: id) }
    }

    // Two first runs see empty cloud folders. Neither machine can infer the
    // other's state from elapsed time. Deliver A's document only after B edits.
    first.snapshot.appearance.accent = .green
    first.snapshot.enableCorrection = true
    first.snapshot.asciiModeApps = ["private.application"]
    first.terms.removeAll { $0 == "Momonga" }
    first.terms.append("上海站")
    first.terms.append("本机多行\n备注")
    try first.sync()
    precondition(first.terms.contains("本机多行\n备注"))
    let delayed = try hideCloud()
    second.snapshot.target = .scheme(.ice)
    second.snapshot.shiftRAction = .noop
    second.terms.append("Platform")
    try second.sync()
    try restoreCloud(delayed)
    let result = try second.sync()
    precondition(result.isEmpty && second.snapshot.appearance.accent == .green)
    precondition(second.snapshot.shiftRAction == .noop && !second.snapshot.enableCorrection)
    precondition(second.snapshot.asciiModeApps.isEmpty && !second.terms.contains("Momonga"))
    precondition(second.terms.contains("上海站") && second.terms.contains("Platform"))
    second.snapshot.target = .scheme(.wanxiang)
    try second.sync()
    precondition(second.snapshot.enableCorrection)
    try first.sync()
    precondition(!second.terms.contains("本机多行\n备注"))
    first.terms.removeAll { $0 == "本机多行\n备注" }
    precondition(first.snapshot.shiftRAction == .noop && Set(first.terms) == Set(second.terms))
    precondition(first.snapshot.asciiModeApps == ["private.application"])

    // A failed local deployment retries the downloaded plan without writing
    // the old defaults back. A stale acknowledgement cannot erase a new edit.
    let pending = try third.plan()
    let retry = try third.plan()
    precondition(pending.snapshot == retry.snapshot && pending.terms == retry.terms)
    third.snapshot.capsLockAction = .noop
    try third.sync()
    reject { try ProfileSync.acknowledge(pending, root: third.root, folder: folder) }
    try third.sync()
    precondition(third.snapshot.capsLockAction == .noop && third.snapshot.appearance.accent == .green)
    try first.sync()
    try second.sync()
    let converged = try files.read()
    precondition(Set(converged.values).count == 1)
    for data in converged.values {
      let text = String(decoding: data, as: UTF8.self)
      for forbidden in ["private.application", "Momonga", "default.yaml", folder.path] {
        precondition(!text.contains(forbidden))
      }
    }

    // Concurrent choices stay pending until the exact conflict is resolved.
    first.snapshot.appearance.accent = .purple
    second.snapshot.appearance.accent = .yellow
    try first.sync()
    let conflicts = try second.sync()
    precondition(conflicts.count == 1 && conflicts[0].key == "appearance.accent")
    precondition(conflicts[0].values == ["purple", "yellow"] && second.snapshot.appearance.accent == .yellow)
    second.snapshot.shiftRAction = .clear
    let unrelated = try second.sync()
    precondition(unrelated == conflicts)
    let repeated = try first.sync()
    precondition(repeated == conflicts && first.snapshot.shiftRAction == .clear)
    let resolved = try first.sync(.init(conflict: conflicts[0], value: "purple"))
    let stale = try second.sync(.init(conflict: conflicts[0], value: "yellow"))
    precondition(resolved.isEmpty && stale.isEmpty && second.snapshot.appearance.accent == .purple)
    try second.sync()
    try third.sync()
    try first.sync()
    precondition(third.snapshot.appearance.accent == .purple && first.snapshot.appearance.accent == .purple)
    let quiet = try files.read()
    try second.sync()
    let unchanged = try files.read()
    precondition(quiet == unchanged)

    // A delayed copy cannot resurrect a deleted word or a factory example.
    first.terms.removeAll { $0 == "Platform" }
    try first.sync()
    // Crash after applying the deletion but before recording the receipt.
    // Retrying must not create another deletion concurrent with a re-add.
    second.terms = try second.plan().terms
    let beforeRetry = try files.read()
    try second.sync()
    let afterRetry = try files.read()
    precondition(beforeRetry == afterRetry)
    precondition(!second.terms.contains("Platform"))
    try restoreCloud(delayed)
    try second.sync()
    precondition(!second.terms.contains("Platform") && !second.terms.contains("Momonga"))
    second.terms.append("Platform")
    try second.sync()
    try first.sync()
    precondition(first.terms.contains("Platform"))

    // V2-T5-3: a Mac with an older version still shares a setting this version
    // no longer offers. Ignore it and keep syncing everything else.
    var older = ProfileMerge()
    try older.edit("keys.pageSize", value: "9", device: UUID().uuidString)
    try files.write(JSONEncoder().encode(older), device: UUID().uuidString)
    first.terms.append("旧版同步")
    try first.sync()
    try second.sync()
    precondition(second.terms.contains("旧版同步") && second.snapshot.shiftRAction == first.snapshot.shiftRAction)

    // Reject an invalid cloud file before writing a journal or publishing.
    let invalid = UUID().uuidString
    for (key, value, device) in [
      ("term:bad", "word", invalid), ("term:" + String(repeating: "0", count: 64), "word", invalid),
      ("appearance.accent", "unknown", invalid), ("keys.shiftRAction", "noop", "bad-id"),
      ("extra.yaml", "text", invalid)
    ] {
      var bad = ProfileMerge()
      try bad.edit(key, value: value, device: device)
      try files.write(JSONEncoder().encode(bad), device: invalid)
      let previous = try files.read()
      reject { _ = try second.plan() }
      let after = try files.read()
      precondition(after == previous)
    }
    print("Offline profile exchange, conflicts, retries, inactive schemes and term deletion passed")
  }
}
