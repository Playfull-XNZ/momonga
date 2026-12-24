import AppKit
import Carbon

// V2.1-KEY-3: the key goes back to the app before the candidate bar moves. InputMethodKit hands each
// key to the main run loop as a CFRunLoopPerformBlock and sends the key's answer when that block
// returns, so these checks deliver keys the same way from another thread.
extension SquirrelPanel {
  /// The bar as a person sees it once the key has returned.
  var shown: Bool {
    runPendingBar()
    return isVisible
  }
}

extension SquirrelInputController {
  private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

  private func press(_ value: String, code: Int = 0) -> Bool {
    let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
        context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: UInt16(code))!
    return handle(e, client: client)
  }

  private var rimeInput: String { sharedRimeAPI.get_input(session).map { String(cString: $0) } ?? "" }

  /// One pass of the main run loop, as after any message from InputMethodKit.
  private static func turn() { CFRunLoopRunInMode(.defaultMode, 0, false) }

  static func checkDrawAfterKey(_ panel: SquirrelPanel) {
    let field = IMKTextInput(), other = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    other.rect = NSRect(x: 450, y: 390, width: 1, height: 18)
    let c = make(field)
    c.activateServer(field)
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    defer { field.hook = nil; panel.windowDelay = 0; c.deactivateServer(field); panel.hide() }
    var asked = 0
    var slowCaret: TimeInterval = 0
    field.hook = { if $0 == "rect" { asked += 1; usleep(useconds_t(slowCaret * 1_000_000)) } }

    // A window server and an app that are slow to answer do not lengthen the key.
    precondition(c.press("x", code: kVK_ANSI_X))
    turn()
    panel.hide()
    slowCaret = 0.2
    panel.windowDelay = 0.2
    var started = uptime
    precondition(c.press("u", code: kVK_ANSI_U) && field.marks.last == "xu")
    precondition(uptime - started < 0.1 && asked == 0 && !panel.isVisible && panel.hasPendingUpdate, "\(uptime - started)")
    started = uptime
    turn()
    precondition(uptime - started >= 0.4 && asked >= 1 && panel.isVisible && !panel.hasPendingUpdate, "\(uptime - started) \(asked)")
    slowCaret = 0
    panel.windowDelay = 0

    // Two keys before the bar runs: one bar, for the second, and one caret question.
    c.commitComposition(field)
    turn()
    precondition(!panel.isVisible)
    asked = 0
    let fronts = panel.frontCalls
    precondition(c.press("x", code: kVK_ANSI_X) && c.press("u", code: kVK_ANSI_U) && c.preedit == "xu")
    precondition(!panel.isVisible && asked == 0)
    turn()
    precondition(panel.isVisible && panel.frontCalls == fronts + 1 && asked <= 2, "\(asked)")
    precondition(panel.inputController === c && c.gridRows.first?.items.isEmpty == false)

    // The bar goes without any further event.
    precondition(c.press(" ", code: kVK_Space) && field.inserts.last?.isEmpty == false)
    turn()
    precondition(!panel.isVisible)
    precondition(c.press("x", code: kVK_ANSI_X) && c.press("u", code: kVK_ANSI_U))
    turn()
    precondition(panel.isVisible)
    precondition(c.press("\u{1b}", code: kVK_Escape) && !c.hasActiveComposition)
    turn()
    precondition(!panel.isVisible)

    // A bar not drawn yet for a client that has gone never shows, and that client is not asked.
    for change in ["deactivate", "client", "controller"] {
      precondition(c.press("x", code: kVK_ANSI_X) && c.press("u", code: kVK_ANSI_U) && panel.hasPendingUpdate)
      precondition(panel.inputController === c)
      asked = 0
      let d = make(other)
      switch change {
      case "deactivate": c.deactivateServer(field)
      case "client": c.activateServer(other)
      default:
        c.deactivateServer(field)
        d.activateServer(other)
      }
      turn()
      precondition(!panel.isVisible && asked == 0, change)
      if change == "controller" { d.deactivateServer(other) }
      c.deactivateServer(c.client)
      c.activateServer(field)
      sharedRimeAPI.set_option(c.session, "ascii_mode", false)
      turn()
    }

    // A click while the list is about to change does nothing.
    precondition(c.press("x", code: kVK_ANSI_X) && c.press("u", code: kVK_ANSI_U))
    turn()
    precondition(panel.isVisible)
    let inserted = field.inserts.count
    precondition(c.press("", code: kVK_RightArrow) && c.gridActiveCol == 1 && panel.hasPendingUpdate)
    panel.clickFirstCandidate()
    precondition(field.inserts.count == inserted && c.preedit == "xu")
    turn()
    panel.clickFirstCandidate()
    precondition(field.inserts.count == inserted + 1 && !c.hasActiveComposition)
    turn()
    precondition(!panel.isVisible)
    print("Bar: drawn after the key, once for the newest state, gone after commit, Esc and focus changes, clicks wait for it")
  }

  /// Keys arrive the way InputMethodKit sends them: a block on the main run loop each, answered as
  /// the block returns. A key that finds no update pending had its bar drawn before it.
  static func checkKeysFromRunLoop(_ panel: SquirrelPanel) {
    let field = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(field)
    c.activateServer(field)
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    defer { field.hook = nil; panel.windowDelay = 0; c.deactivateServer(field); panel.hide() }
    var log: [String] = []
    var slowCaret: TimeInterval = 0
    field.hook = { event in
      if event == "rect" { usleep(useconds_t(slowCaret * 1_000_000)) }
      if event == "preview" { log.append("mark") }
    }

    /// Sends the keys from another thread, `gap` seconds apart, and runs the main run loop until all
    /// keys are answered and the bar has run. Returns each key's wait for its answer and the time
    /// from the last answer until the bar was done.
    func deliver(_ keys: [(String, Int)], gap: TimeInterval) -> (waits: [TimeInterval], after: TimeInterval) {
      var answers: [TimeInterval] = Array(repeating: 0, count: keys.count)
      var sent: [TimeInterval] = Array(repeating: 0, count: keys.count)
      let main = CFRunLoopGetMain()
      let lock = NSLock()
      let sender = Thread {
        for (i, (value, code)) in keys.enumerated() {
          lock.lock(); sent[i] = uptime; lock.unlock()
          CFRunLoopPerformBlock(main, CFRunLoopMode.defaultMode.rawValue) {
            log.append("key \(i)" + (panel.hasPendingUpdate ? " pending" : ""))
            _ = c.press(value, code: code)
            log.append("answer \(i)" + (panel.hasPendingUpdate ? " pending" : ""))
            answers[i] = uptime
          }
          CFRunLoopWakeUp(main)
          if gap > 0 { Thread.sleep(forTimeInterval: gap) }
        }
      }
      sender.start()
      let deadline = uptime + 10
      while answers.contains(0) || panel.hasPendingUpdate {
        precondition(uptime < deadline, "keys were not delivered")
        CFRunLoopRunInMode(.defaultMode, 0.005, true)
      }
      let done = uptime
      lock.lock(); defer { lock.unlock() }
      return (zip(sent, answers).map { $1 - $0 }, done - answers.max()!)
    }

    // Typed at an ordinary pace: the marked text and the answer, then the bar, before the next key.
    turn()
    log.removeAll()
    _ = deliver([("x", kVK_ANSI_X), ("u", kVK_ANSI_U), ("x", kVK_ANSI_X), ("u", kVK_ANSI_U)], gap: 0.05)
    precondition(c.rimeInput == "xuxu" && panel.isVisible)
    precondition(log.filter { $0.hasPrefix("key") } == ["key 0", "key 1", "key 2", "key 3"], "\(log)")
    for i in 1...3 {
      let key = log.firstIndex(of: "key \(i)")!
      precondition(log[key + 1] == "mark" && log[key + 2] == "answer \(i) pending", "\(log)")
    }

    // A bar that takes 200 ms does not hold back the answer or the marked text.
    c.commitComposition(field)
    turn()
    precondition(c.press("x", code: kVK_ANSI_X))
    turn()
    log.removeAll()
    slowCaret = 0.2
    panel.windowDelay = 0.2
    let slow = deliver([("u", kVK_ANSI_U)], gap: 0)
    slowCaret = 0
    panel.windowDelay = 0
    precondition(slow.waits[0] < 0.1 && slow.after >= 0.4 && log == ["key 0", "mark", "answer 0 pending"], "\(slow) \(log)")
    c.commitComposition(field)
    turn()

    // Holding Backspace over 40 letters, 30 a second, while each bar takes 100 ms: the bar still
    // shows states in between, and once the keys stop at most one bar follows.
    let letters = String(repeating: "xu", count: 20)
    for letter in letters { precondition(c.press(String(letter))) }
    turn()
    precondition(c.rimeInput == letters && panel.isVisible)
    log.removeAll()
    slowCaret = 0.1
    panel.windowDelay = 0.1
    let held = deliver(Array(repeating: ("\u{7f}", kVK_Delete), count: 35), gap: 1.0 / 30)
    slowCaret = 0
    panel.windowDelay = 0
    precondition(c.rimeInput == String(letters.prefix(5)))
    let keys = log.filter { $0.hasPrefix("key") }
    let drawnBefore = keys.dropFirst().filter { !$0.hasSuffix("pending") }.count
    precondition(keys.count == 35 && (4...30).contains(drawnBefore), "\(drawnBefore) bars between keys: \(log)")
    precondition(held.after < 0.35 && held.waits.max()! < 1, "\(held)")
    c.commitComposition(field)
    turn()
    precondition(!panel.isVisible)
    print("Bar: keys delivered on the run loop are answered first; the bar follows between keys and keeps up when held " +
          "(\(drawnBefore) of 34 held keys found the bar drawn, last bar \(Int(held.after * 1000)) ms after the last key)")
  }
}

