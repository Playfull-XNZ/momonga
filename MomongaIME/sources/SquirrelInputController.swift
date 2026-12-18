//
//  SquirrelInputController.swift
//  Squirrel
//
//  Created by Leo Liu on 5/7/24.
//

import InputMethodKit

final class SquirrelInputController: IMKInputController {
  private static let keyRollOver = 50
  private static var unknownAppCnt: UInt = 0

  private weak var client: IMKTextInput?
  private let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  private var preedit: String = ""
  private var dictationMarkedTextActive = false
  private var selRange: NSRange = .empty
  private var caretPos: Int = 0
  private var lastModifiers: NSEvent.ModifierFlags = .init()
  private var session: RimeSessionId = 0
  private var schemaId: String = ""
  private var inlinePreedit = false
  private var inlineCandidate = false
  private var chordKeyCodes: [UInt32] = .init(repeating: 0, count: SquirrelInputController.keyRollOver)
  private var chordModifiers: [UInt32] = .init(repeating: 0, count: SquirrelInputController.keyRollOver)
  private var chordKeyCount: Int = 0
  private var chordTimer: Timer?
  private var chordDuration: TimeInterval = 0
  private var currentApp: String = ""

  // Dynamic Apple-style capsule & expandable grid state
  private var gridItems: [CapsuleCandidateItem] = []
  private var gridRows: [CapsuleRowLayout] = []
  private var gridExpanded = false
  private var gridActiveRow = 0
  private var gridActiveCol = 0
  private var gridScrollTopRow = 0
  private var gridExhausted = false
  private var gridCompositionKey = ""
  private var rimeFetchedCount = 0
  private var lastRimePageNo = 0
  private var observerTokens: [NSObjectProtocol] = []
  private var isDeactivating = false

  // swiftlint:disable:next cyclomatic_complexity
  override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
    guard let event = event else { return false }
    let modifiers = event.modifierFlags
    let changes = lastModifiers.symmetricDifference(modifiers)

    // Return true to consume the key event; return false to pass it to the client app.
    var handled = false

    if session == 0 || !rimeAPI.find_session(session) {
      createSession()
      if session == 0 {
        return false
      }
    }

    self.client ?= sender as? IMKTextInput
    if let app = client?.bundleIdentifier(), currentApp != app {
      currentApp = app
      updateAppOptions()
    }

    switch event.type {
    case .flagsChanged:
      if dictationMarkedTextActive {
        lastModifiers = modifiers
        break
      }
      if lastModifiers == modifiers {
        handled = true
        break
      }
      var rimeModifiers: UInt32 = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
      // Some remote desktop tools send flagsChanged with keyCode 0; infer the real modifier key when needed.
      var keyCode = event.keyCode
      if !SquirrelKeycode.modifierKeycodes.contains(keyCode) {
        guard let inferred = SquirrelKeycode.inferModifierKeycode(from: changes) else {
          lastModifiers = modifiers
          rimeUpdate()
          handled = true
          break
        }
        keyCode = inferred
      }
      let rimeKeycode: UInt32 = SquirrelKeycode.osxKeycodeToRime(keycode: keyCode, keychar: nil, shift: false, caps: false)

      if changes.contains(.capsLock) {
        // Rime expects XK_Caps_Lock before the lock mask changes; NSFlagsChanged has already applied it.
        rimeModifiers ^= kLockMask.rawValue
        _ = processKey(rimeKeycode, modifiers: rimeModifiers)
      }

      // Process releases first because some modifier releases arrive with the next keydown.
      var buffer = [(keycode: UInt32, modifier: UInt32)]()
      for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] where changes.contains(flag) {
        if modifiers.contains(flag) {
          buffer.append((keycode: rimeKeycode, modifier: rimeModifiers))
        } else {
          buffer.insert((keycode: rimeKeycode, modifier: rimeModifiers | kReleaseMask.rawValue), at: 0)
        }
      }
      for (keycode, modifier) in buffer {
        _ = processKey(keycode, modifiers: modifier)
      }

      lastModifiers = modifiers
      rimeUpdate()

    case .keyDown:
      // Let client apps handle Command shortcuts.
      if modifiers.contains(.command) {
        break
      }
      if dictationMarkedTextActive {
        clearDictationMarkedText()
        NSApp.squirrelAppDelegate.dictationBridge?.controllerDidLoseFocus(self)
      }

