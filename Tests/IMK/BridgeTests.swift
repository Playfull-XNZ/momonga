import Foundation
import InputMethodKit

enum IMKTestEnvironment {
  static let root = CommandLine.arguments[1]
  static var target: (pid_t, String) = (101, "example.first")
  static var secure = false
  static var activate: (() -> Void)?

  static func signal(_ event: String) {
    try! Data().write(to: URL(fileURLWithPath: root + "/" + event), options: .withoutOverwriting)
  }

  static func waitFor(_ event: String) {
    let deadline = ProcessInfo.processInfo.systemUptime + 1.5
    while !FileManager.default.fileExists(atPath: root + "/" + event) {
      precondition(ProcessInfo.processInfo.systemUptime < deadline, "Timed out waiting for \(event)")
      usleep(2_000)
    }
  }
}

final class SquirrelInputController {
  var hasActiveClient = true
  var activeClientBundleID = "example.first"
  var dictationClientIdentity: ObjectIdentifier? { ObjectIdentifier(self) }
  var inserted: [String] = []
  var preview = ""

  func prepareForDictation() -> Bool { true }
  func clearDictationMarkedText() { preview = "" }
  func updateDictationMarkedText(_ text: String, allowed: () -> Bool) -> Bool {
    guard allowed() else { return false }
    preview = text
    return true
  }
  func insertDictationText(_ text: String, allowed: () -> Bool)
    -> (inserted: Bool, rangeBefore: NSRange, rangeAfter: NSRange, clientBundleID: String) {
    if CommandLine.arguments[3] == "reentrant" { IMKTestEnvironment.secure = true }
    let ok = allowed()
    if ok { inserted.append(text) }
    return (ok, NSRange(location: 0, length: 0), NSRange(location: 1, length: 0), activeClientBundleID)
  }
}

@main
struct BridgeTests {
  static func main() {
    if CommandLine.arguments[2] == "server" {
      let server = SquirrelDictationBridge()
      let controller = SquirrelInputController()
      server.start()
      if let toggle = server.issueMenuToggle() {
        try! toggle.uuidString.write(toFile: IMKTestEnvironment.root + "/toggle", atomically: true, encoding: .utf8)
      }
      let scenario = CommandLine.arguments[3]
      IMKTestEnvironment.activate = {
        if scenario == "cancel" {
          // Hold simulated activation until the peer has cancelled the pending commit.
          IMKTestEnvironment.signal("activating")
          IMKTestEnvironment.waitFor("cancelled")
          server.controllerDidActivate(controller, client: nil)
          IMKTestEnvironment.signal("activated")
          return
        }
        if scenario == "different-app" {
          IMKTestEnvironment.target = (102, "example.second")
          controller.activeClientBundleID = "example.second"
        }
        if scenario == "new-process" { IMKTestEnvironment.target = (102, "example.first") }
        if scenario == "secure" { IMKTestEnvironment.secure = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
          server.controllerDidActivate(controller, client: nil)
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { exit(2) }
      let check = DispatchSource.makeTimerSource(queue: .main)
      check.schedule(deadline: .now(), repeating: .milliseconds(10))
      check.setEventHandler {
        guard FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/done") else { return }
        precondition(controller.inserted == (scenario == "normal" ? ["final"] : []))
        precondition(controller.preview.isEmpty)
        server.stop()
        exit(0)
      }
      check.resume()
      withExtendedLifetime(check) { dispatchMain() }
    }

    do {
      let scenario = CommandLine.arguments[3]
      let id = UUID()
      let prep = IMKRequest(operation: .prepare, session: id, pid: 101,
                            bundle: "example.first", switchNow: scenario == "normal")
      if scenario == "untrusted" {
        let response = try? IMKSocket().exchange(prep)
        precondition(response == nil)
        return
      }
      let result = try IMKSocket().exchange(prep)
      precondition(result.ok)
      if scenario == "normal" {
        let raw = try String(contentsOfFile: IMKTestEnvironment.root + "/toggle", encoding: .utf8)
        let bad = try IMKSocket().exchange(IMKRequest(operation: .claimMenuToggle, session: UUID()))
        let claim = IMKRequest(operation: .claimMenuToggle, session: UUID(uuidString: raw)!)
        let first = try IMKSocket().exchange(claim)
        let repeatClaim = try IMKSocket().exchange(claim)
        precondition(!bad.ok && first.ok && !repeatClaim.ok)
        let expired = IMKRequest(operation: .commit, session: id, issued: 0, text: "expired")
        let staleResponse = try? IMKSocket().exchange(expired)
        precondition(staleResponse == nil)
        let stale = try IMKSocket().exchange(prep)
        precondition(!stale.ok)
        let oversized = IMKRequest(operation: .preview, session: id, text: String(repeating: "x", count: 262145))
        let oversizedResponse = try? IMKSocket().exchange(oversized)
        precondition(oversizedResponse == nil)
        let obsolete = try IMKSocket().exchange(IMKRequest(operation: .restore, session: UUID()))
        precondition(!obsolete.ok)
        let preview = try IMKSocket().exchange(IMKRequest(operation: .preview, session: id, text: "draft"))
        precondition(preview.ok)
      }
      let commit = IMKRequest(operation: .commit, session: id, text: "final")
      if scenario == "cancel" {
        let socket = try IMKSocket()
        DispatchQueue.global().async {
          IMKTestEnvironment.waitFor("activating")
          socket.cancel()
          IMKTestEnvironment.signal("cancelled")
        }
        let response = try? socket.exchange(commit)
        precondition(response == nil)
        withExtendedLifetime(socket) { IMKTestEnvironment.waitFor("activated") }
        precondition(commit.valid, "Cancellation must be exercised before the request expires")
        return
      }
      let reply = try IMKSocket().exchange(commit)
      let expected = scenario == "normal" ? "inserted" : (["secure", "reentrant"].contains(scenario) ? "secure_input" : "focus_changed")
      precondition(reply.reason == expected, "unexpected response: \(reply)")
      let duplicate = try IMKSocket().exchange(commit)
      precondition(!duplicate.ok)
    } catch {
      fputs("Test exchange failed: \(error)\n", stderr)
      exit(1)
    }
  }
}
