import Foundation

enum ProfileSyncTests {
  private struct Mac {
    let root: URL
    let folder: URL
    var snapshot = RimeSettingsSnapshot(target: .scheme(.wanxiang))
    var terms = AppSettings.defaultPersonalTerms
    var host = "this-mac"
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    var identity: ProfileSync.Identity?
    /// What this Mac cannot hold after applying, such as a font that is not installed.
    var limits: (inout RimeSettingsSnapshot) -> Void = { _ in }

    func plan(_ choice: ProfileSync.Choice? = nil) throws -> ProfileSync.Plan {
      try ProfileSync.exchange(root: root, folder: folder, snapshot: snapshot,
                               defaults: RimeSettingsSnapshot(target: snapshot.target),
                               terms: terms, choice: choice, identity: identity, host: host, now: clock)
    }

    @discardableResult
    mutating func sync(_ choice: ProfileSync.Choice? = nil) throws -> [ProfileSync.Conflict] {
      try exchange(choice).conflicts
    }

    @discardableResult
    mutating func exchange(_ choice: ProfileSync.Choice? = nil) throws -> ProfileSync.Plan {
      clock += 1
      let result = try plan(choice)
      snapshot = result.snapshot
      limits(&snapshot)
      terms = result.terms
      try ProfileSync.acknowledge(result, root: root, folder: folder, applied: snapshot, terms: terms, now: clock)
      return result
    }
  }

  private static func check(_ condition: @autoclosure () throws -> Bool, _ line: UInt = #line) throws {
    let result = try condition()
    precondition(result, "Check failed on line \(line)")
  }

  private static func reject(_ operation: () throws -> Void) {
    do { try operation(); preconditionFailure("Unexpected profile sync success") } catch {}
  }

  static func run() throws {
    try threeMacs()
    try statusAndIdentity()
    try regressions()
    print("Offline profile exchange, conflicts, retries, inactive schemes, term deletion, skipped files, copied IDs, local resets and status passed")
  }