      let keyCode = event.keyCode
      var keyChars = event.charactersIgnoringModifiers
      let capitalModifiers = modifiers.isSubset(of: [.shift, .capsLock])
      if let code = keyChars?.first,
         (capitalModifiers && !code.isLetter) || (!capitalModifiers && !code.isASCII) {
        keyChars = event.characters
      }
      if let char = keyChars?.first {
        let rimeKeycode = SquirrelKeycode.osxKeycodeToRime(keycode: keyCode, keychar: char,
                                                           shift: modifiers.contains(.shift),
                                                           caps: modifiers.contains(.capsLock))
        if rimeKeycode != 0 {
          if handleDynamicCapsuleKey(rimeKeycode: rimeKeycode, modifiers: modifiers) {
            handled = true
          } else {
            let rimeModifiers = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
            handled = processKey(rimeKeycode, modifiers: rimeModifiers)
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
      gridExpanded = true
      fetchDynamicCandidates(upTo: 80)
      rebuildDynamicRows(theme: theme)
      ensureExpandedCandidates(theme: theme)
      gridActiveRow = gridRows.count > 1 ? 1 : 0
      gridActiveCol = 0
      gridScrollTopRow = 0
    }
    refreshDynamicPanel(animated: true)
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
    refreshDynamicPanel(animated: true)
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
    return Int(NSEvent.EventTypeMask.Element(arrayLiteral: .keyDown, .flagsChanged).rawValue)
  }

  override func activateServer(_ sender: Any!) {
    let nextClient = sender as? IMKTextInput
    let clientChanged = (nextClient != nil && self.client !== nextClient)
    self.client ?= nextClient
    if clientChanged {
      resetDynamicGrid()
      if session != 0 && rimeAPI.find_session(session) {
        rimeAPI.clear_composition(session)
      }
    }
    if session == 0 || !rimeAPI.find_session(session) {
      createSession()
    } else if let app = client?.bundleIdentifier(), currentApp != app {
      currentApp = app
      updateAppOptions()
    }
    var keyboardLayout = NSApp.squirrelAppDelegate.config?.getString("keyboard_layout") ?? ""
    if keyboardLayout == "last" || keyboardLayout == "" {
      keyboardLayout = ""
    } else if keyboardLayout == "default" {
      keyboardLayout = "com.apple.keylayout.ABC"
    } else if !keyboardLayout.hasPrefix("com.apple.keylayout.") {
      keyboardLayout = "com.apple.keylayout.\(keyboardLayout)"
    }
    if keyboardLayout != "" {
      client?.overrideKeyboard(withKeyboardNamed: keyboardLayout)
    }
    // Activation delivers no flagsChanged event, and NSEvent.modifierFlags
    // only reflects this process's own event stream, so lastModifiers may
    // disagree with the actual Caps Lock state by now. Seed it from the
    // session-wide hardware state; otherwise the next Caps Lock press can
    // compare equal to the stale lastModifiers and be dropped by the
    // early-return in handle().
    if CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift) {
      lastModifiers.insert(.capsLock)
    } else {
      lastModifiers.remove(.capsLock)
    }
    preedit = ""
    dictationMarkedTextActive = false
    if session != 0 && rimeAPI.find_session(session) {
      let state = rimeAPI.get_option(session, "ascii_mode")
      let label = rimeAPI.get_state_label_abbreviated(session, "ascii_mode", state, true).asString
      NSApp.squirrelAppDelegate.updateStatusIcon(asciiMode: state, schemaLabel: label)
    }
    NSApp.squirrelAppDelegate.dictationBridge?.controllerDidActivate(self, client: self.client)
  }

  override init!(server: IMKServer!, delegate: Any!, client: Any!) {
    self.client = client as? IMKTextInput
    super.init(server: server, delegate: delegate, client: client)
    createSession()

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
    guard !isDeactivating else { return }
    isDeactivating = true
    defer { isDeactivating = false }
    clearChord()
    NSApp.squirrelAppDelegate.dictationBridge?.controllerDidDeactivate(self)
    if NSApp.squirrelAppDelegate.panel?.inputController === self {
      NSApp.squirrelAppDelegate.panel?.inputController = nil
    }
    hidePalettes()
    commitComposition(sender)
    client = nil
  }

  override func hidePalettes() {
    resetDynamicGrid()
    NSApp.squirrelAppDelegate.panel?.hide()
    super.hidePalettes()
  }

