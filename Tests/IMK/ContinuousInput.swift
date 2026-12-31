import AppKit
import Carbon

extension SquirrelApp {
  @MainActor static func runContinuousInput(_ app: SquirrelApplicationDelegate, scheme: String) {
    precondition(userDir.resolvingSymlinksInPath() == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath())
    setbuf(stdout, nil)
    app.config = SquirrelConfig()
    precondition(app.config!.openBaseConfig())
    NSApp.hide(nil)
    app.createTestPanel()
    let panel = app.panel!
    panel.level = .init(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 4)
    defer { panel.hide(); app.panel = nil; app.config?.close(); app.config = nil }
    let bridge = SquirrelDictationBridge()
    app.dictationBridge = bridge
    bridge.start()
    defer { bridge.stop(); app.dictationBridge = nil }
    SquirrelInputController.continuousInput(panel, scheme: scheme)
    SquirrelInputController.checkWarmActivation(app, scheme: scheme)
  }
}

extension SquirrelInputController {
  /// V2.1-PAL-55: macOS gives 小飞鼠 a new controller on every switch back to it. With the idle session
  /// open, the new controller's activateServer takes a fraction of what a session costs with no
  /// session open, which is what every switch cost before (test MacBook: about 118 ms). Both on this
  /// run, so a loaded Mac slows both.
  @MainActor static func checkWarmActivation(_ app: SquirrelApplicationDelegate, scheme: String) {
    let api = sharedRimeAPI
    func ms(_ work: () -> Void) -> Double {
      let start = DispatchTime.now().uptimeNanoseconds
      work()
      return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }
    var cold: [Double] = [], warm: [Double] = []
    for _ in 0..<5 {
      // No session open at all.
      api.cleanup_all_sessions()
      var s: RimeSessionId = 0
      cold.append(ms { s = api.create_session() })
      precondition(s != 0)
      _ = api.destroy_session(s)
      app.keepRimeWarm()
      // The previous controller is gone, as after a switch away: a new one activates.
      let f = IMKTextInput()
      f.bundle = "com.example.switch"
      autoreleasepool {
        let c = make(f)
        warm.append(ms { c.activateServer(f) })
        precondition(c.session != 0 && c.session != app.warmSession)
        c.deactivateServer(f)
      }
    }
    let coldMedian = cold.sorted()[2], warmMedian = warm.sorted()[2]
    print(String(format: "Switch back to 小飞鼠 %@: activateServer median %.1f ms with the idle session, a session with none open %.1f ms",
                 scheme, warmMedian, coldMedian))
    precondition(warmMedian * 5 < coldMedian, "activateServer \(warm) ms, a cold session \(cold) ms")
  }
}

