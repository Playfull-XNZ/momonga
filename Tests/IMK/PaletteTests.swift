import Foundation

private let abc = "com.apple.keylayout.ABC"
private let finalText = "试验🧪"
private let noMark = NSRange(location: NSNotFound, length: 0)

/// Record dispatch independently of the editor's actual document and receipt.
private final class Editor: PaletteEditor {
  var bundle: String
  let document = NSMutableString(string: "前📝后")
  var caret = NSRange(location: 3, length: 0)
  var selection: NSRange {
    get { onSelection?(); return caret }
    set { caret = newValue }
  }
  var mark = noMark
  var selectDraft = false
  var readable = true
  var dropPreview = false
  var dropInsert = false
  var previews: [String] = []
  var inserts: [String] = []
  var onRead: (() -> Void)?
  var onSelection: (() -> Void)?
  var onWrite: (() -> Void)?

  init(_ bundle: String = "test.editor") { self.bundle = bundle }

  func matches(_ text: String, at range: NSRange) -> Bool {
    let matched = readable && range.location >= 0 && range.location <= document.length
      && range.length <= document.length - range.location && document.substring(with: range) == text
    onRead?()
    return matched
  }

  /// TextEdit with a selection: the first mark goes after the selection instead of over it, named
  /// range or not (VM, 2.0.27 and 2.0.28, G5 5/5); a plain insert without a range too.
  var appendsOverSelection = false
  /// Marks land this many characters away from where they belong.
  var markOffset = 0
  var named: [NSRange?] = []

  func text(at range: NSRange) -> String? {
    guard readable, range.location >= 0, NSMaxRange(range) <= document.length else { return nil }
    return document.substring(with: range)
  }

  private func replace(_ text: String, marked: Bool, replacing range: NSRange? = nil) {
    var target = range ?? (mark.location == NSNotFound ? selection : mark)
    if mark.location == NSNotFound, appendsOverSelection, selection.length > 0, marked || range == nil {
      target = NSRange(location: NSMaxRange(selection), length: 0)
    }
    if marked && markOffset != 0 { target = NSRange(location: target.location + markOffset, length: 0) }
    document.replaceCharacters(in: target, with: text)
    let span = NSRange(location: target.location, length: text.utf16.count)
    mark = marked && !text.isEmpty ? span : noMark
    selection = marked && selectDraft ? span : NSRange(location: NSMaxRange(span), length: 0)
    onWrite?()
  }

  func preview(_ text: String, replacing range: NSRange?) {
    previews.append(text)
    named.append(range)
    if !dropPreview { replace(text, marked: true, replacing: range) }
  }

  func insert(_ text: String, replacing range: NSRange?) {
    inserts.append(text)
    named.append(range)
    if !dropInsert { replace(text, marked: false, replacing: range) }
  }
}

private final class Fixture {
  let session = PaletteSession()
  let editor: Editor
  let host: String
  var id = UUID()
  var unsafe: String?
  /// A cause with its detail, as the palette's process reports it.
  var cause: PaletteFailure?
  var lost: [IMKRequest.PreviewID] = []
  private var last: TimeInterval = 0

  init(_ editor: Editor = Editor(), host: String = "test.editor") {
    self.editor = editor
    self.host = host
    session.activate(editor)
    session.onLoss = { [weak self] in self?.lost.append($0) }
    session.secureInput = { [weak self] in self?.unsafe == "secure_input" }
  }

  func request(_ operation: IMKRequest.Operation, _ text: String = "") -> IMKRequest {
    last = max(last.nextUp, ProcessInfo.processInfo.systemUptime)
    var req = IMKRequest(operation: operation, session: id, issued: last, text: text)
    if operation == .prepare {
      req.pid = 42
      req.bundle = host
      req.switchNow = true
      req.paletteSource = abc
    }
    return req
  }

  func send(_ request: IMKRequest, pending: (() -> Void)? = nil) -> IMKReply {
    var result: IMKReply?
    // Through the palette's own routing, as Main.swift calls it (V2.1-PAL-18).
    session.dispatch(request, secure: self.unsafe == "secure_input",
                     current: { _, _ in self.cause ?? self.unsafe.map { PaletteFailure(reason: $0) } }) { reply in
      precondition(Thread.isMainThread && result == nil, "Expected one main-thread reply")
      result = reply
    }
    if let pending {
      precondition(result == nil, "Acknowledged synchronously before editor verification")
      pending()
    }
    let deadline = Date().addingTimeInterval(2)
    while result == nil && Date() < deadline {
      RunLoop.main.run(until: Date().addingTimeInterval(0.003))
    }
    guard let result else { fatalError("No reply for \(request.operation)") }
    return result
  }

  func prepare(live: Bool = true) {
    var req = request(.prepare)
    req.switchNow = live
    let reply = send(req)
    precondition(reply.ok && reply.previousInputSource == abc)
  }

  func commit(_ pending: (() -> Void)? = nil) -> Bool {
    let reply = send(request(.commit, finalText), pending: pending)
    return reply.ok && reply.reason == "inserted"
  }
}

@main private enum PaletteTests {
  static func main() {
    delivery()
    guards()
    interruptions()
    retainedDraft()
    interruptedFirstPreview()
    receipts()
    reentry()
    withdrawnMark()
    replay()
    secureInput()
    lockScreen()
    focusMoved()
    noField()
    latestActivation()
    activationWait()
    takenBack()
    savePanel()
    selection()
    cancelOverSelection()
    otherInput()
    refusedRead()
    print("Palette sessions passed: ownership, UTF-16 drafts, loss, reentry, verified single delivery, "
          + "secure input, lock screen, focus, no field, latest activation, the activation wait, "
          + "live text taken back, save panels, selections, other input and refused reads")
  }

