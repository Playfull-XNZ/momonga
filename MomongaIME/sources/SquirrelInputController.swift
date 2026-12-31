//
//  SquirrelInputController.swift
//  Squirrel
//
//  Created by Leo Liu on 5/7/24.
//

import Carbon
import InputMethodKit

private extension NSRect {
  var validCaretGeometry: Bool {
    let maxCoordinate = CGFloat(Int32.max)
    return abs(origin.x) <= maxCoordinate && abs(origin.y) <= maxCoordinate &&
      (0...maxCoordinate).contains(size.width) && (0...maxCoordinate).contains(size.height)
  }
}

final class SquirrelInputController: IMKInputController {
  private static let keyRollOver = 50

  private struct CachedCaretContext {
    weak var client: IMKTextInput?
    let preedit: String
    let expanded: Bool
    let bundleID: String
    let startPos: NSRect
    let endPos: NSRect
  }

  private weak var client: IMKTextInput?
  private(set) var cachedClientBundleID: String? {
    didSet { nextBundleQuery = 0 }
  }
  private var nextBundleQuery: TimeInterval = 0
  // An empty identity is transient. Throttle only repeated keyboard/UI probes.
  // Activation, security and dictation checks always ask the live client.
  private var keyboardBundleID: String {
    if let cachedClientBundleID { return cachedClientBundleID }
    let now = ProcessInfo.processInfo.systemUptime
    if now < nextBundleQuery { return "" }
    let bound = client
    let id = activeClientBundleID
    if id.isEmpty, client === bound { nextBundleQuery = now + 0.2 }
    return id
  }
  private let rimeAPI: RimeApi_stdbool = sharedRimeAPI
  private var preedit: String = ""
  /// The caret offset sent with the last marked text, in UTF-16 units after clamping.
  private var sentMarkedCaret = 0
  // nil outside WebKit, .empty while a web editor has never echoed the draft.
  private var webDraft: NSRange?
  private var dictationMarkedTextActive = false {
    didSet {
      if oldValue && !dictationMarkedTextActive {
        webDraft = nil
        // Live text that ends anywhere but a cancel that puts the selection back or a commit
        // leaves the selected text gone (V2.1-PAL-28).
        if dictationSelection != nil {
          dictationSelection = nil
          dictationSelectionLeft = true
        }
        NSApp.squirrelAppDelegate.dictationBridge?.controllerDidClearPreview(self)
      }
    }
  }
  /// The selection under a dictation's first live text, to put back when it is cancelled
  /// (V2.1-PAL-28). Text nil when the field wouldn't read it.
  private var dictationSelection: (start: Int, length: Int, text: String?)?
  /// A cancelled dictation could not verify that the selected text is back.
  private var dictationSelectionLeft = false
  private var selRange: NSRange = NSRange(location: 0, length: 0)
  private var caretPos: Int = 0
  private var updateGeneration: UInt64 = 0
  private var cachedCaretContext: CachedCaretContext?
  /// What the bar shows once the key has returned (see `SquirrelPanel.requestDraw`).
  private struct PageBar {
    let preedit: String, selRange: NSRange, caretPos: Int
    let candidates: [String], labels: [String]
    let highlighted: Int, page: Int, lastPage: Bool
  }
  private enum BarContent {
    case grid(animated: Bool, reuseCaretPosition: Bool)
    case page(PageBar)
  }
  private var barRequest: (content: BarContent, client: IMKTextInput)?
  private var lastModifiers: NSEvent.ModifierFlags = .init()
  private var session: RimeSessionId = 0
  private var schemaId: String = ""
  private var inlinePreedit = false
  private var chord: [(keycode: UInt32, modifiers: UInt32)] = []
  private var chordTimer: Timer?
  private var currentApp: String = ""
  /// The app being typed in, for the typing record. nil while the client can't say.
  var appName: String? {
    if !currentApp.isEmpty { return currentApp }
    return cachedClientBundleID?.isEmpty == false ? cachedClientBundleID : nil
  }
  private var appliedAppOptionKeys: Set<String> = []
  private var appASCIIRule: Bool?
  private var syncedASCII: Bool?

  // Dynamic Apple-style capsule & expandable grid state
  private struct CapsulePagingKey: Hashable {
    let keyval: Int32
    let shift: Bool
  }

  private enum CapsulePagingDirection {
    case up
    case down
  }

  private struct CapsulePagingBinding {
    var hasMenu: CapsulePagingDirection?
    var paging: CapsulePagingDirection?
  }

  private static let rimeNamedKeyvals: [String: Int32] = [
    "comma": XK_comma,
    "period": XK_period,
    "bracketleft": XK_bracketleft,
    "bracketright": XK_bracketright,
    "minus": XK_minus,
    "equal": XK_equal,
    "plus": XK_plus,
    "less": XK_less,
    "greater": XK_greater,
    "semicolon": XK_semicolon,
    "apostrophe": XK_apostrophe,
    "slash": XK_slash,
    "backslash": XK_backslash,
    "grave": XK_grave,
    "Tab": XK_Tab,
    "Up": XK_Up,
    "Down": XK_Down,
    "Left": XK_Left,
    "Right": XK_Right,
    "Page_Up": XK_Page_Up,
    "Prior": XK_Page_Up,
    "Page_Down": XK_Page_Down,
    "Next": XK_Page_Down,
    "space": XK_space,
    "Return": XK_Return,
    "Escape": XK_Escape,
    "BackSpace": XK_BackSpace,
    "Delete": XK_Delete,
    "Home": XK_Home,
    "End": XK_End,
    "KP_Subtract": XK_KP_Subtract,
    "KP_Add": XK_KP_Add,
    "KP_Equal": XK_KP_Equal,
    "KP_Divide": XK_KP_Divide,
    "KP_Multiply": XK_KP_Multiply,
    "KP_Decimal": XK_KP_Decimal,
    "KP_Enter": XK_KP_Enter,
  ]

  private static let candidateLimit = 420
  private var gridItems: [CapsuleCandidateItem] = []
  private var gridRows: [CapsuleRowLayout] = []
  private var gridExpanded = false
  private var gridActiveRow = 0
  private var gridActiveCol = 0
  private var gridScrollTopRow = 0
  private var gridExhausted = false
  private struct Composition: Equatable {
    let input: String
    let cursor, selectionStart, selectionEnd: Int32
    let preedit, schema: String
  }
  private var gridComposition: (key: Composition, first: String)?
  private var rimeFetchedCount = 0
  private var lastRimePageNo = 0
  private var cachedSchemaID = ""
  private var cachedConfigID: ObjectIdentifier?
  /// The `TextBeforeCursor` version last handed to Rime in this session.
  private var appliedContext: UInt64?
  private var cachedPagingBindings: [CapsulePagingKey: CapsulePagingBinding] = [:]
  private var cachedRecognizerPatterns: [NSRegularExpression] = []
  private var observerTokens: [NSObjectProtocol] = []
  private var isDeactivating = false

  private var hasNonEmptyRimeInput: Bool {
    guard session != 0, rimeAPI.find_session(session), let ptr = rimeAPI.get_input(session) else { return false }
    return ptr.pointee != 0
  }

  var hasActiveComposition: Bool {
    dictationMarkedTextActive || !preedit.isEmpty || hasNonEmptyRimeInput
  }

  // A menu can remain without input, such as Wanxiang's next-word suggestions.
  private var hasRimeMenu: Bool {
    guard session != 0, rimeAPI.find_session(session) else { return false }
    var ctx = RimeContext_stdbool.rimeStructInit()
    guard rimeAPI.get_context(session, &ctx) else { return false }
    defer { _ = rimeAPI.free_context(&ctx) }
    return ctx.menu.num_candidates > 0
  }

  // swiftlint:disable:next cyclomatic_complexity
  override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
    // Timed only while a dictation is on: the developer log stays on, and slow keys are in the typing record.
    let started = DeveloperLog.entryStart("handle")
    defer { DeveloperLog.entryEnd("handle", started, logged: NSApp.squirrelAppDelegate.dictationBridge?.hasActiveSession == true) }
    guard let event = event else { return false }
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let changes = lastModifiers.symmetricDifference(modifiers)

    // Return true to consume the key event; return false to pass it to the client app.
    var handled = false

    let eventClient = sender as? IMKTextInput
    guard let incoming = eventClient ?? self.client() ?? self.client,
          prepareClient(incoming, activating: false) else { return false }
    if let bridge = NSApp.squirrelAppDelegate.dictationBridge, bridge.activeController !== self {
      // A cached proxy is not evidence that a recording regained focus.
      if eventClient == nil && bridge.hasActiveSession { return false }
      let gen = updateGeneration
      let bound = self.client
      guard bridge.syncActiveController(self, modifierEvent: event.type == .flagsChanged),
            gen == updateGeneration, self.client === bound else { return false }
    }

    switch event.type {
    case .flagsChanged:
      if dictationMarkedTextActive {
        lastModifiers = modifiers
        break
      }
      if lastModifiers == modifiers {
        handled = false
        break
      }
      let trackedChanges = changes.intersection([.capsLock, .shift, .control, .option, .command])
      if trackedChanges.isEmpty {
        lastModifiers = modifiers
        handled = false
        break
      }

      let rimeModifiers: UInt32 = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
      let eventKeyCode = event.keyCode
      let eventRimeKeycode: UInt32 = SquirrelKeycode.modifierKeycodes.contains(eventKeyCode)
        ? SquirrelKeycode.osxKeycodeToRime(keycode: eventKeyCode, keychar: nil, shift: false, caps: false)
        : 0

      func rimeKeycode(for flag: NSEvent.ModifierFlags) -> UInt32 {
        switch flag {
        case .capsLock:
          return UInt32(XK_Caps_Lock)
        case .shift:
          if eventKeyCode == UInt16(kVK_Shift) || eventKeyCode == UInt16(kVK_RightShift) {
            return eventRimeKeycode
          }
          return UInt32(XK_Shift_L)
        case .control:
          if eventKeyCode == UInt16(kVK_Control) || eventKeyCode == UInt16(kVK_RightControl) {
            return eventRimeKeycode
          }
          return UInt32(XK_Control_L)
        case .option:
          if eventKeyCode == UInt16(kVK_Option) || eventKeyCode == UInt16(kVK_RightOption) {
            return eventRimeKeycode
          }
          return UInt32(XK_Alt_L)
        case .command:
          if eventKeyCode == UInt16(kVK_Command) || eventKeyCode == UInt16(kVK_RightCommand) {
            return eventRimeKeycode
          }
          return UInt32(XK_Super_L)
        default:
          return eventRimeKeycode
        }
      }

      let wasAscii = rimeAPI.get_option(session, "ascii_mode")
      var anyHandled = false

      // macOS shows its own indicator at the caret when Caps Lock changes,
      // unless that is turned off. Never add a second one.
      let hint = !trackedChanges.contains(.capsLock) || !Self.systemIndicatesCapsLock
      announcingModeSwitch(hint) {
        if trackedChanges.contains(.capsLock) {
          // Rime expects XK_Caps_Lock before the lock mask changes; NSFlagsChanged has already applied it.
          if processKey(UInt32(XK_Caps_Lock), modifiers: rimeModifiers ^ kLockMask.rawValue) {
            anyHandled = true
          }
        }

        // Process releases first because some modifier releases arrive with the next keydown.
        var buffer = [(keycode: UInt32, modifier: UInt32)]()
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] where trackedChanges.contains(flag) {
          let kc = rimeKeycode(for: flag)
          if modifiers.contains(flag) {
            buffer.append((keycode: kc, modifier: rimeModifiers))
          } else {
            buffer.insert((keycode: kc, modifier: rimeModifiers | kReleaseMask.rawValue), at: 0)
          }
        }
        for (keycode, modifier) in buffer {
          if processKey(keycode, modifiers: modifier) {
            anyHandled = true
          }
        }
      }

      lastModifiers = modifiers
      let asciiChanged = rimeAPI.get_option(session, "ascii_mode") != wasAscii
      if asciiChanged {
        TypingRecorder.shared?.mode(self, ascii: !wasAscii, by: trackedChanges.contains(.capsLock) ? "caps lock" : "shift")
      }
      let panel = NSApp.squirrelAppDelegate.panel
      if anyHandled || !preedit.isEmpty || hasNonEmptyRimeInput || (panel?.hasPendingStatusMessage == true) || asciiChanged {
        rimeUpdate()
      }