extension SquirrelInputController {
  @MainActor static func continuousInput(_ panel: SquirrelPanel, scheme: String) {
    // 雾凇, without 长句增强 or with it (V2.1-ICE-8).
    let ice = scheme == "momonga_ice" || scheme == "ice-with-model"
    let field = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(field)
    c.activateServer(field)
    var clientResults: [[[String]]] = []
    func verifyComposition() {
      clientResults.append([field.marks, field.inserts])
    }
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    let syllables = ("ming tian zao shang wo men yi qi qu gong yuan san bu ran hou hui jia chi fan " +
      "xia wu zai qu tu shu guan kan shu wan shang he peng you yi qi qu kan dian ying hao ma").split(separator: " ")
    precondition(syllables.count == 41)
    var start: UInt64 = 0, received: UInt64 = 0
    field.hook = { if $0 == "insert" { received = DispatchTime.now().uptimeNanoseconds - start } }
    var samples = [String: [UInt64]]()
    var boundaryTimes = [UInt64]()
    func raw() -> String { sharedRimeAPI.get_input(c.session).map { String(cString: $0) } ?? "" }
    func key(_ value: String, _ code: Int = 0, event: String) {
      received = 0
      start = DispatchTime.now().uptimeNanoseconds
      let ok = c.key(value, code: UInt16(code))
      let elapsed = DispatchTime.now().uptimeNanoseconds - start
      precondition(ok && !panel.isKeyWindow && !panel.isMainWindow && !NSApp.isActive)
      samples[event, default: []].append(elapsed)
      // The first w after mingtianzaoshang used to stall in the LTS model.
      // Keep it separate from the hundreds of warm keystrokes in this band.
      if event == "burst.17-64", raw() == "mingtianzaoshangw" {
        boundaryTimes.append(elapsed)
      }
      if received > 0 { samples[event + ".insert", default: []].append(received) }
    }
    func check(_ prefix: String) {
      precondition(raw() == prefix && sharedRimeAPI.get_caret_pos(c.session) == prefix.utf8.count)
      precondition(field.inserts.isEmpty && c.hasActiveComposition)
      precondition(!c.preedit.isEmpty && field.marks.last == c.preedit)
    }
    func commit(_ event: String) {
      precondition(panel.shown)
      let picked = c.gridRows[c.gridActiveRow].items[c.gridActiveCol].text
      precondition(!picked.isEmpty)
      key(" ", kVK_Space, event: event)
      precondition(received > 0 && field.inserts == [picked] && !c.hasActiveComposition && !panel.shown)
      verifyComposition()
    }
    func run(_ parts: Int, delay: Double) {
      precondition(syllables.indices.contains(parts - 1))
      let input = syllables.prefix(parts).joined()
      field.inserts.removeAll()
      field.marks.removeAll()
      var prefix = ""
      for letter in input {
        if delay > 0 { RunLoop.main.run(until: Date().addingTimeInterval(delay)) }
        let band = prefix.count < 16 ? "1-16" : prefix.count < 64 ? "17-64" : "65+"
        key(String(letter), event: (delay > 0 ? "paced." : "burst.") + band)
        precondition(c.schemaId == (ice ? "momonga_ice" : "wanxiang"))
        if raw() == prefix {
          print("Limit: \(scheme), \(parts) syllables, \(prefix.count) letters, \(c.preedit)")
          // The pinned Wanxiang Lua processor counts candidate segments, not typed syllables.
          let segments = c.preedit.components(separatedBy: "〔").first!.split { $0 == " " || $0 == "'" }
          precondition(!ice && parts >= 38 && segments.count == 40)
          precondition(c.preedit.contains("已超最大输入长度") && segments.joined() == prefix)
          check(prefix)
          key("\u{1b}", kVK_Escape, event: "cancel")
          precondition(field.inserts.isEmpty && !c.hasActiveComposition && !panel.shown)
          verifyComposition()
          return
        }
        prefix.append(letter)
        check(prefix)
      }
      let edits = delay > 0 ? 0 : 3
      for _ in 0..<edits {
        prefix.removeLast()
        key("\u{7f}", kVK_Delete, event: "delete")
        check(prefix)
      }
      for letter in input.suffix(edits) {
        prefix.append(letter)
        key(String(letter), event: "retype")
        check(prefix)
      }
      precondition(!c.gridExpanded)
      commit("commit")
      print("Committed: \(scheme), \(parts) syllables, \(input.count) letters, \(field.inserts[0])")
    }
    for n in [4, 19, 28, 38, 39, 40, 41] { autoreleasepool { run(n, delay: 0) } }
    precondition(boundaryTimes.count == 6)
    let repeatMedian = boundaryTimes.dropFirst().sorted()[2]
    print("Input \(scheme) key17 first=\(boundaryTimes[0] / 1000) repeat_median=\(repeatMedian / 1000) us")
    autoreleasepool { run(28, delay: 0.04) }

    // Include window dismissal in the return time, even when insertText already ran.
    for glass in CandidateAppearance.Glass.allCases {
      panel.applyAppearance(CandidateAppearance(glass: glass))
      for delay in [0.0, 0.06, 0.12] {
        for action in ["direct", "right", "expanded"] {
          field.inserts.removeAll()
          field.marks.removeAll()
          let name = "\(glass.rawValue).\(Int(delay * 1000))ms"
          func wait() {
            if delay > 0 { RunLoop.main.run(until: Date().addingTimeInterval(delay)) }
          }
          key("x", event: name + ".x")
          check("x")
          wait()
          key("u", event: name + ".u")
          check("xu")
          wait()
          if action != "direct" {
            key("", kVK_RightArrow, event: name + ".right")
            precondition(c.gridActiveCol == 1)
            wait()
          }
          if action == "expanded" {
            key("", kVK_PageDown, event: name + ".expand")
            precondition(c.gridExpanded)
            RunLoop.main.run(until: Date().addingTimeInterval(0.23))
            key("", kVK_PageDown, event: name + ".page")
            precondition(c.gridActiveRow > 0)
          }
          precondition(field.inserts.isEmpty)
          commit(name + "." + action + ".commit")
        }
      }
    }
    // No English word has been learned. Check the prefix and full spelling in
    // the same composition, after the timed runs to preserve cold-start metrics.
    field.hook = nil
    // Relay the controller's actual marked-text and insertion ranges to AppKit
    // without selecting an input source or taking keyboard focus.
    let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
    editor.isRichText = false
    field.onMark = { editor.setMarkedText($0, selectedRange: $1, replacementRange: $2) }
    field.onInsert = { editor.insertText($0, replacementRange: $1) }
    var document = ""
    func checkEditor(_ appended: String) {
      document += appended
      precondition(editor.string.utf8.elementsEqual(document.utf8) && !editor.hasMarkedText())
      precondition(editor.selectedRange() == NSRange(location: document.utf16.count, length: 0))
    }
    field.inserts.removeAll()
    field.marks.removeAll()
    var spelling = ""
    for letter in "passenger" {
      spelling.append(letter)
      precondition(c.key(String(letter)))
      check(spelling)
      if spelling == "passen" || spelling == "passenger" {
        let pair = c.gridRows.first?.items.prefix(2).map(\.text) ?? []
        print("English completion: \(scheme) \(spelling) [\(c.preedit)] → \(pair)")
        precondition(c.preedit == spelling && pair == ["passenger", "passengers"])
      }
    }
    precondition(c.key(" ", code: UInt16(kVK_Space)))
    precondition(field.inserts == ["passenger"] && !c.hasActiveComposition && !panel.shown)
    checkEditor("passenger")
    verifyComposition()

    // A fresh deployment must use the managed scheme's punctuation. The
    // bundled profile would open a look-alike character menu on these keys.
    for (value, code, expected) in [("\\", kVK_ANSI_Backslash, "、"), ("~", kVK_ANSI_Grave, "~")] {
      field.inserts.removeAll()
      field.marks.removeAll()
      let handled = c.key(value, flags: value == "~" ? .shift : [], code: UInt16(code))
      print("Punctuation: \(scheme) \(value) handled=\(handled) inserts=\(field.inserts)")
      precondition(handled && field.inserts == [expected] && !c.hasActiveComposition && !panel.shown)
      checkEditor(expected)
      clientResults.append([field.marks, field.inserts])
    }
    func select(_ input: String, _ expected: String, number: Int = 1) {
      field.inserts.removeAll()
      field.marks.removeAll()
      for letter in input {
        precondition(c.key(String(letter), flags: letter.isUppercase ? .shift : []))
      }
      let items = c.gridRows.first?.items.map(\.text) ?? []
      print("Select: \(scheme) \(input) #\(number) \(items)")
      precondition(field.inserts.isEmpty && items.indices.contains(number - 1))
      precondition(items[number - 1].utf8.elementsEqual(expected.utf8))
      let code = [kVK_Space, kVK_ANSI_2, kVK_ANSI_3][number - 1]
      precondition(c.key(number == 1 ? " " : String(number), code: UInt16(code)))
      precondition(field.inserts.count == 1 && field.inserts[0].utf8.elementsEqual(expected.utf8))
      checkEditor(expected)
      precondition(!c.hasActiveComposition && !panel.shown)
      verifyComposition()
    }
    // Account for both ways a text client receives plain ASCII. The host
    // inserts a key itself only when the input method returns unhandled.
    select("nihao", "你好")
    sharedRimeAPI.set_option(c.session, "ascii_mode", true)
    field.inserts.removeAll()
    field.marks.removeAll()
    for letter in "Mac2026" {
      if !c.key(String(letter), flags: letter.isUppercase ? .shift : []) {
        field.insertText(String(letter), replacementRange: .empty)
      }
      precondition(!c.hasActiveComposition && !panel.shown)
    }
    precondition(field.inserts.joined() == "Mac2026")
    checkEditor("Mac2026")
    clientResults.append([field.marks, field.inserts])
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    select("shijie", "世界")
    if ice {
      select("compu", "computer", number: 3)
      select("iPhone", "iPhone")
      select("email", "email")
      // Verify the complete Unicode sequence reaching the client, including
      // variation selectors, joined glyphs, flags and keycaps.
      select("kaixin", "😄", number: 2)
      select("zhongguo", "🇨🇳", number: 2)
      select("chengxuyuan", "👩‍💻", number: 3)
      select("hongxin", "❤️", number: 2)
      select("yi", "1️⃣", number: 2)
      // Short English words can also be Pinyin. Return must preserve the
      // exact spelling even when Space would choose a Chinese candidate.
      for word in ["test", "app", "you"] {
        field.inserts.removeAll()
        field.marks.removeAll()
        for letter in word { precondition(c.key(String(letter))) }
        precondition(raw() == word && field.inserts.isEmpty)
        precondition(c.key("\r", code: UInt16(kVK_Return)))
        precondition(field.inserts == [word] && !c.hasActiveComposition && !panel.shown)
        checkEditor(word)
        verifyComposition()
      }
    }
    // V2-T1-1: with the bar showing, a digit, '-', '=' or '+' that continues
    // a mode the scheme recognizes is part of what is being typed. So is '+'
    // after English with capitals. V2-T1-2: numpad digits pick from the
    // highlighted row exactly like the top row, also after the row moved.
    func press(_ value: String, _ code: Int = 0, _ flags: NSEvent.ModifierFlags = []) {
      precondition(c.key(value, flags: flags, code: UInt16(code)))
    }
    func begin(_ typed: String) {
      field.inserts.removeAll()
      field.marks.removeAll()
      for (index, letter) in typed.enumerated() {
        press(String(letter), 0, letter.isUppercase || letter == "+" ? .shift : [])
        if index == 0 { precondition(panel.shown && !c.gridRows.isEmpty, "no candidates for \(letter)") }
      }
    }
    func keypad(_ digit: Int) {
      let codes = [kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
                   kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9]
      press(String(digit), codes[digit], .numericPad)
    }
    func cancel(_ typed: String) {
      print("Rime keys: \(scheme) \(typed) → \(raw()) \(c.gridRows.first?.items.prefix(3).map(\.text) ?? [])")
      precondition(raw() == typed && field.inserts.isEmpty && !c.gridExpanded)
      press("\u{1b}", kVK_Escape)
      precondition(field.inserts.isEmpty && !c.hasActiveComposition && !panel.shown)
      checkEditor("")
      verifyComposition()
    }
    func committed(_ expected: String) {
      precondition(field.inserts == [expected] && !c.hasActiveComposition && !panel.shown, "\(field.inserts)")
      checkEditor(expected)
      verifyComposition()
    }
    func space(_ typed: String, _ expected: String) {
      let first = c.gridRows.first?.items.first?.text
      print("Rime keys: \(scheme) \(typed) → \(raw()) \(first ?? "")")
      precondition(raw() == typed && first == expected)
      press(" ", kVK_Space)
      committed(expected)
    }
    var keyCases = 0
    if ice {
      begin("v1")
      let third = c.gridRows.first?.items.dropFirst(2).first?.text
      print("Rime keys: \(scheme) v1 → \(raw()) \(c.gridRows.first?.items.prefix(3).map(\.text) ?? [])")
      precondition(raw() == "v1" && third == "壹")
      press("3", kVK_ANSI_3)
      committed("壹")
      begin("v")
      keypad(1)
      cancel("v1")
      keyCases += 2
    } else {
      begin("V1+2=")
      cancel("V1+2=")
      begin("R123")
      space("R123", "一百二十三")
      begin("U4e00")
      space("U4e00", "一")
      begin("/1")
      cancel("/1")
      keyCases += 4
    }
    begin("C+")
    committed("C+")
    field.inserts.removeAll()
    field.marks.removeAll()
    press("+", 0, .shift)
    precondition(field.inserts == ["+"] && !c.hasActiveComposition && !panel.shown)
    checkEditor("+")
    clientResults.append([field.marks, field.inserts])
    begin("nihao")
    let row = c.gridRows[0].items.count
    if row < 9 {
      for digit in (row + 1)...9 {
        keypad(digit)
        precondition(raw() == "nihao" && field.inserts.isEmpty && !c.gridExpanded)
      }
    }
    press("=")
    precondition(c.gridExpanded && c.gridActiveRow == 1 && raw() == "nihao")
    press("-")
    precondition(c.gridExpanded && c.gridActiveRow == 0 && raw() == "nihao")
    press("-")
    precondition(!c.gridExpanded && c.gridActiveRow == 0 && raw() == "nihao")
    cancel("nihao")
    // Every candidate of a single syllable covers the whole input.
    begin("shi")
    press("=")
    precondition(c.gridExpanded && c.gridActiveRow == 1 && raw() == "shi")
    let highlighted = c.gridRows[1].items[1].text
    keypad(2)
    print("Rime keys: \(scheme) shi = numpad 2 → \(field.inserts)")
    committed(highlighted)
    keyCases += 4

    print("AppKit client: \(scheme) \(editor.string)")
    c.deactivateServer(field)
    let extraIceCases = ice ? 11 : 0
    precondition(clientResults.count == 14 + 9 * CandidateAppearance.Glass.allCases.count + extraIceCases + keyCases)
    for suffix in [".x", ".u", ".commit", ".commit.insert"] {
      let group = samples.filter { $0.key.hasSuffix(suffix) }.flatMap(\.value)
      precondition(group.count == 9 * CandidateAppearance.Glass.allCases.count)
      samples["all-glass" + suffix] = group
    }
    for event in samples.keys.sorted() {
      let values = samples[event]!.sorted()
      if values.count < 10 {
        print("Input \(scheme) \(event) us=\(values.map { $0 / 1000 })")
        continue
      }
      func us(_ percentile: Int) -> UInt64 { values[(values.count * percentile - 1) / 100] / 1000 }
      print("Input \(scheme) \(event) n=\(values.count) p50=\(us(50)) p95=\(us(95)) max=\(us(100)) us")
    }
    measureTypingRecord(panel, scheme: scheme)
    measureTextBeforeCursor(panel, scheme: scheme)
    checkTraditionalContext(panel, schema: ice ? "momonga_ice" : "wanxiang")
    if scheme == "base" { checkSimplifiedDictionary() }
    if ["with-model", "ice-with-model"].contains(scheme),
       FileManager.default.fileExists(atPath: SquirrelApp.userDir.appendingPathComponent("lm_rerank/gpt2.gguf").path) {
      // 雾凇 has 今天天气很好 as one word: a sentence there instead.
      let letters = ice ? "tamenzaigongsijiaban" : "jintiantianqihenhao"
      checkLanguageModelContext(panel, letters: letters)
      checkLanguageModelTime(panel, letters: letters)
    }
  }
}
