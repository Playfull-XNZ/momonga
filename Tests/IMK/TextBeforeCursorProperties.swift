import AppKit
import Carbon

/// A text field as an app keeps it: the text left and right of the cursor. Inserts land at the
/// cursor, and the keys the input method passes on are applied the way a Cocoa field does.
final class FakeDocument {
  let field = IMKTextInput()
  var left = "", right = ""
  /// nil: answers truthfully. Otherwise what the app answers instead.
  var readable = true
  var answer: ((NSRange) -> String?)?

  init(_ text: String = "", bundle: String = "com.example.editor", readable: Bool = true) {
    left = text
    self.readable = readable
    field.bundle = bundle
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    field.onInsert = { [unowned self] text, _ in self.left += text as! String; self.sync() }
    field.readback = { [unowned self] range in
      if let answer = self.answer { return answer(range) }
      let all = (self.left + self.right) as NSString
      guard self.readable, range.location >= 0, NSMaxRange(range) <= all.length else { return nil }
      return all.substring(with: range)
    }
    sync()
  }

  func sync() {
    field.selection = readable ? NSRange(location: left.utf16.count, length: 0) : NSRange(location: NSNotFound, length: 0)
  }

  func move(to offset: Int) {
    let all = left + right
    let i = all.index(all.startIndex, offsetBy: min(offset, all.count))
    left = String(all[..<i]); right = String(all[i...])
    sync()
  }

  /// What a Cocoa field does with a key it receives.
  func apply(_ value: String, flags: NSEvent.ModifierFlags, code: Int) {
    defer { sync() }
    let mods = flags.intersection([.command, .control, .option])
    switch code {
    case _ where mods == .command && value == "v": left += "粘贴的字"
    case _ where mods == .command && value == "z": left = String(left.dropLast(2))
    case _ where mods == .command && value == "x": left = String(left.dropLast(1))
    case _ where mods == .command && value == "a": move(to: 0)
    case kVK_Delete where mods == .option || mods == .command: left = String(left.dropLast(3))
    case kVK_LeftArrow where !mods.isEmpty || flags.contains(.shift): move(to: 0)
    case kVK_Delete: if !left.isEmpty { left.removeLast() }
    case kVK_ForwardDelete: if !right.isEmpty { right.removeFirst() }
    case kVK_Return: left += "\n"
    case kVK_LeftArrow: if let c = left.popLast() { right.insert(c, at: right.startIndex) }
    case kVK_RightArrow: if !right.isEmpty { left.append(right.removeFirst()) }
    case kVK_UpArrow, kVK_Home: move(to: 0)
    case kVK_DownArrow, kVK_End: move(to: Int.max)
    case kVK_Tab: left += "\t"
    case kVK_Escape: break
    default: if mods.isEmpty { left += value }
    }
  }
}

extension SquirrelInputController {
  private static var context: TextBeforeCursor { TextBeforeCursor.shared! }

