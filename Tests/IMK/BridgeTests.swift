import Foundation
import InputMethodKit

final class SquirrelInputController {
  var hasActiveComposition = false
  var hasActiveClient = true
  var activeClientBundleID = "example.first"
  var cachedClientBundleID: String? { activeClientBundleID }
  var dictationClientIdentity: ObjectIdentifier? { hasActiveClient ? ObjectIdentifier(self) : nil }
  var inserted: [String] = []
  var preview = ""
  var rangeBefore = NSRange(location: 0, length: 0)
  var rangeAfter = NSRange(location: 1, length: 0)
  var caretRect = NSRect.zero
  var hasCaretGeometry = false
  var lengthDelta = 0
  var refuseWhenNonEditable = false
  var simulateAbort = false
  var canRebindLiveClient = false
  var prepareCount = 0
  var onPrepareForDictation: (() -> Void)?
  var onBeforeInsert: (() -> Void)?
  var onDuringPreview: ((String) -> Void)?
  var onClearPreview: (() -> Void)?

  private var effectiveCaretGeometry: Bool {
    hasCaretGeometry || caretRect.width > 0 || caretRect.height > 0
  }

  func prepareForDictation() {
    prepareCount += 1
    onPrepareForDictation?()
  }
  func clearDictationMarkedText() {
    guard !preview.isEmpty else { return }
    preview = ""
    onClearPreview?()
  }
  @discardableResult
  func updateDictationMarkedText(_ text: String, allowed: () -> Bool) -> Bool {
    guard hasActiveClient, allowed() else { return false }
    preview = text
    onDuringPreview?(text)
    guard hasActiveClient, allowed() else {
      preview = ""
      return false
    }
    return true
  }
  func insertDictationText(
    _ text: String,
    insertIfUnverified: Bool,
    onWillInsert: (() -> Void)? = nil,
    allowed: () -> Bool
  )
    -> (
      inserted: Bool,
      abortedBeforeInsert: Bool,
      aborted: Bool,
      clientBundleID: String,
      rangeBefore: NSRange,
      rangeAfter: NSRange,
      hasCaretGeometry: Bool,
      lengthDelta: Int
    ) {
    if CommandLine.arguments[3] == "reentrant" { IMKTestEnvironment.secure = true }
    onBeforeInsert?()
    if simulateAbort {
      hasActiveClient = false
      return (false, true, true, activeClientBundleID, rangeBefore, rangeAfter, effectiveCaretGeometry, 0)
    }
    guard hasActiveClient, allowed() else {
      return (false, true, true, activeClientBundleID, rangeBefore, rangeAfter, effectiveCaretGeometry, 0)
    }
    let verified = rangeBefore.location != NSNotFound || effectiveCaretGeometry
    if !verified && (!insertIfUnverified || refuseWhenNonEditable) {
      return (false, false, false, activeClientBundleID, rangeBefore, rangeAfter, effectiveCaretGeometry, 0)
    }
    onWillInsert?()
    inserted.append(text)
    preview = ""
    return (true, false, false, activeClientBundleID, rangeBefore, rangeAfter, effectiveCaretGeometry, lengthDelta)
  }

  func tryRebindLiveClient(expectedMatch: (String) -> Bool) -> Bool {
    guard canRebindLiveClient, expectedMatch(activeClientBundleID) else { return false }
    hasActiveClient = true
    return true
  }
}

@main
struct BridgeTests {
  private static let consent = UUID(uuidString: "00000000-0000-4000-a000-000000000001")!

  static func main() {
    let scenario = CommandLine.arguments[3]
    if scenario == "properties" {
      try! BridgeProperties.run()
    } else if CommandLine.arguments[2] == "server" {
      runServer(scenario: scenario)
    } else {
      runClient(scenario: scenario)
    }
  }