    case .keyDown:
      let recorder = TypingRecorder.shared, context = TextBeforeCursor.shared
      recorder?.keyBegan(self, event: event, ascii: rimeAPI.get_option(session, "ascii_mode"),
                         composing: hasActiveComposition || hasRimeMenu)
      context?.keyBegan()
      defer {
        recorder?.keyEnded(handled: handled, composing: hasActiveComposition)
        context?.keyEnded(self, event: event, handled: handled)
      }
      if dictationMarkedTextActive {
        let bridge = NSApp.squirrelAppDelegate.dictationBridge
        let key = LiveTextKey(event)
        // Return, the navigation and the function keys belong to the live text, as they do to any
        // composition, while its dictation is still being worked on. The final text then arrives as
        // usual. Function keys must not pass either: over marked text TextEdit answers F5 by
        // inserting a control character (U+0010).
        if [.return, .navigation, .function].contains(key), bridge?.holdsLiveText(self) == true {
          bridge?.logLiveTextKey(self, key, "kept")
          handled = true
          return true
        }
        bridge?.logLiveTextKey(self, key, "interrupted")
        bridge?.controllerDidInterruptDictation(self)
        guard clearDictationMarkedText(), bridge == nil || bridge?.activeController === self else { return false }
      }
      // Let client apps handle Command shortcuts.
      if modifiers.contains(.command) {
        break
      }

      let keyCode = event.keyCode
      var keyChars = event.charactersIgnoringModifiers
      let relevantModifiers = modifiers.intersection([.capsLock, .shift, .control, .option, .command])
      let capitalModifiers = relevantModifiers.isSubset(of: [.shift, .capsLock])
      if let code = keyChars?.first,
         (capitalModifiers && !code.isLetter) || (!capitalModifiers && !code.isASCII) {
        keyChars = event.characters
      }
      var rimeKeycode = SquirrelKeycode.osxKeycodeToRime(keycode: keyCode, keychar: keyChars?.first,
                                                         shift: modifiers.contains(.shift),
                                                         caps: modifiers.contains(.capsLock))
      // Numpad digits pick from the candidates exactly like the top row. Without
      // this, Wanxiang appends them to the input and Ice selects from Rime's page.
      if (UInt32(XK_KP_0)...UInt32(XK_KP_9)).contains(rimeKeycode), !gridRows.isEmpty || hasRimeMenu {
        rimeKeycode = rimeKeycode - UInt32(XK_KP_0) + UInt32(XK_0)
      }
      if rimeKeycode != 0 {
        applyTextBeforeCursor()
        if handleDynamicCapsuleKey(rimeKeycode: rimeKeycode, modifiers: modifiers) {
          handled = true
        } else if rimeKeycode == UInt32(XK_BackSpace) && !hasActiveComposition && !hasRimeMenu {
          // Nothing to edit, so the app deletes. macOS never sends key releases to
          // input methods, and Wanxiang's Backspace limit waits for one before it
          // stops swallowing the key.
          handled = false
        } else {
          var rimeModifiers = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
          // Rime reads Caps Lock+Space as another key than Space and leaves it to the app, with
          // the letters still open in Rime: the app then replaces them with a space, and the next
          // letter brings them all back. For letters, Caps Lock is already in the key code.
          if modifiers.contains(.capsLock), keyChars?.first?.isLetter != true, hasNonEmptyRimeInput || hasRimeMenu {
            rimeModifiers &= ~kLockMask.rawValue
          }
          let wasAscii = rimeAPI.get_option(session, "ascii_mode")
          handled = TypingRecorder.timed("rime") { processKey(rimeKeycode, modifiers: rimeModifiers) }
          let asciiChanged = rimeAPI.get_option(session, "ascii_mode") != wasAscii
          let hasActiveInput = hasNonEmptyRimeInput
          // Typing can start before the first speech preview, or with streaming off.
          // Do not let a late transcript replace an active keyboard composition.
          if hasActiveInput {
            NSApp.squirrelAppDelegate.dictationBridge?.controllerDidInterruptDictation(self)
          }
          let panel = NSApp.squirrelAppDelegate.panel
          let panelNeedsUpdate = (panel?.showsBar == true && panel?.isShowingStatusToast != true) || (panel?.hasPendingStatusMessage == true)
          if handled || !preedit.isEmpty || dictationMarkedTextActive || hasActiveInput || panelNeedsUpdate || asciiChanged {
            rimeUpdate()
          }
        }
      }

    default:
      break
    }

    return handled
  }

  func selectCandidate(_ index: Int) -> Bool {
    guard session != 0, rimeAPI.find_session(session) else { return false }
    let success = rimeAPI.select_candidate_on_current_page(session, index)
    if success {
      rimeUpdate()
    }
    return success
  }

  func selectGlobalCandidate(_ globalIndex: Int) -> Bool {
    guard session != 0, rimeAPI.find_session(session) else { return false }
    updateGeneration &+= 1
    let success = rimeAPI.select_candidate(session, globalIndex)
    if success {
      resetDynamicGrid()
      rimeUpdate()
    }
    return success
  }

  func toggleCapsuleExpand() {
    guard let panel = NSApp.squirrelAppDelegate.panel, !gridRows.isEmpty else { return }
    let theme = panel.activeTheme
    if gridExpanded {
      gridExpanded = false
      gridActiveRow = 0
      gridActiveCol = 0
      gridScrollTopRow = 0
      rebuildDynamicRows(theme: theme)
    } else {
      guard hasMoreDynamicCandidates else { return }
      gridExpanded = true
      fetchDynamicCandidates(upTo: 80)
      rebuildDynamicRows(theme: theme)
      ensureExpandedCandidates(theme: theme)
      gridActiveRow = gridRows.count > 1 ? 1 : 0
      gridActiveCol = 0
      gridScrollTopRow = 0
    }
    refreshDynamicPanel(animated: true, reuseCaretPosition: true)
  }

  func scrollCapsuleGrid(down: Bool) {
    guard let panel = NSApp.squirrelAppDelegate.panel, !gridRows.isEmpty else { return }
    let theme = panel.activeTheme
    if !gridExpanded {
      if down && hasMoreDynamicCandidates {
        toggleCapsuleExpand()
      }
      return
    }
    let visRows = max(2, theme.capsuleExpandRows)
    if down {
      ensureExpandedCandidates(theme: theme)
      let maxTop = max(0, gridRows.count - visRows)
      if gridScrollTopRow < maxTop {
        gridScrollTopRow = min(maxTop, gridScrollTopRow + 1)
        if gridActiveRow < gridScrollTopRow {
          gridActiveRow = gridScrollTopRow
          gridActiveCol = min(gridActiveCol, max(0, gridRows[gridActiveRow].items.count - 1))
        }
        ensureExpandedCandidates(theme: theme)
      }
    } else {
      if gridScrollTopRow > 0 {
        gridScrollTopRow -= 1
        if gridActiveRow >= gridScrollTopRow + visRows {
          gridActiveRow = gridScrollTopRow + visRows - 1
          gridActiveCol = min(gridActiveCol, max(0, gridRows[gridActiveRow].items.count - 1))
        }
      }
    }
    refreshDynamicPanel(animated: true, reuseCaretPosition: true)
  }

  // swiftlint:disable:next identifier_name
  func page(up: Bool) -> Bool {
    guard session != 0, rimeAPI.find_session(session) else { return false }
    let handled = rimeAPI.change_page(session, up)
    if handled {
      rimeUpdate()
    }
    return handled
  }

  func moveCaret(forward: Bool) -> Bool {
    guard session != 0, rimeAPI.find_session(session) else { return false }
    let currentCaretPos = rimeAPI.get_caret_pos(session)
    guard let input = rimeAPI.get_input(session) else { return false }
    if forward {
      if currentCaretPos <= 0 {
        return false
      }
      rimeAPI.set_caret_pos(session, currentCaretPos - 1)
    } else {
      let inputStr = String(cString: input)
      if currentCaretPos >= inputStr.utf8.count {
        return false
      }
      rimeAPI.set_caret_pos(session, currentCaretPos + 1)
    }
    rimeUpdate()
    return true
  }

  override func recognizedEvents(_ sender: Any!) -> Int {
    let started = DeveloperLog.entryStart("recognizedEvents")
    defer { DeveloperLog.entryEnd("recognizedEvents", started) }
    return Int(NSEvent.EventTypeMask.Element(arrayLiteral: .keyDown, .flagsChanged).rawValue)
  }

  private static func currentModifiers(_ hwFlags: CGEventFlags) -> NSEvent.ModifierFlags {
    var syncedModifiers: NSEvent.ModifierFlags = []
    if hwFlags.contains(.maskAlphaShift) { syncedModifiers.insert(.capsLock) }
    if hwFlags.contains(.maskShift) { syncedModifiers.insert(.shift) }
    if hwFlags.contains(.maskControl) { syncedModifiers.insert(.control) }
    if hwFlags.contains(.maskAlternate) { syncedModifiers.insert(.option) }
    if hwFlags.contains(.maskCommand) { syncedModifiers.insert(.command) }
    return syncedModifiers
  }

  override func activateServer(_ sender: Any!) {
    let started = DeveloperLog.entryStart("activateServer")
    defer { DeveloperLog.entryEnd("activateServer", started) }
    updateGeneration &+= 1
    guard let nextClient = (sender as? IMKTextInput) ?? self.client() ?? self.client,
          DeveloperLog.step("activateServer: prepare client", { prepareClient(nextClient, activating: true) }) else { return }
    let gen = updateGeneration
    var keyboardLayout = NSApp.squirrelAppDelegate.config?.getString("keyboard_layout") ?? ""
    if keyboardLayout == "last" || keyboardLayout == "" {
      keyboardLayout = ""
    } else if keyboardLayout == "default" {
      keyboardLayout = "com.apple.keylayout.ABC"
    } else if !keyboardLayout.hasPrefix("com.apple.keylayout.") {
      keyboardLayout = "com.apple.keylayout.\(keyboardLayout)"
    }
    if keyboardLayout != "" {
      clientCall("overrideKeyboard") { client?.overrideKeyboard(withKeyboardNamed: keyboardLayout) }
    }
    // Activation delivers no flagsChanged event, and NSEvent.modifierFlags
    // only reflects this process's own event stream, so lastModifiers may
    // disagree with the actual hardware state by now. Seed all tracked flags
    // from the session-wide hardware state so Cmd+Tab / Option+Click never
    // leave stale bits that later synthesize bogus modifier releases.
    lastModifiers = DeveloperLog.step("activateServer: modifier state") {
      Self.currentModifiers(CGEventSource.flagsState(.combinedSessionState))
    }
    DeveloperLog.step("activateServer: status icon") {
      if session != 0 && rimeAPI.find_session(session) {
        NSApp.squirrelAppDelegate.updateStatusIcon(asciiMode: rimeAPI.get_option(session, "ascii_mode"))
      }
    }
    // overrideKeyboard can re-enter IMK before the activation finishes.
    guard gen == updateGeneration, let activeClient = self.client, activeClient === nextClient else {
      return
    }
    DeveloperLog.step("activateServer: typing record") { TypingRecorder.shared?.activated(self) }
    DeveloperLog.step("activateServer: text before cursor") { TextBeforeCursor.shared?.activated(self) }
    DeveloperLog.step("activateServer: dictation bridge") {
      NSApp.squirrelAppDelegate.dictationBridge?.controllerDidActivate(self, client: activeClient)
    }
  }

  override init!(server: IMKServer!, delegate: Any!, client: Any!) {
    let started = DeveloperLog.entryStart("init")
    defer { DeveloperLog.entryEnd("init", started) }
    self.client = client as? IMKTextInput
    self.cachedClientBundleID = nil
    super.init(server: server, delegate: delegate, client: client)

    let t1 = NotificationCenter.default.addObserver(
      forName: .init("SquirrelSetASCIIModeNotification"),
      object: nil,
      queue: .main
    ) { [weak self] notification in
      self?.handleASCIIModeToggle(notification)
    }

    let t2 = NotificationCenter.default.addObserver(
      forName: .init("SquirrelReportASCIIModeNotification"),
      object: nil,
      queue: .main
    ) { [weak self] notification in
      self?.reportASCIIMode(notification)
    }
    observerTokens = [t1, t2]
  }

  override func deactivateServer(_ sender: Any!) {
    let started = DeveloperLog.entryStart("deactivateServer")
    defer { DeveloperLog.entryEnd("deactivateServer", started) }
    let outgoing = sender as? IMKTextInput
    if let outgoing, let current = self.client, outgoing !== current {
      return
    }
    guard !isDeactivating else { return }
    isDeactivating = true
    defer { isDeactivating = false }
    updateGeneration &+= 1
    clearChord()
    cachedCaretContext = nil
    NSApp.squirrelAppDelegate.dictationBridge?.controllerDidDeactivate(self)
    guard isDeactivating else { return }
    let panel = NSApp.squirrelAppDelegate.panel
    if panel?.inputController === self {
      hidePalettes()
      guard isDeactivating else { return }
      if panel?.inputController === self { panel?.inputController = nil }
    } else {
      resetDynamicGrid()
    }
    let deactivatingClient = self.client ?? outgoing
    if hasActiveComposition {
      leaveComposition(sender)
    }
    TypingRecorder.shared?.deactivated(self)
    TextBeforeCursor.shared?.deactivated(self)
    if isDeactivating && self.client === deactivatingClient {
      self.client = nil
      self.cachedClientBundleID = nil
    }
  }

  /// Whether the client still holds the marked text we last sent, judged from its marked range: same
  /// UTF-16 length, nothing else. No answer from the client comes back as an empty range: not ours.
  static func holdsOurMarkedText(_ range: NSRange, sentLength: Int) -> Bool {
    sentLength > 0 && range.location != NSNotFound && range.length == sentLength
  }

  enum LeaveCaret: String { case ours = "at our caret", elsewhere, none }

  /// Where the client's selection is, against the caret we left in our marked text. No selection is no
  /// evidence either way.
  static func leaveCaret(_ selection: NSRange, marked: NSRange, sentCaret: Int) -> LeaveCaret {
    guard selection.location != NSNotFound else { return .none }
    return selection.location == marked.location + sentCaret && selection.length == 0 ? .ours : .elsewhere
  }

  /// Leaving a field with letters still open. The letters go in, in place of our marked text, as a commit
  /// would put them, while the client still holds that text and its caret is where we left it. Otherwise
  /// the app already ended the marked text, or moved on in the same editor (Notes puts the next note
  /// there and keeps reporting our range, with the caret elsewhere): nothing is written, only our own
  /// composition ends.
  private func leaveComposition(_ sender: Any!) {
    // Dictation's live text and a client that left before activation keep their own endings.
    guard !dictationMarkedTextActive, let client = self.client else {
      commitComposition(sender)
      return
    }
    let sent = preedit.utf16.count, caret = sentMarkedCaret
    let gen = updateGeneration
    let asked = ProcessInfo.processInfo.systemUptime
    // Synchronous questions to an app that may be busy or quitting: each answer is kept in a local, and
    // a newer activation or key delivered while the app answers owns the state from then on.
    func newer() -> Bool { gen != updateGeneration || !isDeactivating || self.client !== client }
    let range = clientCall("markedRange") { client.markedRange() }
    guard !newer() else {
      DeveloperLog.log("input", "leave with letters: answered after a newer event")
      return
    }
    let kind = range.location == NSNotFound ? "none" : range.length == 0 ? "empty" : range.length == sent ? "same length" : "other length"
    var place = "not asked"
    var write = Self.holdsOurMarkedText(range, sentLength: sent)
    if write {
      let selection = clientCall("selectedRange") { client.selectedRange() }
      guard !newer() else {
        DeveloperLog.log("input", "leave with letters: answered after a newer event")
        return
      }
      let found = Self.leaveCaret(selection, marked: range, sentCaret: caret)
      place = found.rawValue
      write = found != .elsewhere
    }
    let ms = Int((ProcessInfo.processInfo.systemUptime - asked) * 1000)
    DeveloperLog.log("input", "leave with letters: marked range \(kind), selection \(place), "
                     + "\(write ? "written" : "left to the app"), \(cachedClientBundleID ?? "unknown app"), \(ms) ms")
    if write {
      commitComposition(sender)
      return
    }
    updateGeneration &+= 1
    resetDynamicGrid()
    if session != 0, rimeAPI.find_session(session) { rimeAPI.clear_composition(session) }
    resetPreedit()
  }

  override func hidePalettes() {
    let started = DeveloperLog.entryStart("hidePalettes")
    defer { DeveloperLog.entryEnd("hidePalettes", started) }
    updateGeneration &+= 1
    resetDynamicGrid()
    barRequest = nil
    if let panel = NSApp.squirrelAppDelegate.panel,
       panel.inputController == nil || panel.inputController === self {
      panel.requestHide()
    }
    super.hidePalettes()
  }

  override func commitComposition(_ sender: Any!) {
    let started = DeveloperLog.entryStart("commitComposition")
    defer { DeveloperLog.entryEnd("commitComposition", started) }
    // A late commit for an old IMK client must leave the new composition intact.
    if let outgoing = sender as? IMKTextInput {
      if let current = client, outgoing !== current { return }
      if client == nil {
        guard hasActiveComposition else { return }
        client = outgoing
        cachedClientBundleID = nil
        cachedCaretContext = nil
      }
    }
    resetDynamicGrid()
    guard clearDictationMarkedText() else { return }
    if session != 0, rimeAPI.find_session(session), let input = rimeAPI.get_input(session), input.pointee != 0 {
      let rawText = String(cString: input)
      rimeAPI.clear_composition(session)
      if self.client == nil {
        updateGeneration &+= 1
        resetPreedit()
      } else {
        TypingRecorder.shared?.committed(self, text: rawText, blur: true)
        commit(string: rawText)
      }
    } else if !preedit.isEmpty {
      updateGeneration &+= 1
      let targetClient = client
      resetPreedit()
      clientCall("setMarkedText") { targetClient?.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty) }
    }
  }

  override func menu() -> NSMenu! {
    let started = DeveloperLog.entryStart("menu")
    defer { DeveloperLog.entryEnd("menu", started) }
    let app = NSApp.squirrelAppDelegate
    let state = app.readCompanionState()
    let lang = state.appLanguage

    let dictationBase = app.menuLocalized("menu_voice_dictation", en: "Voice Dictation", zhHans: "语音听写", appLanguage: lang)
    let dictationTitle = state.hotKeyDisplay.isEmpty ? dictationBase : "\(dictationBase) (\(state.hotKeyDisplay))"
    let dictation = NSMenuItem(title: dictationTitle, action: #selector(toggleDictation), keyEquivalent: "")
    dictation.target = self
    dictation.state = state.dictationEnabled ? .on : .off

    let history = NSMenuItem(
      title: app.menuLocalized("menu_dictation_history", en: "Dictation History…", zhHans: "听写记录…", appLanguage: lang),
      action: #selector(openDictationHistory),
      keyEquivalent: ""
    )
    history.target = self

    let dictionary = NSMenuItem(
      title: app.menuLocalized("menu_personal_dictionary", en: "Personal Dictionary…", zhHans: "个人词典…", appLanguage: lang),
      action: #selector(openPersonalDictionary),
      keyEquivalent: ""
    )
    dictionary.target = self

    let studio = NSMenuItem(
      title: app.menuLocalized("menu_settings", en: "Settings…", zhHans: "设置…", appLanguage: lang),
      action: #selector(openCompanion),
      keyEquivalent: ""
    )
    studio.target = self

    let menu = NSMenu()
    menu.addItem(studio)
    menu.addItem(.separator())
    menu.addItem(dictation)
    menu.addItem(history)
    menu.addItem(dictionary)
    if state.syncEnabled {
      let sync = NSMenuItem(
        title: app.menuLocalized("Sync user data", en: "Sync Now", zhHans: "立即同步", appLanguage: lang),
        action: #selector(syncUserData),
        keyEquivalent: ""
      )
      sync.target = self
      menu.addItem(.separator())
      menu.addItem(sync)
    }

    return menu
  }

  @objc func toggleDictation() {
    NSApp.squirrelAppDelegate.toggleCompanionDictation()
  }

  @objc func openDictationHistory() {
    NSApp.squirrelAppDelegate.openCompanion(page: "history")
  }

  @objc func openPersonalDictionary() {
    NSApp.squirrelAppDelegate.openCompanion(page: "dictionary")
  }

  @objc func openCompanion() {
    NSApp.squirrelAppDelegate.openCompanion(page: nil)
  }

  @objc func syncUserData() {
    NSApp.squirrelAppDelegate.syncUserData()
  }

  /// Repack the current composition without asking an IMK client to mark or insert text.
  /// A narrower bar can move the selected item off the first row. Expand in that case.
  func reflowCandidates(in panel: SquirrelPanel) {
    guard panel.inputController === self, let selected = highlightedIndex else { return }
    let theme = panel.activeTheme
    rebuildDynamicRows(theme: theme)
    if !gridExpanded && gridRows.first?.items.contains(where: { $0.globalIndex == selected }) != true {
      gridExpanded = true
      rebuildDynamicRows(theme: theme)
    }
    for (row, layout) in gridRows.enumerated() {
      if let col = layout.items.firstIndex(where: { $0.globalIndex == selected }) {
        gridActiveRow = row
        gridActiveCol = col
        gridScrollTopRow = min(row, max(gridScrollTopRow, row + 1 - theme.capsuleExpandRows))
        break
      }
    }
    cachedCaretContext = nil
    drawCandidateRows(in: panel, animated: false)
  }

  /// Runs once the key has returned, with what the controller holds by then.
  func drawBar(in panel: SquirrelPanel) {
    let request = barRequest
    barRequest = nil
    // A client that has gone, or been replaced, is never asked for its caret.
    guard let request, let client, request.client === client else {
      panel.hide()
      return
    }
    switch request.content {
    case .grid(let animated, let reuse):
      drawDynamicPanel(client, panel, animated: animated, reuseCaretPosition: reuse)
    case .page(let bar):
      drawPage(client, panel, bar)
    }
  }

  func refreshCandidates(for sessionId: RimeSessionId) {
    guard session == sessionId, session != 0, rimeAPI.find_session(session) else { return }
    rimeUpdate()
  }

  deinit {
    let started = DeveloperLog.entryStart("deinit")
    defer { DeveloperLog.entryEnd("deinit", started) }
    for token in observerTokens {
      NotificationCenter.default.removeObserver(token)
    }
    observerTokens.removeAll()
    destroySession()
  }
}