  static func delivery() {
    for (host, client) in [("test.editor", "test.editor"), ("com.apple.Safari", "com.apple.WebKit.WebContent")] {
      for live in [false, true] {
        for selected in [false, true] {
          let e = Editor(client)
          let f = Fixture(e, host: host)
          e.selectDraft = selected
          f.prepare(live: live)
          let early = f.request(.preview, "早")
          for text in ["试", "试🎤", "试听中"] {
            precondition(f.send(f.request(.preview, text)).ok)
          }
          _ = f.send(early)
          _ = f.send(f.request(.refreshPreview, "试听中"))
          precondition(e.previews == (live ? ["试", "试🎤", "试听中"] : []))
          precondition(f.commit())
          precondition(!f.commit() && e.inserts == [finalText])
          precondition(e.document as String == "前📝" + finalText + "后" && f.lost.isEmpty)
        }
      }
    }

    let f = Fixture()
    f.prepare()
    precondition(f.send(f.request(.preview, "撤回")).ok)
    precondition(f.send(f.request(.restore)).ok)
    precondition(f.editor.document as String == "前📝后" && !f.commit() && f.editor.inserts.isEmpty)
    f.id = UUID()
    f.prepare()
    precondition(f.commit() && f.editor.inserts == [finalText])

    let silent = Fixture()
    silent.editor.dropPreview = true
    silent.prepare()
    let reply = silent.send(silent.request(.preview, "未显示"))
    precondition(!reply.ok || reply.reason == "preview_deferred")
    precondition(silent.commit() && silent.editor.inserts == [finalText])

    // An unchanged mark can have the right range while displaying an older hypothesis.
    for userEdited in [false, true] {
      let stale = Fixture()
      let e = stale.editor
      stale.prepare()
      precondition(stale.send(stale.request(.preview, "早安")).ok)
      e.dropPreview = true
      let updated = stale.send(stale.request(.preview, "晚安"))
      precondition(updated.ok && updated.reason == "preview_deferred", "Acknowledged stale equal-length preview")
      precondition(e.document as String == "前📝早安后")
      if userEdited { e.document.replaceCharacters(in: e.mark, with: "手改") }
      precondition(stale.commit() == !userEdited)
      precondition(e.inserts == (userEdited ? [] : [finalText]))
      precondition(e.document as String == "前📝" + (userEdited ? "手改" : finalText) + "后")
    }
  }

  static func guards() {
    for client in ["", "other.editor", "com.apple.WebKit.WebContent", "com.apple.Safari"] {
      let f = Fixture(Editor(client))
      precondition(!f.send(f.request(.prepare)).ok && !f.commit() && f.editor.inserts.isEmpty)
    }
    enum Invalid: CaseIterable {
      case noSource, noPID, expired, missingCaret, foreignMark, secure, inactive
    }
    for mutation in Invalid.allCases {
      let f = Fixture()
      var req = f.request(.prepare)
      switch mutation {
      case .noSource: req.paletteSource = nil
      case .noPID: req.pid = 0
      case .expired: req.issued -= 10
      case .missingCaret: f.editor.selection = noMark
      case .foreignMark: f.editor.mark = NSRange(location: 2, length: 1)
      case .secure: f.unsafe = "secure_input"
      case .inactive: f.session.deactivate(f.editor)
      }
      precondition(!f.send(req).ok)
      f.unsafe = nil
      precondition(!f.commit() && f.editor.inserts.isEmpty)
    }

    let offset = Fixture()
    offset.editor.selection.location = NSNotFound - 1
    _ = offset.send(offset.request(.prepare))
    precondition(!offset.commit() && offset.editor.inserts.isEmpty)

    let f = Fixture()
    f.prepare()
    for op in [IMKRequest.Operation.learnedWords, .canInterrupt, .claimMenuToggle] {
      precondition(!f.send(f.request(op)).ok)
    }
    let wrong = IMKRequest(operation: .commit, session: UUID(), text: finalText)
    precondition(!f.send(wrong).ok && !f.send(f.request(.commit)).ok)
    var expired = f.request(.commit, finalText)
    expired.issued -= 10
    precondition(!f.send(expired).ok && f.editor.inserts.isEmpty)
  }

