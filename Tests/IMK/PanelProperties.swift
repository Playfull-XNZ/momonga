import AppKit
import Carbon

// Keep the actual window lifecycle, counting calls into AppKit.
class NSPanel: AppKit.NSPanel {
  var frontCalls = 0, frameCalls = 0, shadowCalls = 0
  /// A window server busy with another app, as for ControlCenter every ~30 s.
  var windowDelay: TimeInterval = 0
  private func wait() { if windowDelay > 0 { usleep(useconds_t(windowDelay * 1_000_000)) } }
  override func orderFrontRegardless() { frontCalls += 1; wait(); super.orderFrontRegardless() }
  override func orderOut(_ sender: Any?) { wait(); super.orderOut(sender) }
  override func setFrame(_ rect: NSRect, display flag: Bool) {
    frameCalls += 1
    wait()
    super.setFrame(rect, display: flag)
  }
  override func invalidateShadow() { shadowCalls += 1; super.invalidateShadow() }
}

extension SquirrelApp {
  // Only individual syllables are in the fixture. Rime must form the sentence.
  static let sentence = "明天早上我们一起去公园散步然后回家吃饭"
  static let syllables = "ming tian zao shang wo men yi qi qu gong yuan san bu ran hou hui jia chi fan".split(separator: " ")

  static func makeFixtures() throws {
    // An old YAML theme must not override the native candidate bar.
    let theme = """
    config_version: "1"
    status_icon: {show: false}
    style:
      alpha: 0
      capsule: false
      capsule_width: 540
      capsule_expand_rows: 3
      capsule_grid_columns: 4
      candidate_list_layout: stacked
      text_orientation: vertical
      inline_preedit: false
      color_scheme: lite
      color_scheme_dark: dark
    preset_color_schemes:
      lite: {candidate_text_color: '0x111111'}
      dark: {candidate_text_color: '0xEEEEEE'}
    """
    // Like Wanxiang 18.4.1's Backspace limit: once a Backspace empties the input,
    // later ones are accepted until a key release, which macOS never delivers.
    let holdBackspace = """
    local M = {}
    function M.init(env) env.previous = -1 end
    function M.func(key, env)
      local input = env.engine.context.input
      if key:release() then env.previous = -1 return 2 end
      if key.keycode ~= 0xff08 then return 2 end
      if env.previous == 1 and #input == 0 then return 1 end
      env.previous = #input
      return 2
    end
    return M
    """
    let schema = """
    schema: {schema_id: probe, name: probe, version: '1'}
    engine:
      processors: [lua_processor@*hold_backspace, recognizer, speller, punctuator, selector, navigator, express_editor]
      segmentors: [abc_segmentor, punct_segmentor, fallback_segmentor]
      translators: [punct_translator, script_translator]
    menu: {page_size: 9}
    recognizer:
      patterns: {amount: "^fan[0-9]+$"}
    speller: {alphabet: abcdefghijklmnopqrstuvwxyz}
    translator: {dictionary: probe, enable_user_dict: false, enable_sentence: true, enable_completion: false}
    punctuator:
      half_shape: {';': '；'}
    key_binder:
      bindings:
        - {when: has_menu, accept: period, send: Page_Down}
        - {when: paging, accept: comma, send: Page_Up}
        - {when: has_menu, accept: bracketright, send: Page_Down}
        - {when: paging, accept: bracketleft, send: Page_Up}
    """
    precondition(syllables.count == sentence.count)
    let words = (0..<96).map { "\(UnicodeScalar(0x4e00 + $0)!)\txu\t\(1000 - $0)\n" }.joined()
      + zip(sentence, syllables).map { "\($0)\t\($1)\t100\n" }.joined()
    try FileManager.default.createDirectory(at: userDir.appendingPathComponent("shared"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: userDir.appendingPathComponent("lua"), withIntermediateDirectories: true)
    for (file, text) in [
      ("lua/hold_backspace.lua", holdBackspace),
      ("shared/default.yaml", "config_version: '1'\nschema_list: [{schema: probe}]\n"),
      ("shared/squirrel.yaml", theme), ("probe.schema.yaml", schema),
      ("probe.dict.yaml", "---\nname: probe\nversion: '1'\n...\n" + words)
    ] { try Data(text.utf8).write(to: userDir.appendingPathComponent(file)) }
  }

  @MainActor static func runPanelChecks(_ app: SquirrelApplicationDelegate) throws {
    precondition(userDir.resolvingSymlinksInPath().path == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path)
    try CandidateAppearance(capsuleWidth: 267).save(in: userDir)
    app.config = SquirrelConfig()
    precondition(app.config!.openBaseConfig() && app.config!.getBool("status_icon/show") == false)
    NSApp.hide(nil)
    precondition(NSApp.isHidden)
    app.createTestPanel()
    let panel = app.panel!
    defer { panel.hide(); app.panel?.hide(); app.panel = nil; app.config?.close(); app.config = nil }
    precondition(panel.activeTheme.capsuleWidth == 267 && panel.alphaValue == 1)
    precondition(panel.activeTheme.capsuleExpandRows == 5 && panel.activeTheme.capsuleGridColumns == 6)
    panel.alphaValue = 0 // Exercise real WindowServer ordering without drawing over the desktop.
    precondition(panel.styleMask.contains(.nonactivatingPanel) && !panel.hidesOnDeactivate && !panel.canHide)
    precondition(!panel.canBecomeKey && !panel.canBecomeMain)
    precondition(panel.animationBehavior == .none)
    precondition(panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]))
    panel.checkPlacement()
    panel.checkStatus()
    panel.checkReducedMotion()
    try panel.checkGlassSettings()
    precondition(!NSApp.isActive && !NSApp.isHidden)
    precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid())
    try SquirrelInputController.checkClients(panel)
    try SquirrelInputController.checkPaging(panel)
    SquirrelInputController.checkRimeOwnedKeys(panel)
    SquirrelInputController.checkSentence(panel)
    SquirrelInputController.checkDrawAfterKey(panel)
    SquirrelInputController.checkKeysFromRunLoop(panel)
    SquirrelInputController.measureBar(panel)
    SquirrelInputController.checkBackspaceWithoutComposition()
    SquirrelInputController.checkCapsLockEndsComposition()
    SquirrelInputController.checkHandoffs(app, panel)
    SquirrelInputController.checkTypingRecord(panel)
    SquirrelInputController.checkTypingRecordRandom(panel)
    try SquirrelInputController.checkReadsWaitForReply(app)
    SquirrelInputController.checkTextBeforeCursor(panel)
    SquirrelInputController.checkTextBeforeCursorRandom(panel)
    SquirrelInputController.checkSimplifiedContext()
    SquirrelInputController.checkDictationCorrections(panel)
    app.checkMaintenance(panel)
    app.checkStartup()
    panel.hide()
    try FileManager.default.removeItem(at: CandidateAppearance.url(in: userDir))
    app.reloadAppearance()
    let fallback = app.panel!.activeTheme
    precondition(fallback.capsuleWidth == 397 && fallback.font.pointSize == 16 && fallback.capsuleLabelFont.pointSize == 9)
    print("Panel: hidden launch, ownership, paging, geometry, colors and redeployment passed")
  }
}