private extension SquirrelInputController {

  func onChordTimer(_: Timer) {
    var processed = false
    if session != 0 {
      // Dispatch every release even when a previous one was handled.
      for key in chord {
        if rimeAPI.process_key(session, Int32(key.keycode), Int32(key.modifiers | kReleaseMask.rawValue)) {
          processed = true
        }
      }
    }
    clearChord()
    if processed { rimeUpdate() }
  }

  func updateChord(keycode: UInt32, modifiers: UInt32) {
    guard chord.count < Self.keyRollOver, !chord.contains(where: { $0.keycode == keycode }) else { return }
    chord.append((keycode, modifiers))
    chordTimer?.invalidate()
    let duration = NSApp.squirrelAppDelegate.config?.getDouble("chord_duration") ?? 0
    chordTimer = Timer.scheduledTimer(withTimeInterval: duration > 0 ? duration : 0.1, repeats: false) { [weak self] timer in
      self?.onChordTimer(timer)
    }
  }

  func clearChord() {
    guard !chord.isEmpty || chordTimer != nil else { return }
    chord.removeAll(keepingCapacity: true)
    chordTimer?.invalidate()
    chordTimer = nil
  }

  private func createSession(for app: String) {
    currentApp = app
    appliedAppOptionKeys.removeAll()
    session = rimeAPI.create_session()
    schemaId = ""
    cachedSchemaID = ""
    cachedConfigID = nil
    appliedContext = nil
    cachedPagingBindings.removeAll()
    cachedRecognizerPatterns.removeAll()

    if session != 0 {
      updateAppOptions()
    }
  }

  func updateAppOptions() {
    guard session != 0, rimeAPI.find_session(session) else { return }
    let config = NSApp.squirrelAppDelegate.config
    var appOptions = currentApp.isEmpty ? [:] : config?.getAppOptions(currentApp) ?? [:]
    appASCIIRule = appOptions.removeValue(forKey: "ascii_mode")
    for key in appliedAppOptionKeys where appOptions[key] == nil {
      rimeAPI.set_option(session, key, false)
    }
    appliedAppOptionKeys = Set(appOptions.keys)
    for (key, value) in appOptions {
      rimeAPI.set_option(session, key, value)
    }
    if config?.getBool("unsafe/report_bundleid") == true {
      currentApp.withCString { name in
        rimeAPI.set_property(session, "client_app", name)
      }
    }
    syncInlineOptions()
  }

  private func syncInputLanguage() {
    guard session != 0, !hasNonEmptyRimeInput else { return }
    let app = NSApp.squirrelAppDelegate
    let current = rimeAPI.get_option(session, "ascii_mode")
    if let rule = appASCIIRule {
      if app.preferredASCII == nil { app.preferredASCII = current }
      if app.appASCII?.bundle != currentApp { app.appASCII = (currentApp, rule) }
    } else {
      app.appASCII = nil
    }
    let desired = app.appASCII?.value ?? app.preferredASCII ?? current
    syncedASCII = desired
    if current != desired {
      rimeAPI.set_option(session, "ascii_mode", desired)
      TypingRecorder.shared?.mode(self, ascii: desired, by: appASCIIRule != nil ? "app rule" : "last used")
    }
  }

  private func rememberInputLanguage(_ ascii: Bool) {
    guard syncedASCII != ascii else { return }
    syncedASCII = ascii
    let app = NSApp.squirrelAppDelegate
    if appASCIIRule == nil {
      app.preferredASCII = ascii
    } else if app.appASCII?.bundle == currentApp {
      app.appASCII?.value = ascii
    }
  }

  func syncInlineOptions() {
    guard session != 0 else { return }
    inlinePreedit = !rimeAPI.get_option(session, "no_inline") || rimeAPI.get_option(session, "inline")
    // Both the inline client and the panel draw their own caret.
    rimeAPI.set_option(session, "soft_cursor", false)
  }

  func destroySession() {
    if session != 0 {
      _ = rimeAPI.destroy_session(session)
      session = 0
    }
    appliedAppOptionKeys.removeAll()
    clearChord()
  }