  override func commitComposition(_ sender: Any!) {
    self.client ?= sender as? IMKTextInput
    resetDynamicGrid()
    if dictationMarkedTextActive {
      clearDictationMarkedText()
    }
    if session != 0 {
      if let input = rimeAPI.get_input(session) {
        commit(string: String(cString: input))
        rimeAPI.clear_composition(session)
      }
    }
  }

  override func menu() -> NSMenu! {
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
      keyEquivalent: ","
    )
    studio.target = self

    let deploy = NSMenuItem(
      title: app.menuLocalized("Deploy", en: "Deploy", zhHans: "重新部署", appLanguage: lang),
      action: #selector(deploy),
      keyEquivalent: "`"
    )
    deploy.target = self
    deploy.keyEquivalentModifierMask = [.control, .option]

    let sync = NSMenuItem(
      title: app.menuLocalized("Sync user data", en: "Sync User Data", zhHans: "立即同步", appLanguage: lang),
      action: #selector(syncUserData),
      keyEquivalent: ""
    )
    sync.target = self

    let configFolder = NSMenuItem(
      title: app.menuLocalized("menu_open_config_folder", en: "Open Config Folder", zhHans: "打开配置文件夹", appLanguage: lang),
      action: #selector(openRimeFolder),
      keyEquivalent: ""
    )
    configFolder.target = self

    let menu = NSMenu()
    menu.addItem(studio)
    menu.addItem(.separator())
    menu.addItem(dictation)
    menu.addItem(history)
    menu.addItem(dictionary)
    menu.addItem(.separator())
    menu.addItem(deploy)
    menu.addItem(sync)
    menu.addItem(configFolder)

    return menu
  }

  @objc func toggleDictation() {
    NSApp.squirrelAppDelegate.toggleCompanionDictation()
  }

  @objc func openDictationHistory() {
    NSApp.squirrelAppDelegate.openCompanion(page: "home")
  }

  @objc func openPersonalDictionary() {
    NSApp.squirrelAppDelegate.openCompanion(page: "dictionary")
  }

  @objc func openCompanion() {
    NSApp.squirrelAppDelegate.openCompanion(page: nil)
  }

  @objc func deploy() {
    NSApp.squirrelAppDelegate.deploy()
  }

  @objc func syncUserData() {
    NSApp.squirrelAppDelegate.syncUserData()
  }

  @objc func openLogFolder() {
    NSApp.squirrelAppDelegate.openLogFolder()
  }

  @objc func openRimeFolder() {
    NSApp.squirrelAppDelegate.openRimeFolder()
  }

  @objc func checkForUpdates() {
    NSApp.squirrelAppDelegate.checkForUpdates()
  }

  @objc func openWiki() {
    NSApp.squirrelAppDelegate.openWiki()
  }

  private(set) var specialCommentIndices: [ReservedPropertyKey: Set<Int>] = [:]

  func handleReservedProperty(key rawKey: String, value rawValue: String, for sessionId: RimeSessionId) throws(ReservedPropertyError) {
    guard session == sessionId, session != 0, rimeAPI.find_session(session) else { return }
    guard let key = ReservedPropertyKey(rawValue: rawKey) else { throw .unknownInput(rawKey) }
    let parsed = try ReservedPropertyValue.parse(rawValue)
    switch key {
    case .commentHighlight:
      specialCommentIndices[.commentHighlight] = try parsed.indices()
    case .commentWarning:
      specialCommentIndices[.commentWarning] = try parsed.indices()
    case .refreshUI:
      rimeUpdate(clearReservedComments: false)
    }
  }

  deinit {
    for token in observerTokens {
      NotificationCenter.default.removeObserver(token)
    }
    observerTokens.removeAll()
    destroySession()
  }
}

private extension SquirrelInputController {

  func onChordTimer(_: Timer) {
    var processedKeys = false
    if chordKeyCount > 0 && session != 0 {
      // Chord typing releases are synthesized after the configured timeout.
      for i in 0..<chordKeyCount {
        let handled = rimeAPI.process_key(session, Int32(chordKeyCodes[i]), Int32(chordModifiers[i] | kReleaseMask.rawValue))
        if handled {
          processedKeys = true
        }
      }
    }
    clearChord()
    if processedKeys {
      rimeUpdate()
    }
  }

