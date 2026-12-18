import Foundation

/// Launch at login via a per-user LaunchAgent (no extra entitlements, no helper app).
enum LaunchAgentHelper {
  static let label = "app.momonga.studio"
  private static let legacyLabels = ["local.squirrel.studio", "im.rime.SquirrelApp"]
  static let executablePath = "/Applications/小飞鼠.app/Contents/MacOS/Momonga"

  private static var agentsDir: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
  }
  private static var plistURL: URL { agentsDir.appendingPathComponent("\(label).plist") }

  static func isEnabled() -> Bool {
    FileManager.default.fileExists(atPath: plistURL.path)
  }

  /// Migrates legacy LaunchAgent plists from earlier bundle identifiers.
  static func migrateLegacyIfNeeded() {
    var migrated = false
    for oldLabel in legacyLabels {
      let oldURL = agentsDir.appendingPathComponent("\(oldLabel).plist")
      if FileManager.default.fileExists(atPath: oldURL.path) {
        runLaunchctl(["bootout", "gui/\(getuid())/\(oldLabel)"])
        try? FileManager.default.removeItem(at: oldURL)
        migrated = true
      }
    }
    if migrated {
      writePlist()
      return
    }
    if let existing = try? String(contentsOf: plistURL, encoding: .utf8),
       !existing.contains(executablePath) {
      writePlist()
    }
  }

  static func setEnabled(_ enabled: Bool) {
    if enabled {
      writePlist()
    } else {
      runLaunchctl(["bootout", "gui/\(getuid())/\(label)"])
      try? FileManager.default.removeItem(at: plistURL)
    }
  }

  /// launchd picks the agent up at next login. We deliberately do not bootstrap it now,
  /// which would spawn a second instance next to the one already running.
  private static func writePlist() {
    let plist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>\(label)</string>
  <key>ProgramArguments</key>
  <array>
    <string>\(executablePath)</string>
    <string>--background</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
  <key>ProcessType</key>
  <string>Interactive</string>
</dict>
</plist>
"""
    try? FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
    try? plist.write(to: plistURL, atomically: true, encoding: .utf8)
  }

  private static func runLaunchctl(_ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try? p.run()
    p.waitUntilExit()
  }
}