  static func interruptions() {
    enum Loss: CaseIterable {
      case deactivate, replacement, invalidate, compositionEnd, caret, foreignMark, userEdit
      case secure_input, focus_changed, cancelled
    }
    for loss in Loss.allCases {
      let f = Fixture()
      let e = f.editor
      let other = Editor()
      f.prepare()
      let preview = f.request(.preview, "测试")
      precondition(f.send(preview).ok)
      switch loss {
      case .deactivate: f.session.deactivate(e); f.session.activate(e)
      case .replacement: f.session.activate(other)
      case .invalidate: f.session.invalidate()
      case .compositionEnd: f.session.compositionEnded(e)
      case .caret: e.selection.location -= 1
      case .foreignMark: e.mark.location -= 1
      case .userEdit: e.document.replaceCharacters(in: e.mark, with: "手改")
      case .secure_input, .focus_changed, .cancelled: f.unsafe = String(describing: loss)
      }
      // V2.1-PAL-12: losing the field takes the live text back while the mark is verifiably
      // ours, even under secure input. A mark moved or edited by the person stays untouched.
      let ours = ![.foreignMark, .userEdit].contains(loss)
      let untouched = e.document as String
      let stale = f.send(f.request(.commit, finalText))
      precondition(!stale.ok, "Stale binding after \(loss)")
      // V2.1-PAL-34: only a field that stopped answering for our live text while it was still
      // ours, and a confirmed removal, say that other input took it.
      precondition((stale.reasonDetail == PaletteSession.otherInputDetail) == (loss == .caret), "\(loss): \(stale)")
      f.unsafe = nil
      _ = f.send(f.request(.preview, "迟到"))
      let restored = f.send(f.request(.restore))
      // V2.1-PAL-31: under secure input the mark is still taken away, but not confirmed.
      let confirmed = ours && loss != .secure_input
      precondition(confirmed ? restored.ok && restored.reason == "draft_cleared" : !restored.ok && restored.reason == "draft_left",
                   "Restore after \(loss): \(restored)")
      precondition(!f.commit() && e.inserts.isEmpty && other.inserts.isEmpty)
      precondition(e.document as String == (ours ? "前📝后" : untouched), "Live text after \(loss): \(e.document)")
      precondition(e.previews == (ours ? ["测试", ""] : ["测试"]) && other.previews.isEmpty, "\(loss): \(e.previews)")
      precondition(f.lost == [preview.previewID], "Lost preview notification for \(loss)")
      f.id = UUID()
      f.session.activate(other)
      f.session.deactivate(e)
      f.prepare()
      precondition(f.commit() && other.inserts == [finalText])
    }
  }

  /// V2.1-PAL-34: Apple Pinyin composing during a palette dictation (VM 2.0.32, 3/3): the field
  /// refuses to read our mark back. The palette removes it and says other input took the field;
  /// the final text is not inserted. A removal that doesn't take, or a cause the palette's
  /// process knows (another app), keeps its own answer.
  static func otherInput() {
    enum Case: CaseIterable { case confirmed, unconfirmed, otherApp }
    for c in Case.allCases {
      let f = Fixture()
      let e = f.editor
      f.prepare()
      precondition(f.send(f.request(.preview, "测试")).ok)
      e.readable = false
      if c == .unconfirmed { e.dropPreview = true }
      if c == .otherApp { f.cause = PaletteFailure(reason: "focus_changed", detail: "app_switched") }
      let late = f.send(f.request(.preview, "测试中"))
      let result = f.send(f.request(.commit, finalText))
      precondition(e.inserts.isEmpty, "\(c): inserted")
      switch c {
      case .confirmed:
        precondition(!late.ok && late.reason == "focus_changed" && late.reasonDetail == PaletteSession.otherInputDetail, "\(c): \(late)")
        precondition(!result.ok && result.reason == "focus_changed" && result.reasonDetail == PaletteSession.otherInputDetail, "\(c): \(result)")
        precondition(e.document as String == "前📝后" && e.mark == noMark, "\(c): \(e.document)")
      case .unconfirmed:
        precondition(late.reasonDetail != PaletteSession.otherInputDetail, "\(c): \(late)")
        precondition(!result.ok && result.reason == "insert_unconfirmed" && result.reasonDetail == "palette_draft_interrupted", "\(c): \(result)")
      case .otherApp:
        precondition(!late.ok && late.reasonDetail == "app_switched", "\(c): \(late)")
        precondition(!result.ok && result.reason == "focus_changed" && result.reasonDetail != PaletteSession.otherInputDetail, "\(c): \(result)")
      }
      f.cause = nil
      let restored = f.send(f.request(.restore))
      precondition((c == .unconfirmed) == (restored.reason == "draft_left"), "\(c): \(restored)")
    }
  }

  /// V2.1-PAL-35: TextEdit after a key typed with the held dictation key (VM 2.0.30-2.0.32): it
  /// refuses to read our mark back, answers 0+0 for the mark after our removal and a caret one too
  /// far. The mark proves the removal unless the caret is where kept text would leave it; no
  /// answer, secure input or an allowed read keep the old rule.
  static func refusedRead() {
    enum After: CaseIterable { case skewedCaret, keptCaret, noAnswer, secure, readable }
    for c in After.allCases {
      let f = Fixture()
      let e = f.editor
      f.prepare()
      precondition(f.send(f.request(.preview, "测试")).ok)
      let start = 3
      e.readable = c == .readable
      e.onWrite = { [weak e] in
        guard let e, e.previews.last == "" else { return }
        switch c {
        case .noAnswer:
          e.mark = noMark
          e.caret = noMark
        case .keptCaret:
          e.mark = NSRange(location: start, length: 0)
          e.caret = NSRange(location: start + 2, length: 0)
        default:
          e.mark = NSRange(location: start, length: 0)
          e.caret = NSRange(location: start + 1, length: 0)
        }
      }
      if c == .secure { f.unsafe = "secure_input" }
      let restored = f.send(f.request(.restore))
      f.unsafe = nil
      precondition(e.previews == ["测试", ""], "\(c): \(e.previews)")
      if c == .skewedCaret {
        precondition(restored.ok && restored.reason == "draft_cleared", "\(c): \(restored)")
      } else {
        precondition(!restored.ok && restored.reason == "draft_left", "\(c): \(restored)")
      }
    }
  }

