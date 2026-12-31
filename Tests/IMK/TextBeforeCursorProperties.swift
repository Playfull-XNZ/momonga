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
  /// Characters selected before the cursor: the next insert or Backspace replaces them.
  var selected = 0

  init(_ text: String = "", bundle: String = "com.example.editor", readable: Bool = true) {
    left = text
    self.readable = readable
    field.bundle = bundle
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    field.onInsert = { [unowned self] text, _ in self.dropSelection(); self.left += text as! String; self.sync() }
    field.readback = { [unowned self] range in
      if let answer = self.answer { return answer(range) }
      let all = (self.left + self.right) as NSString
      guard self.readable, range.location >= 0, NSMaxRange(range) <= all.length else { return nil }
      return all.substring(with: range)
    }
    sync()
  }

  func sync() {
    let width = String(left.suffix(selected)).utf16.count
    field.selection = readable ? NSRange(location: left.utf16.count - width, length: width) : NSRange(location: NSNotFound, length: 0)
    field.documentLength = readable ? (left + right).utf16.count : NSNotFound
  }

  /// Select the `count` characters before character `offset`, as a drag with the mouse does.
  func select(_ count: Int, endingAt offset: Int) {
    move(to: offset)
    selected = count
    sync()
  }

  private func dropSelection() {
    left = String(left.dropLast(selected))
    selected = 0
  }

  func move(to offset: Int) {
    selected = 0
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
    case kVK_Delete: if selected > 0 { dropSelection() } else if !left.isEmpty { left.removeLast() }
    case kVK_ForwardDelete: if !right.isEmpty { right.removeFirst() }
    case kVK_Return: left += "\n"
    case kVK_LeftArrow: if let c = left.popLast() { right.insert(c, at: right.startIndex) }
    case kVK_RightArrow: if !right.isEmpty { left.append(right.removeFirst()) }
    case kVK_UpArrow, kVK_Home: move(to: 0)
    case kVK_DownArrow, kVK_End: move(to: Int.max)
    case kVK_Tab: left += "\t"
    case kVK_Escape: break
    default: if mods.isEmpty { dropSelection(); left += value }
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

    // V2.1-PAL-44: while a dictation looks for another app's field the reader doesn't ask this
    // one at all (a client that doesn't answer held the main queue up); afterwards it reads again.
    do {
      var (d, c) = field("今天天气很好，")
      c.deactivateServer(d.field)
      fresh()
      var asked = 0
      d = FakeDocument("今天天气很好，")
      d.field.hook = { if $0 == "selected" { asked += 1 } }
      context.mayRead = { _ in false }
      c = Self.open(d)
      open = [(d, c)]
      settle()
      precondition(asked == 0 && c.kept.isEmpty, "Asked a field while a dictation looks for another: \(asked)")
      context.mayRead = { _ in true }
      c.deactivateServer(d.field)
      c.activateServer(d.field)
      settle()
      precondition(asked > 0 && c.kept == "今天天气很好，", "Did not read again: \(asked) \(c.kept)")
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

    // V2-REV-3: a line typed only with plain keys, as a password at a prompt that shows nothing,
    // goes at Return, that line only. Committed lines stay with their line breaks.
    (d, c) = field("", readable: false)
    c.commitWord(d)
    sharedRimeAPI.set_option(c.session, "ascii_mode", true)
    precondition(!c.press(d, "\r", code: kVK_Return) && c.kept == "一\n")
    // Capitals reach the app in the test scheme, as above.
    for l in "PW" { precondition(!c.press(d, String(l))) }
    precondition(c.kept == "一\nPW")
    precondition(!c.press(d, "\r", code: kVK_Return) && c.kept == "一\n", "kept \(c.kept.debugDescription)")
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    c.commitWord(d)
    precondition(c.kept == "一\n一")
    // Where the app answers, Return reads again: a chat that took the sent message away.
    (d, c) = field("你好")
    settle()
    c.commitWord(d)
    sharedRimeAPI.set_option(c.session, "ascii_mode", true)
    precondition(!c.press(d, "\r", code: kVK_Return))
    d.left = ""; d.sync()
    settle()
    precondition(c.kept.isEmpty && context.source == .none, "kept \(c.kept.debugDescription) after the field emptied")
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

  /// Whether `kept` is the end of `field`, where whole lines typed with plain keys may be left
  /// out (V2-REV-3): its last line ends the field and its other lines are field lines in order,
  /// the first maybe cut at its start.
  private static func trueEnd(_ kept: String, of field: String) -> Bool {
    if kept.isEmpty || field.hasSuffix(kept) { return true }
    var mine = kept.components(separatedBy: "\n"), theirs = field.components(separatedBy: "\n")
    guard theirs.removeLast().hasSuffix(mine.removeLast()) else { return false }
    while let line = mine.popLast() {
      guard let at = theirs.lastIndex(where: { mine.isEmpty ? $0.hasSuffix(line) : $0 == line }) else { return false }
      theirs.removeSubrange(at...)
    }
    return true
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
        precondition(trueEnd(kept, of: d.left), "kept \(kept.debugDescription) but the field has \(d.left.debugDescription)")
        precondition(kept.count <= TextBeforeCursor.limit)
        if !kept.isEmpty { if context.source == .real { real += 1 } else { own += 1 } }
        checks += 1
      }
    }
    precondition(real > 50 && own > 50, "real \(real) own \(own)")
    print("Text before cursor random: \(checks) checks, \(real) real and \(own) own, always a true end of the field")
  }

  /// The language model reads the text before the cursor with 繁体 in 简体. Every text without
  /// 繁体 stays exactly as it is, and nothing is converted inside a key (V2-N3-22).
  static func checkSimplifiedContext() {
    func same(_ text: String) {
      let simple = SimplifiedText.of(text)
      precondition(Array(simple.utf16) == Array(text.utf16), "\(text.debugDescription) became \(simple.debugDescription)")
    }
    func changes(_ text: String, to expected: String) {
      let simple = SimplifiedText.of(text)
      precondition(simple == expected, "\(text.debugDescription) became \(simple.debugDescription), not \(expected.debugDescription)")
    }
    // 简体, also where the system's Hant-Hans or OpenCC's tables would change what 简体 writes too.
    same("这个问题我们明天再谈。")
    same("俱乐部在大阪，显著，乾隆，慰藉，瞭望，宫商角徵羽，姊妹，摔跤，於先生")
    same("哪吒闹海，巡察，份子，砂金，像片，沈沈，毕昇，剃发，束脩，赵孟頫，雨濛濛")
    same("Hello, world 123")
    same("")
    changes("這個問題我們明天再談。", to: "这个问题我们明天再谈。")
    // Mixed: only the characters that are never 简体 change; 俱乐部, 瞭, 藉 and 乾 stay, also beside 繁体.
    changes("他說要先瞭解，別找藉口。", to: "他说要先瞭解，别找藉口。")
    changes("他說：我在臺灣参加了俱乐部，乾淨。OK", to: "他说：我在台湾参加了俱乐部，乾净。OK")
    // 万象 writes 車 and 東 in descriptions of character shapes: alone they stay, beside 繁体 they change.
    same("两个車，東京")
    changes("我們的車在東京", to: "我们的车在东京")
    // Japanese and Korean keep their kanji and hanja. The middle dot of 繁体 names is no kana.
    same("日本語を話します。東京の電車")
    same("ｶﾀｶﾅで會話")
    same("한국어와 漢字")
    changes("約翰・史密斯說", to: "约翰・史密斯说")
    // Emoji stay whole, alone and between 繁体.
    same("👩‍👩‍👧 🇨🇳 ☺️ 👍🏽 好的")
    changes("👩‍👩‍👧說🇨🇳☺️話👍🏽", to: "👩‍👩‍👧说🇨🇳☺️话👍🏽")
    // Half characters where the text was cut stay as they are, also half a surrogate pair.
    changes("\u{301}說話", to: "\u{301}说话")
    changes("🇳說", to: "🇳说")
    changes("\u{200D}👧說", to: "\u{200D}👧说")
    changes("說👩\u{200D}", to: "说👩\u{200D}")
    precondition(SimplifiedText.of(String(utf16CodeUnits: [0xDC00, 0x8AAA, 0x8A71], count: 3)).hasSuffix("说话"))
    same(String(utf16CodeUnits: [0xDC00, 0x8BF4, 0x8BDD], count: 3))

    let saved = TextBeforeCursor.shared
    defer { TextBeforeCursor.shared = saved }
    TextBeforeCursor.shared = TextBeforeCursor()
    context.quiet = 0.01
    let d = FakeDocument("", readable: false)
    let c = open(d)
    defer { c.deactivateServer(d.field) }
    settle()
    // 简体 keeps its version, so Rime gets nothing new once the copy is made.
    context.inserted(c, text: "好的", intact: true)
    let simple = context.forModel(for: c)
    settle()
    precondition(context.forModel(for: c) == simple && simple.text == "好的")
    // Inside the next key the model gets the text as it is. Once the copy is made, it has a
    // version of its own, and dictation and the app still have the 繁体.
    context.inserted(c, text: "後來他說", intact: true)
    let plain = context.forModel(for: c)
    precondition(plain.text == "好的後來他說" && plain.version == context.current(for: c).version)
    settle()
    let copy = context.forModel(for: c)
    precondition(copy.text == "好的后来他说" && copy.version != plain.version)
    precondition(c.kept == "好的後來他說" && c.textBeforeCursor == "好的後來他說")
    // At the limit the copy is as long as the text.
    context.inserted(c, text: String(repeating: "後來", count: 100), intact: true)
    settle()
    precondition(c.kept.count == TextBeforeCursor.limit && context.forModel(for: c).text == String(repeating: "后来", count: 75))
    print("Text before cursor in 简体 for the language model: 繁体 converted after the key, everything else as it is")
  }

  /// With Wanxiang: every word of its dictionary jichu is 简体, so the model's copy of the text before
  /// the cursor keeps each as it is (V2-N3-22).
  static func checkSimplifiedDictionary() {
    let file = SquirrelApp.userDir.appendingPathComponent("dicts/jichu.dict.yaml")
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { preconditionFailure("No \(file.path)") }
    var words = 0, changed: [String] = [], body = false
    for line in text.split(separator: "\n") {
      if !body { body = line.hasPrefix("..."); continue }
      guard !line.hasPrefix("#"), let word = line.split(separator: "\t", maxSplits: 1).first else { continue }
      words += 1
      if SimplifiedText.of(String(word)) != word { changed.append(String(word)) }
    }
    precondition(words > 1_000_000 && changed.isEmpty, "\(changed.count) of \(words) words of jichu change: \(changed.prefix(20))")
    print("Text before cursor in 简体: none of \(words) words of Wanxiang's jichu changes")
  }
}

