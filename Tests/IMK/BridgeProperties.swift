import Foundation

// The real bridge handles requests on the main queue. Keep a live local peer for
// its connection checks, but inject these short histories synchronously, without
// introducing timing or socket framing into the state-space exploration.
enum BridgeProperties {
  private enum Event: CaseIterable {
    case preview, activate, sync, interrupt, stale, wrongSession, restore, commit
  }

  // Keep the real 3.15 s cross-process wait in BridgeTests. Here vary the
  // available bytes and deadline independently, without scheduling a slow peer.
  private static func checkReadDeadline() throws {
    let frame: [UInt8] = [0, 0, 0, 2, 52, 50] // length-prefixed JSON number 42
    for count in 0...frame.count {
      let complete = count == frame.count
      let offsets: [TimeInterval] = complete ? [-1, 0, 0.8, 3.5, 4.5] : [-1, 0, 0.002]
      for offset in offsets {
        for cancel in [false, true] {
          var pair: [Int32] = [-1, -1]
          precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
          let reader = try IMKSocket(pair[0])
          defer { close(pair[1]) }
          if count > 0 {
            precondition(frame.withUnsafeBytes { Darwin.send(pair[1], $0.baseAddress, count, 0) } == count)
          }
          if cancel { reader.cancel() }
          let deadline = ProcessInfo.processInfo.systemUptime + offset
          do {
            let result: Int = try reader.read(until: deadline)
            precondition(!cancel && complete && offset > 0 && result == 42)
          } catch IMKSocket.Failure.readTimeout {
            precondition(!cancel && (!complete || offset <= 0))
            precondition(ProcessInfo.processInfo.systemUptime >= deadline)
          } catch IMKSocket.Failure.cancelled {
            precondition(cancel)
          }
        }
      }
    }
  }

  // The peer stops reading. A timeout before the first byte must leave no
  // partial reply queued, so a new reply is decodable after pressure subsides.
  private static func checkSendBackpressure() throws {
    for cancel in [false, true] {
      var pair: [Int32] = [-1, -1]
      precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
      let writer = try IMKSocket(pair[0]), reader = try IMKSocket(pair[1])
      var buffer = [UInt8](repeating: 0xff, count: 4096)
      var pending = 0
      while true {
        let n = buffer.withUnsafeBytes { Darwin.send(pair[0], $0.baseAddress, $0.count, 0) }
        if n < 0 && errno == EINTR { continue }
        if n < 0 && errno == EAGAIN { break }
        precondition(n > 0 && pending < 16 * 1024 * 1024)
        pending += n
      }
      precondition(pending > 0)
      if cancel { writer.cancel() }
      let deadline = ProcessInfo.processInfo.systemUptime + 0.005
      do {
        try writer.send(41, until: deadline)
        preconditionFailure("A blocked send must not report success")
      } catch IMKSocket.Failure.cancelled {
        precondition(cancel)
        continue
      } catch IMKSocket.Failure.sendTimeout {
        precondition(!cancel && ProcessInfo.processInfo.systemUptime >= deadline)
      }
      while pending > 0 {
        let n = buffer.withUnsafeMutableBytes { Darwin.recv(pair[1], $0.baseAddress, min(pending, $0.count), 0) }
        if n < 0 && errno == EINTR { continue }
        precondition(n > 0)
        pending -= n
      }
      let resumed = ProcessInfo.processInfo.systemUptime + 2
      try writer.send(42, until: resumed)
      let value: Int = try reader.read(until: resumed)
      precondition(value == 42)
    }
  }

  // Another account must not be able to create, replace or block the socket
  // folder. Only this account may write to the folder that holds it.
  private static func checkSocketLocation() {
    let folder = IMKEndpoint.userDirectory
    let socket = folder + "/v2.sock"
    precondition(socket.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path), "Socket path too long: \(socket)")
    let parent = (folder as NSString).deletingLastPathComponent
    var info = stat()
    precondition(stat(parent, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR, "Missing \(parent)")
    precondition(info.st_uid == getuid() && info.st_mode & 0o022 == 0, "Another account can write to \(parent)")
  }

