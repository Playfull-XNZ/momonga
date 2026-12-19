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
  var rect = NSRect.zero
  var hook: ((String) -> Void)?
  func bundleIdentifier() -> String? { queries += 1; hook?("bundle"); return bundle }
  func selectedRange() -> NSRange { hook?("selected"); return selection }
  func markedRange() -> NSRange { hook?("marked"); return marked }
  func length() -> Int { hook?("length"); return inserts.joined().utf16.count }
  func attributes(forCharacterIndex i: Int, lineHeightRectangle: inout NSRect) -> [AnyHashable: Any]? {
    hook?("rect"); lineHeightRectangle = rect; return nil
  }
  func overrideKeyboard(withKeyboardNamed: String) {}
  func setMarkedText(_ text: Any, selectionRange: NSRange, replacementRange: NSRange) {
    let value = (text as? NSAttributedString)?.string ?? (text as! String)
    precondition((0...value.utf16.count).contains(selectionRange.location))
    marks.append(value)
    hook?("preview")
  }
  func insertText(_ text: Any, replacementRange: NSRange) { inserts.append(text as! String); hook?("insert") }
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
      try makeFixtures()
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
      try SquirrelInputController.checkMenu()
      SquirrelInputController.checkInput()
      SquirrelInputController.checkReentry()
      #if PANEL_TESTS
      try runPanelChecks(delegate)
      try SquirrelDictationBridge.checkIntegrated(delegate)
      #endif
    }
    print("Controller: preedit, focus, menu, UTF-16, reentry and keyboard properties passed")
  }
}

extension SquirrelInputController {
  private static func make(_ client: IMKTextInput) -> SquirrelInputController {
    SquirrelInputController(server: nil, delegate: nil, client: client)!
  }

  static func checkMenu() throws {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    precondition(support.resolvingSymlinksInPath().path.hasPrefix(SquirrelApp.userDir.resolvingSymlinksInPath().path + "/"))
    let dir = support.appendingPathComponent("Momonga")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for lang in ["en", "zh-Hans", "system"] {
      for enabled in [true, false] {
        let data = try JSONSerialization.data(withJSONObject: ["appLanguage": lang, "dictationEnabled": enabled])
        try data.write(to: dir.appendingPathComponent("settings.json"))
        let items = make(IMKTextInput()).menu()!.items
        let names = items.map { item in item.isSeparatorItem ? "|" : NSStringFromSelector(item.action!) }
        precondition(names == ["openCompanion", "|", "toggleDictation", "openDictationHistory", "openPersonalDictionary",
                               "|", "deploy", "syncUserData", "openRimeFolder"])
        precondition(items[2].state == (enabled ? .on : .off))
      }
    }
  }

  static func checkInput() {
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

  static func checkReentry() {
    for step in ["bundle", "selected", "rect"] {
      for invalidate in [true, false] {
        let a = IMKTextInput(), c = make(a)
        c.deactivateServer(a)
        a.selection = .init(location: NSNotFound, length: 0)
        a.rect = .init(x: 0, y: 0, width: 1, height: 18)
        a.hook = { event in
          if event == step {
            a.hook = nil
            if invalidate { c.deactivateServer(a) }
          }
        }
        let rebound = c.tryRebindLiveClient { $0 == a.bundle }
        precondition(a.hook == nil && rebound == !invalidate && rebound == c.hasActiveClient)
      }
    }
    for step in ["bundle", "selected", "marked", "rect", "length", "insert", "preview"] {
      for text in ["2D", "小飞鼠", "👋🏾"] {
        let a = IMKTextInput(), b = IMKTextInput()
        a.selection = .init(location: NSNotFound, length: 0)
        b.bundle = "test.other"
        let c = make(a)
        a.hook = { event in
          guard event == step else { return }
          a.hook = nil
          c.deactivateServer(a)
          c.proxy = b
          precondition(c.tryRebindLiveClient(expectedMatch: { $0 == b.bundle }))
        }
        if step == "preview" {
          precondition(!c.updateDictationMarkedText(text) { true })
          precondition(a.marks == [text, ""])
        } else {
          var inserting = false
          let result = c.insertDictationText(text, insertIfUnverified: true, onWillInsert: { inserting = true }) { true }
          precondition(inserting == (step == "insert"))
          precondition(result.inserted == (step == "insert") && result.abortedBeforeInsert == (step != "insert"))
        }
        precondition(a.hook == nil && c.client === b && c.activeClientBundleID == b.bundle)
        precondition(a.inserts == (step == "insert" ? [text] : []) && b.inserts.isEmpty && b.marks.isEmpty)
      }
    }
  }
}
