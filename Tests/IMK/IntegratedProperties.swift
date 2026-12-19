import AppKit

// The bridge and controller share a real Rime session. Only the OS input client,
// active process and source catalog are simulated, in an isolated temporary home.
extension SquirrelDictationBridge {
  @MainActor static func checkIntegrated(_ app: SquirrelApplicationDelegate) throws {
    for interrupts in [0, 1, 5, 64] {
      for (rc, error) in [(-1, EAGAIN), (-1, EWOULDBLOCK), (-1, EIO), (0, 0), (1, 0)] {
        var calls = 0
        let connected = IMKSocket.probeConnection {
          calls += 1
          if calls <= interrupts { errno = EINTR; return -1 }
          errno = error
          return rc
        }
        precondition(calls == interrupts + 1 && connected == (rc < 0 && error == EAGAIN))
      }
    }
    for endpoint in [IMKEndpoint.studio, .ime] {
      let team = "TEAMTEST01"
      let compiled = endpoint.developerRequirement(team: team)!
      var output: CFString?
      precondition(SecRequirementCopyString(compiled, [], &output) == errSecSuccess)
      let rule = output! as String
      precondition(rule.contains(endpoint.identifier) && rule.contains(team) && rule.contains("anchor apple generic"))
    }
    let bridge = SquirrelDictationBridge()
    app.dictationBridge = bridge
    defer { bridge.stop(); app.dictationBridge = nil }
    let directory = IMKEndpoint.directory
    precondition(mkdir(directory, 0o700) == 0 || errno == EEXIST)
    let lock = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
    bridge.start()
    precondition(bridge.listener == nil && bridge.listenerRetryWork != nil)
    bridge.stop()
    precondition(bridge.listenerRetryWork == nil)
    bridge.start()
    close(lock)
    let deadline = Date().addingTimeInterval(3)
    while bridge.listener == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    precondition(bridge.listener != nil && bridge.listenerRetryWork == nil)

    let target: (pid_t, String) = (101, "test.app")
    var pair = [Int32](repeating: -1, count: 2)
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let socket = try IMKSocket(pair[0])
    defer { close(pair[1]) }
    func send(_ request: IMKRequest) -> IMKReply {
      var replies = [IMKReply]()
      bridge.testInjectRequest(request, socket: socket) { replies.append($0) }
      precondition(replies.count == 1, "Expected exactly one reply to \(request.operation)")
      return replies[0]
    }
    func prepare(_ id: UUID) -> IMKReply {
      send(IMKRequest(operation: .prepare, session: id, pid: target.0, bundle: target.1, switchNow: true))
    }
    @discardableResult func preview(_ id: UUID, _ text: String = "初稿") -> IMKRequest.PreviewID {
      let request = IMKRequest(operation: .preview, session: id, text: text)
      let token = request.previewID
      let reply = send(request)
      precondition(reply.ok && reply.reason.isEmpty && bridge.session?.visiblePreviewID == token)
      return token
    }
    func commit(_ id: UUID) -> IMKReply {
      send(IMKRequest(operation: .commit, session: id, text: "完成"))
    }
    func reset() {
      if let old = bridge.session { bridge.end(old) }
      IMKTestEnvironment.secure = false
      IMKTestEnvironment.target = target
      IMKTestEnvironment.currentSource = Self.squirrelHansID
    }
    let a = IMKTextInput(), b = IMKTextInput()
    let original = SquirrelInputController(server: nil, delegate: nil, client: a)!
    let replacement = SquirrelInputController(server: nil, delegate: nil, client: b)!
    defer { original.deactivateServer(a); replacement.deactivateServer(b) }
    reset()
    let consent = UUID()
    IMKTestEnvironment.allowTrace(consent)
    bridge.reloadDiagnostics()
    func snapshot() -> [IMETraceEvent] {
      send(IMKRequest(operation: .diagnostics, session: consent)).diagnostics!
    }
    do {
      let first = IMKTextInput(), second = IMKTextInput()
      let controller = SquirrelInputController(server: nil, delegate: nil, client: first)!
      controller.activateServer(first)
      for text in ["h", "hello", "", "secret"] {
        controller.show(preedit: text, selRange: .init(location: 0, length: 0), caretPos: text.count)
      }
      precondition(controller.commit(string: "private"))
      controller.activateServer(second)
      controller.deactivateServer(first)
      controller.deactivateServer(second)
      let records = snapshot()
      precondition(records.map(\.kind) == [.imeEnter, .compositionStart, .compositionCancel, .compositionStart,
                                        .compositionCommit, .clientChange, .imeEnter, .imeLeave])
      precondition(records.allSatisfy { $0.host == "other" && $0.app == "test.app" })
      precondition(bridge.diagnostics!.snapshot(at: records.last!.time + 121).isEmpty)
      let json = String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
      precondition(!json.contains("hello") && !json.contains("secret") && !json.contains("private"))
    }
    original.activateServer(a)
    let traceID = UUID()
    precondition(prepare(traceID).ok)
    let beforePreview = snapshot()
    let visible = preview(traceID)
    precondition(snapshot() == beforePreview && bridge.session?.visiblePreviewID == visible)
    reset()
    precondition(snapshot() == beforePreview)
    IMKTestEnvironment.tracePreferences = [:]
    bridge.reloadDiagnostics()
    precondition(bridge.diagnostics == nil)
    func ready() -> Bool { send(IMKRequest(operation: .canInterrupt, session: UUID())).ok }
    precondition(ready())
    original.testPendingPinyin { precondition(!ready()) }
    precondition(ready() && a.inserts.isEmpty)
    precondition(Self.sessionLifetime == 600)
    // The host can end marked text without deactivating IMK, or do both in
    // either order. No further speech is needed to surface the last revision.
    for clearFirst in [false, true] {
      reset()
      original.activateServer(a)
      let id = UUID()
      precondition(prepare(id).ok)
      let current = bridge.session!
      preview(id)
      let last = preview(id, "最后一段")
      let skipped = send(IMKRequest(operation: .preview, session: id, issued: current.lastPreview,
                                    text: "旧稿"))
      precondition(skipped.ok && skipped.reason == "preview_skipped" && current.lostPreviewIDs.isEmpty)
      if clearFirst {
        original.commitComposition(a)
        precondition(current.lostPreviewIDs == [last])
      }
      original.deactivateServer(a)
      precondition(current.lostPreviewIDs == [last] && current.visiblePreviewID == nil && !current.focusLost)
      let deferred = send(IMKRequest(operation: .preview, session: id, text: "未显示"))
      precondition(deferred.ok && deferred.reason == "preview_deferred" && current.visiblePreviewID == nil)
      original.activateServer(a)
      let late = send(IMKRequest(operation: .refreshPreview, session: id, text: "失焦后的终稿"))
      precondition(late.reason == "preview_deferred" && current.visiblePreviewID == nil)
      let rebound = preview(id, "已恢复")
      original.activateServer(b)
      precondition(current.lostPreviewIDs == [last, rebound])
      preview(id, "另一段")
      precondition(send(IMKRequest(operation: .restore, session: id)).ok)
      precondition(current.lostPreviewIDs == [last, rebound] && current.visiblePreviewID == nil)
    }
    reset()
    original.activateServer(a)
    let interrupted = UUID()
    precondition(prepare(interrupted).ok)
    a.hook = { operation in
      guard operation == "preview" else { return }
      a.hook = nil
      original.commitComposition(a)
    }
    let interruptedReply = send(IMKRequest(operation: .preview, session: interrupted, text: "中断"))
    precondition(interruptedReply.ok && interruptedReply.reason == "preview_deferred")
    precondition(bridge.session?.visiblePreviewID == nil && bridge.session?.lostPreviewIDs == [])
    for flags in 0..<8 {
      for age in [0.0, 0.119, 0.121, 1.0] {
        reset()
        original.activateServer(a)
        let id = UUID()
        precondition(prepare(id).ok)
        let current = bridge.session!
        let token = preview(id)
        let same = flags & 1 != 0, active = flags & 2 != 0, front = flags & 4 != 0
        if !front { IMKTestEnvironment.target = (222, "test.other") }
        bridge.recordActivation(pid: same ? 101 : 222, bundle: nil, active: active, now: current.request.issued + age)
        precondition(current.focusLost == (!same && (age > 0.12 || active || !front)))
        precondition(current.lostPreviewIDs == (current.focusLost ? [token] : []))
        current.expiry!.perform()
        precondition(bridge.session == nil && current.expiry == nil)
      }
    }
    for change in [false, true] {
      reset()
      original.activateServer(a)
      let id = UUID()
      precondition(prepare(id).ok)
      let firstToken = preview(id)
      if change {
        replacement.activateServer(b)
        precondition(bridge.session?.controllerPrepared == false)
      }
      let live = change ? b : a
      preview(id, "修改")
      precondition(live.marks.last == "修改" && bridge.session?.controllerPrepared == true)
      let current = bridge.session!
      current.bounced = true
      current.bounceCount = 1
      var inserts = 0
      live.hook = { operation in
        if operation == "insert" {
          precondition(current.inserting && bridge.session === current)
          precondition(!current.bounced && current.bounceCount == 0)
          inserts += 1
        }
      }
      let countA = a.inserts.count, countB = b.inserts.count
      precondition(commit(id).ok)
      precondition(current.lostPreviewIDs == (change ? [firstToken] : []) && current.visiblePreviewID == nil)
      precondition(!current.inserting && inserts == 1 && !commit(id).ok)
      precondition(a.inserts.count == countA + (change ? 0 : 1) && b.inserts.count == countB + (change ? 1 : 0))
      live.hook = nil
    }
    reset()
    original.activateServer(a)
    let first = UUID(), last = UUID()
    precondition(prepare(first).ok)
    preview(first)
    a.hook = { operation in
      guard operation == "preview" else { return }
      a.hook = nil
      precondition(prepare(last).ok)
    }
    let superseded = prepare(UUID())
    precondition(!superseded.ok && superseded.reasonDetail == "session_replaced")
    precondition(bridge.session?.request.session == last && commit(last).ok)

    for key in ["a", "x", "c", "v"] {
      reset()
      let id = UUID()
      precondition(prepare(id).ok)
      let token = preview(id)
      let current = bridge.session!
      var observed = false
      a.hook = { operation in
        if operation == "preview" {
          precondition(current.focusLost && current.focusLostDetail == "focus_lost_key_interrupt")
          observed = true
        }
      }
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1,
        windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
      precondition(!original.handle(event, client: a))
      a.hook = nil
      precondition(observed && a.marks.last == "" && !commit(id).ok)
      precondition(current.lostPreviewIDs == [token])
    }

    for flags in 1..<4 {
      reset()
      let id = UUID()
      precondition(prepare(id).ok)
      let before = a.inserts
      a.hook = { operation in
        guard operation == "selected" else { return }
        IMKTestEnvironment.secure = flags & 1 != 0
        if flags & 2 != 0 { IMKTestEnvironment.target = (102, target.1) }
      }
      let result = commit(id)
      a.hook = nil
      precondition(!result.ok && result.reason == (flags & 1 != 0 ? "secure_input" : "focus_changed"))
      precondition(before == a.inserts)
    }
    for age in [0.0, 0.1, 2.0, 9.5, 10.1, 30.0] {
      reset()
      original.activateServer(a)
      let id = UUID()
      precondition(prepare(id).ok)
      let current = bridge.session!
      original.deactivateServer(a)
      bridge.testAgeLastDeactivatedController(by: age)
      let rebound = bridge.tryRebindLastDeactivatedController(for: current)
      precondition((rebound === original) == (age < 10))
      if age > 10 { precondition(bridge.lastDeactivatedController == nil) }
    }

    SquirrelInputController.checkDictationKeyboard(reset: reset, send: send)
    // A replacement WebKit/Electron proxy may initially have no bundle ID. Its
    // first successful identity query can reenter IMK just before setMarkedText.
    for flags in 0..<4 {
      reset()
      original.activateServer(a)
      let id = UUID()
      precondition(prepare(id).ok)
      let fresh = IMKTextInput()
      fresh.bundle = ""
      let controller = SquirrelInputController(server: nil, delegate: nil, client: fresh)!
      controller.activateServer(fresh)
      preview(id, "原稿")
      precondition(fresh.marks == ["原稿"])
      fresh.hook = { operation in
        guard operation == "bundle", bridge.session?.previewing == true else { return }
        fresh.hook = nil
        fresh.bundle = target.1
        IMKTestEnvironment.secure = flags & 1 != 0
        if flags & 2 != 0 { IMKTestEnvironment.target = (target.0 + 1, target.1) }
      }
      let reply = send(IMKRequest(operation: .preview, session: id, text: "新稿"))
      precondition(fresh.hook == nil && reply.ok == (flags == 0))
      precondition(fresh.marks == ["原稿", flags == 0 ? "新稿" : ""] && fresh.inserts.isEmpty)
      if flags != 0 { precondition(reply.reason == (flags & 1 != 0 ? "secure_input" : "focus_changed")) }
      controller.deactivateServer(fresh)
    }
    try bridge.checkFollowUp(original, replacement, a, b, reset: reset, prepare: prepare)
    let originalModes = IMKTestEnvironment.enabledMomongaSources
    let modes = SquirrelInstaller.InputMode.allCases.map(\.rawValue)
    precondition(modes == Self.momongaIDs)
    for source in modes + [Self.abcID, "test.previous"] {
      for only in [true, false] {
        reset()
        if modes.contains(source) {
          IMKTestEnvironment.currentSource = source
          IMKTestEnvironment.enabledMomongaSources = [source]
        }
        original.activateServer(a)
        let id = UUID()
        precondition(prepare(id).ok)
        let current = bridge.session!
        IMKTestEnvironment.currentSource = source
        IMKTestEnvironment.momongaOnly = only
        var switches = [String]()
        let wasOurs = source.hasPrefix(Self.momongaPrefix)
        IMKTestEnvironment.onSelectSource = { next in
          switches.append(next)
          if next == Self.abcID {
            precondition(bridge.isBouncing)
            // Simulate an asynchronous catalog: selecting ABC returned success
            // while the previous source remains current through the first poll.
            IMKTestEnvironment.currentSource = source
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
              if bridge.session === current { IMKTestEnvironment.currentSource = next }
            }
          }
        }
        IMKTestEnvironment.activate = {
          if wasOurs { precondition(bridge.isBouncing) }
          original.activateServer(a)
        }
        let before = a.inserts
        let request = IMKRequest(operation: .commit, session: id, text: "切换")
        var result = [IMKReply]()
        let reply: (IMKReply) -> Void = { result.append($0) }
        current.committing = true
        current.pendingReply = reply
        if wasOurs {
          bridge.bounce(current, request: request, socket: socket, reply: reply)
          if !only { precondition(bridge.isBouncing && switches == [Self.abcID] && a.inserts == before) }
        } else {
          bridge.acquire(current, request: request, socket: socket, reply: reply)
          precondition(!current.tookFastPath && !switches.isEmpty && a.inserts == before)
        }
        let until = Date().addingTimeInterval(2)
        while result.isEmpty && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(result.count == 1 && result[0].ok && a.inserts == before + ["切换"])
        precondition(!bridge.isBouncing && !current.tookFastPath)
        if wasOurs {
          if only { precondition(switches.isEmpty) }
          else { precondition(switches == [Self.abcID, source]) }
        }
        IMKTestEnvironment.enabledMomongaSources = originalModes
        IMKTestEnvironment.momongaOnly = false
        IMKTestEnvironment.activate = nil
        IMKTestEnvironment.onSelectSource = nil
      }
    }
    reset()
    let previous = "test.previous", bounce = "test.bounce", manual = "test.user"
    for force in [false, true] {
      for source in [manual, previous, Self.abcID, bounce] + modes {
        IMKTestEnvironment.currentSource = source
        bridge.performRestore(to: previous, bounceSource: bounce, forceCheck: force)
        precondition(IMKTestEnvironment.currentSource == (source == manual ? manual : previous))
      }
    }
    for source in [manual, Self.abcID, bounce] {
      IMKTestEnvironment.currentSource = previous
      bridge.performRestore(to: previous, bounceSource: bounce, forceCheck: true)
      precondition(bridge.restoreVerifyWork != nil)
      IMKTestEnvironment.currentSource = source
      RunLoop.main.run(until: Date().addingTimeInterval(0.15))
      precondition(bridge.restoreVerifyWork == nil)
      precondition(IMKTestEnvironment.currentSource == (source == manual ? manual : previous))
    }
    // Even if the previous source is disabled during a session, restoring
    // must never activate another language or override a manual selection.
    for mask in 0..<(1 << modes.count) {
      let enabled = modes.enumerated().compactMap { mask & (1 << $0.offset) != 0 ? $0.element : nil }
      IMKTestEnvironment.enabledMomongaSources = Set(enabled)
      for previous in modes + [Self.abcID] {
        let wanted = enabled.contains(previous) ? previous : nil
        var switches = [String]()
        IMKTestEnvironment.onSelectSource = { switches.append($0) }
        IMKTestEnvironment.currentSource = Self.abcID
        let activated = bridge.selectBestMomongaInputSource(preferred: previous)
        precondition((activated == noErr) == !enabled.isEmpty)
        precondition(switches == (wanted ?? enabled.first).map { [$0] } ?? [])
        switches.removeAll()
        IMKTestEnvironment.currentSource = Self.abcID
        bridge.performRestore(to: previous, bounceSource: Self.abcID, forceCheck: false)
        precondition(switches == wanted.map { [$0] } ?? [])
        switches.removeAll()
        IMKTestEnvironment.currentSource = manual
        bridge.performRestore(to: previous, bounceSource: Self.abcID, forceCheck: true)
        precondition(switches.isEmpty && IMKTestEnvironment.currentSource == manual)
        precondition(IMKTestEnvironment.enabledMomongaSources == Set(enabled))
        IMKTestEnvironment.onSelectSource = nil
      }
    }
    IMKTestEnvironment.enabledMomongaSources = originalModes
    print("IMK handoff: lock recovery, marked text, reentry, freshness, late activation, enabled sources, restore and failure precedence passed")
  }

  @MainActor private func checkFollowUp(
    _ original: SquirrelInputController, _ replacement: SquirrelInputController,
    _ a: IMKTextInput, _ b: IMKTextInput, reset: () -> Void, prepare: (UUID) -> IMKReply
  ) throws {
    for flags in 0..<16 {
      reset()
      original.activateServer(a)
      let id = UUID()
      precondition(prepare(id).ok)
      let current = session!
      b.selection = NSRange(location: NSNotFound, length: 0)
      b.bundle = ""
      replacement.activateServer(b)
      current.tookFastPath = true
      current.committing = true
      let beforeA = a.inserts, beforeB = b.inserts
      var fds: [Int32] = [-1, -1]
      precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
      let socket = try IMKSocket(fds[0])
      defer { close(fds[1]) }
      var response = [IMKReply]()
      let reply: (IMKReply) -> Void = { response.append($0) }
      current.pendingReply = reply
      var request = IMKRequest(operation: .commit, session: id, text: "新窗口")
      if flags & 8 != 0 { request.issued -= 4.12 }
      finishAcquire(current, controller: original, request: request, socket: socket, reply: reply)
      precondition(response.isEmpty && !current.tookFastPath && current.settledAfterNonEditable)
      precondition(activationCallback != nil && activationTimer != nil)
      precondition(a.inserts == beforeA && b.inserts == beforeB)
      if flags & 1 != 0 { IMKTestEnvironment.secure = true }
      if flags & 2 != 0 { IMKTestEnvironment.target = (102, "test.app") }
      if flags & 4 != 0 { shutdown(fds[1], SHUT_RDWR) }
      if flags & 8 != 0 { Thread.sleep(forTimeInterval: max(0, request.deadline - ProcessInfo.processInfo.systemUptime + 0.01)) }
      b.selection = NSRange(location: 1, length: 0)
      if flags == 0 {
        var calls = [String]()
        b.hook = { calls.append($0) }
        replacement.activateServer(b)
        b.hook = nil
        precondition(calls.allSatisfy { $0 == "bundle" } && response.isEmpty)
      }
      completeActivation(flags == 0 ? nil : replacement)
      let until = Date().addingTimeInterval(1)
      while session != nil && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
      precondition(session == nil && activationCallback == nil && activationTimer == nil)
      if flags & 12 != 0 {
        precondition(response.isEmpty)
      } else {
        precondition(response.count == 1)
        if flags == 0 { precondition(response[0].ok) }
        else { precondition(response[0].reason == (flags & 1 != 0 ? "secure_input" : "focus_changed")) }
      }
      precondition(a.inserts == beforeA && b.inserts == beforeB + (flags == 0 ? ["新窗口"] : []))
    }
  }
}

extension SquirrelInputController {
  fileprivate func testPendingPinyin(_ probe: () -> Void) {
    sharedRimeAPI.set_option(session, "ascii_mode", false)
    for key in "xu".utf8 { precondition(sharedRimeAPI.process_key(session, Int32(key), 0)) }
    probe()
    precondition(String(cString: sharedRimeAPI.get_input(session)!) == "xu")
    sharedRimeAPI.clear_composition(session)
  }
}