  private static func threeMacs() throws {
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
      let docs = try files.read().documents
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
    second.snapshot.appearance.fontPoint = 18
    second.terms.append("Platform")
    try second.sync()
    try restoreCloud(delayed)
    let result = try second.sync()
    precondition(result.isEmpty && second.snapshot.appearance.accent == .green)
    precondition(second.snapshot.appearance.fontPoint == 18 && !second.snapshot.enableCorrection)
    precondition(second.snapshot.asciiModeApps.isEmpty && !second.terms.contains("Momonga"))
    precondition(second.terms.contains("上海站") && second.terms.contains("Platform"))
    second.snapshot.target = .scheme(.wanxiang)
    try second.sync()
    precondition(second.snapshot.enableCorrection)
    try first.sync()
    precondition(!second.terms.contains("本机多行\n备注"))
    first.terms.removeAll { $0 == "本机多行\n备注" }
    precondition(first.snapshot.appearance.fontPoint == 18 && Set(first.terms) == Set(second.terms))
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
    precondition(Set(converged.documents.values).count == 1 && converged.problems.isEmpty)
    for data in converged.documents.values {
      let text = String(decoding: data, as: UTF8.self)
      for forbidden in ["private.application", "Momonga", "default.yaml", folder.path] {
        precondition(!text.contains(forbidden))
      }
      // A Mac on 1.x accepts only these two top-level keys.
      let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
      precondition(Set(object.keys) == ["settings", "terms"])
    }

    // Concurrent choices stay pending until the exact conflict is resolved.
    first.snapshot.appearance.accent = .purple
    second.snapshot.appearance.accent = .yellow
    try first.sync()
    let conflicts = try second.sync()
    precondition(conflicts.count == 1 && conflicts[0].key == "appearance.accent")
    precondition(conflicts[0].values == ["purple", "yellow"] && second.snapshot.appearance.accent == .yellow)
    second.snapshot.appearance.fontPoint = 20
    let unrelated = try second.sync()
    precondition(unrelated == conflicts)
    let repeated = try first.sync()
    precondition(repeated == conflicts && first.snapshot.appearance.fontPoint == 20)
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

    // V2-T5-3: a Mac with an older version still shares settings this version no longer
    // offers. They stay in the folder for that Mac, aren't reported, and the rest syncs.
    var older = ProfileMerge()
    let olderMac = UUID().uuidString
    for (key, value) in [("keys.pageSize", "9"), ("wanxiang.userDictGuardMinCommits", "3"), ("ice.pagingKeyPreset", "brackets")] {
      try older.edit(key, value: value, device: olderMac)
    }
    try files.write(JSONEncoder().encode(older), device: olderMac)
    first.terms.append("旧版同步")
    try first.sync()
    let fromOlder = try second.exchange()
    precondition(fromOlder.report.unsupported == 0 && fromOlder.report.damaged == 0 && fromOlder.conflicts.isEmpty)
    precondition(second.terms.contains("旧版同步"))
    try fm.removeItem(at: folder.appendingPathComponent("Momonga-\(olderMac).json"))

    // A new Mac may have been used offline before it first connects. Its own
    // changes are compared with the cloud, never overwritten, and items it did
    // not change follow the cloud.
    var fourth = Mac(root: root.appendingPathComponent("D"), folder: folder)
    try fm.createDirectory(at: fourth.root, withIntermediateDirectories: false)
    fourth.snapshot.appearance.fontPoint = 22
    fourth.snapshot.appearance.accent = .purple
    let offline = try fourth.sync()
    precondition(offline.map(\.key) == ["appearance.fontPoint"] && offline[0].values == ["20", "22"])
    precondition(fourth.snapshot.appearance.fontPoint == 22 && fourth.snapshot.capsLockAction == .noop)
    precondition(fourth.snapshot.appearance.accent == .purple && fourth.terms.contains("上海站"))
    try fourth.sync(.init(conflict: offline[0], value: "22"))
    try first.sync()
    precondition(first.snapshot.appearance.fontPoint == 22)

    // Damaged entries and settings from other versions are skipped and
    // reported. Everything else still syncs, and unknown settings stay shared.
    let other = UUID().uuidString
    for (key, value, device, damaged, unsupported) in [
      ("term:bad", "word", other, 1, 0), ("term:" + String(repeating: "0", count: 64), "word", other, 1, 0),
      ("appearance.accent", "unknown", other, 0, 1), ("appearance.glass", "9", "bad-id", 1, 1),
      ("extra.yaml", "text", other, 0, 2),
    ] {
      var bad = ProfileMerge()
      try bad.edit(key, value: value, device: device)
      try files.write(JSONEncoder().encode(bad), device: other)
      second.snapshot.appearance.capsuleShowChevron.toggle()
      let wanted = second.snapshot.appearance.capsuleShowChevron
      let plan = try second.exchange()
      precondition(plan.report.damaged == damaged && plan.report.unsupported == unsupported)
      precondition(plan.conflicts.isEmpty && second.snapshot.appearance.accent == .purple)
      try first.sync()
      precondition(first.snapshot.appearance.capsuleShowChevron == wanted)
    }
    try fm.removeItem(at: folder.appendingPathComponent("Momonga-\(other).json"))
    try first.sync()
    try third.sync()
    try fourth.sync()
    let kept = try files.read().documents.values.map { String(decoding: $0, as: UTF8.self) }
    precondition(kept.allSatisfy { $0.contains("extra.yaml") && !$0.contains("term:bad") })
  }