// Only the controller fixture sees this source. Do not sample keys held by
// the person running the tests or inject session-wide modifier events.
private enum CGEventSource {
  static var flags = CGEventFlags()
  static func flagsState(_ state: CGEventSourceStateID) -> CGEventFlags {
    precondition(state == .combinedSessionState)
    return flags
  }
}

extension SquirrelInputController {
  private func key(_ value: String, flags: NSEvent.ModifierFlags = [], code: UInt16 = 0) -> Bool {
    let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0,
        context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: code)!
    return handle(e, client: client)
  }

  // V2.1-KEY-4: with Caps Lock on, Space, Return, Backspace and Esc went to the app while Rime
  // kept the letters. The app put a space over them and the next letter brought them all back.
  static func checkCapsLockEndsComposition() {
    let field = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(field)
    c.activateServer(field)
    defer { c.deactivateServer(field) }
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    func input() -> String { sharedRimeAPI.get_input(c.session).map { String(cString: $0) } ?? "" }
    let keys: [(String, Int)] = [(" ", kVK_Space), ("\r", kVK_Return),
      ("\u{1b}", kVK_Escape), ("\u{8}", kVK_Delete), ("1", kVK_ANSI_1)]
    for (value, code) in keys {
      var seen = [[String]]()
      for lock: NSEvent.ModifierFlags in [[], .capsLock] {
        field.inserts.removeAll()
        precondition(c.key("x") && c.key("u") && input() == "xu")
        precondition(c.key(value, flags: lock, code: UInt16(code)), "key \(code) went to the app")
        precondition(input() == (code == kVK_Delete ? "x" : ""), "key \(code) \(lock) left \(input())")
        if c.hasActiveComposition { precondition(c.key("\u{1b}", code: UInt16(kVK_Escape))) }
        precondition(!c.hasActiveComposition)
        seen.append(field.inserts)
      }
      precondition(seen[0] == seen[1], "key \(code): \(seen)")
    }
    // With nothing typed, the keys are the app's, as without Caps Lock.
    for (value, code) in keys.dropLast() {
      precondition(!c.key(value, flags: .capsLock, code: UInt16(code)))
    }
  }

  // Production fault: in Safari, Backspace stopped deleting until a modifier was
  // pressed. Selecting text still worked because the page deleted it itself.
  static func checkBackspaceWithoutComposition() {
    let field = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(field)
    c.activateServer(field)
    defer { c.deactivateServer(field) }
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    let backspace = "\u{8}", code = UInt16(kVK_Delete)
    for flags: NSEvent.ModifierFlags in [[], .shift, .control, .option] {
      precondition(c.key("x") && c.hasActiveComposition)
      precondition(c.key(backspace, code: code) && !c.hasActiveComposition)
      for _ in 0..<3 { precondition(!c.key(backspace, flags: flags, code: code)) }
      precondition(c.key("x") && c.key("u") && c.key(" ") && !c.hasActiveComposition && !field.inserts.isEmpty)
      precondition(!c.key(backspace, flags: flags, code: code))
    }
    print("Backspace: an empty composition leaves deletion to the app, with or without modifiers")
  }

  static func checkSentence(_ panel: SquirrelPanel) {
    let field = IMKTextInput()
    field.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(field)
    c.activateServer(field)
    defer { c.deactivateServer(field) }
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    for copies in [1, 2, 4] {
      let raw = String(repeating: SquirrelApp.syllables.joined(), count: copies)
      let expected = String(repeating: SquirrelApp.sentence, count: copies)
      field.inserts.removeAll()
      var prefix = ""
      func checkPrefix() {
        precondition(c.hasActiveComposition && field.inserts.isEmpty)
        precondition(sharedRimeAPI.get_input(c.session).map { String(cString: $0) } == prefix)
        precondition(sharedRimeAPI.get_caret_pos(c.session) == prefix.utf8.count)
        precondition(field.marks.last == c.preedit && !c.preedit.isEmpty)
        precondition(!panel.isKeyWindow && !panel.isMainWindow && !NSApp.isActive)
      }
      for letter in raw {
        prefix.append(letter)
        precondition(c.key(String(letter)))
        checkPrefix()
      }
      precondition(panel.shown && c.gridRows.first?.items.first?.text == expected)
      for _ in 0..<3 {
        prefix.removeLast()
        precondition(c.key("\u{7f}", code: UInt16(kVK_Delete)))
        checkPrefix()
      }
      for letter in raw.suffix(3) {
        prefix.append(letter)
        precondition(c.key(String(letter)))
        checkPrefix()
      }
      precondition(c.key(" ", code: UInt16(kVK_Space)))
      precondition(field.inserts == [expected] && !c.hasActiveComposition && !panel.shown)
      print("Sentence: \(raw.count) letters, \(expected.count) characters, edit and single commit passed")
    }
  }

  static func checkPaging(_ panel: SquirrelPanel) throws {
    let a = IMKTextInput()
    a.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    var events = [String]()
    a.hook = { events.append($0) }
    let c = make(a)
    precondition(events.isEmpty)
    c.activateServer(a)
    defer { c.deactivateServer(a) }
    precondition(events == ["bundle"])
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    func start() {
      events.removeAll()
      precondition(c.key("x") && c.key("u"))
      precondition(c.gridItems.count >= 16 && !c.gridExpanded && panel.shown && panel.windowNumber >= 0)
      precondition(!panel.isKeyWindow && !panel.isMainWindow && !NSApp.isActive)
      precondition((1...2).contains(events.filter { $0 == "rect" }.count), events.description)
      events.removeAll()
    }
    // Shrinking a live, collapsed bar may require expanding to keep the selection visible.
    let initial = panel.activeTheme.appearance
    try panel.reload(CandidateAppearance(capsuleWidth: 540))
    start()
    let last = c.gridRows[0].items.count - 1
    precondition(last > panel.activeTheme.capsuleGridColumns)
    for _ in 0..<last { precondition(c.key("", code: UInt16(kVK_RightArrow))) }
    precondition(!c.gridExpanded && c.gridActiveCol == last)
    let selected = c.gridRows[0].items[last]
    let session = c.session
    let marks = a.marks
    events.removeAll()
    for appearance in [initial, CandidateAppearance(capsuleWidth: 340, fontPoint: 18), initial] {
      try panel.reload(appearance)
      precondition(c.gridExpanded && c.gridRows[c.gridActiveRow].items[c.gridActiveCol] == selected)
      precondition(c.gridActiveRow >= c.gridScrollTopRow && c.gridActiveRow < c.gridScrollTopRow + panel.activeTheme.capsuleExpandRows)
      precondition(c.session == session && c.preedit == "xu" && a.marks == marks && events.isEmpty)
    }
    precondition(c.key(" ", code: UInt16(kVK_Space)) && a.inserts == [selected.text])
    start()
    precondition(c.key(".") && c.gridExpanded)
    try panel.reload(CandidateAppearance(capsuleWidth: 280))
    let next = c.gridRows[1].items[0]
    try panel.checkDynamicClick(index: next.globalIndex, restoredAppearance: initial)
    precondition(a.inserts == [selected.text, next.text] && !c.hasActiveComposition)
    start()
    precondition(panel.endPosition == panel.position && panel.frame.maxY < panel.position.minY)
    try panel.reload(CandidateAppearance(capsulePlacement: "inline_right", capsuleWidth: 267))
    precondition(events.isEmpty && panel.frame.maxY < panel.position.minY)
    c.commitComposition(a)
    start()
    precondition(panel.endPosition != panel.position && panel.frame.minX > panel.endPosition.maxX)
    try panel.reload(initial)
    c.commitComposition(a)
    for (down, up) in [(".", ","), ("]", "[")] {
      for depth in [1, 2, 4, 9] {
        start()
        let count = c.gridRows[0].items.count
        precondition(count < 9)
        for digit in (count + 1)...9 {
          let old = a.inserts.count
          precondition(c.key(String(digit)) && a.inserts.count == old && c.hasActiveComposition)
        }
        for row in 1...depth {
          precondition(c.key(down) && c.gridActiveRow == row && c.gridActiveCol == 0)
          precondition(c.gridRows[row].items[0].globalIndex == row * panel.activeTheme.capsuleGridColumns)
          precondition(c.gridScrollTopRow <= row && c.gridScrollTopRow + panel.activeTheme.capsuleExpandRows > row)
        }
        for row in (1..<depth).reversed() {
          precondition(c.key(up) && c.gridActiveRow == row)
        }
        precondition(c.key("", code: UInt16(kVK_RightArrow)) && c.gridActiveCol == 1)
        precondition(!events.contains("rect") && !events.contains("bundle"))
        let expected = c.gridRows[1].items[1].text
        let before = a.inserts.count
        if depth == 1 { c.prepareForDictation() }
        else if depth == 2 { precondition(c.key("2")) }
        else if depth == 4 { precondition(c.key(" ", code: UInt16(kVK_Space))) }
        else { precondition(c.key(";")) }
        let inserted = a.inserts.dropFirst(before).joined()
        precondition(inserted == expected + (depth == 9 ? "；" : ""), "expected \(expected) at \(depth), got \(inserted)")
        precondition(!c.hasActiveComposition)
      }
    }
    // Refreshing the same Rime page must preserve both the highlighted
    // candidate and the cached caret. A page change steps exactly one row.
    start()
    let first = c.gridRows[0].items[0]
    for row in [1, 2, 3, 2, 1, 0] {
      precondition(c.page(up: c.gridActiveRow > row))
      precondition(c.gridExpanded && c.gridActiveRow == row && c.gridActiveCol == 0)
      precondition(c.key("", code: UInt16(kVK_RightArrow)))
      let item = c.gridRows[row].items[1]
      c.rimeUpdate()
      precondition(c.gridActiveRow == row && c.gridActiveCol == 1 && c.gridRows[row].items[1] == item)
      precondition(c.gridRows[0].items[0] == first && !events.contains("rect"))
    }
    c.commitComposition(a)
    for _ in 0...2 {
      start()
      for _ in 0...4 { c.scrollCapsuleGrid(down: true) }
      for _ in 0...4 { c.scrollCapsuleGrid(down: false) }
      precondition(c.gridExpanded && c.gridScrollTopRow == 0 && !events.contains("rect"))
      c.activateServer(a)
      precondition(c.preedit == "xu" && c.hasActiveComposition)
      c.commitComposition(a)
      precondition(a.inserts.last == "xu")
    }
  }

  // With the bar showing, numpad digits pick only what the highlighted row
  // shows, like the top row, and a key that continues an input the schema
  // recognizes reaches Rime instead of selecting.
  static func checkRimeOwnedKeys(_ panel: SquirrelPanel) {
    let a = IMKTextInput()
    a.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
    let c = make(a)
    c.activateServer(a)
    defer { c.deactivateServer(a) }
    sharedRimeAPI.set_option(c.session, "ascii_mode", false)
    func raw() -> String { sharedRimeAPI.get_input(c.session).map { String(cString: $0) } ?? "" }
    let keypad = [kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
                  kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9]
    func pad(_ digit: Int) -> Bool { c.key(String(digit), flags: .numericPad, code: UInt16(keypad[digit])) }
    // V2-T1-2: Rime's page holds nine words, more than the row shows.
    precondition(c.key("x") && c.key("u"))
    let count = c.gridRows[0].items.count
    precondition(count < 9 && c.gridItems.count >= 9)
    for digit in (count + 1)...9 {
      precondition(pad(digit) && a.inserts.isEmpty && raw() == "xu" && !c.gridExpanded)
    }
    // Plain pinyin keeps '=' and '-' for moving through the rows.
    precondition(c.key("=") && c.gridExpanded && c.gridActiveRow == 1 && raw() == "xu")
    precondition(c.key("-") && c.gridExpanded && c.gridActiveRow == 0 && raw() == "xu")
    precondition(c.key("-") && !c.gridExpanded && c.gridActiveRow == 0 && raw() == "xu")
    precondition(c.key("=") && c.gridActiveRow == 1)
    let expected = c.gridRows[1].items[1].text
    precondition(pad(2) && a.inserts == [expected] && !c.hasActiveComposition)
    // V2-T1-1: the digit continues the recognized "fan1", not a pick of 饭.
    precondition(c.key("f") && c.key("a") && c.key("n") && panel.shown && !c.gridRows.isEmpty)
    precondition(c.key("1") && raw() == "fan1" && a.inserts == [expected])
    c.commitComposition(a)
    precondition(a.inserts == [expected, "fan1"] && !c.hasActiveComposition)
  }

}