  // Safari can turn the visible prefix into plain text on blur. Retrying the
  // whole sentence would duplicate that prefix even with no final insert.
  static func retainedDraft() {
    enum Draft: CaseIterable { case shown, updateDropped, clearDropped, cleared, restored, restoreDropped, none }
    for state in Draft.allCases {
      for status: String? in [nil, "focus_changed", "secure_input"] {
        let e = Editor("com.apple.WebKit.WebContent")
        let f = Fixture(e, host: "com.apple.Safari")
        f.prepare()
        if state != .none {
          let first = f.send(f.request(.preview, "试验"))
          precondition(first.ok && first.reason.isEmpty)
          e.dropPreview = state == .updateDropped || state == .clearDropped || state == .restoreDropped
          if state == .restored || state == .restoreDropped {
            _ = f.send(f.request(.restore))
          } else if state != .shown {
            _ = f.send(f.request(.preview, state == .updateDropped ? "实验" : ""))
          }
        }
        let retained = state != .none && state != .cleared && state != .restored
        let snapshot = retained ? "前📝试验后" : "前📝后"
        precondition(e.document as String == snapshot)
        e.mark = noMark
        f.session.deactivate(e)
        f.session.activate(e)
        f.unsafe = status
        let result = f.send(f.request(.commit, finalText))
        let expected = status == "secure_input" ? "secure_input" : (retained ? "insert_unconfirmed" : "focus_changed")
        precondition(!result.ok && result.reason == expected,
                     "Draft \(state) expected \(expected), received \(result.reason)")
        precondition(e.inserts.isEmpty && e.document as String == snapshot)

        f.unsafe = nil
        f.id = UUID()
        let next = Editor(e.bundle)
        f.session.activate(next)
        f.prepare()
        precondition(f.commit() && next.inserts == [finalText] && e.inserts.isEmpty)
      }
    }
  }

  // setMarkedText can reenter the controller before the first preview has
  // been acknowledged. WebKit may already have kept its text without a mark.
  static func interruptedFirstPreview() {
    enum Event: CaseIterable { case deactivate, unmarked, focusChanged, lossOnProbe, dropped }
    for event in Event.allCases {
      let e = Editor("com.apple.WebKit.WebContent")
      let f = Fixture(e, host: "com.apple.Safari")
      f.prepare()
      e.dropPreview = event == .dropped
      e.onRead = { preconditionFailure("Read unmarked content to infer a preview") }
      e.onWrite = { [weak e, weak f] in
        guard let e, let f else { return }
        e.mark = noMark
        switch event {
        case .deactivate: f.session.deactivate(e)
        case .unmarked: break
        case .focusChanged: f.unsafe = "focus_changed"
        case .lossOnProbe: e.onSelection = { [weak f] in f?.session.invalidate() }
        case .dropped: preconditionFailure("Editor should not have written a draft")
        }
      }
      let preview = f.send(f.request(.preview, "试验"))
      precondition(!preview.ok || !preview.reason.isEmpty)
      e.onWrite = nil
      e.onSelection = nil
      f.unsafe = nil
      if event == .dropped { f.session.deactivate(e) }
      f.session.activate(e)
      let expected = event == .dropped ? "focus_changed" : "insert_unconfirmed"
      let result = f.send(f.request(.commit, finalText))
      precondition(!result.ok && result.reason == expected,
                   "First preview \(event) expected \(expected), received \(result.reason)")
      var expired = f.request(.commit, finalText)
      expired.issued -= 10
      precondition(f.send(expired).reason == expected, "Expired commit changed retry safety")
      precondition(e.inserts.isEmpty && e.document as String == (event == .dropped ? "前📝后" : "前📝试验后"))
      f.unsafe = "secure_input"
      precondition(f.send(f.request(.commit, finalText)).reason == "secure_input")
      f.unsafe = nil
      f.id = UUID()
      let next = Editor(e.bundle)
      f.session.activate(next)
      f.prepare()
      precondition(f.commit() && next.inserts == [finalText] && e.inserts.isEmpty)
    }
  }

  static func receipts() {
    enum Receipt: CaseIterable {
      case dropped, unreadable, substituted, staleCaret, marked, loss, secure, cancelled, readReentry, valid
    }
    for receipt in Receipt.allCases {
      let f = Fixture()
      let e = f.editor
      f.prepare()
      e.dropInsert = receipt == .dropped
      let accepted = f.commit { [f] in
        precondition(e.inserts == [finalText] && !f.commit())
        switch receipt {
        case .unreadable: e.readable = false
        case .substituted: e.document.replaceCharacters(in: NSRange(location: 3, length: 4), with: "改动🧪")
        case .staleCaret: e.selection.location = 3
        case .marked: e.mark = NSRange(location: 3, length: 4)
        case .loss: f.session.deactivate(e)
        case .secure: f.unsafe = "secure_input"
        case .cancelled: f.unsafe = "cancelled"
        case .readReentry: e.onRead = { [weak f] in f?.session.invalidate() }
        case .dropped, .valid: break
        }
      }
      precondition(accepted == (receipt == .valid), "Incorrect final receipt for \(receipt)")
      f.unsafe = nil
      precondition(!f.commit() && e.inserts == [finalText])
    }
  }