  private static func statusAndIdentity() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("Cloud")
    let agreed = Date(timeIntervalSince1970: 1_790_000_000)
    var a = Mac(root: root.appendingPathComponent("A"), folder: folder)
    var b = Mac(root: root.appendingPathComponent("B"), folder: folder)
    a.identity = .init(name: "书房的 MacBook", agreed: agreed)
    b.identity = .init(name: "Office iMac", agreed: agreed.addingTimeInterval(3600))
    for url in [a.root, b.root, folder] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    try a.sync()
    let status = try b.exchange().report
    precondition(status.macs.map(\.name) == ["Office iMac", "书房的 MacBook"] && status.macs.map(\.isThisMac) == [true, false])
    precondition(status.macs[1].agreed == agreed && status.unnamed == 0 && status.published)
    // A day of syncing rewrites a note once, not on every pass.
    let note = folder.appendingPathComponent("Momonga-\(status.device).mac.json")
    let written = try Data(contentsOf: note)
    try b.sync()
    try check(Data(contentsOf: note) == written)
    b.clock += 2 * 86_400
    try b.sync()
    try check(Data(contentsOf: note) != written)

    // Migration Assistant or a cloned disk copies the record. The copy notices
    // it runs on other hardware and takes a new ID; the original keeps its own.
    var copy = Mac(root: root.appendingPathComponent("Copy"), folder: folder)
    copy.host = "other-mac"
    try fm.createDirectory(at: copy.root, withIntermediateDirectories: false)
    for name in try fm.contentsOfDirectory(atPath: a.root.path) where name.hasPrefix(".momonga-profile-") {
      try fm.copyItem(at: a.root.appendingPathComponent(name), to: copy.root.appendingPathComponent(name))
    }
    copy.snapshot = a.snapshot
    let renewed = try copy.exchange().report
    let original = try a.exchange().report
    precondition(renewed.renewedIdentity && !original.renewedIdentity && renewed.device != original.device)
    try copy.sync()
    try check(!copy.exchange().report.renewedIdentity)

    // Disconnecting withdraws the note. The document stays.
    try ProfileSync.leave(root: b.root, folder: folder)
    let after = try ProfileFiles(folder: folder).read()
    precondition(after.notes[status.device] == nil && after.documents[status.device] != nil)
    try check(a.exchange().report.unnamed == 2)

