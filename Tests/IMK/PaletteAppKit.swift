import AppKit

// Exercise AppKit's own composition and replacement semantics without selecting
// an input method, displaying a window or involving the user's text fields.
private final class AppKitEditor: PaletteEditor {
  let bundle = "test.appkit"
  let field: NSTextView
  let none = NSRange(location: NSNotFound, length: 0)
  init(_ field: NSTextView) { self.field = field }
  var selection: NSRange { field.selectedRange() }
  var mark: NSRange { field.markedRange() }
  func matches(_ text: String, at range: NSRange) -> Bool {
    var actual = none
    let value = field.attributedSubstring(forProposedRange: range, actualRange: &actual)
    return actual == range && value?.string == text
  }
  func text(at range: NSRange) -> String? {
    var actual = none
    let value = field.attributedSubstring(forProposedRange: range, actualRange: &actual)
    return actual == range ? value?.string : nil
  }
  func preview(_ text: String, replacing range: NSRange?) {
    field.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: range ?? none)
  }
  func insert(_ text: String, replacing range: NSRange?) { field.insertText(text, replacementRange: range ?? none) }
}

@main enum PaletteAppKit {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let frame = NSRect(x: 0, y: 0, width: 600, height: 170)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    let field = NSTextView(frame: frame)
    window.contentView = field
    field.isRichText = false
    let editor = AppKitEditor(field)
    let session = PaletteSession()
    session.activate(editor)
    var id = UUID()
    func send(_ op: IMKRequest.Operation, _ text: String = "", live: Bool = true) -> IMKReply {
      let req = IMKRequest(operation: op, session: id, pid: 101, bundle: editor.bundle, switchNow: live,
                           text: text, paletteSource: "com.apple.keylayout.ABC")
      var reply: IMKReply?
      session.dispatch(req, secure: false, current: { _, _ in nil }) { precondition(reply == nil); reply = $0 }
      let deadline = Date().addingTimeInterval(2)
      while reply == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
      guard let reply else { fatalError("Missing AppKit reply") }
      return reply
    }

    let prefix = "前📝", suffix = "后"
    let final = "今天天气很好，我们去公园散步。"
    var expected = prefix
    field.string = prefix + suffix
    field.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
    for round in 0..<12 {
      id = UUID()
      let live = round % 3 != 0
      precondition(send(.prepare, live: live).ok)
      if live {
        for draft in ["今天", "天气", "今天天气很好"] {
          let result = send(.preview, draft)
          precondition(result.ok && result.reason.isEmpty && field.string == expected + draft + suffix)
        }
      }
      if round % 3 == 1 {
        precondition(send(.restore).ok)
      } else {
        precondition(send(.commit, final).reason == "inserted")
        expected += final
      }
      precondition(!send(.commit, final).ok && field.string == expected + suffix)
      precondition(!field.hasMarkedText() && field.selectedRange() == NSRange(location: expected.utf16.count, length: 0))
      precondition(!window.isVisible && !window.isKeyWindow && !NSApp.isActive)
    }
    print("Palette: 12 consecutive offscreen NSTextView rounds, marked updates, cancellation and single delivery passed")

    // V2.1-PAL-12: losing the field (deactivateServer) takes the live text back from AppKit's own
    // text view: no mark, no text left.
    id = UUID()
    field.string = prefix + suffix
    field.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
    precondition(send(.prepare).ok && send(.preview, "今天天气").ok && field.hasMarkedText())
    session.deactivate(editor)
    precondition(!field.hasMarkedText() && field.string == prefix + suffix, "Left behind: \(field.string)")
    precondition(session.draftFate(id) == .removed)
    session.activate(editor)

    // V2.1-PAL-15: a selection is replaced, by the live text and by the final, as with 小飞鼠.
    for live in [true, false] {
      id = UUID()
      field.string = prefix + suffix
      field.setSelectedRange(NSRange(location: 0, length: prefix.utf16.count))
      precondition(send(.prepare, live: live).ok)
      if live { precondition(send(.preview, "今天").ok && field.string == "今天" + suffix) }
      precondition(send(.commit, final).reason == "inserted" && field.string == final + suffix, field.string)
    }
    // V2.1-PAL-21: a cancelled dictation over a selection puts the selected text back.
    id = UUID()
    field.string = prefix + suffix
    field.setSelectedRange(NSRange(location: 0, length: prefix.utf16.count))
    precondition(send(.prepare).ok && send(.preview, "今天").ok && field.string == "今天" + suffix)
    precondition(send(.restore).reason == "draft_cleared" && !field.hasMarkedText() && field.string == prefix + suffix, field.string)
    print("Palette: NSTextView loses the live text with the palette, a selection is replaced and put back on cancel")
  }
}