extension SquirrelInputController {
  /// With a real scheme: what following the text before the cursor costs per key, that no key asks
  /// the client anything, and that Wanxiang and 雾凇 get the text before the first letter of each word.
  @MainActor static func measureTextBeforeCursor(_ panel: SquirrelPanel, scheme: String) {
    let model = ["with-model", "ice-with-model"].contains(scheme)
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
    /// The median of nanoseconds, in microseconds.
    func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] / 1000 }
    /// One measurement: 12 pairs, each the same keys typed with the text followed and without, in
    /// turns which of them goes first. Both sides typed the same keys in the same order, so each key
    /// is compared with itself, and a pair's cost is the median of those differences; the
    /// measurement is the pairs' median (V2-N3-23: it leaves out rounds a busy Mac slowed on one
    /// side only).
    func measure() -> (cost: Double, on: Double, off: Double, handed: Int) {
      var samples: [Bool: [UInt64]] = [true: [], false: []]
      var pairs: [Double] = []
      var handed = 0
      for round in 0..<12 {
        var keys: [Bool: [UInt64]] = [true: [], false: []]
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
              keys[on]!.append(DispatchTime.now().uptimeNanoseconds - start)
              inKey = false
              if i == 0, let before, ["wanxiang", "momonga_ice"].contains(c.schemaId) {
                precondition(property() == before, "Rime has \(property()) instead of \(before)")
                handed += 1
              }
            }
            inKey = true
            let start = DispatchTime.now().uptimeNanoseconds
            precondition(c.key(" ", code: UInt16(kVK_Space)))
            keys[on]!.append(DispatchTime.now().uptimeNanoseconds - start)
            inKey = false
            // A pause between words, long enough for a read.
            RunLoop.main.run(until: Date().addingTimeInterval(0.07))
            if let kept = TextBeforeCursor.shared?.current(for: c).text { precondition(kept == String(doc.left.suffix(150))) }
          }
          c.deactivateServer(doc.field)
        }
        precondition(keys[true]!.count == keys[false]!.count)
        pairs.append(median(zip(keys[true]!, keys[false]!).map { Double($0) - Double($1) }))
        samples[true]! += keys[true]!
        samples[false]! += keys[false]!
      }
      return (pairs.sorted()[pairs.count / 2], median(samples[true]!.map { Double($0) }),
              median(samples[false]!.map { Double($0) }), handed)
    }
    // With the model, the text also starts its work on it in the background, as in the app: that time
    // is the model's, which checkLanguageModelTime checks by the model's own clock.
    let limit = 50.0
    // The keys run at the priority an app's main thread has, as the input method's do. At a command
    // line tool's default, a busy Mac can put one side of a pair on the efficiency cores, and the pair
    // then measures that, not the code.
    let qos = qos_class_self()
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    defer { pthread_set_qos_class_self_np(qos, 0) }
    // Up to three independent measurements: the cost is over the limit only when two of them say so,
    // so one burst of load doesn't decide (2026-12-27, a busy Mac: single measurements of the same
    // build gave -11 to 150 us).
    var costs: [Double] = []
    while costs.filter({ $0 >= limit }).count < 2 && costs.filter({ $0 < limit }).count < 2 {
      let m = measure()
      costs.append(m.cost)
      print("Text before cursor \(scheme): per key median on=\(m.on) off=\(m.off) cost=\(m.cost) us (median of 12 pairs), \(reads) client queries between keys")
      precondition(m.handed == 60)
      if model { break }
    }
    let over = !model && costs.filter({ $0 >= limit }).count >= 2
    if over { print("Following the text before the cursor costs \(costs) us per key, limit \(limit) us") }
    precondition(!over)
    precondition(calls == 0, "\(calls) client queries while a key was handled")
    precondition(reads > 0)
  }

  /// With 长句增强's language model, its report on as in the developer edition: the text before the
  /// cursor reaches the model through the input method. The filter reports how many tokens of
  /// context it read, one for the start alone. `letters` spell a sentence in the 词库, not one of
  /// its words: 雾凇 has 今天天气很好 as one word, which leaves the filter nothing to choose.
  @MainActor static func checkLanguageModelContext(_ panel: SquirrelPanel, letters: String = "jintiantianqihenhao") {
    let saved = TextBeforeCursor.shared
    defer { TextBeforeCursor.shared = saved }
    TextBeforeCursor.shared = TextBeforeCursor()
    func tokens(after text: String) -> Int {
      let doc = FakeDocument(text)
      let c = open(doc)
      defer { c.deactivateServer(doc.field) }
      awaitRead(c, doc)
      // The model loads and reads the context in the background, as in the app; until then the
      // filter reports why it didn't choose.
      for _ in 0..<100 {
        for letter in letters { precondition(c.key(String(letter))) }
        var buffer = [CChar](repeating: 0, count: 256)
        let report = sharedRimeAPI.get_property(c.session, "lm_rerank", &buffer, buffer.count - 1) ? String(cString: buffer) : ""
        precondition(c.key("\u{1b}", code: UInt16(kVK_Escape)) && !c.hasActiveComposition)
        if let range = report.range(of: #"ctx=\d+"#, options: .regularExpression) { return Int(report[range].dropFirst(4))! }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
      }
      preconditionFailure("The language model never chose")
    }
    let none = tokens(after: ""), some = tokens(after: "我们说好了明天")
    print("Language model through the input method: \(some) tokens of context after 我们说好了明天, \(none) without")
    precondition(none == 1 && some == 8)
  }

  /// After a field opens, until the app has been asked for the text before the cursor (at most
  /// 5 s): it is asked once things are quiet, and a key that comes first drops that read until the
  /// next commit. On a busy Mac the read's timer came after the first key of a fixed 0.07 s wait,
  /// so the model never had the text and never chose after it.
  @MainActor static func awaitRead(_ c: SquirrelInputController, _ doc: FakeDocument) {
    let deadline = Date().addingTimeInterval(5)
    RunLoop.main.run(until: Date().addingTimeInterval(0.07))
    while !doc.left.isEmpty, TextBeforeCursor.shared?.current(for: c).text.isEmpty != false, Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
  }

  /// With 长句增强's language model, the time it promises on keys with text before the cursor, by its
  /// own clock and counters in its report rather than the test's clock (V2-N3-23, V2-N3-24): a key
  /// leaves work for later for time only when the next batch, or the second translator's sentences,
  /// were expected to end after its 15 ms, and otherwise only sentences its call had no room for
  /// (12 nodes on the CPU, a sentence's all or none) after nodes ran; the model sits out only after
  /// a key that took it more than 50 ms, and then for a second, which LM_RERANK_SLOW_MS=0 shows on
  /// any key. `letters` as for `checkLanguageModelContext`.
  @MainActor static func checkLanguageModelTime(_ panel: SquirrelPanel, letters: String = "jintiantianqihenhao") {
    let saved = TextBeforeCursor.shared
    defer { TextBeforeCursor.shared = saved }
    TextBeforeCursor.shared = TextBeforeCursor()
    /// The filter's time on the last key it chose on (not sitting out), by its own clock: any key,
    /// also before the text is read, but not one where the menu had nothing to choose from (a word
    /// for the whole input, no sentence), which never reaches the model. A key slower than `slow` ms
    /// makes the model sit out.
    var last = 0.0, slow = 50.0
    /// The filter's report on this key, split at its spaces; empty when the filter didn't choose.
    func type(_ c: SquirrelInputController, _ letter: Character) -> [String: String] {
      sharedRimeAPI.set_property(c.session, "lm_rerank", "")
      precondition(c.key(String(letter)))
      var buffer = [CChar](repeating: 0, count: 256)
      let report = sharedRimeAPI.get_property(c.session, "lm_rerank", &buffer, buffer.count - 1) ? String(cString: buffer) : ""
      var fields: [String: String] = [:]
      for part in report.split(separator: " ") {
        let pair = part.split(separator: "=", maxSplits: 1)
        fields[String(pair[0])] = pair.count == 2 ? String(pair[1]) : ""
      }
      if fields["resting"] != nil {
        precondition(last > slow, "The model sat out after a key that took it \(last) ms")
      } else if fields["word"] == nil, fields["choice"] == nil, let ms = fields["ms"].flatMap(Double.init) {
        last = ms
      }
      return fields
    }
    func context(_ f: [String: String]) -> Int { f["ctx"].flatMap(Int.init) ?? 0 }
    func escape(_ c: SquirrelInputController) {
      precondition(c.key("\u{1b}", code: UInt16(kVK_Escape)) && !c.hasActiveComposition)
    }
    /// A controller after the text, once the model has read it in the background, as in the app.
    func ready(_ doc: FakeDocument) -> SquirrelInputController {
      let c = open(doc)
      awaitRead(c, doc)
      for _ in 0..<100 {
        var read = false
        for letter in letters { if context(type(c, letter)) > 1 { read = true } }
        escape(c)
        if read { return c }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
      }
      preconditionFailure("The language model never chose after the text")
    }
    // Long sentences, so that some keys leave work for the next, typed once each after the model has read the text.
    let sentences = ["womenmingtianzaoshangyiqiqugongyuansanbu", "ranhouhuijiachifanxiawuzaiqutushuguankanshu",
                     "wanshanghepengyouyiqiqukandianyinghaoma"]
    let doc = FakeDocument("我们说好了明天，")
    let c = ready(doc)
    var scored = 0, stopped = 0, full = 0, probes = 0, over = 0, rested = 0, longest = 0.0
    for sentence in sentences {
      for letter in sentence {
        let f = type(c, letter)
        if f["resting"] != nil { rested += 1 }
        guard let ms = f["ms"].flatMap(Double.init), let items = f["items"].flatMap(Int.init),
              let done = f["done"].flatMap(Int.init), let next = f["next"].flatMap(Double.init),
              context(f) > 1 else { continue }
        scored += 1
        longest = max(longest, ms)
        if ms > slow { over += 1 }
        if f["probe"] == "1" { probes += 1 }
        // Work waits for the next key for time when a batch, or the second translator's sentences
        // (more=0), weren't expected to end within the 15 ms: next is when they would have.
        // Otherwise only sentences wait, for room in the call after nodes of others ran. beam=time
        // alone is the written sentence at its pace of one syllable a key.
        if next > 0 || f["more"] == "0" {
          stopped += 1
          // Over 15 ms, which the report rounds to hundredths: just over it reads 15.00.
          precondition(next >= 15, "Work left after \(ms) ms though the next was expected to end at \(next) ms")
        } else if done < items {
          full += 1
          let nodes = (f["new"].flatMap(Int.init) ?? 0) + (f["bnew"].flatMap(Int.init) ?? 0)
          precondition(nodes > 0, "\(items - done) of \(items) sentences left after \(ms) ms though nothing was out of time and the call ran no nodes")
        }
      }
      escape(c)
    }
    c.deactivateServer(doc.field)
    print("Language model time: \(scored) keys scored after the text, \(stopped) left work that wouldn't end within the budget, \(full) left sentences the call had no room for, \(probes) probes, \(over) over 50 ms (longest \(longest) ms), \(rested) sat out")
    precondition(scored >= 50 && stopped + full > 0)
    // Any scoring is slow here: the next key sits out, and a key a second later scores again.
    setenv("LM_RERANK_SLOW_MS", "0", 1)
    defer { unsetenv("LM_RERANK_SLOW_MS") }
    slow = 0
    let braking = FakeDocument("我们说好了明天，")
    let b = ready(braking)
    defer { b.deactivateServer(braking.field) }
    // Past the second that the first scoring after the text began.
    RunLoop.main.run(until: Date().addingTimeInterval(1.1))
    var steps: [String] = []
    for letter in sentences[0] where steps.count < 3 {
      if steps.count == 2 { RunLoop.main.run(until: Date().addingTimeInterval(1.1)) }
      let f = type(b, letter)
      if f["items"] != nil && context(f) > 1 { steps.append("scored") } else if f["resting"] != nil, !steps.isEmpty { steps.append("resting") }
    }
    escape(b)
    precondition(steps == ["scored", "resting", "scored"], "After slow scoring: \(steps)")
    print("Language model brake after the text: sits out the next key, scores again a second later")
  }

  /// With Wanxiang or 雾凇 (`schema`): Rime gets the text before the cursor with 繁体 in 简体 before the
  /// first letter, while dictation and the app keep the 繁体. 简体 and Japanese go as they are (V2-N3-22).
  @MainActor static func checkTraditionalContext(_ panel: SquirrelPanel, schema: String) {
    let saved = TextBeforeCursor.shared
    defer { TextBeforeCursor.shared = saved }
    TextBeforeCursor.shared = TextBeforeCursor()
    let context = TextBeforeCursor.shared!
    let doc = FakeDocument("他說：這個問題我們明天再談，")
    let c = make(doc.field)
    defer { c.deactivateServer(doc.field) }
    c.activateServer(doc.field)
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    func property() -> String {
      var buffer = [CChar](repeating: 0, count: 2048)
      return sharedRimeAPI.get_property(c.session, "lm_rerank_context", &buffer, buffer.count) ? String(cString: buffer) : ""
    }
    func firstLetter(_ expected: String) {
      precondition(c.key("n"))
      precondition(property() == expected, "Rime has \(property()) instead of \(expected)")
      precondition(c.key("\u{1b}", code: UInt16(kVK_Escape)) && !c.hasActiveComposition)
    }
    func pause() { RunLoop.main.run(until: Date().addingTimeInterval(0.07)) }
    pause()
    firstLetter("他说：这个问题我们明天再谈，")
    precondition(c.schemaId == schema)
    precondition(context.current(for: c).text == "他說：這個問題我們明天再談，" && c.textBeforeCursor == "他說：這個問題我們明天再談，")
    for text in ["这个问题我们明天再谈，俱乐部在大阪，", "日本語を話します。"] {
      doc.left = text; doc.sync(); context.clicked()
      pause()
      firstLetter(text)
    }
    // A key right after a commit gets the text as it is, since nothing converts inside a key.
    // The next composition gets the copy.
    doc.left = "好的"; doc.sync(); context.clicked()
    pause()
    doc.left += "後來"; doc.sync()
    context.inserted(c, text: "後來", intact: true)
    firstLetter("好的後來")
    pause()
    firstLetter("好的后来")
    print("Text before cursor for \(schema): 繁体 reaches Rime in 简体, dictation keeps it")
  }
}