  // The prepare reply's text before the cursor: absent from older replies, kept up to the
  // limit, dropped when longer, and far below the frame limit at its largest.
  private static func checkContextField() throws {
    let old = try JSONDecoder().decode(IMKReply.self, from: Data(#"{"ok":true,"reason":"","previousInputSource":"x"}"#.utf8))
    precondition(old.context == nil && old.boundedContext == nil && old.previousInputSource == "x")
    let widest = String(repeating: "👨‍👩‍👧", count: IMKReply.contextLimit)
    for (text, kept) in [("前文", true), ("", false), (widest, true), (widest + "字", false), (String(repeating: "\"", count: 150), true)] {
      let data = try JSONEncoder().encode(IMKReply(previousInputSource: "x", context: text))
      precondition(data.count < 8 * 1024)
      let reply = try JSONDecoder().decode(IMKReply.self, from: data)
      precondition(reply.context == text && reply.boundedContext == (kept ? text : nil))
    }
    // Corrections: absent, a full list, and any list longer or with longer pieces than the input method sends.
    precondition(old.corrections == nil && old.boundedCorrections.isEmpty)
    let one = IMKCorrection(heard: "后选", typed: "候选", before: "这些", after: "词")
    let long = String(repeating: "字", count: 33)
    for (list, kept) in [([one], true), (Array(repeating: one, count: IMKCorrection.limit), true),
                         (Array(repeating: one, count: IMKCorrection.limit + 1), false),
                         ([IMKCorrection(heard: long, typed: "字", before: "", after: "")], false),
                         ([IMKCorrection(heard: "字", typed: "字", before: "一二三四五", after: "")], false),
                         ([IMKCorrection(heard: "", typed: "字", before: "", after: "")], false)] {
      let data = try JSONEncoder().encode(IMKReply(corrections: list))
      precondition(data.count < 8 * 1024)
      let reply = try JSONDecoder().decode(IMKReply.self, from: data)
      precondition(reply.corrections == list && reply.boundedCorrections == (kept ? list : []))
    }
  }

  static func run() throws {
    checkSocketLocation()
    try checkContextField()
    try checkReadDeadline()
    try checkSendBackpressure()
    var fds: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let socket = try IMKSocket(fds[0])
    defer { close(fds[1]) }
    let server = SquirrelDictationBridge()
    IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
    server.start()
    defer { server.stop() }

    func send(_ request: IMKRequest) -> IMKReply {
      var response: IMKReply?
      server.testInjectRequest(request, socket: socket) {
        precondition(response == nil, "duplicate reply for \(request.operation)")
        response = $0
      }
      guard let response else { preconditionFailure("missing reply for \(request.operation)") }
      return response
    }

    func available() -> Bool { send(IMKRequest(operation: .canInterrupt, session: UUID())).ok }
    precondition(available())
    server.maintenanceBlocked = { true }
    precondition(!available())
    server.maintenanceBlocked = { false }
    let typing = SquirrelInputController()
    server.controllerDidActivate(typing, client: nil)
    typing.hasActiveComposition = true
    precondition(!available())
    typing.hasActiveComposition = false
    precondition(available())
    let previousTarget = IMKTestEnvironment.target
    typing.activeClientBundleID = "example.first"
    var checked = 0
    for switchNow in [true, false] {
      for a in Event.allCases {
        for b in Event.allCases {
          for c in Event.allCases {
            let steps = [a, b, c, .commit, .commit]
            let id = UUID()
            let prepare = IMKRequest(operation: .prepare, session: id, pid: 101,
                                     bundle: "example.first", switchNow: switchNow)
            let clients = [SquirrelInputController(), SquirrelInputController()]
            clients[1].activeClientBundleID = "example.first.helper"
            var index = 0
            server.controllerDidActivate(clients[index], client: nil)
            precondition(send(prepare).ok && !available())
            var open = true
            var expected = [String]()
            for (n, event) in steps.enumerated() {
              switch event {
              case .preview:
                let preview = send(IMKRequest(operation: .preview, session: id, text: "p\(n)"))
                precondition(preview.ok == (open && switchNow), "\(steps) switchNow=\(switchNow)")
              case .activate, .sync:
                index = 1 - index
                if event == .activate { server.controllerDidActivate(clients[index], client: nil) }
                else { precondition(server.syncActiveController(clients[index])) }
              case .interrupt:
                server.controllerDidInterruptDictation(clients[index])
                open = false
              case .stale:
                precondition(!send(prepare).ok)
              case .wrongSession:
                precondition(!send(IMKRequest(operation: .restore, session: UUID())).ok)
              case .restore:
                _ = send(IMKRequest(operation: .restore, session: id))
                open = false
              case .commit:
                let text = "句子\(n)🧑🏽‍💻"
                let reply = send(IMKRequest(operation: .commit, session: id, text: text))
                precondition(reply.ok == open, "\(steps) switchNow=\(switchNow), \(reply)")
                if open {
                  expected.append(text)
                  precondition(clients[index].inserted == expected)
                }
                open = false
              }
              precondition(clients.flatMap(\.inserted) == expected, "\(steps) switchNow=\(switchNow)")
            }
            precondition(!server.hasActiveSession)
            precondition(clients.allSatisfy { $0.preview.isEmpty }, "orphan preview: \(steps) switchNow=\(switchNow)")
            checked += 1
          }
        }
      }
    }
    // During a key-driven handoff, clearing A's mark can activate C before B's
    // key handler resumes. Only the current controller may consume the key.
    for destination in 0...2 {
      let clients = (0...2).map { _ in SquirrelInputController() }
      let id = UUID()
      server.controllerDidActivate(clients[0], client: nil)
      precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: "example.first", switchNow: true)).ok)
      precondition(send(IMKRequest(operation: .preview, session: id, text: "draft")).ok)
      let latest = clients[destination]
      clients[0].onClearPreview = { server.controllerDidActivate(latest, client: nil) }
      precondition(server.syncActiveController(clients[1]) == (destination == 1))
      clients[0].onClearPreview = nil
      precondition(send(IMKRequest(operation: .commit, session: id, text: "final")).ok)
      precondition(latest.inserted == ["final"] && clients.flatMap(\.inserted) == ["final"])
      precondition(clients.allSatisfy { $0.preview.isEmpty })
      checked += 1
    }
    // Change the OS focus snapshot at each synchronous reentry boundary.
    // A matching bundle alone is insufficient when an app restarted.
    enum Boundary: CaseIterable { case prepare, preview, commit, insert }
    let failures: [(expected: String, apply: () -> Void)] = [
      ("secure_input", { IMKTestEnvironment.secure = true }),
      ("focus_changed", { IMKTestEnvironment.target.0 += 1 }),
      ("focus_changed", { IMKTestEnvironment.target.1 = "example.other" })
    ]
    for boundary in Boundary.allCases {
      for failure in failures {
        defer {
          IMKTestEnvironment.secure = false
          IMKTestEnvironment.target = (101, "example.first")
        }
        let id = UUID()
        let client = SquirrelInputController()
        server.controllerDidActivate(client, client: nil)
        if boundary == .prepare { client.onPrepareForDictation = failure.apply }
        if boundary == .preview { client.onDuringPreview = { _ in failure.apply() } }
        if boundary == .insert { client.onBeforeInsert = failure.apply }
        var reply = send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: "example.first", switchNow: true))
        if boundary != .prepare {
          precondition(reply.ok)
          reply = send(IMKRequest(operation: .preview, session: id, text: "draft"))
        }
        // Leaving the app only defers the preview. The final commit decides.
        if boundary == .preview, failure.expected == "focus_changed" {
          precondition(reply.ok && reply.reason == "preview_deferred", "\(boundary): \(reply)")
          reply = send(IMKRequest(operation: .commit, session: id, text: "blocked"))
        }
        if boundary == .commit || boundary == .insert {
          precondition(reply.ok)
          if boundary == .commit { failure.apply() }
          reply = send(IMKRequest(operation: .commit, session: id, text: "blocked"))
        }
        precondition(!reply.ok && reply.reason == failure.expected, "\(boundary): \(reply)")
        precondition(!server.hasActiveSession && client.inserted.isEmpty && client.preview.isEmpty)
        checked += 1
      }
    }
    // Recycle the same app's proxy at each stage around a nested final
    // transcript. A final submitted during preview must wait for it to unwind.
    enum Recycle: CaseIterable { case none, preparing, previewing, inserting }
    enum Outcome: CaseIterable { case finish, cancel, secure, changedPID }
    for recycle in Recycle.allCases {
      for outcome in Outcome.allCases {
        defer { IMKTestEnvironment.secure = false; IMKTestEnvironment.target = previousTarget }
        let first = SquirrelInputController(), second = SquirrelInputController(), id = UUID()
        func replaceClient() {
          server.controllerDidDeactivate(first)
          first.hasActiveClient = false
          server.controllerDidActivate(second, client: nil)
        }
        if recycle == .preparing { first.onPrepareForDictation = replaceClient }
        if recycle == .inserting { first.onBeforeInsert = replaceClient }
        server.controllerDidActivate(first, client: nil)
        precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101,
                                     bundle: "example.first", switchNow: true)).ok)
        let commit = IMKRequest(operation: .commit, session: id, text: "终稿")
        var replies = [IMKReply]()
        let owner = recycle == .preparing ? second : first
        owner.onDuringPreview = { _ in
          server.testInjectRequest(commit, socket: socket) { replies.append($0) }
          precondition(replies.isEmpty)
          if recycle == .previewing { replaceClient() }
          switch outcome {
          case .finish: break
          case .cancel: precondition(send(IMKRequest(operation: .restore, session: id)).ok)
          case .secure: IMKTestEnvironment.secure = true
          case .changedPID: IMKTestEnvironment.target.0 += 1
          }
          precondition(first.inserted.isEmpty && second.inserted.isEmpty)
        }
        let preview = send(IMKRequest(operation: .preview, session: id, text: "初稿"))
        owner.onDuringPreview = nil
        first.onPrepareForDictation = nil
        first.onBeforeInsert = nil
        precondition(!preview.ok && replies.count == 1 && replies[0].ok == (outcome == .finish))
        precondition(!server.hasActiveSession && !send(commit).ok)
        precondition(first.inserted == (outcome == .finish && recycle == .none ? ["终稿"] : []))
        precondition(second.inserted == (outcome == .finish && recycle != .none ? ["终稿"] : []))
        precondition(first.preview.isEmpty && second.preview.isEmpty)
        checked += 1
      }
    }
    // A session lives from its latest request: live text keeps a long recording's session up,
    // and a session nobody uses any more still ends. Here the 10 minutes are 0.3 s.
    IMKTestEnvironment.secure = false
    IMKTestEnvironment.target = (101, "example.first")
    IMKTestEnvironment.currentSource = "app.momonga.inputmethod.Momonga.Hans"
    SquirrelDictationBridge.sessionLifetime = 0.3
    defer { SquirrelDictationBridge.sessionLifetime = 600 }
    func wait(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    let field = SquirrelInputController()
    server.controllerDidActivate(field, client: nil)
    let id = UUID()
    precondition(send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: "example.first", switchNow: true)).ok)
    for n in 0..<5 {
      wait(0.15)
      precondition(send(IMKRequest(operation: .preview, session: id, text: "p\(n)")).ok, "expired while previewing")
    }
    precondition(send(IMKRequest(operation: .commit, session: id, text: "长句")).ok, "a long live session expired")
    precondition(field.inserted == ["长句"])
    for switchNow in [true, false] {
      precondition(send(IMKRequest(operation: .prepare, session: UUID(), pid: 101, bundle: "example.first",
                                   switchNow: switchNow)).ok)
      wait(0.15)
      precondition(server.hasActiveSession)
      wait(0.3)
      precondition(!server.hasActiveSession, "a forgotten session never ended")
    }
    checked += 1
    print("IMK: \(checked) bounded request/controller histories passed")
  }
}
