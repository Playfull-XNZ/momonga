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

  private static func agentsDir(in home: URL) -> URL {
    home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
  }

  static func plistURL(in home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
    agentsDir(in: home).appendingPathComponent("\(label).plist")
  }

  static func isEnabled(in home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
    enabledArguments(in: home) != nil
  }

  // Only refresh a recognized, enabled login item. Never turn an unreadable,
  // disabled or unrelated plist into a new login preference.
  private static func enabledArguments(in home: URL) -> (path: String, abandon: Bool)? {
    let url = plistURL(in: home)
    guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
          info.isRegularFile == true, info.isSymbolicLink == false,
          let data = try? Data(contentsOf: url),
          let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
          plist["Label"] as? String == label, plist["RunAtLoad"] as? Bool == true,
          plist["Disabled"] == nil || plist["Disabled"] as? Bool == false,
          plist["Program"] == nil,
          let args = plist["ProgramArguments"] as? [String], args.count == 2,
          args[0].hasPrefix("/"), args[0] == executablePath || args[0].hasSuffix(".app/Contents/MacOS/Momonga"),
          args[1] == "--background" else { return nil }
    return (args[0], plist["AbandonProcessGroup"] as? Bool == true)
  }

  private static func xmlEscaped(_ value: String) -> String {
    value
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }

  static func refreshExecutablePathIfNeeded(in home: URL = FileManager.default.homeDirectoryForCurrentUser) {
    guard let item = enabledArguments(in: home) else { return }
    if item.path != executablePath || !item.abandon {
      _ = writePlist(in: home)
    }
  }

  @discardableResult
  static func setEnabled(_ enabled: Bool, in home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
    if enabled {
      return writePlist(in: home)
    } else {
      // Remove only the plist instead of calling `launchctl bootout`, which
      // would SIGTERM the current process if this instance was launched by launchd.
      let url = plistURL(in: home)
      do {
        if FileManager.default.fileExists(atPath: url.path) {
          try FileManager.default.removeItem(at: url)
        }
        return true
      } catch {
        return false
      }
    }
  }

  /// launchd picks the agent up at next login. We deliberately do not bootstrap it now,
  /// which would spawn a second instance next to the one already running.
  private static func writePlist(in home: URL) -> Bool {
    let escapedPath = xmlEscaped(executablePath)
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
  <key>AbandonProcessGroup</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
</dict>
</plist>
"""
    do {
      try FileManager.default.createDirectory(at: agentsDir(in: home), withIntermediateDirectories: true)
      try plist.write(to: plistURL(in: home), atomically: true, encoding: .utf8)
      return true
    } catch {
      return false
    }
  }
}