extension SquirrelInputController {
  private func typeWord(_ doc: FakeDocument, _ letters: String) {
    for l in letters { precondition(press(doc, String(l))) }
    precondition(press(doc, " ", code: kVK_Space) && !hasActiveComposition)
  }

  private func dictate(_ text: String) {
    guard case .sent = insertDictationText(text, policy: .standard, beginWrite: { _ in true }, allowed: { true }) else {
      preconditionFailure("dictation not sent")
    }
  }

  /// What a person fixes by typing after a dictation comes back with the next prepare reply.
  static func checkDictationCorrections(_ panel: SquirrelPanel) {
    let saved = TextBeforeCursor.shared
    defer { TextBeforeCursor.shared = saved; IMKTestEnvironment.secure = false }
    var open: [(FakeDocument, SquirrelInputController)] = []
    defer { for (d, c) in open { c.deactivateServer(d.field) } }
    func field(_ text: String = "", readable: Bool = true, fresh: Bool = true) -> (FakeDocument, SquirrelInputController) {
      for (d, c) in open { c.deactivateServer(d.field) }
      if fresh {
        TextBeforeCursor.shared = TextBeforeCursor()
        context.quiet = 0.01
        context.corrections.quiet = 0.01
      }
      let d = FakeDocument(text, readable: readable)
      let c = Self.open(d)
      open = [(d, c)]
      return (d, c)
    }
    func piece(_ heard: String, _ typed: String, _ before: String, _ after: String) -> IMKCorrection {
      IMKCorrection(heard: heard, typed: typed, before: before, after: after)
    }
    let heard = "明天早上我们一起去公丁散步"
    let fixed = [piece("丁", "园", "一起去公", "散步")]
    /// Select 丁 with the mouse and type 园 over it, then pause, long enough for a read.
    func selectAndRetype(_ d: FakeDocument, _ c: SquirrelInputController, at index: Int = 11, start: Int = 0) {
      d.select(1, endingAt: start + index)
      context.clicked()
      c.typeWord(d, "yuan")
      settle()
    }

    // Select and retype, then leave the field.
    var (d, c) = field()
    c.dictate(heard); settle()
    selectAndRetype(d, c)
    precondition(d.left + d.right == "明天早上我们一起去公园散步")
    c.deactivateServer(d.field)
    precondition(c.takeDictationCorrections() == fixed)
    precondition(c.takeDictationCorrections().isEmpty)

    // The same, finished by the next dictation's prepare instead, after text that came before.
    (d, c) = field("前面已有的字。")
    c.dictate(heard); settle()
    selectAndRetype(d, c, start: 7)
    precondition(c.takeDictationCorrections() == fixed)

    // Backspace from the end and typing, in an app that gives text back and in one that doesn't.
    for readable in [true, false] {
      (d, c) = field(readable: readable)
      c.dictate("我们去公丁"); settle()
      precondition(!c.press(d, "\u{7f}", code: kVK_Delete))
      c.typeWord(d, "yuan")
      // Going on after the fix is no correction.
      c.typeWord(d, "san"); c.typeWord(d, "bu")
      precondition(d.left == "我们去公园散步")
      precondition(c.takeDictationCorrections() == [piece("丁", "园", "我们去公", readable ? "散步" : "散步")], "readable \(readable)")
    }

    // Two fixes in one sentence.
    (d, c) = field()
    c.dictate("明天早丁我们一起去公丁散步"); settle()
    d.select(1, endingAt: 4); context.clicked(); c.typeWord(d, "shang")
    selectAndRetype(d, c)
    precondition(c.takeDictationCorrections() == [piece("丁", "上", "明天早", "我们一起"), piece("丁", "园", "一起去公", "散步")])

    // Rewriting: more than a third changed, or more than three places.
    (d, c) = field()
    c.dictate(heard); settle()
    d.select(6, endingAt: 12); context.clicked(); c.typeWord(d, "yuan"); settle()
    precondition(c.takeDictationCorrections().isEmpty)
    (d, c) = field()
    c.dictate("丁明丁天丁早丁上丁我们一起去公园散步然后回家吃饭"); settle()
    for i in [1, 3, 5, 7] { d.select(1, endingAt: i); context.clicked(); c.typeWord(d, "xu") }
    settle()
    precondition(c.takeDictationCorrections().isEmpty)

    // Pasted text, undo, another dictation and an edit the app made itself never count.
    for spoil in ["paste", "undo", "menu", "dictation"] {
      (d, c) = field()
      c.dictate(heard); settle()
      switch spoil {
      case "paste": precondition(!c.press(d, "v", flags: .command)); selectAndRetype(d, c)
      case "undo": selectAndRetype(d, c); precondition(!c.press(d, "z", flags: .command))
      case "menu": d.select(1, endingAt: 11); d.left = String(d.left.dropLast()) + "园"; d.selected = 0; d.sync(); context.clicked()
      default: d.select(1, endingAt: 11); context.clicked(); c.dictate("园")
      }
      precondition(c.takeDictationCorrections().isEmpty, spoil)
    }

    // Another field and back: only until the field is left.
    (d, c) = field()
    c.dictate(heard); settle()
    let first = d
    (d, c) = field(fresh: false)
    c.typeWord(d, "xu")
    first.field.selection = NSRange(location: first.left.utf16.count, length: 0)
    c.deactivateServer(d.field)
    let back = Self.open(first)
    open = [(first, back)]
    selectAndRetype(first, back)
    precondition(back.takeDictationCorrections().isEmpty)

    // An app that gives nothing back: a fix in the middle can't be known.
    (d, c) = field(readable: false)
    c.dictate(heard); settle()
    selectAndRetype(d, c)
    precondition(c.takeDictationCorrections().isEmpty)

    // V2-REV-5: leaving the field, the next dictation and the two minutes ask the app nothing;
    // they use the last read. A change after it leaves our own memory, here nothing.
    for late in [false, true] {
      (d, c) = field()
      c.dictate(heard); settle()
      selectAndRetype(d, c)
      if late { c.typeWord(d, "xu") }
      var asked = 0
      d.field.hook = { if $0 == "readback" || $0 == "length" { asked += 1 } }
      c.deactivateServer(d.field)
      precondition(asked == 0, "asked the app \(asked) times after it was left")
      precondition(c.takeDictationCorrections() == (late ? [] : fixed), "late \(late)")
      d.field.hook = nil
    }

    // V2.1-RM15-1: asking for the length runs the event loop, and the person leaves the field or
    // starts the next dictation inside it.
    for again in [false, true] {
      (d, c) = field()
      c.dictate(heard)
      let (document, controller) = (d, c)
      var nested = 0
      d.field.hook = {
        guard $0 == "length", nested == 0 else { return }
        nested += 1
        controller.deactivateServer(document.field)
        if again { controller.activateServer(document.field); controller.dictate("第二句") }
      }
      settle()
      d.field.hook = nil
      precondition(nested == 1 && c.takeDictationCorrections().isEmpty, "again \(again)")
    }

    // Two minutes: what happens later isn't followed.
    (d, c) = field()
    context.corrections.window = 0.05
    c.dictate(heard)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    selectAndRetype(d, c)
    precondition(c.takeDictationCorrections().isEmpty)

    // Secure input at the dictation, during the fix, at the end, and with a piece waiting.
    for moment in ["dictation", "fix", "end", "waiting"] {
      (d, c) = field()
      IMKTestEnvironment.secure = moment == "dictation"
      c.dictate(heard); settle()
      IMKTestEnvironment.secure = false
      d.select(1, endingAt: 11); context.clicked()
      IMKTestEnvironment.secure = moment == "fix"
      c.typeWord(d, "yuan")
      IMKTestEnvironment.secure = false
      if moment == "waiting" {
        c.deactivateServer(d.field); c.activateServer(d.field)
        IMKTestEnvironment.secure = true
        precondition(!c.press(d, "\u{F700}", code: kVK_UpArrow))
        IMKTestEnvironment.secure = false
      }
      IMKTestEnvironment.secure = moment == "end"
      precondition(c.takeDictationCorrections().isEmpty, moment)
      IMKTestEnvironment.secure = false
    }
    // Without secure input the same steps give the piece.
    (d, c) = field()
    c.dictate(heard); settle()
    selectAndRetype(d, c)
    c.deactivateServer(d.field); c.activateServer(d.field)
    precondition(c.takeDictationCorrections() == fixed)
    print("Dictation corrections: select and retype, Backspace from the end, two fixes, rewriting, paste, undo, other field, unreadable app, two minutes and secure input passed")
  }
}