extension SquirrelApplicationDelegate {
  func createTestPanel() { createCandidatePanel() }
}

extension SquirrelPanel {
  func reload(_ appearance: CandidateAppearance) throws {
    try appearance.save(in: SquirrelApp.userDir)
    NSApp.squirrelAppDelegate.reloadAppearance()
    precondition(activeTheme.appearance == appearance)
  }

  func checkPlacement() {
    let height = (NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first)!.frame.height
    let left = NSRect(x: 10, y: 160, width: 520, height: 540)
    let right = NSRect(x: 560, y: 10, width: 480, height: 580)
    var calls = 0
    var windows: [(CGRect, Int)] = [(left, 0), (right, 0)]
    func probe(_ bundle: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 10) -> Bool {
      clientBundleID = bundle
      let start = NSRect(x: x, y: height - y - 10, width: 1, height: 20)
      let end = start.offsetBy(dx: width, dy: 0)
      return inlineAnchor(for: bundle, start: start, end: end) { _ in
        calls += 1
        return windows
      } != nil
    }
    let browser = "com.google.Chrome"
    for w in stride(from: CGFloat(1), through: 120, by: 5) {
      precondition(probe("com.apple.Spotlight", 120, 220, w))
      precondition(!probe("com.apple.Terminal", 120, 220, w))
      precondition(probe(browser, 120, 220, w))
    }
    precondition(calls == 1)
    precondition(!probe(browser, 660, 220) && calls == 2)
    precondition(!probe(browser, 660, 244) && calls == 3)
    let start = NSRect(x: 660, y: height - 254, width: 1, height: 20)
    precondition(!needsEndPosition(for: browser, startPos: start, expanded: false))
    cachedPlacement?.time -= 2
    precondition(needsEndPosition(for: browser, startPos: start, expanded: false))
    windows.append((NSRect(x: 600, y: 260, width: 220, height: 80), 1))
    precondition(probe(browser, 660, 244) && calls == 4)
    precondition(!probe(browser, 660, 344) && calls == 5)
    // The cheap preflight and placement decision must agree. Only an
    // uncached browser field needs to inspect window geometry.
    let at = NSRect(x: 660, y: height - 354, width: 1, height: 20)
    precondition(!needsEndPosition(for: browser, startPos: at, expanded: false))
    for bundle in ["com.apple.Spotlight", "com.apple.Safari", "com.apple.Terminal"] {
      precondition(!needsEndPosition(for: bundle, startPos: at, expanded: true))
      let inline = probe(bundle, 120, 220)
      let other = NSRect(x: 120, y: height - 230, width: 1, height: 20)
      precondition(needsEndPosition(for: bundle, startPos: other, expanded: false) == inline)
    }
    precondition(calls == 6)
    for x: CGFloat in [-50000, 50000] {
      position = .init(x: x, y: x, width: 1, height: 18)
      currentScreen()
      precondition(screenRect == (NSScreen.main ?? NSScreen.screens.first)!.frame)
    }
    clientBundleID = "example.test"
    position = .init(x: 150, y: 370, width: 1, height: 18)
  }

