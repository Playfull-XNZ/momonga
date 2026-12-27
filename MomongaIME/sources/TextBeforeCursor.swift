import AppKit
import Carbon

/// What stands before the cursor in the field being typed in, for the next composition and for
/// dictation.
///
/// Read from the app where it answers sensibly. Otherwise followed from what this input method
/// put in and the keys that reached the app. At most `limit` characters, kept only in memory and
/// never written anywhere. A wrong context is worse than none, so anything that might have moved
/// the cursor without our knowing forgets it. Main thread only.
final class TextBeforeCursor {
  nonisolated(unsafe) static var shared: TextBeforeCursor? = TextBeforeCursor()
  static let limit = 150

  enum Source: String { case real, own, none }
  enum Reading { case text(String, partial: Bool, seconds: TimeInterval), unreadable, busy }
  enum Insert { case typed, dictated(start: Int?) }

  /// What the person corrects after a dictation, followed through the same hooks.
  let corrections = DictationCorrections()

  var idleLimit: TimeInterval = 60
  /// A read waits this long after the last event, so it never meets a key or a commit in progress.
  var quiet: TimeInterval = 0.05
  var slowRead: TimeInterval = 0.2
  /// Whether this field may be asked now: not while a dictation looks for another app's field
  /// (V2.1-PAL-44), nor while a dictation's commit waits for its answer (V2.1-PAL-50). Set by the
  /// application delegate from the dictation bridge.
  var mayRead: (SquirrelInputController) -> Bool = { _ in true }

  private(set) var text = ""
  /// For the developer log: whether the app answered in this field.
  var source: Source { text.isEmpty ? .none : answered ? .real : .own }
  /// New on every change, so the controller hands Rime a new value only when there is one.
  /// Counted across instances, so a replaced instance never repeats a version.
  private(set) var version: UInt64 = 0
  nonisolated(unsafe) private static var versions: UInt64 = 0
  /// The text as 长句增强's language model reads it, with 繁体 in 简体 (SimplifiedText), made after
  /// each change instead of on the key path. `of` is the version of `text` it was made from. A copy
  /// that differs has a version of its own, so it reaches Rime even after the text as it was did.
  private var model: (of: UInt64, version: UInt64, text: String) = (0, 0, "")
  private var simplifying = false
  private weak var owner: SquirrelInputController?
  /// Cleared for the rest of the field's time when the app gives no answer, a wrong one or a slow one.
  private var readable = true
  private var answered = false
  /// What ← went past, nearest first, so → can follow it back.
  private var passed = ""
  /// The line being typed holds only plain keys. A prompt that shows nothing, such as a password
  /// in Terminal, takes keys like that, so Return forgets the line.
  private var lineTyped = true
  /// Our last insertion, which the next read has to end with.
  private var expected: String?
  private var events: UInt64 = 0
  private var inKey = false
  private var lastActivity: TimeInterval = 0
  private var idleArmed = false
  private var monitor: Any?

  private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  private static var isSecure: Bool {
    #if IMK_BRIDGE_TESTS
    IMKTestEnvironment.secure
    #else
    IsSecureEventInputEnabled()
    #endif
  }

  /// Secure input. As in the dictation bridge, a flag that was already on when the field became
  /// active belongs to another app, since macOS never lets an input method serve a secure field;
  /// a password manager left open must not switch this off all day. Once it goes off, the flag decides.
  private var secureElsewhere = false
  var secure: Bool {
    let on = Self.isSecure
    if !on { secureElsewhere = false }
    return on && !secureElsewhere
  }