  func processKey(_ rimeKeycode: UInt32, modifiers rimeModifiers: UInt32) -> Bool {
    if !rimeAPI.get_option(session, "_linear") { rimeAPI.set_option(session, "_linear", true) }
    if rimeAPI.get_option(session, "_vertical") { rimeAPI.set_option(session, "_vertical", false) }

    let handled = rimeAPI.process_key(session, Int32(rimeKeycode), Int32(rimeModifiers))

    if !handled {
      let isVimBackInCommandMode = rimeKeycode == XK_Escape || ((rimeModifiers & kControlMask.rawValue != 0) && (rimeKeycode == XK_c || rimeKeycode == XK_C || rimeKeycode == XK_bracketleft))
      if isVimBackInCommandMode && rimeAPI.get_option(session, "vim_mode") &&
          !rimeAPI.get_option(session, "ascii_mode") {
        rimeAPI.set_option(session, "ascii_mode", true)
      }
    } else {
      let isChordingKey = switch Int32(rimeKeycode) {
      case XK_space...XK_asciitilde, XK_Control_L, XK_Control_R, XK_Alt_L, XK_Alt_R, XK_Shift_L, XK_Shift_R:
        true
      default:
        false
      }
      if isChordingKey && rimeAPI.get_option(session, "_chord_typing") {
        updateChord(keycode: rimeKeycode, modifiers: rimeModifiers)
      } else if (rimeModifiers & kReleaseMask.rawValue) == 0 {
        clearChord()
      }
    }

    return handled
  }

  /// Hand Rime the text before the cursor before the first letter of a composition reaches it,
  /// from the value at hand, never asking the client, with 繁体 in 简体 for the language model
  /// (SimplifiedText). Only 长句增强's filter reads it, in 万象 and 雾凇.
  func applyTextBeforeCursor() {
    guard let context = TextBeforeCursor.shared, session != 0 else { return }
    let (version, text) = TypingRecorder.timed("context") { context.forModel(for: self) }
    guard version != appliedContext, !hasNonEmptyRimeInput else { return }
    appliedContext = version
    DeveloperLog.log("context", "\(context.source.rawValue), \(text.count) characters")
    var schema = schemaId
    if schema.isEmpty {
      var buffer = [CChar](repeating: 0, count: 128)
      if rimeAPI.get_current_schema(session, &buffer, buffer.count) { schema = String(cString: buffer) }
    }
    if schema == "wanxiang" || schema == "momonga_ice" { rimeAPI.set_property(session, "lm_rerank_context", text) }
  }

  @discardableResult
  func rimeConsumeCommittedText() -> Bool {
    var commitText = RimeCommit.rimeStructInit()
    if rimeAPI.get_commit(session, &commitText) {
      let text = commitText.text.map { String(cString: $0) }
      _ = rimeAPI.free_commit(&commitText)
      if let text {
        TypingRecorder.shared?.committed(self, text: text)
        return commit(string: text)
      }
    }
    return true
  }

  /// A session property, such as what 长句增强's language model did for this menu (`lm_rerank`).
  /// librime copies with strncpy: a value that fills the buffer has no NUL at its end, so the last
  /// byte stays out of reach and stays 0.
  private func property(_ name: String) -> String {
    var value = [CChar](repeating: 0, count: 256)
    return rimeAPI.get_property(session, name, &value, value.count - 1) ? String(cString: value) : ""
  }

  func rimeUpdate() {
    if dictationMarkedTextActive {
      if !hasNonEmptyRimeInput {
        hidePalettes()
        return
      }
      dictationMarkedTextActive = false
    }
    updateGeneration &+= 1
    guard rimeConsumeCommittedText() else { return }

    guard session != 0, rimeAPI.find_session(session) else {
      hidePalettes()
      return
    }

    var status = RimeStatus_stdbool.rimeStructInit()
    if rimeAPI.get_status(session, &status) {
      // Rime's inline_ascii is temporary while a composition is active.
      if !status.is_composing { rememberInputLanguage(status.is_ascii_mode) }
      // swiftlint:disable:next identifier_name
      let nextSchemaId = status.schema_id.map { String(cString: $0) }
      _ = rimeAPI.free_status(&status)
      if let nextSchemaId, schemaId.isEmpty || schemaId != nextSchemaId {
        schemaId = nextSchemaId
        appliedContext = nil
        syncInlineOptions()
      }
    }
    refreshSchemaSettingsIfNeeded()

    var ctx = RimeContext_stdbool.rimeStructInit()
    guard rimeAPI.get_context(session, &ctx) else {
      hidePalettes()
      return
    }

    // Extract all Swift values and free RimeContext BEFORE any synchronous IMK XPC call.
    let rawPreedit = ctx.composition.preedit.map { String(cString: $0) } ?? ""
    let compSelStart = ctx.composition.sel_start
    let compSelEnd = ctx.composition.sel_end
    let compCursorPos = ctx.composition.cursor_pos

    let page = Int(ctx.menu.page_no)
    let count = max(0, Int(ctx.menu.num_candidates))
    // The grid reads candidates by global index. Materialize the current
    // page only for the separate preedit panel, before releasing the context.
    let useGrid = inlinePreedit && count > 0 && ctx.menu.candidates != nil
    var first = ""
    var candidates: [String] = [], labels: [String] = []
    if let items = ctx.menu.candidates, count > 0 {
      if useGrid {
        if page == 0, let text = items[0].text { first = String(cString: text) }
      } else {
        candidates = (0..<count).map { items[$0].text.map { String(cString: $0) } ?? "" }
        if let keys = ctx.menu.select_keys {
          labels = String(cString: keys).map(String.init)
        } else if let names = ctx.select_labels {
          labels = (0..<max(0, Int(ctx.menu.page_size))).map { names[$0].map { String(cString: $0) } ?? "" }
        }
      }
    }
    let lastPage = ctx.menu.is_last_page
    let highlighted = Int(ctx.menu.highlighted_candidate_index)
    let rawInput = rimeAPI.get_input(session).map { String(cString: $0) } ?? ""
    _ = rimeAPI.free_context(&ctx)
    TypingRecorder.shared?.update(self, input: rawInput, preedit: rawPreedit, selectionStart: compSelStart,
                                  schema: schemaId, page: inlinePreedit ? nil : candidates, lm: property("lm_rerank"))

    func safeUTF8Index(in text: String, offset: Int32) -> String.Index {
      let clamped = max(0, Int(offset))
      let utf8Idx = text.utf8.index(text.utf8.startIndex, offsetBy: clamped, limitedBy: text.utf8.endIndex) ?? text.utf8.endIndex
      return String.Index(utf8Idx, within: text) ?? text.startIndex
    }
    let start = safeUTF8Index(in: rawPreedit, offset: compSelStart)
    let rawEnd = safeUTF8Index(in: rawPreedit, offset: compSelEnd)
    let end = max(start, rawEnd)
    let caretIdx = safeUTF8Index(in: rawPreedit, offset: compCursorPos)

    let gen = updateGeneration
    let targetClient = self.client

    let selRange = NSRange(location: start.utf16Offset(in: rawPreedit), length: rawPreedit.utf16.distance(from: start, to: end))
    if inlinePreedit {
      show(preedit: rawPreedit, selRange: selRange, caretPos: caretIdx.utf16Offset(in: rawPreedit))
    } else {
      // Use a full-width placeholder to prevent terminals from echoing raw preedit.
      show(preedit: rawPreedit.isEmpty ? "" : "　", selRange: NSRange(location: 0, length: 0), caretPos: 0)
    }

    // show() calls remote XPC setMarkedText; abort if a newer keystroke, commit, or deactivation re-entered.
    guard gen == updateGeneration, self.client === targetClient else { return }

    if useGrid, let panel = NSApp.squirrelAppDelegate.panel {
      let key = Composition(input: rawInput, cursor: compCursorPos, selectionStart: compSelStart,
                            selectionEnd: compSelEnd, preedit: rawPreedit, schema: schemaId)
      // Only the first page can tell us whether ranking changed.
      if gridComposition?.key != key || (page == 0 && gridComposition?.first != first) {
        resetDynamicGrid()
        gridComposition = (key, first)
        lastRimePageNo = page
        fetchDynamicCandidates(upTo: 16)
        rebuildDynamicRows(theme: panel.activeTheme)
        refreshDynamicPanel(animated: false)
      } else if page != lastRimePageNo {
        let goingForward = page > lastRimePageNo
        lastRimePageNo = page
        if goingForward {
          stepGridRowDown(theme: panel.activeTheme, resetCol: true)
        } else {
          stepGridRowUp(resetCol: true)
        }
      } else {
        refreshDynamicPanel(animated: false, reuseCaretPosition: true)
      }
    } else {
      resetDynamicGrid()
      showPanel(preedit: inlinePreedit ? "" : rawPreedit, selRange: selRange, caretPos: caretIdx.utf16Offset(in: rawPreedit),
                candidates: candidates, labels: labels, highlighted: highlighted,
                page: page, lastPage: lastPage)
    }
  }

  @discardableResult
  func commit(string: String) -> Bool {
    guard let client = client else { return false }
    updateGeneration &+= 1
    let gen = updateGeneration

    let forceMarkedText =
      session != 0 &&
      rimeAPI.get_option(session, "force_marked_text_for_direct_commit")

    // Direct commits such as full-width punctuation do not necessarily have an
    // active marked-text phase. Some NSTextInputClient implementations require
    // one before accepting insertText.
    if forceMarkedText && preedit.isEmpty && !string.isEmpty {
      let markedText = NSMutableAttributedString(string: string)
      clientCall("setMarkedText") { client.setMarkedText(
        markedText,
        selectionRange: NSRange(location: markedText.length, length: 0),
        replacementRange: .empty
      ) }
      guard gen == updateGeneration, self.client === client else { return false }
    }

    resetPreedit()
    clientCall("insertText") { client.insertText(string, replacementRange: .empty) }
    let intact = gen == updateGeneration && self.client === client
    TextBeforeCursor.shared?.inserted(self, text: string, intact: intact)
    guard intact else { return false }
    hidePalettes()
    return true
  }

