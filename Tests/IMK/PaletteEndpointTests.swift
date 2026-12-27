import Foundation

// Run with three distinct local signatures. Keep both listeners alive so a
// wrong route cannot pass simply because the other endpoint was offline.
enum PaletteEndpointTests {
  private static let source = "test.keyboard"
  private static let abc = "com.apple.keylayout.ABC"
  private static let hans = "app.momonga.inputmethod.Momonga.Hans"
  private static let target = (pid_t(101), "com.apple.Safari")
  private static let allowed: [IMKRequest.Operation] = [.prepare, .preview, .refreshPreview, .commit, .restore]

  private static func assertRejected(_ request: IMKRequest, by endpoint: IMKEndpoint) throws {
    do {
      _ = try IMKSocket().exchange(request, endpoint: endpoint)
      fatalError("Accepted a request from the wrong client role")
    } catch IMKSocket.Failure.peerClosed, IMKSocket.Failure.peerAuth {}
  }

  static func run(_ role: String) throws {
    let probe = IMKRequest(operation: .prepare, session: UUID(), paletteSource: source)
    switch role {
    case "risk-keyboard", "risk-palette", "risk-studio":
      try runRisk(role, scenario: CommandLine.arguments[4])
    case "cold-keyboard":
      let socket = try IMKSocket()
      let request = IMKRequest(operation: .prepare, session: UUID(), pid: target.0, bundle: target.1, paletteSource: abc)
      IMKTestEnvironment.signal("cold-prepare")
      let result = try socket.exchange(request, endpoint: .palette)
      precondition(result.ok && result.previousInputSource == abc)
      IMKTestEnvironment.signal("cold-replied")
    case "cold-palette":
      let started = ProcessInfo.processInfo.systemUptime
      let listener = try IMKSocket.listenForRequests(endpoint: .palette) { req, _, reply in
        precondition(started - req.issued >= 0.85 && req.valid)
        precondition(req.operation == .prepare && req.paletteSource == abc)
        reply(IMKReply(previousInputSource: abc))
      }
      DispatchQueue.global().async {
        IMKTestEnvironment.waitFor("cold-replied")
        listener.cancel()
        print("IMK: first prepare reached the signed palette after a 0.85 s cold launch")
        exit(0)
      }
      dispatchMain()
    case "offline":
      IMKTestEnvironment.waitFor("keyboard-ready")
      do {
        _ = try IMKSocket().exchange(probe, endpoint: .palette, timeout: 0.08) {
          fatalError("An offline palette request was sent to the keyboard")
        }
        fatalError("Connected to an offline palette")
      } catch IMKSocket.Failure.connect(ENOENT) {}
    case "studio":
      IMKTestEnvironment.waitFor("keyboard-ready")
      IMKTestEnvironment.waitFor("palette-ready")
      try assertRejected(probe, by: .palette)
      for operation in allowed {
        let request = IMKRequest(operation: operation, session: probe.session)
        let reply = try IMKSocket().exchange(request)
        precondition(reply.ok && reply.reason == operation.rawValue && reply.previousInputSource == source)
      }
      for operation in [IMKRequest.Operation.canInterrupt, .learnedWords, .claimMenuToggle] {
        let result = try IMKSocket().exchange(IMKRequest(operation: operation, session: probe.session))
        precondition(!result.ok && result.reason == "rejected")
      }
    case "keyboard", "palette":
      let endpoint: IMKEndpoint = role == "keyboard" ? .ime : .palette
      let cache = URL(fileURLWithPath: IMKTestEnvironment.root)
      let lock = endpoint.acquireInstanceLock(in: cache, temporary: cache)
      guard case .acquired = lock, case .alreadyLocked = endpoint.acquireInstanceLock(in: cache, temporary: cache)
        else { fatalError("Instance locks collided or allowed a duplicate") }
      let listener = try IMKSocket.listenForRequests(endpoint: endpoint) { request, _, reply in
        if endpoint == .palette {
          precondition(allowed.contains(request.operation) && request.paletteSource == source)
          reply(IMKReply(reason: request.operation.rawValue, previousInputSource: source))
        } else {
          precondition(request.paletteSource == nil)
          var forwarded = request
          forwarded.paletteSource = source
          do {
            let response = try IMKSocket().exchange(forwarded, endpoint: .palette) {
              precondition(allowed.contains(request.operation))
            }
            reply(response)
          } catch IMKSocket.Failure.peerAuth {
            reply(.failure("rejected"))
          } catch {
            fatalError("Unexpected transport error: \(error)")
          }
        }
      }
      if endpoint == .palette {
        try assertRejected(probe, by: .ime)
      }
      IMKTestEnvironment.signal(role + "-ready")
      DispatchQueue.global().async {
        IMKTestEnvironment.waitFor("endpoints-done")
        listener.cancel()
        lock.release()
        exit(0)
      }
      dispatchMain()
    case "palette-wrong-server":
      // Even an authentic IME at the palette address cannot receive a frame.
      let listener = try IMKSocket.listenForRequests(endpoint: .palette) { _, _, _ in
        fatalError("A peer with the wrong signing identity received the request")
      }
      defer { listener.cancel() }
      do {
        _ = try IMKSocket().exchange(probe, endpoint: .palette) { fatalError("Sent before authenticating") }
        fatalError("Accepted the wrong server role")
      } catch IMKSocket.Failure.peerAuth {}
      print("IMK: separate keyboard and palette listeners, roles, operations and locks passed")
    default: fatalError("Unknown transport role")
    }
  }