  static func reentry() {
    let preparing = Fixture()
    let next = Editor()
    preparing.editor.onSelection = { [weak preparing] in preparing?.session.activate(next) }
    precondition(!preparing.send(preparing.request(.prepare)).ok && !preparing.commit())
    precondition(preparing.editor.inserts.isEmpty && next.inserts.isEmpty)
    preparing.prepare()
    precondition(preparing.commit() && next.inserts == [finalText])

    let f = Fixture()
    f.prepare()
    f.editor.onWrite = { [weak f] in
      guard let f else { return }
      precondition(!f.commit())
      let original = f.id
      f.id = UUID()
      precondition(!f.send(f.request(.prepare)).ok)
      f.id = original
      f.session.compositionEnded(f.editor)
    }
    precondition(f.send(f.request(.preview, "草稿")).ok)
    precondition(f.commit() && f.editor.inserts == [finalText])

    let g = Fixture()
    g.prepare()
    precondition(g.send(g.request(.preview, "草稿")).ok)
    g.editor.onRead = { [weak g] in g?.session.invalidate() }
    precondition(!g.commit() && g.editor.inserts.isEmpty)

    let h = Fixture()
    h.prepare()
    precondition(h.send(h.request(.preview, "草稿")).ok)
    h.editor.onSelection = { [weak h] in
      guard let h else { return }
      h.session.compositionEnded(h.editor)
    }
    precondition(!h.commit() && h.editor.inserts.isEmpty, "Composition ended during ownership check")
  }

  static func withdrawnMark() {
    // Losing an established draft is different from never supporting marked text.
    let f = Fixture()
    let e = f.editor
    f.prepare()
    let first = f.request(.preview, "草稿")
    let reply = f.send(first)
    precondition(reply.ok && reply.reason.isEmpty)
    e.onWrite = { [weak e] in
      guard let e else { return }
      e.document.deleteCharacters(in: e.mark)
      e.selection = NSRange(location: e.mark.location, length: 0)
      e.mark = noMark
    }
    _ = f.send(f.request(.preview, "新草稿"))
    e.onWrite = nil
    precondition(!f.commit() && e.inserts.isEmpty, "Wrote at bare caret after losing confirmed draft")
    precondition(e.document as String == "前📝后")
  }

  static func replay() {
    let f = Fixture()
    let other = Editor("other.editor")
    let req = f.request(.prepare)
    precondition(f.send(req).ok)
    f.session.activate(other)
    precondition(!f.send(req).ok)
    _ = f.send(f.request(.prepare))
    precondition(!f.commit() && other.inserts.isEmpty, "Retried session rebound to a different editor")

    let done = Fixture()
    done.prepare()
    precondition(done.commit())
    precondition(!done.send(done.request(.prepare)).ok, "Reopened a completed session")
    precondition(!done.commit() && done.editor.inserts == [finalText])
  }

  // V2.1-PAL-2: macOS lets a palette write into a password field (5 of 5 in a VM). Secure
  // input refuses the dictation at every step, with the secure-input reason.
  static func secureInput() {
    let f = Fixture()
    f.unsafe = "secure_input"
    let refused = f.send(f.request(.prepare))
    precondition(!refused.ok && refused.reason == "secure_input" && refused.reasonDetail == "secure_input_os")
    f.unsafe = nil
    precondition(!f.commit() && f.editor.inserts.isEmpty)

    for live in [false, true] {
      let g = Fixture()
      g.prepare(live: live)
      if live { precondition(g.send(g.request(.preview, "草稿")).ok) }
      g.unsafe = "secure_input"
      if live { precondition(g.send(g.request(.preview, "草稿续")).reason == "secure_input") }
      let result = g.send(g.request(.commit, finalText))
      precondition(!result.ok && result.reason == "secure_input" && result.reasonDetail == "secure_input_os")
      precondition(g.editor.inserts.isEmpty)
    }
  }

  // V2.1-PAL-3: a select while the screen was locked activated the palette for loginwindow and
  // inserted there. The lock screen and the screen saver are never a target.
  static func lockScreen() {
    for system in PaletteSession.systemClients {
      for host in [system, "test.editor"] {
        let f = Fixture(Editor(system), host: host)
        let result = f.send(f.request(.prepare))
        precondition(!result.ok && result.reasonDetail == "locked_screen", "\(system) for \(host): \(result)")
        precondition(!f.commit() && f.editor.inserts.isEmpty)
      }
      // A dictation that follows a new activation never follows it to the lock screen.
      let g = Fixture()
      g.prepare()
      let locked = Editor(system)
      g.session.activate(locked)
      precondition(!g.commit() && g.editor.inserts.isEmpty && locked.inserts.isEmpty)
    }
  }

