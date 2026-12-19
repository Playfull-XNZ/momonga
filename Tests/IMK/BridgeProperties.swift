import Foundation

// The real bridge handles requests on the main queue. Keep a live local peer for
// its connection checks, but inject these short histories synchronously, without
// introducing timing or socket framing into the state-space exploration.
enum BridgeProperties {
  private enum Event: CaseIterable {
    case preview, activate, sync, interrupt, stale, wrongSession, restore, commit
  }

  static func run() throws {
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
    print("IMK: \(checked) bounded request/controller histories passed")
  }
}