  init() {
    bump()
    corrections.isSecure = { [unowned self] in self.secure }
    // A click can move the cursor anywhere. Mouse-down needs no permission to observe, and
    // clicks in this process, such as on the candidate bar, never reach a global monitor.
    monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
      [weak self] _ in self?.clicked()
    }
  }

  deinit { monitor.map(NSEvent.removeMonitor) }

  // MARK: Hooks

  /// A field became active, or the controller got a new client: start over and ask the app.
  func activated(_ owner: SquirrelInputController) {
    corrections.finish()
    self.owner = owner
    secureElsewhere = Self.isSecure
    readable = true
    answered = false
    forget()
    scheduleRead()
  }

  func deactivated(_ owner: SquirrelInputController) {
    guard owner === self.owner else { return }
    corrections.left(owner)
    forget()
    self.owner = nil
  }

  func keyBegan() {
    inKey = true
    events &+= 1
  }

  /// A key went to the app when `handled` is false. Only plain typing, Backspace, Return and
  /// single steps with ← → can be followed. Every other key forgets.
  func keyEnded(_ owner: SquirrelInputController, event: NSEvent, handled: Bool) {
    inKey = false
    guard owner === self.owner, !handled else { return }
    touch()
    expected = nil
    if secure { forget(); corrections.drop(); return }
    let modifiers = event.modifierFlags.intersection([.command, .control, .option])
    let shift = event.modifierFlags.contains(.shift)
    switch Int(event.keyCode) {
    case _ where !modifiers.isEmpty:
      // Pasting and undo bring in text nobody typed.
      let key = event.charactersIgnoringModifiers?.lowercased()
      corrections.lost(tainted: modifiers == .command && ["v", "z", "y"].contains(key))
      forgetAndRead()
    case kVK_Delete:
      corrections.backspace(owner)
      if !text.isEmpty {
        if text.removeLast() == "\n" { lineTyped = false }
        bump()
      }
    case kVK_ForwardDelete:
      corrections.lost()
      if !passed.isEmpty { passed.removeFirst() }
    case kVK_Return, kVK_ANSI_KeypadEnter:
      corrections.lost()
      if lineTyped {
        // Only this line goes; commits and dictations before it stay, with their line breaks.
        let kept = text.lastIndex(of: "\n").map { String(text[...$0]) } ?? ""
        passed = ""
        if kept != text { text = kept; bump() }
      } else {
        append("\n")
      }
      lineTyped = true
      // An app that answers may have taken the line away, as a chat does with a sent message.
      if answered { scheduleRead() }
    case kVK_LeftArrow where !shift && !text.isEmpty:
      corrections.lost()
      let moved = text.removeLast()
      if moved == "\n" { lineTyped = false }
      passed.insert(moved, at: passed.startIndex)
      if passed.count > Self.limit { passed.removeLast() }
      bump()
      scheduleRead()
    case kVK_RightArrow where !shift && !passed.isEmpty:
      corrections.lost()
      let moved = passed.removeFirst()
      if moved == "\n" { lineTyped = true }
      append(String(moved))
      scheduleRead()
    default:
      // Printable characters, never control or function keys (U+F700 and up).
      if let chars = event.characters, !chars.isEmpty,
         chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f && !(0xF700...0xF8FF).contains($0.value) }) {
        corrections.typed(owner, chars)
        append(chars)
      } else {
        corrections.lost()
        forgetAndRead()
      }
    }
  }

  /// Text went in from a commit or a dictation. `intact` is false when the field changed or
  /// another event arrived during the insert, so we cannot tell where it landed.
  func inserted(_ owner: SquirrelInputController, text inserted: String, intact: Bool, as kind: Insert = .typed) {
    guard owner === self.owner else { return }
    events &+= 1
    touch()
    if secure { corrections.drop() }
    guard intact, !secure else { corrections.lost(); forget(); return }
    switch kind {
    case .typed: corrections.typed(owner, inserted)
    case .dictated(let start): corrections.dictated(owner, text: inserted, start: start)
    }
    lineTyped = false
    append(inserted)
    expected = inserted
    scheduleRead()
  }

  func clicked() {
    guard owner != nil else { return }
    events &+= 1
    corrections.lost()
    forgetAndRead()
  }

  /// The text for this controller's field, empty when there is none or it is not this field's.
  func current(for owner: SquirrelInputController) -> (version: UInt64, text: String) {
    guard owner === self.owner else { return (0, "") }
    if !text.isEmpty && (secure || idle) { forget() }
    return (version, text)
  }

  /// The same for 长句增强's language model: with 繁体 in 简体 once that copy is made, and the text
  /// as it is until then. Nothing is converted here, since the controller asks inside a key.
  func forModel(for owner: SquirrelInputController) -> (version: UInt64, text: String) {
    let (version, text) = current(for: owner)
    return version != 0 && model.of == version ? (model.version, model.text) : (version, text)
  }

  // MARK: Internals

  /// Our own memory goes stale after a minute without typing. Text the app gave is read again instead.
  private var idle: Bool { !answered && Self.now - lastActivity > idleLimit }

  private func touch() {
    lastActivity = Self.now
    guard !idleArmed, !text.isEmpty else { return }
    armIdle(after: idleLimit)
  }

  private func armIdle(after delay: TimeInterval) {
    idleArmed = true
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self else { return }
      self.idleArmed = false
      let left = self.lastActivity + self.idleLimit - Self.now
      if self.idle { self.forget() } else if !self.text.isEmpty && left > 0 { self.armIdle(after: left) }
    }
  }

  private func append(_ more: String) {
    text += more
    if text.utf16.count > Self.limit, text.count > Self.limit { text = String(text.suffix(Self.limit)) }
    bump()
    touch()
  }

  private func bump() {
    Self.versions &+= 1
    version = Self.versions
    // The model's copy waits until this key, commit or read is over.
    guard !simplifying else { return }
    simplifying = true
    DispatchQueue.main.async { [weak self] in self?.simplify() }
  }

  private func simplify() {
    simplifying = false
    guard model.of != version else { return }
    let simple = SimplifiedText.of(text)
    var own = version
    if simple != text {
      Self.versions &+= 1
      own = Self.versions
    }
    model = (version, own, simple)
  }

  private func forget() {
    expected = nil
    passed = ""
    lineTyped = true
    guard !text.isEmpty else { return }
    text = ""
    bump()
  }

  private func forgetAndRead() {
    forget()
    scheduleRead()
  }

  /// Ask the app once things are quiet: no key, commit or click for `quiet` seconds.
  private func scheduleRead() {
    guard readable, owner != nil else { return }
    events &+= 1
    let mark = events
    DispatchQueue.main.asyncAfter(deadline: .now() + quiet) { [weak self] in self?.read(mark) }
  }

  private func read(_ mark: UInt64) {
    guard mark == events, !inKey, readable, let owner, !secure else { return }
    guard mayRead(owner) else {
      DeveloperLog.log("context", "not read: a dictation is looking for its field or committing")
      return
    }
    switch owner.readTextBeforeCursor(limit: Self.limit * 2) {
    case .busy:
      return
    case .unreadable:
      giveUp(owner, "no answer")
    case let .text(read, partial, seconds):
      guard mark == events, owner === self.owner else { return }
      guard seconds <= slowRead else { giveUp(owner, "slow answer"); return }
      // The first character may be cut in half by the start of the span.
      var value = partial ? String(read.dropFirst()) : read
      value.removeAll { $0 == "\u{FFFC}" }
      if value.count > Self.limit { value = String(value.suffix(Self.limit)) }
      if let expected, !value.hasSuffix(String(expected.suffix(20))) {
        giveUp(owner, "answer without our text")
        return
      }
      expected = nil
      passed = ""
      answered = true
      // The app's own text: its last line is no prompt's.
      lineTyped = value.isEmpty || value.hasSuffix("\n")
      if value != text {
        text = value
        bump()
      }
    }
  }

  private func giveUp(_ owner: SquirrelInputController, _ why: String) {
    DeveloperLog.log("context", "app not readable: \(why)")
    readable = false
    answered = false
    forget()
  }
}