  func checkGlassSettings() throws {
    let previous = activeTheme.appearance
    let appMode = NSApp.appearance
    defer { NSApp.appearance = appMode; hide() }
    update(preedit: "xu", selRange: .init(location: 0, length: 2), caretPos: 2,
           candidates: ["许", "徐"], labels: ["1", "2"], highlighted: 1, page: 0, lastPage: false)
    for host in [NSAppearance.Name.darkAqua, .aqua] {
      NSApp.appearance = NSAppearance(named: host)
      for mode in [CandidateAppearance.Mode.light, .dark, .system] {
        for shape in CandidateAppearance.Shape.allCases {
          for material in CandidateAppearance.Glass.allCases {
            var value = previous
            value.mode = mode
            value.accent = .purple
            value.shape = shape
            value.glass = material
            try reload(value)
            let target = mode == .system ? host : (mode == .light ? .aqua : .darkAqua)
            precondition(NSApp.appearance?.name == host && surface.glass == material)
            precondition(capsuleView.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == target)
            precondition(preeditLine.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == target)
            precondition(preeditLine.accent == value.accentColor && preeditLine.text.string == "xu")
            precondition(page?.highlighted == 1 && page?.items.count == 2 && !isKeyWindow && !isMainWindow)
            if #available(macOS 26.0, *) {
              let back = capsuleBack as! CandidateGlassBackground
              back.layoutSubtreeIfNeeded()
              let glass = back.material
              let scale = CandidateAppearance.Glass.materialScale
              precondition(scale == 2)
              precondition(glass.style == .regular && glass.frame == back.bounds)
              precondition(glass.bounds.size == NSSize(width: back.bounds.width * scale, height: back.bounds.height * scale))
              precondition(glass.cornerRadius == (shape == .capsule ? 16 : 10) * scale)
              precondition(surface.frame == back.bounds && surface.bounds == back.bounds)
              precondition(capsuleView.convert(capsuleView.bounds, to: back).size == capsuleView.fittedSize)
              precondition(glass.tintColor == nil)
            }
          }
        }
      }
    }
    try reload(previous)
    print("Glass: 36 live mode, material and shape transitions preserved text, selection and focus")
  }

  private func checkInlineAnchors(_ present: () -> Void) {
    let bundle = clientBundleID
    defer { clientBundleID = bundle; cachedPlacement = nil }
    let screen = screenRect
    let safe = screen.insetBy(dx: 6, dy: 6)
    let browser = "com.apple.Safari"
    let base = NSRect(x: screen.minX + 25, y: screen.midY.rounded(), width: 1, height: 16)
    // The browser window classifier is exercised in checkPlacement. Supply
    // its positive cache result here so no browser or WindowServer probe is needed.
    func addressBar(_ start: NSRect, dx: CGFloat, dy: CGFloat = 0) {
      position = start
      endPosition = NSRect(x: start.minX + dx, y: start.minY + dy, width: 0, height: start.height)
      clientBundleID = browser
      cachedPlacement = (PlacementKey(browser, start), ProcessInfo.processInfo.systemUptime, .addressBar)
      present()
      precondition(safe.contains(frame))
    }
    let automatic = CandidateAppearance(capsuleWidth: 267)
    applyAppearance(automatic)
    for dx: CGFloat in [18, 53, 110] {
      addressBar(base, dx: dx)
      precondition(frame.minX == endPosition.minX - 1 && frame.midY == endPosition.minY + 2)
    }
    clientBundleID = "com.apple.Spotlight"
    present()
    precondition(frame.minX == endPosition.maxX + 4 && frame.midY == endPosition.midY)
    applyAppearance(CandidateAppearance(capsulePlacement: "inline_right", capsuleWidth: 267))
    addressBar(base, dx: 53)
    precondition(frame.minX == endPosition.maxX + 4 && frame.midY == endPosition.midY)
    applyAppearance(automatic)
    for start in [
      NSRect(x: screen.minX + 1, y: base.minY, width: 1, height: 16),
      NSRect(x: screen.maxX - 40, y: base.minY, width: 1, height: 16),
      NSRect(x: base.minX, y: screen.minY + 4, width: 1, height: 16),
      NSRect(x: base.minX, y: screen.maxY - 16, width: 1, height: 16)
    ] {
      addressBar(start, dx: 4)
      precondition(frame.maxY < start.minY || frame.minY > start.maxY)
    }
    addressBar(base, dx: 8, dy: -16)
    precondition(frame.maxY == endPosition.minY - 6)
    addressBar(NSRect(x: base.minX, y: screen.minY + 20, width: 1, height: 16), dx: 8, dy: -16)
    precondition(frame.minY == position.maxY + 6)
  }

  func checkStatus() {
    let rows = SquirrelCapsuleView.packRows(items: [.init(globalIndex: 0, text: "字")], theme: activeTheme, expanded: false)
    func present() {
      updateDynamicCapsule(rows: rows, expanded: false, activeRow: 0, activeCol: 0,
                           scrollTopRow: 0, hasMoreCandidates: true)
    }
    present()
    precondition(!isOpaque && backgroundColor.alphaComponent == 0)
    precondition(!capsuleBack.isHidden && capsuleView.superview === surface && !capsuleView.isHidden && preeditLine.isHidden)
    if #available(macOS 26.0, *) {
      let glass = (capsuleBack as! CandidateGlassBackground).material
      precondition(surface.superview === capsuleBack && glass.style == .regular && glass.tintColor == nil)
      precondition(glass.cornerRadius * 2 == capsuleView.fittedSize.height * CandidateAppearance.Glass.materialScale)
      glass.tintColor = .red
      present()
      precondition(glass.tintColor == nil)
    } else {
      let material = capsuleBack as! NSVisualEffectView
      precondition(material.blendingMode == .behindWindow && material.state == .active)
    }
    let counts = (frontCalls, frameCalls, shadowCalls)
    precondition(isVisible && windowNumber >= 0 && frontCalls == 1)
    for _ in 0..<12 { present() }
    precondition((frontCalls, frameCalls, shadowCalls) == counts, "Unexpected repeat invalidation")
    let saved = (activeTheme.appearance, position, endPosition)
    for point in [12, 16, 28] {
      applyAppearance(CandidateAppearance(capsulePlacement: "below", capsuleWidth: 267, fontPoint: point))
      for y in [screenRect.midY, screenRect.minY + 8] {
        position = .init(x: screenRect.minX + 130, y: y, width: 1, height: 18)
        present()
        guard let textX = capsuleView.selectedTextX else { preconditionFailure("Missing candidate") }
        precondition(abs(frame.minX + textX - position.minX) <= 1)
        if point == 16 {
          precondition(abs(textX - 16) < 0.1)
          precondition(abs(position.minX - frame.minX - 16) <= 0.5)
        }
        let gap = y == screenRect.midY ? position.minY - frame.maxY : frame.minY - position.maxY
        precondition(abs(gap - 6) <= 0.5, "Unexpected gap \(gap)")
      }
      for x in [screenRect.minX + 1, screenRect.maxX - 1] {
        position = .init(x: x, y: screenRect.midY, width: 1, height: 18)
        present()
        precondition(frame.minX >= screenRect.minX + 6 && frame.maxX <= screenRect.maxX - 6)
      }
    }
    // A circular one-character selection and a wider word must share the same window origin.
    applyAppearance(CandidateAppearance(capsulePlacement: "below", capsuleWidth: 267, capsuleHeight: 48, fontPoint: 12))
    position = .init(x: screenRect.minX + 130, y: screenRect.midY, width: 1, height: 18)
    present()
    let anchor = frame.minX
    for expanded in [false, true, false] {
      let long = SquirrelCapsuleView.packRows(items: [.init(globalIndex: 0, text: "小飞鼠")],
                                               theme: activeTheme, expanded: expanded)
      updateDynamicCapsule(rows: long, expanded: expanded, activeRow: 0, activeCol: 0,
                           scrollTopRow: 0, hasMoreCandidates: true)
      precondition(frame.minX == anchor)
    }
    applyAppearance(CandidateAppearance(capsulePlacement: "inline_right", capsuleWidth: 267))
    position = .init(x: screenRect.minX + 25, y: screenRect.midY, width: 1, height: 18)
    endPosition = position.offsetBy(dx: 45, dy: 0)
    present()
    precondition(frame.minX > endPosition.maxX && abs(frame.midY - endPosition.midY) <= 1)
    for y in [screenRect.minY + 8, screenRect.maxY - 25] {
      position = .init(x: screenRect.maxX - 60, y: y, width: 1, height: 18)
      endPosition = position.offsetBy(dx: 45, dy: 0)
      present()
      precondition(screenRect.contains(frame) && !frame.intersects(position))
    }
    checkInlineAnchors(present)
    (position, endPosition) = (saved.1, saved.2)
    applyAppearance(saved.0)
    hide()
    // Reports outside a switch the person makes, such as those on activation, are dropped.
    updateStatus(long: "中文", short: "中")
    precondition(!hasPendingStatusMessage)
    acceptingStatus { updateStatus(long: "中文", short: "中") }
    discardPendingStatus()
    precondition(!hasPendingStatusMessage)
    for _ in 0...2 {
      acceptingStatus { updateStatus(long: "中文", short: "中") }
      precondition(hasPendingStatusMessage)
      updateDynamicCapsule(rows: [], expanded: false, activeRow: 0, activeCol: 0, scrollTopRow: 0, hasMoreCandidates: false)
      precondition(isVisible && isShowingStatusToast && !hasPendingStatusMessage)
      let timer = statusTimer!
      applyAppearance(CandidateAppearance(capsuleWidth: 267, fontPoint: 18))
      precondition(isShowingStatusToast && visibleStatus == "中" && ignoresMouseEvents)
      applyAppearance(saved.0)
      updateDynamicCapsule(rows: [], expanded: false, activeRow: 0, activeCol: 0, scrollTopRow: 0, hasMoreCandidates: false)
      precondition(statusTimer === timer && isVisible)
      acceptingStatus { updateStatus(long: "ABC", short: "A") }
      hide()
      precondition(!hasPendingStatusMessage && !timer.isValid && !isShowingStatusToast && !isVisible)
    }
    enum Action: CaseIterable { case message, candidates, expanded, dismiss }
    for first in Action.allCases {
      for second in Action.allCases {
        for action in [first, second, .candidates, .dismiss] {
          let old = statusTimer, ignoredBefore = ignoresMouseEvents
          switch action {
          case .message:
            acceptingStatus { updateStatus(long: "中文", short: "中") }
            updateDynamicCapsule(rows: [], expanded: false, activeRow: 0, activeCol: 0,
                                 scrollTopRow: 0, hasMoreCandidates: false)
          case .candidates, .expanded:
            updateDynamicCapsule(rows: rows, expanded: action == .expanded, activeRow: 0, activeCol: 0,
                                 scrollTopRow: 0, hasMoreCandidates: true)
          case .dismiss: hide()
          }
          precondition(old?.isValid != true && isShowingStatusToast == (action == .message))
          precondition(isVisible == (action != .dismiss))
          // V2.1-KEY-2: hiding changes nothing here, so the next word doesn't wait for the window server.
          switch action {
          case .message: precondition(ignoresMouseEvents)
          case .candidates, .expanded: precondition(!ignoresMouseEvents)
          case .dismiss: precondition(ignoresMouseEvents == ignoredBefore)
          }
          precondition(!isKeyWindow && !isMainWindow && !NSApp.isActive)
          precondition(collectionBehavior.isSuperset(of: [.fullScreenAuxiliary, .canJoinAllSpaces, .transient, .ignoresCycle]))
          if isVisible { precondition(!NSApp.isHidden && NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid()) }
        }
      }
    }
  }

  // With Reduce Motion, moving through the grid changes it in place.
  func checkReducedMotion() {
    let items = (0..<48).map { CapsuleCandidateItem(globalIndex: $0, text: "字") }
    let rows = SquirrelCapsuleView.packRows(items: items, theme: activeTheme, expanded: true)
    precondition(rows.count > activeTheme.capsuleExpandRows)
    func slides() -> Bool {
      updateDynamicCapsule(rows: rows, expanded: true, activeRow: 0, activeCol: 0, scrollTopRow: 0, hasMoreCandidates: true)
      let layers = (capsuleView.layer?.sublayers ?? []) + capsuleView.subviews.compactMap(\.layer)
      layers.forEach { $0.removeAllAnimations() }
      updateDynamicCapsule(rows: rows, expanded: true, activeRow: 5, activeCol: 1, scrollTopRow: 1,
                           hasMoreCandidates: true, animated: true)
      return layers.contains { $0.animation(forKey: "rowSlide") != nil }
    }
    let saved = Self.reducesMotion
    defer { Self.reducesMotion = saved; hide() }
    Self.reducesMotion = { false }
    precondition(slides(), "Rows slide when motion is allowed")
    Self.reducesMotion = { true }
    precondition(!slides(), "Reduce Motion keeps the grid still")
  }

  func checkOrdinaryPage() throws {
    runPendingBar()
    precondition(isVisible && page?.number == 0 && page?.items.count == 9)
    precondition(preeditLine.text.string == "xu" && preeditLine.caret == 2)
    let initial = activeTheme.appearance
    let items = page!.items
    let selection = preeditLine.selection
    try reload(CandidateAppearance(capsuleWidth: 540, fontPoint: 19))
    let font = preeditLine.text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
    precondition(font?.pointSize == 19 && !wasCapsuleExpanded)
    precondition(preeditLine.text.string == "xu" && preeditLine.selection == selection && preeditLine.caret == 2)
    precondition(page?.items == items)
    try reload(initial)
    precondition(wasCapsuleExpanded)
    click(preeditLine.convert(.init(x: 13, y: 12), to: nil))
    runPendingBar()
    precondition(preeditLine.caret == 1)
    click(preeditLine.convert(.init(x: preeditLine.bounds.maxX - 5, y: 12), to: nil))
    runPendingBar()
    precondition(preeditLine.caret == 2)
    scroll(down: true)
    runPendingBar()
    precondition(page?.number == 1 && page?.items.first?.globalIndex == 0)
    scroll(down: false)
    runPendingBar()
    precondition(page?.number == 0 && page?.items == items)
  }

  func clickOrdinaryCandidate() -> String {
    runPendingBar()
    scroll(down: true)
    runPendingBar()
    precondition(page?.number == 1)
    let first = page!.items[0]
    let point = capsuleView.convert(.init(x: 17, y: 17), to: nil)
    precondition(target(at: point) == .capsule(.candidate(row: 0, col: 0, globalIndex: first.globalIndex)))
    click(point)
    return first.text
  }

  private func mouse(_ type: NSEvent.EventType, at point: NSPoint) {
    sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 1,
              windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!)
  }

  private func click(_ point: NSPoint) {
    mouse(.leftMouseDown, at: point)
    mouse(.leftMouseUp, at: point)
  }

  func checkDynamicClick(index: Int, restoredAppearance: CandidateAppearance) throws {
    runPendingBar()
    let point = capsuleView.convert(.init(x: 17, y: 50), to: nil)
    precondition(target(at: point) == .capsule(.candidate(row: 1, col: 0, globalIndex: index)))
    mouse(.leftMouseDown, at: point)
    try reload(restoredAppearance)
    mouse(.leftMouseUp, at: point)
    precondition(isVisible && inputController?.hasActiveComposition == true)
    click(capsuleView.convert(.init(x: 17, y: 50), to: nil))
  }

  func checkTextLayout(_ c: SquirrelInputController) {
    let appearance = NSApp.appearance
    defer { NSApp.appearance = appearance; hide() }
    inputController = c
    for name in [NSAppearance.Name.aqua, .darkAqua] {
      NSApp.appearance = NSAppearance(named: name)
      for value in ["a", "中", "e\u{301}", "👩🏾‍💻", String(repeating: "中", count: 100)] {
        let selection = NSRange(location: 0, length: value.utf16.count)
        let labels = ["a", "b", "c"]
        update(preedit: value, selRange: selection, caretPos: selection.length, candidates: ["甲", "乙", "丙"],
               labels: labels, highlighted: 1, page: 0, lastPage: true)
        precondition(capsuleView.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == name)
        precondition(!preeditLine.isHidden && preeditLine.text.string == value && preeditLine.caret == selection.length)
        precondition(preeditLine.text.attribute(.underlineStyle, at: 0, effectiveRange: nil) != nil)
        precondition(preeditLine.frame.minY == capsuleView.frame.maxY && preeditLine.frame.maxY == frame.height)
        precondition(page?.highlighted == 1 && page?.items.compactMap(\.label) == labels)
        let end = preeditLine.convert(.init(x: preeditLine.bounds.maxX - 5, y: 12), to: nil)
        precondition(target(at: end) == .preedit(value.utf16.count))
        update(preedit: value, selRange: selection, caretPos: 0, candidates: [],
               labels: [], highlighted: 0, page: 0, lastPage: true)
        precondition(isVisible && capsuleView.isHidden && !preeditLine.isHidden && preeditLine.frame == contentView!.bounds)
      }
    }
    let longWords = (0..<10).map { "长度足够填满整行的候选词\($0)" }
    for selected in [0, 8, 9] {
      update(preedit: "xu", selRange: .init(location: 0, length: 0), caretPos: 1, candidates: longWords,
             labels: [], highlighted: selected, page: 0, lastPage: true)
      precondition(page?.items.last?.label == "0" && page?.highlighted == selected)
      for down in [true, false] {
        scroll(down: down)
        for row in 0..<longWords.count {
          let slot = NSPoint(x: 18, y: 20 + 33 * CGFloat(row))
          precondition(capsuleView.bounds.contains(slot))
          precondition(capsuleView.hitTestElement(at: slot) == .candidate(row: row, col: 0, globalIndex: row))
        }
      }
    }
    let rows = SquirrelCapsuleView.packRows(items: [.init(globalIndex: 3, text: "字")], theme: activeTheme, expanded: false)
    updateDynamicCapsule(rows: rows, expanded: false, activeRow: 0, activeCol: 0, scrollTopRow: 0, hasMoreCandidates: false)
    precondition(page == nil && preeditLine.isHidden && !capsuleView.isHidden && capsuleView.frame == contentView!.bounds)
    let point = capsuleView.convert(.init(x: 10, y: 12), to: nil)
    precondition(target(at: point) == .capsule(.candidate(row: 0, col: 0, globalIndex: 3)))
  }
}