  // A WebKit editor with an insertion point at the end of its draft.
  private final class RelayEditor: PaletteEditor {
    let bundle = "com.apple.WebKit.WebContent"
    var writes: [String] = []
    var draft = ""
    /// Another input source composing: the field no longer reads our mark back (V2.1-PAL-34).
    var refuses = false
    var selection: NSRange { NSRange(location: (writes.joined() + draft).utf16.count, length: 0) }
    var mark: NSRange {
      NSRange(location: draft.isEmpty ? NSNotFound : writes.joined().utf16.count, length: draft.utf16.count)
    }
    func matches(_ text: String, at range: NSRange) -> Bool {
      let document = (writes.joined() + draft) as NSString
      return !refuses && NSMaxRange(range) <= document.length && document.substring(with: range) == text
    }
    func text(at range: NSRange) -> String? { nil }
    func preview(_ text: String, replacing range: NSRange?) { draft = text }
    func insert(_ text: String, replacing range: NSRange?) { draft = ""; writes.append(text) }
  }

  // A new process for each loss sequence keeps the old editor and any
  // asynchronous cleanup separate from the next recording.
  private static func runRisk(_ role: String, scenario: String) throws {
    let cancellation = ["cancelled", "restored", "disconnected"].contains(scenario)
    func signal(_ event: String) { IMKTestEnvironment.signal(scenario + "-" + event) }
    func wait(_ event: String) { IMKTestEnvironment.waitFor(scenario + "-" + event) }
    let finish: () -> Void
    switch role {
    case "risk-keyboard":
      PaletteRelay.testEnabled = true
      PaletteRelay.supported = { true }
      IMKTestEnvironment.target = target
      IMKTestEnvironment.onSelectSource = { _ in fatalError("Switched keyboards after losing the editor") }
      let bridge = SquirrelDictationBridge()
      bridge.maintenanceBlocked = {
        switch scenario {
        case "source": IMKTestEnvironment.currentSource = hans
        case "secure", "takenback-secure": IMKTestEnvironment.secure = true
        case "app", "retired", "untouched", "cleared", "takenback-app": IMKTestEnvironment.target = (102, "example.other")
        default: break
        }
        return false
      }
      bridge.start()
      finish = {
        precondition(!bridge.hasActiveSession && !PaletteRelay.testSelected)
        bridge.stop()
      }
    case "risk-palette":
      let editor = RelayEditor()
      let session = PaletteSession()
      session.secureInput = { scenario == "takenback-secure" }  // secure input came on in the keyboard process
      session.activate(editor)
      let listener = try IMKSocket.listenForRequests(endpoint: .palette) { req, peer, reply in
        if req.operation == .commit && scenario != "other-input" {
          if scenario == "panel" {
            // A replacement panel has no memory of its predecessor's draft.
            reply(.failure("focus_changed", detail: "palette_session"))
            return
          }
          precondition(cancellation, "A commit reached the wrong editor")
          signal("paused")
          wait("resume")
          if scenario == "disconnected" {
            let limit = ProcessInfo.processInfo.systemUptime + 1
            while peer.connected && ProcessInfo.processInfo.systemUptime < limit { usleep(1_000) }
          }
        }
        if scenario == "other-input" && req.operation == .preview && req.text == "草稿续" { editor.refuses = true }
        if req.operation == .restore && scenario.hasPrefix("takenback") {
          // V2.1-PAL-18: macOS deactivates the palette in the first field before the restore
          // arrives, so the binding is already gone; the palette's own routing must still answer.
          session.deactivate(editor)
        }
        session.dispatch(req, secure: false, current: { _, _ in peer.connected ? nil : PaletteFailure(reason: "cancelled") }) { response in
          reply(response)
          if req.operation == .commit { signal("handled") }
        }
      }
      finish = {
        precondition(editor.writes.isEmpty, "The cancelled second hop still inserted text")
        if scenario.hasPrefix("takenback") || scenario == "other-input" { precondition(editor.draft.isEmpty, "Live text left in the field") }
        listener.cancel()
      }
    case "risk-studio":
      wait("risk-keyboard")
      wait("risk-palette")
      let id = UUID()
      func send(_ op: IMKRequest.Operation, _ text: String = "") -> IMKReply {
        try! IMKSocket().exchange(IMKRequest(operation: op, session: id, pid: target.0,
                                            bundle: target.1, switchNow: true, text: text))
      }
      precondition(send(.prepare).ok)
      if cancellation {
        let first = try IMKSocket()
        DispatchQueue.global().async {
          _ = try? first.exchange(IMKRequest(operation: .commit, session: id, text: "已取消"))
          signal("returned")
        }
        wait("paused")
        if scenario != "restored" { first.cancel() }
        if scenario != "disconnected" { _ = send(.restore) }
        signal("resume")
        wait("handled")
        wait("returned")
      } else if scenario.hasPrefix("takenback") {
        // V2.1-PAL-12: focus left the app or secure input came on after live text. The restore
        // still reaches the palette, which takes its own mark back and says so. V2.1-PAL-31: under
        // secure input the removal is issued but not confirmed: draft_left.
        precondition(send(.preview, "草稿").ok)
        _ = send(.canInterrupt)
        let restored = send(.restore)
        if scenario == "takenback-secure" {
          precondition(!restored.ok && restored.reason == "draft_left", "\(scenario): \(restored)")
        } else {
          precondition(restored.ok && restored.reason == "draft_cleared", "\(scenario): \(restored)")
        }
      } else if scenario == "other-input" {
        // V2.1-PAL-34: the palette confirmed it removed its live text after other input. The relay
        // trusts that over its own receipt, so the commit is not "can't confirm".
        precondition(send(.preview, "草稿").ok)
        let late = send(.preview, "草稿续")
        precondition(!late.ok && late.reasonDetail == "palette_other_input", "\(scenario): \(late)")
        let result = send(.commit, "草稿结束")
        precondition(!result.ok && result.reason == "focus_changed" && result.reasonDetail == "palette_other_input",
                     "\(scenario): \(result)")
      } else {
        if scenario != "untouched" { precondition(send(.preview, "草稿").ok) }
        if scenario == "cleared" { precondition(send(.preview, "").ok) }
        precondition(send(.canInterrupt).reason == "input_busy")
        if scenario == "retired" {
          // Focus loss during a later partial retires the live relay before commit.
          precondition(!send(.preview, "草稿续").ok)
          precondition(send(.canInterrupt).ok)
        }
        let result = send(.commit, "草稿结束")
        let expected = scenario == "secure" ? "secure_input" :
          (["untouched", "cleared"].contains(scenario) ? "focus_changed" : "insert_unconfirmed")
        precondition(!result.ok && result.reason == expected,
                     "\(scenario) expected \(expected), received \(result.reason)")
      }
      return
    default: fatalError("Unknown loss fixture")
    }
    signal(role)
    DispatchQueue.global().async {
      wait("done")
      DispatchQueue.main.async { finish(); exit(0) }
    }
    dispatchMain()
  }

