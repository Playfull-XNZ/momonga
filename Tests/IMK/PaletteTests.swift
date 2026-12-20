import Foundation

private let abc = "com.apple.keylayout.ABC"
private let finalText = "试验🧪"
private let noMark = NSRange(location: NSNotFound, length: 0)

/// Record dispatch independently of the editor's actual document and receipt.
private final class Editor: PaletteEditor {
  let bundle: String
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

  private func replace(_ text: String, marked: Bool) {
    let target = mark.location == NSNotFound ? selection : mark
    document.replaceCharacters(in: target, with: text)
    let span = NSRange(location: target.location, length: text.utf16.count)
    mark = marked && !text.isEmpty ? span : noMark
    selection = marked && selectDraft ? span : NSRange(location: NSMaxRange(span), length: 0)
    onWrite?()
  }

  func preview(_ text: String) {
    previews.append(text)
    if !dropPreview { replace(text, marked: true) }
  }

  func insert(_ text: String) {
    inserts.append(text)
    if !dropInsert { replace(text, marked: false) }
  }
}

private final class Fixture {
  let session = PaletteSession()
  let editor: Editor
  let host: String
  var id = UUID()
  var unsafe: String?
  var lost: [IMKRequest.PreviewID] = []
  private var last: TimeInterval = 0

  init(_ editor: Editor = Editor(), host: String = "test.editor") {
    self.editor = editor
    self.host = host
    session.activate(editor)
    session.onLoss = { [weak self] in self?.lost.append($0) }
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
    session.handle(request, current: { self.unsafe }) { reply in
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
    print("Palette sessions passed: ownership, UTF-16 drafts, loss, reentry and verified single delivery")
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
      case noSource, noPID, expired, missingCaret, selection, foreignMark, secure, inactive
    }
    for mutation in Invalid.allCases {
      let f = Fixture()
      var req = f.request(.prepare)
      switch mutation {
      case .noSource: req.paletteSource = nil
      case .noPID: req.pid = 0
      case .expired: req.issued -= 10
      case .missingCaret: f.editor.selection = noMark
      case .selection: f.editor.selection.length = 1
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
    for op in [IMKRequest.Operation.diagnostics, .canInterrupt, .claimMenuToggle] {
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
      let snapshot = e.document as String
      precondition(!f.commit(), "Stale binding after \(loss)")
      f.unsafe = nil
      _ = f.send(f.request(.preview, "迟到"))
      _ = f.send(f.request(.restore))
      precondition(!f.commit() && e.inserts.isEmpty && other.inserts.isEmpty)
      precondition(e.document as String == snapshot && e.previews == ["测试"] && other.previews.isEmpty)
      precondition(f.lost == [preview.previewID], "Lost preview notification for \(loss)")
      f.id = UUID()
      f.session.activate(other)
      f.session.deactivate(e)
      f.prepare()
      precondition(f.commit() && other.inserts == [finalText])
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
    let other = Editor()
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
}