extension SquirrelInputController {
  static func checkClients(_ panel: SquirrelPanel) throws {
    let pairs: [(CGEventFlags, NSEvent.ModifierFlags)] = [
      (.maskAlphaShift, .capsLock), (.maskShift, .shift), (.maskAlternate, .option), (.maskControl, .control),
      (.maskCommand, .command), (.maskSecondaryFn, []), (.maskNumericPad, [])
    ]
    let field = IMKTextInput(), controller = make(field)
    for mask in 0..<(1 << pairs.count) {
      var event = CGEventFlags(), expected = NSEvent.ModifierFlags()
      for (i, pair) in pairs.enumerated() where mask & (1 << i) != 0 {
        event.insert(pair.0)
        expected.insert(pair.1)
      }
      precondition(currentModifiers(event) == expected)
      // A release can occur in another app while IMK is inactive.
      controller.lastModifiers = expected.symmetricDifference([.command, .shift, .option, .control, .capsLock])
      CGEventSource.flags = event
      controller.activateServer(field)
      precondition(controller.lastModifiers == expected)
      let unchanged = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: expected,
        timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
        isARepeat: false, keyCode: UInt16(kVK_Shift))!
      let generation = controller.updateGeneration
      precondition(!controller.handle(unchanged, client: field) && controller.updateGeneration == generation)
      controller.deactivateServer(field)
    }
    CGEventSource.flags = []
    precondition(field.marks.isEmpty && field.inserts.isEmpty)
    // Some editors deliver the first key before activateServer, with a proxy
    // different from the one passed to init. Resolve it before opening Rime.
    for initial in ["", "test.other", "test.app"] {
      let old = IMKTextInput(), fresh = IMKTextInput()
      old.bundle = initial
      let c = make(old)
      precondition(c.session == 0)
      var observed = false
      fresh.hook = { event in
        guard event == "bundle" else { return }
        precondition(c.client === fresh && c.session == 0)
        observed = true
      }
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1,
        windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
      precondition(!c.handle(event, client: fresh))
      fresh.hook = nil
      precondition(observed && old.queries == 0 && fresh.queries == 1)
      precondition(c.currentApp == fresh.bundle && sharedRimeAPI.find_session(c.session))
      sharedRimeAPI.set_option(c.session, "ascii_mode", false)
      precondition(c.key("x") && c.key("u"))
      let marks = fresh.marks
      for _ in 0..<4 {
        c.activateServer(fresh)
        precondition(c.preedit == "xu" && fresh.marks == marks && fresh.inserts.isEmpty)
      }
      c.deactivateServer(fresh)
    }
    for bundle in ["test.app", ""] {
      let a = IMKTextInput()
      a.bundle = bundle
      let c = make(a)
      c.activateServer(a)
      let count = a.queries
      for _ in 0..<15 { precondition(!c.key("x", flags: .command)) }
      precondition(a.queries - count <= 1)
      a.bundle = "test.app"
      precondition(c.activeClientBundleID == a.bundle)
      for flag in [NSEvent.ModifierFlags.command, .shift, .option, .control, .function] {
        for code: UInt16 in [55, 56, 58, 59, 63] {
          let event = NSEvent.keyEvent(with: .flagsChanged, location: .zero,
            modifierFlags: flag.union(.init(rawValue: 0x10)), timestamp: 1, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
          c.lastModifiers = flag
          let old = c.updateGeneration
          precondition(!c.handle(event, client: a) && c.lastModifiers == flag && c.updateGeneration == old)
        }
      }
      for noInline in [false, true] {
        var rects = 0
        a.hook = { if $0 == "rect" { rects += 1 } }
        sharedRimeAPI.set_option(c.session, "ascii_mode", false)
        sharedRimeAPI.set_option(c.session, "no_inline", noInline)
        c.syncInlineOptions()
        precondition(c.key("", code: UInt16(kVK_ANSI_X)))
        precondition(c.key("u", code: UInt16(kVK_ANSI_U)))
        precondition(c.preedit == (noInline ? "　" : "xu") && rects <= 2)
        let before = (a.inserts, a.marks, c.preedit)
        for keyCode in [kVK_ANSI_E, kVK_ANSI_I, kVK_ANSI_N, kVK_ANSI_U] {
          let queries = rects
          precondition(!c.key("", flags: .command, code: UInt16(keyCode)))
          precondition(rects == queries)
          precondition(!c.key("", flags: .option, code: UInt16(keyCode)))
          c.activateServer(a)
          precondition(rects - queries <= 1)
          precondition(a.inserts == before.0 && a.marks == before.1 && c.preedit == before.2)
        }
        if noInline { try panel.checkOrdinaryPage() }
        c.commitComposition(a)
        precondition(a.inserts.last == "xu")
      }
      precondition(c.key("x") && c.key("u"))
      let clicked = panel.clickOrdinaryCandidate()
      precondition(a.inserts.last == clicked && !c.hasActiveComposition && !panel.shown)
      panel.checkTextLayout(c)
      c.deactivateServer(a)
    }
    for bad in [CGFloat.infinity, -.infinity, .nan, .greatestFiniteMagnitude] {
      for rect in [NSRect(x: bad, y: 1, width: 0, height: 20), NSRect(x: 1, y: bad, width: 1, height: 1),
                   NSRect(x: 1, y: 2, width: 1, height: bad), NSRect(x: 1, y: 2, width: bad, height: 10)] {
        let a = IMKTextInput(), c = make(a)
        a.selection = .empty
        a.rect = rect
        precondition(c.resolveCaretPositions(for: a).start == .zero)
        precondition(c.insertDictationText("blocked", policy: .standard, beginWrite: { _ in true }) { true } == .notEditable && a.inserts.isEmpty)
        a.rect = NSRect(x: 150, y: 390, width: 1, height: 18)
        precondition(c.resolveCaretPositions(for: a).start == a.rect)
        precondition(c.insertDictationText("resumed", policy: .standard, beginWrite: { _ in true }) { true } == .sent(.document(length: 0)))
        precondition(a.inserts == ["resumed"])
      }
    }
    for width: CGFloat in [0, 1] {
      for height: CGFloat in [0, 20] {
        let a = IMKTextInput(), c = make(a)
        a.selection = .empty
        a.rect = .init(x: 24, y: 42, width: width, height: height)
        let expected = width > 0 || height > 0
        let result = c.insertDictationText("test", policy: .standard, beginWrite: { _ in true }) { true }
        precondition(result == (expected ? .sent(.document(length: 0)) : .notEditable) && a.inserts.count == (expected ? 1 : 0))
      }
    }
  }
}