  func show(preedit: String, selRange: NSRange, caretPos: Int) {
    guard let client = client else { return }
    if self.preedit.isEmpty && preedit.isEmpty {
      self.caretPos = caretPos
      self.selRange = selRange
      return
    }
    if self.preedit == preedit && self.caretPos == caretPos && self.selRange == selRange {
      return
    }

    if self.preedit != preedit {
      cachedCaretContext = nil
    }
    self.preedit = preedit
    self.caretPos = caretPos
    self.selRange = selRange

    let totalLen = preedit.utf16.count
    let start = min(max(0, selRange.location), totalLen)
    let safeCaret = min(max(0, caretPos), totalLen)
    let attrString = NSMutableAttributedString(string: preedit)
    if start > 0 {
      let convertedRange = NSRange(location: 0, length: start)
      if let attrs = mark(forStyle: kTSMHiliteConvertedText, at: convertedRange) as? [NSAttributedString.Key: Any] {
        attrString.setAttributes(attrs, range: convertedRange)
      }
    }
    let remainingRange = NSRange(location: start, length: max(0, totalLen - start))
    if remainingRange.length > 0 {
      if let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: remainingRange) as? [NSAttributedString.Key: Any] {
        attrString.setAttributes(attrs, range: remainingRange)
      } else {
        attrString.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: remainingRange)
      }
    }
    sentMarkedCaret = safeCaret
    TypingRecorder.timed("mark") {
      clientCall("setMarkedText") { client.setMarkedText(attrString, selectionRange: NSRange(location: safeCaret, length: 0), replacementRange: .empty) }
    }
  }

  private var hasMoreDynamicCandidates: Bool {
    guard let firstRow = gridRows.first else { return false }
    return !gridExhausted || gridItems.count > firstRow.items.count
  }

  private func resetPreedit() {
    preedit = ""
    selRange = NSRange(location: 0, length: 0)
    caretPos = 0
    cachedCaretContext = nil
  }

  private func resetClientState(createdNewSession: Bool) {
    resetDynamicGrid()
    resetPreedit()
    dictationMarkedTextActive = false
    if !createdNewSession && session != 0 && rimeAPI.find_session(session) {
      rimeAPI.clear_composition(session)
    }
    barRequest = nil
    if let panel = NSApp.squirrelAppDelegate.panel, panel.inputController === self {
      panel.requestHide()
    }
  }

  private func resetDynamicGrid() {
    gridItems.removeAll()
    gridRows.removeAll()
    gridExpanded = false
    gridActiveRow = 0
    gridActiveCol = 0
    gridScrollTopRow = 0
    gridExhausted = false
    gridComposition = nil
    rimeFetchedCount = 0
    lastRimePageNo = 0
    cachedCaretContext = nil
  }

  private func fetchDynamicCandidates(upTo targetCount: Int) {
    guard session != 0 && !gridExhausted else { return }
    let cappedTarget = min(targetCount, Self.candidateLimit)
    guard rimeFetchedCount < cappedTarget else { return }
    var iter = RimeCandidateListIterator()
    guard rimeAPI.candidate_list_from_index(session, &iter, Int32(rimeFetchedCount)) else {
      gridExhausted = true
      return
    }
    defer { rimeAPI.candidate_list_end(&iter) }
    var existingTexts = Set(gridItems.map { $0.text })
    while rimeFetchedCount < cappedTarget && rimeAPI.candidate_list_next(&iter) {
      let text = iter.candidate.text.map { String(cString: $0) } ?? ""
      rimeFetchedCount += 1
      if existingTexts.insert(text).inserted {
        gridItems.append(CapsuleCandidateItem(globalIndex: Int(iter.index), text: text))
      }
    }
    if rimeFetchedCount < cappedTarget {
      gridExhausted = true
    }
    TypingRecorder.shared?.shown(gridItems)
  }

  private func rebuildDynamicRows(theme: CapsuleStyle) {
    gridRows = SquirrelCapsuleView.packRows(items: gridItems, theme: theme, expanded: gridExpanded)
    if gridRows.isEmpty {
      gridActiveRow = 0
      gridActiveCol = 0
      gridScrollTopRow = 0
    } else {
      let visRows = max(2, theme.capsuleExpandRows)
      gridActiveRow = min(max(0, gridActiveRow), gridRows.count - 1)
      gridActiveCol = min(max(0, gridActiveCol), max(0, gridRows[gridActiveRow].items.count - 1))
      gridScrollTopRow = min(max(0, gridScrollTopRow), max(0, gridRows.count - visRows))
    }
  }

  private func ensureExpandedCandidates(theme: CapsuleStyle) {
    let visRows = max(2, theme.capsuleExpandRows)
    // The Rime cursor counts raw entries, including duplicate texts.
    while !gridExhausted && rimeFetchedCount < Self.candidateLimit && gridRows.count <= gridScrollTopRow + visRows + 3 {
      let prevFetched = rimeFetchedCount
      let previousCount = gridItems.count
      fetchDynamicCandidates(upTo: prevFetched + 72)
      if rimeFetchedCount == prevFetched { break }
      if gridItems.count != previousCount { rebuildDynamicRows(theme: theme) }
    }
  }

  private func refreshDynamicPanel(animated: Bool = false, reuseCaretPosition: Bool = false) {
    guard let client = client, let panel = NSApp.squirrelAppDelegate.panel else { return }
    var reuse = reuseCaretPosition
    if let barRequest, barRequest.client === client, case .grid(_, let reused) = barRequest.content {
      reuse = reuse && reused
    }
    barRequest = (.grid(animated: animated, reuseCaretPosition: reuse), client)
    panel.requestDraw(by: self)
  }

  private func drawDynamicPanel(_ client: IMKTextInput, _ panel: SquirrelPanel, animated: Bool, reuseCaretPosition: Bool) {
    let gen = updateGeneration
    let bundleID: String
    let startPos: NSRect
    let endPos: NSRect
    if reuseCaretPosition,
       let cached = cachedCaretContext,
       cached.client === client,
       cached.preedit == self.preedit,
       cached.startPos.height > 0,
       (cached.expanded == gridExpanded || gridExpanded) {
      bundleID = cached.bundleID
      startPos = cached.startPos
      endPos = cached.endPos
    } else {
      bundleID = keyboardBundleID
      let positions = resolveCaretPositions(for: client, panel: panel, bundleID: bundleID, expanded: gridExpanded, needEndPosition: true)
      guard gen == updateGeneration, self.client === client else { return }
      startPos = positions.start
      endPos = positions.end
      if startPos.height > 0 {
        cachedCaretContext = CachedCaretContext(
          client: client,
          preedit: self.preedit,
          expanded: gridExpanded,
          bundleID: bundleID,
          startPos: startPos,
          endPos: endPos
        )
      }
    }
    panel.position = startPos
    panel.endPosition = endPos
    panel.clientBundleID = bundleID
    drawCandidateRows(in: panel, animated: animated)
  }

  private func drawCandidateRows(in panel: SquirrelPanel, animated: Bool) {
    panel.updateDynamicCapsule(
      rows: gridRows,
      expanded: gridExpanded,
      activeRow: gridActiveRow,
      activeCol: gridActiveCol,
      scrollTopRow: gridScrollTopRow,
      hasMoreCandidates: hasMoreDynamicCandidates,
      animated: animated
    )
  }

  private func stepGridRowDown(theme: CapsuleStyle, resetCol: Bool) {
    let visRows = max(2, theme.capsuleExpandRows)
    if !gridExpanded {
      if hasMoreDynamicCandidates {
        toggleCapsuleExpand()
      }
      return
    }
    ensureExpandedCandidates(theme: theme)
    if gridActiveRow + 1 < gridRows.count {
      gridActiveRow += 1
    }
    if gridActiveRow >= gridScrollTopRow + visRows {
      gridScrollTopRow = gridActiveRow - visRows + 1
    }
    ensureExpandedCandidates(theme: theme)
    gridActiveCol = resetCol ? 0 : min(gridActiveCol, max(0, gridRows[gridActiveRow].items.count - 1))
    refreshDynamicPanel(animated: true, reuseCaretPosition: true)
  }

  private func stepGridRowUp(resetCol: Bool) {
    if !gridExpanded {
      return
    }
    if gridActiveRow > 0 {
      gridActiveRow -= 1
      if gridActiveRow < gridScrollTopRow {
        gridScrollTopRow = gridActiveRow
      }
      gridActiveCol = resetCol ? 0 : min(gridActiveCol, max(0, gridRows[gridActiveRow].items.count - 1))
      refreshDynamicPanel(animated: true, reuseCaretPosition: true)
    } else {
      toggleCapsuleExpand()
    }
  }

  private func refreshSchemaSettingsIfNeeded() {
    let currentConfigID = NSApp.squirrelAppDelegate.config.map(ObjectIdentifier.init)
    guard cachedSchemaID != schemaId || cachedConfigID != currentConfigID else { return }
    cachedSchemaID = schemaId
    cachedConfigID = currentConfigID
    cachedPagingBindings = [:]
    cachedRecognizerPatterns = []
    guard !schemaId.isEmpty, schemaId.first != ".",
          let schemaOpen = rimeAPI.schema_open, let configClose = rimeAPI.config_close else { return }
    var config = RimeConfig()
    guard schemaOpen(schemaId, &config) else { return }
    defer { _ = configClose(&config) }
    cachedRecognizerPatterns = parseRecognizerPatterns(from: &config)

    var bindings = parseCapsulePagingBindings(from: &config)
    if bindings.isEmpty,
       let getCString = rimeAPI.config_get_cstring,
       let presetPtr = getCString(&config, "key_binder/import_preset"),
       let configOpen = rimeAPI.config_open {
      let preset = String(cString: presetPtr).trimmingCharacters(in: .whitespacesAndNewlines)
      if !preset.isEmpty {
        var presetConfig = RimeConfig()
        if configOpen(preset, &presetConfig) {
          defer { _ = configClose(&presetConfig) }
          bindings = parseCapsulePagingBindings(from: &presetConfig)
        }
      }
    }
    cachedPagingBindings = bindings
  }

  // Deployment merges the preset's patterns into the schema, like key_binder.
  private func parseRecognizerPatterns(from config: inout RimeConfig) -> [NSRegularExpression] {
    guard let beginMap = rimeAPI.config_begin_map,
          let next = rimeAPI.config_next,
          let end = rimeAPI.config_end,
          let getCString = rimeAPI.config_get_cstring else {
      return []
    }
    var iterator = RimeConfigIterator()
    guard beginMap(&iterator, &config, "recognizer/patterns") else { return [] }
    defer { end(&iterator) }
    var result: [NSRegularExpression] = []
    while next(&iterator) {
      // A pattern ICU cannot read only keeps the candidate bar's own handling.
      guard let path = iterator.path, let pattern = getCString(&config, path),
            let regex = try? NSRegularExpression(pattern: String(cString: pattern)) else { continue }
      result.append(regex)
    }
    return result
  }

  /// Whether Rime's recognizer takes this key as part of what is being typed:
  /// Ice's `v1` symbols, Wanxiang's `V` expressions, `R` amounts, `U` code
  /// points and `N` dates, email addresses and URLs. librime asks this by
  /// matching the input plus the key against recognizer/patterns, with the
  /// match running to the end, so the candidate bar asks the same question.
  private func continuesRecognizedInput(_ rimeKeycode: UInt32) -> Bool {
    guard rimeKeycode > 0x20 && rimeKeycode < 0x7f, !cachedRecognizerPatterns.isEmpty,
          let input = rimeAPI.get_input(session) else { return false }
    let text = String(cString: input) + String(UnicodeScalar(UInt8(rimeKeycode)))
    let length = text.utf16.count
    return cachedRecognizerPatterns.contains { pattern in
      guard let match = pattern.firstMatch(in: text, range: NSRange(location: 0, length: length)) else { return false }
      return NSMaxRange(match.range) == length
    }
  }

  /// Plain pinyin is typed as lowercase letters and the `'` separator only.
  private var isPlainPinyinInput: Bool {
    guard var byte = rimeAPI.get_input(session) else { return true }
    while byte.pointee != 0 {
      let char = UInt8(bitPattern: byte.pointee)
      guard (0x61...0x7a).contains(char) || char == 0x27 else { return false }
      byte += 1
    }
    return true
  }

  private func parseCapsulePagingBindings(from config: inout RimeConfig) -> [CapsulePagingKey: CapsulePagingBinding] {
    guard let beginList = rimeAPI.config_begin_list,
          let next = rimeAPI.config_next,
          let end = rimeAPI.config_end,
          let getCString = rimeAPI.config_get_cstring else {
      return [:]
    }
    var iterator = RimeConfigIterator()
    guard beginList(&iterator, &config, "key_binder/bindings") else {
      return [:]
    }
    defer { end(&iterator) }

    var result: [CapsulePagingKey: CapsulePagingBinding] = [:]
    while next(&iterator) {
      guard let pathPtr = iterator.path else { continue }
      let basePath = String(cString: pathPtr)
      guard let whenPtr = getCString(&config, "\(basePath)/when"),
            let acceptPtr = getCString(&config, "\(basePath)/accept"),
            let sendPtr = getCString(&config, "\(basePath)/send") else {
        continue
      }
      let when = String(cString: whenPtr).trimmingCharacters(in: .whitespacesAndNewlines)
      let accept = String(cString: acceptPtr).trimmingCharacters(in: .whitespacesAndNewlines)
      let send = String(cString: sendPtr).trimmingCharacters(in: .whitespacesAndNewlines)

      let direction: CapsulePagingDirection
      switch send {
      case "Page_Up", "Prior":
        direction = .up
      case "Page_Down", "Next":
        direction = .down
      default:
        continue
      }

      let isHasMenu: Bool
      switch when {
      case "has_menu", "composing", "always":
        isHasMenu = true
      case "paging":
        isHasMenu = false
      default:
        continue
      }

      guard let key = Self.parseRimePagingAcceptKey(accept) else { continue }
      var binding = result[key] ?? CapsulePagingBinding()
      if isHasMenu {
        if binding.hasMenu == nil {
          binding.hasMenu = direction
        }
        if binding.paging == nil {
          binding.paging = direction
        }
      } else {
        if binding.paging == nil {
          binding.paging = direction
        }
      }
      result[key] = binding
    }
    return result
  }

  private static func parseRimePagingAcceptKey(_ raw: String) -> CapsulePagingKey? {
    guard !raw.isEmpty else { return nil }
    var shift = false
    let keyToken: String
    if raw.count > 1, raw.contains("+") {
      var parts = raw.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
      if parts.count >= 2 && parts.last == "" {
        parts.removeLast()
        parts[parts.count - 1] = "+"
      }
      guard let last = parts.popLast(), !last.isEmpty else { return nil }
      for mod in parts {
        switch mod {
        case "Shift":
          shift = true
        default:
          return nil
        }
      }
      keyToken = last
    } else {
      keyToken = raw
    }

    if keyToken == "ISO_Left_Tab" {
      return CapsulePagingKey(keyval: XK_Tab, shift: true)
    }
    if let mapped = rimeNamedKeyvals[keyToken] {
      return CapsulePagingKey(keyval: mapped, shift: shift)
    }
    if keyToken.unicodeScalars.count == 1,
       let scalar = keyToken.unicodeScalars.first,
       scalar.value >= 0x20 && scalar.value <= 0x7e {
      return CapsulePagingKey(keyval: Int32(scalar.value), shift: shift)
    }
    return nil
  }

  private func handleBoundCapsulePagingKey(
    rimeKeycode: UInt32,
    hasShift: Bool,
    theme: CapsuleStyle
  ) -> Bool {
    let rawKeyval = Int32(rimeKeycode)
    let keyval = (rawKeyval == XK_ISO_Left_Tab) ? XK_Tab : rawKeyval
    let shift = hasShift || (rawKeyval == XK_ISO_Left_Tab)
    guard let binding = cachedPagingBindings[CapsulePagingKey(keyval: keyval, shift: shift)] else {
      return false
    }
    let direction = (gridActiveRow > 0) ? (binding.paging ?? binding.hasMenu) : binding.hasMenu
    guard let direction else { return false }
    switch direction {
    case .down:
      stepGridRowDown(theme: theme, resetCol: true)
    case .up:
      stepGridRowUp(resetCol: true)
    }
    return true
  }

  private func isPunctuationKey(_ rimeKeycode: UInt32) -> Bool {
    switch rimeKeycode {
    case 0x21...0x2f, 0x3a...0x40, 0x5b...0x60, 0x7b...0x7e:
      return true
    default:
      return false
    }
  }

  private var highlightedIndex: Int? {
    guard gridRows.indices.contains(gridActiveRow),
          gridRows[gridActiveRow].items.indices.contains(gridActiveCol) else { return nil }
    return gridRows[gridActiveRow].items[gridActiveCol].globalIndex
  }

  private func syncHighlightedCandidateToRime() {
    guard session != 0, gridActiveRow != 0 || gridActiveCol != 0, let highlightedIndex else { return }
    _ = rimeAPI.highlight_candidate?(session, highlightedIndex)
  }

  // swiftlint:disable:next cyclomatic_complexity
  private func handleDynamicCapsuleKey(rimeKeycode: UInt32, modifiers: NSEvent.ModifierFlags) -> Bool {
    guard session != 0,
          !gridRows.isEmpty,
          let panel = NSApp.squirrelAppDelegate.panel,
          !rimeAPI.get_option(session, "ascii_mode") else {
      return false
    }
    // Control+Shift+Delete/Backspace deletes the active capsule candidate from userdb.
    if modifiers.contains(.control) && modifiers.contains(.shift)
        && (rimeKeycode == UInt32(XK_BackSpace) || rimeKeycode == UInt32(XK_Delete)) {
      guard let highlightedIndex else { return false }
      let word = gridItems.first { $0.globalIndex == highlightedIndex }?.text ?? ""
      let typed = rimeAPI.get_input(session).map { String(cString: $0) } ?? ""
      guard LearnedWords.forget(session: session, index: highlightedIndex) else { return false }
      TypingRecorder.shared?.forgot(input: typed, text: word)
      resetDynamicGrid()
      rimeUpdate()
      return true
    }
    if !modifiers.isDisjoint(with: [.command, .control, .option]) {
      return false
    }
    let hasShift = modifiers.contains(.shift)
    // Keys the bar selects or moves with stay Rime's while they are part of what is being typed.
    let isBarKey = (UInt32(XK_1)...UInt32(XK_9)).contains(rimeKeycode)
      || [XK_minus, XK_equal, XK_plus].contains(Int32(rimeKeycode))
      || cachedPagingBindings[CapsulePagingKey(keyval: Int32(rimeKeycode), shift: hasShift)] != nil
    if isBarKey && continuesRecognizedInput(rimeKeycode) { return false }
    let theme = panel.activeTheme
    let visRows = max(2, theme.capsuleExpandRows)

    // Shifted keys bypass normal navigation but can still have paging bindings.
    func handleBindingOrPunctuation() -> Bool {
      if handleBoundCapsulePagingKey(rimeKeycode: rimeKeycode, hasShift: hasShift, theme: theme) { return true }
      if isPunctuationKey(rimeKeycode) { syncHighlightedCandidateToRime() }
      return false
    }

    // In plain pinyin, '=' or '+' (Shift+=) expands into Apple-style grid, then steps down
    // ONE row per press, and '-' steps back. In any other composition, such as English
    // with capitals ("C++"), these keys are Rime's unless the schema pages with them.
    if rimeKeycode == UInt32(XK_equal) || rimeKeycode == UInt32(XK_plus) {
      guard isPlainPinyinInput else { return handleBindingOrPunctuation() }
      stepGridRowDown(theme: theme, resetCol: true)
      return true
    }
    if hasShift { return handleBindingOrPunctuation() }

    switch Int32(rimeKeycode) {
    case XK_Down:
      stepGridRowDown(theme: theme, resetCol: false)
      return true

    case XK_Page_Down:
      if !gridExpanded {
        if hasMoreDynamicCandidates {
          toggleCapsuleExpand()
        }
      } else {
        gridScrollTopRow += visRows
        ensureExpandedCandidates(theme: theme)
        let maxTop = max(0, gridRows.count - visRows)
        gridScrollTopRow = min(gridScrollTopRow, maxTop)
        gridActiveRow = min(gridRows.count - 1, gridActiveRow + visRows)
        gridActiveCol = 0
        refreshDynamicPanel(animated: true, reuseCaretPosition: true)
      }
      return true

    case XK_minus:
      guard isPlainPinyinInput else { return handleBindingOrPunctuation() }
      stepGridRowUp(resetCol: true)
      return true

    case XK_Page_Up:
      if !gridExpanded {
        return true
      }
      if gridScrollTopRow == 0 && gridActiveRow <= 1 {
        toggleCapsuleExpand()
      } else {
        gridScrollTopRow = max(0, gridScrollTopRow - visRows)
        gridActiveRow = max(0, gridActiveRow - visRows)
        gridActiveCol = 0
        refreshDynamicPanel(animated: true, reuseCaretPosition: true)
      }
      return true

    case XK_Up:
      stepGridRowUp(resetCol: false)
      return true

    case XK_Right:
      // Allow moving the preedit caret right when the user previously moved it left inside preedit.
      if !gridExpanded && gridActiveCol == 0,
         let rawInput = rimeAPI.get_input(session),
         rimeAPI.get_caret_pos(session) < strlen(rawInput) {
        return false
      }
      guard gridRows.indices.contains(gridActiveRow) else { return false }
      let curCount = gridRows[gridActiveRow].items.count
      if gridActiveCol + 1 < curCount {
        gridActiveCol += 1
        refreshDynamicPanel(animated: true, reuseCaretPosition: true)
      } else if !gridExpanded {
        if hasMoreDynamicCandidates {
          toggleCapsuleExpand()
        }
      } else {
        ensureExpandedCandidates(theme: theme)
        if gridActiveRow + 1 < gridRows.count {
          gridActiveRow += 1
          gridActiveCol = 0
          if gridActiveRow >= gridScrollTopRow + visRows {
            gridScrollTopRow = gridActiveRow - visRows + 1
          }
          refreshDynamicPanel(animated: true, reuseCaretPosition: true)
        }
      }
      return true

    case XK_Left:
      if gridActiveCol > 0 {
        gridActiveCol -= 1
        refreshDynamicPanel(animated: true, reuseCaretPosition: true)
        return true
      }
      if gridExpanded && gridActiveRow > 0 {
        gridActiveRow -= 1
        gridActiveCol = max(0, gridRows[gridActiveRow].items.count - 1)
        if gridActiveRow < gridScrollTopRow {
          gridScrollTopRow = gridActiveRow
        }
        refreshDynamicPanel(animated: true, reuseCaretPosition: true)
        return true
      }
      return false

    case XK_1...XK_9:
      // A digit picks only from the active row. Past the row it does nothing, since
      // Rime's page can hold a word the bar does not show. Rime gets a digit only
      // when the composition has fewer candidates than that digit.
      guard gridRows.indices.contains(gridActiveRow) else { return false }
      let col = Int(rimeKeycode - UInt32(XK_1))
      if col >= gridRows[gridActiveRow].items.count {
        return (!gridExpanded && col >= gridItems.count) ? false : true
      }
      _ = selectGlobalCandidate(gridRows[gridActiveRow].items[col].globalIndex)
      return true

    case XK_space:
      guard let highlightedIndex else { return false }
      _ = selectGlobalCandidate(highlightedIndex)
      return true

    case XK_Escape:
      if gridExpanded {
        toggleCapsuleExpand()
        return true
      }
      return false

    default: return handleBindingOrPunctuation()
    }
  }

  private func prepareClient(_ incoming: IMKTextInput, activating: Bool) -> Bool {
    // IMK may reactivate the same proxy inside deactivateServer's final insert.
    isDeactivating = false
    let changed = client !== incoming
    if changed {
      // Retire the previous client's preview while it still owns the marked range.
      guard DeveloperLog.step("prepare client: clear live text", { clearDictationMarkedText() }) else { return false }
      client = incoming
      cachedClientBundleID = nil
      clearChord()
      DeveloperLog.step("prepare client: text before cursor") { TextBeforeCursor.shared?.activated(self) }
    }
    let needsSession = session == 0 || !rimeAPI.find_session(session)
    if changed || needsSession {
      updateGeneration &+= 1
      DeveloperLog.step("prepare client: reset state") { resetClientState(createdNewSession: needsSession) }
    } else if activating && !hasNonEmptyRimeInput && !dictationMarkedTextActive {
      resetPreedit()
    }
    // bundleIdentifier can synchronously deliver a newer activation or key.
    let gen = updateGeneration
    let bundleID = DeveloperLog.step("prepare client: bundle") { activating || needsSession ? activeClientBundleID : keyboardBundleID }
    guard gen == updateGeneration, client === incoming else { return false }
    // A replacement proxy may not report its bundle yet. Detach the
    // previous owner's rules immediately, then resolve on the next event.
    let changedApp = currentApp != bundleID
    if needsSession {
      // Open first, so this session finds librime's shared resources loaded (V2.1-PAL-55).
      let app = NSApp.squirrelAppDelegate
      DeveloperLog.step("prepare client: warm session") { app.keepRimeWarm() }
      DeveloperLog.step("prepare client: rime session") { createSession(for: bundleID) }
      if session != 0 { app.keepRimeWarm(schema: SquirrelApplicationDelegate.schemaID(of: session, rimeAPI)) }
      if session == 0 && !activating { return false }
    } else if changedApp {
      currentApp = bundleID
      DeveloperLog.step("prepare client: app options") { updateAppOptions() }
    }
    if activating || needsSession || changed || changedApp {
      DeveloperLog.step("prepare client: input language") { syncInputLanguage() }
    }
    return true
  }

  private func resolveCaretPositions(
    for client: IMKTextInput,
    panel: SquirrelPanel? = nil,
    bundleID: String = "",
    expanded: Bool = false,
    needEndPosition: Bool = true
  ) -> (start: NSRect, end: NSRect) {
    var startRect = NSRect.zero
    let startAttrs = TypingRecorder.timed("caret") { clientCall("attributes") { client.attributes(forCharacterIndex: 0, lineHeightRectangle: &startRect) } }
    guard startRect.validCaretGeometry else { return (.zero, .zero) }
    guard needEndPosition else {
      return (startRect, startRect)
    }
    let inlineText = self.preedit
    let utf16Count = inlineText.utf16.count
    guard utf16Count > 0 else {
      return (startRect, startRect)
    }
    if let panel, !panel.needsEndPosition(for: bundleID, startPos: startRect, expanded: expanded) {
      return (startRect, startRect)
    }

    func resolveFont(from attrs: [AnyHashable: Any]?, lineHeight: CGFloat) -> NSFont {
      if let reported = attrs?[NSAttributedString.Key.font] as? NSFont,
         reported.pointSize <= lineHeight,
         lineHeight <= reported.pointSize * 1.6 {
        return reported
      }
      return NSFont.systemFont(ofSize: max(10, lineHeight / 1.25))
    }

    let lastChar = inlineText.last.map(String.init) ?? ""
    let lastIndex = max(0, utf16Count - lastChar.utf16.count)
    var lastRect = NSRect.zero
    let lastAttrs: [AnyHashable: Any]?
    if lastIndex == 0 {
      lastRect = startRect
      lastAttrs = startAttrs
    } else {
      lastAttrs = TypingRecorder.timed("end") { clientCall("attributes") { client.attributes(forCharacterIndex: lastIndex, lineHeightRectangle: &lastRect) } }
      if !lastRect.validCaretGeometry { lastRect = .zero }
    }

    // Some clients repeat the start rect at every index. A wrapped line can
    // legitimately begin at the same X, so keep its reported position.
    let repeatsStart = abs(lastRect.minX - startRect.minX) < 0.5 && !SquirrelPanel.spansMultipleLines(startRect, lastRect)
    if lastIndex > 0 && startRect.height > 0 && (lastRect.height == 0 || repeatsStart) {
      let lineHeight = max(abs(startRect.width), abs(startRect.height))
      let font = resolveFont(from: startAttrs, lineHeight: lineHeight)
      let totalWidth = (inlineText as NSString).size(withAttributes: [.font: font]).width
      return (startRect, NSRect(x: startRect.minX + totalWidth, y: startRect.minY, width: 0, height: startRect.height))
    }

    if lastRect.height > 0 {
      if lastRect.width > 1 {
        return (startRect, NSRect(x: lastRect.maxX, y: lastRect.minY, width: 0, height: lastRect.height))
      }
      let lineHeight = max(abs(lastRect.width), abs(lastRect.height))
      let font = resolveFont(from: lastAttrs, lineHeight: lineHeight)
      let charWidth = (lastChar as NSString).size(withAttributes: [.font: font]).width
      return (startRect, NSRect(x: lastRect.minX + charWidth, y: lastRect.minY, width: 0, height: lastRect.height))
    }

    return (startRect, startRect)
  }

  // swiftlint:disable:next function_parameter_count
  func showPanel(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], labels: [String], highlighted: Int, page: Int, lastPage: Bool) {
    guard let client = client, let panel = NSApp.squirrelAppDelegate.panel else { return }
    // Nothing to show hides only this controller's own bar.
    if preedit.isEmpty && candidates.isEmpty && !panel.hasPendingStatusMessage && panel.inputController !== self { return }
    barRequest = (.page(PageBar(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates,
                                labels: labels, highlighted: highlighted, page: page, lastPage: lastPage)), client)
    panel.requestDraw(by: self)
  }

  private func drawPage(_ client: IMKTextInput, _ panel: SquirrelPanel, _ bar: PageBar) {
    if bar.preedit.isEmpty && bar.candidates.isEmpty && !panel.hasPendingStatusMessage {
      if panel.isVisible && !panel.isShowingStatusToast {
        panel.hide()
      }
      return
    }
    let gen = updateGeneration
    let bundleID = keyboardBundleID
    let (startPos, endPos) = resolveCaretPositions(for: client, panel: panel, bundleID: bundleID, expanded: false, needEndPosition: false)
    guard gen == updateGeneration, self.client === client else { return }
    panel.position = startPos
    panel.endPosition = endPos
    panel.clientBundleID = bundleID
    panel.update(preedit: bar.preedit, selRange: bar.selRange, caretPos: bar.caretPos, candidates: bar.candidates,
                 labels: bar.labels, highlighted: bar.highlighted, page: bar.page, lastPage: bar.lastPage)
  }

  private func handleASCIIModeToggle(_ notification: Notification) {
    guard client != nil else { return }
    guard NSApp.squirrelAppDelegate.dictationBridge?.activeController === self else { return }
    guard let enableASCII = notification.object as? Bool else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    let wasAscii = rimeAPI.get_option(session, "ascii_mode")
    announcingModeSwitch { rimeAPI.set_option(session, "ascii_mode", enableASCII) }
    if wasAscii != enableASCII { TypingRecorder.shared?.mode(self, ascii: enableASCII, by: "menu") }
    rimeUpdate()
  }

  // Switching between Chinese and English with Shift, Caps Lock or an explicit
  // request may show a short hint. Activation, app rules and schema loads change
  // modes without one, and so does a request that leaves the mode as it was.
  private func announcingModeSwitch(_ allowed: Bool = true, _ body: () -> Void) {
    guard allowed, let panel = NSApp.squirrelAppDelegate.panel else { body(); return }
    let wasAscii = rimeAPI.get_option(session, "ascii_mode")
    panel.acceptingStatus(body)
    if rimeAPI.get_option(session, "ascii_mode") == wasAscii { panel.discardPendingStatus() }
  }

  // macOS 14 and later show the input source and Caps Lock state at the caret
  // unless this indicator is turned off.
  static var systemIndicatesCapsLock: Bool {
    CFPreferencesCopyAppValue("TSMLanguageIndicatorEnabled" as CFString, kCFPreferencesAnyApplication) as? Bool ?? true
  }

  private func reportASCIIMode(_: Notification) {
    guard client != nil else { return }
    guard NSApp.squirrelAppDelegate.dictationBridge?.activeController === self else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    let isASCIIMode = rimeAPI.get_option(session, "ascii_mode")
    let status = isASCIIMode ? "ascii" : "nascii"

    DistributedNotificationCenter.default().postNotificationName(
      .init("MomongaASCIIModeResponse"),
      object: status,
      userInfo: nil,
      deliverImmediately: true
    )
  }

}

