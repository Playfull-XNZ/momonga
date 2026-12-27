import Foundation

/// WebKit can accept a composition and undo it on a later event-loop turn.
/// Keep that host-specific cost off the keyboard and ordinary preview paths.
enum DictationHostPolicy {
  case standard, webKit

  init(target: String, client: String?) {
    self = target == "com.apple.Safari" || target == "com.apple.SafariTechnologyPreview"
      || client == "com.apple.WebKit.WebContent" ? .webKit : .standard
  }

  var acknowledgementDelay: TimeInterval {
    self == .webKit ? 0.025 : 0
  }
}

/// What a key pressed while dictated live text shows does, for the developer log too.
/// Only the class is ever recorded, never the key or its character.
enum LiveTextKey: String {
  /// Letters, digits, punctuation and Space.
  case type
  /// Backspace and Forward Delete.
  case edit
  /// Return and keypad Enter.
  case `return`
  /// Tab, the arrows, Home, End, Page Up and Page Down.
  case navigation
  /// Keys that neither type nor edit: F1 to F20, 🌐, volume, Help and any key without a character.
  case function
  /// A key with Command, Control or Option.
  case command
  case escape
}

/// A sent write can only be acknowledged or recovered by the user. Only the
/// first two cases permit finding another client before calling insertText.
enum DictationWrite: Equatable {
  case interrupted, notEditable
  case sent(Anchor)

  enum Phase { case mark, insert }

  /// What the editor shows after a write.
  enum Receipt: Equatable {
    case arrived
    /// The editor answers, and its answer shows the text is not there.
    case missing(String)
    /// The editor gives no usable answer, so nothing shows the text is missing.
    case unverified
    /// The field changed while reading, so nothing can be said.
    case interrupted

    var detail: String? {
      switch self {
      case .missing(let detail): detail
      case .interrupted: "target_changed"
      case .arrived, .unverified: nil
      }
    }
  }

  enum Anchor: Equatable {
    /// `before` is the editor's text in [start, start + size) read just before the write, nil when it gave none.
    case selection(start: Int, before: String? = nil)
    case document(length: Int)

    func receipt(
      by controller: SquirrelInputController, text: String, policy: DictationHostPolicy, current: () -> Bool
    ) -> Receipt {
      let size = text.utf16.count
      guard size > 0, current() else { return .interrupted }
      let mark = controller.dictationMarkedRange
      guard current() else { return .interrupted }
      if mark.location != NSNotFound && mark.length > 0 { return .missing("mark_remains") }
      switch self {
      case .selection(let start, let before):
        guard start >= 0, start < NSNotFound - size else { return .unverified }
        let caret = controller.dictationSelectedRange
        guard current() else { return .interrupted }
        if caret == NSRange(location: start, length: 0) {
          return Self.spanAtUnchangedCaret(by: controller, start: start, text: text, before: before, current: current)
        }
        // Code editors and terminals may move the caret elsewhere or not report it.
        guard caret == NSRange(location: start + size, length: 0) else { return .unverified }
        // A discarded preedit can leave the caret at exactly the expected end.
        // Only verify the submitted span, once, after the editor settled.
        guard policy == .webKit else { return .arrived }
        let shown = controller.dictationText(in: NSRange(location: start, length: size))
        guard current() else { return .interrupted }
        guard let shown else { return .unverified }
        return shown == text ? .arrived : .missing("span_mismatch")
      case .document(let before):
        guard before >= 0, before < NSNotFound - size else { return .unverified }
        let length = controller.dictationDocumentLength
        guard current() else { return .interrupted }
        return length == before + size ? .arrived : .unverified
      }
    }

    /// V2.1-PAL-48: some editors (飞书) report the caret short of the end after a write, so a short
    /// write reads as an unchanged caret. The text in [start, start + size) shows it arrived only when
    /// it differs before the write and equals the text after; anything else keeps the card.
    private static func spanAtUnchangedCaret(
      by controller: SquirrelInputController, start: Int, text: String, before: String?, current: () -> Bool
    ) -> Receipt {
      let size = text.utf16.count
      let started = DispatchTime.now().uptimeNanoseconds
      let shown = controller.dictationText(in: NSRange(location: start, length: size))
      let cost = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
      guard current() else { return .interrupted }
      if DeveloperLog.enabled {
        func describe(_ value: String?) -> String {
          value.map { "\($0.utf16.count) units, \($0 == text ? "equal" : "different")" } ?? "unreadable"
        }
        DeveloperLog.log("bridge", String(format: "receipt: caret unchanged; span before: %@, after: %@ (expected %d units, read %.1f ms)",
                                          describe(before), describe(shown), size, cost))
      }
      guard let before, before != text, shown == text else { return .missing("caret_unchanged") }
      return .arrived
    }
  }
}