extension SquirrelInputController {
  /// What the key costs the app now (handle alone) and what it cost before, when the bar was drawn
  /// inside handle (handle and bar together), with the real window server.
  static func measureBar(_ panel: SquirrelPanel) {
    let field = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(field)
    c.activateServer(field)
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    defer { c.deactivateServer(field); panel.hide() }
    var alone: [TimeInterval] = [], together: [TimeInterval] = []
    for round in 0..<20 {
      for letter in "xuxuxuxuxu" {
        let start = uptime
        precondition(c.press(String(letter)))
        let returned = uptime
        panel.runPendingBar()
        if round > 0 { alone.append(returned - start); together.append(uptime - start) }
      }
      c.commitComposition(field)
      panel.runPendingBar()
    }
    func us(_ values: [TimeInterval], _ q: Double) -> Int { Int(values.sorted()[Int(Double(values.count - 1) * q)] * 1e6) }
    print("Bar benchmark: handle median \(us(alone, 0.5)) us, p90 \(us(alone, 0.9)) us; " +
          "handle with bar median \(us(together, 0.5)) us, p90 \(us(together, 0.9)) us (\(alone.count) keys)")
  }
}

extension SquirrelPanel {
  func clickFirstCandidate() {
    let point = capsuleView.convert(.init(x: 17, y: 17), to: nil)
    guard case .capsule(.candidate(row: 0, col: 0, _)) = target(at: point) else { preconditionFailure("no first candidate") }
    click(point)
  }
}
