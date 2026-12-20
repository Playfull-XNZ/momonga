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
    // Word frequency keeps its own ID on a copied Mac, so the note speaks only for settings.
    precondition(notes.contains { $0.contains("设置同步记录") || $0.contains("settings sync record") })
    print("Profile sync service: back-off schedule and status wording passed")
  }
}
