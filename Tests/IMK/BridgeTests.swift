import Foundation
import InputMethodKit

final class SquirrelInputController {
  var hasActiveComposition = false
  var hasActiveClient = true
  var activeClientBundleID = "example.first"
  var cachedClientBundleID: String? { activeClientBundleID }
  var dictationClientIdentity: ObjectIdentifier? { hasActiveClient ? ObjectIdentifier(self) : nil }
  func liveTextReport() -> String { "stand-in" }
  var inserted: [String] = []
  var textBeforeCursor: String?
  var corrections: [IMKCorrection] = []
  func takeDictationCorrections() -> [IMKCorrection] { defer { corrections = [] }; return corrections }
  var preview = ""
  var rangeBefore = NSRange(location: 0, length: 0)
  var dictationMarkedRange: NSRange {
    NSRange(location: preview.isEmpty ? NSNotFound : 0, length: preview.utf16.count)
  }
  private(set) var dictationSelectedRange = NSRange(location: NSNotFound, length: 0)
  private(set) var dictationDocumentLength = 0
  var caretRect = NSRect.zero
  var hasCaretGeometry = false
  var simulateAbort = false
  var prepareCount = 0
  var onPrepareForDictation: (() -> Void)?
  var onBeforeInsert: (() -> Void)?
  var onDuringPreview: ((String) -> Void)?
  var onClearPreview: (() -> Void)?

  private var effectiveCaretGeometry: Bool {
    hasCaretGeometry || caretRect.width > 0 || caretRect.height > 0
  }
  func dictationText(in span: NSRange) -> String? {
    guard let last = inserted.last, span == NSRange(location: 0, length: last.utf16.count) else { return nil }
    return last
  }

  func hasLiveDictationCaret(allowed: () -> Bool) -> Bool {
    hasActiveClient && rangeBefore.location != NSNotFound && caretRect.height > 0 && allowed()
  }

  func prepareForDictation() {
    prepareCount += 1
    onPrepareForDictation?()
  }
  var selectionLeft = CommandLine.arguments.count > 3 && CommandLine.arguments[3] == "selection-left"
  func takeDictationSelectionLeft() -> Bool {
    defer { selectionLeft = false }
    return selectionLeft
  }
  func clearDictationMarkedText() {
    guard !preview.isEmpty else { return }
    preview = ""
    onClearPreview?()
  }
  @discardableResult
  func updateDictationMarkedText(
    _ text: String, policy: DictationHostPolicy = .standard,
    canConfirmWebDraft: () -> Bool = { false }, allowed: () -> Bool
  ) -> Bool {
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
    policy: DictationHostPolicy,
    beginWrite: (DictationWrite.Phase) -> Bool,
    allowed: () -> Bool
  ) -> DictationWrite {
    if CommandLine.arguments[3] == "reentrant" { IMKTestEnvironment.secure = true }
    onBeforeInsert?()
    if simulateAbort {
      hasActiveClient = false
      return .interrupted
    }
    guard hasActiveClient, allowed() else { return .interrupted }
    let hasSelection = rangeBefore.location != NSNotFound
    guard hasSelection || effectiveCaretGeometry else { return .notEditable }
    guard beginWrite(.insert) else { return .interrupted }
    inserted.append(text)
    preview = ""
    dictationDocumentLength = text.utf16.count
    dictationSelectedRange = NSRange(location: hasSelection ? text.utf16.count : NSNotFound, length: 0)
    return hasSelection ? .sent(.selection(start: 0)) : .sent(.document(length: 0))
  }

  /// V2.1-PAL-53 stand-ins: the write at deactivation, with nothing to confirm it.
  func deactivationAnchor(for text: String) -> DictationWrite.Anchor? { hasActiveClient ? .selection(start: 0) : nil }
  func writeAtDeactivation(_ text: String, anchor: DictationWrite.Anchor, policy: DictationHostPolicy) -> DictationWrite.Receipt {
    inserted.append(text)
    return .unverified
  }

}

@main
struct BridgeTests {
  private static let hans = "app.momonga.inputmethod.Momonga.Hans"
  private static let hant = "app.momonga.inputmethod.Momonga.Hant"
  private static let abc = "com.apple.keylayout.ABC"

  static func main() {
    let scenario = CommandLine.arguments[3]
    if scenario == "endpoints" && CommandLine.arguments[2] != "wrong-server" {
      try! PaletteEndpointTests.run(CommandLine.arguments[2])
    } else if scenario == "relay" {
      try! PaletteEndpointTests.runRelay(CommandLine.arguments[2])
    } else if CommandLine.arguments[2] == "wrong-server" {
      runWrongServer()
    } else if scenario == "properties" {
      try! BridgeProperties.run()
    } else if CommandLine.arguments[2] == "server" {
      runServer(scenario: scenario)
    } else {
      runClient(scenario: scenario)
    }
  }

