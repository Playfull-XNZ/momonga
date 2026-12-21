import Foundation

/// The parts of the sync service that decide timing and wording.
enum ProfileSyncServiceTests {
  @MainActor static func run() {
    // Repeated errors back off instead of retrying every few seconds forever.
    precondition((1...8).map(ProfileSyncService.delay(after:)) == [30, 60, 120, 240, 480, 960, 1800, 1800])

    // Every message says what happened and what happens next. Only a refused
    // permission mentions permissions.
    let permission = ["权限", "permission", "Privacy"]
    let errors: [Error] = [
      ProfileFiles.Issue.waiting, ProfileFiles.Issue.missing, ProfileFiles.Issue.denied, ProfileFiles.Issue.invalid,
      ProfileFiles.Issue.limit, ProfileFiles.Issue.conflict, ProfileFiles.Issue.damaged,
      CocoaError(.fileWriteOutOfSpace), CocoaError(.fileWriteUnknown), URLError(.timedOut),
    ]
    var seen = Set<String>()
    for error in errors {
      let (message, next) = ProfileSyncService.explain(error)
      precondition(!message.isEmpty && !next.isEmpty && seen.insert(message).inserted)
      let mentions = permission.contains { message.contains($0) || next.contains($0) }
      precondition(mentions == ((error as? ProfileFiles.Issue) == .denied), "Untrue permission advice: \(message)")
    }

    // Skipped files and settings are reported as such, not as failures.
    var report = ProfileSync.Report()
    precondition(ProfileSyncService.notes(report).isEmpty)
    report.unreadable = 1
    report.unsupported = 2
    report.renewedIdentity = true
    let notes = ProfileSyncService.notes(report)
    precondition(notes.count == 3 && notes.allSatisfy { !permission.contains(where: $0.contains) })
    precondition(notes.contains { $0.contains("同步记录") || $0.contains("sync record") })
    print("Profile sync service: back-off schedule and status wording passed")
  }

  /// Migration Assistant or a cloned disk copies the whole Rime folder: the
  /// settings record, the confirmation and the ID librime exports words under.
  /// Both Macs then wrote one export folder and skipped it as their own, so
  /// word frequency never merged between them.
  @MainActor static func copiedRimeFolder() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("copied-mac-" + UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("Cloud")
    func device(_ name: String) throws -> DictationCoordinator {
      let home = root.appendingPathComponent(name)
      try fm.createDirectory(at: home.appendingPathComponent("Library/Rime"), withIntermediateDirectories: true)
      let config = RimeConfigManager(home: home, request: { true }, imePIDProvider: { nil })
      return DictationCoordinator(testRimeConfig: config, testStore: SettingsStore(base: home))
    }
    let original = try device("Original")
    let first = original.profileSync.manager
    try first.changeSync(.connect(folder), from: first.syncState())
    await original.profileSync.run()
    let shared = first.syncState()
    precondition(shared.syncsProfile && shared.device != nil && original.profileSync.issue == nil)

    let copiedRime = root.appendingPathComponent("Copy/Library/Rime")
    try fm.createDirectory(at: copiedRime.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.copyItem(at: root.appendingPathComponent("Original/Library/Rime"), to: copiedRime)
    let copy = try device("Copy")
    let second = copy.profileSync.manager
    precondition(second.syncState() == shared)
    original.rimeDraft.appearance.fontPoint = 19
    precondition(original.flushAppearance())
    await original.profileSync.run()
    await copy.profileSync.run()

    let renewed = second.syncState()
    precondition(renewed.device != nil && renewed.device != shared.device, "A copied Mac kept the original Mac's word-sync ID")
    // The confirmation follows the new ID, so settings keep syncing on the copy.
    precondition(renewed.syncsProfile && renewed.path == shared.path && renewed.confirmed == shared.confirmed)
    precondition(first.syncState() == shared && copy.rimeSnapshot.appearance.fontPoint == 19)
    precondition(ProfileSyncService.notes(.init()).isEmpty && copy.profileSync.status.notes.count == 1)
    await copy.profileSync.run()
    precondition(second.syncState() == renewed && copy.profileSync.issue == nil)
    print("Profile sync service: a copied Mac gets its own word-sync ID and keeps syncing passed")
  }
}