extension SquirrelInputController {
  var hasActiveClient: Bool {
    client != nil
  }

  var dictationClientIdentity: ObjectIdentifier? { client.map { ObjectIdentifier($0) } }

  /// V2.1-PAL-52, developer log only: one synchronous call into the app that took over 20 ms gets one
  /// line, so a stall of this process can be matched to the call that caused it.
  func clientCall<T>(_ name: StaticString, _ body: () -> T) -> T {
    guard let start = DeveloperLog.stepStart() else { return body() }
    let value = body()
    let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
    if ms > 20 {
      let committing = NSApp.squirrelAppDelegate.dictationBridge?.isCommitting == true
      DeveloperLog.log("client", String(format: "client call %@ %.1f ms, %@, during commit %@", "\(name)", ms,
                                        cachedClientBundleID ?? "unknown app", committing ? "yes" : "no"))
    }
    return value
  }

  var dictationMarkedRange: NSRange { clientCall("markedRange") { client?.markedRange() } ?? .empty }
  var dictationSelectedRange: NSRange { clientCall("selectedRange") { client?.selectedRange() } ?? .empty }
  var dictationDocumentLength: Int { clientCall("length") { client?.length() } ?? NSNotFound }

  /// The editor's text in the span, or nil when the editor does not say.
  func dictationText(in span: NSRange) -> String? {
    guard let client else { return nil }
    let generation = updateGeneration
    let value = clientCall("attributedSubstring") { client.attributedSubstring(from: span) }
    guard self.client === client, generation == updateGeneration else { return nil }
    return value?.string
  }