  private static func runServer(scenario: String) {
    if scenario == "socket-wait-over-3s" {
      let listener = try! IMKSocket.listenForRequests { request, _, reply in
        precondition(request.operation == .commit && request.text == "slow")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.15) {
          reply(IMKReply(ok: true, reason: "waited_over_3s"))
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 8) { exit(2) }
      let check = DispatchSource.makeTimerSource(queue: .main)
      check.schedule(deadline: .now(), repeating: .milliseconds(10))
      check.setEventHandler {
        guard FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/done") else { return }
        listener.cancel()
        exit(0)
      }
      check.resume()
      withExtendedLifetime((listener, check)) { dispatchMain() }
    }

    let server = SquirrelDictationBridge()
    let controller = SquirrelInputController()
    let recycled = SquirrelInputController()
    var selectedSources: [String] = []
    var settleSecurePartStarted = false
    IMKTestEnvironment.onSelectSource = { source in
      selectedSources.append(source)
      if scenario == "bounce-masks-secure", !settleSecurePartStarted, source == "com.apple.keylayout.ABC" {
        IMKTestEnvironment.secure = true
      }
    }

    if scenario == "normal" || scenario == "untrusted" {
      IMKTestEnvironment.allowTrace(consent)
    }
    server.start()
    if let toggle = server.issueMenuToggle() {
      try! toggle.uuidString.write(toFile: IMKTestEnvironment.root + "/toggle", atomically: true, encoding: .utf8)
    }

    switch scenario {
    case "same-app-recycle", "same-app-recycle-switch-first", "commit-bounce-with-bound-client":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
      server.controllerDidActivate(controller, client: nil)
    case "pre-insert-xpc-same-app-recycle":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
      controller.onBeforeInsert = {
        server.controllerDidDeactivate(controller)
        controller.hasActiveClient = false
        server.controllerDidActivate(recycled, client: nil)
      }
      server.controllerDidActivate(controller, client: nil)
    case "helper-xpc-bundle-match":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
      controller.activeClientBundleID = "com.apple.WebKit.WebContent"
      recycled.activeClientBundleID = "example.first.helper"
      server.controllerDidActivate(controller, client: nil)
    case "async-not-found-caret":
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      controller.rangeAfter = NSRange(location: NSNotFound, length: 0)
      controller.hasCaretGeometry = true
    case "non-editable-bounce":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      controller.rangeAfter = NSRange(location: NSNotFound, length: 0)
      controller.hasCaretGeometry = false
      controller.refuseWhenNonEditable = true
      recycled.rangeBefore = NSRange(location: NSNotFound, length: 0)
      recycled.rangeAfter = NSRange(location: NSNotFound, length: 0)
      recycled.hasCaretGeometry = true
      server.controllerDidActivate(controller, client: nil)
    case "zero-size-origin-rect-not-editable":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      controller.rangeAfter = NSRange(location: NSNotFound, length: 0)
      controller.caretRect = NSRect(x: 120, y: 80, width: 0, height: 0)
      controller.hasCaretGeometry = false
      controller.lengthDelta = 0
      server.controllerDidActivate(controller, client: nil)
    case "no-double-insert-on-unverified-outer":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      controller.rangeAfter = NSRange(location: NSNotFound, length: 0)
      controller.hasCaretGeometry = false
      controller.refuseWhenNonEditable = false
      recycled.rangeBefore = NSRange(location: 0, length: 0)
      recycled.rangeAfter = NSRange(location: 5, length: 0)
      recycled.hasCaretGeometry = true
      server.controllerDidActivate(controller, client: nil)
    case "last-deactivated-live-rebind":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
      controller.canRebindLiveClient = true
      server.controllerDidActivate(controller, client: nil)
      server.controllerDidDeactivate(controller)
      controller.hasActiveClient = false
    case "spotlight-overlay-rejected":
      IMKTestEnvironment.target = (101, "com.apple.Safari")
      IMKTestEnvironment.currentSource = "com.apple.keylayout.ABC"
      controller.activeClientBundleID = "com.apple.Spotlight"
      recycled.activeClientBundleID = "com.apple.Spotlight"
    case "aborted-not-non-editable":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      controller.rangeAfter = NSRange(location: NSNotFound, length: 0)
      controller.hasCaretGeometry = false
      controller.onBeforeInsert = {
        IMKTestEnvironment.target = (102, "example.second")
      }
      controller.simulateAbort = true
      server.controllerDidActivate(controller, client: nil)
    case "bounce-masks-secure":
      IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
    default:
      break
    }

    IMKTestEnvironment.activate = {
      if scenario == "last-deactivated-live-rebind" {
        // Recycle the client without a new activateServer callback.
        return
      }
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
        if scenario == "non-editable-bounce" || scenario == "no-double-insert-on-unverified-outer" {
          server.controllerDidDeactivate(controller)
          server.controllerDidActivate(recycled, client: nil)
        } else if scenario == "commit-bounce-with-bound-client" {
          server.controllerDidActivate(recycled, client: nil)
        } else {
          server.controllerDidActivate(controller, client: nil)
        }
      }
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(2) }
    let check = DispatchSource.makeTimerSource(queue: .main)
    var deactivatedTriggered = false
    var recycledTriggered = false
    var dropClientTriggered = false
    var spotlightActivated = false
    var staleSpotlightTriggered = false
    var staleDeactivateTriggered = false
    var momongaOnlyUnverifiedTriggered = false
    var momongaOnlyEmptyTriggered = false
    var prepareSettleFlickerTriggered = false
    var prepareDictationFlickerTriggered = false
    var backToBackPart2Started = false
    var backToBackPart3Started = false
    var backToBackDelayedABCInjected = false
    var previewInFlight = false
    var insertedDuringPreview = false
    var p1CommitReply: IMKReply?
    var p1AbortedCommitReply: IMKReply?
    var p1PeerFDs: [Int32] = []
    if scenario == "same-app-recycle-switch-first" {
      recycled.onBeforeInsert = {
        if previewInFlight {
          insertedDuringPreview = true
        }
      }
      recycled.onDuringPreview = { text in
        if text == "in-flight-commit" {
          previewInFlight = true
          defer { previewInFlight = false }
          let sidPath = IMKTestEnvironment.root + "/reentrant-session"
          let sid = UUID(uuidString: try! String(contentsOfFile: sidPath, encoding: .utf8))!
          try? FileManager.default.removeItem(atPath: sidPath)
          var fds: [Int32] = [0, 0]
          precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
          let commitSock = try! IMKSocket(fds[0])
          p1PeerFDs.append(fds[1])
          let commitReq = IMKRequest(operation: .commit, session: sid, text: "after-preview")
          server.testInjectRequest(commitReq, socket: commitSock) { reply in
            p1CommitReply = reply
          }
          RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
          precondition(p1CommitReply == nil, "commit must not execute while s.previewing == true")
          precondition(!recycled.inserted.contains("after-preview"), "insert must not occur while previewing")
        } else if text == "in-flight-restore" {
          previewInFlight = true
          defer { previewInFlight = false }
          let sidPath = IMKTestEnvironment.root + "/reentrant-session"
          let sid = UUID(uuidString: try! String(contentsOfFile: sidPath, encoding: .utf8))!
          try? FileManager.default.removeItem(atPath: sidPath)
          var fds1: [Int32] = [0, 0]
          precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds1) == 0)
          let commitSock = try! IMKSocket(fds1[0])
          p1PeerFDs.append(fds1[1])
          let commitReq = IMKRequest(operation: .commit, session: sid, text: "never-inserted")
          server.testInjectRequest(commitReq, socket: commitSock) { reply in
            p1AbortedCommitReply = reply
          }
          var fds2: [Int32] = [0, 0]
          precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds2) == 0)
          let restoreSock = try! IMKSocket(fds2[0])
          p1PeerFDs.append(fds2[1])
          var restoreOK = false
          server.testInjectRequest(IMKRequest(operation: .restore, session: sid), socket: restoreSock) { reply in
            restoreOK = reply.ok
          }
          precondition(restoreOK, "restore while previewing must succeed")
          precondition(
            p1AbortedCommitReply?.ok == false && p1AbortedCommitReply?.reason == "focus_changed",
            "end(s) must answer deferred commit pendingReply immediately, got \(String(describing: p1AbortedCommitReply))"
          )
        }
      }
    }
    check.schedule(deadline: .now(), repeating: .milliseconds(10))
    check.setEventHandler {
      if (scenario == "same-app-recycle" || scenario == "helper-xpc-bundle-match"), !recycledTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/recycle") {
        recycledTriggered = true
        server.controllerDidDeactivate(controller)
        server.controllerDidActivate(recycled, client: nil)
        IMKTestEnvironment.signal("recycled")
      }
      if scenario == "commit-bounce-with-bound-client", !dropClientTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/drop-client") {
        dropClientTriggered = true
        controller.hasActiveClient = false
        IMKTestEnvironment.signal("client-dropped")
      }
      if scenario == "spotlight-overlay-rejected", !spotlightActivated,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/activate-spotlight") {
        spotlightActivated = true
        IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
        server.controllerDidActivate(recycled, client: nil)
        IMKTestEnvironment.signal("spotlight-active")
      }
      if scenario == "spotlight-overlay-rejected", !staleSpotlightTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/stale-spotlight-abc") {
        staleSpotlightTriggered = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/stale-spotlight-abc")
        // External switcher moves away from Momonga without calling deactivateServer on Spotlight controller.
        IMKTestEnvironment.currentSource = "com.apple.keylayout.ABC"
        IMKTestEnvironment.signal("stale-spotlight-abc-ready")
      }
      if scenario == "last-deactivated-live-rebind", !staleDeactivateTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/stale-deactivate") {
        staleDeactivateTriggered = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/stale-deactivate")
        IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
        server.controllerDidDeactivate(controller)
        controller.hasActiveClient = false
        server.testAgeLastDeactivatedController(by: 11.0)
        IMKTestEnvironment.signal("stale-deactivated")
      }
      if scenario == "non-editable-bounce", !momongaOnlyUnverifiedTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/momonga-only-unverified") {
        momongaOnlyUnverifiedTriggered = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/momonga-only-unverified")
        IMKTestEnvironment.momongaOnly = true
        IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
        IMKTestEnvironment.activate = {}
        recycled.activeClientBundleID = "example.first"
        recycled.rangeBefore = NSRange(location: NSNotFound, length: 0)
        recycled.rangeAfter = NSRange(location: NSNotFound, length: 0)
        recycled.hasCaretGeometry = false
        recycled.refuseWhenNonEditable = false
        recycled.lengthDelta = 12
        server.controllerDidActivate(recycled, client: nil)
        IMKTestEnvironment.signal("momonga-only-ready")
      }
      if scenario == "non-editable-bounce", !momongaOnlyEmptyTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/momonga-only-empty") {
        momongaOnlyEmptyTriggered = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/momonga-only-empty")
        recycled.activeClientBundleID = ""
        recycled.rangeBefore = NSRange(location: 0, length: 0)
        recycled.rangeAfter = NSRange(location: 1, length: 0)
        recycled.lengthDelta = 0
        IMKTestEnvironment.signal("momonga-only-empty-ready")
      }
      if scenario == "same-app-recycle-switch-first" {
        if !deactivatedTriggered,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/deactivate") {
          deactivatedTriggered = true
          precondition(controller.preview == "draft1", "expected initial preview draft1, got \(controller.preview)")
          server.controllerDidDeactivate(controller)
          IMKTestEnvironment.signal("deactivated")
        }
        if !recycledTriggered,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/recycle") {
          recycledTriggered = true
          server.controllerDidActivate(recycled, client: nil)
          IMKTestEnvironment.signal("recycled")
        }
        if !prepareSettleFlickerTriggered,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/prepare-settle-flicker") {
          prepareSettleFlickerTriggered = true
          try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/prepare-settle-flicker")
          server.controllerDidDeactivate(recycled)
          IMKTestEnvironment.currentSource = "com.apple.keylayout.ABC"
          controller.hasActiveClient = true
          recycled.hasActiveClient = true
          IMKTestEnvironment.activate = {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
              server.controllerDidActivate(controller, client: nil)
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.001) {
                server.controllerDidDeactivate(controller)
                controller.hasActiveClient = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) {
                  server.controllerDidActivate(recycled, client: nil)
                }
              }
            }
          }
          IMKTestEnvironment.signal("prepare-settle-flicker-ready")
        }
        if !prepareDictationFlickerTriggered,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/prepare-dictation-flicker") {
          // Wait until Part 3a's post-commit restore completes before setting up Part 3b.
          if IMKTestEnvironment.currentSource == "com.apple.keylayout.ABC" {
            prepareDictationFlickerTriggered = true
            try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/prepare-dictation-flicker")
            IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
            controller.hasActiveClient = true
            recycled.hasActiveClient = true
            controller.onPrepareForDictation = {
              controller.onPrepareForDictation = nil
              server.controllerDidDeactivate(controller)
              controller.hasActiveClient = false
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) {
                server.controllerDidActivate(recycled, client: nil)
              }
            }
            IMKTestEnvironment.activate = {
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                server.controllerDidActivate(recycled, client: nil)
              }
            }
            server.controllerDidActivate(controller, client: nil)
            IMKTestEnvironment.signal("prepare-dictation-flicker-ready")
          }
        }
      }
      if scenario == "bounce-masks-secure", !settleSecurePartStarted,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/settle-masks-secure") {
        settleSecurePartStarted = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/settle-masks-secure")
        IMKTestEnvironment.secure = false
        IMKTestEnvironment.currentSource = "com.apple.keylayout.ABC"
        server.controllerDidDeactivate(controller)
        controller.hasActiveClient = true
        controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
        controller.rangeAfter = NSRange(location: NSNotFound, length: 0)
        controller.hasCaretGeometry = false
        controller.refuseWhenNonEditable = false
        controller.lengthDelta = 0
        controller.onBeforeInsert = {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            IMKTestEnvironment.secure = true
          }
        }
        IMKTestEnvironment.signal("settle-masks-secure-ready")
      }
      if scenario == "back-to-back-restore" {
        if !backToBackPart2Started,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/part1-verify-abc") {
          if IMKTestEnvironment.currentSource == "com.apple.keylayout.ABC" {
            backToBackPart2Started = true
            try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/part1-verify-abc")
            let abcCount = selectedSources.filter { $0 == "com.apple.keylayout.ABC" }.count
            precondition(abcCount == 1,
                         "expected exactly 1 ABC restore after back-to-back dictation, got \(abcCount) in \(selectedSources)")
            IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
            controller.hasActiveClient = true
            server.controllerDidActivate(controller, client: nil)
            IMKTestEnvironment.signal("part2-hant-ready")
          }
        }
        if !backToBackPart3Started,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/part3-bounce-inherit") {
          if IMKTestEnvironment.currentSource == "app.momonga.inputmethod.Momonga.Hant" {
            backToBackPart3Started = true
            try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/part3-bounce-inherit")
            server.controllerDidDeactivate(controller)
            controller.hasActiveClient = true
            IMKTestEnvironment.signal("part3-ready")
          }
        }
        if !backToBackDelayedABCInjected,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/simulate-delayed-abc") {
          backToBackDelayedABCInjected = true
          try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/simulate-delayed-abc")
          IMKTestEnvironment.currentSource = "com.apple.keylayout.ABC"
          IMKTestEnvironment.signal("delayed-abc-injected")
        }
      }

      guard FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/done") else { return }
      if scenario == "back-to-back-restore" && IMKTestEnvironment.currentSource != "app.momonga.inputmethod.Momonga.Hant" {
        // Poll on the server until the restore verification timer restores Momonga.Hant.
        return
      }
      switch scenario {
      case "same-app-recycle", "pre-insert-xpc-same-app-recycle":
        precondition(controller.inserted.isEmpty && recycled.inserted == ["final"],
                     "expected recycled insert, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
        precondition(recycled.preview.isEmpty)
      case "same-app-recycle-switch-first":
        precondition(!insertedDuringPreview, "commit must execute strictly after preview finishes")
        precondition(
          p1CommitReply?.ok == true && p1CommitReply?.reason == "inserted",
          "expected deferred commit reply inserted, got \(String(describing: p1CommitReply))"
        )
        precondition(
          p1AbortedCommitReply?.ok == false && p1AbortedCommitReply?.reason == "focus_changed",
          "expected aborted deferred commit reply, got \(String(describing: p1AbortedCommitReply))"
        )
        precondition(
          controller.inserted.isEmpty && recycled.inserted == ["final", "after-preview", "after-settle-flicker", "after-prepare-flicker"],
          "expected recycled inserts, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)"
        )
        precondition(recycled.preview.isEmpty)
      case "non-editable-bounce":
        precondition(
          controller.inserted.isEmpty && recycled.inserted == ["final", "momonga-only-unverified", "momonga-only-empty"],
          "expected bounce + Momonga-only inserts, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)"
        )
        precondition(selectedSources.contains("com.apple.keylayout.ABC"),
                     "expected bounce through ABC in part 1, got \(selectedSources)")
      case "commit-bounce-with-bound-client", "no-double-insert-on-unverified-outer":
        precondition(controller.inserted.isEmpty && recycled.inserted == ["final"],
                     "expected bounce insert into recycled with zero outer inserts, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
        precondition(selectedSources.contains("com.apple.keylayout.ABC"),
                     "expected bounce through ABC, got \(selectedSources)")
      case "helper-xpc-bundle-match":
        precondition(controller.inserted == ["first"] && recycled.inserted == ["second"],
                     "expected WebKit + helper inserts, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
      case "zero-size-origin-rect-not-editable":
        precondition(recycled.inserted.isEmpty, "unexpected recycled insert: \(recycled.inserted)")
      case "spotlight-overlay-rejected":
        precondition(controller.inserted.isEmpty && recycled.inserted == ["spotlight-ok"],
                     "expected Spotlight rejected cross-app and when non-Momonga, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
      case "back-to-back-restore":
        precondition(controller.inserted == ["first", "second", "hant-preserved", "bounced-1"],
                     "expected back-to-back + Hant + bounce-inherit commits, got \(controller.inserted)")
        precondition(IMKTestEnvironment.currentSource == "app.momonga.inputmethod.Momonga.Hant",
                     "expected final restore to Momonga.Hant, got \(IMKTestEnvironment.currentSource)")
      case "normal", "async-not-found-caret", "last-deactivated-live-rebind":
        precondition(controller.inserted == ["final"], "expected final insert, got \(controller.inserted)")
      default:
        precondition(controller.inserted.isEmpty && recycled.inserted.isEmpty,
                     "expected zero inserts for \(scenario), got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
      }
      precondition(controller.preview.isEmpty || scenario == "same-app-recycle-switch-first")
      for fd in p1PeerFDs { close(fd) }
      server.stop()
      exit(0)
    }
    check.resume()
    withExtendedLifetime(check) { dispatchMain() }
  }

  private static func runClient(scenario: String) {
    do {
      if scenario == "socket-wait-over-3s" {
        let reply = try IMKSocket().exchange(IMKRequest(operation: .commit, session: UUID(), text: "slow"))
        precondition(reply.ok && reply.reason == "waited_over_3s", "unexpected reply: \(reply)")
        return
      }

      if scenario == "back-to-back-restore" {
        let id1 = UUID()
        let prep1 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id1, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep1.ok && prep1.previousInputSource == "com.apple.keylayout.ABC", "prep1=\(prep1)")
        let commit1 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id1, text: "first"))
        precondition(commit1.ok && commit1.reason == "inserted", "commit1=\(commit1)")

        // Trigger Dictation #2 immediately within the 60ms post-commit restore window.
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep2.ok && prep2.previousInputSource == "com.apple.keylayout.ABC",
                     "Dictation #2 must inherit ABC instead of Momonga, got \(prep2)")

        // Wait past Dictation #1's original 60ms restore timer to ensure it was cancelled cleanly.
        usleep(80_000)
        let commit2 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id2, text: "second"))
        precondition(commit2.ok && commit2.reason == "inserted", "commit2=\(commit2)")

        // fallbackPreviousSource of Momonga.Hant while currentSource is Momonga.Hans
        // must be preserved and restored after commit.
        IMKTestEnvironment.signal("part1-verify-abc")
        IMKTestEnvironment.consume("part2-hant-ready")
        let id3 = UUID()
        let prep3 = try IMKSocket().exchange(IMKRequest(
          operation: .prepare,
          session: id3,
          pid: 101,
          bundle: "example.first",
          switchNow: false,
          fallbackPreviousSource: "app.momonga.inputmethod.Momonga.Hant"
        ))
        precondition(prep3.ok && prep3.previousInputSource == "app.momonga.inputmethod.Momonga.Hant",
                     "expected Hant fallback preserved, got \(prep3)")
        let commit3 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id3, text: "hant-preserved"))
        precondition(commit3.ok && commit3.reason == "inserted", "commit3=\(commit3)")

        // Back-to-back session inherits bounceSource + forceCheck from pendingRestore
        // so a delayed async TSM bounce back to ABC is caught by restoreVerifyWork and restored to Hant.
        IMKTestEnvironment.signal("part3-bounce-inherit")
        IMKTestEnvironment.consume("part3-ready")
        let id4 = UUID()
        let prep4 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id4, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep4.ok && prep4.previousInputSource == "app.momonga.inputmethod.Momonga.Hant", "prep4=\(prep4)")
        let commit4 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id4, text: "bounced-1"))
        precondition(commit4.ok && commit4.reason == "inserted", "commit4=\(commit4)")

        // Trigger Session B immediately within the 60ms post-commit restore window and restore cleanly.
        let id5 = UUID()
        let prep5 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id5, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep5.ok && prep5.previousInputSource == "app.momonga.inputmethod.Momonga.Hant", "prep5=\(prep5)")
        let restore5 = try IMKSocket().exchange(IMKRequest(operation: .restore, session: id5))
        precondition(restore5.ok, "restore5=\(restore5)")
        IMKTestEnvironment.signal("simulate-delayed-abc")
        IMKTestEnvironment.consume("delayed-abc-injected")
        return
      }

      if scenario == "helper-xpc-bundle-match" {
        let id1 = UUID()
        let prep1 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id1, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep1.ok, "prep1 failed: \(prep1)")
        let commit1 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id1, text: "first"))
        precondition(commit1.ok && commit1.reason == "inserted", "commit1 failed: \(commit1)")

        IMKTestEnvironment.signal("recycle")
        IMKTestEnvironment.waitFor("recycled")

        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep2.ok, "prep2 failed: \(prep2)")
        let commit2 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id2, text: "second"))
        precondition(commit2.ok && commit2.reason == "inserted", "commit2 failed: \(commit2)")
        return
      }

      if scenario == "spotlight-overlay-rejected" {
        // Reject the stale Spotlight client when Safari owns the input field.
        let id1 = UUID()
        let prep1 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id1, pid: 101,
                                                        bundle: "com.apple.Safari", switchNow: false))
        precondition(prep1.ok, "spotlight part1 prepare failed: \(prep1)")
        let commit1 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id1, text: "blocked"))
        precondition(!commit1.ok && commit1.reason == "no_client",
                     "expected cross-app Spotlight rejection with no_client, got \(commit1)")

        // Keep the Spotlight client if it was active when preparation began.
        IMKTestEnvironment.signal("activate-spotlight")
        IMKTestEnvironment.waitFor("spotlight-active")
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "com.apple.Safari", switchNow: false))
        precondition(prep2.ok, "spotlight part2 prepare failed: \(prep2)")
        let commit2 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id2, text: "spotlight-ok"))
        precondition(commit2.ok && commit2.reason == "inserted",
                     "expected Spotlight insert when prepared in Spotlight, got \(commit2)")

        // Stale Spotlight activeController while current source is non-Momonga must be ignored.
        IMKTestEnvironment.signal("stale-spotlight-abc")
        IMKTestEnvironment.consume("stale-spotlight-abc-ready")
        let id3 = UUID()
        let prep3 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id3, pid: 101,
                                                        bundle: "com.apple.Safari", switchNow: false))
        precondition(prep3.ok, "spotlight part3 prepare failed: \(prep3)")
        let commit3 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id3, text: "stale-spotlight-blocked"))
        precondition(!commit3.ok && commit3.reason == "no_client",
                     "expected stale Spotlight ignored when current source is non-Momonga, got \(commit3)")
        return
      }

      let id = UUID()
      let switchNow = (
        scenario == "normal"
          || scenario == "same-app-recycle-switch-first"
          || scenario == "commit-bounce-with-bound-client"
      )
      let prep = IMKRequest(operation: .prepare, session: id, pid: 101,
                            bundle: "example.first", switchNow: switchNow)
      if scenario == "untrusted" {
        let response = try? IMKSocket().exchange(prep)
        let trace = try? IMKSocket().exchange(IMKRequest(operation: .diagnostics, session: consent))
        precondition(response == nil && trace == nil)
        return
      }
      let result = try IMKSocket().exchange(prep)
      precondition(result.ok, "prepare failed for \(scenario): \(result)")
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
        precondition(!stale.ok && stale.reasonDetail != nil)
        let oversized = IMKRequest(operation: .preview, session: id, text: String(repeating: "x", count: 262145))
        let oversizedResponse = try? IMKSocket().exchange(oversized)
        precondition(oversizedResponse == nil)
        let obsolete = try IMKSocket().exchange(IMKRequest(operation: .restore, session: UUID()))
        precondition(!obsolete.ok && obsolete.reasonDetail == "session_mismatch")
        let preview = try IMKSocket().exchange(IMKRequest(operation: .preview, session: id, text: "draft"))
        precondition(preview.ok)
        let denied = try IMKSocket().exchange(IMKRequest(operation: .diagnostics, session: id))
        let trace = try IMKSocket().exchange(IMKRequest(operation: .diagnostics, session: consent))
        precondition(!denied.ok && denied.diagnostics == nil)
        precondition(trace.ok && trace.diagnostics?.first?.kind == .imeEnter)
        precondition(trace.diagnostics?.first?.app == "example.first")
      }
      if scenario == "same-app-recycle" {
        IMKTestEnvironment.signal("recycle")
        IMKTestEnvironment.waitFor("recycled")
      }
      if scenario == "commit-bounce-with-bound-client" {
        IMKTestEnvironment.signal("drop-client")
        IMKTestEnvironment.waitFor("client-dropped")
      }
      if scenario == "same-app-recycle-switch-first" {
        func checkPreview(_ text: String, reason: String = "") throws {
          let request = IMKRequest(operation: .preview, session: id, text: text)
          let reply = try IMKSocket().exchange(request)
          precondition(reply.ok && reply.reason == reason, "preview result for \(text): \(reply)")
        }
        try checkPreview("draft1")
        IMKTestEnvironment.signal("deactivate")
        IMKTestEnvironment.waitFor("deactivated")
        // Preview while temporarily unbound mid same-app proxy recycle must keep the session alive.
        try checkPreview("draft2", reason: "preview_deferred")
        IMKTestEnvironment.signal("recycle")
        IMKTestEnvironment.waitFor("recycled")
        try checkPreview("draft3")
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
      let expected: String
      switch scenario {
      case "normal", "same-app-recycle", "same-app-recycle-switch-first",
           "async-not-found-caret", "non-editable-bounce",
           "commit-bounce-with-bound-client", "pre-insert-xpc-same-app-recycle",
           "no-double-insert-on-unverified-outer", "last-deactivated-live-rebind":
        expected = "inserted"
      case "zero-size-origin-rect-not-editable":
        expected = "non_editable"
      case "secure", "reentrant", "bounce-masks-secure":
        expected = "secure_input"
      default:
        expected = "focus_changed"
      }
      precondition(reply.reason == expected, "unexpected response for \(scenario): \(reply), expected \(expected)")
      if !reply.ok {
        precondition(reply.reasonDetail != nil && !(reply.reasonDetail?.isEmpty ?? true),
                     "expected non-empty reasonDetail for failure \(scenario): \(reply)")
      }
      let duplicate = try IMKSocket().exchange(commit)
      precondition(!duplicate.ok && duplicate.reasonDetail == "session_unknown")

      if scenario == "same-app-recycle-switch-first" {
        // .commit arriving while s.previewing == true executes strictly after preview returns.
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "example.first", switchNow: true))
        precondition(prep2.ok, "Deferred commit setup failed: \(prep2)")
        try id2.uuidString.write(toFile: IMKTestEnvironment.root + "/reentrant-session", atomically: true, encoding: .utf8)
        let previewSuperseded = try IMKSocket().exchange(IMKRequest(operation: .preview, session: id2, text: "in-flight-commit"))
        precondition(!previewSuperseded.ok && previewSuperseded.reasonDetail == "preview_superseded_by_commit",
                     "expected preview superseded by deferred commit, got \(previewSuperseded)")

        // end(s) while deferred commit is waiting answers pendingReply immediately.
        let id3 = UUID()
        let prep3 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id3, pid: 101,
                                                        bundle: "example.first", switchNow: true))
        precondition(prep3.ok, "Deferred cancellation setup failed: \(prep3)")
        try id3.uuidString.write(toFile: IMKTestEnvironment.root + "/reentrant-session", atomically: true, encoding: .utf8)
        let previewAborted = try IMKSocket().exchange(IMKRequest(operation: .preview, session: id3, text: "in-flight-restore"))
        precondition(!previewAborted.ok && previewAborted.reasonDetail == "preview_superseded_by_commit",
                     "expected aborted preview reply, got \(previewAborted)")

        // 1ms deactivate flicker during prepare(switchNow: true) settle window recovers cleanly.
        IMKTestEnvironment.signal("prepare-settle-flicker")
        IMKTestEnvironment.consume("prepare-settle-flicker-ready")
        let id4 = UUID()
        let prep4 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id4, pid: 101,
                                                        bundle: "example.first", switchNow: true))
        precondition(prep4.ok, "Activation lost while waiting for the input source: \(prep4)")
        let commit4 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id4, text: "after-settle-flicker"))
        precondition(commit4.ok && commit4.reason == "inserted", "commit4 failed: \(commit4)")

        // 1ms deactivate flicker during prepareForDictation() recovers cleanly via waitForFollowUpActivation.
        IMKTestEnvironment.signal("prepare-dictation-flicker")
        IMKTestEnvironment.consume("prepare-dictation-flicker-ready")
        let id5 = UUID()
        let prep5 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id5, pid: 101,
                                                        bundle: "example.first", switchNow: true))
        precondition(prep5.ok, "Activation lost during prepareForDictation: \(prep5)")
        let commit5 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id5, text: "after-prepare-flicker"))
        precondition(commit5.ok && commit5.reason == "inserted", "commit5 failed: \(commit5)")
      }
      if scenario == "bounce-masks-secure" {
        // Secure Input arriving during the non-editable settle window must return
        // "secure_input" (never masked as "non_editable").
        IMKTestEnvironment.signal("settle-masks-secure")
        IMKTestEnvironment.consume("settle-masks-secure-ready")
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep2.ok, "settle-masks-secure prepare failed: \(prep2)")
        let commit2 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id2, text: "blocked-by-secure-settle"))
        precondition(!commit2.ok && commit2.reason == "secure_input",
                     "expected secure_input during non-editable settle window, got \(commit2)")
      }
      if scenario == "non-editable-bounce" {
        // Momonga-only user on unverified-before-insert field falls back to live controller.
        IMKTestEnvironment.signal("momonga-only-unverified")
        IMKTestEnvironment.consume("momonga-only-ready")
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep2.ok, "momonga-only unverified prepare failed: \(prep2)")
        let commit2 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id2, text: "momonga-only-unverified"))
        precondition(commit2.ok && commit2.reason == "inserted",
                     "expected Momonga-only unverified commit to insert, got \(commit2)")

        // Momonga-only user on empty-bundle client falls back with tookFastPath = false.
        IMKTestEnvironment.signal("momonga-only-empty")
        IMKTestEnvironment.consume("momonga-only-empty-ready")
        let id3 = UUID()
        let prep3 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id3, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep3.ok, "momonga-only empty-bundle prepare failed: \(prep3)")
        let commit3 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id3, text: "momonga-only-empty"))
        precondition(commit3.ok && commit3.reason == "inserted",
                     "expected Momonga-only empty-bundle commit to insert, got \(commit3)")
      }
      if scenario == "last-deactivated-live-rebind" {
        // Stale lastDeactivatedController (>10s old) must be rejected.
        IMKTestEnvironment.signal("stale-deactivate")
        IMKTestEnvironment.consume("stale-deactivated")
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep2.ok, "stale-rebind prepare failed: \(prep2)")
        let commit2 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id2, text: "stale-blocked"))
        precondition(!commit2.ok && commit2.reason == "no_client",
                     "expected stale lastDeactivatedController (>10s) to fail with no_client, got \(commit2)")
      }
    } catch {
      fputs("Test exchange failed: \(error)\n", stderr)
      exit(1)
    }
  }
}
