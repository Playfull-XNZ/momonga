// Cross-Mac profile sync without the input method: three simulated Macs share one folder.
@main
enum ProfileMain {
  @MainActor static func main() async throws {
    try ProfileFilesTests.run()
    try ProfileMergeTests.run()
    try ProfilePreferencesTests.run()
    try ProfileSyncTests.run()
    ProfileSyncServiceTests.run()
    try await ProfileSyncServiceTests.copiedRimeFolder()
  }
}