    // An unreadable local record is set aside and rebuilt without losing local values.
    let record = try fm.contentsOfDirectory(atPath: b.root.path).first { $0.hasPrefix(".momonga-profile-") && $0.hasSuffix(".json") }!
    try Data("{".utf8).write(to: b.root.appendingPathComponent(record))
    b.snapshot.appearance.fontPoint = 26
    let rebuilt = try b.exchange()
    precondition(rebuilt.report.rebuiltRecord && b.snapshot.appearance.fontPoint == 26)
    precondition(fm.fileExists(atPath: b.root.appendingPathComponent(record + ".damaged").path))
    try a.sync()
    precondition(a.snapshot.appearance.fontPoint == 26)
  }

  // Each scenario failed on 1.4.1. They use only the calls 1.4.1 also had,
  // except where a scenario needs the new API, which is marked.
  private static func regressions() throws {
    try versionSkew()
    try corruptPeer()
    try localReset()
    try valueThatDoesNotStick()
    try copiedDevice()
    try laterReAdd()
    try changeDuringConflict()
    try typingSettings()
  }

  private struct Basic {
    let root: URL
    let folder: URL
    var snapshot = RimeSettingsSnapshot(target: .scheme(.wanxiang))
    var terms = AppSettings.defaultPersonalTerms

    @discardableResult
    mutating func sync(_ choice: ProfileSync.Choice? = nil) throws -> [ProfileSync.Conflict] {
      let plan = try ProfileSync.exchange(root: root, folder: folder, snapshot: snapshot,
                                          defaults: RimeSettingsSnapshot(target: snapshot.target), terms: terms, choice: choice)
      snapshot = plan.snapshot
      terms = plan.terms
      try ProfileSync.acknowledge(plan, root: root, folder: folder)
      return plan.conflicts
    }
  }

  private static func world(_ body: (URL, inout Basic, inout Basic, inout Basic) throws -> Void) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("共享")
    var (a, b, c) = (Basic(root: root.appendingPathComponent("A"), folder: folder),
                     Basic(root: root.appendingPathComponent("B"), folder: folder),
                     Basic(root: root.appendingPathComponent("C"), folder: folder))
    for url in [a.root, b.root, c.root, folder] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    try body(folder, &a, &b, &c)
  }

  private static func documents(_ folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path)
      .filter { $0.hasPrefix("Momonga-") && $0.hasSuffix(".json") && !$0.hasSuffix(".mac.json") }
      .map { String(decoding: try Data(contentsOf: folder.appendingPathComponent($0)), as: UTF8.self) }
  }

  /// V2-T7-1: a newer version shares a setting and fields this version does not know.
  private static func versionSkew() throws {
    try world { folder, a, b, _ in
      try a.sync()
      let newer = UUID().uuidString
      let json = #"{"format":3,"settings":{"appearance.capsuleShowChevron":{"\#(newer)":{"count":1,"value":"false"}},"#
        + #""typing.future":{"\#(newer)":{"count":1,"value":"on","origin":"x"}}},"terms":{}}"#
      try Data(json.utf8).write(to: folder.appendingPathComponent("Momonga-\(newer).json"))
      a.snapshot.appearance.accent = .green
      try a.sync()
      try b.sync()
      precondition(!b.snapshot.appearance.capsuleShowChevron && b.snapshot.appearance.accent == .green)
      try check(documents(folder).allSatisfy { $0.contains("typing.future") })
    }
  }

  /// V2-T7-2: one damaged file from another Mac no longer stops every Mac.
  private static func corruptPeer() throws {
    try world { folder, a, b, _ in
      try a.sync()
      try Data("{".utf8).write(to: folder.appendingPathComponent("Momonga-\(UUID().uuidString).json"))
      a.snapshot.appearance.accent = .pink
      try a.sync()
      try b.sync()
      precondition(b.snapshot.appearance.accent == .pink)
    }
  }

  /// V2-T7-3: a reset or import on one Mac stays there unless shared on purpose. New API: keepLocal.
  private static func localReset() throws {
    try world { folder, a, b, _ in
      let defaults = RimeSettingsSnapshot(target: .scheme(.wanxiang))
      a.snapshot.appearance.accent = .green
      a.snapshot.appearance.fontPoint = 20
      a.terms.append("灯塔")
      try a.sync()
      try b.sync()
      precondition(b.snapshot.appearance.accent == .green && b.terms.contains("灯塔"))
      try ProfileSync.keepLocal(root: a.root)
      a.snapshot = defaults
      a.terms = ["导入的词"]
      try a.sync()
      precondition(a.snapshot == defaults && a.terms == ["导入的词"])
      try b.sync()
      precondition(b.snapshot.appearance.accent == .green && b.snapshot.appearance.fontPoint == 20)
      precondition(b.terms.contains("灯塔") && !b.terms.contains("导入的词"))
      // Later changes travel both ways as usual.
      b.snapshot.appearance.accent = .purple
      try b.sync()
      try a.sync()
      precondition(a.snapshot.appearance.accent == .purple && a.snapshot.appearance.fontPoint == defaults.appearance.fontPoint)
      a.snapshot.appearance.fontPoint = 24
      a.terms.append("新词")
      try a.sync()
      try b.sync()
      precondition(b.snapshot.appearance.fontPoint == 24 && b.terms.contains("新词") && b.terms.contains("灯塔"))
      precondition(!a.terms.contains("灯塔"))
      // Sharing on purpose: the next sync takes this Mac's values everywhere.
      try ProfileSync.keepLocal(root: a.root, false)
      a.snapshot.appearance.accent = .red
      try a.sync()
      try b.sync()
      precondition(b.snapshot.appearance.accent == .red)
      _ = folder
    }
  }

  /// V2-T7-4: a Mac that cannot hold a value no longer sends its own value back. New API: acknowledge(applied:).
  private static func valueThatDoesNotStick() throws {
    try world { _, a, b, _ in
      try a.sync()
      try b.sync()
      a.snapshot.appearance.fontFace = "LXGWWenKai-Regular"
      try a.sync()
      // B lacks the font and keeps its own after applying.
      for _ in 0..<2 {
        let plan = try ProfileSync.exchange(root: b.root, folder: b.folder, snapshot: b.snapshot,
                                            defaults: RimeSettingsSnapshot(target: b.snapshot.target), terms: b.terms)
        var actual = plan.snapshot
        actual.appearance.fontFace = "PingFangSC-Regular"
        try ProfileSync.acknowledge(plan, root: b.root, folder: b.folder, applied: actual, terms: plan.terms)
        b.snapshot = actual
      }
      try a.sync()
      precondition(a.snapshot.appearance.fontFace == "LXGWWenKai-Regular")
      // Not offered again until the shared value changes; then offered once more.
      let again = try ProfileSync.exchange(root: b.root, folder: b.folder, snapshot: b.snapshot,
                                           defaults: RimeSettingsSnapshot(target: b.snapshot.target), terms: b.terms)
      precondition(again.snapshot.appearance.fontFace == "PingFangSC-Regular")
      a.snapshot.appearance.fontFace = "HiraginoSansGB-W3"
      try a.sync()
      try b.sync()
      precondition(b.snapshot.appearance.fontFace == "HiraginoSansGB-W3")
    }
  }

  /// V2-T7-5: a cloned disk carries the same device ID to a second Mac.
  private static func copiedDevice() throws {
    try world { folder, a, b, c in
      try a.sync()
      try b.sync()
      for name in try FileManager.default.contentsOfDirectory(atPath: b.root.path) where name.hasPrefix(".momonga-profile-") {
        try FileManager.default.copyItem(at: b.root.appendingPathComponent(name), to: c.root.appendingPathComponent(name))
      }
      c.snapshot = b.snapshot
      c.terms = b.terms
      b.snapshot.appearance.accent = .green
      try b.sync()
      c.snapshot.appearance.accent = .yellow
      try c.sync()
      let conflicts = try a.sync()
      precondition(conflicts.map(\.values) == [["green", "yellow"]])
      try b.sync()
      try check(b.sync().map(\.values) == [["green", "yellow"]])
      _ = folder
    }
  }

  /// V2-T7-6: a word added on one Mac after another Mac deleted it is kept.
  private static func laterReAdd() throws {
    try world { _, a, b, _ in
      a.terms.append("灯塔")
      try a.sync()
      a.terms.removeAll { $0 == "灯塔" }
      try a.sync()
      usleep(5_000)
      b.terms.append("灯塔")
      try b.sync()
      try a.sync()
      precondition(a.terms.contains("灯塔") && b.terms.contains("灯塔"))
    }
  }

  /// V2-T7-7: changing an item on a Mac while its conflict is open settles it with that value.
  /// V2-L1-5: 拼音方式, 繁体字, 全角字符, 雾凇's 拼音容错 and 模糊拼音 r ↔ l stayed on each Mac.
  /// They sync both ways now. A Mac whose 词库 can't hold 拼音方式 yet gets it once it can;
  /// spelling rules of the user's own stay; two Macs changing it at once ask which to keep.
  private static func typingSettings() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("共享")
    var a = Mac(root: root.appendingPathComponent("A"), folder: folder)
    var b = Mac(root: root.appendingPathComponent("B"), folder: folder)
    var c = Mac(root: root.appendingPathComponent("C"), folder: folder)
    var d = Mac(root: root.appendingPathComponent("D"), folder: folder)
    for url in [a.root, b.root, c.root, d.root, folder] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    b.snapshot.target = .scheme(.ice)
    // C uses the built-in pinyin and has neither 词库's file yet: it shows no 拼音方式.
    c.snapshot.target = .bundled
    c.snapshot.pinyinLayout = nil
    c.limits = { if $0.target == .bundled { $0.pinyinLayout = nil } }
    // D wrote spelling rules of its own (自定义).
    d.snapshot.pinyinLayout = nil
    d.snapshot.canEditFuzzyPinyin = false
    for mac in [a, b, c, d] { _ = try mac.plan() }
    try a.sync(); try b.sync(); try c.sync(); try d.sync()

    a.snapshot.pinyinLayout = .flypy
    a.snapshot.traditional = true
    a.snapshot.fullShape = true
    a.snapshot.fuzzyPinyin = [.r]
    try a.sync()
    try b.sync()
    precondition(b.snapshot.pinyinLayout == .flypy && b.snapshot.traditional)
    // 全角字符 and 模糊拼音 belong to each 词库, as 英文标点 does.
    precondition(!b.snapshot.fullShape && b.snapshot.fuzzyPinyin.isEmpty)
    b.snapshot.enableCorrection = true
    b.snapshot.fuzzyPinyin = [.r, .n]
    b.snapshot.fullShape = true
    b.snapshot.pinyinLayout = .mspy
    try b.sync()
    try a.sync()
    precondition(a.snapshot.pinyinLayout == .mspy && a.snapshot.fuzzyPinyin == [.r] && !a.snapshot.enableCorrection)
    a.snapshot.target = .scheme(.ice)
    try a.sync()
    precondition(a.snapshot.enableCorrection && a.snapshot.fuzzyPinyin == [.r, .n] && a.snapshot.fullShape)
    a.snapshot.target = .scheme(.wanxiang)
    a.snapshot.enableCorrection = false
    a.snapshot.fuzzyPinyin = [.r]

    // C keeps 繁体字 now and gets 拼音方式 once 万象 is there.
    try c.sync()
    precondition(c.snapshot.traditional && c.snapshot.pinyinLayout == nil)
    c.snapshot.target = .scheme(.wanxiang)
    c.snapshot.pinyinLayout = .full
    try c.sync()
    precondition(c.snapshot.pinyinLayout == .mspy && c.snapshot.traditional && c.snapshot.fullShape)
    // D keeps its own rules and shares none of them.
    try d.sync()
    precondition(d.snapshot.pinyinLayout == nil && d.snapshot.traditional)

    // Both change 拼音方式 before syncing: each keeps its own until one is picked, and the
    // question names the setting and both choices in plain words.
    a.snapshot.pinyinLayout = .ziranma
    b.snapshot.pinyinLayout = .sogou
    try a.sync()
    let conflicts = try b.sync()
    precondition(conflicts.map(\.key) == ["pinyin.layout"] && b.snapshot.pinyinLayout == .sogou)
    precondition(ProfilePreferences.label("pinyin.layout") == L("拼音方式", "Pinyin Layout"))
    precondition(Set(conflicts[0].values.map { ProfilePreferences.display($0, for: "pinyin.layout") })
      == [PinyinLayout.ziranma.title, PinyinLayout.sogou.title])
    try b.sync(.init(conflict: conflicts[0], value: "ziranma"))
    try a.sync()
    precondition(a.snapshot.pinyinLayout == .ziranma && b.snapshot.pinyinLayout == .ziranma)
  }

  private static func changeDuringConflict() throws {
    try world { _, a, b, _ in
      a.snapshot.appearance.accent = .purple
      b.snapshot.appearance.accent = .yellow
      try a.sync()
      try check(b.sync().count == 1)
      b.snapshot.appearance.accent = .green
      try check(b.sync().isEmpty)
      try check(a.sync().isEmpty && a.snapshot.appearance.accent == .green)
    }
  }
}