  private static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.04)) }

  private static func open(_ doc: FakeDocument) -> SquirrelInputController {
    let c = make(doc.field)
    c.activateServer(doc.field)
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    return c
  }

  /// A key; when the input method lets it through, the app gets it.
  @discardableResult
  private func press(_ doc: FakeDocument, _ value: String, flags: NSEvent.ModifierFlags = [], code: Int = 0) -> Bool {
    let handled = key(value, flags: flags, code: UInt16(code))
    if !handled { doc.apply(value, flags: flags, code: code) }
    return handled
  }

  private var kept: String { Self.context.current(for: self).text }

  private func commitWord(_ doc: FakeDocument) {
    precondition(press(doc, "x") && press(doc, "u") && press(doc, " ", code: kVK_Space) && !hasActiveComposition)
  }

  static func checkTextBeforeCursor(_ panel: SquirrelPanel) {
    let saved = TextBeforeCursor.shared
    defer { TextBeforeCursor.shared = saved; IMKTestEnvironment.secure = false }
    func fresh() {
      TextBeforeCursor.shared = TextBeforeCursor()
      context.quiet = 0.01
    }
    var open: [(FakeDocument, SquirrelInputController)] = []
    defer { for (d, c) in open { c.deactivateServer(d.field) } }
    func field(_ text: String = "", readable: Bool = true) -> (FakeDocument, SquirrelInputController) {
      for (d, c) in open { c.deactivateServer(d.field) }
      fresh()
      let d = FakeDocument(text, readable: readable)
      let c = Self.open(d)
      open = [(d, c)]
      return (d, c)
    }

    // Real text wins, and follows our own commits until the next read confirms them.
    var (d, c) = field("今天天气很好，")
    precondition(c.kept.isEmpty)
    settle()
    precondition(c.kept == "今天天气很好，" && context.source == .real)
    c.commitWord(d)
    precondition(c.kept == "今天天气很好，一" && d.left == c.kept)
    settle()
    precondition(c.kept == d.left && context.source == .real)
    // The app's own change shows up after a click.
    d.left = "别的"; d.sync()
    context.clicked()
    precondition(c.kept.isEmpty)
    settle()
    precondition(c.kept == "别的")
    // A selection: text before its start.
    d.field.selection = NSRange(location: 1, length: 1)
    context.clicked(); settle()
    precondition(c.kept == "别")

    // An app that can't be read: our own memory, from what went in.
    (d, c) = field("看不见的字", readable: false)
    settle()
    precondition(c.kept.isEmpty)
    c.commitWord(d); settle()
    precondition(c.kept == "一" && context.source == .own)

    // Apps that lie. Each time: forget, never ask that field again, and go on with our own memory.
    func liar(_ answer: @escaping (NSRange) -> String?, after commit: Bool = false) {
      (d, c) = field("真的文字")
      if commit { settle(); precondition(c.kept == "真的文字"); d.answer = answer; c.commitWord(d) } else { d.answer = answer }
      settle()
      precondition(c.kept.isEmpty, "liar kept \(c.kept)")
      var asked = 0
      d.field.hook = { if $0 == "readback" || $0 == "selected" { asked += 1 } }
      c.commitWord(d); settle()
      context.clicked(); settle()
      c.commitWord(d); settle()
      precondition(c.kept == "一" && asked == 0 && context.source == .own)
      d.field.hook = nil
    }
    liar { range in String(repeating: "字", count: range.length + 1) }                  // Wrong length.
    liar { _ in nil }                                                                    // No text.
    liar({ range in String(String(repeating: "旧", count: range.length).prefix(range.length)) }, after: true) // Without our text.
    liar { range in usleep(250_000); return ((("真的文字") as NSString).substring(with: range)) } // Too slow.
    (d, c) = field("真的文字")
    d.field.selection = NSRange(location: NSNotFound, length: 0)                          // No cursor.
    settle()
    c.commitWord(d); settle()
    precondition(c.kept == "一" && context.source == .own)

    // Our own memory follows plain typing, Backspace, Return, dictation and single steps with ← →.
    (d, c) = field("", readable: false)
    c.commitWord(d)
    sharedRimeAPI.set_option(c.session, "ascii_mode", true)
    // The test scheme has no English mode; capitals reach the app just the same.
    for l in "AB" { precondition(!c.press(d, String(l))) }
    precondition(c.kept == "一AB")
    precondition(!c.press(d, "\u{7f}", code: kVK_Delete) && c.kept == "一A")
    precondition(!c.press(d, "\r", code: kVK_Return) && c.kept == "一A\n")
    precondition(!c.press(d, "\u{F702}", code: kVK_LeftArrow) && !c.press(d, "\u{F702}", code: kVK_LeftArrow) && c.kept == "一")
    precondition(!c.press(d, "C") && c.kept == "一C")
    precondition(!c.press(d, "\u{F703}", code: kVK_RightArrow) && c.kept == "一CA")
    precondition(!c.press(d, "\u{F728}", code: kVK_ForwardDelete) && c.kept == "一CA")
    precondition(d.left == c.kept && d.right.isEmpty)
    // → past what ← went over: we don't know, so forget.
    precondition(!c.press(d, "\u{F703}", code: kVK_RightArrow) && c.kept.isEmpty)
    guard case .sent = c.insertDictationText("你好", policy: .standard, beginWrite: { _ in true }, allowed: { true }) else {
      preconditionFailure("dictation not sent")
    }
    precondition(c.kept == "你好")
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)

    // Every other way the cursor or text can change forgets.
    let forgetting: [(String, NSEvent.ModifierFlags, Int)] = [
      ("\u{7f}", .option, kVK_Delete), ("\u{7f}", .command, kVK_Delete), ("z", .command, 0), ("v", .command, 0),
      ("x", .command, 0), ("a", .command, 0), ("\u{F700}", [], kVK_UpArrow), ("\u{F701}", [], kVK_DownArrow),
      ("\u{F729}", [], kVK_Home), ("\u{F72B}", [], kVK_End), ("\u{F702}", .command, kVK_LeftArrow),
      ("\u{F702}", .option, kVK_LeftArrow), ("\u{F702}", .shift, kVK_LeftArrow), ("\t", [], kVK_Tab),
      ("\u{1b}", [], kVK_Escape), ("e", .option, 0), ("a", .control, 0),
    ]
    for (value, flags, code) in forgetting {
      (d, c) = field("", readable: false)
      c.commitWord(d)
      precondition(c.kept == "一")
      precondition(!c.press(d, value, flags: flags, code: code), "\(value) \(flags) was handled")
      precondition(c.kept.isEmpty, "\(value) \(flags) kept \(c.kept)")
    }
    (d, c) = field("", readable: false)
    c.commitWord(d); context.clicked()
    precondition(c.kept.isEmpty)
    // Leaving the field, a new client and a minute without typing.
    c.commitWord(d); c.deactivateServer(d.field)
    precondition(c.kept.isEmpty)
    c.activateServer(d.field); c.commitWord(d)
    let other = FakeDocument("", readable: false)
    _ = c.key("x", code: 0) // A key from a new client: prepareClient switches to it.
    precondition(c.handle(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: 0,
      context: nil, characters: "u", charactersIgnoringModifiers: "u", isARepeat: false, keyCode: 0)!, client: other.field))
    precondition(c.kept.isEmpty)
    c.commitComposition(other.field)
    context.idleLimit = 0.05
    c.commitWord(d)
    precondition(!c.kept.isEmpty)
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    precondition(c.kept.isEmpty)
    context.idleLimit = 60

    // Secure input already on when the field became active belongs to another app (a password
    // manager left open): it changes nothing.
    IMKTestEnvironment.secure = true
    var asked = 0
    (d, c) = field("密码框旁边的字")
    settle()
    precondition(c.kept == "密码框旁边的字")
    c.commitWord(d)
    precondition(c.kept == "密码框旁边的字一")
    // Once it went off, it decides: on again, nothing read, nothing kept, cleared at once.
    IMKTestEnvironment.secure = false
    precondition(!c.kept.isEmpty)
    IMKTestEnvironment.secure = true
    precondition(c.kept.isEmpty && context.text.isEmpty)
    d.field.hook = { if $0 == "readback" || $0 == "selected" { asked += 1 } }
    context.clicked(); settle()
    c.commitWord(d); settle()
    precondition(c.kept.isEmpty && asked == 0)
    IMKTestEnvironment.secure = false
    c.commitWord(d)
    precondition(c.kept == "一")
    settle()
    precondition(c.kept == "密码框旁边的字一一一" && asked > 0)
    c.commitWord(d)
    IMKTestEnvironment.secure = true
    sharedRimeAPI.set_option(c.session, "ascii_mode", true)
    precondition(!c.press(d, "A"))
    precondition(context.text.isEmpty)
    IMKTestEnvironment.secure = false
    precondition(!c.press(d, "B") && c.kept == "B")
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    d.field.hook = nil

    // At most 150 characters, never cut inside an emoji or a combining character.
    (d, c) = field("", readable: false)
    for _ in 0..<160 { c.commitWord(d) }
    precondition(c.kept.count == 150 && d.left.hasSuffix(c.kept))
    let family = "👨‍👩‍👧", accent = "e\u{301}"
    for piece in [family, accent] {
      (d, c) = field("", readable: false)
      sharedRimeAPI.set_option(c.session, "ascii_mode", true)
      // An unmapped key code, like a key whose layout produces the whole sequence.
      for i in 0..<151 { precondition(i == 0 ? !c.press(d, piece, code: kVK_ISO_Section) : !c.press(d, "A")) }
      precondition(c.kept.count == 150 && !c.kept.hasPrefix(piece) && d.left.hasSuffix(c.kept))
      precondition(!c.press(d, piece, code: kVK_ISO_Section) && c.kept.count == 150 && c.kept.hasSuffix(piece) && d.left.hasSuffix(c.kept))
      sharedRimeAPI.set_option(c.session, "ascii_mode", false)
      // A read whose span starts at the last UTF-16 unit of it.
      let filler = String(repeating: family, count: 37) + "字字字"
      precondition(filler.utf16.count == TextBeforeCursor.limit * 2 - 1)
      for extra in 0..<3 {
        (d, c) = field(String(repeating: "b", count: extra) + piece + filler)
        settle()
        precondition(context.source == .real && c.kept == filler, "read \(c.kept.unicodeScalars.first!)")
      }
    }

    // Two controllers for one app: neither sees the other's text, and late calls change nothing.
    fresh()
    for (o, oc) in open { oc.deactivateServer(o.field) }
    let a = FakeDocument("", readable: false), b = FakeDocument("", readable: false)
    let ca = Self.open(a)
    ca.commitWord(a)
    let cb = Self.open(b)
    open = [(a, ca), (b, cb)]
    precondition(ca.kept.isEmpty && cb.kept.isEmpty)
    cb.commitWord(b)
    _ = ca.commit(string: "迟到")
    ca.deactivateServer(a.field)
    precondition(cb.kept == "一" && ca.kept.isEmpty && a.left == "一迟到")

    // No client call while a key is handled.
    (d, c) = field("前面的字")
    var inKey = false, during = 0
    d.field.hook = { if inKey && ($0 == "readback" || $0 == "selected") { during += 1 } }
    for _ in 0..<5 {
      inKey = true; c.commitWord(d); inKey = false
      settle()
    }
    precondition(during == 0 && c.kept == d.left)
    d.field.hook = nil
    print("Text before cursor: real text, unreadable and lying apps, following, forgetting, secure input, cap and two controllers passed")
  }

  /// Any sequence of keys, clicks, commits, dictation, pauses and field changes: what is kept is
  /// always the end of what stands before the cursor in the field, or nothing.
  static func checkTextBeforeCursorRandom(_ panel: SquirrelPanel) {
    let saved = TextBeforeCursor.shared
    defer { TextBeforeCursor.shared = saved }
    TextBeforeCursor.shared = TextBeforeCursor()
    context.quiet = 0.005
    var seed = UInt64(ProcessInfo.processInfo.environment["CONTEXT_SEED"] ?? "") ?? UInt64.random(in: 1...UInt64.max)
    print("Text before cursor random seed: \(seed)")
    func next(_ n: Int) -> Int {
      seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
      return Int(seed % UInt64(n))
    }
    let keys: [(String, NSEvent.ModifierFlags, Int)] = [
      ("\u{7f}", [], kVK_Delete), ("\u{7f}", .option, kVK_Delete), ("\r", [], kVK_Return), ("\u{F702}", [], kVK_LeftArrow),
      ("\u{F703}", [], kVK_RightArrow), ("\u{F702}", .shift, kVK_LeftArrow), ("\u{F728}", [], kVK_ForwardDelete),
      ("\u{F700}", [], kVK_UpArrow), ("\u{F72B}", [], kVK_End), ("v", .command, 0), ("z", .command, 0), ("\t", [], kVK_Tab),
    ]
    let letters = Array("xumingtian")
    var real = 0, own = 0, checks = 0
    for _ in 0..<80 {
      let d = FakeDocument(next(2) == 0 ? "" : "原来就有的字", readable: next(3) != 0)
      let c = open(d)
      defer { c.deactivateServer(d.field) }
      for _ in 0..<(10 + next(40)) {
        switch next(14) {
        case 0...4:
          sharedRimeAPI.set_option(c.session, "ascii_mode", next(4) == 0)
          c.press(d, String(letters[next(letters.count)]))
        case 5: c.press(d, " ", code: kVK_Space)
        case 6: c.press(d, String(1 + next(3)))
        case 7, 8:
          let (value, flags, code) = keys[next(keys.count)]
          c.press(d, value, flags: flags, code: code)
        case 9:
          d.move(to: next((d.left + d.right).count + 1))
          context.clicked()
        case 10:
          c.commitComposition(d.field)
          _ = c.insertDictationText("说的话", policy: .standard, beginWrite: { _ in true }, allowed: { true })
        case 11: RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        case 12:
          // The app changes its text by itself; only a click or a read can tell.
          if next(2) == 0 { d.left += "外"; d.sync(); context.clicked() }
        default:
          if !c.hasActiveComposition { sharedRimeAPI.set_option(c.session, "ascii_mode", true); c.press(d, "e\u{301}", code: kVK_ISO_Section) }
        }
        let kept = c.kept
        precondition(kept.isEmpty || d.left.hasSuffix(kept), "kept \(kept.debugDescription) but the field has \(d.left.debugDescription)")
        precondition(kept.count <= TextBeforeCursor.limit)
        if !kept.isEmpty { if context.source == .real { real += 1 } else { own += 1 } }
        checks += 1
      }
    }
    precondition(real > 50 && own > 50, "real \(real) own \(own)")
    print("Text before cursor random: \(checks) checks, \(real) real and \(own) own, always a true end of the field")
  }
}