  // Exercise the production bridge, relay and palette session over both
  // signed socket hops, with simulated keyboard and editor callbacks.
  static func runRelay(_ role: String) throws {
    let finish: () -> Void
    switch role {
    case "studio":
      IMKTestEnvironment.waitFor("relay-keyboard")
      IMKTestEnvironment.waitFor("relay-palette")
      exerciseRelay()
      return
    case "keyboard":
      precondition(!PaletteRelay.testEnabled && !PaletteRelay.testSelected && PaletteRelay.testSelections.isEmpty)
      // V2.1-PAL-39: below macOS 27.2 the palette is never opened, also when macOS lists it on, so
      // the dictation takes the ordinary path checked below while it is off.
      PaletteRelay.testEnabled = true
      PaletteRelay.supported = { false }
      precondition(PaletteRelay.open(for: abc) == nil && !PaletteRelay.testSelected && PaletteRelay.testSelections.isEmpty)
      PaletteRelay.supported = { true }
      PaletteRelay.testEnabled = false
      IMKTestEnvironment.currentSource = abc
      IMKTestEnvironment.target = target
      IMKTestEnvironment.onSelectSource = { _ in fatalError("Relay switched keyboards") }
      IMKTestEnvironment.activate = { fatalError("Relay fell back to the IME controller") }
      let bridge = SquirrelDictationBridge()
      // A panel left open after losing activation can retain the preceding
      // draft and block the next recording. Probe the owner after each reply.
      var controls = [abc, hans]
      bridge.maintenanceBlocked = { [weak bridge] in
        let busy = bridge?.hasActiveSession == true
        precondition(IMKTestEnvironment.currentSource == (controls.first ?? abc))
        if controls.isEmpty {
          precondition(PaletteRelay.testSelected == busy, "Palette must only be open during dictation")
        } else {
          precondition(PaletteRelay.testEnabled == (controls.count < 2))
          precondition(!PaletteRelay.testSelected && PaletteRelay.testSelections.isEmpty)
          if !busy {
            controls.removeFirst()
            PaletteRelay.testEnabled = true
            IMKTestEnvironment.currentSource = controls.first ?? abc
          }
        }
        return false
      }
      bridge.start()
      finish = {
        precondition(controls.isEmpty && IMKTestEnvironment.currentSource == abc && !bridge.hasActiveSession)
        bridge.stop()
        precondition(!PaletteRelay.testSelected)
        precondition(PaletteRelay.testSelections == [true, false, true, false, true, false, true, false])
      }
    case "palette":
      let session = PaletteSession()
      let editor = RelayEditor()
      session.activate(editor)
      var operations: [IMKRequest.Operation] = []
      let listener = try IMKSocket.listenForRequests(endpoint: .palette) { req, peer, reply in
        operations.append(req.operation)
        if req.operation == .prepare {
          precondition(req.pid == target.0 && req.bundle == target.1 && req.paletteSource == abc)
          precondition(session.prepared == nil && editor.draft.isEmpty)
        }
        session.handle(req, current: { peer.connected && req.valid ? nil : PaletteFailure(reason: "cancelled") }) { response in
          // Cut the connection only after the editor has verified insertion.
          if req.operation == .commit && req.text == "回执丢失" {
            precondition(response.ok && response.reason == "inserted")
            peer.cancel()
            return
          }
          reply(response)
        }
      }
      finish = {
        precondition(session.prepared == nil && editor.draft.isEmpty)
        precondition(operations == [.prepare, .preview, .refreshPreview, .commit,
                                    .prepare, .preview, .restore, .prepare, .commit, .prepare, .commit])
        precondition(editor.writes == ["成功", "回执丢失", "已恢复"])
        listener.cancel()
        print("IMK: relay opened and closed once per authorized ABC session, avoided duplicate writes and recovered")
      }
    default: fatalError("Unknown relay role")
    }
    IMKTestEnvironment.signal("relay-" + role)
    DispatchQueue.global().async {
      IMKTestEnvironment.waitFor("relay-done")
      DispatchQueue.main.async { finish(); exit(0) }
    }
    dispatchMain()
  }