extension SquirrelInputController {
  static func checkHandoffs(_ app: SquirrelApplicationDelegate, _ panel: SquirrelPanel) {
    let bridge = SquirrelDictationBridge()
    app.dictationBridge = bridge
    defer { app.dictationBridge = nil; panel.hide() }
    for step in ["preview", "rect"] {
      for maintenance in [true, false] {
        let a = IMKTextInput(), b = IMKTextInput()
        a.reportsMarked = true
        b.reportsMarked = true
        let x = make(a), y = make(b)
        x.activateServer(a)
        sharedRimeAPI.set_option(x.session, "ascii_mode", false)
        precondition(x.key("x"))
        a.hook = { event in
          guard event == step else { return }
          a.hook = nil
          x.deactivateServer(a)
          y.activateServer(b)
          sharedRimeAPI.set_option(y.session, "ascii_mode", false)
          precondition(y.key("x") && y.key("u"))
        }
        _ = x.key("u")
        // The caret is asked once the key has returned: the handoff then arrives inside the bar.
        if step == "rect" { panel.runPendingBar() }
        precondition(a.hook == nil && !x.hasActiveClient && !x.hasActiveComposition)
        precondition(a.inserts == ["xu"] && b.inserts.isEmpty)
        precondition(panel.inputController === y && panel.shown && y.preedit == "xu")
        x.deactivateServer(a)
        precondition(panel.inputController === y && panel.shown && y.preedit == "xu")
        let z = make(a)
        z.activateServer(a)
        precondition(z.updateDictationMarkedText("marked") { true })
        panel.inputController = y
        let old = a.marks.count
        app.finalizeStrandedComposition { "app.momonga.inputmethod.Momonga.Hans" }
        precondition(y.hasActiveComposition && z.hasActiveComposition)
        if maintenance { app.prepareForRimeMaintenance() }
        else { app.finalizeStrandedComposition { "com.apple.keylayout.ABC" } }
        precondition(!panel.shown && panel.inputController == nil)
        precondition(!y.hasActiveComposition && !z.hasActiveComposition && b.inserts == ["xu"])
        precondition(a.marks.count == old + 1 && a.marks.last == "")
        precondition(y.hasActiveClient == maintenance && z.hasActiveClient == maintenance)
      }
    }
    let a = IMKTextInput(), b = IMKTextInput()
    let x = make(a), y = make(b)
    for next in [x, y, x] {
      let target = next === x ? a : b
      next.activateServer(target)
      let other = next === x ? y : x
      for ascii in [true, false] {
        let old = other.updateGeneration
        NotificationCenter.default.post(name: .init("SquirrelSetASCIIModeNotification"), object: ascii)
        precondition(sharedRimeAPI.get_option(next.session, "ascii_mode") == ascii)
        precondition(other.updateGeneration == old)
      }
    }
    for allowedThrough in [0, 1, 2] {
      var checks = 0
      let old = a.marks.count
      let ok = x.updateDictationMarkedText("test") {
        checks += 1
        return checks <= allowedThrough
      }
      precondition(ok == (allowedThrough == 2))
      if ok { x.clearDictationMarkedText() }
      precondition(!x.hasActiveComposition && a.marks.count == old + (allowedThrough == 0 ? 0 : 2))
    }
  }
}

