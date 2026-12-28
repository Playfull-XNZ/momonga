import AppKit
import InputMethodKit

// These three shims replace only the OS client, server and process entry point.
// Compile the real controller without registering or selecting an input source.
class IMKInputController: NSObject {
  weak var proxy: IMKTextInput?
  init!(server: IMKServer!, delegate: Any!, client: Any!) { proxy = client as? IMKTextInput }
  func client() -> IMKTextInput? { proxy }
  override func handle(_ event: NSEvent!, client sender: Any!) -> Bool { false }
  func recognizedEvents(_ sender: Any!) -> Int { 0 }
  func activateServer(_ sender: Any!) {}
  func deactivateServer(_ sender: Any!) {}
  override func commitComposition(_ sender: Any!) {}
  func mark(forStyle: Int, at: NSRange) -> [AnyHashable: Any]? { nil }
  func hidePalettes() {}
  func menu() -> NSMenu! { nil }
}

final class IMKTextInput: NSObject {
  var marks: [String] = [], inserts: [String] = []
  var bundle = "test.app", queries = 0
  var selection = NSRange(location: 1, length: 0)
  var marked = NSRange(location: NSNotFound, length: 0)
  var advanceOnInsert = false
  /// Report the marked text this stand-in was given and the caret inside it, as AppKit's text views do;
  /// an insert replaces it.
  var reportsMarked = false
  var documentLength: Int?
  var readback: ((NSRange) -> String?)?
  var rect = NSRect.zero
  var rectForIndex: ((Int) -> NSRect)?
  var hook: ((String) -> Void)?
  var onMark: ((Any, NSRange, NSRange) -> Void)?
  var onInsert: ((Any, NSRange) -> Void)?
  /// A text view's contents, when set: marks and inserts edit it, reads come from it.
  var document: String?
  /// TextEdit on macOS 27: with a selection, marked text and a plain insert land after it
  /// whatever range is named (VM, 2.0.28 and 2.0.29, V2.1-PAL-30).
  var appendsAfterSelection = false
  var refusesRead = false
  private func edit(_ value: String, _ target: NSRange) {
    let text = document! as NSString
    document = text.replacingCharacters(in: target, with: value)
  }
  private func selectionTarget() -> NSRange {
    appendsAfterSelection && selection.length > 0 ? NSRange(location: NSMaxRange(selection), length: 0) : selection
  }
  func bundleIdentifier() -> String? { queries += 1; hook?("bundle"); return bundle }
  func selectedRange() -> NSRange { hook?("selected"); return selection }
  func markedRange() -> NSRange { hook?("marked"); return marked }
  func length() -> Int { hook?("length"); return documentLength ?? inserts.joined().utf16.count }
  func attributedSubstring(from range: NSRange) -> NSAttributedString? {
    hook?("readback")
    if let document {
      guard !refusesRead, NSMaxRange(range) <= document.utf16.count else { return nil }
      return NSAttributedString(string: (document as NSString).substring(with: range))
    }
    let text = readback == nil ? inserts.last : readback?(range)
    return text.map { NSAttributedString(string: $0) }
  }
  func attributes(forCharacterIndex i: Int, lineHeightRectangle: inout NSRect) -> [AnyHashable: Any]? {
    hook?("rect"); lineHeightRectangle = rectForIndex?(i) ?? rect; return nil
  }
  func overrideKeyboard(withKeyboardNamed: String) {}
  func setMarkedText(_ text: Any, selectionRange: NSRange, replacementRange: NSRange) {
    let value = (text as? NSAttributedString)?.string ?? (text as! String)
    precondition((0...value.utf16.count).contains(selectionRange.location))
    marks.append(value)
    if document != nil {
      let target = marked.location != NSNotFound ? marked : selectionTarget()
      edit(value, target)
      marked = value.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: target.location, length: value.utf16.count)
      selection = NSRange(location: target.location + (value.isEmpty ? 0 : selectionRange.location), length: 0)
    } else if reportsMarked {
      let start = marked.location != NSNotFound ? marked.location : selection.location == NSNotFound ? 0 : selection.location
      marked = value.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: start, length: value.utf16.count)
      selection = NSRange(location: start + (value.isEmpty ? 0 : selectionRange.location), length: 0)
    }
    onMark?(text, selectionRange, replacementRange)
    hook?("preview")
  }
  func insertText(_ text: Any, replacementRange: NSRange) {
    let value = text as! String
    inserts.append(value)
    if document != nil {
      let target = marked.location != NSNotFound ? marked : selectionTarget()
      edit(value, target)
      marked = NSRange(location: NSNotFound, length: 0)
      selection = NSRange(location: target.location + value.utf16.count, length: 0)
      onInsert?(text, replacementRange)
      hook?("insert")
      return
    }
    var replaced = false
    if reportsMarked, marked.location != NSNotFound {
      selection = NSRange(location: marked.location + value.utf16.count, length: 0)
      replaced = true
    }
    if reportsMarked { marked = NSRange(location: NSNotFound, length: 0) }
    onInsert?(text, replacementRange)
    if advanceOnInsert && !replaced && selection.location != NSNotFound {
      selection = NSRange(location: selection.location + value.utf16.count, length: 0)
    }
    hook?("insert")
  }
}

@main enum SquirrelApp {
  static let userDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
  static let logDir = userDir, appDir = userDir
  @MainActor static func main() throws {
    let delegate = SquirrelApplicationDelegate()
    NSApplication.shared.setActivationPolicy(.prohibited)
    NSApp.delegate = delegate
    defer { NSApp.delegate = nil }
    try userDir.path.withCString { path in
      var traits = RimeTraits.rimeStructInit()
      traits.user_data_dir = path
      traits.setCString(userDir.appendingPathComponent("shared").path, to: \.shared_data_dir)
      defer { free(UnsafeMutableRawPointer(mutating: traits.shared_data_dir)) }
      traits.log_dir = path
      traits.min_log_level = 2
      traits.setCString("rime.momonga_controller_test", to: \.app_name)
      defer { free(UnsafeMutableRawPointer(mutating: traits.app_name)) }
      #if PANEL_TESTS
      let scheme = CommandLine.arguments.count == 3 ? CommandLine.arguments[2] : nil
      if scheme == nil || scheme == "--dictation" { try makeFixtures() }
      #endif
      sharedRimeAPI.setup(&traits)
      #if PANEL_TESTS
      sharedRimeAPI.deployer_initialize(&traits)
      #endif
      sharedRimeAPI.initialize(nil)
      #if PANEL_TESTS
      precondition(sharedRimeAPI.deploy())
      precondition(sharedRimeAPI.deploy_config_file("squirrel.yaml", "config_version"))
      #endif
      defer { sharedRimeAPI.finalize() }
      #if PANEL_TESTS
      if scheme == "--dictation" {
        try SquirrelDictationBridge.measureDictation(delegate)
        return
      }
      if let scheme {
        runContinuousInput(delegate, scheme: scheme)
        print("Continuous input passed for \(scheme)")
        return
      }
      #endif
      try SquirrelInputController.checkMenu()
      SquirrelInputController.checkInput()
      SquirrelInputController.checkReentry()
      SquirrelInputController.checkDictationSelection()
      SquirrelInputController.checkSpanReceipt()
      #if PANEL_TESTS
      SquirrelInputController.checkCompositionOwnership(delegate)
      SquirrelInputController.checkLateSequences(delegate)
      try runPanelChecks(delegate)
      try SquirrelDictationBridge.checkIntegrated(delegate)
      try SquirrelInputController.checkAppLanguage(delegate)
      try SquirrelInputController.checkModeItem(delegate)
      try SquirrelInputController.checkWarmSession(delegate)
      #endif
    }
    if CommandLine.arguments.count == 2 {
      print("Controller: preedit, focus, menu, UTF-16, reentry and keyboard properties passed")
    }
  }
}