  func updateChord(keycode: UInt32, modifiers: UInt32) {
    for i in 0..<chordKeyCount where chordKeyCodes[i] == keycode {
      return
    }
    if chordKeyCount >= Self.keyRollOver {
      return
    }
    chordKeyCodes[chordKeyCount] = keycode
    chordModifiers[chordKeyCount] = modifiers
    chordKeyCount += 1
    if let timer = chordTimer, timer.isValid {
      timer.invalidate()
    }
    chordDuration = 0.1
    if let duration = NSApp.squirrelAppDelegate.config?.getDouble("chord_duration"), duration > 0 {
      chordDuration = duration
    }
    chordTimer = Timer.scheduledTimer(withTimeInterval: chordDuration, repeats: false) { [weak self] timer in
      self?.onChordTimer(timer)
    }
  }

  func clearChord() {
    chordKeyCount = 0
    if let timer = chordTimer {
      if timer.isValid {
        timer.invalidate()
      }
      chordTimer = nil
    }
  }

  func createSession() {
    let app = client?.bundleIdentifier() ?? {
      SquirrelInputController.unknownAppCnt &+= 1
      return "UnknownApp\(SquirrelInputController.unknownAppCnt)"
    }()
    print("createSession: \(app)")
    currentApp = app
    session = rimeAPI.create_session()
    schemaId = ""

    if session != 0 {
      updateAppOptions()
    }
  }

  func updateAppOptions() {
    if currentApp == "" {
      return
    }
    if let appOptions = NSApp.squirrelAppDelegate.config?.getAppOptions(currentApp) {
      for (key, value) in appOptions {
        print("set app option: \(key) = \(value)")
        rimeAPI.set_option(session, key, value)
      }
    }
    if let reportBundleID = NSApp.squirrelAppDelegate.config?.getBool("unsafe/report_bundleid"), reportBundleID {
      currentApp.withCString { name in
        rimeAPI.set_property(session, "client_app", name)
      }
    }
  }

  func destroySession() {
    if session != 0 {
      _ = rimeAPI.destroy_session(session)
      session = 0
    }
    clearChord()
  }

