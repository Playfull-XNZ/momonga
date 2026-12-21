import Foundation

/// UserDefaults for tests, kept in the run's temporary folder.
///
/// A temporary HOME doesn't move defaults: cfprefsd writes a named suite, and a test binary's own
/// `UserDefaults.standard` (named after the executable), to the real ~/Library/Preferences. A suite
/// named by an absolute path is kept in that path plus ".plist" instead. TMPDIR is read directly,
/// since NSTemporaryDirectory() ignores it on macOS 27. Tests/run.sh fails a run that leaves a new
/// ~/Library/Preferences/app.momonga.* behind.
enum TestDefaults {
  /// A new, empty suite, and its name for code that reads the persistent domain.
  static func make() -> (defaults: UserDefaults, domain: String) {
    let folder = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
    let domain = URL(fileURLWithPath: folder, isDirectory: true)
      .appendingPathComponent("defaults-" + UUID().uuidString).path
    return (UserDefaults(suiteName: domain)!, domain)
  }

  /// Stands in for this binary's `UserDefaults.standard`, for AppLifecycle and `@AppStorage`.
  static let standard = make().defaults
}