#if PANEL_TESTS
// Forward only mode reports to the input method's handler. Deployment reports
// would post user notifications.
private func forwardModeReports(_ context: UnsafeMutableRawPointer?, _ session: RimeSessionId,
                                _ type: UnsafePointer<CChar>?, _ value: UnsafePointer<CChar>?) {
  guard let type, ["option", "schema"].contains(String(cString: type)) else { return }
  notificationHandler(contextObject: context, sessionId: session, messageTypeC: type, messageValueC: value)
}

extension SquirrelPanel {
  var shownStatus: String { runPendingBar(); return visibleStatus }
}
#endif

extension SquirrelInputController {
  #if PANEL_TESTS
  // Opening the Apps view in Spotlight used to force English even with
  // an empty app list. Exercise the old compiled config across an upgrade.
  static func checkAppLanguage(_ app: SquirrelApplicationDelegate) throws {
    let fm = FileManager.default, root = SquirrelApp.userDir
    let shared = root.appendingPathComponent("shared/squirrel.yaml")
    let custom = root.appendingPathComponent("squirrel.custom.yaml")
    let factory = try Data(contentsOf: root.appendingPathComponent("factory.yaml"))
    let spotlight = "com.apple.Spotlight"
    let legacy = "config_version: '1.2'\napp_options:\n  \(spotlight): {ascii_mode: true}\n"
    let optIn = "patch:\n  app_options/\(spotlight)/ascii_mode: true\n"
    let api = sharedRimeAPI
    // The 中/英 hint follows only a switch the person makes. Activation and
    // app rules change the mode without one.
    app.createTestPanel()
    let panel = app.panel!
    panel.alphaValue = 0
    defer { api.set_notification_handler(nil, nil); panel.hide(); app.panel = nil }
    func hinted() -> Bool { panel.isShowingStatusToast || panel.hasPendingStatusMessage }
    func install(_ data: Data, age: TimeInterval, upgrade: Bool = false) throws {
      app.shutdownRime()
      try data.write(to: shared)
      try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: shared.path)
      if app.startRime(fullCheck: !upgrade) { api.join_maintenance_thread() }
      app.loadSettings()
      precondition(app.config?.isOpen == true)
      precondition(app.enableNotifications, "The hint is on by default")
      let reports: @convention(c) (UnsafeMutableRawPointer?, RimeSessionId, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void = forwardModeReports
      api.set_notification_handler(reports, Unmanaged.passUnretained(app).toOpaque())
    }
    try Data("patch:\n  ascii_composer/switch_key: {Shift_L: commit_code, Shift_R: inline_ascii, Caps_Lock: clear}\n".utf8)
      .write(to: root.appendingPathComponent("default.custom.yaml"))
    // The built-in pinyin's own labels. 雾凇 also abbreviates English to Ａ and 万象 to 英; the hint
    // and the menu bar read 中/英 whichever 词库 is in use.
    try Data("patch:\n  engine/processors/@before 0: ascii_composer\n  switches: [{name: ascii_mode, states: [中文, 西文], abbrev: [中, Ａ]}]\n".utf8)
      .write(to: root.appendingPathComponent("probe.custom.yaml"))
    func shift(_ c: SquirrelInputController, code: Int = kVK_Shift) {
      for modifiers in [NSEvent.ModifierFlags.shift, []] {
        let e = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers, timestamp: 1,
          windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code))!
        _ = c.handle(e, client: c.client)
      }
    }
    func choose(_ ascii: Bool, _ c: SquirrelInputController) {
      precondition(!hinted(), "Activation must not show the hint")
      let switching = api.get_option(c.session, "ascii_mode") != ascii
      if switching { shift(c) }
      precondition(api.get_option(c.session, "ascii_mode") == ascii, "Shift must select the requested language")
      precondition(hinted() == switching && (!switching || panel.shownStatus == (ascii ? "英" : "中")))
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
      precondition(app.statusTitle == (ascii ? "英" : "中"), "The menu bar's 中/英 follows the same labels")
      panel.hide()
    }
    try install(Data(legacy.utf8), age: 120)
    precondition(app.config?.getAppOptions(spotlight)["ascii_mode"] == true)
    for step in 0...2 {
      if step == 1 { try Data(optIn.utf8).write(to: custom) }
      if step == 2 { try fm.removeItem(at: custom) }
      try install(factory, age: 60, upgrade: step == 0)
      for ascii in [false, true] {
        let original = IMKTextInput(), other = IMKTextInput()
        let c = make(original)
        c.activateServer(original)
        defer { c.deactivateServer(original); c.destroySession() }
        choose(ascii, c)
        for bundle in [spotlight, "com.apple.Terminal", "com.microsoft.VSCode", "com.alfredapp.Alfred", "org.vim.MacVim"] {
          let optedIn = step == 1 && bundle == spotlight
          other.bundle = bundle
          c.deactivateServer(original)
          c.activateServer(other)
          precondition(api.get_option(c.session, "ascii_mode") == (ascii || optedIn), "Unexpected language in \(bundle)")
          precondition(!hinted(), "Switching apps must not show the hint")
          precondition(c.inlinePreedit == !["com.apple.Terminal", "org.vim.MacVim"].contains(bundle))
          if bundle == "org.vim.MacVim" {
            _ = c.processKey(UInt32(XK_Escape), modifiers: 0)
            precondition(api.get_option(c.session, "ascii_mode") == ascii)
          }
          if optedIn {
            let unidentified = IMKTextInput()
            unidentified.bundle = ""
            c.activateServer(unidentified)
            precondition(api.get_option(c.session, "ascii_mode") == ascii, "Do not leak an app rule to an unidentified client")
            c.activateServer(other)
            precondition(api.get_option(c.session, "ascii_mode"))
            choose(false, c)
            c.activateServer(other)
            precondition(!api.get_option(c.session, "ascii_mode") && !hinted())
          }
          c.deactivateServer(other)
          c.activateServer(original)
          precondition(c.inlinePreedit && api.get_option(c.session, "ascii_mode") == ascii && !hinted())
        }
        if !ascii {
          precondition(c.key("x"))
          shift(c, code: kVK_RightShift)
          precondition(c.hasNonEmptyRimeInput && api.get_option(c.session, "ascii_mode"))
        }
        let second = make(other)
        other.bundle = "test.other"
        second.activateServer(other)
        c.deactivateServer(original) // Old client leaves after the next one becomes active.
        precondition(api.get_option(second.session, "ascii_mode") == ascii)
        choose(!ascii, second)
        second.deactivateServer(other)
        c.activateServer(original)
        precondition(api.get_option(c.session, "ascii_mode") != ascii && !hinted())
      }
    }
    try checkModeSwitches(app, hinted: hinted)
    app.config?.close()
    print("App language: Spotlight upgrade, explicit opt-in, removal, return, terminal inline settings and switch hints passed")
  }

  // Caps Lock leaves the hint to macOS while its own indicator is on. An explicit
  // request, as from a menu, shows it only when the mode changes.
  private static func checkModeSwitches(_ app: SquirrelApplicationDelegate, hinted: () -> Bool) throws {
    let api = sharedRimeAPI, panel = app.panel!
    let bridge = SquirrelDictationBridge()
    app.dictationBridge = bridge
    defer { app.dictationBridge = nil }
    let client = IMKTextInput(), c = make(client)
    c.activateServer(client)
    defer { c.deactivateServer(client); c.destroySession() }
    precondition(bridge.activeController === c)
    api.set_option(c.session, "ascii_mode", false)
    precondition(!hinted())
    for caps in [true, false] {
      let e = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: caps ? .capsLock : [], timestamp: 1,
        windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(kVK_CapsLock))!
      _ = c.handle(e, client: client)
      precondition(api.get_option(c.session, "ascii_mode") == caps, "Caps Lock must switch the language")
      precondition(hinted() == !systemIndicatesCapsLock)
      panel.hide()
    }
    for ascii in [true, true, false] {
      let switching = api.get_option(c.session, "ascii_mode") != ascii
      c.handleASCIIModeToggle(Notification(name: .init("SquirrelSetASCIIModeNotification"), object: ascii))
      precondition(api.get_option(c.session, "ascii_mode") == ascii && hinted() == switching)
      precondition(!switching || panel.shownStatus == (ascii ? "英" : "中"))
      panel.hide()
    }
  }

  // V2-W13-2: the 中/英 item in the menu bar is on by default, but shows only while left Shift,
  // right Shift or Caps Lock switches 中/英. It reads the deployed config the way librime does:
  // the schema's own switch_key map if it has one, otherwise default.yaml's. A deploy reads the
  // keys again and a saved appearance reads the setting again.
  static func checkModeItem(_ app: SquirrelApplicationDelegate) throws {
    let fm = FileManager.default, root = SquirrelApp.userDir, api = sharedRimeAPI
    let defaultPatch = root.appendingPathComponent("default.custom.yaml")
    let schemaPatch = root.appendingPathComponent("probe.custom.yaml")
    let appearance = CandidateAppearance.url(in: root)
    defer { try? fm.removeItem(at: defaultPatch); try? fm.removeItem(at: schemaPatch); try? fm.removeItem(at: appearance) }
    // librime notices a changed source by its timestamp in seconds: give every write its own.
    var stamp = Date(timeIntervalSinceNow: -7200)
    func deploy(_ defaults: String?, schema: String?) throws {
      app.shutdownRime()
      for (url, keys) in [(defaultPatch, defaults), (schemaPatch, schema)] {
        if let keys {
          try Data("patch:\n  ascii_composer/switch_key: \(keys)\n".utf8).write(to: url)
          stamp += 10
          try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
        } else if fm.fileExists(atPath: url.path) {
          try fm.removeItem(at: url)
        }
      }
      if app.startRime(fullCheck: true) { api.join_maintenance_thread() }
      app.loadSettings()
      precondition(app.config?.isOpen == true)
    }
    let seeded = "{Shift_L: commit_code, Shift_R: commit_code, Caps_Lock: commit_code}"
    let off = "{Shift_L: noop, Shift_R: noop, Caps_Lock: noop}"
    let cases: [(defaults: String?, schema: String?, switching: Bool, name: String)] = [
      (seeded, nil, true, "the keys a new install starts with"),
      (off, nil, false, "Shift and Caps Lock both off"),
      ("{Shift_L: noop, Shift_R: noop, Caps_Lock: clear}", nil, true, "Caps Lock alone"),
      ("{Shift_L: noop, Shift_R: inline_ascii, Caps_Lock: noop}", nil, true, "right Shift alone"),
      (off, "{Caps_Lock: clear}", true, "the schema's own keys over default.yaml's"),
      (seeded, off, false, "the schema turning the keys off"),
      (nil, nil, false, "no switch keys at all"),
    ]
    try? fm.removeItem(at: appearance)
    for c in cases {
      try deploy(c.defaults, schema: c.schema)
      precondition(app.switchKeysWork == c.switching, "Switch keys misread with \(c.name)")
      // With no saved appearance the item is on and the hint is on.
      precondition(app.showStatusIcon == c.switching && app.enableNotifications, "Default item wrong with \(c.name)")
      for hide in [true, false] {
        try CandidateAppearance(hideMenuStatusIcon: hide).save(in: root)
        app.reloadAppearance()
        precondition(app.showStatusIcon == (!hide && c.switching), "Item wrong with \(c.name), hidden: \(hide)")
      }
      try fm.removeItem(at: appearance)
      app.reloadAppearance()
      precondition(app.statusItem == nil, "Tests never put an item in the menu bar")
    }
    app.config?.close()
    print("Mode item: on by default, hidden while no Shift or Caps Lock key switches 中/英, schema keys first, read again after deploys")
  }

  static func checkDictationKeyboard(reset: () -> Void, send: (IMKRequest) -> IMKReply) {
    for streaming in [false, true] {
      for composing in [false, true] {
        for action in ["idle", "modifier", "shortcut", "type", "rebind"] {
          reset()
          let a = IMKTextInput(), b = IMKTextInput(), c = make(a)
          a.advanceOnInsert = true
          c.activateServer(a)
          sharedRimeAPI.set_option(c.session, "ascii_mode", false)
          c.inlinePreedit = true
          if composing { precondition(c.key("x") && c.key("u")) }
          let id = UUID()
          let target = IMKTestEnvironment.target
          precondition(send(IMKRequest(operation: .prepare, session: id, pid: target.0,
            bundle: target.1, switchNow: streaming)).ok)
          precondition(!c.hasActiveComposition && a.inserts.count == (composing ? 1 : 0))
          switch action {
          case "modifier":
            for flags: NSEvent.ModifierFlags in [.command, []] {
              let e = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: 55)!
              _ = c.handle(e, client: a)
            }
          case "shortcut": precondition(!c.key("v", flags: .command))
          case "type", "rebind":
            if action == "rebind" { c.activateServer(b) }
            precondition(c.key("x"))
          default: break
          }
          let typed = action == "type" || action == "rebind"
          if streaming {
            let preview = send(IMKRequest(operation: .preview, session: id, text: "初稿"))
            precondition(preview.ok == !typed)
          }
          let commit = send(IMKRequest(operation: .commit, session: id, text: "完成"))
          precondition(commit.ok == !typed)
          if typed {
            precondition(c.preedit == "x" && c.key("u") && c.preedit == "xu")
            precondition(!a.marks.contains("初稿") && !b.marks.contains("初稿"))
            precondition(!a.inserts.contains("完成") && b.inserts.isEmpty)
          } else {
            precondition(!c.hasActiveComposition && a.inserts.last == "完成")
          }
          c.deactivateServer(c.client)
        }
      }
    }
  }

  // Every four-event interleaving from two stale clients after the live client starts composing.
  static func checkLateSequences(_ app: SquirrelApplicationDelegate) {
    let bridge = SquirrelDictationBridge()
    app.dictationBridge = bridge
    defer { app.dictationBridge = nil }
    var checked = 0
    let a = IMKTextInput(), b = IMKTextInput(), live = IMKTextInput()
    let c = make(a)
    let x = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
      windowNumber: 0, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
    for explicit in [false, true] {
      for firstKeyOnly in [false, true] {
        for index in 0..<(6 * 6 * 6 * 6) {
          autoreleasepool {
            c.activateServer(a)
            sharedRimeAPI.set_option(c.session, "ascii_mode", false)
            c.inlinePreedit = true
            c.activateServer(b)
            if explicit { c.activateServer(live) }
            precondition(c.handle(x, client: live))
            if !firstKeyOnly { precondition(c.key("u")) }
            let count = live.inserts.count
            var rest = index
            for _ in 0..<4 {
              switch rest % 6 {
              case 0: c.deactivateServer(a)
              case 1: c.commitComposition(a)
              case 2: c.deactivateServer(b)
              case 3: c.commitComposition(b)
              case 4: c.hidePalettes()
              default: c.activateServer(live)
              }
              rest /= 6
              precondition(c.client === live && c.hasNonEmptyRimeInput && c.preedit == (firstKeyOnly ? "x" : "xu"))
              precondition(live.inserts.count == count && a.inserts.isEmpty && b.inserts.isEmpty)
            }
            if firstKeyOnly { precondition(c.key("u")) }
            c.commitComposition(live)
            c.commitComposition(live)
            precondition(live.inserts.count == count + 1 && live.inserts.last == "xu" && !c.hasActiveComposition)
            c.deactivateServer(live)
            checked += 1
          }
        }
      }
    }
    print("Late callbacks: \(checked) histories, \(checked * 4) intermediate states, 3 clients, no stray or double insertions")
  }

  static func checkCompositionOwnership(_ app: SquirrelApplicationDelegate) {
    let bridge = SquirrelDictationBridge()
    app.dictationBridge = bridge
    defer { app.dictationBridge = nil }
    func start(_ client: IMKTextInput) -> SquirrelInputController {
      let c = make(client)
      c.activateServer(client)
      sharedRimeAPI.set_option(c.session, "ascii_mode", false)
      c.inlinePreedit = true
      return c
    }
    for bundle in ["", "com.apple.WebKit.WebContent", "com.example.Electron.helper"] {
      let a = IMKTextInput()
      a.bundle = bundle
      let c = start(a)
      let queries = a.queries
      c.deactivateServer(a)
      precondition(a.queries == queries)
      precondition(!c.hasActiveClient && bridge.activeController == nil)
    }
    for byKey in [false, true] {
      let a = IMKTextInput(), b = IMKTextInput(), c = start(a)
      precondition(c.updateDictationMarkedText("draft") { true })
      if !byKey { c.activateServer(b) }
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
        windowNumber: 0, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!
      precondition(c.handle(event, client: b) && c.key("u"))
      c.commitComposition(a)
      c.deactivateServer(a)
      precondition(a.marks == ["draft", ""] && a.inserts.isEmpty)
      precondition(c.client === b && c.preedit == "xu" && c.hasNonEmptyRimeInput && b.inserts.isEmpty)
      c.commitComposition(b)
      precondition(b.inserts == ["xu"] && !c.hasActiveComposition)
      c.deactivateServer(b)
      c.commitComposition(a)
      precondition(!c.hasActiveClient)
    }

    // Each synchronous callback can start a new composition before the older call returns.
    for step in ["commit", "interrupt", "rebind", "prepare", "cancel", "bundle", "deactivate"] {
      for sameClient in [false, true] {
        let a = IMKTextInput(), b = IMKTextInput()
        a.reportsMarked = true
        b.reportsMarked = true
        let c = start(a)
        let newer = sameClient ? a : b
        let inserts = step == "prepare" || step == "deactivate"
        if inserts {
          precondition(c.key("x") && c.key("u"))
        } else if step != "bundle" {
          precondition(c.updateDictationMarkedText("draft") { true })
        }
        let operation = inserts ? "insert" : step == "bundle" ? "bundle" : "preview"
        let callbackClient = step == "bundle" ? b : a
        callbackClient.hook = { event in
          guard event == operation else { return }
          callbackClient.hook = nil
          if c.client !== newer || step == "deactivate" { c.activateServer(newer) }
          precondition(c.key("x"))
        }
        switch step {
        case "commit": c.commitComposition(a)
        case "deactivate": c.deactivateServer(a)
        case "interrupt": precondition(!c.key("u"))
        case "rebind", "bundle": c.activateServer(b)
        default: c.prepareForDictation()
        }
        precondition(callbackClient.hook == nil && c.client === newer && bridge.activeController === c)
        precondition(c.preedit == "x" && c.hasNonEmptyRimeInput && newer.marks.last == "x")
        precondition(c.key("u") && c.preedit == "xu" && newer.marks.last == "xu")
        precondition(b.inserts.isEmpty && a.inserts.count == (inserts ? 1 : 0))
        c.deactivateServer(newer)
      }
    }
    checkLeaveComposition(start)
  }

  /// Leaving a field with letters open: they go in only while the client still holds the marked text
  /// we last sent and its caret is where we left it. An app that already ended the marked text, or moved
  /// on in the same editor (Notes' next note), gets nothing. The rows follow what real apps reported.
  private static func checkLeaveComposition(_ start: (IMKTextInput) -> SquirrelInputController) {
    enum Leave: CaseIterable {
      // TextEdit and Safari, leaving in any way; Terminal with our placeholder; Notes, a click on another note.
      case stillMarked, placeholder, otherNote
      // Notes ⌘N: letters first in the note, the caret at 0; text before the letters, no selection.
      case nextNoteLettersFirst, nextNoteTextBefore
      // Known and open: Notes ⌘N with the caret moved to the very start of the pinyin looks like our caret.
      case caretAtStart
      case caretInMiddle, converted, endedByApp, otherLength, noAnswer, selectionNoAnswer
      case newerDuringMarked, newerDuringSelection, neverReports, imkCommitFirst
      // Electron apps and 飞书 on ⌘Tab: our marked range, no selection. Safari: no text, document length 0.
      case noSelection, noTextNoLength
      // ⌃Space: the caret one short (5+0 for "ni hao"), answered while a newer event came; and alone.
      case oneShortDuringNewer, oneShort
    }
    for leave in Leave.allCases {
      for bundle in ["test.app", "com.apple.Notes", "com.apple.WebKit.WebContent", "com.apple.Terminal"] {
        let a = IMKTextInput(), b = IMKTextInput()
        a.bundle = bundle
        a.reportsMarked = leave != .neverReports
        b.reportsMarked = true
        // Notes' rows start at the beginning of the note.
        if [.otherNote, .nextNoteLettersFirst, .caretAtStart].contains(leave) { a.selection = NSRange(location: 0, length: 0) }
        let c = start(a)
        // Terminals get the full-width placeholder from their app options; any app can.
        if leave == .placeholder { sharedRimeAPI.set_option(c.session, "no_inline", true) }
        let typed = [.converted, .oneShortDuringNewer, .oneShort].contains(leave) ? "nihao"
          : leave == .caretInMiddle || leave == .caretAtStart ? "xiaofei" : "xu"
        for key in typed { precondition(c.key(String(key))) }
        if leave == .caretInMiddle { precondition(c.key("\u{F702}", code: UInt16(kVK_LeftArrow))) }
        if leave == .caretAtStart { precondition(c.key("\u{F729}", code: UInt16(kVK_Home))) }
        let sent = c.preedit, placeholder = sent == "　"
        precondition(!sent.isEmpty && a.marks.last == sent, "\(leave): \(a.marks)")
        if leave == .placeholder { precondition(placeholder, "\(bundle): \(sent)") }
        // The caret compared is the one sent, not one counted again from the letters.
        if leave == .caretInMiddle && !placeholder {
          precondition(c.sentMarkedCaret > 0 && c.sentMarkedCaret < sent.utf16.count, "\(c.sentMarkedCaret) in \(sent)")
        }
        if leave == .caretAtStart { precondition(c.sentMarkedCaret == 0) }
        if placeholder { precondition(c.sentMarkedCaret == 0) }
        if leave != .neverReports {
          precondition(a.marked.length == sent.utf16.count && a.selection == NSRange(location: a.marked.location + c.sentMarkedCaret, length: 0))
        }
        // With the placeholder our caret is already at 0: the next note's caret can't be told apart.
        if leave == .nextNoteLettersFirst && placeholder { c.deactivateServer(a); c.destroySession(); continue }
        var asked = [String]()
        a.hook = { event in
          guard event == "marked" || event == "selected" else { return }
          asked.append(event)
          let second = event == "selected" && asked.contains("marked")
          if second && (leave == .oneShortDuringNewer || leave == .oneShort) && a.marked.location != NSNotFound {
            a.selection = NSRange(location: a.marked.location + c.sentMarkedCaret - 1, length: 0)
          }
          let newer = (leave == .newerDuringMarked && event == "marked")
            || ((leave == .newerDuringSelection || leave == .oneShortDuringNewer) && second)
          guard newer else { return }
          a.hook = nil
          c.activateServer(b)
          precondition(c.key("x"))
        }
        switch leave {
        case .nextNoteLettersFirst: a.selection = NSRange(location: 0, length: 0)
        case .nextNoteTextBefore:
          a.marked.location = 12
          a.selection = NSRange(location: NSNotFound, length: 0)
        case .endedByApp: a.marked = NSRange(location: NSNotFound, length: 0)
        case .otherLength: a.marked.length += 1
        case .noAnswer: a.marked = NSRange(location: 0, length: 0)
        case .selectionNoAnswer: a.selection = NSRange(location: 0, length: 0)
        case .noSelection: a.selection = NSRange(location: NSNotFound, length: 0)
        case .noTextNoLength:
          a.documentLength = 0
          a.readback = { _ in nil }
        default: break
        }
        let marks = a.marks
        if leave == .imkCommitFirst {
          // A click into the text: IMK asks for the commit itself, before anything else.
          a.marked = NSRange(location: NSNotFound, length: 0)
          c.commitComposition(a)
        }
        asked.removeAll()
        c.deactivateServer(a)
        a.hook = nil
        let writes = [.stillMarked, .placeholder, .otherNote, .nextNoteTextBefore, .caretAtStart, .caretInMiddle,
                      .converted, .imkCommitFirst, .noSelection, .noTextNoLength].contains(leave)
        precondition(a.inserts == (writes ? [typed] : []), "\(leave) \(bundle): \(a.inserts)")
        if !writes {
          // Nothing else is sent to that client either: no empty marked text into the next note.
          precondition(a.marks == marks, "\(leave) \(bundle): \(a.marks)")
        }
        // The selection is asked only after the marked range turned out to be ours.
        let ours = ![.endedByApp, .otherLength, .noAnswer, .neverReports, .newerDuringMarked, .imkCommitFirst].contains(leave)
        if leave != .imkCommitFirst {
          precondition(asked.first == "marked" && (asked.count > 1 && asked[1] == "selected") == ours, "\(leave) \(bundle): \(asked)")
        }
        if [.newerDuringMarked, .newerDuringSelection, .oneShortDuringNewer].contains(leave) {
          // The newer field keeps its own letters.
          precondition(c.client === b && c.preedit == "x" && c.hasNonEmptyRimeInput && b.inserts.isEmpty)
          c.deactivateServer(b)
          precondition(b.inserts == ["x"])
        }
        precondition(!c.hasActiveComposition && c.preedit.isEmpty, "\(leave) \(bundle)")
        // The next field starts clean.
        c.activateServer(b)
        precondition(c.key("x") && c.hasNonEmptyRimeInput && b.marks.last == c.preedit, "\(leave) \(bundle): \(b.marks)")
        c.deactivateServer(b)
        c.destroySession()
      }
    }
    for (selection, marked, caret, expected) in [
      (NSRange(location: 2, length: 0), NSRange(location: 0, length: 2), 2, SquirrelInputController.LeaveCaret.ours),
      (NSRange(location: 0, length: 0), NSRange(location: 0, length: 2), 2, .elsewhere),
      (NSRange(location: 5, length: 0), NSRange(location: 5, length: 1), 0, .ours),
      (NSRange(location: 2, length: 1), NSRange(location: 0, length: 2), 2, .elsewhere),
      (NSRange(location: NSNotFound, length: 0), NSRange(location: 7, length: 2), 2, .none),
    ] {
      precondition(SquirrelInputController.leaveCaret(selection, marked: marked, sentCaret: caret) == expected)
    }
    print("Leaving a field: letters go in only while the client holds our marked text and caret")
  }
  #endif

  private static func make(_ client: IMKTextInput) -> SquirrelInputController {
    SquirrelInputController(server: nil, delegate: nil, client: client)!
  }

  static func checkMenu() throws {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    precondition(support.resolvingSymlinksInPath().path.hasPrefix(SquirrelApp.userDir.resolvingSymlinksInPath().path + "/"))
    let dir = support.appendingPathComponent("Momonga")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // 设置 stays alone in the first group; 立即同步 appears only while sync is on, paused or not.
    let userDir = SquirrelApp.userDir
    let installation = userDir.appendingPathComponent("installation.yaml")
    let paused = userDir.appendingPathComponent(".momonga-auto-sync-paused")
    let folder = userDir.appendingPathComponent("menu-sync-folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
      for file in [installation, paused, folder] { try? FileManager.default.removeItem(at: file) }
    }
    let base = ["openCompanion", "|", "toggleDictation", "openDictationHistory", "openPersonalDictionary"]
    let syncing = """
      installation_id: "0b7c3f4e-2a52-4c8e-9a7d-3f1f6c1d2e5a"
      sync_dir: "\(folder.path)"

      """
    for (yaml, pause, expected) in [(nil, false, base), (syncing, false, base + ["|", "syncUserData"]),
                                    (syncing, true, base + ["|", "syncUserData"]), ("installation_id: \"x\"\n", false, base)] {
      if let yaml { try Data(yaml.utf8).write(to: installation) } else { try? FileManager.default.removeItem(at: installation) }
      if pause { try Data().write(to: paused) } else { try? FileManager.default.removeItem(at: paused) }
      for lang in ["en", "zh-Hans", "system"] {
        for enabled in [true, false] {
          let data = try JSONSerialization.data(withJSONObject: ["appLanguage": lang, "dictationEnabled": enabled])
          try data.write(to: dir.appendingPathComponent("settings.json"))
          let items = make(IMKTextInput()).menu()!.items
          let names = items.map { item in item.isSeparatorItem ? "|" : NSStringFromSelector(item.action!) }
          precondition(names == expected, "\(names)")
          precondition(items[2].state == (enabled ? .on : .off))
          if lang == "zh-Hans" {
            let titles = items.filter { !$0.isSeparatorItem }.map(\.title)
            precondition(titles.first == "设置…" && titles.dropFirst(2).prefix(2) == ["听写记录…", "个人词典…"])
            precondition(titles.last == (expected.last == "syncUserData" ? "立即同步" : "个人词典…"))
          }
        }
      }
    }
    // The dictation item names each kind of shortcut the way 小飞鼠's settings do.
    guard let app = NSApp.delegate as? SquirrelApplicationDelegate else { preconditionFailure("No app delegate") }
    func shortcut(_ keys: [[String: Any]], _ lang: String) throws -> String {
      var json: [String: Any] = ["appLanguage": lang, "dictationEnabled": true, "hotKey": keys[0]]
      if keys.count > 1 { json["additionalHotKeys"] = Array(keys.dropFirst()) }
      try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("settings.json"))
      return app.readCompanionState().hotKeyDisplay
    }
    let shortcuts: [([String: Any], String, String)] = [
      (["keyCode": 2, "carbonModifiers": 6144], "⌃⌥D", "⌃⌥D"),
      (["keyCode": 63, "carbonModifiers": 0], "Fn", "Fn"),
      (["keyCode": 61, "carbonModifiers": 0], "右⌥", "R⌥"),
      (["keyCode": 58, "carbonModifiers": 0, "modifierKeys": [58, 55]], "左⌥+左⌘", "L⌥+L⌘"),
      (["keyCode": 38, "carbonModifiers": 0, "fn": true], "Fn+J", "Fn+J"),
      (["keyCode": 115, "carbonModifiers": 0], "Home", "Home"),
      (["keyCode": 49, "carbonModifiers": 512], "⇧空格", "⇧Space"),
      (["keyCode": 83, "carbonModifiers": 0], "小键盘 1", "Keypad 1"),
      (["keyCode": 105, "carbonModifiers": 0], "F13", "F13"),
      (["keyCode": 65535, "carbonModifiers": 0, "mouseButton": 3], "鼠标后退键", "Back Button"),
      (["keyCode": 65535, "carbonModifiers": 2048, "mouseButton": 2], "⌥+鼠标中键", "⌥+Middle Button"),
    ]
    for (entry, zh, en) in shortcuts {
      let chinese = try shortcut([entry], "zh-Hans"), english = try shortcut([entry], "en")
      precondition(chinese == zh && english == en, "\(chinese) / \(english)")
    }
    let several = try shortcut([shortcuts[0].0, shortcuts[1].0, shortcuts[9].0], "zh-Hans")
    precondition(several == "⌃⌥D / Fn…", several)
  }

  private static func checkCaretPositions() {
    let field = IMKTextInput(), controller = make(field)
    let start = NSRect(x: 120, y: 200, width: 1, height: 16)
    // A layout switch can keep the editor and its nonzero document offset.
    // Without a composition, IMK only accepts index zero for that caret.
    field.rectForIndex = { $0 == 0 ? start : .zero }
    for prefix in ["", "前", "前📝"] {
      field.selection = .init(location: prefix.utf16.count, length: 0)
      precondition(controller.hasLiveDictationCaret { true }, "Lost caret at UTF-16 offset \(prefix.utf16.count)")
    }
    let text = "shu ru fa"
    controller.show(preedit: text, selRange: .init(location: 0, length: 0), caretPos: text.utf16.count)
    for width: CGFloat in [0, 1, 7] {
      var calls: [Int] = []
      var last = NSRect(x: start.minX, y: start.minY - 16, width: width, height: 16)
      field.rectForIndex = { index in
        calls.append(index)
        return index == 0 ? start : last
      }
      let wrapped = controller.resolveCaretPositions(for: field)
      precondition(calls == [0, text.utf16.count - 1] && wrapped.start == start)
      precondition(wrapped.end.minY == last.minY && wrapped.end.minX > last.minX)
      if width > 1 { precondition(wrapped.end.minX == last.maxX) }
      last = start
      calls.removeAll()
      let repeated = controller.resolveCaretPositions(for: field)
      precondition(calls == [0, text.utf16.count - 1] && repeated.end.minY == start.minY)
      precondition(repeated.end.minX > wrapped.end.minX)
    }
  }

  static func checkInput() {
    checkCaretPositions()
    let a = IMKTextInput(), b = IMKTextInput()
    let c = make(a)
    for emptyCount in 0...4 {
      a.bundle = ""
      c.cachedClientBundleID = nil
      let start = a.queries
      for _ in 0..<emptyCount { precondition(c.activeClientBundleID.isEmpty) }
      a.bundle = "test.app"
      for _ in 0...4 { precondition(c.activeClientBundleID == a.bundle) }
      precondition(a.queries == start + emptyCount + 1)
    }
    for text in ["", "中", "é", "a👩🏽‍💻", "你好e\u{301}"] {
      for pos in [-1, 0, 1, text.utf16.count, NSNotFound] {
        let count = a.marks.count
        let range = NSRange(location: pos, length: 3)
        for _ in 0...1 { c.show(preedit: text, selRange: range, caretPos: pos) }
        precondition(a.marks.count == count + (text.isEmpty ? 0 : 1))
        var calls = 0
        a.hook = { if $0 == "rect" { calls += 1 } }
        _ = c.resolveCaretPositions(for: a, needEndPosition: false)
        precondition(calls == 1)
        _ = c.resolveCaretPositions(for: a)
        precondition(calls == (text.count > 1 ? 3 : 2))
        a.hook = nil
        c.commitComposition(a)
        precondition(!c.hasActiveComposition && a.inserts.isEmpty)
      }
    }
    c.activateServer(a)
    precondition(c.session != 0)
    sharedRimeAPI.set_option(c.session, "ascii_mode", true)
    for next in [b, a, b] {
      let old = c.client!
      c.activateServer(next)
      c.deactivateServer(old)
      precondition(c.client === next && sharedRimeAPI.get_option(c.session, "ascii_mode"))
      for code: UInt16 in [51, 117, 123, 124, 125, 126] {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
          windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
        let gen = c.updateGeneration
        let n = next.marks.count
        precondition(!c.handle(event, client: next))
        precondition(gen == c.updateGeneration && next.marks.count == n)
      }
      for key in ["a", "x", "c", "v"] {
        precondition(c.updateDictationMarkedText("draft") { true })
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 2,
          windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
        precondition(!c.handle(event, client: next))
        precondition(!c.hasActiveComposition && next.marks.suffix(2) == ["draft", ""] && next.inserts.isEmpty)
      }
    }
    let markCount = b.marks.count
    c.deactivateServer(b)
    precondition(b.marks.count == markCount && b.inserts.isEmpty)
    precondition(!c.hasActiveClient && !c.hasActiveComposition)
    c.proxy = nil
    precondition(!c.handle(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 3,
      windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0), client: nil))
  }

  /// Esc after live text over a selection puts it back, verified, in fields that replace it, and
  /// in TextEdit, which keeps the selection and writes after it, removes only our mark
  /// (V2.1-PAL-28, V2.1-PAL-30).
  /// V2.1-PAL-48: when the caret reads as unchanged after a write (飞书 reports it short), the text at the
  /// write position shows the write arrived only if it was different before and equals the dictation after.
  /// Text that was already there, or a span that cannot be read before or after, keeps the card.
  static func checkSpanReceipt() {
    enum Field: CaseIterable {
      case shortCaret, dropped, alreadyThere, alreadyThereWritten, unreadableBefore, unreadableAfter, substituted
    }
    for policy in [DictationHostPolicy.standard, .webKit] {
      for text in ["的", "小飞鼠", "👋🏾"] {
        for kind in Field.allCases {
          let a = IMKTextInput(), c = make(a)
          let same = kind == .alreadyThere || kind == .alreadyThereWritten
          a.document = "abc" + (same ? text : "") + "defghijk"
          a.selection = NSRange(location: 3, length: 0)
          let original = a.document!
          a.refusesRead = kind == .unreadableBefore
          a.onInsert = { _, _ in
            a.refusesRead = kind == .unreadableAfter
            switch kind {
            case .dropped, .alreadyThere: a.document = original
            case .substituted: a.document = "abc" + String(repeating: "x", count: text.utf16.count) + "defghijk"
            default: break
            }
            // The caret reads as where the write started.
            a.selection = NSRange(location: 3, length: 0)
          }
          let result = c.insertDictationText(text, policy: policy, beginWrite: { _ in true }) { true }
          guard case .sent(let anchor) = result else { preconditionFailure("\(kind) \(text): \(result)") }
          precondition(a.inserts == [text])
          let receipt = anchor.receipt(by: c, text: text, policy: policy) { true }
          let expected: DictationWrite.Receipt = kind == .shortCaret ? .arrived : .missing("caret_unchanged")
          precondition(receipt == expected, "\(policy) \(kind) \(text): \(receipt)")
        }
      }
    }
    // V2.1-PAL-49: the text ending at the reported caret, against what the same range held before the
    // write. phantom: 飞书's empty composer reports one unit and a start after it; the character lands
    // before that unit and the caret stays (test MacBook, 2.1.0 (58), 8 of 10). short: the caret one unit
    // short of the end. A range that already held the dictation, or that can't be read, shows nothing,
    // and the caret's own answer stands: the card at an unchanged caret, "unverified" elsewhere.
    enum Shape: CaseIterable {
      case phantom, phantomDropped, precedingSame, precedingSameWritten, short, shortDropped, shortSame, shortUnreadable
    }
    for policy in [DictationHostPolicy.standard, .webKit] {
      for text in ["的", "好", "小飞鼠", "👋🏾"] {
        let size = text.utf16.count
        for shape in Shape.allCases {
          let short = [.short, .shortDropped, .shortSame, .shortUnreadable].contains(shape)
          if short && size < 2 { continue }
          let a = IMKTextInput(), c = make(a)
          let head: String, tail: String, start: Int
          switch shape {
          case .phantom, .phantomDropped: (head, tail, start) = ("", "X", 1)
          case .precedingSame, .precedingSameWritten: (head, tail, start) = ("ab" + text, "defghijk", 2 + size)
          case .shortSame: (head, tail, start) = ("abc", text + "defghijk", 3)
          default: (head, tail, start) = ("abc", "defghijk", 3)
          }
          a.document = head + tail
          a.selection = NSRange(location: start, length: 0)
          let original = a.document!
          a.onInsert = { _, _ in
            switch shape {
            case .phantom: a.document = text + "X"
            case .phantomDropped, .precedingSame, .shortDropped, .shortSame: a.document = original
            case .shortUnreadable: a.refusesRead = true
            default: break
            }
            a.selection = NSRange(location: short ? start + size - 1 : start, length: 0)
          }
          let result = c.insertDictationText(text, policy: policy, beginWrite: { _ in true }) { true }
          guard case .sent(let anchor) = result else { preconditionFailure("\(shape) \(text): \(result)") }
          let receipt = anchor.receipt(by: c, text: text, policy: policy) { true }
          let expected: DictationWrite.Receipt
          switch shape {
          case .phantom: expected = size <= 1 ? .arrived : .missing("caret_unchanged")
          case .precedingSameWritten, .short: expected = .arrived
          case .phantomDropped, .precedingSame: expected = .missing("caret_unchanged")
          case .shortDropped, .shortSame, .shortUnreadable: expected = .unverified
          }
          precondition(receipt == expected, "\(policy) \(shape) \(text): \(receipt)")
        }
      }
    }
  }

  static func checkDictationSelection() {
    func field(textEdit: Bool, selected: Bool = true) -> (IMKTextInput, SquirrelInputController) {
      let a = IMKTextInput()
      a.document = "abcXYZdef"
      a.selection = NSRange(location: 3, length: selected ? 3 : 0)
      a.appendsAfterSelection = textEdit
      a.rect = .init(x: 12, y: 20, width: 1, height: 18)
      return (a, make(a))
    }
    // Nothing is written before the live text.
    do {
      let (a, c) = field(textEdit: false)
      precondition(c.updateDictationMarkedText("你好") { true })
      precondition(a.inserts.isEmpty && a.document == "abc你好def" && a.marked == NSRange(location: 3, length: 2), "\(a.document!)")
      let result = c.insertDictationText("终稿", policy: .standard, beginWrite: { _ in true }) { true }
      precondition(result == .sent(.selection(start: 3, following: "你好", preceding: "bc")) && a.document == "abc终稿def", "\(a.document!) \(result)")
      precondition(c.clearDictationMarkedText() && !c.takeDictationSelectionLeft())
    }
    // V2.1-PAL-30, open: TextEdit writes after the selection, as in 2.0.28.
    do {
      let (a, c) = field(textEdit: true)
      precondition(c.updateDictationMarkedText("你好") { true })
      precondition(a.inserts.isEmpty && a.document == "abcXYZ你好def" && a.marked == NSRange(location: 6, length: 2), "\(a.document!)")
      _ = c.insertDictationText("终稿", policy: .standard, beginWrite: { _ in true }) { true }
      precondition(a.document == "abcXYZ终稿def" && !c.takeDictationSelectionLeft(), "\(a.document!)")
    }
    // No selection: nothing kept, nothing reported.
    do {
      let (a, c) = field(textEdit: true, selected: false)
      precondition(c.updateDictationMarkedText("你好") { true })
      precondition(c.clearDictationMarkedText() && a.document == "abcXYZdef" && !c.takeDictationSelectionLeft())
    }
    for textEdit in [false, true] {
      // Esc: the selected text is back, verified, and only our mark is gone.
      do {
        let (a, c) = field(textEdit: textEdit)
        precondition(c.updateDictationMarkedText("你好") { true } && c.updateDictationMarkedText("你好呀") { true })
        precondition(c.clearDictationMarkedText())
        precondition(a.document == "abcXYZdef" && a.marked.location == NSNotFound, "\(textEdit): \(a.document!)")
        precondition(!c.takeDictationSelectionLeft())
        precondition(a.inserts == (textEdit ? [] : ["XYZ"]), "\(textEdit): \(a.inserts)")
      }
      // Not readable afterwards: the app is told it may be gone, once.
      do {
        let (a, c) = field(textEdit: textEdit)
        precondition(c.updateDictationMarkedText("你好") { true })
        a.refusesRead = true
        precondition(c.clearDictationMarkedText() && a.document == "abcXYZdef")
        precondition(c.takeDictationSelectionLeft() && !c.takeDictationSelectionLeft())
      }
      // The mark is not where ours was: only the field's mark is cleared, and the app is told.
      do {
        let (a, c) = field(textEdit: textEdit)
        precondition(c.updateDictationMarkedText("你好") { true })
        a.marked = NSRange(location: 4, length: 2)
        precondition(c.clearDictationMarkedText() && c.takeDictationSelectionLeft())
      }
      // The selected text could not be read at the start: never reported as back.
      do {
        let (a, c) = field(textEdit: textEdit)
        a.refusesRead = true
        precondition(c.updateDictationMarkedText("你好") { true })
        precondition(c.clearDictationMarkedText() && c.takeDictationSelectionLeft())
        precondition(a.document == (textEdit ? "abcXYZdef" : "abcdef"), "\(textEdit): \(a.document!)")
      }
      // Under secure input nothing is written back; beside the selection only our mark goes.
      do {
        let (a, c) = field(textEdit: textEdit)
        precondition(c.updateDictationMarkedText("你好") { true })
        IMKTestEnvironment.secure = true
        defer { IMKTestEnvironment.secure = false }
        precondition(c.clearDictationMarkedText() && a.inserts.isEmpty)
        precondition(a.document == (textEdit ? "abcXYZdef" : "abcdef"), "\(textEdit): \(a.document!)")
        precondition(c.takeDictationSelectionLeft() == !textEdit)
      }
    }
  }

  static func checkReentry() {
    // A live-looking WebKit rectangle cannot locate a write. An existing
    // composition can belong to a different input method even at that caret.
    let foreign = NSRange(location: 3, length: 2)
    let caret = NSRange(location: NSMaxRange(foreign), length: 0)
    let unsafe: [(NSRange, NSRange)] = [
      (.empty, .empty), (caret, foreign), (foreign, foreign),
      (.init(location: NSNotFound - 1, length: 0), .empty),
      (caret, .init(location: 3, length: NSNotFound))
    ]
    var violations = [String]()
    for (selection, mark) in unsafe {
      let field = IMKTextInput(), c = make(field)
      field.selection = selection
      field.marked = mark
      field.rect = .init(x: 12, y: 20, width: 1, height: 18)
      var attempts = 0
      let result = c.insertDictationText("终稿", policy: .webKit, beginWrite: { _ in
        attempts += 1
        return true
      }) { true }
      if result != .notEditable || attempts != 0 || !field.inserts.isEmpty || !field.marks.isEmpty {
        violations.append("selection=\(selection), mark=\(mark), result=\(result)")
      }
    }
    precondition(violations.isEmpty, "Unsafe WebKit writes: \(violations)")

    // A terminal may require a marked string before direct insertion. Abort
    // without clearing a newer preview delivered by that same synchronous call.
    for replaced in [false, true] {
      let field = IMKTextInput(), c = make(field)
      c.activateServer(field)
      defer { c.deactivateServer(field) }
      sharedRimeAPI.set_option(c.session, "force_marked_text_for_direct_commit", true)
      if replaced {
        field.hook = { event in
          guard event == "preview" else { return }
          field.hook = nil
          precondition(c.updateDictationMarkedText("新预览") { true })
        }
      }
      let result = c.insertDictationText("终稿", policy: .standard, beginWrite: { $0 == .mark }) { true }
      precondition(result == .interrupted && field.inserts.isEmpty)
      precondition(field.marks == ["终稿", replaced ? "新预览" : ""])
      precondition(c.dictationMarkedTextActive == replaced)
    }
    // No blind final attempt. With a usable rectangle and no selection,
    // verify document growth in UTF-16 even when the caret appears late.
    for text in ["2D", "小飞鼠", "👋🏾"] {
      for geometry in [false, true] {
        for delayedCaret in [false, true] {
          let field = IMKTextInput(), c = make(field)
          field.selection = .empty
          field.rect = .init(x: 120, y: 80, width: 0, height: geometry ? 16 : 0)
          field.hook = { op in
            if op == "insert", delayedCaret { field.selection = .init(location: text.utf16.count, length: 0) }
          }
          let result = c.insertDictationText(text, policy: .standard, beginWrite: { _ in true }) { true }
          field.hook = nil
          precondition(result == (geometry ? .sent(.document(length: 0)) : .notEditable))
          precondition(field.inserts == (geometry ? [text] : []))
          if case .sent(let anchor) = result {
            precondition(anchor.receipt(by: c, text: text, policy: .standard) { true } == .arrived)
          }
        }
      }
    }
    for step in ["bundle", "selected", "marked", "rect", "length", "insert", "preview"] {
      for text in ["2D", "小飞鼠", "👋🏾"] {
        let a = IMKTextInput(), b = IMKTextInput()
        a.selection = step == "insert" ? NSRange(location: 3, length: 0) : .empty
        a.rect = .init(x: 1, y: 2, width: 1, height: 18)
        b.bundle = "test.other"
        let c = make(a)
        a.hook = { event in
          guard event == step else { return }
          a.hook = nil
          c.deactivateServer(a)
          c.proxy = b
          c.activateServer(b)
          precondition(c.hasActiveClient)
        }
        if step == "preview" {
          precondition(!c.updateDictationMarkedText(text) { true })
          precondition(a.marks == [text, ""])
        } else {
          var inserting = false
          c.cachedClientBundleID = nil
          let policy: DictationHostPolicy = step == "length" || step == "rect" ? .standard : .webKit
          let result = c.insertDictationText(text, policy: policy, beginWrite: { inserting = $0 == .insert; return true }) {
            _ = c.activeClientBundleID
            return true
          }
          precondition(inserting == (step == "insert"))
          precondition(result == (step == "insert" ? .sent(.selection(start: 3)) : .interrupted))
        }
        precondition(a.hook == nil && c.client === b && c.activeClientBundleID == b.bundle)
        precondition(a.inserts == (step == "insert" ? [text] : []) && b.inserts.isEmpty && b.marks.isEmpty)
      }
    }
  }
}