  private static func exerciseRelay() {
    let local = ["CFBundleVersion": "15", "CFBundleShortVersionString": "1.0.1"]
    precondition(IMKEndpoint.matchesPanelVersion(local, local))
    for key in local.keys {
      var peer = local
      peer[key] = nil
      precondition(!IMKEndpoint.matchesPanelVersion(peer, local))
      peer[key] = "14"
      precondition(!IMKEndpoint.matchesPanelVersion(peer, local))
    }
    func begin(stream: Bool, source: String = abc, usePalette: Bool? = nil) -> UUID {
      let id = UUID()
      var req = IMKRequest(operation: .prepare, session: id, pid: target.0, bundle: target.1, switchNow: stream)
      req.usePalette = usePalette
      let result = try! IMKSocket().exchange(req)
      precondition(result.ok && result.previousInputSource == source)
      precondition(send(id, .canInterrupt).reason == "input_busy")
      return id
    }
    func send(_ id: UUID, _ operation: IMKRequest.Operation, _ text: String = "") -> IMKReply {
      try! IMKSocket().exchange(IMKRequest(operation: operation, session: id, text: text))
    }
    // First a palette that is not enabled, on ABC: the ordinary path, which never enables,
    // opens or closes the palette. Then an enabled palette while 小飞鼠 is selected: the
    // ordinary path too, nothing changes.
    for source in [abc, hans] {
      let id = begin(stream: false, source: source)
      precondition(send(id, .restore).ok)
      precondition(send(id, .canInterrupt).ok)
    }
    // V2.1-PAL-43: the person's switch on (and missing, below) uses the palette as before.
    let normal = begin(stream: true, usePalette: true)
    precondition(send(normal, .preview, "草稿").ok)
    precondition(send(normal, .refreshPreview, "草稿").ok)
    precondition(send(normal, .canInterrupt).reason == "input_busy")
    precondition(send(normal, .commit, "成功").ok)
    precondition(send(normal, .canInterrupt).ok)

    let cancelled = begin(stream: true)
    precondition(send(cancelled, .preview, "草稿").ok)
    precondition(send(cancelled, .canInterrupt).reason == "input_busy")
    precondition(send(cancelled, .restore).ok)
    precondition(send(cancelled, .canInterrupt).ok)

    let dropped = begin(stream: false)
    let result = send(dropped, .commit, "回执丢失")
    precondition(!result.ok && result.reason == "insert_unconfirmed")
    precondition(send(dropped, .canInterrupt).ok)
    let retry = send(dropped, .commit, "回执丢失")
    precondition(!retry.ok && retry.reason == "insert_unconfirmed")
    let recovery = begin(stream: false)
    let stale = IMKRequest(operation: .prepare, session: dropped, pid: target.0, bundle: target.1)
    let replay = try! IMKSocket().exchange(stale)
    precondition(!replay.ok)
    precondition(send(recovery, .commit, "已恢复").ok)
    precondition(send(recovery, .canInterrupt).ok)
  }
}
