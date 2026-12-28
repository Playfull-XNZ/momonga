import AppKit

// The bridge and controller share a real Rime session. Only the OS input client,
// active process and source catalog are simulated, in an isolated temporary home.
extension SquirrelDictationBridge {
  private static let abcID = "com.apple.keylayout.ABC"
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
    // Walk past the fast retry budget under a held directory lock. Repeated
    // starts must not fork the retry chain, even across a stop/restart.
    for attempts in [0, 1, Self.listenerRetryDelays.count + 1] {
      for _ in 0..<attempts {
        let retry = bridge.listenerRetryWork!
        bridge.start()
        precondition(bridge.listenerRetryWork === retry)
        retry.perform()
        precondition(bridge.listener == nil && bridge.listenerRetryWork !== retry)
      }
      let stale = bridge.listenerRetryWork!
      bridge.stop()
      precondition(stale.isCancelled && bridge.listenerRetryWork == nil)
      bridge.start()
      let current = bridge.listenerRetryWork!
      stale.perform()
      precondition(bridge.listener == nil && bridge.listenerRetryWork === current && !current.isCancelled)
    }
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
    @discardableResult func preview(_ id: UUID, _ text: String = "初稿", line: Int = #line) -> IMKRequest.PreviewID {
      let request = IMKRequest(operation: .preview, session: id, text: text)
      let token = request.previewID
      let reply = send(request)
      precondition(reply.ok && reply.reason.isEmpty && bridge.session?.visiblePreviewID == token, "Preview at \(line): \(reply)")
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
    a.advanceOnInsert = true
    b.advanceOnInsert = true
    let original = SquirrelInputController(server: nil, delegate: nil, client: a)!
    let replacement = SquirrelInputController(server: nil, delegate: nil, client: b)!
    defer { original.deactivateServer(a); replacement.deactivateServer(b) }
    reset()
    original.activateServer(a)
    let traceID = UUID()
    precondition(prepare(traceID).ok)
    preview(traceID)
    reset()
    func ready() -> Bool { send(IMKRequest(operation: .canInterrupt, session: UUID())).ok }
    precondition(ready())
    original.testPendingPinyin { precondition(!ready()) }
    precondition(ready() && a.inserts.isEmpty)
    precondition(Self.sessionLifetime == 600)
    // A live client and a caret can outlast the edit. Never report a silent
    // rejection as delivered, reissue the write, or switch sources to recover.
    // An editor without usable read-back is not a rejection: Chromium updates
    // the caret late, code editors move it, terminals do not report it.
    for outcome in ["ignored", "detached", "cancelled", "secure", "replaced", "accepted", "delayed",
                    "late", "elsewhere", "unsupported"] {
      reset()
      let field = IMKTextInput()
      if outcome == "unsupported" {
        field.selection = .empty
        field.rect = NSRect(x: 20, y: 5, width: 1, height: 16)
        field.documentLength = NSNotFound
      }
      let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
      ctrl.activateServer(field)
      defer { field.hook = nil; ctrl.deactivateServer(field) }
      var switches = [String]()
      IMKTestEnvironment.onSelectSource = { switches.append($0) }
      defer { IMKTestEnvironment.onSelectSource = nil }
      let id = UUID()
      precondition(prepare(id).ok)
      let text = "完成"
      field.hook = { op in
        guard op == "insert" else { return }
        field.hook = nil
        switch outcome {
        case "detached": ctrl.deactivateServer(field)
        case "secure": IMKTestEnvironment.secure = true
        case "cancelled": precondition(send(IMKRequest(operation: .restore, session: id)).ok)
        case "replaced": replacement.activateServer(b)
        case "accepted": field.selection.location += text.utf16.count
        case "delayed": DispatchQueue.main.async { field.selection.location += text.utf16.count }
        case "late":
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { field.selection.location += text.utf16.count }
        case "elsewhere": field.selection = NSRange(location: 0, length: 0)
        default: break
        }
      }
      var responses = [IMKReply]()
      bridge.testInjectRequest(IMKRequest(operation: .commit, session: id, text: text), socket: socket) {
        responses.append($0)
      }
      let until = Date().addingTimeInterval(1)
      while responses.isEmpty && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
      precondition(responses.count == 1 && field.inserts == [text] && switches.isEmpty && !commit(id).ok)
      let unverified = outcome == "elsewhere" || outcome == "unsupported"
      let delivered = unverified || ["accepted", "delayed", "late"].contains(outcome)
      let expected = unverified ? "inserted_unverified" : delivered ? "inserted"
        : outcome == "secure" ? "secure_input" : "insert_unconfirmed"
      precondition(responses[0].reason == expected && responses[0].ok == delivered,
                   "post-dispatch \(outcome): \(responses[0])")
      precondition(outcome != "ignored" || responses[0].reasonDetail == "caret_unchanged")
    }
    reset()
    // A local IMK query runs a nested event loop. A repeat activation of the
    // same proxy is harmless. A manual source change is not.
    var broken = [String]()
    for probe in ["marked", "selected", "rect", "length"] {
      for event in ["reactivate", "abc", "hant", "secure", "cancel"] {
        reset()
        let field = IMKTextInput()
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
        ctrl.activateServer(field)
        defer { field.hook = nil; ctrl.deactivateServer(field) }
        let id = UUID()
        precondition(prepare(id).ok)
        preview(id)
        field.advanceOnInsert = true
        if probe == "rect" || probe == "length" {
          field.selection = .empty
          field.rect = NSRect(x: 20, y: 5, width: 1, height: 16)
        }
        var triggered = false
        field.hook = { op in
          guard op == probe, !triggered else { return }
          triggered = true
          switch event {
          case "reactivate": ctrl.activateServer(field)
          case "abc": IMKTestEnvironment.currentSource = Self.abcID
          case "hant": IMKTestEnvironment.currentSource = Self.momongaIDs[1]
          case "secure": IMKTestEnvironment.secure = true
          default: precondition(send(IMKRequest(operation: .restore, session: id)).ok)
          }
        }
        var result = [IMKReply]()
        bridge.testInjectRequest(IMKRequest(operation: .commit, session: id, text: "终稿"), socket: socket) {
          result.append($0)
        }
        let until = Date().addingTimeInterval(1)
        while result.isEmpty && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        let expected = event == "reactivate" ? "inserted" : event == "secure" ? "secure_input" : "focus_changed"
        if !triggered || result.count != 1 || result.first?.reason != expected ||
            field.inserts != (event == "reactivate" ? ["终稿"] : []) || ctrl.hasActiveComposition {
          broken.append("\(probe)/\(event): \(result.first?.reason ?? "no reply"), writes=\(field.inserts.count)")
        }
      }
    }
    for event in ["selected", "preview"] {
      reset()
      let field = IMKTextInput()
      let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
      ctrl.activateServer(field)
      defer { field.hook = nil; ctrl.deactivateServer(field) }
      ctrl.testForceMark()
      let id = UUID()
      precondition(prepare(id).ok)
      field.hook = { op in
        if op == event { IMKTestEnvironment.currentSource = Self.abcID }
      }
      let result = commit(id)
      if result.reason != "focus_changed" || !field.inserts.isEmpty ||
          field.marks != (event == "selected" ? [] : ["完成", ""]) {
        broken.append("forced mark after \(event): \(field.marks)")
      }
    }
    // A manual round trip can finish before the delayed return runs.
    for source in [Self.abcID, Self.momongaIDs[1], "test.user"] {
      reset()
      let field = IMKTextInput()
      field.advanceOnInsert = true
      let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
      ctrl.activateServer(field)
      defer { ctrl.deactivateServer(field) }
      let id = UUID()
      precondition(send(IMKRequest(operation: .prepare, session: id, pid: target.0,
        bundle: target.1, switchNow: true, fallbackPreviousSource: Self.abcID)).ok)
      precondition(commit(id).ok && bridge.pendingRestore != nil)
      IMKTestEnvironment.currentSource = source
      bridge.inputSourceDidChange()
      IMKTestEnvironment.currentSource = Self.squirrelHansID
      bridge.inputSourceDidChange()
      bridge.restorePendingSource()
      if IMKTestEnvironment.currentSource != Self.squirrelHansID {
        broken.append("delayed restore after manual round trip via \(source)")
      }
    }
    precondition(broken.isEmpty, "Nested callback failures: \(broken)")
    reset()
    func exchange(_ request: IMKRequest, whileWaiting: () -> Void) -> IMKReply {
      var results = [IMKReply]()
      bridge.testInjectRequest(request, socket: socket) { results.append($0) }
      if results.isEmpty { whileWaiting() }
      let deadline = Date().addingTimeInterval(2)
      while (results.isEmpty || bridge.pendingRestore != nil) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
      }
      precondition(results.count == 1)
      return results[0]
    }
    // Identical event order must produce the same result for an app editor
    // and a browser using a separate web process.
    let hosts = [("com.apple.Safari", "com.apple.WebKit.WebContent"), ("test.editor", "test.editor")]
    // File sheets and Spotlight can leave the original app frontmost. A panel
    // must already own the editor when recording starts, even across retries.
    enum PanelArrival: CaseIterable {
      case first, replacesEditor, original, replacesPanel, beforePrepare, beforeRetry, reusedController
    }
    var panelFailures = [String]()
    let panels = ["com.apple.appkit.xpc.openAndSavePanelService", "com.apple.ViewBridgeAuxiliary", "com.apple.Spotlight"]
    for (host, panelBundle) in hosts.flatMap({ h in panels.map { (h, $0) } }) {
      for (arrival, inline) in PanelArrival.allCases.flatMap({ [($0, true), ($0, false)] }) {
        reset()
        let id = UUID()
        IMKTestEnvironment.target = (101, host.0)
        let startsInPanel = arrival == .original || arrival == .replacesPanel
        let latePanel = arrival == .beforePrepare || arrival == .beforeRetry || arrival == .reusedController
        let alreadyActive = startsInPanel || latePanel || (!inline && arrival == .replacesEditor)
        let source = alreadyActive ? Self.squirrelHansID : Self.abcID
        IMKTestEnvironment.currentSource = source
        let first = IMKTextInput(), panel = IMKTextInput()
        first.bundle = startsInPanel ? panelBundle : host.1
        panel.bundle = panelBundle
        first.advanceOnInsert = true
        panel.advanceOnInsert = true
        let initial = SquirrelInputController(server: nil, delegate: nil, client: first)!
        let sheet = SquirrelInputController(server: nil, delegate: nil, client: panel)!
        defer { initial.deactivateServer(nil); sheet.deactivateServer(panel) }
        if alreadyActive && (!latePanel || arrival == .reusedController) { initial.activateServer(first) }
        let started = ProcessInfo.processInfo.systemUptime
        if arrival == .beforeRetry {
          // No connection was granted for the original attempt. A sheet
          // appears in the same app before the next prepare request.
          let old = UUID()
          precondition(send(IMKRequest(operation: .prepare, session: old, pid: 101, bundle: host.0,
                                       recordingStarted: started)).ok)
          let failed = exchange(IMKRequest(operation: .commit, session: old, text: "完成")) {
            bridge.activationTimer?.perform()
          }
          precondition(!failed.ok && failed.reason == "no_client")
        }
        if arrival == .reusedController {
          let key = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [],
            timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 59)!
          _ = initial.handle(key, client: panel)
          precondition(initial.dictationClientIdentity == ObjectIdentifier(panel))
        } else if latePanel { sheet.activateServer(panel) }
        let request = IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host.0,
                                 switchNow: inline, recordingStarted: started)
        let prep: IMKReply
        if alreadyActive || !inline {
          prep = send(request)
        } else {
          prep = exchange(request) {
            if arrival == .first { sheet.activateServer(panel) } else { initial.activateServer(first) }
            bridge.activationTimer?.perform()
          }
        }
        if !prep.ok, (arrival != .first && !latePanel) || prep.reason != "focus_changed" {
          panelFailures.append("\(arrival) \(panelBundle) inline=\(inline) prepare=\(prep.reason)")
        }
        if arrival == .replacesEditor || arrival == .replacesPanel {
          if inline { _ = send(IMKRequest(operation: .preview, session: id, text: "初稿")) }
          sheet.activateServer(panel)
        }
        if prep.ok {
          if inline { _ = send(IMKRequest(operation: .preview, session: id, text: "续稿")) }
          let result = exchange(IMKRequest(operation: .commit, session: id, text: "完成")) {
            if !inline && arrival == .first { sheet.activateServer(panel) }
            bridge.activationTimer?.perform()
          }
          let expected = arrival == .original ? "inserted" : "focus_changed"
          if result.ok != (arrival == .original) || result.reason != expected {
            panelFailures.append("\(arrival) \(panelBundle) inline=\(inline) commit=\(result.reason)")
          }
        }
        if !panel.marks.isEmpty || !panel.inserts.isEmpty {
          panelFailures.append("\(arrival) \(panelBundle) inline=\(inline) marks=\(panel.marks.count) inserts=\(panel.inserts.count)")
        }
        precondition(first.inserts == (arrival == .original ? ["完成"] : []))
        precondition(bridge.session == nil && IMKTestEnvironment.currentSource == source)
      }
    }
    precondition(panelFailures.isEmpty, "Panel ownership failures: \(panelFailures)")
    // Safari can retire its outer proxy during the ABC switch. WebContent
    // may receive the shortcut's modifier release without activateServer.
    enum EditorArrival: CaseIterable {
      case absent, noSender, withdrawn, committing, preparing
      case atDeadline, afterTimeout, neverReturns, manualSwitch, secure, filePanel, noInitialActivation, lostAfterPreview

      var expiresWhilePreparing: Bool {
        switch self {
        case .absent, .noSender, .withdrawn, .committing, .preparing: return false
        default: return true
        }
      }
    }
    for (host, arrival) in hosts.flatMap({ h in EditorArrival.allCases.map { (h, $0) } }) {
      reset()
      IMKTestEnvironment.target = (101, host.0)
      IMKTestEnvironment.currentSource = Self.abcID
      let outer = IMKTextInput(), editor = IMKTextInput(), id = UUID()
      outer.bundle = host.0
      editor.bundle = host.1
      let parent = SquirrelInputController(server: nil, delegate: nil, client: outer)!
      let web = SquirrelInputController(server: nil, delegate: nil, client: editor)!
      var switches = [String]()
      IMKTestEnvironment.onSelectSource = { switches.append($0) }
      defer {
        IMKTestEnvironment.onSelectSource = nil
        editor.hook = nil
        web.deactivateServer(editor)
      }
      editor.selection = NSRange(location: 0, length: 0)
      editor.advanceOnInsert = true
      editor.hook = { event in
        if event == "preview" { editor.marked = NSRange(location: 0, length: editor.marks.last!.utf16.count) }
        if event == "insert" { editor.marked = .empty }
      }
      func releaseModifier() {
        let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [],
          timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
          isARepeat: false, keyCode: 59)!
        _ = web.handle(event, client: arrival == .noSender ? nil : editor)
        if arrival != .noSender { precondition(bridge.activeController === web) }
        precondition(editor.inserts.isEmpty)
      }
      let prep = exchange(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: outer.bundle, switchNow: true)) {
        if arrival == .noInitialActivation {
          bridge.activationTimer?.perform()
          return
        }
        parent.activateServer(outer)
        if arrival == .preparing {
          parent.deactivateServer(outer)
          releaseModifier()
          precondition(bridge.pendingSettledController === web)
        } else if arrival.expiresWhilePreparing {
          parent.deactivateServer(outer)
          bridge.activationTimer?.perform()
          if arrival == .atDeadline { web.activateServer(editor) }
        }
      }
      precondition(prep.ok && prep.previousInputSource == Self.abcID, "Editor prepare \(arrival): \(prep)")
      if arrival == .preparing || arrival == .atDeadline {
        preview(id)
        precondition(editor.marks == ["初稿"])
      } else {
        if !arrival.expiresWhilePreparing { parent.deactivateServer(outer) }
        precondition(send(IMKRequest(operation: .preview, session: id, text: "初稿")).reason == "preview_deferred")
        precondition(IMKTestEnvironment.currentSource == Self.squirrelHansID)
        if arrival == .manualSwitch || arrival == .secure {
          if arrival == .manualSwitch {
            IMKTestEnvironment.currentSource = "test.user"
            bridge.inputSourceDidChange()
          } else {
            IMKTestEnvironment.secure = true
          }
          web.activateServer(editor)
          let rejected = commit(id)
          precondition(!rejected.ok && rejected.reason == (arrival == .secure ? "secure_input" : "focus_changed"))
          precondition(outer.inserts.isEmpty && editor.inserts.isEmpty && editor.marks.isEmpty && bridge.session == nil)
          precondition(IMKTestEnvironment.currentSource == (arrival == .secure ? Self.abcID : "test.user"))
          continue
        }
        if arrival == .filePanel {
          editor.bundle = "com.apple.appkit.xpc.openAndSavePanelService"
          web.activateServer(editor)
          precondition(send(IMKRequest(operation: .preview, session: id, text: "新稿")).reason == "preview_deferred")
          precondition(editor.marks.isEmpty && editor.inserts.isEmpty)
        } else if [.afterTimeout, .noInitialActivation, .lostAfterPreview].contains(arrival) {
          web.activateServer(editor)
          preview(id, "恢复")
          precondition(editor.marks == ["恢复"])
          if arrival == .lostAfterPreview { web.deactivateServer(editor) }
        }
      }
      let result = exchange(IMKRequest(operation: .commit, session: id, text: "完成")) {
        if arrival == .committing || arrival == .noSender || arrival == .withdrawn {
          releaseModifier()
          if arrival == .withdrawn { web.deactivateServer(editor) }
        }
      }
      let delivered = [.committing, .preparing, .atDeadline, .afterTimeout, .noInitialActivation].contains(arrival)
      let failure = arrival == .neverReturns ? "no_client" : "focus_changed"
      precondition(result.ok == delivered && result.reason == (delivered ? "inserted" : failure),
                   "Editor commit \(arrival): \(result)")
      precondition(outer.inserts.isEmpty && outer.marks.isEmpty && !commit(id).ok)
      precondition(editor.inserts == (delivered ? ["完成"] : []) && bridge.session == nil)
      precondition(switches == [Self.squirrelHansID, Self.abcID] && IMKTestEnvironment.currentSource == Self.abcID)
      if arrival == .neverReturns {
        // A single fresh request is allowed after a guaranteed non-write.
        // A file dialog in the same Safari process must not receive it.
        let next = UUID()
        precondition(send(IMKRequest(operation: .prepare, session: next, pid: 101,
                                    bundle: outer.bundle, switchNow: false)).ok)
        editor.bundle = "com.apple.appkit.xpc.openAndSavePanelService"
        let retry = exchange(IMKRequest(operation: .commit, session: next, text: "完成")) {
          web.activateServer(editor)
          bridge.activationTimer?.perform()
        }
        precondition(!retry.ok && editor.marks.isEmpty && editor.inserts.isEmpty)
        precondition(bridge.session == nil && IMKTestEnvironment.currentSource == Self.abcID)
      }
    }
    // A complete draft can survive both an automatic retry and a click on
    // Retry, even when the disconnected proxy still reports a valid caret.
    enum Attempt: CaseIterable { case first, automatic, manual, refocused }
    for (host, client) in hosts {
      reset()
      IMKTestEnvironment.target = (101, host)
      IMKTestEnvironment.currentSource = Self.abcID
      let editor = IMKTextInput()
      editor.bundle = client
      editor.selection = NSRange(location: 15, length: 0)
      editor.rect = NSRect(x: 140, y: 220, width: 1, height: 18)
      editor.advanceOnInsert = true
      let ctrl = SquirrelInputController(server: nil, delegate: nil, client: editor)!
      defer { ctrl.deactivateServer(editor) }
      for attempt in Attempt.allCases {
        let id = UUID()
        let prep = exchange(IMKRequest(operation: .prepare, session: id, pid: 101,
                                       bundle: host, switchNow: attempt == .first)) {
          ctrl.activateServer(editor)
          ctrl.deactivateServer(editor)
          bridge.activationTimer?.perform()
        }
        precondition(prep.ok)
        let written = editor.inserts.count
        let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {
          if attempt == .manual || attempt == .refocused { ctrl.activateServer(editor) }
          if attempt == .manual { ctrl.deactivateServer(editor) }
          bridge.activationTimer?.perform()
        }
        // An activation macOS takes back before it settles gets the text at its deactivation, delivered
        // because its caret moved by exactly the text (V2.1-PAL-53).
        let delivered = attempt == .refocused || attempt == .manual
        let reason = delivered ? "inserted" : "no_client"
        precondition(result.ok == delivered && result.reason == reason,
                     "Retry after disconnected editor: \(host) \(attempt) \(result)")
        precondition(!commit(id).ok && editor.inserts.count == written + (delivered ? 1 : 0))
        precondition(bridge.session == nil && bridge.pendingRestore == nil && IMKTestEnvironment.currentSource == Self.abcID)
      }
    }
    reset()
    // Switching out of ABC may leave a controller continuously active
    // without sending a second activation. A cached selection alone is stale.
    let states = ["live", "noGeometry", "noSelection", "withdrawn", "secure", "switch"]
    for (host, state) in hosts.flatMap({ h in states.map { (h, $0) } }) {
      reset()
      IMKTestEnvironment.target = (101, host.0)
      IMKTestEnvironment.currentSource = Self.abcID
      let field = IMKTextInput(), id = UUID()
      field.bundle = host.0
      field.advanceOnInsert = true
      if state != "noGeometry" { field.rect = NSRect(x: 20, y: 300, width: 1, height: 17) }
      if state == "noSelection" { field.selection = .empty }
      let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
      ctrl.activateServer(field)
      defer { field.hook = nil; ctrl.deactivateServer(field) }
      field.hook = { op in
        guard op == "rect" else { return }
        if state == "withdrawn" { ctrl.deactivateServer(field) }
        if state == "secure" { IMKTestEnvironment.secure = true }
        if state == "switch" {
          IMKTestEnvironment.currentSource = "test.user"
          bridge.inputSourceDidChange()
        }
      }
      precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101,
                                  bundle: field.bundle, switchNow: false)).ok)
      var replies = [IMKReply]()
      bridge.testInjectRequest(IMKRequest(operation: .commit, session: id, text: "完成"), socket: socket) {
        replies.append($0)
      }
      bridge.activationTimer?.perform()
      let deadline = Date().addingTimeInterval(2)
      while (replies.isEmpty || bridge.pendingRestore != nil) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
      }
      precondition(replies.count == 1 && replies[0].ok == (state == "live"), "Editor continuous focus: \(state)")
      precondition(field.inserts == (state == "live" ? ["完成"] : []) && bridge.session == nil)
      precondition(IMKTestEnvironment.currentSource == (state == "switch" ? "test.user" : Self.abcID))
    }
    // A late activation can arrive *inside* either IMK query on the original
    // editor. Never reuse that query's result or lose the newly bound editor.
    enum CaretEvent: CaseIterable {
      case same, replacement, withdrawn, secure, switched, beforeNotification, otherApp, panel
    }
    var caretFailures = [String]()
    for (host, client) in hosts {
      for (query, inline) in [("selected", true), ("selected", false), ("rect", true), ("rect", false)] {
        for event in CaretEvent.allCases {
          reset()
          IMKTestEnvironment.target = (101, host)
          IMKTestEnvironment.currentSource = Self.abcID
          let field = IMKTextInput(), other = IMKTextInput(), id = UUID()
          field.bundle = host
          field.advanceOnInsert = true
          field.rect = NSRect(x: 20, y: 300, width: 1, height: 17)
          other.bundle = event == .panel ? "com.apple.appkit.xpc.openAndSavePanelService" : client
          other.advanceOnInsert = true
          let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
          let next = SquirrelInputController(server: nil, delegate: nil, client: other)!
          ctrl.activateServer(field)
          defer { field.hook = nil; ctrl.deactivateServer(field); next.deactivateServer(other) }
          field.hook = { op in
            guard op == query else { return }
            field.hook = nil
            if event == .replacement || event == .panel { next.activateServer(other) }
            else { ctrl.activateServer(field) }
            if event == .withdrawn { ctrl.deactivateServer(field) }
            if event == .secure { IMKTestEnvironment.secure = true }
            if event == .otherApp { IMKTestEnvironment.target = (202, "other.app") }
            if event == .switched || event == .beforeNotification {
              IMKTestEnvironment.currentSource = "test.user"
              if event == .switched { bridge.inputSourceDidChange() }
            }
          }
          var result = exchange(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host, switchNow: inline)) {
            bridge.activationTimer?.perform()
          }
          let delivered = event == .same || event == .replacement
          // A commit's field activated and taken back before any insert gets the text at the deactivation,
          // delivered on its receipt: the caret moved by exactly the text (V2.1-PAL-53).
          let atDeactivation = event == .withdrawn && !inline
          precondition(result.ok == (!inline || delivered))
          if result.ok {
            result = exchange(IMKRequest(operation: .commit, session: id, text: "完成")) {
              bridge.activationTimer?.perform()
            }
          }
          let expected = delivered || atDeactivation ? "inserted"
            : event == .secure ? "secure_input" : "focus_changed"
          precondition(field.hook == nil && bridge.session == nil && !commit(id).ok)
          precondition(field.marks.isEmpty && other.marks.isEmpty)
          if result.ok != (delivered || atDeactivation) || result.reason != expected ||
             field.inserts != (event == .same || atDeactivation ? ["完成"] : []) || other.inserts != (event == .replacement ? ["完成"] : []) {
            caretFailures.append("\(host) \(query) inline=\(inline) \(event) \(result.reason) \(result.reasonDetail ?? "-")")
          }
          let manual = event == .switched || event == .beforeNotification
          precondition(IMKTestEnvironment.currentSource == (manual ? "test.user" : Self.abcID))
        }
      }
    }
    precondition(caretFailures.isEmpty, "Activation during caret query: \(caretFailures)")
    reset()
    // WebKit can leave both the proxy and the old caret alive when an editor
    // drops a visible draft. No terminal or cleanup call may target a new mark.
    enum MissingDraft: CaseIterable { case absent, moved, replaced, foreignAtStart }
    for loss in MissingDraft.allCases {
      for next in [IMKRequest.Operation.preview, .refreshPreview, .commit, .restore] {
        reset()
        let safari = "com.apple.Safari"
        let id = UUID()
        IMKTestEnvironment.target = (101, safari)
        let editor = IMKTextInput()
        editor.bundle = "com.apple.WebKit.WebContent"
        editor.selection = NSRange(location: 3, length: 0)
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: editor)!
        ctrl.activateServer(editor)
        defer { editor.hook = nil; ctrl.deactivateServer(editor) }
        precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: safari, switchNow: true)).ok)
        if loss != .foreignAtStart {
          editor.hook = { operation in
            if operation == "preview" { editor.marked = NSRange(location: 3, length: 2) }
          }
          preview(id, "草稿")
          editor.hook = nil
        }
        switch loss {
        case .absent: editor.marked = .empty
        case .moved: editor.marked = NSRange(location: 0, length: 2)
        case .replaced, .foreignAtStart: editor.marked = NSRange(location: 3, length: 1)
        }
        let before = editor.marks
        let change = IMKRequest(operation: next, session: id, text: next == .restore ? "" : "新草稿")
        _ = exchange(change) { bridge.activationTimer?.perform() }
        let result = exchange(IMKRequest(operation: .commit, session: id, text: "完成")) { bridge.activationTimer?.perform() }
        if next == .preview || (next == .refreshPreview && loss != .foreignAtStart) {
          precondition(result.reasonDetail != "session_unknown", "Known loss could trigger a fresh automatic write")
        }
        precondition(!result.ok && editor.inserts.isEmpty && editor.marks == before,
                     "Touched an editor without the confirmed mark, \(loss) then \(next)")
      }
    }
    // Stopping dictation cancels the preview socket. WebKit may already have
    // applied the draft while its IMK call is still running a nested event loop.
    enum PreviewRace: CaseIterable {
      case commit, disconnect, secure, otherApp, manualSource, movedMark, cancel, expire
    }
    for stage in ["preview", "marked"] {
      for prior in ["", "初稿", "初稿 🎙️"] {
        for race in PreviewRace.allCases {
          reset()
          let safari = "com.apple.Safari", id = UUID()
          IMKTestEnvironment.target = (101, safari)
          let editor = IMKTextInput()
          editor.bundle = "com.apple.WebKit.WebContent"
          let ctrl = SquirrelInputController(server: nil, delegate: nil, client: editor)!
          ctrl.activateServer(editor)
          defer { editor.hook = nil; ctrl.deactivateServer(editor) }
          precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: safari, switchNow: true)).ok)
          var fds = [Int32](repeating: -1, count: 2)
          precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
          let previewSocket = try IMKSocket(fds[0])
          defer { close(fds[1]) }
          let draft = "草稿 🎙️", final = IMKRequest(operation: .commit, session: id, text: "终稿。")
          var triggered = false, replies = [IMKReply]()
          func finish() {
            bridge.testInjectRequest(final, socket: socket) { replies.append($0) }
          }
          editor.hook = { op in
            if op == "preview" {
              editor.marked = NSRange(location: 1, length: editor.marks.last!.utf16.count)
              editor.selection = NSRange(location: NSMaxRange(editor.marked), length: 0)
            } else if op == "insert" {
              editor.marked = .empty
              editor.selection = NSRange(location: 1 + final.text.utf16.count, length: 0)
            }
            guard !triggered, op == stage, editor.marks.last == draft else { return }
            triggered = true
            if race == .disconnect {
              shutdown(fds[1], SHUT_RDWR)
              return
            }
            finish()
            precondition(replies.isEmpty && editor.inserts.isEmpty)
            switch race {
            case .secure: IMKTestEnvironment.secure = true
            case .otherApp: IMKTestEnvironment.target = (202, "other.app")
            case .manualSource: IMKTestEnvironment.currentSource = "test.user"
            case .movedMark: editor.marked = NSRange(location: 7, length: prior.isEmpty ? 1 : draft.utf16.count)
            case .cancel: precondition(send(IMKRequest(operation: .restore, session: id)).ok)
            case .expire: bridge.session!.expiry!.perform()
            default: break
            }
          }
          if !prior.isEmpty { preview(id, prior) }
          let request = IMKRequest(operation: .preview, session: id, text: draft)
          bridge.testInjectRequest(request, socket: previewSocket) { _ in }
          if race == .disconnect {
            precondition(bridge.session?.visiblePreviewID != request.previewID)
            finish()
          }
          let until = Date().addingTimeInterval(1)
          while replies.isEmpty && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
          let delivered = race == .commit || race == .disconnect
          precondition(triggered && replies.count == 1 && replies[0].ok == delivered &&
                       editor.inserts == (delivered ? [final.text] : []) && bridge.session == nil,
                       "WebKit preview race \(stage) prior=\(prior) \(race): \(replies), writes=\(editor.inserts)")
          let cancelled = race == .cancel || race == .expire
          let cleared = cancelled && prior.utf16.count == draft.utf16.count
          precondition(editor.marks == (prior.isEmpty ? [] : [prior]) + [draft] + (cleared ? [""] : []),
                       "WebKit preview race \(stage) prior=\(prior) \(race) changed the composition")
          if delivered { precondition(editor.marked == .empty && replies[0].reason == "inserted") }
          if race == .manualSource { precondition(IMKTestEnvironment.currentSource == "test.user") }
          if race == .secure { precondition(replies[0].reason == "secure_input") }
          precondition(!commit(id).ok && !ctrl.hasActiveComposition)
        }
      }
    }
    reset()
    // Safari can keep the same proxy and a valid selection when the editor
    // ignores every write. Count dispatched calls separately from DOM updates.
    enum WebEditor: CaseIterable { case ignoresPreview, displaysPreview, selectedPreview, recovers, direct }
    enum WebCommit: CaseIterable {
      case ignored, accepted, delayed, cleared, rolledBack, detached, secure
      case staleCaret, substituted, unreadable, secureDuringRead
      case switchedBeforeRead, switchedDuringRead
    }
    for clientBundle in ["com.apple.Safari", "com.apple.WebKit.WebContent"] {
      // A rectangle alone cannot support a WebKit receipt. Neither a
      // selected nor a collapsed foreign composition may be overwritten.
      let foreign = NSRange(location: 3, length: 2)
      let caret = NSRange(location: NSMaxRange(foreign), length: 0)
      let blocked: [(NSRange, NSRange)] = [(.empty, .empty), (caret, foreign), (foreign, foreign)]
      for (selection, mark) in blocked {
        reset()
        let safari = "com.apple.Safari"
        IMKTestEnvironment.target = (101, safari)
        let editor = IMKTextInput()
        editor.bundle = clientBundle
        editor.rect = NSRect(x: 18, y: 22, width: 1, height: 18)
        editor.selection = selection
        editor.marked = mark
        editor.readback = { _ in preconditionFailure("Read unrelated text without a WebKit write") }
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: editor)!
        ctrl.activateServer(editor)
        defer { ctrl.deactivateServer(editor) }
        let id = UUID()
        precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: safari)).ok)
        let result = exchange(IMKRequest(operation: .commit, session: id, text: "测试👋🏾")) {
          bridge.activationTimer?.perform()
        }
        precondition(!result.ok && result.reason == "non_editable" && result.reasonDetail == "no_editable_range")
        precondition(bridge.session == nil && !commit(id).ok)
        precondition(editor.inserts.isEmpty && editor.marks.isEmpty && editor.marked == mark && editor.selection == selection)

        // A fresh session may deliver normally after the editor exposes a
        // concrete selection and the other composition has ended.
        editor.selection = caret
        editor.marked = .empty
        editor.readback = nil
        editor.advanceOnInsert = true
        let next = UUID()
        precondition(send(IMKRequest(operation: .prepare, session: next, pid: 101, bundle: safari)).ok)
        let restored = exchange(IMKRequest(operation: .commit, session: next, text: "完成")) {}
        precondition(restored.ok && restored.reason == "inserted" && !commit(next).ok)
        precondition(editor.inserts == ["完成"] && editor.marks.isEmpty && bridge.session == nil)
      }
      // One activation, ten consecutive recordings. The ASR result may get
      // shorter or replace the preview. Compare the field to each final,
      // including its UTF-16 position, without re-focusing or clearing it.
      for inline in [false, true] {
        reset()
        let safari = "com.apple.Safari"
        IMKTestEnvironment.target = (101, safari)
        IMKTestEnvironment.onSelectSource = { _ in preconditionFailure("Unexpected keyboard switch") }
        let editor = IMKTextInput()
        editor.bundle = clientBundle
        var document = "🎙️ ", expected = document
        editor.selection = NSRange(location: document.utf16.count, length: 0)
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: editor)!
        ctrl.activateServer(editor)
        defer {
          editor.hook = nil
          editor.readback = nil
          ctrl.deactivateServer(editor)
          IMKTestEnvironment.onSelectSource = nil
        }
        editor.hook = { operation in
          let offset = document.utf16.count
          if operation == "preview" {
            editor.marked = NSRange(location: offset, length: editor.marks.last!.utf16.count)
            editor.selection = NSRange(location: NSMaxRange(editor.marked), length: 0)
          } else if operation == "insert" {
            document += editor.inserts.last!
            editor.marked = .empty
            editor.selection = NSRange(location: document.utf16.count, length: 0)
          }
        }
        editor.readback = { range in
          // The span ending where the write starts, read before the write (V2.1-PAL-49).
          if NSMaxRange(range) == expected.utf16.count, range.location >= 0, range.length > 0 {
            return (document as NSString).substring(with: range)
          }
          precondition(range.location == expected.utf16.count)
          // The span read before the write runs past the end of this document (V2.1-PAL-48).
          if NSMaxRange(range) > document.utf16.count { return nil }
          precondition(NSMaxRange(range) == document.utf16.count)
          return (document as NSString).substring(with: range)
        }
        for round in 1...10 {
          let id = UUID()
          precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: safari, switchNow: inline)).ok)
          if inline { preview(id, "连续听写"); preview(id, "连续听写第\(round)句") }
          let text = round.isMultiple(of: 3) ? "简短。" : "连续听写第\(round)句 👋🏾"
          let reply = exchange(IMKRequest(operation: .commit, session: id, text: text)) {}
          expected += text
          precondition(reply.ok && reply.reason == "inserted" && !commit(id).ok)
          precondition(document == expected && editor.inserts.count == round && editor.marked == .empty)
          precondition(editor.selection == NSRange(location: expected.utf16.count, length: 0))
          precondition(IMKTestEnvironment.currentSource == Self.squirrelHansID && bridge.activeController === ctrl)
        }
      }
      for mode in WebEditor.allCases {
        for outcome in WebCommit.allCases {
          reset()
          let safari = "com.apple.Safari"
          IMKTestEnvironment.target = (101, safari)
          let editor = IMKTextInput()
          editor.bundle = clientBundle
          let showsPreview = mode == .displaysPreview || mode == .selectedPreview
          let offset = showsPreview ? 3 : 0
          let inline = mode != .direct
          editor.selection = NSRange(location: offset, length: 0)
          editor.documentLength = offset
          let ctrl = SquirrelInputController(server: nil, delegate: nil, client: editor)!
          // Returning to Safari can activate the web client before the old
          // window delivers its deactivation. Only the web client may write.
          if mode == .ignoresPreview { original.activateServer(a) }
          ctrl.activateServer(editor)
          if mode == .ignoresPreview {
            original.deactivateServer(a)
            precondition(bridge.activeController === ctrl)
          }
          defer { editor.hook = nil; ctrl.deactivateServer(editor) }
          let id = UUID()
          precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: safari, switchNow: inline)).ok)
          let text = "测试👋🏾"
          let end = NSRange(location: offset + text.utf16.count, length: 0)
          var document = "", dispatches = 0
          var reads = 0, readsBefore = 0
          editor.readback = { range in
            precondition(!IMKTestEnvironment.secure)
            precondition(IMKTestEnvironment.currentSource == Self.squirrelHansID, "Read from a deselected input source")
            precondition(range == NSRange(location: offset, length: text.utf16.count))
            // The span read before the write (V2.1-PAL-48) sees the field as it was.
            if dispatches == 0 { readsBefore += 1; return document }
            reads += 1
            precondition(dispatches == 1)
            if outcome == .secureDuringRead { IMKTestEnvironment.secure = true }
            if outcome == .switchedDuringRead { IMKTestEnvironment.currentSource = Self.abcID }
            return outcome == .unreadable ? nil : document
          }
          editor.hook = { operation in
            precondition(operation != "length")
            if operation == "preview", showsPreview || (mode == .recovers && editor.marks.count > 1),
               let draft = editor.marks.last {
              editor.marked = NSRange(location: offset, length: draft.utf16.count)
              // A Safari editor may select the entire composition.
              editor.selection = mode == .selectedPreview ? editor.marked : NSRange(location: NSMaxRange(editor.marked), length: 0)
            }
            guard operation == "insert" else { return }
            dispatches += 1
            let accept = {
              document = text
              editor.marked = .empty
              editor.selection = end
              editor.documentLength = end.location
            }
            switch outcome {
            case .ignored: break
            case .accepted: accept()
            case .delayed: DispatchQueue.main.async { accept() }
            case .rolledBack:
              accept()
              DispatchQueue.main.async {
                document = ""
                editor.documentLength = offset
                editor.selection = NSRange(location: offset, length: 0)
              }
            case .cleared:
              editor.marked = .empty
              editor.selection = NSRange(location: offset, length: 0)
            case .staleCaret:
              // WebKit can clear a preview while keeping the old end offset.
              editor.marked = .empty
              editor.selection = end
            case .substituted:
              accept()
              document = "别字👋🏾"
            case .unreadable, .secureDuringRead, .switchedDuringRead: accept()
            case .switchedBeforeRead:
              accept()
              // The TIS change may precede its notification.
              IMKTestEnvironment.currentSource = Self.abcID
            case .detached: ctrl.deactivateServer(editor)
            case .secure: IMKTestEnvironment.secure = true
            }
          }
          let count = outcome == .ignored ? 27 : 2
          var previews = [IMKReply]()
          for n in 1...count where inline {
            let draft = n == count && mode != .selectedPreview ? text : "测试\(n)"
            previews.append(send(IMKRequest(operation: .preview, session: id, text: draft)))
          }
          var replies = [IMKReply]()
          bridge.testInjectRequest(IMKRequest(operation: .commit, session: id, text: text), socket: socket) {
            replies.append($0)
          }
          let deadline = Date().addingTimeInterval(1)
          while replies.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
          precondition(replies.count == 1 && dispatches == 1 && bridge.session == nil)
          // Safari keeps the caret at the end but does not return the text.
          let delivered = outcome == .accepted || outcome == .delayed || outcome == .unreadable
          let manualSwitch = outcome == .switchedBeforeRead || outcome == .switchedDuringRead
          if manualSwitch { precondition(IMKTestEnvironment.currentSource == Self.abcID) }
          let retained = manualSwitch || [.accepted, .delayed, .unreadable, .secureDuringRead].contains(outcome)
          precondition(document == (retained ? text : outcome == .substituted ? "别字👋🏾" : ""))
          precondition(replies[0].ok == delivered,
                       "Safari dispatch did not prove delivery: \(outcome), \(mode)")
          let protected = outcome == .secure || outcome == .secureDuringRead
          let expected = outcome == .unreadable ? "inserted_unverified" : delivered ? "inserted"
            : protected ? "secure_input" : "insert_unconfirmed"
          precondition(replies[0].reason == expected, "Safari \(outcome), \(mode): \(replies[0])")
          precondition(reads <= 1 && readsBefore <= 1)
          for (index, result) in previews.enumerated() {
            let visible = showsPreview || (mode == .recovers && index > 0)
            precondition(result.ok && result.reason == (visible ? "" : "preview_deferred"))
          }
          precondition(!commit(id).ok && dispatches == 1 && a.inserts.isEmpty)
        }
      }
    }
    reset()
    // An editor may clear its mark without deactivating IMK. Model the mark
    // independently of the bridge and verify both clients after every step.
    enum Edit: CaseIterable { case draft, refresh, replay, clear, leave, changeClient }
    for x in Edit.allCases {
      for y in Edit.allCases {
        for z in Edit.allCases {
          reset()
          original.activateServer(a)
          let id = UUID()
          precondition(prepare(id).ok)
          let current = bridge.session!
          var client = a, active = true
          var lastIssued = current.request.issued
          var visible: IMKRequest?, lost = [IMKRequest.PreviewID]()
          let steps: [Edit] = [.draft, x, y, z, .changeClient, .refresh, .draft]
          for (n, step) in steps.enumerated() {
            switch step {
            case .draft, .refresh, .replay:
              let count = a.marks.count + b.marks.count
              var request = IMKRequest(operation: step == .refresh ? .refreshPreview : .preview,
                                       session: id, text: "第\(n)版")
              if step == .replay { request.issued = n == 1 ? current.request.issued : lastIssued }
              let result = send(request)
              precondition(result.ok)
              if step == .replay || !active || (step == .refresh && visible == nil) {
                precondition(result.reason == (step == .replay ? "preview_skipped" : "preview_deferred"))
                precondition(a.marks.count + b.marks.count == count)
              } else {
                precondition(result.reason.isEmpty)
                visible = request
                lastIssued = request.issued
              }
            case .clear, .leave, .changeClient:
              if let visible { lost.append(visible.previewID) }
              visible = nil
              if step == .clear { original.commitComposition(client) }
              if step == .leave { original.deactivateServer(client); active = false }
              if step == .changeClient {
                client = client === a ? b : a
                original.activateServer(client)
                active = true
              }
            }
            precondition(current.lostPreviewIDs == lost && !current.focusLost, "\(steps), step \(n)")
            precondition(current.visiblePreviewID == visible?.previewID, "\(steps), step \(n)")
            for host in [a, b] {
              precondition((host.marks.last ?? "") == (host === client ? visible?.text ?? "" : ""), "\(steps), step \(n)")
            }
          }
          precondition(send(IMKRequest(operation: .restore, session: id)).ok)
          precondition(current.lostPreviewIDs == lost && current.visiblePreviewID == nil)
          precondition(client.marks.last == "" && a.inserts.isEmpty && b.inserts.isEmpty)
        }
      }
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
        bridge.appDidActivate(pid: same ? 101 : 222, bundle: nil, active: active, now: current.request.issued + age)
        // Leaving keeps the session in case the user returns to the original field.
        let left = !same && (age > 0.12 || active || !front)
        precondition((current.leftDetail != nil) == left && !current.focusLost)
        precondition(current.lostPreviewIDs == (left ? [token] : []))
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
      var inserts = 0
      live.hook = { operation in
        if operation == "insert" {
          precondition(current.inserting && bridge.session === current)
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
    // Clearing A's mark may start C synchronously, including while B tries to
    // replace A. C inherits the original source, unless the user selects another.
    // The session that ends last decides whether to switch back; with switching
    // back off, 小飞鼠 stays selected and nothing is left to restore later.
    enum End: CaseIterable { case replace, cancel, expire, commitReply }
    for (oldBack, nextBack) in [(nil, nil), (true, true), (false, false), (true, false), (false, true)] as [(Bool?, Bool?)] {
    for prior in [Self.abcID, "test.previous", Self.momongaIDs[1]] {
      for ending in End.allCases {
        for inline in [false, true] {
          for manual in [false, true] {
            reset()
            original.activateServer(a)
            let old = UUID(), next = UUID()
            let start = send(IMKRequest(operation: .prepare, session: old, pid: target.0, bundle: target.1,
                                        switchNow: true, fallbackPreviousSource: prior, switchBack: oldBack))
            precondition(start.ok && start.previousInputSource == prior)
            preview(old)
            var switches = [String]()
            IMKTestEnvironment.onSelectSource = { switches.append($0) }
            func beginNext() {
              let result = send(IMKRequest(operation: .prepare, session: next, pid: target.0,
                                           bundle: target.1, switchNow: inline, switchBack: nextBack))
              precondition(result.ok && result.previousInputSource == prior,
                           "lost source during \(ending), inline=\(inline): \(prior) -> \(result.previousInputSource)")
            }
            if ending != .commitReply {
              a.hook = { op in
                guard op == "preview" else { return }
                a.hook = nil
                beginNext()
              }
            }
            let before = a.inserts
            switch ending {
            case .replace: precondition(prepare(UUID()).reasonDetail == "session_replaced")
            case .cancel: precondition(send(IMKRequest(operation: .restore, session: old)).ok)
            case .expire: bridge.session!.expiry!.perform()
            case .commitReply:
              bridge.testInjectRequest(IMKRequest(operation: .commit, session: old, text: "提交"), socket: socket) {
                precondition($0.ok)
                beginNext()
              }
            }
            precondition(switches.isEmpty && bridge.session?.request.session == next && !commit(old).ok)
            precondition(a.inserts == before + (ending == .commitReply ? ["提交"] : []))
            if manual { IMKTestEnvironment.currentSource = "test.user" }
            precondition(send(IMKRequest(operation: .restore, session: next)).ok)
            let returns = !manual && (nextBack ?? true || prior.hasPrefix(Self.momongaPrefix))
            precondition(!bridge.hasActiveSession && bridge.pendingRestore == nil && (returns || bridge.returningSource == nil))
            precondition(switches == (returns ? [prior] : []), "switch back \(String(describing: nextBack)): \(switches)")
            precondition(IMKTestEnvironment.currentSource == (manual ? "test.user" : returns ? prior : Self.squirrelHansID))
            IMKTestEnvironment.onSelectSource = nil
          }
        }
      }
    }
    }

    // Starting from ABC with switching back off, 小飞鼠 stays selected however the
    // session ends: inserted, no field, cancelled or too short, timed out. The
    // person's own switch wins either way. The next dictation starts on 小飞鼠.
    // From another input source macOS activates 小飞鼠 within milliseconds of the selection or not
    // at all, so the bridge tries several times, with the shipped numbers: 小飞鼠, the person's source
    // again for a short gap, 小飞鼠 again. One insert at most, into the field of the dictation, and the
    // person's source is right afterwards whatever happened.
    do {
      SelectionTries.count = SelectionTries.shipped
      defer { SelectionTries.count = 1 }
      enum Arrival: Equatable {
        case onTry(Int, TimeInterval), never, inGap(TimeInterval), held
      }
      enum Break: CaseIterable { case sourceChanged, leftApp, secure, cancelled, newer }
      let wetype = "com.tencent.inputmethod.wetype.pinyin", scim = "com.apple.inputmethod.SCIM.ITABC"
      var arrivals: [Arrival] = [.never, .held, .onTry(1, 0.159)]
      for k in 1...4 { arrivals.append(.onTry(k, 0.005)) }
      for offset in [0, 0.005, 0.039] { arrivals.append(.inGap(offset)) }
      // 300 ms is after the first try: its late activation must not write a second time.
      arrivals.append(.onTry(1, 0.300))
      var cases: [(Arrival?, (Break, Bool)?)] = arrivals.map { ($0, nil) }
      for b in Break.allCases { cases += [(nil, (b, true)), (nil, (b, false))] }
      for from in [Self.abcID, wetype, scim] {
        for back in [false, true] {
          for (arrival, interruption) in cases {
            if from != Self.abcID, arrival != .never, arrival != .onTry(3, 0.005),
               interruption?.0 != .sourceChanged { continue }
            reset()
            let host = "test.editor"
            let label = "\(from) back \(back) \(String(describing: arrival)) \(String(describing: interruption))"
            IMKTestEnvironment.target = (101, host)
            IMKTestEnvironment.currentSource = from
            let field = IMKTextInput()
            field.bundle = host
            field.selection = NSRange(location: 4, length: 0)
            field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
            field.advanceOnInsert = true
            let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
            defer { ctrl.deactivateServer(field) }
            // Under another source no controller of ours holds a client, except for the old-client
            // ending: an editor that kept its client across the layout switch.
            bridge.activeController?.deactivateServer(nil)
            if arrival == .held { ctrl.activateServer(field) }
            let id = UUID()
            let prep = send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host, switchBack: back))
            precondition(prep.ok && IMKTestEnvironment.currentSource == from, label)
            var switches = [String](), selections = 0, returns = 0
            var newer = [IMKReply]()
            func later(_ delay: TimeInterval, _ work: @escaping () -> Void) {
              if delay == 0 { work(); return }
              RunLoop.main.add(Timer(timeInterval: delay, repeats: false) { _ in work() }, forMode: .common)
            }
            func interrupt(_ b: Break) {
              switch b {
              case .sourceChanged:
                IMKTestEnvironment.currentSource = "test.user"
                bridge.inputSourceDidChange()
              case .leftApp:
                IMKTestEnvironment.target = (102, "test.other")
                bridge.testAppDidActivate(pid: 102, bundle: "test.other")
              case .secure: IMKTestEnvironment.secure = true
              case .cancelled: _ = send(IMKRequest(operation: .restore, session: id))
              case .newer:
                bridge.testInjectRequest(IMKRequest(operation: .prepare, session: UUID(), pid: 101, bundle: host,
                                                    switchBack: back), socket: socket) { newer.append($0) }
              }
            }
            IMKTestEnvironment.onSelectSource = { source in
              switches.append(source)
              if source.hasPrefix(Self.momongaPrefix) {
                selections += 1
                if case .onTry(selections, let delay)? = arrival { later(delay) { ctrl.activateServer(field) } }
                if case let (b, false)? = interruption, selections == 2 { later(0.010) { interrupt(b) } }
              } else if source == from {
                returns += 1
                guard returns == 1 else { return }
                if case .inGap(let offset)? = arrival { later(offset) { ctrl.activateServer(field) } }
                if case let (b, true)? = interruption { later(0.010) { interrupt(b) } }
              }
            }
            defer { IMKTestEnvironment.onSelectSource = nil }
            let started = ProcessInfo.processInfo.systemUptime
            let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {}
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            // A late activation still gets its chance to write a second time.
            let settle = Date().addingTimeInterval(0.4)
            while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            precondition(bridge.session == nil || interruption?.0 == .newer, label)
            let m = Self.squirrelHansID
            let writes = arrival != nil && arrival != .never
            precondition(field.inserts == (writes ? ["固定短句"] : []), "\(label): \(field.inserts) \(result)")
            precondition(result.ok == writes, "\(label): \(result)")
            // The tries before the one that wrote, each followed by the person's source again.
            let tries: Int
            switch arrival {
            case .onTry(let k, let delay)?: tries = delay < SelectionTries.wait ? k : 2
            case .inGap?: tries = 1
            case .held?, .never?: tries = SelectionTries.shipped
            case nil: tries = 2
            }
            var expected = Array(repeating: [m, from], count: tries - 1).flatMap { $0 } + [m]
            if case .inGap? = arrival { expected.append(from) }
            if case (_, true)? = interruption { expected = [m, from] }
            // Ended on 小飞鼠: the person's source returns only with 切回 on, as after one try.
            if expected.last == m, back, interruption?.0 != .sourceChanged, interruption?.0 != .newer {
              expected.append(from)
            }
            // 1 ms before the gap ends, the activation and the end of the gap race: it is taken in the
            // gap, or by the next try right after. Written once either way.
            if case .inGap(let offset)? = arrival, offset > SelectionTries.gap - 0.005, switches != expected {
              expected = [m, from, m] + (back ? [from] : [])
            }
            precondition(switches == expected, "\(label): \(switches)")
            let finalSource = interruption?.0 == .sourceChanged ? "test.user" : expected.last!
            precondition(IMKTestEnvironment.currentSource == finalSource,
                         "\(label): ended on \(IMKTestEnvironment.currentSource)")
            precondition(result.ok || interruption != nil || result.previousInputSource == from, "\(label): \(result)")
            if arrival == .never {
              precondition(result.reason == "no_client" && result.reasonDetail == "activation_tries", "\(label): \(result)")
              // Four 250 ms tries and three 40 ms gaps, less than the two 700 ms waits before.
              precondition(elapsed > 1.0 && elapsed < 1.4, "\(label): \(elapsed) s")
            }
            if let b = interruption?.0 {
              precondition(!result.ok && result.reasonDetail != "activation_tries", "\(label): \(result)")
              if b == .newer { precondition(newer.count <= 1) }
            }
            if let s = bridge.session { bridge.end(s) }
          }
        }
      }
      // Live text first: its tries end without an editor and the prepare reports the source. The
      // final text comes after them (the companion waits for the prepare) and, with 小飞鼠 selected,
      // waits for the field as before: never a second series beside the first.
      for back in [false, true] {
        reset()
        let host = "test.editor"
        IMKTestEnvironment.target = (101, host)
        IMKTestEnvironment.currentSource = Self.abcID
        let field = IMKTextInput()
        field.bundle = host
        field.selection = NSRange(location: 4, length: 0)
        field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
        field.advanceOnInsert = true
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
        defer { ctrl.deactivateServer(field) }
        var switches = [String]()
        IMKTestEnvironment.onSelectSource = { switches.append($0) }
        defer { IMKTestEnvironment.onSelectSource = nil }
        let id = UUID()
        let prep = exchange(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host,
                                       switchNow: true, switchBack: back)) {}
        let m = Self.squirrelHansID
        let series = Array(repeating: [m, Self.abcID], count: 3).flatMap { $0 } + [m]
        precondition(prep.ok && prep.previousInputSource == Self.abcID, "\(prep)")
        precondition(switches == series && IMKTestEnvironment.currentSource == m, "\(switches)")
        let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {
          ctrl.activateServer(field)
        }
        precondition(result.ok && field.inserts == ["固定短句"], "\(result)")
        precondition(switches == series + (back ? [Self.abcID] : []), "live text, back \(back): \(switches)")
        precondition(IMKTestEnvironment.currentSource == (back ? Self.abcID : m))
      }
    }
    enum Finish: CaseIterable { case inserted, noField, cancelled, expired, manual }
    for back in [false, true] {
      for finish in Finish.allCases {
        reset()
        let host = "test.editor"
        IMKTestEnvironment.target = (101, host)
        IMKTestEnvironment.currentSource = Self.abcID
        let editor = IMKTextInput()
        editor.bundle = host
        editor.selection = NSRange(location: 15, length: 0)
        editor.rect = NSRect(x: 140, y: 220, width: 1, height: 18)
        editor.advanceOnInsert = true
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: editor)!
        defer { ctrl.deactivateServer(editor) }
        var switches = [String]()
        IMKTestEnvironment.onSelectSource = { switches.append($0) }
        defer { IMKTestEnvironment.onSelectSource = nil }
        func drain() {
          let deadline = Date().addingTimeInterval(1)
          while bridge.pendingRestore != nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        }
        let id = UUID()
        let prep = exchange(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host,
                                       switchNow: true, switchBack: back)) {
          ctrl.activateServer(editor)
          ctrl.deactivateServer(editor)
          bridge.activationTimer?.perform()
        }
        precondition(prep.ok && prep.previousInputSource == Self.abcID && switches == [Self.squirrelHansID])
        switch finish {
        case .inserted, .noField:
          let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {
            if finish == .inserted { ctrl.activateServer(editor) }
            bridge.activationTimer?.perform()
          }
          precondition(result.ok == (finish == .inserted), "\(finish): \(result)")
          if finish == .noField {
            // The card tells the person what to do only when the dictation started elsewhere.
            precondition(result.reason == "no_client" && result.reasonDetail == "activation_timeout"
                         && result.previousInputSource == Self.abcID, "\(result)")
          }
        case .cancelled: precondition(send(IMKRequest(operation: .restore, session: id)).ok)
        case .expired: bridge.session!.expiry!.perform()
        case .manual:
          IMKTestEnvironment.currentSource = "test.user"
          bridge.inputSourceDidChange()
          precondition(send(IMKRequest(operation: .restore, session: id)).ok)
        }
        drain()
        precondition(bridge.session == nil && bridge.pendingRestore == nil)
        precondition((back && finish != .manual) || bridge.returningSource == nil)
        let expected = finish == .manual ? "test.user" : back ? Self.abcID : Self.squirrelHansID
        precondition(IMKTestEnvironment.currentSource == expected,
                     "switch back \(back), \(finish): ended on \(IMKTestEnvironment.currentSource)")
        precondition(switches == [Self.squirrelHansID] + (back && finish != .manual ? [Self.abcID] : []))
        guard !back && finish != .manual else { continue }
        // The person clicks a field in the same app and presses 重新填入, or dictates again:
        // a new session on 小飞鼠 writes into that field.
        let clicked = IMKTextInput()
        clicked.bundle = host
        clicked.selection = NSRange(location: 3, length: 0)
        clicked.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
        clicked.advanceOnInsert = true
        let other = SquirrelInputController(server: nil, delegate: nil, client: clicked)!
        defer { other.deactivateServer(clicked) }
        other.activateServer(clicked)
        let next = UUID()
        let again = send(IMKRequest(operation: .prepare, session: next, pid: 101, bundle: host, switchBack: false))
        precondition(again.ok && again.previousInputSource == Self.squirrelHansID)
        let retried = exchange(IMKRequest(operation: .commit, session: next, text: "固定短句")) {
          bridge.activationTimer?.perform()
        }
        precondition(retried.ok && clicked.inserts == ["固定短句"], "retry after \(finish): \(retried)")
        drain()
        precondition(IMKTestEnvironment.currentSource == Self.squirrelHansID && switches == [Self.squirrelHansID])
      }
    }
    // After a switch from another input source, macOS often hands 小飞鼠 the field for a moment
    // (test MacBook: activate, 0–13 ms, deactivate). The text goes in at that deactivation, with one
    // insert call, never into another client, when every check of the ordinary path holds; it counts as
    // delivered only on the receipt taken on that same client (V2.1-PAL-53). These fields move their
    // caret by exactly the text, so every such write is delivered.
    // Measured on 2.0.9: macOS sometimes holds the activation 35–51 ms, past the 28 ms settle wait,
    // while the ordinary path is still on its way to insertText. `late` takes the field back at
    // that time while the range read is slow; `during` takes it back at one step of the ordinary path.
    enum Hand: Equatable {
      case brief(TimeInterval), none, held, twoActivations, otherApp, secure, sourceChanged, leftApp, newerRequest, replyLost
      case late(TimeInterval), during(String)
    }
    let hands: [Hand] = [.brief(0.0003), .brief(0.0015), .brief(0.005), .none, .held, .twoActivations, .otherApp,
                         .secure, .sourceChanged, .leftApp, .newerRequest, .replyLost,
                         .late(0.027), .late(0.028), .late(0.029), .late(0.035), .late(0.050),
                         .during("acquiring"), .during("selected"), .during("write"), .during("insert")]
    for back in [false, true] {
      for hand in hands {
        reset()
        let host = "test.editor"
        IMKTestEnvironment.target = (101, host)
        IMKTestEnvironment.currentSource = Self.abcID
        func editor(_ bundle: String) -> IMKTextInput {
          let field = IMKTextInput()
          field.bundle = bundle
          field.selection = NSRange(location: 4, length: 0)
          field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
          field.advanceOnInsert = true
          return field
        }
        let field = editor(hand == .otherApp ? "test.other" : host), outer = editor(host)
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
        let outerCtrl = SquirrelInputController(server: nil, delegate: nil, client: outer)!
        defer { ctrl.deactivateServer(field); outerCtrl.deactivateServer(outer) }
        let id = UUID()
        let prep = send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host, switchBack: back))
        precondition(prep.ok && IMKTestEnvironment.currentSource == Self.abcID)
        var commitSocket = socket
        var lostPeer: Int32 = -1
        if hand == .replyLost {
          var lost = [Int32](repeating: -1, count: 2)
          precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &lost) == 0)
          commitSocket = try IMKSocket(lost[0])
          lostPeer = lost[1]
        }
        var newer: [IMKReply] = []
        var activated = 0.0, armed = false, fired = false
        func takeBack() {
          guard !fired else { return }
          fired = true
          ctrl.deactivateServer(field)
        }
        if case .late = hand {
          // A synchronous read that waits for the app, during which IMK delivers its messages.
          field.hook = { event in
            guard event == "selected", activated > 0 else { return }
            while ProcessInfo.processInfo.systemUptime < activated + 0.060 {
              RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
            }
          }
        }
        if case .during(let step) = hand {
          bridge.testStep = { name in
            if name == step && (step == "acquiring" || step == "write") { takeBack() }
          }
          field.hook = { event in
            if event == step && (step == "insert" || armed) { takeBack() }
          }
        }
        defer { bridge.testStep = nil; field.hook = nil }
        IMKTestEnvironment.activate = {
          switch hand {
          case .none: return
          case .held, .during: ctrl.activateServer(field); return
          case .late(let after):
            ctrl.activateServer(field)
            activated = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: after, repeats: false) { _ in takeBack() }
            RunLoop.main.add(timer, forMode: .common)
            return
          case .twoActivations:
            // An outer view first, then the editor; only the activation being settled can take the text.
            outerCtrl.activateServer(outer)
            ctrl.activateServer(field)
            outerCtrl.deactivateServer(outer)
          default: ctrl.activateServer(field)
          }
          switch hand {
          case .brief(let gap): Thread.sleep(forTimeInterval: gap)
          case .secure: IMKTestEnvironment.secure = true
          case .sourceChanged: IMKTestEnvironment.currentSource = "test.user"
          case .leftApp: IMKTestEnvironment.target = (102, "test.other")
          case .newerRequest:
            bridge.testInjectRequest(IMKRequest(operation: .prepare, session: UUID(), pid: 101, bundle: host,
                                                switchBack: back), socket: socket) { newer.append($0) }
          case .replyLost: close(lostPeer)
          default: break
          }
          ctrl.deactivateServer(field)
        }
        defer { IMKTestEnvironment.activate = nil }
        var replies: [IMKReply] = []
        bridge.testInjectRequest(IMKRequest(operation: .commit, session: id, text: "固定短句"), socket: commitSocket) {
          replies.append($0)
        }
        // The commit's first range read is the ordinary path's.
        armed = true
        // The ordinary path: the activation wait runs out, or the held activation settles. A late
        // deactivation keeps the real settle wait.
        if case .late = hand {} else { bridge.activationTimer?.perform() }
        let deadline = Date().addingTimeInterval(2)
        while (hand == .replyLost ? bridge.session != nil : replies.isEmpty || bridge.pendingRestore != nil),
              Date() < deadline {
          RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        var atDeactivation = hand == .twoActivations
        switch hand {
        case .brief, .late: atDeactivation = true
        case .during(let step): atDeactivation = step != "insert"
        default: break
        }
        let writes = hand == .held || hand == .during("insert") || atDeactivation
        precondition(field.inserts == (writes ? ["固定短句"] : []) && outer.inserts.isEmpty,
                     "\(hand), back \(back): \(field.inserts) \(outer.inserts) \(replies)")
        // Taken back during the ordinary insertText: written once; the answer may only be honest.
        let duringInsert = hand == .during("insert")
        if hand == .replyLost {
          precondition(replies.isEmpty && bridge.session == nil)
        } else {
          precondition(replies.count == 1 && (replies[0].ok == writes || duringInsert && replies[0].reason == "insert_unconfirmed"),
                       "\(hand), back \(back): \(replies)")
        }
        if case .during = hand { precondition(fired, "\(hand): never taken back") }
        if case .late = hand { precondition(fired, "\(hand): never taken back") }
        if writes {
          let expected = duringInsert ? ["inserted", "inserted_unverified", "insert_unconfirmed"] : ["inserted"]
          precondition(expected.contains(replies[0].reason), "\(hand), back \(back): \(replies[0])")
          // V2.1-ST-3: with 切回 off it stays on 小飞鼠 only while 小飞鼠 has the field.
          let returned = back || atDeactivation
          precondition(IMKTestEnvironment.currentSource == (returned ? Self.abcID : Self.squirrelHansID),
                       "\(hand), back \(back): ended on \(IMKTestEnvironment.currentSource)")
        }
        if hand == .secure { precondition(replies[0].reason == "secure_input") }
        if hand == .newerRequest { precondition(newer.count == 1 && newer[0].ok) }
        // A late activation and deactivation never write a second time.
        ctrl.activateServer(field)
        ctrl.deactivateServer(field)
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        precondition(field.inserts.count == (writes ? 1 : 0))
        guard back, hand == .none else { continue }
        // With switching back on, the failure returned to ABC; 重新填入 switches again and
        // takes the same moment.
        precondition(IMKTestEnvironment.currentSource == Self.abcID)
        let again = UUID()
        precondition(send(IMKRequest(operation: .prepare, session: again, pid: 101, bundle: host, switchBack: back)).ok)
        IMKTestEnvironment.activate = {
          ctrl.activateServer(field)
          Thread.sleep(forTimeInterval: 0.0015)
          ctrl.deactivateServer(field)
        }
        let retried = exchange(IMKRequest(operation: .commit, session: again, text: "固定短句")) {
          bridge.activationTimer?.perform()
        }
        precondition(retried.ok && retried.reason == "inserted" && field.inserts == ["固定短句"], "重新填入: \(retried)")
      }
    }
    // V2.1-PAL-41: an activation that arrives in a selection gap, while the person's source is being
    // selected again, and is taken back at once gets no insert at its deactivation: Safari on 27.3.1
    // dropped such a write unseen (VM, 2.1.0 (52), p255). The tries go on with the shipped numbers:
    // after an early gap the next try writes once with the ordinary receipt; after the last gap the
    // last try finds no field and the commit fails, which shows the card with the text.
    do {
      SelectionTries.count = SelectionTries.shipped
      defer { SelectionTries.count = 1 }
      let logs = SquirrelApp.userDir.appending(components: "developer-gap", "Developer")
      try? FileManager.default.removeItem(at: logs.deletingLastPathComponent())
      try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
      try Data("{\"logs\": true}".utf8).write(to: logs.appending(component: "recording.json"))
      DeveloperFiles.shared = DeveloperFiles(root: logs)
      defer { DeveloperFiles.shared = nil; try? FileManager.default.removeItem(at: logs.deletingLastPathComponent()) }
      func logText() -> String {
        DeveloperFiles.shared?.flush(wait: true)
        let folder = logs.appending(component: "Logs")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.map { (try? String(contentsOf: folder.appending(component: $0), encoding: .utf8)) ?? "" }.joined()
      }
      let refusal = "not written: selection_gap"
      // The gap after try 1, and the gap after try 3, the last one: try 4 follows it.
      for gap in [1, SelectionTries.shipped - 1] {
        for back in [false, true] {
          reset()
          let before = logText().components(separatedBy: refusal).count
          let host = "test.editor", m = Self.squirrelHansID
          let label = "gap \(gap), back \(back)"
          IMKTestEnvironment.target = (101, host)
          IMKTestEnvironment.currentSource = Self.abcID
          let field = IMKTextInput()
          field.bundle = host
          field.selection = NSRange(location: 4, length: 0)
          field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
          field.advanceOnInsert = true
          let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
          defer { ctrl.deactivateServer(field) }
          let id = UUID()
          precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host, switchBack: back)).ok)
          var switches = [String](), selections = 0, returns = 0, insertsAtGap: [String]? = nil
          func later(_ delay: TimeInterval, _ work: @escaping () -> Void) {
            RunLoop.main.add(Timer(timeInterval: delay, repeats: false) { _ in work() }, forMode: .common)
          }
          IMKTestEnvironment.onSelectSource = { source in
            switches.append(source)
            if source.hasPrefix(Self.momongaPrefix) {
              selections += 1
              // After the early gap the next try gets the field and keeps it.
              if gap < SelectionTries.shipped - 1, selections == gap + 1 { later(0.005) { ctrl.activateServer(field) } }
            } else if source == Self.abcID {
              returns += 1
              guard returns == gap else { return }
              // Activated and taken back within a millisecond, 10 ms into the gap (p255: 11.5 ms).
              later(0.010) {
                ctrl.activateServer(field)
                ctrl.deactivateServer(field)
                insertsAtGap = field.inserts
              }
            }
          }
          defer { IMKTestEnvironment.onSelectSource = nil }
          let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {}
          let settle = Date().addingTimeInterval(0.3)
          while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
          precondition(insertsAtGap == [], "\(label): written at the gap's deactivation \(String(describing: insertsAtGap))")
          precondition(logText().components(separatedBy: refusal).count == before + 1, "\(label): no refusal line")
          if gap < SelectionTries.shipped - 1 {
            // The next try writes once, with the ordinary path's receipt.
            precondition(result.ok && result.reason == "inserted" && field.inserts == ["固定短句"], "\(label): \(result) \(field.inserts)")
            let expected = Array(repeating: [m, Self.abcID], count: gap).flatMap { $0 } + [m] + (back ? [Self.abcID] : [])
            precondition(switches == expected, "\(label): \(switches)")
          } else {
            // The last try finds no field: a failure, never ok, nothing written. The app shows the
            // card with the text for it (DictationCoordinator.draftTitle, activation_tries).
            precondition(!result.ok && result.reasonDetail == "activation_tries" && field.inserts.isEmpty,
                         "\(label): \(result) \(field.inserts)")
            precondition(["no_client", "focus_changed"].contains(result.reason), "\(label): \(result)")
            // As after any failed series of tries: back on the person's source only with 切回 on.
            precondition(result.previousInputSource == Self.abcID
                         && IMKTestEnvironment.currentSource == (back ? Self.abcID : m),
                         "\(label): \(result) on \(IMKTestEnvironment.currentSource)")
            let series = Array(repeating: [m, Self.abcID], count: SelectionTries.shipped - 1).flatMap { $0 } + [m]
            precondition(switches == series + (back ? [Self.abcID] : []), "\(label): \(switches)")
          }
          precondition(bridge.session == nil, label)
          // A later activation and deactivation never write either.
          ctrl.activateServer(field)
          ctrl.deactivateServer(field)
          RunLoop.main.run(until: Date().addingTimeInterval(0.04))
          precondition(field.inserts.count == (gap < SelectionTries.shipped - 1 ? 1 : 0), label)
        }
      }
    }

    // V2.1-PAL-44: a gap's own selection of the person's source whose notice comes only after the
    // next try selected 小飞鼠 again (MacBook 27.0.1, 2.1.0 (55), System Settings › 键盘 behind: the
    // main queue was held up) is ours, not the person's: the try goes on and writes once. Taken
    // once and only for that source; the person's real changes still end the dictation, and a
    // source that really stayed on the person's never gets a write.
    do {
      SelectionTries.count = SelectionTries.shipped
      defer { SelectionTries.count = 1 }
      let logs = SquirrelApp.userDir.appending(components: "developer-late", "Developer")
      try? FileManager.default.removeItem(at: logs.deletingLastPathComponent())
      try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
      try Data("{\"logs\": true}".utf8).write(to: logs.appending(component: "recording.json"))
      DeveloperFiles.shared = DeveloperFiles(root: logs)
      defer { DeveloperFiles.shared = nil; try? FileManager.default.removeItem(at: logs.deletingLastPathComponent()) }
      func logText() -> String {
        DeveloperFiles.shared?.flush(wait: true)
        let folder = logs.appending(component: "Logs")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.map { (try? String(contentsOf: folder.appending(component: $0), encoding: .utf8)) ?? "" }.joined()
      }
      let late = "the gap's own selection notice came late"
      let pinyin = "com.apple.inputmethod.SCIM.ITABC"
      // late: the gap's notice comes in try 2, reading ABC before 小飞鼠 shows.
      // consumed: it came in the gap; a second ABC notice in try 2 is the person's.
      // stayed: in try 2 the source really is ABC: nothing written.
      // person: in try 2 the person picks another source.
      for variant in ["late", "consumed", "stayed", "person"] {
        reset()
        let before = logText().components(separatedBy: late).count
        let host = "test.editor"
        IMKTestEnvironment.target = (101, host)
        IMKTestEnvironment.currentSource = Self.abcID
        let field = IMKTextInput()
        field.bundle = host
        field.selection = NSRange(location: 4, length: 0)
        field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
        field.advanceOnInsert = true
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
        defer { ctrl.deactivateServer(field) }
        // Another app's field the input method serves in the background, as System Settings'
        // Keyboard pane did. Without a dictation looking for its field it may be read.
        let paneField = IMKTextInput()
        paneField.bundle = "com.apple.Keyboard-Settings.extension"
        let pane = SquirrelInputController(server: nil, delegate: nil, client: paneField)!
        pane.activateServer(paneField)
        defer { pane.deactivateServer(paneField) }
        precondition(bridge.allowsContextRead(pane), "\(variant): no dictation, no read")
        let id = UUID()
        precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host, switchBack: true)).ok)
        var selections = 0, gapReads: [Bool] = []
        func later(_ delay: TimeInterval, _ work: @escaping () -> Void) {
          RunLoop.main.add(Timer(timeInterval: delay, repeats: false) { _ in work() }, forMode: .common)
        }
        IMKTestEnvironment.onSelectSource = { source in
          if source.hasPrefix(Self.momongaPrefix) {
            selections += 1
            // While the dictation looks for its field, another app's field is not read.
            if selections == 1 { gapReads.append(bridge.allowsContextRead(pane)) }
            guard selections == 2 else { return }
            later(0.001) {
              switch variant {
              case "person": IMKTestEnvironment.currentSource = pinyin
              default: IMKTestEnvironment.currentSource = Self.abcID
              }
              bridge.inputSourceDidChange()
              if variant == "late" || variant == "consumed" { IMKTestEnvironment.currentSource = source }
            }
            later(0.006) { ctrl.activateServer(field) }
            // Not even the dictation's own field while its commit waits (V2.1-PAL-50).
            if variant == "late" { later(0.010) { gapReads.append(bridge.allowsContextRead(ctrl)) } }
          } else if source == Self.abcID, variant == "consumed" {
            // The gap's notice in the gap, where it is expected.
            later(0.001) { bridge.inputSourceDidChange() }
          }
        }
        defer { IMKTestEnvironment.onSelectSource = nil }
        let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {}
        let settle = Date().addingTimeInterval(0.3)
        while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        precondition(gapReads == (variant == "late" ? [false, false] : [false]), "\(variant): context reads \(gapReads)")
        let logged = logText().components(separatedBy: late).count - before
        if variant == "late" {
          precondition(result.ok && result.reason == "inserted" && field.inserts == ["固定短句"], "\(variant): \(result) \(field.inserts)")
          precondition(logged == 1, "\(variant): no log line")
        } else {
          precondition(!result.ok && result.reasonDetail == "input_source_changed" && field.inserts.isEmpty,
                       "\(variant): \(result) \(field.inserts)")
          precondition(logged == (variant == "stayed" ? 1 : 0), "\(variant): \(logged) log lines")
        }
        precondition(selections == 2 && bridge.session == nil, "\(variant): \(selections) selections")
        precondition(bridge.allowsContextRead(pane), "\(variant): no read after the dictation")
      }
      // V2.1-PAL-50: while recording, the dictation's own field may be read; from the commit until its
      // answer no field is, so the write never waits behind an optional read; afterwards it may again.
      do {
        reset()
        let host = "test.editor"
        IMKTestEnvironment.target = (101, host)
        IMKTestEnvironment.currentSource = Self.squirrelHansID
        let field = IMKTextInput()
        field.bundle = host
        field.selection = NSRange(location: 4, length: 0)
        field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
        field.advanceOnInsert = true
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
        ctrl.activateServer(field)
        defer { field.hook = nil; ctrl.deactivateServer(field) }
        let id = UUID()
        precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host)).ok)
        precondition(bridge.allowsContextRead(ctrl), "recording: the dictation's own field not readable")
        var during: [Bool] = []
        field.hook = { op in if op == "insert" { during.append(bridge.allowsContextRead(ctrl)) } }
        let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {}
        field.hook = nil
        precondition(result.ok && result.reason == "inserted" && during == [false], "PAL-50: \(result) \(during)")
        precondition(bridge.session == nil && bridge.allowsContextRead(ctrl), "PAL-50: no read after the commit")
      }
      // V2.1-PAL-52, developer log only: a call into the app that takes over 20 ms gets one line with its
      // name, the app and whether a commit waits; a step of an activation over 5 ms gets one; while a
      // commit waits, a main thread held over 40 ms gets one. Fast calls and steps log nothing.
      do {
        reset()
        let host = "test.editor"
        IMKTestEnvironment.target = (101, host)
        IMKTestEnvironment.currentSource = Self.squirrelHansID
        let field = IMKTextInput()
        field.bundle = host
        field.selection = NSRange(location: 4, length: 0)
        field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
        field.advanceOnInsert = true
        func count(_ needle: String) -> Int { logText().components(separatedBy: needle).count - 1 }
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
        let bundleSteps = count("prepare client: bundle took "), activations = count("activateServer took ")
        let bundleCalls = count("client call bundleIdentifier ")
        field.hook = { op in if op == "bundle" { usleep(30_000) } }
        ctrl.activateServer(field)
        field.hook = nil
        defer { field.hook = nil; ctrl.deactivateServer(field) }
        precondition(count("prepare client: bundle took ") == bundleSteps + 1 && count("activateServer took ") == activations + 1,
                     "PAL-52: no step lines for a slow activation")
        precondition(count("client call bundleIdentifier ") == bundleCalls + 1, "PAL-52: no client call line for the bundle")
        let calls = count("client call selectedRange ")
        _ = ctrl.dictationSelectedRange
        precondition(count("client call selectedRange ") == calls, "PAL-52: a fast call logged")
        field.hook = { op in if op == "selected" { usleep(30_000) } }
        _ = ctrl.dictationSelectedRange
        field.hook = nil
        precondition(count("client call selectedRange ") == calls + 1 && count(", test.editor, during commit no") >= 1,
                     "PAL-52: no line for a slow call outside a commit")
        let id = UUID()
        precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host)).ok)
        let stalls = count("main thread stalled "), inCommit = count(", test.editor, during commit yes")
        field.hook = { op in if op == "insert" { usleep(60_000) } }
        let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {}
        field.hook = nil
        let settle = Date().addingTimeInterval(0.05)
        while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        precondition(result.ok && result.reason == "inserted" && field.inserts == ["固定短句"], "PAL-52: \(result)")
        precondition(count(", test.editor, during commit yes") == inCommit + 1, "PAL-52: no line for the slow write")
        precondition(count("main thread stalled ") >= stalls + 1, "PAL-52: no stall line during the commit")
        precondition(count("main thread stalled ") == count("IMK entry returned"), "PAL-52: a stall line without its IMK entry")
        let firsts = count("first IMK entry after the stall: recognizedEvents, ")
        _ = ctrl.recognizedEvents(field)
        _ = ctrl.recognizedEvents(field)
        precondition(count("first IMK entry after the stall: recognizedEvents, ") == firsts + 1, "PAL-52: no first entry after the stall")
        let idle = count("main thread stalled ")
        usleep(60_000)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        precondition(count("main thread stalled ") == idle, "PAL-52: a stall line outside a commit")
        // A slow key is timed only while a dictation is on.
        func key(_ code: Int, _ characters: String) -> NSEvent {
          NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0, context: nil,
                           characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                           keyCode: UInt16(code))!
        }
        func slowKeys() {
          field.hook = { _ in usleep(6_000) }
          _ = ctrl.handle(key(kVK_ANSI_A, "a"), client: field)
          _ = ctrl.handle(key(kVK_Escape, "\u{1B}"), client: field)
          field.hook = nil
        }
        let keys = count("handle took ")
        slowKeys()
        precondition(count("handle took ") == keys, "PAL-52: a key timed without a dictation")
        precondition(send(IMKRequest(operation: .prepare, session: UUID(), pid: 101, bundle: host)).ok)
        slowKeys()
        precondition(count("handle took ") > keys, "PAL-52: a slow key during a dictation not timed")
        reset()
      }
    }

    // V2.1-PAL-53 (replaces V2.1-PAL-46's "never write at a deactivation"): what failed in 2.1.0 (55)
    // and (57) trial 162 was counting a write at a deactivation as delivered with nothing to confirm it.
    // Now the field macOS takes back gets the text with the ordinary path's receipt, taken on that same
    // client before it is let go: delivered only when the text arrived; otherwise the card that can't
    // confirm, with the text, and no later try writes again. A caret that can't be read gets no write.
    // V2.1-PAL-45: after another client's activation during the commit, a write nothing confirms
    // answers insert_unconfirmed, the card that can't confirm; one shown absent fails. Activations
    // before the commit's first selection don't count.
    do {
      SelectionTries.count = SelectionTries.shipped
      defer { SelectionTries.count = 1 }
      let logs = SquirrelApp.userDir.appending(components: "developer-other", "Developer")
      try? FileManager.default.removeItem(at: logs.deletingLastPathComponent())
      try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
      try Data("{\"logs\": true}".utf8).write(to: logs.appending(component: "recording.json"))
      DeveloperFiles.shared = DeveloperFiles(root: logs)
      defer { DeveloperFiles.shared = nil; try? FileManager.default.removeItem(at: logs.deletingLastPathComponent()) }
      func logText() -> String {
        DeveloperFiles.shared?.flush(wait: true)
        let folder = logs.appending(component: "Logs")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.map { (try? String(contentsOf: folder.appending(component: $0), encoding: .utf8)) ?? "" }.joined()
      }
      let noticed = "another client activated during the commit: "
      // brief: the field is activated and taken back at once, nothing else (the 231 VM writes); its caret
      //   moves by the text: delivered.
      // trial162: the same, but the client takes the text and its caret stays where it was (162: the
      //   sheet's service activated only after the write): the card, one write, no second.
      // elsewhere: the same, but its caret goes somewhere that says nothing: the card, one write.
      // unreadable: the same, but the client gives no caret: nothing written, the tries go on and fail.
      // behind: r52's save sheet: the document behind the sheet is taken back at once, takes the text and
      //   shows it; then the sheet's service activates: delivered, the text in the document once.
      // nestedSettle: the field is taken back before it settles and its caret read runs nested events
      //   in which the settle comes due: the deactivation writes once.
      // nestedWrite: taken back before it settles; inside the caret read the settled activation's
      //   callback runs, so the ordinary path reaches its write and stands aside: one write, at the deactivation.
      // nestedResume: the same, but the caret then reads as nothing: no write there; the ordinary path
      //   goes on as for any field lost before its write, finds none, and the commit fails with the card.
      // sheet: p261 t2's order. The field activates, the sheet's service activates with no
      //   deactivation of the field between, try 1 ends, the gap's field is taken back at once,
      //   and try 2's field is activated and taken back after 4 ms.
      // settles: sheet, then try 3's field stays, takes the insert and its caret doesn't move.
      // unconfirmed: sheet, then try 3's field stays and its caret goes somewhere that says nothing.
      // pane: 55/126's shape. The field activates, the Keyboard pane right after, the field is
      //   taken back while it settles; try 2's field stays and gets the ordinary insert.
      // before: the pane activates during the recording; try 1's field stays with a caret that says
      //   nothing: the ordinary unverified answer, as without any other client.
      for variant in ["brief", "trial162", "elsewhere", "unreadable", "behind", "nestedSettle", "nestedWrite", "nestedResume",
                      "sheet", "settles", "unconfirmed", "pane", "before"] {
        reset()
        let before = logText().components(separatedBy: noticed).count
        let writtenBefore = logText().components(separatedBy: "written at deactivation").count
        let host = "test.editor"
        IMKTestEnvironment.target = (101, host)
        IMKTestEnvironment.currentSource = Self.abcID
        let field = IMKTextInput()
        field.bundle = host
        field.selection = NSRange(location: 4, length: 0)
        field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
        field.advanceOnInsert = true
        if ["trial162", "elsewhere", "settles", "unconfirmed", "before"].contains(variant) { field.advanceOnInsert = false }
        if ["elsewhere", "unconfirmed", "before"].contains(variant) {
          field.onInsert = { [unowned field] _, _ in field.selection = NSRange(location: 0, length: 0) }
        }
        if variant == "unreadable" { field.selection = .empty }
        if variant == "behind" { field.document = "abcd" }
        let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
        let otherField = IMKTextInput()
        otherField.bundle = variant == "pane" || variant == "before"
          ? "com.apple.Keyboard-Settings.extension" : "com.apple.appkit.xpc.openAndSavePanelService"
        otherField.advanceOnInsert = true
        let other = SquirrelInputController(server: nil, delegate: nil, client: otherField)!
        defer { ctrl.deactivateServer(field); other.deactivateServer(otherField) }
        func later(_ delay: TimeInterval, _ work: @escaping () -> Void) {
          RunLoop.main.add(Timer(timeInterval: delay, repeats: false) { _ in work() }, forMode: .common)
        }
        // The deactivation's caret read waits for the app, which runs the event loop meanwhile.
        var deactivating = false, spun = false
        func takeBack() {
          deactivating = true
          ctrl.deactivateServer(field)
          deactivating = false
        }
        if variant.hasPrefix("nested") {
          field.hook = { [unowned field] op in
            guard op == "selected", deactivating, !spun else { return }
            spun = true
            if variant == "nestedSettle" {
              let until = Date().addingTimeInterval(0.06)
              while Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002)) }
            } else if let callback = bridge.activationCallback {
              // What a settle that came due during the read would run next: the ordinary path.
              bridge.clearActivationWait()
              callback(ctrl)
            }
            if variant == "nestedResume" { field.selection = .empty }
          }
        }
        defer { field.hook = nil }
        let id = UUID()
        precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host, switchBack: true)).ok)
        if variant == "before" {
          other.activateServer(otherField)
          other.deactivateServer(otherField)
        }
        let sheetLike = ["sheet", "settles", "unconfirmed"].contains(variant)
        var selections = 0, returns = 0
        IMKTestEnvironment.onSelectSource = { source in
          if source.hasPrefix(Self.momongaPrefix) {
            selections += 1
            switch (variant, selections) {
            case ("brief", _), ("trial162", _), ("elsewhere", _), ("unreadable", _):
              later(0.003) { ctrl.activateServer(field); ctrl.deactivateServer(field) }
            case ("nestedSettle", 1), ("nestedWrite", 1), ("nestedResume", 1):
              later(0.003) { ctrl.activateServer(field) }
              later(0.010) { takeBack() }
            case ("behind", _):
              later(0.003) { ctrl.activateServer(field) }
              later(0.008) { ctrl.deactivateServer(field) }
              later(0.014) { other.activateServer(otherField) }
            case (_, 1) where sheetLike:
              later(0.001) { ctrl.activateServer(field) }
              later(0.017) { other.activateServer(otherField) }
            case (_, 2) where sheetLike:
              later(0.003) { ctrl.activateServer(field) }
              later(0.007) { ctrl.deactivateServer(field) }
            case ("settles", 3), ("unconfirmed", 3), ("before", 1):
              later(0.003) { ctrl.activateServer(field) }
            case ("pane", 1):
              later(0.001) { ctrl.activateServer(field) }
              later(0.003) { other.activateServer(otherField) }
              later(0.008) { ctrl.deactivateServer(field) }
            case ("pane", 2):
              later(0.003) { ctrl.activateServer(field) }
            default: break
            }
          } else if source == Self.abcID, sheetLike {
            returns += 1
            guard returns == 1 else { return }
            later(0.004) {
              other.deactivateServer(otherField)
              ctrl.activateServer(field)
              ctrl.deactivateServer(field)
            }
          }
        }
        defer { IMKTestEnvironment.onSelectSource = nil }
        let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {}
        let settle = Date().addingTimeInterval(0.3)
        while Date() < settle { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        let noticedCount = logText().components(separatedBy: noticed).count - before
        precondition(otherField.inserts.isEmpty, "\(variant): written into the other client")
        let quiet = ["brief", "trial162", "elsewhere", "unreadable", "behind", "before"].contains(variant) || variant.hasPrefix("nested")
        precondition(noticedCount == (quiet ? 0 : 1), "\(variant): \(noticedCount) notices")
        switch variant {
        case "brief", "behind", "nestedSettle", "nestedWrite":
          // Written at the deactivation and confirmed there; the tries stop.
          precondition(result.ok && result.reason == "inserted" && field.inserts == ["固定短句"] && selections == 1,
                       "\(variant): \(result) \(field.inserts), \(selections) selections")
          let writtenThere = logText().components(separatedBy: "written at deactivation").count - writtenBefore
          precondition(writtenThere == 1, "\(variant): \(writtenThere) writes at a deactivation")
          if variant.hasPrefix("nested") { precondition(spun, "\(variant): the read never ran nested events") }
        case "nestedResume":
          // Nothing written anywhere; the ordinary path answered: never ok, the card shows the text.
          precondition(!result.ok && field.inserts.isEmpty && spun, "\(variant): \(result) \(field.inserts)")
          precondition(logText().components(separatedBy: "written at deactivation").count == writtenBefore, "\(variant): written at the deactivation")
          if variant == "behind" { precondition(field.document == "abcd固定短句", "\(variant): \(field.document ?? "-")") }
        case "trial162", "elsewhere":
          // Written once and not confirmed: the card that can't confirm, with the text; the tries stop.
          let detail = variant == "trial162" ? "deactivation_caret_unchanged" : "deactivation_unverified"
          precondition(!result.ok && result.reason == "insert_unconfirmed" && result.reasonDetail == detail
                       && field.inserts == ["固定短句"] && selections == 1, "\(variant): \(result) \(field.inserts), \(selections) selections")
        case "unreadable", "sheet":
          // No try holds the field and nothing is written: never ok, the card shows the text.
          precondition(!result.ok && result.reasonDetail == "activation_tries" && field.inserts.isEmpty,
                       "\(variant): \(result) \(field.inserts)")
        case "settles":
          precondition(!result.ok && result.reason == "insert_unconfirmed" && result.reasonDetail == "caret_unchanged"
                       && field.inserts == ["固定短句"], "\(variant): \(result) \(field.inserts)")
        case "unconfirmed":
          precondition(!result.ok && result.reason == "insert_unconfirmed"
                       && result.reasonDetail == "other_client_unverified(com.apple.appkit.xpc.openAndSavePanelService)"
                       && field.inserts == ["固定短句"], "\(variant): \(result) \(field.inserts)")
        case "pane":
          precondition(result.ok && result.reason == "inserted" && field.inserts == ["固定短句"] && selections == 2,
                       "\(variant): \(result) \(field.inserts), \(selections) selections")
        default:
          precondition(result.ok && result.reason == "inserted_unverified" && field.inserts == ["固定短句"] && selections == 1,
                       "\(variant): \(result) \(field.inserts), \(selections) selections")
        }
        precondition(bridge.session == nil, "\(variant): session left")
        // After a write of any outcome, nothing of this dictation is written again.
        let written = field.inserts.count
        ctrl.activateServer(field)
        ctrl.deactivateServer(field)
        ctrl.activateServer(field)
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        precondition(field.inserts.count == written, "\(variant): written again")
      }
    }

    // V2.1-PAL-47: 重新填入 with 小飞鼠 selected while another client took the last activation after the
    // recording began (test MacBook, 2.1.0 (57): System Settings › 键盘 behind refused 26 of 30 first
    // retries). That client is never bound; the dictation waits for its own field. pane: the field
    // comes back and holds: one verified insert. spotlight: it never comes back: a failure, nothing
    // written anywhere. sheet / sheetElsewhere: the field comes back behind a sheet and the text shows
    // nowhere: the card (missing, or can't confirm), never delivered.
    for variant in ["pane", "spotlight", "sheet", "sheetElsewhere"] {
      reset()
      let host = "test.editor"
      IMKTestEnvironment.target = (101, host)
      IMKTestEnvironment.currentSource = Self.squirrelHansID
      let field = IMKTextInput()
      field.bundle = host
      field.selection = NSRange(location: 4, length: 0)
      field.rect = NSRect(x: 40, y: 120, width: 1, height: 18)
      field.advanceOnInsert = variant == "pane"
      if variant == "sheetElsewhere" {
        field.onInsert = { [unowned field] _, _ in field.selection = NSRange(location: 0, length: 0) }
      }
      let otherField = IMKTextInput()
      otherField.bundle = variant == "pane" ? "com.apple.Keyboard-Settings.extension"
        : variant == "spotlight" ? "com.apple.Spotlight" : "com.apple.appkit.xpc.openAndSavePanelService"
      otherField.advanceOnInsert = true
      let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
      let other = SquirrelInputController(server: nil, delegate: nil, client: otherField)!
      defer { ctrl.deactivateServer(field); other.deactivateServer(otherField) }
      ctrl.activateServer(field)
      let started = ProcessInfo.processInfo.systemUptime
      RunLoop.main.run(until: Date().addingTimeInterval(0.005))
      // The pane activates while the field is active; a panel or sheet takes the field first.
      if variant != "pane" { ctrl.deactivateServer(field) }
      other.activateServer(otherField)
      let id = UUID()
      let prep = send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host, recordingStarted: started))
      precondition(prep.ok, "\(variant): \(prep)")
      let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {
        if variant != "spotlight" { ctrl.activateServer(field) }
      }
      precondition(otherField.inserts.isEmpty, "\(variant): written into \(otherField.bundle)")
      switch variant {
      case "pane":
        precondition(result.ok && result.reason == "inserted" && field.inserts == ["固定短句"] && result.otherClient == nil,
                     "\(variant): \(result) \(field.inserts)")
      case "spotlight":
        // The failure names the other client for the developer log (V2.1-PAL-51).
        precondition(!result.ok && result.reason == "focus_changed" && field.inserts.isEmpty
                     && result.otherClient == "com.apple.Spotlight", "\(variant): \(result) \(field.inserts)")
      case "sheet":
        precondition(!result.ok && result.reason == "insert_unconfirmed" && result.reasonDetail == "caret_unchanged"
                     && field.inserts == ["固定短句"], "\(variant): \(result) \(field.inserts)")
      default:
        precondition(!result.ok && result.reason == "insert_unconfirmed"
                     && result.reasonDetail == "other_client_unverified(com.apple.appkit.xpc.openAndSavePanelService)"
                     && field.inserts == ["固定短句"], "\(variant): \(result) \(field.inserts)")
      }
      precondition(bridge.session == nil, "\(variant): session left")
    }

    // The checks below start from the shared editor.
    reset()
    original.activateServer(a)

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

    // V2.1-LT-1: keys while live text shows. Return, the navigation and the
    // function keys belong to it while its dictation runs; every other key ends it as before.
    func ltKey(_ code: Int, _ characters: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
      NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0,
        context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
        keyCode: UInt16(code))!
    }
    let ltFunctionKeys = [ltKey(kVK_F5, "\u{F708}"), ltKey(kVK_F12, "\u{F70F}"), ltKey(179, ""),
                        ltKey(kVK_VolumeUp, ""), ltKey(kVK_Help, "\u{F746}"), ltKey(kVK_JIS_Eisu, "")]
    let ltKept = [ltKey(kVK_Return, "\r"), ltKey(kVK_ANSI_KeypadEnter, "\u{3}"), ltKey(kVK_Tab, "\t"),
                ltKey(kVK_Return, "\r", .shift), ltKey(kVK_LeftArrow, "\u{F702}"), ltKey(kVK_RightArrow, "\u{F703}"),
                ltKey(kVK_UpArrow, "\u{F700}"), ltKey(kVK_DownArrow, "\u{F701}"), ltKey(kVK_Home, "\u{F729}"),
                ltKey(kVK_End, "\u{F72B}"), ltKey(kVK_PageUp, "\u{F72C}"), ltKey(kVK_PageDown, "\u{F72D}")]
    let ltInterrupting = [ltKey(kVK_ANSI_A, "a"), ltKey(kVK_ANSI_1, "1"), ltKey(kVK_ANSI_Period, "."), ltKey(kVK_Space, " "),
                        ltKey(kVK_Delete, "\u{7F}"), ltKey(kVK_ForwardDelete, "\u{F728}"), ltKey(kVK_Escape, "\u{1B}"),
                        ltKey(kVK_Return, "\r", .option), ltKey(kVK_Return, "\r", .control), ltKey(kVK_LeftArrow, "\u{F702}", .option)]
    // Every key is checked before the run fails, so a failure lists all the keys that break.
    var ltBroken: [String] = []
    for (events, outcome) in [(ltFunctionKeys, "keep"), (ltKept, "keep"), (ltInterrupting, "interrupt")] {
      for event in events {
        reset()
        original.activateServer(a)
        a.marks = []
        a.inserts = []
        let id = UUID()
        precondition(prepare(id).ok)
        preview(id)
        let current = bridge.session!
        let handled = original.handle(event, client: a)
        let label = "\(outcome) key \(event.keyCode) flags \(event.modifierFlags.rawValue)"
        switch outcome {
        case "keep": if !handled { ltBroken.append("\(label): reached the app") }
        default: if !a.marks.contains("") { ltBroken.append("\(label): live text left") }
        }
        if outcome == "interrupt" {
          if current.focusLostDetail != "focus_lost_key_interrupt" || commit(id).ok { ltBroken.append("\(label): not ended") }
        } else if a.marks != ["初稿"] || current.focusLost {
          ltBroken.append("\(label): live text cleared")
        } else if !commit(id).ok || a.inserts != ["完成"] {
          // Nothing cleared the live text, and the final text arrives once.
          ltBroken.append("\(label): final text \(a.inserts)")
        }
        // A letter starts a composition; leaving the field ends it before the next round.
        original.deactivateServer(a)
      }
    }
    precondition(ltBroken.isEmpty, "Keys during live text: \(ltBroken)")
    // Once the session has ended, Return reaches the app.
    reset()
    original.activateServer(a)
    let ltEnded = UUID()
    precondition(prepare(ltEnded).ok)
    preview(ltEnded)
    bridge.end(bridge.session!)
    precondition(!original.handle(ltKey(kVK_Return, "\r"), client: a), "Return taken after the session ended")
    // A recognition that is stuck keeps no key: after a minute without a request Return ends the live text.
    reset()
    original.activateServer(a)
    let ltStuck = UUID()
    precondition(prepare(ltStuck).ok)
    preview(ltStuck)
    let ltHold = Self.liveTextHold
    Self.liveTextHold = 0
    precondition(!original.handle(ltKey(kVK_Return, "\r"), client: a) && a.marks.last == "", "Stuck live text kept Return")
    Self.liveTextHold = ltHold
    precondition(bridge.session?.focusLostDetail == "focus_lost_key_interrupt" && !commit(ltStuck).ok)

    // Stand-ins for the two web-editor cases after live text (no change to the insert path).
    // 1. Focus moves inside the page: the editor finished the composition itself, reports no
    //    mark, no selection and no caret, and nothing deactivates the input method.
    //    Today: non_editable / no_editable_range after the wait; nothing is written.
    reset()
    let ltPage = IMKTextInput()
    let ltPageController = SquirrelInputController(server: nil, delegate: nil, client: ltPage)!
    ltPageController.activateServer(ltPage)
    let ltMoved = UUID()
    precondition(prepare(ltMoved).ok)
    preview(ltMoved)
    ltPage.selection = NSRange(location: NSNotFound, length: 0)
    ltPage.rect = .zero
    let ltLost = exchange(IMKRequest(operation: .commit, session: ltMoved, text: "完成")) {
      bridge.activationTimer?.perform()
    }
    precondition(!ltLost.ok && ltLost.reason == "non_editable" && ltLost.reasonDetail == "no_editable_range", "\(ltLost)")
    precondition(ltPage.inserts.isEmpty && ltPage.marks.first == "初稿")
    ltPageController.deactivateServer(ltPage)
    // 2. The editor finished the composition, then the caret came back after it: the mark is
    //    gone, the selection is valid. Today the final text goes in at the caret with no
    //    replacement range, so an editor that kept the live text now holds both (pinned, V2.1-LT-4).
    reset()
    let ltBack = IMKTextInput()
    ltBack.advanceOnInsert = true
    let ltBackController = SquirrelInputController(server: nil, delegate: nil, client: ltBack)!
    ltBackController.activateServer(ltBack)
    let ltReturned = UUID()
    precondition(prepare(ltReturned).ok)
    preview(ltReturned)
    ltBack.selection = NSRange(location: 1 + "初稿".utf16.count, length: 0)
    var finalRange: NSRange?
    ltBack.onInsert = { _, range in finalRange = range }
    precondition(commit(ltReturned).ok && ltBack.inserts == ["完成"])
    precondition(finalRange?.location == NSNotFound, "The final text replaced a range: \(String(describing: finalRange))")
    ltBackController.deactivateServer(ltBack)

    // TIS can change without a deactivation. Switching back must not revive
    // the old preview or take ownership of the user's new source.
    for source in [Self.abcID, Self.momongaIDs[1], "test.user"] {
      for roundTrip in [true, false] {
        reset()
        original.activateServer(a)
        let id = UUID()
        precondition(prepare(id).ok)
        let token = preview(id)
        let current = bridge.session!
        let before = a.inserts
        bridge.inputSourceDidChange()
        precondition(current.visiblePreviewID == token)
        IMKTestEnvironment.currentSource = source
        bridge.inputSourceDidChange()
        if roundTrip {
          IMKTestEnvironment.currentSource = Self.squirrelHansID
          bridge.inputSourceDidChange()
        }
        precondition(current.lostPreviewIDs == [token] && a.marks.last == "")
        precondition(commit(id).reason == "focus_changed" && a.inserts == before)
        precondition(IMKTestEnvironment.currentSource == (roundTrip ? Self.squirrelHansID : source))
      }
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
    // A withdrawn client can keep both a real-looking range and rectangle.
    // Its answers are irrelevant until the host explicitly resumes editing.
    for (host, client) in hosts {
      for during in [false, true] {
        for reactivate in [false, true] {
          reset()
          IMKTestEnvironment.target = (101, host)
          let field = IMKTextInput(), id = UUID()
          field.bundle = client
          field.selection = NSRange(location: 15, length: 0)
          field.rect = NSRect(x: 20, y: 300, width: 1, height: 17)
          field.advanceOnInsert = true
          let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
          defer { ctrl.deactivateServer(field) }
          ctrl.activateServer(field)
          if !during { ctrl.deactivateServer(field) }
          precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host)).ok)
          if during { ctrl.deactivateServer(field) }
          var staleQueries = 0
          field.hook = { _ in staleQueries += 1 }
          let result = exchange(IMKRequest(operation: .commit, session: id, text: "固定短句")) {
            if reactivate {
              field.hook = nil
              ctrl.activateServer(field)
            }
            bridge.activationTimer?.perform()
          }
          field.hook = nil
          precondition(staleQueries == 0 && result.ok == reactivate,
                       "Inactive client queried: \(host) during=\(during) reads=\(staleQueries) reply=\(result.reason)")
          precondition(field.inserts == (reactivate ? ["固定短句"] : []) && bridge.session == nil)
        }
      }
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
      // Another process in front counts as leaving. The preview waits and
      // only the final commit decides whether this field gets the text.
      let away = flags == 2
      precondition(fresh.hook == nil && reply.ok == (flags == 0 || away))
      precondition(fresh.marks == (away ? ["原稿"] : ["原稿", flags == 0 ? "新稿" : ""]) && fresh.inserts.isEmpty)
      if flags != 0 { precondition(reply.reason == (flags & 1 != 0 ? "secure_input" : "preview_deferred")) }
      controller.deactivateServer(fresh)
    }
    try bridge.checkFollowUp(original, replacement, a, b, reset: reset, prepare: prepare)
    let originalModes = IMKTestEnvironment.enabledMomongaSources
    let modes = SquirrelInstaller.InputMode.allCases.map(\.rawValue)
    precondition(modes == Self.momongaIDs)
    for source in modes + [Self.abcID, "test.previous"] {
      // A stale Spotlight proxy can survive an external source change.
      reset()
      IMKTestEnvironment.currentSource = source
      let overlay = IMKTextInput(), deferred = UUID()
      overlay.bundle = "com.apple.Spotlight"
      original.activateServer(overlay)
      let started = ProcessInfo.processInfo.systemUptime
      precondition(send(IMKRequest(operation: .prepare, session: deferred, pid: target.0,
                                   bundle: target.1, recordingStarted: started)).ok)
      precondition(bridge.session?.expectedClientBundle == (modes.contains(source) ? overlay.bundle : target.1))
      precondition(send(IMKRequest(operation: .restore, session: deferred)).ok)
      precondition(overlay.inserts.isEmpty && overlay.marks.isEmpty)

      // Activating another IME is only necessary if we started outside Momonga.
      // Wait for an actual successor when the old proxy disappears.
      for only in [true, false] {
        reset()
        let wasOurs = modes.contains(source)
        let selected = wasOurs ? source : (only ? modes[1] : modes[0])
        IMKTestEnvironment.currentSource = source
        IMKTestEnvironment.enabledMomongaSources = only ? [selected] : originalModes
        original.activateServer(a)
        let id = UUID()
        let prep = send(IMKRequest(operation: .prepare, session: id, pid: target.0,
                                   bundle: target.1, switchNow: false))
        precondition(prep.ok && prep.previousInputSource == source)
        original.deactivateServer(a)
        var switches = [String]()
        IMKTestEnvironment.onSelectSource = { switches.append($0) }
        let before = a.inserts
        var result = [IMKReply]()
        let request = IMKRequest(operation: .commit, session: id, text: "切换")
        bridge.testInjectRequest(request, socket: socket) { result.append($0) }
        precondition(result.isEmpty && a.inserts == before && switches == (wasOurs ? [] : [selected]))
        original.activateServer(a)
        precondition(result.isEmpty && a.inserts == before)
        let until = Date().addingTimeInterval(2)
        while (result.isEmpty || bridge.pendingRestore != nil) && Date() < until {
          RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(result.count == 1 && result[0].ok && a.inserts == before + ["切换"])
        precondition(switches == (wasOurs ? [] : [selected, source]))
        precondition(IMKTestEnvironment.currentSource == source)
        IMKTestEnvironment.enabledMomongaSources = originalModes
        IMKTestEnvironment.onSelectSource = nil
      }
    }
    reset()
    let previous = "test.previous", manual = "test.user"
    // Begin the next recording before IMK activates the new source. A pending
    // return to ABC belongs only to the exact borrowed mode, until observed.
    for borrowed in modes {
      for selected in modes {
        for observed in [false, true] {
          reset()
          IMKTestEnvironment.currentSource = borrowed
          bridge.performRestore(to: Self.abcID, from: borrowed)
          if observed { bridge.inputSourceDidChange() }
          IMKTestEnvironment.currentSource = selected
          let id = UUID()
          let reply = send(IMKRequest(operation: .prepare, session: id, pid: target.0, bundle: target.1))
          let expected = !observed && borrowed == selected ? Self.abcID : selected
          precondition(reply.ok && reply.previousInputSource == expected,
                       "Stale return source after manual switch: \(borrowed), \(selected), observed=\(observed)")
          precondition(send(IMKRequest(operation: .restore, session: id)).ok)
          precondition(IMKTestEnvironment.currentSource == expected)
        }
      }
    }
    // A delayed restore may only undo our own selection, even if ABC, Hant,
    // or another application became current during the response callback.
    for owned in modes {
      for late in [manual, Self.abcID, previous] + modes {
        for disabled in [false, true] {
          IMKTestEnvironment.enabledMomongaSources = originalModes
          let script = modes.first { $0 != owned }!
          if disabled { IMKTestEnvironment.enabledMomongaSources.remove(script) }
          IMKTestEnvironment.currentSource = late
          var switches = [String]()
          IMKTestEnvironment.onSelectSource = { switches.append($0) }
          bridge.performRestore(to: script, from: owned)
          let recover = !disabled && late == owned
          precondition(switches == (recover ? [script] : []))
          precondition(IMKTestEnvironment.currentSource == (recover ? script : late))
          IMKTestEnvironment.onSelectSource = nil
        }
      }
    }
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
        let borrowed = modes.first { $0 != previous }!
        IMKTestEnvironment.currentSource = borrowed
        bridge.performRestore(to: previous, from: borrowed)
        precondition(switches == (previous == Self.abcID ? [previous] : wanted.map { [$0] } ?? []))
        switches.removeAll()
        IMKTestEnvironment.currentSource = manual
        bridge.performRestore(to: previous, from: borrowed)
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
      precondition(response.isEmpty && current.checkedEditability)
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
  fileprivate func testForceMark() {
    sharedRimeAPI.set_option(session, "force_marked_text_for_direct_commit", true)
  }

  fileprivate func testPendingPinyin(_ probe: () -> Void) {
    sharedRimeAPI.set_option(session, "ascii_mode", false)
    for key in "xu".utf8 { precondition(sharedRimeAPI.process_key(session, Int32(key), 0)) }
    probe()
    precondition(String(cString: sharedRimeAPI.get_input(session)!) == "xu")
    sharedRimeAPI.clear_composition(session)
  }
}