  // Only the signed input method may answer the companion. A listener with
  // the companion's own signature must never receive a frame.
  private static func runWrongServer() {
    let listener = try! IMKSocket.listenForRequests { _, _, _ in
      fatalError("A peer with the wrong signing identity received the request")
    }
    defer { listener.cancel() }
    do {
      _ = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: UUID())) {
        fatalError("Sent before authenticating the listener")
      }
      fatalError("Accepted a listener without the input method's signature")
    } catch IMKSocket.Failure.peerAuth {
    } catch {
      fatalError("Unexpected transport error: \(error)")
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

    if scenario.hasPrefix("learned-") { runLearnedServer(scenario) }

    let server = SquirrelDictationBridge()
    let controller = SquirrelInputController()
    controller.textBeforeCursor = "前面的字"
    controller.corrections = [IMKCorrection(heard: "后", typed: "候", before: "这个", after: "选")]
    let recycled = SquirrelInputController()
    // Named steps the client requests by file. Each runs once on the main queue.
    var steps: [String: () -> Void] = [:]
    var selectedSources: [String] = []
    var settleSecurePartStarted = false
    IMKTestEnvironment.onSelectSource = { selectedSources.append($0) }

    server.start()
    if let toggle = server.issueMenuToggle() {
      try! toggle.uuidString.write(toFile: IMKTestEnvironment.root + "/toggle", atomically: true, encoding: .utf8)
    }

    switch scenario {
    case "same-app-recycle", "same-app-recycle-switch-first", "commit-with-lost-client",
         "lost-focus-after-prepare", "manual-abc-before-commit", "selection-left":
      IMKTestEnvironment.currentSource = hans
      server.controllerDidActivate(controller, client: nil)
    case "palette-off":
      // V2.1-PAL-43: macOS has the palette on, the person's switch is off.
      PaletteRelay.testEnabled = true
      PaletteRelay.supported = { true }
    case "manual-abc-before-restore":
      IMKTestEnvironment.currentSource = "test.previous"
    case "pre-insert-xpc-same-app-recycle":
      IMKTestEnvironment.currentSource = hans
      controller.onBeforeInsert = {
        server.controllerDidDeactivate(controller)
        controller.hasActiveClient = false
        server.controllerDidActivate(recycled, client: nil)
      }
      server.controllerDidActivate(controller, client: nil)
    case "helper-xpc-bundle-match":
      IMKTestEnvironment.currentSource = hans
      controller.activeClientBundleID = "com.apple.WebKit.WebContent"
      recycled.activeClientBundleID = "example.first.helper"
      server.controllerDidActivate(controller, client: nil)
    case "async-not-found-caret":
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      controller.hasCaretGeometry = true
    case "non-editable-handoff", "no-double-insert-on-unverified-outer", "same-proxy-becomes-editable":
      IMKTestEnvironment.currentSource = hans
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      if scenario == "non-editable-handoff" {
        recycled.rangeBefore = NSRange(location: NSNotFound, length: 0)
        recycled.hasCaretGeometry = true
      }
      // WebKit can replace the outer view. Electron can instead make the same
      // proxy editable without another activateServer or input source change.
      controller.onBeforeInsert = {
        controller.onBeforeInsert = nil
        DispatchQueue.main.async {
          precondition(controller.inserted.isEmpty && recycled.inserted.isEmpty)
          if scenario == "same-proxy-becomes-editable" {
            controller.rangeBefore = NSRange(location: 0, length: 0)
          } else {
            server.controllerDidDeactivate(controller)
            controller.hasActiveClient = false
            server.controllerDidActivate(recycled, client: nil)
          }
        }
      }
      server.controllerDidActivate(controller, client: nil)
    case "zero-size-origin-rect-not-editable":
      IMKTestEnvironment.currentSource = hans
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      controller.caretRect = NSRect(x: 120, y: 80, width: 0, height: 0)
      server.controllerDidActivate(controller, client: nil)
    case "withdrawn-then-reactivated":
      IMKTestEnvironment.currentSource = hans
      server.controllerDidActivate(controller, client: nil)
      server.controllerDidDeactivate(controller)
      controller.hasActiveClient = false
    case "spotlight-overlay-rejected":
      IMKTestEnvironment.target = (101, "com.apple.Safari")
      IMKTestEnvironment.currentSource = abc
      controller.activeClientBundleID = "com.apple.Spotlight"
      recycled.activeClientBundleID = "com.apple.Spotlight"
    case "aborted-not-non-editable":
      IMKTestEnvironment.currentSource = hans
      controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
      controller.hasCaretGeometry = false
      controller.onBeforeInsert = {
        IMKTestEnvironment.target = (102, "example.second")
      }
      controller.simulateAbort = true
      server.controllerDidActivate(controller, client: nil)
    case "activation-masks-secure":
      IMKTestEnvironment.currentSource = hans
    case "panel-client":
      // Raycast or Alfred leaves another app frontmost while its field has the input method.
      IMKTestEnvironment.currentSource = hans
      controller.activeClientBundleID = "com.raycast.macos"
      server.controllerDidActivate(controller, client: nil)
      steps["front-app-activated"] = { server.testAppDidActivate(pid: 101, bundle: "example.first") }
      steps["panel-reactivated"] = { server.controllerDidActivate(controller, client: nil) }
    case "return-same-field", "return-same-field-switch-first", "return-other-field", "away-at-commit":
      IMKTestEnvironment.currentSource = hans
      recycled.activeClientBundleID = "example.second"
      server.controllerDidActivate(controller, client: nil)
      steps["leave"] = {
        IMKTestEnvironment.target = (102, "example.second")
        server.testAppDidActivate(pid: 102, bundle: "example.second")
        server.controllerDidDeactivate(controller)
        server.controllerDidActivate(recycled, client: nil)
      }
      steps["return"] = {
        IMKTestEnvironment.target = (101, "example.first")
        server.testAppDidActivate(pid: 101, bundle: "example.first")
        server.controllerDidDeactivate(recycled)
        if scenario == "return-other-field" {
          // Another field of the same app.
          recycled.activeClientBundleID = "example.first"
          server.controllerDidActivate(recycled, client: nil)
        } else {
          server.controllerDidActivate(controller, client: nil)
        }
      }
    case "return-from-abc":
      // Another keyboard was current, so the input method never saw the field.
      steps["leave"] = {
        IMKTestEnvironment.target = (102, "example.second")
        server.testAppDidActivate(pid: 102, bundle: "example.second")
      }
      steps["return"] = {
        IMKTestEnvironment.target = (101, "example.first")
        server.testAppDidActivate(pid: 101, bundle: "example.first")
      }
    case "secure-held-elsewhere":
      // Another app holds Secure Input while the target field has the input method.
      IMKTestEnvironment.secure = true
      IMKTestEnvironment.currentSource = hans
      server.controllerDidActivate(controller, client: nil)
      steps["no-client"] = {
        server.controllerDidDeactivate(controller)
        controller.hasActiveClient = false
        IMKTestEnvironment.currentSource = abc
      }
    default:
      break
    }

    IMKTestEnvironment.activate = {
      if scenario == "withdrawn-then-reactivated" {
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
        server.controllerDidActivate(controller, client: nil)
      }
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(2) }
    let check = DispatchSource.makeTimerSource(queue: .main)
    var deactivatedTriggered = false
    var recycledTriggered = false
    var dropClientTriggered = false
    var spotlightActivated = false
    var staleSpotlightTriggered = false
    var resumed = false
    var momongaOnlyUnverifiedTriggered = false
    var momongaOnlyEmptyTriggered = false
    var prepareSettleFlickerTriggered = false
    var prepareDictationFlickerTriggered = false
    var backToBackPart2Started = false
    var backToBackPart3Started = false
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
      for (name, step) in steps where FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/" + name) {
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/" + name)
        steps[name] = nil
        step()
        IMKTestEnvironment.signal(name + "-ready")
      }
      if (scenario == "same-app-recycle" || scenario == "helper-xpc-bundle-match"), !recycledTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/recycle") {
        recycledTriggered = true
        server.controllerDidDeactivate(controller)
        server.controllerDidActivate(recycled, client: nil)
        IMKTestEnvironment.signal("recycled")
      }
      if scenario == "commit-with-lost-client", !dropClientTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/drop-client") {
        dropClientTriggered = true
        controller.hasActiveClient = false
        IMKTestEnvironment.signal("client-dropped")
      }
      if scenario == "commit-with-lost-client", dropClientTriggered, !recycledTriggered,
         server.isTransitioningInputSource {
        recycledTriggered = true
        server.controllerDidActivate(recycled, client: nil)
      }
      if scenario == "lost-focus-after-prepare", !deactivatedTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/deactivate") {
        deactivatedTriggered = true
        server.controllerDidDeactivate(controller)
        controller.hasActiveClient = false
        IMKTestEnvironment.signal("deactivated")
      }
      if FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/manual-abc") {
        try! FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/manual-abc")
        // An external source switch can arrive without an IMK deactivation.
        precondition(server.hasActiveSession && IMKTestEnvironment.currentSource == hans)
        IMKTestEnvironment.currentSource = abc
        IMKTestEnvironment.signal("manual-abc-ready")
      }
      if scenario == "spotlight-overlay-rejected", !spotlightActivated,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/activate-spotlight") {
        spotlightActivated = true
        IMKTestEnvironment.currentSource = hans
        server.controllerDidActivate(recycled, client: nil)
        IMKTestEnvironment.signal("spotlight-active")
      }
      if scenario == "spotlight-overlay-rejected", !staleSpotlightTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/stale-spotlight-abc") {
        staleSpotlightTriggered = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/stale-spotlight-abc")
        // External switcher moves away from Momonga without calling deactivateServer on Spotlight controller.
        IMKTestEnvironment.currentSource = abc
        IMKTestEnvironment.signal("stale-spotlight-abc-ready")
      }
      if scenario == "withdrawn-then-reactivated", !resumed,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/resume-editor") {
        resumed = true
        controller.hasActiveClient = true
        server.controllerDidActivate(controller, client: nil)
        IMKTestEnvironment.signal("editor-returned")
      }
      if scenario == "non-editable-handoff", !momongaOnlyUnverifiedTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/momonga-only-unverified") {
        momongaOnlyUnverifiedTriggered = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/momonga-only-unverified")
        IMKTestEnvironment.enabledMomongaSources = [hans]
        IMKTestEnvironment.currentSource = hans
        IMKTestEnvironment.activate = {}
        recycled.activeClientBundleID = "example.first"
        recycled.rangeBefore = NSRange(location: NSNotFound, length: 0)
        recycled.hasCaretGeometry = false
        server.controllerDidActivate(recycled, client: nil)
        IMKTestEnvironment.signal("momonga-only-ready")
      }
      if scenario == "non-editable-handoff", !momongaOnlyEmptyTriggered,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/momonga-only-empty") {
        momongaOnlyEmptyTriggered = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/momonga-only-empty")
        recycled.activeClientBundleID = ""
        recycled.rangeBefore = NSRange(location: 0, length: 0)
        server.controllerDidActivate(recycled, client: nil)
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
          IMKTestEnvironment.currentSource = abc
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
          if IMKTestEnvironment.currentSource == abc {
            prepareDictationFlickerTriggered = true
            try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/prepare-dictation-flicker")
            IMKTestEnvironment.currentSource = hans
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
      if scenario == "activation-masks-secure", !settleSecurePartStarted,
         server.isTransitioningInputSource, !IMKTestEnvironment.secure {
        IMKTestEnvironment.secure = true
        server.controllerDidActivate(controller, client: nil)
      }
      if scenario == "activation-masks-secure", !settleSecurePartStarted,
         FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/settle-masks-secure") {
        settleSecurePartStarted = true
        try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/settle-masks-secure")
        IMKTestEnvironment.secure = false
        IMKTestEnvironment.currentSource = abc
        server.controllerDidDeactivate(controller)
        controller.hasActiveClient = true
        controller.rangeBefore = NSRange(location: NSNotFound, length: 0)
        controller.onBeforeInsert = {
          DispatchQueue.main.async {
            IMKTestEnvironment.secure = true
          }
        }
        IMKTestEnvironment.signal("settle-masks-secure-ready")
      }
      if scenario == "back-to-back-restore" {
        if !backToBackPart2Started,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/part1-verify-abc") {
          if IMKTestEnvironment.currentSource == abc {
            backToBackPart2Started = true
            try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/part1-verify-abc")
            precondition(selectedSources == [hans, abc],
                         "expected one switch and restore for both sessions, got \(selectedSources)")
            IMKTestEnvironment.currentSource = hans
            controller.hasActiveClient = true
            server.controllerDidActivate(controller, client: nil)
            IMKTestEnvironment.signal("part2-hant-ready")
          }
        }
        if !backToBackPart3Started,
           FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/part3-inherit") {
          if IMKTestEnvironment.currentSource == hant {
            backToBackPart3Started = true
            try? FileManager.default.removeItem(atPath: IMKTestEnvironment.root + "/part3-inherit")
            precondition(selectedSources == [hans, abc, hant])
            server.controllerDidDeactivate(controller)
            IMKTestEnvironment.currentSource = hans
            controller.hasActiveClient = true
            server.controllerDidActivate(controller, client: nil)
            IMKTestEnvironment.signal("part3-ready")
          }
        }
      }

      guard FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/done") else { return }
      if ["normal", "async-not-found-caret", "palette-off"].contains(scenario), IMKTestEnvironment.currentSource != abc { return }
      precondition(controller.preview.isEmpty || scenario == "same-app-recycle-switch-first")
      precondition(recycled.preview.isEmpty)
      server.stop()
      // Check the entire history. Merely ending on the right source can hide
      // one or more unwanted trips through ABC while recovering lost focus.
      let expectedSources: [String]
      switch scenario {
      case "normal", "async-not-found-caret", "same-app-recycle-switch-first",
           "activation-masks-secure", "different-app", "new-process", "secure", "reentrant", "cancel", "palette-off":
        expectedSources = [hans, abc]
      case "spotlight-overlay-rejected": expectedSources = [hans, abc, hans, abc]
      case "back-to-back-restore": expectedSources = [hans, abc, hant]
      case "manual-abc-before-restore": expectedSources = [hans]
      default: expectedSources = []
      }
      precondition(selectedSources == expectedSources, "\(scenario) unexpected source changes: \(selectedSources)")
      if scenario.hasPrefix("manual-abc-") || scenario == "back-to-back-restore" {
        precondition(IMKTestEnvironment.currentSource == abc, "overwrote manual ABC in \(scenario)")
      }
      switch scenario {
      case "same-app-recycle", "pre-insert-xpc-same-app-recycle":
        precondition(controller.inserted.isEmpty && recycled.inserted == ["final"],
                     "expected recycled insert, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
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
      case "non-editable-handoff":
        precondition(
          controller.inserted.isEmpty && recycled.inserted == ["final", "momonga-only-empty"],
          "unexpected handoff inserts, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)"
        )
      case "commit-with-lost-client", "no-double-insert-on-unverified-outer":
        precondition(controller.inserted.isEmpty && recycled.inserted == ["final"],
                     "expected one insert into replacement, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
      case "helper-xpc-bundle-match":
        precondition(controller.inserted == ["first"] && recycled.inserted == ["second"],
                     "expected WebKit + helper inserts, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
      case "zero-size-origin-rect-not-editable":
        precondition(controller.inserted.isEmpty && recycled.inserted.isEmpty,
                     "no editable field, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
      case "spotlight-overlay-rejected":
        precondition(controller.inserted.isEmpty && recycled.inserted == ["spotlight-ok"],
                     "expected Spotlight rejected cross-app and when non-Momonga, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
      case "back-to-back-restore":
        precondition(controller.inserted == ["first", "second", "hant-preserved", "handoff"],
                     "unexpected back-to-back inserts: \(controller.inserted)")
      case "normal", "async-not-found-caret", "withdrawn-then-reactivated", "same-proxy-becomes-editable",
           "return-same-field", "return-same-field-switch-first", "secure-held-elsewhere", "palette-off":
        precondition(controller.inserted == ["final"] && recycled.inserted.isEmpty, "expected one insert for \(scenario)")
        // The ordinary path borrowed 小飞鼠 and went back; the palette was never selected.
        precondition(scenario != "palette-off" || PaletteRelay.testSelections.isEmpty,
                     "Used the palette although the switch is off: \(PaletteRelay.testSelections)")
      case "panel-client":
        precondition(controller.inserted == ["panel", "panel-again"] && recycled.inserted.isEmpty,
                     "expected two panel inserts, got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
      default:
        precondition(controller.inserted.isEmpty && recycled.inserted.isEmpty,
                     "expected zero inserts for \(scenario), got ctrl=\(controller.inserted) recycled=\(recycled.inserted)")
        precondition(scenario != "return-from-abc" || selectedSources.isEmpty,
                     "switched input sources for a field it cannot write: \(selectedSources)")
      }
      for fd in p1PeerFDs { close(fd) }
      exit(0)
    }
    check.resume()
    withExtendedLifetime(check) { dispatchMain() }
  }

  // V2-L1-2: the companion's list of learned words through the bridge: listed and deleted, a
  // list too large for one frame keeps the most used words, an input method too slow to answer
  // and a peer without the companion's signature get nothing.
  static func learnedEntries(_ count: Int) -> [LearnedEntry] {
    (0..<count).map { LearnedEntry(text: "词\($0)", shown: "词\($0)", code: "ci \($0)", commits: 2, weight: -Double($0)) }
  }

  private static func runLearnedServer(_ scenario: String) -> Never {
    let server = SquirrelDictationBridge()
    var forgotten: [LearnedEntry]?
    server.learnedWords = { request, reply in
      precondition(scenario != "learned-untrusted", "A peer without the companion's signature was answered")
      switch (scenario, request.operation) {
      case ("learned-words", .learnedWords): reply(.listing(learnedEntries(3)))
      case ("learned-words", .forgetLearned):
        forgotten = request.learned
        reply(IMKReply())
      case ("learned-large", .learnedWords):
        // V2-REV-4: a list many times the frame (here ~48 MB) is cut to what fits, without a trap.
        let long = String(repeating: "词", count: 40_000)
        let huge = (0..<200).map { LearnedEntry(text: long, shown: long, code: "ci \($0)", commits: 2, weight: 0) }
        precondition(IMKReply.listing(huge).learned?.isEmpty == true)
        reply(.listing(learnedEntries(40_000)))
      case ("learned-slow", .learnedWords):
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { reply(.listing(learnedEntries(3))) }
      default: fatalError("Unexpected \(request.operation) in \(scenario)")
      }
    }
    server.start()
    DispatchQueue.main.asyncAfter(deadline: .now() + 12) { exit(2) }
    let check = DispatchSource.makeTimerSource(queue: .main)
    check.schedule(deadline: .now(), repeating: .milliseconds(10))
    check.setEventHandler {
      guard FileManager.default.fileExists(atPath: IMKTestEnvironment.root + "/done") else { return }
      if scenario == "learned-words" { precondition(forgotten == Array(learnedEntries(3).prefix(1)), "forgot \(String(describing: forgotten))") }
      exit(0)
    }
    check.resume()
    withExtendedLifetime(check) { dispatchMain() }
  }

  private static func runLearnedClient(_ scenario: String) throws {
    let list = IMKRequest(operation: .learnedWords, session: UUID())
    switch scenario {
    case "learned-words":
      let reply = try IMKSocket().exchange(list)
      precondition(reply.ok && reply.learned == learnedEntries(3), "listed \(reply)")
      var forget = IMKRequest(operation: .forgetLearned, session: UUID())
      forget.learned = Array(learnedEntries(3).prefix(1))
      let forgot = try IMKSocket().exchange(forget)
      precondition(forgot.ok, "forget: \(forgot)")
    case "learned-large":
      let reply = try IMKSocket().exchange(list)
      let kept = reply.learned ?? []
      precondition(reply.ok && kept.count > 1000 && kept.count < 40_000, "kept \(kept.count)")
      precondition(kept == Array(learnedEntries(kept.count)), "kept other words than the most used")
    case "learned-slow":
      do {
        _ = try IMKSocket().exchange(list)
        fatalError("An answer after the deadline arrived")
      } catch IMKSocket.Failure.readTimeout {}
    case "learned-untrusted":
      precondition((try? IMKSocket().exchange(list)) == nil)
    default: fatalError("Unknown scenario \(scenario)")
    }
  }

  private static func step(_ name: String) {
    IMKTestEnvironment.signal(name)
    IMKTestEnvironment.consume(name + "-ready")
  }

  private static func runDelivery(_ scenario: String) throws {
    func prepare(_ id: UUID, switchNow: Bool = false, started: TimeInterval? = nil) throws -> IMKReply {
      try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: "example.first",
                                          switchNow: switchNow, recordingStarted: started))
    }
    func commit(_ id: UUID, _ text: String) throws -> IMKReply {
      try IMKSocket().exchange(IMKRequest(operation: .commit, session: id, text: text))
    }
    let id = UUID()
    switch scenario {
    case "panel-client":
      // The panel had the input method before recording started.
      let first = try prepare(id, started: ProcessInfo.processInfo.systemUptime)
      precondition(first.ok, "panel prepare: \(first)")
      let inserted = try commit(id, "panel")
      precondition(inserted.ok && inserted.reason == "inserted", "panel: \(inserted)")
      // A client that predates the frontmost app's activation is stale: never bound. The dictation
      // waits for its own field (V2.1-PAL-47) and, with none held, fails without writing.
      step("front-app-activated")
      let staleID = UUID()
      let stale = try prepare(staleID, started: ProcessInfo.processInfo.systemUptime)
      precondition(stale.ok, "stale panel: \(stale)")
      let staleCommit = try commit(staleID, "stale")
      precondition(!staleCommit.ok && staleCommit.reason == "focus_changed", "stale panel: \(staleCommit)")
      step("panel-reactivated")
      let next = UUID()
      let again = try prepare(next, started: ProcessInfo.processInfo.systemUptime)
      precondition(again.ok, "panel prepare again: \(again)")
      let second = try commit(next, "panel-again")
      precondition(second.ok && second.reason == "inserted", "panel again: \(second)")
    case "return-same-field", "return-same-field-switch-first", "return-other-field", "away-at-commit",
         "return-from-abc":
      let prepared = try prepare(id, switchNow: scenario.hasSuffix("switch-first"))
      precondition(prepared.ok, "prepare: \(prepared)")
      step("leave")
      if scenario != "away-at-commit" { step("return") }
      let reply = try commit(id, "final")
      if scenario.hasPrefix("return-same-field") {
        precondition(reply.ok && reply.reason == "inserted", "\(scenario): \(reply)")
      } else {
        precondition(!reply.ok && reply.reason == "focus_changed" && reply.reasonDetail?.isEmpty == false,
                     "\(scenario): \(reply)")
      }
    case "secure-held-elsewhere":
      let prepared = try prepare(id)
      precondition(prepared.ok, "prepare while another app holds Secure Input: \(prepared)")
      // Secure Input held by another app hides nothing; without a served client it would block.
      precondition(prepared.context == "前面的字", "context while another app holds Secure Input: \(prepared)")
      let reply = try commit(id, "final")
      precondition(reply.ok && reply.reason == "inserted", "commit while another app holds Secure Input: \(reply)")
      // Without a client served by the input method, the system flag decides.
      step("no-client")
      let blocked = try prepare(UUID())
      precondition(!blocked.ok && blocked.reason == "secure_input" && blocked.reasonDetail == "secure_input_os",
                   "no client: \(blocked)")
    default:
      fatalError("Unknown delivery scenario \(scenario)")
    }
  }

  private static func runClient(scenario: String) {
    do {
      func selectABCManually() {
        IMKTestEnvironment.signal("manual-abc")
        IMKTestEnvironment.consume("manual-abc-ready")
      }
      if scenario.hasPrefix("learned-") { return try runLearnedClient(scenario) }
      if scenario == "socket-wait-over-3s" {
        let reply = try IMKSocket().exchange(IMKRequest(operation: .commit, session: UUID(), text: "slow"))
        precondition(reply.ok && reply.reason == "waited_over_3s", "unexpected reply: \(reply)")
        return
      }

      if scenario == "back-to-back-restore" {
        let id1 = UUID()
        let prep1 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id1, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep1.ok && prep1.previousInputSource == abc, "prep1=\(prep1)")
        let commit1 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id1, text: "first"))
        precondition(commit1.ok && commit1.reason == "inserted", "commit1=\(commit1)")

        // Trigger Dictation #2 immediately within the 60ms post-commit restore window.
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep2.ok && prep2.previousInputSource == abc,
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
          fallbackPreviousSource: hant
        ))
        precondition(prep3.ok && prep3.previousInputSource == hant,
                     "expected Hant fallback preserved, got \(prep3)")
        let commit3 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id3, text: "hant-preserved"))
        precondition(commit3.ok && commit3.reason == "inserted", "commit3=\(commit3)")

        // The next session inherits Hant. A later user selection of ABC wins.
        IMKTestEnvironment.signal("part3-inherit")
        IMKTestEnvironment.consume("part3-ready")
        let id4 = UUID()
        let prep4 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id4, pid: 101,
                                                        bundle: "example.first", switchNow: false,
                                                        fallbackPreviousSource: hant))
        precondition(prep4.ok && prep4.previousInputSource == hant, "prep4=\(prep4)")
        let commit4 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id4, text: "handoff"))
        precondition(commit4.ok && commit4.reason == "inserted", "commit4=\(commit4)")

        // Trigger Session B immediately within the 60ms post-commit restore window and restore cleanly.
        let id5 = UUID()
        let prep5 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id5, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep5.ok && prep5.previousInputSource == hant, "prep5=\(prep5)")
        selectABCManually()
        let restore5 = try IMKSocket().exchange(IMKRequest(operation: .restore, session: id5))
        precondition(restore5.ok, "restore5=\(restore5)")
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

      if ["panel-client", "return-same-field", "return-same-field-switch-first", "return-other-field",
          "away-at-commit", "return-from-abc", "secure-held-elsewhere"].contains(scenario) {
        try runDelivery(scenario)
        return
      }

      if scenario == "spotlight-overlay-rejected" {
        // Reject the stale Spotlight client when Safari owns the input field.
        let id1 = UUID()
        let prep1 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id1, pid: 101,
                                                        bundle: "com.apple.Safari", switchNow: false))
        precondition(prep1.ok, "spotlight part1 prepare failed: \(prep1)")
        let commit1 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id1, text: "blocked"))
        precondition(!commit1.ok && commit1.reason == "focus_changed",
                     "an unexpected panel must not allow automatic retry, got \(commit1)")

        // Even an active panel cannot claim a recording without a start timestamp. The dictation
        // waits for Safari's field instead (V2.1-PAL-47) and, with none held, fails: no write.
        IMKTestEnvironment.signal("activate-spotlight")
        IMKTestEnvironment.waitFor("spotlight-active")
        let oldID = UUID()
        let old = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: oldID, pid: 101,
                                                     bundle: "com.apple.Safari"))
        precondition(old.ok, "\(old)")
        let oldCommit = try IMKSocket().exchange(IMKRequest(operation: .commit, session: oldID, text: "blocked"))
        precondition(!oldCommit.ok && oldCommit.reason == "focus_changed", "\(oldCommit)")
        // Keep the Spotlight client if it was active when recording began.
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "com.apple.Safari", switchNow: false,
                                                        recordingStarted: ProcessInfo.processInfo.systemUptime))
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
        precondition(!commit3.ok && commit3.reason == "focus_changed",
                     "expected stale Spotlight ignored when current source is non-Momonga, got \(commit3)")
        return
      }

      let id = UUID()
      let switchNow = (
        scenario == "normal"
          || scenario == "same-app-recycle-switch-first"
          || scenario == "commit-with-lost-client"
          || scenario == "lost-focus-after-prepare"
          || scenario.hasPrefix("manual-abc-")
      )
      var prep = IMKRequest(operation: .prepare, session: id, pid: 101,
                            bundle: "example.first", switchNow: switchNow)
      if scenario == "palette-off" { prep.usePalette = false }
      if scenario == "untrusted" {
        let response = try? IMKSocket().exchange(prep)
        precondition(response == nil)
        return
      }
      let result = try IMKSocket().exchange(prep)
      precondition(result.ok, "prepare failed for \(scenario): \(result)")
      // The field's text before the cursor comes with the prepare reply.
      precondition(scenario != "normal" || result.boundedContext == "前面的字", "context: \(result)")
      // So do the corrections made after earlier dictations, once.
      precondition(scenario != "normal" || result.boundedCorrections.map(\.typed) == ["候"], "corrections: \(result)")
      if scenario.hasPrefix("manual-abc-") {
        selectABCManually()
        if scenario == "manual-abc-before-restore" {
          precondition(result.previousInputSource == "test.previous")
          let restored = try IMKSocket().exchange(IMKRequest(operation: .restore, session: id))
          precondition(restored.ok)
          return
        }
      }
      if scenario == "selection-left" {
        // The field could not confirm that Esc put the selected text back (V2.1-PAL-28).
        let restored = try IMKSocket().exchange(IMKRequest(operation: .restore, session: id))
        precondition(!restored.ok && restored.reason == "draft_left" && restored.reasonDetail == "selection_left", "\(restored)")
        let again = try IMKSocket().exchange(IMKRequest(operation: .restore, session: id))
        precondition(again.reasonDetail != "selection_left", "asked twice: \(again)")
        return
      }
      if scenario == "lost-focus-after-prepare" {
        IMKTestEnvironment.signal("deactivate")
        IMKTestEnvironment.consume("deactivated")
      }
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
        var sent = false
        let oversizedResponse = try? IMKSocket().exchange(oversized) { sent = true }
        precondition(oversizedResponse == nil && !sent)
        let obsolete = try IMKSocket().exchange(IMKRequest(operation: .restore, session: UUID()))
        precondition(!obsolete.ok && obsolete.reasonDetail == "session_mismatch")
        let preview = try IMKSocket().exchange(IMKRequest(operation: .preview, session: id, text: "draft"))
        precondition(preview.ok)
      }
      if scenario == "same-app-recycle" {
        IMKTestEnvironment.signal("recycle")
        IMKTestEnvironment.waitFor("recycled")
      }
      if scenario == "commit-with-lost-client" {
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
        var sent = false
        let response = try? socket.exchange(commit) { sent = true }
        precondition(response == nil && sent)
        withExtendedLifetime(socket) { IMKTestEnvironment.waitFor("activated") }
        precondition(commit.valid, "Cancellation must be exercised before the request expires")
        return
      }
      let reply = try IMKSocket().exchange(commit)
      let expected: String
      switch scenario {
      case "normal", "same-app-recycle", "same-app-recycle-switch-first",
           "async-not-found-caret", "non-editable-handoff", "same-proxy-becomes-editable",
           "commit-with-lost-client", "pre-insert-xpc-same-app-recycle",
           "no-double-insert-on-unverified-outer", "palette-off":
        expected = "inserted"
      case "withdrawn-then-reactivated":
        expected = "no_client"
      case "zero-size-origin-rect-not-editable":
        expected = "non_editable"
      case "secure", "reentrant", "activation-masks-secure":
        expected = "secure_input"
      default:
        expected = "focus_changed"
      }
      precondition(reply.reason == expected && reply.ok == (expected == "inserted"),
                   "unexpected response for \(scenario): \(reply), expected \(expected)")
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
      if scenario == "activation-masks-secure" {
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
      if scenario == "non-editable-handoff" {
        // Even if this is the only source, no evidence of editability means no insert.
        IMKTestEnvironment.signal("momonga-only-unverified")
        IMKTestEnvironment.consume("momonga-only-ready")
        let id2 = UUID()
        let prep2 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id2, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep2.ok, "momonga-only unverified prepare failed: \(prep2)")
        let commit2 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id2, text: "momonga-only-unverified"))
        precondition(!commit2.ok && commit2.reason == "non_editable",
                     "unexpected unverified commit: \(commit2)")

        // A new activation may temporarily have no bundle ID.
        let id3 = UUID()
        let prep3 = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: id3, pid: 101,
                                                        bundle: "example.first", switchNow: false))
        precondition(prep3.ok, "momonga-only empty-bundle prepare failed: \(prep3)")
        IMKTestEnvironment.signal("momonga-only-empty")
        IMKTestEnvironment.consume("momonga-only-empty-ready")
        let commit3 = try IMKSocket().exchange(IMKRequest(operation: .commit, session: id3, text: "momonga-only-empty"))
        precondition(commit3.ok && commit3.reason == "inserted",
                     "expected Momonga-only empty-bundle commit to insert, got \(commit3)")
      }
      if scenario == "withdrawn-then-reactivated" {
        IMKTestEnvironment.signal("resume-editor")
        IMKTestEnvironment.consume("editor-returned")
        let next = UUID()
        let prep = try IMKSocket().exchange(IMKRequest(operation: .prepare, session: next, pid: 101,
                                                       bundle: "example.first", switchNow: false))
        precondition(prep.ok)
        let resumed = try IMKSocket().exchange(IMKRequest(operation: .commit, session: next, text: "final"))
        precondition(resumed.ok && resumed.reason == "inserted")
      }
    } catch {
      fputs("Test exchange failed: \(error)\n", stderr)
      exit(1)
    }
  }
}