#if PANEL_TESTS
extension SquirrelInputController {
  /// V2.1-PAL-55: one idle session keeps librime's shared resources loaded. Each controller keeps its
  /// own session and nothing passes between them or to the idle one; quitting, a redeploy, a sync and
  /// a schema switch all leave exactly one idle session; its notifications are ignored.
  static func checkWarmSession(_ app: SquirrelApplicationDelegate) throws {
    let api = sharedRimeAPI, root = SquirrelApp.userDir
    var seen: [RimeSessionId] = []
    /// Exactly one idle session of ours is open: the current one; every earlier one is closed.
    func one(_ step: String) {
      let w = app.warmSession
      precondition(w != 0 && api.find_session(w), "\(step): no idle session")
      if !seen.contains(w) { seen.append(w) }
      for old in seen where old != w { precondition(!api.find_session(old), "\(step): idle session \(old) still open") }
    }
    func redeploy() {
      app.shutdownRime()
      if app.startRime(fullCheck: true) { api.join_maintenance_thread() }
      app.loadSettings()
    }
    func input(_ s: RimeSessionId) -> String { api.get_input(s).map { String(cString: $0) } ?? "" }
    func field(_ bundle: String) -> (IMKTextInput, SquirrelInputController) {
      let f = IMKTextInput()
      f.bundle = bundle
      let c = make(f)
      c.activateServer(f)
      return (f, c)
    }

    // Nothing passes between two controllers, or to the idle session, while it is open.
    var (f1, c1) = field("com.example.one")
    one("first activation")
    var (f2, c2) = field("com.example.two")
    let warm = app.warmSession
    precondition(![c1.session, c2.session].contains(warm) && c1.session != c2.session)
    api.set_option(c1.session, "ascii_mode", true)
    api.set_option(c2.session, "ascii_mode", false)
    api.set_option(c1.session, "_app_option_one", true)
    precondition(c2.key("x") && c2.key("u"))
    precondition(api.get_option(c1.session, "ascii_mode") && !api.get_option(c2.session, "ascii_mode"))
    precondition(api.get_option(c1.session, "_app_option_one") && !api.get_option(c2.session, "_app_option_one"))
    precondition(input(c2.session) == "xu" && input(c1.session).isEmpty)
    precondition(!api.get_option(warm, "ascii_mode") && !api.get_option(warm, "_app_option_one"))
    // No keys, context or text before the cursor ever reach it.
    var property = [CChar](repeating: 0, count: 64)
    precondition(input(warm).isEmpty && !api.get_property(warm, "lm_rerank_context", &property, property.count - 1))
    var context = RimeContext_stdbool.rimeStructInit()
    precondition(api.get_context(warm, &context) && context.menu.num_candidates == 0 && context.composition.length == 0)
    _ = api.free_context(&context)
    c2.commitComposition(f2)
    c1.deactivateServer(f1)
    c2.deactivateServer(f2)
    one("two controllers")

    // Its notifications are ignored: opening it again doesn't change the 中/英 item.
    let reports: @convention(c) (UnsafeMutableRawPointer?, RimeSessionId, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void = forwardModeReports
    api.set_notification_handler(reports, Unmanaged.passUnretained(app).toOpaque())
    // The activations above queued their own status-icon updates; let them land first.
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    app.applyStatusIcon(asciiMode: true)
    _ = api.destroy_session(app.warmSession)
    app.keepRimeWarm()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    precondition(app.statusTitle == "英", "the idle session changed the 中/英 item")
    api.set_notification_handler(nil, nil)
    app.applyStatusIcon(asciiMode: false)
    one("reopened")

    // Quitting closes every session; a new controller opens the idle session again.
    _ = app.applicationShouldTerminate(NSApp)
    precondition(app.warmSession == 0 && !api.find_session(c1.session))
    (f1, c1) = field("com.example.one")
    one("after quitting")
    c1.deactivateServer(f1)

    // A redeploy (also every 拼音容错, 模糊拼音 and 长句增强 change, which take effect only through one).
    redeploy()
    one("redeploy")

    // A sync of the user dictionary, finished as the deployment notice finishes it.
    precondition(api.sync_user_data())
    api.join_maintenance_thread()
    app.loadSettings()
    one("sync")

    // A schema chosen in one session is where new sessions start: the idle one follows it.
    let list = root.appendingPathComponent("shared/default.yaml")
    let saved = try Data(contentsOf: list)
    let probe = try String(contentsOf: root.appendingPathComponent("probe.schema.yaml"), encoding: .utf8)
    try Data(probe.replacingOccurrences(of: "schema_id: probe,", with: "schema_id: probe2,").utf8)
      .write(to: root.appendingPathComponent("probe2.schema.yaml"))
    try Data("config_version: '2'\nschema_list: [{schema: probe}, {schema: probe2}]\n".utf8).write(to: list)
    redeploy()
    one("two schemas")
    (f1, c1) = field("com.example.one")
    precondition(SquirrelApplicationDelegate.schemaID(of: app.warmSession, api) == "probe")
    precondition(api.select_schema(c1.session, "probe2"))
    (f2, c2) = field("com.example.two")
    precondition(SquirrelApplicationDelegate.schemaID(of: c2.session, api) == "probe2")
    precondition(SquirrelApplicationDelegate.schemaID(of: app.warmSession, api) == "probe2")
    one("schema switch")
    precondition(api.select_schema(c2.session, "probe"))
    c1.deactivateServer(f1)
    c2.deactivateServer(f2)
    try saved.write(to: list)
    try FileManager.default.removeItem(at: root.appendingPathComponent("probe2.schema.yaml"))
    redeploy()
    (f1, c1) = field("com.example.one")
    precondition(SquirrelApplicationDelegate.schemaID(of: c1.session, api) == "probe")
    precondition(SquirrelApplicationDelegate.schemaID(of: app.warmSession, api) == "probe")
    one("schema back")
    c1.deactivateServer(f1)
    print("Idle session: one at a time through quit, redeploy, sync and schema switch; nothing shared, no keys, no notices")
  }
}
#endif