  /// What the app reports before the cursor, up to `limit` UTF-16 units, with the bridge's
  /// read-back guards: never while composing, and nothing if the client or generation changed.
  func readTextBeforeCursor(limit: Int) -> TextBeforeCursor.Reading {
    guard let client, !hasActiveComposition else { return .busy }
    let generation = updateGeneration, started = ProcessInfo.processInfo.systemUptime
    func current() -> Bool { self.client === client && generation == updateGeneration }
    let selection = clientCall("selectedRange") { client.selectedRange() }
    guard current() else { return .busy }
    guard selection.location != NSNotFound, selection.location >= 0, selection.length >= 0,
          selection.length != NSNotFound, selection.location < Int(Int32.max) else { return .unreadable }
    let span = NSRange(location: max(0, selection.location - limit), length: min(limit, selection.location))
    var text = ""
    if span.length > 0 {
      let value = clientCall("attributedSubstring") { client.attributedSubstring(from: span) }?.string
      guard current() else { return .busy }
      guard let value, value.utf16.count == span.length else { return .unreadable }
      text = value
    }
    return .text(text, partial: span.location > 0, seconds: ProcessInfo.processInfo.systemUptime - started)
  }

  /// The text before the cursor for dictation, or nil when there is none for this field.
  var textBeforeCursor: String? {
    guard let context = TextBeforeCursor.shared else { return nil }
    let text = context.current(for: self).text
    DeveloperLog.log("context", "dictation \(context.source.rawValue), \(text.count) characters")
    return text.isEmpty ? nil : text
  }

  /// What the person corrected after earlier dictations, for the next prepare reply.
  func takeDictationCorrections() -> [IMKCorrection] {
    TextBeforeCursor.shared?.corrections.take() ?? []
  }