  func processKey(_ rimeKeycode: UInt32, modifiers rimeModifiers: UInt32) -> Bool {
    if let panel = NSApp.squirrelAppDelegate.panel {
      if panel.linear != rimeAPI.get_option(session, "_linear") {
        rimeAPI.set_option(session, "_linear", panel.linear)
      }
      if panel.vertical != rimeAPI.get_option(session, "_vertical") {
        rimeAPI.set_option(session, "_vertical", panel.vertical)
      }
    }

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

  func rimeConsumeCommittedText() {
    var commitText = RimeCommit.rimeStructInit()
    if rimeAPI.get_commit(session, &commitText) {
      if let text = commitText.text {
        commit(string: String(cString: text))
      }
      _ = rimeAPI.free_commit(&commitText)
    }
  }

  // Preserve reserved comment marks when librime requests a UI-only refresh.
  func rimeUpdate(clearReservedComments: Bool = true) {
    if dictationMarkedTextActive {
      let rawInput = session != 0 ? rimeAPI.get_input(session).map { String(cString: $0) } ?? "" : ""
      if rawInput.isEmpty {
        hidePalettes()
        return
      }
      dictationMarkedTextActive = false
    }
    if clearReservedComments {
      specialCommentIndices = [:]
    }
    rimeConsumeCommittedText()

    var status = RimeStatus_stdbool.rimeStructInit()
    if rimeAPI.get_status(session, &status) {
      // swiftlint:disable:next identifier_name
      if let schema_id = status.schema_id, schemaId == "" || schemaId != String(cString: schema_id) {
        schemaId = String(cString: schema_id)
        NSApp.squirrelAppDelegate.loadSettings(for: schemaId)
        if let panel = NSApp.squirrelAppDelegate.panel {
          inlinePreedit = (panel.inlinePreedit && !rimeAPI.get_option(session, "no_inline")) || rimeAPI.get_option(session, "inline")
          inlineCandidate = panel.inlineCandidate && !rimeAPI.get_option(session, "no_inline")
          rimeAPI.set_option(session, "soft_cursor", !inlinePreedit)
        }
      }
      _ = rimeAPI.free_status(&status)
    }

    var ctx = RimeContext_stdbool.rimeStructInit()
    if rimeAPI.get_context(session, &ctx) {
      let preedit = ctx.composition.preedit.map({ String(cString: $0) }) ?? ""

      func safeUTF8Index(in text: String, offset: Int32) -> String.Index {
        let clamped = max(0, Int(offset))
        let utf8Idx = text.utf8.index(text.utf8.startIndex, offsetBy: clamped, limitedBy: text.utf8.endIndex) ?? text.utf8.endIndex
        return String.Index(utf8Idx, within: text) ?? text.startIndex
      }
      let start = safeUTF8Index(in: preedit, offset: ctx.composition.sel_start)
      let rawEnd = safeUTF8Index(in: preedit, offset: ctx.composition.sel_end)
      let end = max(start, rawEnd)
      let caretPos = safeUTF8Index(in: preedit, offset: ctx.composition.cursor_pos)

      if inlineCandidate {
        var candidatePreview = ctx.commit_text_preview.map { String(cString: $0) } ?? ""
        let endOfCandidatePreview = candidatePreview.endIndex
        if inlinePreedit {
          if caretPos >= end && caretPos < preedit.endIndex {
            candidatePreview += preedit[caretPos...]
          }
        }
        let startUTF16 = min(start.utf16Offset(in: preedit), candidatePreview.utf16.count)
        let previewCaretUTF16 = caretPos <= start
          ? min(caretPos.utf16Offset(in: preedit), candidatePreview.utf16.count)
          : endOfCandidatePreview.utf16Offset(in: candidatePreview)
        show(preedit: candidatePreview,
             selRange: NSRange(location: startUTF16, length: max(0, candidatePreview.utf16.count - startUTF16)),
             caretPos: previewCaretUTF16)
      } else {
        if inlinePreedit {
          show(preedit: preedit, selRange: NSRange(location: start.utf16Offset(in: preedit), length: preedit.utf16.distance(from: start, to: end)), caretPos: caretPos.utf16Offset(in: preedit))
        } else {
          // Use a full-width space placeholder to prevent iTerm2 from echoing raw preedit;
          // half-width placeholders make the Chinese composition baseline unstable.
          show(preedit: preedit.isEmpty ? "" : "　", selRange: NSRange(location: 0, length: 0), caretPos: 0)
        }
      }

      let numCandidates = max(0, Int(ctx.menu.num_candidates))
      var candidates = [String]()
      var comments = [String]()
      if let candidatesPtr = ctx.menu.candidates, numCandidates > 0 {
        for i in 0..<numCandidates {
          let candidate = candidatesPtr[i]
          candidates.append(candidate.text.map { String(cString: $0) } ?? "")
          comments.append(candidate.comment.map { String(cString: $0) } ?? "")
        }
      }
      var labels = [String]()
      // swiftlint:disable identifier_name
      if let select_keys = ctx.menu.select_keys {
        labels = String(cString: select_keys).map { String($0) }
      } else if let select_labels = ctx.select_labels {
        let pageSize = max(0, Int(ctx.menu.page_size))
        for i in 0..<pageSize {
          labels.append(select_labels[i].map { String(cString: $0) } ?? "")
        }
      }
      // swiftlint:enable identifier_name
      let page = Int(ctx.menu.page_no)
      let lastPage = ctx.menu.is_last_page

      let selRange = NSRange(location: start.utf16Offset(in: preedit), length: preedit.utf16.distance(from: start, to: end))
      if let panel = NSApp.squirrelAppDelegate.panel,
         panel.usesDynamicCapsule && inlinePreedit && !candidates.isEmpty {
        let rawInput = rimeAPI.get_input(session).map { String(cString: $0) } ?? ""
        let firstCand = (page == 0) ? (candidates.first ?? "") : ""
        let compKey = "\(rawInput)\u{0}\(ctx.composition.cursor_pos)\u{0}\(ctx.composition.sel_start)\u{0}\(ctx.composition.sel_end)\u{0}\(preedit)\u{0}\(schemaId)\u{0}\(firstCand)"
        let sameComposition = (page != 0 && gridCompositionKey.hasPrefix("\(rawInput)\u{0}\(ctx.composition.cursor_pos)\u{0}\(ctx.composition.sel_start)\u{0}\(ctx.composition.sel_end)\u{0}\(preedit)\u{0}\(schemaId)\u{0}"))
          || (compKey == gridCompositionKey)
        if !sameComposition {
          resetDynamicGrid()
          gridCompositionKey = compKey
          lastRimePageNo = page
          fetchDynamicCandidates(upTo: 36)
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
          refreshDynamicPanel(animated: false)
        }
      } else {
        resetDynamicGrid()
        showPanel(preedit: inlinePreedit ? "" : preedit, selRange: selRange, caretPos: caretPos.utf16Offset(in: preedit),
                  candidates: candidates, comments: comments, labels: labels, highlighted: Int(ctx.menu.highlighted_candidate_index),
                  page: page, lastPage: lastPage)
      }
      _ = rimeAPI.free_context(&ctx)
    } else {
      hidePalettes()
    }
  }

  func commit(string: String) {
    guard let client = client else { return }

    let forceMarkedText =
      session != 0 &&
      rimeAPI.get_option(session, "force_marked_text_for_direct_commit")

    // Direct commits such as full-width punctuation do not necessarily have an
    // active marked-text phase. Some NSTextInputClient implementations require
    // one before accepting insertText.
    if forceMarkedText && preedit.isEmpty && !string.isEmpty {
      let markedText = NSMutableAttributedString(string: string)
      client.setMarkedText(
        markedText,
        selectionRange: NSRange(location: markedText.length, length: 0),
        replacementRange: .empty
      )
    }

    client.insertText(string, replacementRange: .empty)
    preedit = ""
    hidePalettes()
  }

  func show(preedit: String, selRange: NSRange, caretPos: Int) {
    guard let client = client else { return }
    if self.preedit == preedit && self.caretPos == caretPos && self.selRange == selRange {
      return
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
    client.setMarkedText(attrString, selectionRange: NSRange(location: safeCaret, length: 0), replacementRange: .empty)
  }

  private var hasMoreDynamicCandidates: Bool {
    guard let firstRow = gridRows.first else { return false }
    return !gridExhausted || gridItems.count > firstRow.items.count
  }

  private func resetDynamicGrid() {
    gridItems.removeAll()
    gridRows.removeAll()
    gridExpanded = false
    gridActiveRow = 0
    gridActiveCol = 0
    gridScrollTopRow = 0
    gridExhausted = false
    gridCompositionKey = ""
    rimeFetchedCount = 0
    lastRimePageNo = 0
  }

  private func fetchDynamicCandidates(upTo targetCount: Int) {
    guard session != 0 && !gridExhausted else { return }
    let cappedTarget = min(targetCount, 420)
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
      let comment = iter.candidate.comment.map { String(cString: $0) } ?? ""
      rimeFetchedCount += 1
      if !existingTexts.contains(text) {
        existingTexts.insert(text)
        gridItems.append(CapsuleCandidateItem(globalIndex: Int(iter.index), text: text, comment: comment))
      }
    }
    if rimeFetchedCount < cappedTarget {
      gridExhausted = true
    }
  }

  private func rebuildDynamicRows(theme: SquirrelTheme) {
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

  private func ensureExpandedCandidates(theme: SquirrelTheme) {
    let visRows = max(2, theme.capsuleExpandRows)
    while !gridExhausted && gridItems.count < 420 && gridRows.count <= gridScrollTopRow + visRows + 3 {
      let prevFetched = rimeFetchedCount
      fetchDynamicCandidates(upTo: prevFetched + 72)
      rebuildDynamicRows(theme: theme)
      if rimeFetchedCount == prevFetched { break }
    }
  }

  private func refreshDynamicPanel(animated: Bool = false) {
    guard let client = client, let panel = NSApp.squirrelAppDelegate.panel else { return }
    let (startPos, endPos) = resolveCaretPositions(for: client)
    panel.position = startPos
    panel.endPosition = endPos
    panel.clientBundleID = client.bundleIdentifier() ?? ""
    panel.inputController = self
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

  private func stepGridRowDown(theme: SquirrelTheme, resetCol: Bool) {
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
    refreshDynamicPanel(animated: true)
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
      refreshDynamicPanel(animated: true)
    } else {
      toggleCapsuleExpand()
    }
  }

  // swiftlint:disable:next cyclomatic_complexity
  private func handleDynamicCapsuleKey(rimeKeycode: UInt32, modifiers: NSEvent.ModifierFlags) -> Bool {
    guard session != 0,
          !gridRows.isEmpty,
          let panel = NSApp.squirrelAppDelegate.panel,
          panel.usesDynamicCapsule,
          !rimeAPI.get_option(session, "ascii_mode") else {
      return false
    }
    // Control+Shift+Delete/Backspace deletes the active capsule candidate from userdb.
    if modifiers.contains(.control) && modifiers.contains(.shift)
        && (rimeKeycode == UInt32(XK_BackSpace) || rimeKeycode == UInt32(XK_Delete)) {
      if gridActiveRow < gridRows.count && gridActiveCol < gridRows[gridActiveRow].items.count {
        let idx = gridRows[gridActiveRow].items[gridActiveCol].globalIndex
        if rimeAPI.delete_candidate(session, idx) {
          resetDynamicGrid()
          rimeUpdate()
          return true
        }
      }
      return false
    }
    if !modifiers.isDisjoint(with: [.command, .control, .option]) {
      return false
    }
    let hasShift = modifiers.contains(.shift)
    let theme = panel.activeTheme
    let visRows = max(2, theme.capsuleExpandRows)

    // '=' or '+' (Shift+=) expands into Apple-style grid, then steps down ONE row per press.
    if rimeKeycode == UInt32(XK_equal) || rimeKeycode == UInt32(XK_plus) {
      stepGridRowDown(theme: theme, resetCol: true)
      return true
    }

    if hasShift {
      return false
    }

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
        refreshDynamicPanel(animated: true)
      }
      return true

    case XK_minus:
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
        refreshDynamicPanel(animated: true)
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
        refreshDynamicPanel(animated: true)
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
          refreshDynamicPanel(animated: true)
        }
      }
      return true

