import AppKit

// Exercise the real bridge and input controller with a simulated editor.
// Enforce call budgets deterministically. Timings exclude external XPC latency.
private final class ClientCalls {
  var values = [Int](repeating: 0, count: 8)
}
extension SquirrelDictationBridge {
  @MainActor static func measureDictation(_ app: SquirrelApplicationDelegate) throws {
    let bridge = SquirrelDictationBridge()
    app.dictationBridge = bridge
    defer { bridge.stop(); app.dictationBridge = nil }
    bridge.start()
    var pair = [Int32](repeating: -1, count: 2)
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    let socket = try IMKSocket(pair[0])
    defer { close(pair[1]) }
    let operations = ["preview", "marked", "selected", "bundle", "length", "rect", "insert", "readback"]
    func time() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    func summary(_ values: [UInt64]) -> String {
      let sorted = values.sorted()
      func v(_ p: Int) -> Double { Double(sorted[(p * sorted.count + 99) / 100 - 1]) / 1000 }
      return String(format: "n=%d p50=%.3f p95=%.3f us", values.count, v(50), v(95))
    }
    func counts(_ values: [Int], _ n: Int) -> String {
      zip(operations, values).filter { $1 > 0 }.map {
        "\($0.0)=\(String(format: "%.3g", Double($0.1) / Double(n)))"
      }.joined(separator: ",")
    }
    IMKTestEnvironment.currentSource = Self.squirrelHansID
    var switches = 0
    IMKTestEnvironment.onSelectSource = { _ in switches += 1 }
    defer { IMKTestEnvironment.onSelectSource = nil }
    for host in ["test.app", "com.apple.Safari"] {
      IMKTestEnvironment.target = (101, host)
      let field = IMKTextInput()
      field.bundle = host
      let ctrl = SquirrelInputController(server: nil, delegate: nil, client: field)!
      ctrl.activateServer(field)
      defer { field.hook = nil; ctrl.deactivateServer(field) }
      var insertTime: UInt64 = 0
      var calls = ClientCalls()
      field.hook = { operation in
        if operation == "insert" { insertTime = time() }
        calls.values[operations.firstIndex(of: operation)!] += 1
        if operation == "preview", let value = field.marks.last {
          field.marked = value.isEmpty ? .empty : NSRange(location: 3, length: value.utf16.count)
          field.selection = NSRange(location: 3 + value.utf16.count, length: 0)
          field.documentLength = field.selection.location
        } else if operation == "insert", let value = field.inserts.last {
          field.marked = .empty
          field.selection = NSRange(location: 3 + value.utf16.count, length: 0)
          field.documentLength = field.selection.location
        }
      }
      var requestStart: UInt64 = 0, requestEnd: UInt64 = 0
      func send(_ request: IMKRequest) -> UInt64 {
        var finished: UInt64 = 0
        var result: IMKReply?
        let begin = time()
        bridge.testInjectRequest(request, socket: socket) {
          finished = time()
          precondition(result == nil)
          result = $0
        }
        while result == nil && time() < begin + 1_500_000_000 {
          RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        guard let r = result, r.ok, r.reason == "" || r.reason == "inserted" else {
          fatalError("unexpected \(host) \(request.operation) result: \(String(describing: result))")
        }
        requestStart = begin
        requestEnd = finished
        return finished - begin
      }
      let drafts = (1...96).map { "预览长句 mixed text 🐿️ " + String(repeating: "听写", count: $0) }
      var frames = [UInt64](), repeated = [UInt64](), commit = [UInt64](), acknowledge = [UInt64]()
      var frameCounts = ClientCalls(), repeatCounts = ClientCalls(), commitCounts = ClientCalls()
      for n in -3..<32 {
        field.marked = .empty
        field.selection = NSRange(location: 3, length: 0)
        field.documentLength = 3
        let id = UUID()
        _ = send(IMKRequest(operation: .prepare, session: id, pid: 101, bundle: host, switchNow: true))
        if n == 0 { frameCounts = ClientCalls(); repeatCounts = ClientCalls(); commitCounts = ClientCalls() }
        for draft in drafts {
          calls = frameCounts
          let frame = send(IMKRequest(operation: .preview, session: id, text: draft))
          calls = repeatCounts
          let same = send(IMKRequest(operation: .refreshPreview, session: id, text: draft))
          if n >= 0 { frames.append(frame); repeated.append(same) }
        }
        calls = commitCounts
        insertTime = 0
        _ = send(IMKRequest(operation: .commit, session: id, text: drafts.last!))
        precondition(insertTime >= requestStart && insertTime <= requestEnd && field.inserts.count == n + 4 && field.inserts.last == drafts.last)
        if n >= 0 { commit.append(insertTime - requestStart); acknowledge.append(requestEnd - insertTime) }
        precondition(switches == 0)
      }
      let web = host == "com.apple.Safari"
      // V2.1-PAL-28: the first live text of each dictation notes a selection first (one selected
      // and one marked range read, nothing written), so a cancel can put it back.
      let budgets = [
        ("frame", frameCounts.values, [frames.count, (web ? 2 * frames.count : 0) + commit.count, commit.count, 0, 0, 0, 0, 0]),
        ("refresh", repeatCounts.values, [0, web ? repeated.count : 0, 0, 0, 0, 0, 0, 0]),
        // V2.1-PAL-48: one span read before each write; WebKit also reads the written span back.
        ("commit", commitCounts.values, [0, 2 * commit.count, commit.count, 0, 0, 0, commit.count, (web ? 2 : 1) * commit.count]),
      ]
      for (name, measured, budget) in budgets where measured != budget {
        // -Osize drops precondition messages: say which budget failed before trapping.
        print("\(host) \(name) calls \(measured), budget \(budget)")
        fflush(stdout)
        preconditionFailure()
      }
      print("\(host) preview \(summary(frames)) calls/frame \(counts(frameCounts.values, frames.count))")
      print("\(host) refresh \(summary(repeated)) calls/frame \(counts(repeatCounts.values, repeated.count))")
      print("\(host) commit->insert \(summary(commit)) calls/commit \(counts(commitCounts.values, commit.count))")
      print("\(host) insert->reply \(summary(acknowledge))")
    }
  }
}
