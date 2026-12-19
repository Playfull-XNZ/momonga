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
    a.advanceOnInsert = true
    b.advanceOnInsert = true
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
    // A live client and a caret can outlast the edit. Never report a silent
    // rejection as delivered, reissue the write, or switch sources to recover.
    for outcome in ["ignored", "detached", "cancelled", "secure", "replaced", "accepted", "delayed"] {
      reset()
      let field = IMKTextInput()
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
      let delivered = outcome == "accepted" || outcome == "delayed"
      let expected = delivered ? "inserted" : outcome == "secure" ? "secure_input" : "insert_unconfirmed"
      precondition(responses[0].reason == expected && responses[0].ok == delivered,
                   "post-dispatch \(outcome): \(responses[0])")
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
    // Safari can keep the same proxy and a valid selection when the editor
    // ignores every write. Count dispatched calls separately from DOM updates.
    enum WebEditor: CaseIterable { case ignoresPreview, displaysPreview, recovers, direct, geometryOnly }
    enum WebCommit: CaseIterable { case ignored, accepted, delayed, cleared, rolledBack, detached, secure }
    for clientBundle in ["com.apple.Safari", "com.apple.WebKit.WebContent"] {
      for mode in WebEditor.allCases {
        for outcome in WebCommit.allCases {
          reset()
          let safari = "com.apple.Safari"
          IMKTestEnvironment.target = (101, safari)
          let editor = IMKTextInput()
          editor.bundle = clientBundle
          let offset = mode == .displaysPreview ? 3 : 0
          let geometryOnly = mode == .geometryOnly
          let inline = mode != .direct && !geometryOnly
          editor.selection = geometryOnly ? .empty : NSRange(location: offset, length: 0)
          if geometryOnly { editor.rect = NSRect(x: 18, y: 22, width: 1, height: 18) }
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
          editor.hook = { operation in
            if operation == "length" { precondition(geometryOnly) }
            if operation == "preview", mode == .displaysPreview || (mode == .recovers && editor.marks.count > 1),
               let draft = editor.marks.last {
              editor.marked = NSRange(location: offset, length: draft.utf16.count)
              editor.selection = NSRange(location: offset + draft.utf16.count, length: 0)
            }
            guard operation == "insert" else { return }
            dispatches += 1
            let accept = {
              document = text
              editor.marked = .empty
              editor.selection = geometryOnly ? .empty : end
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
                editor.selection = geometryOnly ? .empty : NSRange(location: offset, length: 0)
              }
            case .cleared:
              editor.marked = .empty
              editor.selection = NSRange(location: offset, length: 0)
            case .detached: ctrl.deactivateServer(editor)
            case .secure: IMKTestEnvironment.secure = true
            }
          }
          let count = outcome == .ignored ? 27 : 2
          var previews = [IMKReply]()
          for n in 1...count where inline {
            let draft = n == count ? text : "测试\(n)"
            previews.append(send(IMKRequest(operation: .preview, session: id, text: draft)))
          }
          var replies = [IMKReply]()
          bridge.testInjectRequest(IMKRequest(operation: .commit, session: id, text: text), socket: socket) {
            replies.append($0)
          }
          let deadline = Date().addingTimeInterval(1)
          while replies.isEmpty && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
          precondition(replies.count == 1 && dispatches == 1 && bridge.session == nil)
          let delivered = outcome == .accepted || outcome == .delayed
          precondition(replies[0].ok == delivered && document == (delivered ? text : ""),
                       "Safari dispatch did not prove delivery: \(outcome), \(mode)")
          let expected = delivered ? "inserted" : outcome == .secure ? "secure_input" : "insert_unconfirmed"
          precondition(replies[0].reason == expected)
          for (index, result) in previews.enumerated() {
            let visible = mode == .displaysPreview || (mode == .recovers && index > 0)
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
    enum End: CaseIterable { case replace, cancel, expire, commitReply }
    for prior in [Self.abcID, "test.previous", Self.momongaIDs[1]] {
      for ending in End.allCases {
        for inline in [false, true] {
          for manual in [false, true] {
            reset()
            original.activateServer(a)
            let old = UUID(), next = UUID()
            let start = send(IMKRequest(operation: .prepare, session: old, pid: target.0,
                                        bundle: target.1, switchNow: true, fallbackPreviousSource: prior))
            precondition(start.ok && start.previousInputSource == prior)
            preview(old)
            var switches = [String]()
            IMKTestEnvironment.onSelectSource = { switches.append($0) }
            func beginNext() {
              let result = send(IMKRequest(operation: .prepare, session: next, pid: target.0,
                                           bundle: target.1, switchNow: inline))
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
            precondition(!bridge.hasActiveSession && bridge.pendingRestore == nil)
            precondition(switches == (manual ? [] : [prior]))
            precondition(IMKTestEnvironment.currentSource == (manual ? "test.user" : prior))
            IMKTestEnvironment.onSelectSource = nil
          }
        }
      }
    }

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
    for age in [0.0, 0.1, 2.0, 9.5, 10.1, 30.0] {
      for during in [false, true] {
        reset()
        original.activateServer(a)
        let id = UUID()
        if during { precondition(prepare(id).ok) }
        original.deactivateServer(a)
        bridge.testAgeLastDeactivatedController(by: age)
        if !during {
          precondition(send(IMKRequest(operation: .prepare, session: id, pid: target.0, bundle: target.1)).ok)
        }
        let rebound = bridge.tryRebindLastDeactivatedController(for: bridge.session!)
        precondition((rebound === original) == (!during && age < 10))
        if age > 10 { precondition(bridge.lastDeactivatedController == nil) }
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
      // A stale Spotlight proxy can survive an external source change.
      reset()
      IMKTestEnvironment.currentSource = source
      let overlay = IMKTextInput(), deferred = UUID()
      overlay.bundle = "com.apple.Spotlight"
      original.activateServer(overlay)
      precondition(send(IMKRequest(operation: .prepare, session: deferred, pid: target.0, bundle: target.1)).ok)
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