  // V2.1-PAL-12: VM, 2.0.25. An app switch (G2) and a lock (G6) deactivated the palette in the
  // first field with live text there, and the palette wrote nothing, so TextEdit kept it as text
  // or as a mark the next key lost. A password field taking the focus (G1b) stopped every write,
  // the removal too. Now the live text is taken back while the field still holds the palette,
  // and the restore says whether it could be.
  static func takenBack() {
    // App switch: deactivated in the first field, then another app activates.
    let f = Fixture()
    f.prepare()
    precondition(f.send(f.request(.preview, "今天天气")).ok)
    f.session.deactivate(f.editor)
    f.session.activate(Editor("com.apple.Notes"))
    precondition(f.editor.document as String == "前📝后" && f.session.draftFate(f.id) == .removed)
    let restored = f.send(f.request(.restore))
    precondition(restored.ok && restored.reason == "draft_cleared", "\(restored)")
    precondition(!f.commit() && f.editor.inserts.isEmpty)

    // V2.1-PAL-24: the mark is exactly at our span but its text can't be read (secure input, a
    // field going away): still ours, removed. A read with other text is not ours: left.
    let unreadable = Fixture()
    unreadable.prepare()
    precondition(unreadable.send(unreadable.request(.preview, "今天天气")).ok)
    unreadable.editor.readable = false
    unreadable.session.deactivate(unreadable.editor)
    precondition(unreadable.session.draftFate(unreadable.id) == .removed && unreadable.editor.document as String == "前📝后")
    let other = Fixture()
    other.prepare()
    precondition(other.send(other.request(.preview, "今天天气")).ok)
    other.editor.document.replaceCharacters(in: other.editor.mark, with: "明天天气")
    other.session.deactivate(other.editor)
    precondition(other.session.draftFate(other.id) == .left && other.editor.document as String == "前📝明天天气后")

    // V2.1-PAL-18: VM, 2.0.26, G2: the field kept the mark at deactivation, so the binding was gone
    // when the restore came, and the palette answered palette_session. It now answers draft_left.
    let kept = Fixture()
    kept.prepare()
    precondition(kept.send(kept.request(.preview, "今天天气")).ok)
    kept.editor.dropPreview = true  // the field ignores the removal
    kept.session.deactivate(kept.editor)
    precondition(kept.session.draftFate(kept.id) == .left)
    let keptReply = kept.send(kept.request(.restore))
    precondition(!keptReply.ok && keptReply.reason == "draft_left", "\(keptReply)")
    // A restore for a dictation the palette never accepted still gets the plain loss.
    let stranger = Fixture()
    stranger.prepare()
    let unknown = stranger.send(IMKRequest(operation: .restore, session: UUID(), text: ""))
    precondition(!unknown.ok && unknown.reason == "focus_changed" && unknown.reasonDetail == "palette_session", "\(unknown)")

    // Lock: the lock screen activates first, with secure input on.
    let g = Fixture()
    g.prepare()
    precondition(g.send(g.request(.preview, "今天")).ok)
    g.unsafe = "secure_input"
    g.session.activate(Editor("com.apple.loginwindow"))
    precondition(g.editor.document as String == "前📝后" && g.editor.mark == noMark, "A mark was left behind the lock")
    // V2.1-PAL-31: under secure input the removal is issued but not taken as confirmed: what a
    // field answers then is no evidence (Safari, password field: 0+0 while our text stayed).
    precondition(g.session.draftFate(g.id) == .left)
    let gReply = g.send(g.request(.restore))
    precondition(!gReply.ok && gReply.reason == "draft_left", "\(gReply)")

    // Focus moved to a password field in the same client: the mark there is not ours, nothing is
    // written, and the restore says the live text may be left.
    let h = Fixture()
    h.prepare()
    precondition(h.send(h.request(.preview, "我们下")).ok)
    h.unsafe = "secure_input"
    h.editor.document.replaceCharacters(in: h.editor.mark, with: "我们下")  // the editor kept it as text
    h.editor.mark = noMark
    let refused = h.send(h.request(.preview, "我们下午"))
    precondition(refused.reason == "secure_input")
    let left = h.send(h.request(.restore))
    precondition(!left.ok && left.reason == "draft_left" && h.editor.previews == ["我们下"], "\(left) \(h.editor.previews)")

    // A commit in flight is never undone by a restore.
    let k = Fixture()
    k.prepare()
    precondition(k.send(k.request(.preview, "草稿")).ok && k.commit())
    precondition(k.send(k.request(.restore)).ok && k.editor.document as String == "前📝" + finalText + "后")
  }

  // V2.1-PAL-14: VM, 2.0.25, G4: 0 of 3. With a save panel open, the app (pid 400) and the panel
  // service (pid 599) activated the palette 3 ms apart, in either order. The palette took the
  // latest: the service was refused for its bundle (palette_client), TextEdit behind the sheet
  // has no field (no_editable_range). The client with a field wins, the service is accepted.
  static func savePanel() {
    for serviceLast in [true, false] {
      let document = Editor("test.editor")
      document.selection = noMark
      let panel = Editor(PaletteSession.panelService)
      panel.selection = NSRange(location: 0, length: 3)  // the file name is selected
      let f = Fixture(serviceLast ? document : panel)
      f.session.activate(serviceLast ? panel : document)
      let prepared = f.send(f.request(.prepare))
      precondition(prepared.ok, "Save panel, service last \(serviceLast): \(prepared)")
      precondition(f.send(f.request(.preview, "报告")).ok && f.commit())
      precondition(panel.inserts == [finalText] && document.inserts.isEmpty && document.previews.isEmpty, "\(panel.inserts)")
      precondition(panel.document as String == finalText + "后", "The selected name is replaced: \(panel.document)")
    }
    // Only AppKit's panel service: another app's client stays refused.
    let other = Fixture(Editor("example.other"))
    precondition(other.send(other.request(.prepare)).reasonDetail == "palette_client")
    for never in PaletteSession.neverClients {
      let f = Fixture(Editor(never))
      precondition(!f.send(f.request(.prepare)).ok)
    }
  }

