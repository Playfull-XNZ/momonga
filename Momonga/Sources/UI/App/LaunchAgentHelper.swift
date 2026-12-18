import Foundation

/// Launch at login via a per-user LaunchAgent (no extra entitlements, no helper app).
enum LaunchAgentHelper {
  static let label = "app.momonga.studio"
  private static let defaultExecutablePath = "/Applications/小飞鼠.app/Contents/MacOS/Momonga"

  static var executablePath: String {
    if let path = Bundle.main.executablePath,
       !path.isEmpty,
       !path.contains("/AppTranslocation/"),
       !path.hasPrefix("/private/tmp/"),
       !path.hasPrefix("/tmp/") {
      return path
    }
    return defaultExecutablePath
  }

  private static var agentsDir: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
  }
  private static var plistURL: URL { agentsDir.appendingPathComponent("\(label).plist") }

  static func isEnabled() -> Bool {
    FileManager.default.fileExists(atPath: plistURL.path)
  }

  static func refreshExecutablePathIfNeeded() {
    if let existing = try? String(contentsOf: plistURL, encoding: .utf8),
       !existing.contains(executablePath) {
      _ = writePlist()
    }
  }

  @discardableResult
  static func setEnabled(_ enabled: Bool) -> Bool {
    if enabled {
      return writePlist()
    } else {
      runLaunchctlAsync(["bootout", "gui/\(getuid())/\(label)"])
      do {
        if FileManager.default.fileExists(atPath: plistURL.path) {
          try FileManager.default.removeItem(at: plistURL)
        }
        return true
      } catch {
        return false
      }
    }
  }

  /// launchd picks the agent up at next login. We deliberately do not bootstrap it now,
  /// which would spawn a second instance next to the one already running.
  private static func writePlist() -> Bool {
    let escapedPath = executablePath
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
    let plist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>\(label)</string>
  <key>ProgramArguments</key>
  <array>
    <string>\(escapedPath)</string>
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
    do {
      try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
      try plist.write(to: plistURL, atomically: true, encoding: .utf8)
      return true
    } catch {
      return false
    }
  }

  private static func runLaunchctlAsync(_ args: [String]) {
    DispatchQueue.global(qos: .utility).async {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
      p.arguments = args
      p.standardOutput = FileHandle.nullDevice
      p.standardError = FileHandle.nullDevice
      try? p.run()
      p.waitUntilExit()
    }
  }
}