  // Used only when a source switch did not produce an activation. Both
  // queries may synchronously replace the client or invalidate the session.
  func hasLiveDictationCaret(allowed: () -> Bool) -> Bool {
    guard let client, !hasActiveComposition else { return false }
    let generation = updateGeneration
    let range = clientCall("selectedRange") { client.selectedRange() }
    guard range.location >= 0, range.location != NSNotFound, range.length == 0,
          generation == updateGeneration, self.client === client, allowed() else { return false }
    var rect = NSRect.zero
    // IMK uses inline-session offsets. Without a composition, zero means the current selection.
    _ = clientCall("attributes") { client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect) }
    return rect.validCaretGeometry && rect.height > 0 && generation == updateGeneration
      && self.client === client && allowed()
  }

  var activeClientBundleID: String {
    guard let current = client else { return "" }
    if let cached = cachedClientBundleID, !cached.isEmpty {
      return cached
    }
    let bid = clientCall("bundleIdentifier") { current.bundleIdentifier() } ?? ""
    if self.client === current {
      if !bid.isEmpty {
        cachedClientBundleID = bid
      }
      return bid
    }
    if let newCached = cachedClientBundleID, !newCached.isEmpty {
      return newCached
    }
    guard let latest = self.client else { return "" }
    let latestBid = clientCall("bundleIdentifier") { latest.bundleIdentifier() } ?? ""
    if self.client === latest, !latestBid.isEmpty {
      cachedClientBundleID = latestBid
    }
    return latestBid
  }

  func prepareForDictation() {
    guard hasActiveComposition else { return }
    let initialClient = self.client
    let initialSession = session
    updateGeneration &+= 1
    // Commit any in-progress Rime composition cleanly (selecting current highlighted candidate if available),
    // otherwise clear marked text so no stale preedit interferes with dictated text.
    if session != 0 && rimeAPI.find_session(session) {
      syncHighlightedCandidateToRime()
      _ = rimeAPI.commit_composition(session)
      // An insert may synchronously start the next composition, even on the same client.
      guard rimeConsumeCommittedText(), self.client === initialClient, session == initialSession else { return }
      if hasNonEmptyRimeInput {
        rimeAPI.clear_composition(session)
      }
    }
    if dictationMarkedTextActive {
      guard clearDictationMarkedText() else { return }
    } else if !preedit.isEmpty {
      let gen = updateGeneration
      resetPreedit()
      initialClient?.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty)
      guard gen == updateGeneration, self.client === initialClient else { return }
    }
    hidePalettes()
  }

  private func ownsWebMark(_ mark: NSRange) -> Bool {
    if let webDraft, webDraft.location != NSNotFound { return mark == webDraft }
    return mark.location == NSNotFound || mark.length == 0
  }

  // Losing a confirmed mark is a change of target, even when WebKit reuses
  // the same proxy. Forget local state without erasing the current editor.
  private func abandonWebDraft() {
    NSApp.squirrelAppDelegate.dictationBridge?.controllerDidInterruptDictation(self, detail: "web_mark_changed")
    if dictationMarkedTextActive {
      updateGeneration &+= 1
      dictationMarkedTextActive = false
      resetPreedit()
    }
  }

  @discardableResult
  func updateDictationMarkedText(
    _ text: String, policy: DictationHostPolicy = .standard,
    canConfirmWebDraft: () -> Bool = { false }, allowed: () -> Bool
  ) -> Bool {
    guard let client else { return false }
    if policy == .webKit, !text.isEmpty {
      let gen = updateGeneration
      let mark = clientCall("markedRange") { client.markedRange() }
      guard gen == updateGeneration, self.client === client, allowed() else { return false }
      guard ownsWebMark(mark) else { abandonWebDraft(); return false }
      if dictationMarkedTextActive && preedit == text { return mark.location != NSNotFound && mark.length > 0 }
    }
    if text.isEmpty {
      if dictationMarkedTextActive {
        guard allowed(), self.client === client else { return false }
        clearDictationMarkedText()
      }
      return true
    }
    if dictationMarkedTextActive && preedit == text {
      return true
    }
    let attrString = NSMutableAttributedString(string: text)
    let fullRange = NSRange(location: 0, length: attrString.length)
    if let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: fullRange) as? [NSAttributedString.Key: Any] {
      attrString.setAttributes(attrs, range: fullRange)
    } else {
      attrString.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: fullRange)
    }
    guard allowed(), self.client === client else { return false }
    let first = !dictationMarkedTextActive
    if first {
      dictationSelectionLeft = false
      noteDictationSelection(client)
      guard self.client === client else { return false }
    }
    updateGeneration &+= 1
    let gen = updateGeneration
    if policy == .webKit, webDraft == nil { webDraft = .empty }
    dictationMarkedTextActive = true
    preedit = text
    selRange = NSRange(location: 0, length: attrString.length)
    caretPos = attrString.length
    cachedCaretContext = nil
    clientCall("setMarkedText") { client.setMarkedText(
      attrString,
      selectionRange: NSRange(location: attrString.length, length: 0),
      replacementRange: .empty
    ) }
    if first, DeveloperLog.enabled, gen == updateGeneration, self.client === client {
      let mark = clientCall("markedRange") { client.markedRange() }, selection = clientCall("selectedRange") { client.selectedRange() }
      DeveloperLog.log("dictation", "first live text \(text.utf16.count) written: mark \(Self.position(mark)), selection \(Self.position(selection))")
    }
    // A commit can retire this request inside either WebKit call. Finish
    // tracking the applied mark for that commit, without publishing a stale preview.
    var publish = true
    func mayFinish(_ generation: UInt64) -> Bool {
      guard generation == updateGeneration, self.client === client else { return false }
      publish = publish && allowed()
      let authorized = publish || (policy == .webKit && canConfirmWebDraft())
      guard generation == updateGeneration, self.client === client else { return false }
      if !authorized {
        if policy == .webKit {
          abandonWebDraft()
        } else {
          clearDictationMarkedText()
        }
      }
      return authorized
    }
    guard mayFinish(gen) else { return false }
    hidePalettes()
    if policy == .webKit {
      guard dictationMarkedTextActive, self.client === client, preedit == text else { return false }
      let check = updateGeneration
      let mark = clientCall("markedRange") { client.markedRange() }
      guard mayFinish(check) else { return false }
      if mark.location == NSNotFound || mark.length == 0 {
        if let webDraft, webDraft.location != NSNotFound { abandonWebDraft() }
        return false
      }
      guard mark.location >= 0, mark.length == attrString.length, mark.location < NSNotFound - mark.length,
            webDraft == nil || webDraft?.location == NSNotFound || webDraft?.location == mark.location else {
        abandonWebDraft()
        return false
      }
      webDraft = mark
    }
    return publish && dictationMarkedTextActive && self.client === client && preedit == text
  }

  /// For the developer log only: what the field says about our live text, as classes and lengths.
  /// Never text. Asks the field again, so it is called only when the developer log is on.
  func liveTextReport() -> String {
    guard let client else { return "client none" }
    let generation = updateGeneration
    let marked = clientCall("markedRange") { client.markedRange() }, selected = clientCall("selectedRange") { client.selectedRange() }
    var rect = NSRect.zero
    _ = clientCall("attributes") { client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect) }
    func describe(_ range: NSRange) -> String {
      range.location == NSNotFound || range.length == NSNotFound ? "none" : "length \(range.length)"
    }
    let caret = rect.validCaretGeometry && (rect.width > 0 || rect.height > 0) ? "valid" : "invalid"
    let changed = generation == updateGeneration ? "" : ", changed while asked"
    return "marked \(describe(marked)), selected \(describe(selected)), caret \(caret), own mark \(dictationMarkedTextActive)\(changed)"
  }

  private static var secureInput: Bool {
    #if IMK_BRIDGE_TESTS
    return IMKTestEnvironment.secure
    #else
    return IsSecureEventInputEnabled()
    #endif
  }

  static func position(_ range: NSRange) -> String {
    range.location == NSNotFound || range.length == NSNotFound ? "none" : "\(range.location)+\(range.length)"
  }

  /// Before a dictation's first live text: what is selected, kept in memory for a cancel. Nothing
  /// is written; the live text goes where the field puts it (V2.1-PAL-30: TextEdit keeps the
  /// selection and puts it after, whatever range is named).
  private func noteDictationSelection(_ client: IMKTextInput) {
    let generation = updateGeneration
    let selection = clientCall("selectedRange") { client.selectedRange() }, mark = clientCall("markedRange") { client.markedRange() }
    guard generation == updateGeneration, self.client === client,
          selection.location != NSNotFound, selection.length > 0, selection.length != NSNotFound,
          mark.location == NSNotFound || mark.length == 0 else { return }
    var text = clientCall("attributedSubstring") { client.attributedSubstring(from: selection) }?.string
    guard generation == updateGeneration, self.client === client else { return }
    if text?.utf16.count != selection.length { text = nil }
    dictationSelection = (selection.location, selection.length, text)
  }

  /// Whether a cancelled dictation left the selected text gone or unverified; asked once.
  func takeDictationSelectionLeft() -> Bool {
    defer { dictationSelectionLeft = false }
    return dictationSelectionLeft
  }

  @discardableResult
  func clearDictationMarkedText() -> Bool {
    guard dictationMarkedTextActive else { return true }
    updateGeneration &+= 1
    let gen = updateGeneration
    let targetClient = client
    let selection = dictationSelection, shown = preedit.utf16.count
    if let webDraft {
      let mark = clientCall("markedRange") { targetClient?.markedRange() }
      guard gen == updateGeneration, self.client === targetClient else { return false }
      if webDraft.location == NSNotFound || mark != webDraft {
        dictationMarkedTextActive = false
        resetPreedit()
        return true
      }
    }
    // Esc after live text over a selection: where the live text replaced it, put the selected
    // text back in place of our mark, only where the mark is still exactly ours and never under
    // secure input. Where the live text went beside a selection the field kept (TextEdit), only
    // our mark goes. Either is checked by reading back.
    if let selection, let targetClient {
      let mark = clientCall("markedRange") { targetClient.markedRange() }
      guard gen == updateGeneration, self.client === targetClient else { return false }
      let replaced = mark == NSRange(location: selection.start, length: shown)
      let beside = mark == NSRange(location: selection.start + selection.length, length: shown)
      if replaced || beside {
        dictationSelection = nil
        dictationMarkedTextActive = false
        resetPreedit()
        let back = NSRange(location: selection.start, length: selection.length)
        if replaced, let text = selection.text, !Self.secureInput {
          clientCall("insertText") { targetClient.insertText(text, replacementRange: mark) }
        } else {
          clientCall("setMarkedText") { targetClient.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty) }
        }
        guard gen == updateGeneration, self.client === targetClient else { return false }
        let read = clientCall("attributedSubstring") { targetClient.attributedSubstring(from: back) }?.string
        let markAfter = clientCall("markedRange") { targetClient.markedRange() }
        guard gen == updateGeneration, self.client === targetClient else { return false }
        let verified = selection.text != nil && read == selection.text && (markAfter.location == NSNotFound || markAfter.length == 0)
        if !verified { dictationSelectionLeft = true }
        DeveloperLog.log("dictation", "live text \(shown) at \(mark.location) \(replaced ? "over" : "beside") a selection of \(back.length) at \(back.location): "
          + (verified ? (replaced ? "selected text put back" : "mark removed, selection intact")
             : selection.text == nil ? "selected text unreadable" : read == nil ? "read refused" : "read back differs")
          + ", mark \(Self.position(markAfter))")
        return true
      }
      DeveloperLog.log("dictation", "selected text not put back: mark \(Self.position(mark)), expected \(selection.start)+\(shown) or \(selection.start + selection.length)+\(shown)")
    }
    dictationMarkedTextActive = false
    resetPreedit()
    clientCall("setMarkedText") { targetClient?.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty) }
    return gen == updateGeneration && client === targetClient
  }

  /// V2.1-PAL-53: what a write at deactivation is checked against, read from the client macOS is taking
  /// back: the caret and the spans around it, as the ordinary path reads them. Nil, and nothing is
  /// written, when the caret can't be read or something else holds marked text there.
  func deactivationAnchor(for text: String) -> DictationWrite.Anchor? {
    guard let client, !text.isEmpty, !hasActiveComposition else { return nil }
    let generation = updateGeneration, size = text.utf16.count
    func current() -> Bool { self.client === client && updateGeneration == generation }
    let mark = clientCall("markedRange") { client.markedRange() }
    guard current(), mark.location == NSNotFound || mark.length == 0 else { return nil }
    let caret = clientCall("selectedRange") { client.selectedRange() }
    guard current(), caret.location != NSNotFound, caret.location >= 0, caret.length >= 0, caret.length != NSNotFound,
          caret.location < NSNotFound - max(caret.length, size) else { return nil }
    let following = dictationText(in: NSRange(location: caret.location, length: size))
    guard current() else { return nil }
    let preceding = caret.location >= size ? dictationText(in: NSRange(location: caret.location - size, length: size)) : nil
    guard current() else { return nil }
    return .selection(start: caret.location, following: following, preceding: preceding)
  }

  /// V2.1-PAL-53: the final text written into the client deactivateServer still holds, as commitComposition
  /// does, and the ordinary path's receipt taken on that same client.
  func writeAtDeactivation(_ text: String, anchor: DictationWrite.Anchor, policy: DictationHostPolicy) -> DictationWrite.Receipt {
    guard let client, !text.isEmpty else { return .interrupted }
    dictationSelection = nil
    dictationMarkedTextActive = false
    updateGeneration &+= 1
    clientCall("insertText") { client.insertText(text, replacementRange: .empty) }
    return anchor.receipt(by: self, text: text, policy: policy) { self.client === client }
  }

  func insertDictationText(
    _ text: String,
    policy: DictationHostPolicy,
    beginWrite: (DictationWrite.Phase) -> Bool,
    allowed: () -> Bool
  ) -> DictationWrite {
    guard let client, !text.isEmpty else { return .notEditable }
    let generation = updateGeneration
    // Every IMK query may deliver nested events, even on the same proxy.
    func current() -> Bool {
      allowed() && self.client === client && updateGeneration == generation
    }
    let wasMarked = dictationMarkedTextActive
    let mark = wasMarked || policy == .webKit ? clientCall("markedRange") { client.markedRange() } : NSRange.empty
    guard current() else { return .interrupted }
    if policy == .webKit, webDraft != nil, !ownsWebMark(mark) {
      abandonWebDraft()
      return .interrupted
    }
    let hasMark = mark.location != NSNotFound && mark.length > 0 && mark.length != NSNotFound
    if policy == .webKit, mark.location != NSNotFound, mark.length != 0 {
      // A direct commit must never replace another input method's composition.
      guard wasMarked, hasMark else { return .notEditable }
    }
    let range: NSRange
    if hasMark {
      range = mark
    } else {
      range = clientCall("selectedRange") { client.selectedRange() }
      guard current() else { return .interrupted }
    }
    // WebKit requires a readable target span for the receipt. A rectangle
    // alone cannot tell us where the submitted text should appear.
    if policy == .webKit {
      guard range.location >= 0, range.length >= 0,
            range.location < NSNotFound - max(range.length, text.utf16.count) else { return .notEditable }
    }
    let anchor: DictationWrite.Anchor
    if range.location != NSNotFound && range.location >= 0 {
      // The receipt compares these spans after the write (V2.1-PAL-48, V2.1-PAL-49); read once per
      // dictation, never per key.
      let size = text.utf16.count
      let following = range.location < NSNotFound - size
        ? dictationText(in: NSRange(location: range.location, length: size)) : nil
      guard current() else { return .interrupted }
      let preceding = range.location >= size && range.location < NSNotFound - size
        ? dictationText(in: NSRange(location: range.location - size, length: size)) : nil
      guard current() else { return .interrupted }
      anchor = .selection(start: range.location, following: following, preceding: preceding)
    } else {
      var rect = NSRect.zero
      _ = clientCall("attributes") { client.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect) }
      guard current() else { return .interrupted }
      guard rect.validCaretGeometry, rect.width > 0 || rect.height > 0 else { return .notEditable }
      anchor = .document(length: clientCall("length") { client.length() })
      guard current() else { return .interrupted }
    }
    let forceMarkedText = !wasMarked && !text.isEmpty
      && session != 0 && rimeAPI.find_session(session)
      && rimeAPI.get_option(session, "force_marked_text_for_direct_commit")
    if forceMarkedText {
      guard beginWrite(.mark) else { return .interrupted }
      let markedText = NSMutableAttributedString(string: text)
      clientCall("setMarkedText") { client.setMarkedText(
        markedText,
        selectionRange: NSRange(location: markedText.length, length: 0),
        replacementRange: .empty
      ) }
    }
    guard (!forceMarkedText || current()), beginWrite(.insert) else {
      if forceMarkedText && self.client === client && updateGeneration == generation {
        clientCall("setMarkedText") { client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty) }
      }
      return .interrupted
    }
    // The final text replaces our mark; nothing to put back (V2.1-PAL-28).
    dictationSelection = nil
    dictationMarkedTextActive = false
    resetPreedit()
    updateGeneration &+= 1
    let gen = updateGeneration
    clientCall("insertText") { client.insertText(text, replacementRange: .empty) }
    let intact = gen == updateGeneration && self.client === client
    if case .selection(let start, _, _) = anchor {
      TextBeforeCursor.shared?.inserted(self, text: text, intact: intact, as: .dictated(start: start))
    } else {
      TextBeforeCursor.shared?.inserted(self, text: text, intact: intact, as: .dictated(start: nil))
    }
    if intact {
      hidePalettes()
    }
    if let recorder = TypingRecorder.shared, case .selection(let start, _, _) = anchor {
      recorder.dictated(self, text: text, start: start)
    } else {
      TypingRecorder.shared?.dictated(self, text: text, start: nil)
    }
    return .sent(anchor)
  }

}

extension LiveTextKey {
  private static let navigationKeys: Set<Int> = [
    kVK_Tab, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown,
  ]
  private static let functionKeys: Set<Int> = [
    kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
    kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    kVK_Function, kVK_Help, kVK_VolumeUp, kVK_VolumeDown, kVK_Mute,
    179,  // 🌐 on recent Apple keyboards
  ]

  init(_ event: NSEvent) {
    let code = Int(event.keyCode)
    if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
      self = .command
    } else if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
      self = .return
    } else if Self.navigationKeys.contains(code) {
      self = .navigation
    } else if code == kVK_Escape {
      self = .escape
    } else if code == kVK_Delete || code == kVK_ForwardDelete {
      self = .edit
    } else if Self.functionKeys.contains(code) {
      self = .function
    } else {
      // A key without a character, or only AppKit's private function-key characters, types nothing.
      let scalars = (event.charactersIgnoringModifiers ?? "").unicodeScalars
      self = scalars.allSatisfy({ (0xF700...0xF8FF).contains($0.value) }) ? .function : .type
    }
  }
}