  // V2.1-PAL-15: with 小飞鼠 selected a dictation replaces the selection (insertText over the
  // selected range, live text too). From another input source it was refused (G0 URL in the
  // address bar, G5) with the neutral card. The palette now replaces it the same way and
  // verifies the result the same way.
  static func selection() {
    // V2.1-PAL-20: VM, 2.0.27, G5 TextEdit 5/5: 「selected-text-here今天」. The first write left the
    // range to the field, and TextEdit put the mark after the selection. It now names the selection;
    // later writes replace the mark as before.
    // Fields that honour the named range (Safari), and TextEdit's final text without live text
    // (not measured: the stand-in honours a named insert).
    for (live, appends) in [(true, false), (false, false), (false, true)] {
      let f = Fixture()
      f.editor.appendsOverSelection = appends
      f.editor.selection = NSRange(location: 0, length: 3)  // "前📝" selected
      f.prepare(live: live)
      if live {
        precondition(f.send(f.request(.preview, "草稿")).ok)
        precondition(f.send(f.request(.preview, "草稿二")).ok)
      }
      precondition(f.commit() && f.editor.inserts == [finalText], "\(f.editor.inserts)")
      precondition(f.editor.document as String == finalText + "后", "\(f.editor.document)")
      precondition(f.editor.named.first == NSRange(location: 0, length: 3), "\(f.editor.named)")
      precondition(f.editor.named.dropFirst().allSatisfy { $0 == nil }, "\(f.editor.named)")
    }
    // V2.1-PAL-30, open: TextEdit puts the first mark after the selection whatever range is named
    // (VM, 2.0.28 and 2.0.29). The live text fails its check; only our mark is taken away and the
    // selected text stays as it was, so the cancel that follows finds the field as it was.
    let beside = Fixture()
    beside.editor.appendsOverSelection = true
    beside.editor.selection = NSRange(location: 0, length: 3)
    beside.prepare()
    let shown = beside.send(beside.request(.preview, "草稿"))
    precondition(!shown.ok && beside.editor.previews == ["草稿", ""], "\(shown) \(beside.editor.previews)")
    precondition(beside.editor.document as String == "前📝后" && beside.editor.inserts.isEmpty, "\(beside.editor.document)")
    precondition(beside.session.draftFate(beside.id) == .removed)
    let besideReply = beside.send(beside.request(.restore))
    precondition(besideReply.ok && besideReply.reason == "draft_cleared", "\(besideReply)")
    // The same mark with the selected text changed in front of it is not provably ours: left.
    let changed = Fixture()
    changed.editor.appendsOverSelection = true
    changed.editor.selection = NSRange(location: 0, length: 3)
    changed.prepare()
    changed.editor.onWrite = {
      changed.editor.onWrite = nil
      changed.editor.document.replaceCharacters(in: NSRange(location: 0, length: 1), with: "改")
    }
    precondition(!changed.send(changed.request(.preview, "草稿")).ok)
    precondition(changed.session.draftFate(changed.id) == .left && changed.editor.document as String == "改📝草稿后")
    // V2.1-PAL-25: VM, 2.0.28, app switch over a TextEdit selection: the first mark landed
    // elsewhere, the loss was never looked at and the card said nothing was inserted. Now the
    // unverified write is judged on loss: draft_left.
    let astray = Fixture()
    astray.prepare()
    astray.editor.markOffset = -1
    precondition(!astray.send(astray.request(.preview, "草稿")).ok)
    let astrayReply = astray.send(astray.request(.restore))
    precondition(!astrayReply.ok && astrayReply.reason == "draft_left", "\(astrayReply)")
    // Without a selection nothing is named.
    let caret = Fixture()
    caret.editor.appendsOverSelection = true
    caret.prepare()
    precondition(caret.send(caret.request(.preview, "草稿")).ok && caret.commit())
    precondition(caret.editor.named.allSatisfy { $0 == nil })
    // A selection changed by the person before anything was written is not the dictation's.
    let g = Fixture()
    g.editor.selection = NSRange(location: 0, length: 3)
    g.prepare(live: false)
    g.editor.selection = NSRange(location: 0, length: 1)
    precondition(!g.commit() && g.editor.inserts.isEmpty)
  }

  // V2.1-PAL-21: VM, 2.0.27, Esc over a selection in Safari 5/5: the live text was taken back and
  // the selected text was gone. The palette keeps the selection in memory and puts it back where
  // it can verify the result; otherwise the restore says the field may not be as it was.
  static func cancelOverSelection() {
    for lose in [false, true] {
      let f = Fixture()
      f.editor.selection = NSRange(location: 0, length: 3)  // "前📝" selected
      f.prepare()
      precondition(f.send(f.request(.preview, "草稿")).ok && f.editor.document as String == "草稿后")
      if lose { f.session.deactivate(f.editor) }  // the field went away instead of Esc
      let restored = f.send(f.request(.restore))
      precondition(restored.ok && restored.reason == "draft_cleared", "\(restored)")
      precondition(f.editor.document as String == "前📝后" && f.editor.mark == noMark, "\(f.editor.document)")
    }
    // Secure input: no text is written, so the live text stays and the restore says so.
    let g = Fixture()
    g.editor.selection = NSRange(location: 0, length: 3)
    g.prepare()
    precondition(g.send(g.request(.preview, "草稿")).ok)
    g.unsafe = "secure_input"
    let secure = g.send(g.request(.restore))
    precondition(!secure.ok && secure.reason == "draft_left" && g.editor.document as String == "草稿后", "\(secure)")
    // A selection that couldn't be read at prepare can't be put back.
    let h = Fixture()
    h.editor.selection = NSRange(location: 0, length: 3)
    h.editor.readable = false
    h.prepare()
    h.editor.readable = true
    precondition(h.send(h.request(.preview, "草稿")).ok)
    let unreadable = h.send(h.request(.restore))
    precondition(!unreadable.ok && unreadable.reason == "draft_left", "\(unreadable)")
    // The field put back something else: not confirmed, left.
    let k = Fixture()
    k.editor.selection = NSRange(location: 0, length: 3)
    k.prepare()
    precondition(k.send(k.request(.preview, "草稿")).ok)
    k.editor.dropInsert = true
    let dropped = k.send(k.request(.restore))
    precondition(!dropped.ok && dropped.reason == "draft_left", "\(dropped)")
  }