extension SquirrelInputController {
  /// With a real scheme: what following the text before the cursor costs per key, that no key asks
  /// the client anything, and that Wanxiang gets the text before the first letter of each word.
  @MainActor static func measureTextBeforeCursor(_ panel: SquirrelPanel, scheme: String) {
    let saved = TextBeforeCursor.shared
    defer { TextBeforeCursor.shared = saved }
    let doc = FakeDocument("今天我们去公园散步，")
    let c = make(doc.field)
    defer { c.deactivateServer(doc.field) }
    var inKey = false, calls = 0, reads = 0
    doc.field.hook = {
      guard $0 == "selected" || $0 == "readback" else { return }
      if inKey { calls += 1 } else { reads += 1 }
    }
    func property() -> String {
      var buffer = [CChar](repeating: 0, count: 2048)
      return sharedRimeAPI.get_property(c.session, "lm_rerank_context", &buffer, buffer.count) ? String(cString: buffer) : ""
    }
    let words = ["nihao", "shijie", "women", "mingtian", "gongyuan"]
    var samples: [Bool: [UInt64]] = [true: [], false: []]
    var handed = 0
    for round in 0..<12 {
      for on in round % 2 == 0 ? [false, true] : [true, false] {
        TextBeforeCursor.shared = on ? TextBeforeCursor() : nil
        c.activateServer(doc.field)
        sharedRimeAPI.set_option(c.session, "ascii_mode", false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.07))
        for word in words {
          let before = TextBeforeCursor.shared?.current(for: c).text
          for (i, letter) in word.enumerated() {
            inKey = true
            let start = DispatchTime.now().uptimeNanoseconds
            precondition(c.key(String(letter)))
            samples[on]!.append(DispatchTime.now().uptimeNanoseconds - start)
            inKey = false
            if i == 0, let before, c.schemaId == "wanxiang" {
              precondition(property() == before, "Rime has \(property()) instead of \(before)")
              handed += 1
            }
          }
          inKey = true
          let start = DispatchTime.now().uptimeNanoseconds
          precondition(c.key(" ", code: UInt16(kVK_Space)))
          samples[on]!.append(DispatchTime.now().uptimeNanoseconds - start)
          inKey = false
          // A pause between words, long enough for a read.
          RunLoop.main.run(until: Date().addingTimeInterval(0.07))
          if let kept = TextBeforeCursor.shared?.current(for: c).text { precondition(kept == String(doc.left.suffix(150))) }
        }
        c.deactivateServer(doc.field)
      }
    }
    func median(_ v: [UInt64]) -> Double { Double(v.sorted()[v.count / 2]) / 1000 }
    let cost = median(samples[true]!) - median(samples[false]!)
    print("Text before cursor \(scheme): per key median on=\(median(samples[true]!)) off=\(median(samples[false]!)) cost=\(cost) us, \(reads) client queries between keys")
    precondition(cost < 50, "Following the text before the cursor costs \(cost) us per key")
    precondition(calls == 0, "\(calls) client queries while a key was handled")
    precondition(reads > 0)
    precondition(scheme == "momonga_ice" ? handed == 0 && property().isEmpty : handed == 60)
  }
}
