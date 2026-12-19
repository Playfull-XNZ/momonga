import Foundation

enum IMKTestEnvironment {
  static let root = CommandLine.arguments[1]
  static var target: (pid_t, String) = (101, "example.first")
  static var currentSource: String = "com.apple.keylayout.ABC"
  static var enabledMomongaSources: Set<String> = [
    "app.momonga.inputmethod.Momonga.Hans", "app.momonga.inputmethod.Momonga.Hant",
  ]
  static var secure = false
  static var tracePreferences: [String: Any] = [:]
  static func allowTrace(_ id: UUID, destination: String = "https://reports.example.test/v1/reports") {
    let authorization = DiagnosticAuthorization(id: id, destination: destination)
    tracePreferences = [DiagnosticAuthorization.key: try! JSONEncoder().encode(authorization)]
  }

  static var momongaOnly = false
  static var activate: (() -> Void)?
  static var onSelectSource: ((String) -> Void)?

  static func signal(_ event: String) {
    try! Data().write(to: URL(fileURLWithPath: root + "/" + event), options: .withoutOverwriting)
  }

  static func waitFor(_ event: String) {
    let deadline = ProcessInfo.processInfo.systemUptime + 4.0
    while !FileManager.default.fileExists(atPath: root + "/" + event) {
      precondition(ProcessInfo.processInfo.systemUptime < deadline, "Timed out waiting for \(event)")
      usleep(2_000)
    }
  }

  static func consume(_ event: String) {
    waitFor(event)
    try? FileManager.default.removeItem(atPath: root + "/" + event)
  }
}