  // V2.1-PAL-4: focus moved to another app between activation and insert, and the text landed
  // there. The app and process at the start are checked before the insert; the text stays in
  // the companion's card.
  static func focusMoved() {
    for detail in ["front_pid_mismatch", "front_bundle_mismatch"] {
      let f = Fixture()
      f.prepare()
      f.cause = PaletteFailure(reason: "focus_changed", detail: detail)
      let result = f.send(f.request(.commit, finalText))
      precondition(!result.ok && result.reason == "focus_changed" && result.reasonDetail == detail, "\(result)")
      precondition(f.editor.inserts.isEmpty)
    }
    // The same client object now serving another app.
    let g = Fixture()
    g.prepare()
    g.editor.bundle = "example.other"
    let moved = g.send(g.request(.commit, finalText))
    precondition(!moved.ok && moved.reason == "focus_changed" && moved.reasonDetail == "app_switched", "\(moved)")
    precondition(g.editor.inserts.isEmpty)
  }

  // V2.1-PAL-5: a page without a text field reports no location. That is no field, not a
  // selection problem, and nothing is inserted.
  static func noField() {
    let f = Fixture()
    f.editor.selection = noMark
    let result = f.send(f.request(.prepare))
    precondition(!result.ok && result.reason == "non_editable" && result.reasonDetail == "no_editable_range", "\(result)")
    precondition(!f.commit() && f.editor.inserts.isEmpty)
  }

  /// The palette rebinds on the next main-loop turn after an activation.
  static func turn() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }

  // V2.1-PAL-6: a save panel activates twice, the app and then its panel service. The latest
  // activation of the same app is the client while nothing has been written; afterwards a new
  // activation ends the dictation.
  static func latestActivation() {
    let f = Fixture()
    f.prepare()
    let panel = Editor()
    f.session.activate(panel)
    turn()
    precondition(f.commit() && panel.inserts == [finalText] && f.editor.inserts.isEmpty)

    let g = Fixture()
    g.prepare()
    precondition(g.send(g.request(.preview, "草稿")).ok)
    let late = Editor()
    g.session.activate(late)
    turn()
    precondition(!g.commit() && late.inserts.isEmpty && g.editor.inserts.isEmpty)

    // A new client without a caret is no field: the dictation ends.
    let h = Fixture()
    h.prepare()
    let noCaret = Editor()
    noCaret.selection = noMark
    h.session.activate(noCaret)
    turn()
    precondition(!h.commit() && noCaret.inserts.isEmpty && h.editor.inserts.isEmpty)

    // A final that arrives before the new client is checked goes nowhere; the card keeps it.
    let k = Fixture()
    k.prepare()
    let racing = Editor()
    k.session.activate(racing)
    precondition(!k.commit() && racing.inserts.isEmpty && k.editor.inserts.isEmpty)
  }

  // V2.1-PAL-1: the prepare waits for the palette's own activation, not a fixed time. The old
  // fixed 400 ms hold missed a 580 ms activation; the wait now covers 1.5 s and ends as soon as
  // activations settle.
  static func activationWait() {
    func spin(until done: () -> Bool, limit: TimeInterval) {
      let end = Date().addingTimeInterval(limit)
      while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
    }
    let start = ProcessInfo.processInfo.systemUptime
    var ran: [TimeInterval] = []
    let wait = ActivationWait()
    precondition(wait.begin(timeout: ActivationWait.limit) { ran.append(ProcessInfo.processInfo.systemUptime - start) })
    precondition(!wait.begin(timeout: 1) { preconditionFailure("A second prepare took the wait") })
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.58) { wait.activated() }
    // A second activation 20 ms later moves the run behind it.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.60) { wait.activated() }
    spin(until: { !ran.isEmpty }, limit: 2)
    precondition(ran.count == 1 && ran[0] >= 0.62 && ran[0] < 1.0, "Ran at \(ran)")
    spin(until: { false }, limit: 0.1)
    precondition(ran.count == 1 && !wait.isWaiting)

    var timedOut: TimeInterval?
    let silent = ProcessInfo.processInfo.systemUptime
    precondition(wait.begin(timeout: 0.3) { timedOut = ProcessInfo.processInfo.systemUptime - silent })
    spin(until: { timedOut != nil }, limit: 1)
    precondition(timedOut.map { $0 >= 0.3 && $0 < 0.6 } == true, "Timed out at \(String(describing: timedOut))")
    // An activation with nothing waiting does nothing.
    wait.activated()
    precondition(!wait.isWaiting && ActivationWait.limit >= 1.5)
  }
}