extension SquirrelApplicationDelegate {
  func checkMaintenance(_ panel: SquirrelPanel) {
    for isManual in [false, true] {
      isStartingDeployment = isManual
      deploymentID = isManual ? nil : UUID().uuidString
      let now = ProcessInfo.processInfo.systemUptime
      for _ in 0..<3 {
        let stale = deferredRetryWork
        rimeNeedsReload(Notification(name: .init("MomongaReloadNotification")))
        precondition(deferredDeployment != nil && deferredRetryWork != nil)
        precondition(deferredDeployment!.deadline >= now + 60)
        let current = deferredRetryWork
        stale?.perform()
        completeRequest(UUID().uuidString, success: true)
        precondition(deferredRetryWork === current && isDeploying)
      }
      // Advance the pending request across the old and new timeout boundaries.
      deferredDeployment!.deadline -= 26
      deferredRetryWork!.perform()
      precondition(deferredDeployment != nil)
      deferredDeployment!.deadline -= 35
      deferredRetryWork!.perform()
      precondition(deferredDeployment == nil && deferredRetryWork == nil)
      rimeNeedsReload(Notification(name: .init("MomongaReloadNotification")))
      let delayed = deferredRetryWork!
      drainDeferredDeploymentIfReady()
      let drain = deferredRetryWork!
      precondition(delayed.isCancelled && !drain.isCancelled)
      delayed.perform()
      precondition(deferredRetryWork === drain)
      deferredDeployment!.deadline = 0
      drain.perform()
      precondition(deferredDeployment == nil && deferredRetryWork == nil)
      // When the owner releases its lock, the next retry must actually
      // restart the isolated Rime instance and retire the old config.
      let previous = config!
      rimeNeedsReload(Notification(name: .init("MomongaReloadNotification")))
      let ready = deferredRetryWork!
      deploymentID = nil
      isStartingDeployment = false
      ready.perform()
      ready.cancel()
      rimeAPI.join_maintenance_thread()
      precondition(!previous.isOpen && !isDeploying && deferredDeployment == nil && deferredRetryWork == nil)
      loadSettings()
      precondition(config?.isOpen == true && panel.activeTheme.capsuleWidth == 267)
    }
    reloadAppearance()
    let old = panel.activeTheme
    for _ in 0..<4 { reloadAppearance(); precondition(panel.activeTheme === old) }
    let previous = config
    loadSettings()
    precondition(previous?.isOpen == false && panel.activeTheme === old && panel.activeTheme.capsuleWidth == 267)
    let replacement = config
    isStartingDeployment = true
    rimeNeedsReload(Notification(name: .init("MomongaReloadNotification")))
    let delayed = deferredRetryWork!
    applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    isStartingDeployment = false
    precondition(delayed.isCancelled && deferredRetryWork == nil && deferredDeployment == nil)
    delayed.perform()
    precondition(replacement?.isOpen == false && config == nil && !panel.shown)
  }
}

extension SquirrelApplicationDelegate {
  func checkStartup() {
    for (safeMode, hidden) in [(false, false), (true, false), (false, true), (true, true)] {
      shutdownRime()
      panel = nil
      if hidden { NSApp.hide(nil) }
      precondition(NSApp.isHidden == hidden)
      let maintenance = startRime(fullCheck: false, skipMaintenance: safeMode)
      if !safeMode && maintenance { rimeAPI.join_maintenance_thread() }
      loadSettings()
      // The fixture binds no switch key, so the 中/英 item, on by default, stays hidden.
      precondition(config?.isOpen == true && !switchKeysWork && !showStatusIcon)
      createCandidatePanel()
      precondition(!NSApp.isHidden && !NSApp.isActive && panel?.shown == false)
      precondition(panel?.activeTheme.capsuleWidth == 267)
      let session = rimeAPI.create_session()
      precondition(session != 0 && rimeAPI.find_session(session))
      _ = rimeAPI.destroy_session(session)
    }
  }
}