    case XK_Left:
      if gridActiveCol > 0 {
        gridActiveCol -= 1
        refreshDynamicPanel(animated: true)
        return true
      }
      if gridExpanded && gridActiveRow > 0 {
        gridActiveRow -= 1
        gridActiveCol = max(0, gridRows[gridActiveRow].items.count - 1)
        if gridActiveRow < gridScrollTopRow {
          gridScrollTopRow = gridActiveRow
        }
        refreshDynamicPanel(animated: true)
        return true
      }
      return false

    case XK_1...XK_9:
      guard gridRows.indices.contains(gridActiveRow) else { return false }
      let col = Int(rimeKeycode - UInt32(XK_1))
      if col < gridRows[gridActiveRow].items.count {
        _ = selectGlobalCandidate(gridRows[gridActiveRow].items[col].globalIndex)
      }
      return true

    case XK_space:
      if gridActiveRow < gridRows.count && gridActiveCol < gridRows[gridActiveRow].items.count {
        _ = selectGlobalCandidate(gridRows[gridActiveRow].items[gridActiveCol].globalIndex)
        return true
      }
      return false

    case XK_Escape:
      if gridExpanded {
        toggleCapsuleExpand()
        return true
      }
      return false

    default:
      return false
    }
  }

  private func resolveCaretPositions(for client: IMKTextInput) -> (start: NSRect, end: NSRect) {
    var startRect = NSRect.zero
    let startAttrs = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &startRect)
    let inlineText = self.preedit
    let utf16Count = inlineText.utf16.count
    guard utf16Count > 0 else {
      return (startRect, startRect)
    }

    var directEndRect = NSRect.zero
    _ = client.attributes(forCharacterIndex: utf16Count, lineHeightRectangle: &directEndRect)

    // Fast path: skip the 3rd IMK XPC query when directEndRect is already validly past startRect on the same line.
    if directEndRect.height > 0 && startRect.height > 0 &&
       directEndRect.maxX > startRect.minX + 1 &&
       abs(directEndRect.minY - startRect.minY) < max(directEndRect.height, startRect.height) {
      return (startRect, NSRect(x: directEndRect.maxX, y: directEndRect.minY, width: 0, height: directEndRect.height))
    }

    let lastChar = inlineText.last.map(String.init) ?? ""
    let lastIndex = max(0, utf16Count - lastChar.utf16.count)
    var lastRect = NSRect.zero
    let lastAttrs: [AnyHashable: Any]?
    if lastIndex == 0 {
      lastRect = startRect
      lastAttrs = startAttrs
    } else {
      lastAttrs = client.attributes(forCharacterIndex: lastIndex, lineHeightRectangle: &lastRect)
    }

    func resolveFont(from attrs: [AnyHashable: Any]?, lineHeight: CGFloat) -> NSFont {
      if let reported = attrs?[NSAttributedString.Key.font] as? NSFont,
         reported.pointSize <= lineHeight,
         lineHeight <= reported.pointSize * 1.6 {
        return reported
      }
      return NSFont.systemFont(ofSize: max(10, lineHeight / 1.25))
    }

    // Prefer directEndRect when the client genuinely reports the caret past the last character.
    if directEndRect.height > 0 {
      let refRect = lastRect.height > 0 ? lastRect : startRect
      if refRect.height == 0 ||
         (directEndRect.maxX > refRect.minX + 1 && abs(directEndRect.minY - refRect.minY) < max(directEndRect.height, refRect.height)) {
        return (startRect, NSRect(x: directEndRect.maxX, y: directEndRect.minY, width: 0, height: directEndRect.height))
      }
    }

    // If the client reports identical X for index 0 and lastIndex, measure the full inline string.
    if lastIndex > 0 && startRect.height > 0 && (lastRect.height == 0 || abs(lastRect.minX - startRect.minX) < 0.5) {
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
  func showPanel(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], comments: [String], labels: [String], highlighted: Int, page: Int, lastPage: Bool) {
    guard let client = client else { return }
    let (startPos, endPos) = resolveCaretPositions(for: client)
    if let panel = NSApp.squirrelAppDelegate.panel {
      panel.position = startPos
      panel.endPosition = endPos
      panel.clientBundleID = client.bundleIdentifier() ?? ""
      panel.inputController = self
      panel.update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
                   highlighted: highlighted, page: page, lastPage: lastPage, update: true)
    }
  }

  private func handleASCIIModeToggle(_ notification: Notification) {
    guard client != nil else { return }
    guard let enableASCII = notification.object as? Bool else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    rimeAPI.set_option(session, "ascii_mode", enableASCII)
    rimeUpdate()
  }

  private func reportASCIIMode(_: Notification) {
    guard client != nil else { return }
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

  var activeClientBundleID: String {
    client?.bundleIdentifier() ?? ""
  }

  func prepareForDictation() -> (hadPreedit: Bool, preeditBefore: String) {
    let rawInput = session != 0 ? rimeAPI.get_input(session).map { String(cString: $0) } ?? "" : ""
    let existing = !preedit.isEmpty ? preedit : rawInput
    guard !existing.isEmpty else {
      return (false, "")
    }
    // Commit any in-progress Rime composition cleanly (selecting current highlighted candidate if available),
    // otherwise clear marked text so no stale preedit interferes with dictated text.
    if session != 0 {
      _ = rimeAPI.commit_composition(session)
      rimeUpdate()
      if rimeAPI.get_input(session) != nil {
        rimeAPI.clear_composition(session)
      }
    }
    if !preedit.isEmpty {
      client?.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty)
      preedit = ""
    }
    resetDynamicGrid()
    hidePalettes()
    return (true, existing)
  }

  @discardableResult
  func updateDictationMarkedText(_ text: String, allowed: () -> Bool) -> Bool {
    guard let client = client else { return false }
    if text.isEmpty {
      if dictationMarkedTextActive {
        client.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty)
        dictationMarkedTextActive = false
        preedit = ""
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
    client.setMarkedText(
      attrString,
      selectionRange: NSRange(location: attrString.length, length: 0),
      replacementRange: .empty
    )
    dictationMarkedTextActive = true
    preedit = text
    hidePalettes()
    return true
  }

  func clearDictationMarkedText() {
    guard dictationMarkedTextActive else { return }
    client?.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty)
    dictationMarkedTextActive = false
    preedit = ""
  }

  func insertDictationText(_ text: String, allowed: () -> Bool) -> (inserted: Bool, clientBundleID: String, rangeBefore: NSRange, rangeAfter: NSRange) {
    guard let client = client else {
      return (false, "", .empty, .empty)
    }
    let bundleID = client.bundleIdentifier() ?? ""
    let before = client.selectedRange()
    // selectedRange() is a remote call and can run the IMK event loop again.
    guard allowed(), self.client === client else {
      return (false, bundleID, before, before)
    }
    let forceMarkedText = !dictationMarkedTextActive && !text.isEmpty
      && session != 0 && rimeAPI.find_session(session)
      && rimeAPI.get_option(session, "force_marked_text_for_direct_commit")
    if forceMarkedText {
      let markedText = NSMutableAttributedString(string: text)
      client.setMarkedText(
        markedText,
        selectionRange: NSRange(location: markedText.length, length: 0),
        replacementRange: .empty
      )
    }
    client.insertText(text, replacementRange: .empty)
    dictationMarkedTextActive = false
    preedit = ""
    hidePalettes()
    let after = client.selectedRange()
    return (true, bundleID, before, after)
  }

}
