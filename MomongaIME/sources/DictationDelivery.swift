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
    /// Read just before the write, nil when the editor gave none: `following` is the editor's text in
    /// [start, start + size), `preceding` in [start - size, start) (V2.1-PAL-48, V2.1-PAL-49).
    case selection(start: Int, following: String? = nil, preceding: String? = nil)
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
      case .selection(let start, let following, let preceding):
        guard start >= 0, start < NSNotFound - size else { return .unverified }
        let caret = controller.dictationSelectedRange
        guard current() else { return .interrupted }
        if caret == NSRange(location: start + size, length: 0) {
          // A discarded preedit can leave the caret at exactly the expected end.
          // Only verify the submitted span, once, after the editor settled.
          guard policy == .webKit else { return .arrived }
          let shown = controller.dictationText(in: NSRange(location: start, length: size))
          guard current() else { return .interrupted }
          guard let shown else { return .unverified }
          return shown == text ? .arrived : .missing("span_mismatch")
        }
        // An unchanged caret shows nothing arrived; code editors and terminals may move the caret
        // elsewhere or not report it. Either answer stands unless the field's text shows the write.
        let answer: Receipt = caret == NSRange(location: start, length: 0) ? .missing("caret_unchanged") : .unverified
        guard caret.length == 0, caret.location >= start, caret.location < start + size else { return answer }
        return Self.changed(by: controller, start: start, caret: caret.location, text: text,
                            following: following, preceding: preceding, current: current) ?? answer
      case .document(let before):
        guard before >= 0, before < NSNotFound - size else { return .unverified }
        let length = controller.dictationDocumentLength
        guard current() else { return .interrupted }
        return length == before + size ? .arrived : .unverified
      }
    }

    /// Some editors report the caret short of the written text's end: 飞书 after a one-character write,
    /// and with an empty composer also a start one unit too far, so the character lands before the
    /// reported start (test MacBook, 2.1.0 (57) and (58)). A range of the field whose text was not the
    /// dictation just before the write and is the dictation after it shows the write arrived: a lost write
    /// leaves every range as it was. Two ranges are checked, each against what the same range held before
    /// the write: the one starting where the write started (V2.1-PAL-48) and the one ending at the
    /// reported caret (V2.1-PAL-49). Compared in UTF-16 units. A range that can't be read before or
    /// after, or that already held the dictation, shows nothing; nil leaves the caret's answer.
    private static func changed(
      by controller: SquirrelInputController, start: Int, caret: Int, text: String,
      following: String?, preceding: String?, current: () -> Bool
    ) -> Receipt? {
      let units = Array(text.utf16), size = units.count, offset = caret - start
      let started = DispatchTime.now().uptimeNanoseconds
      let fromStart = controller.dictationText(in: NSRange(location: start, length: size)).map { Array($0.utf16) }
      guard current() else { return .interrupted }
      let followingUnits = following.map { Array($0.utf16) }
      // What [caret - size, caret) held before the write: the end of `preceding`, then the start of `following`.
      var toCaretBefore: [UInt16]?
      var toCaret: [UInt16]?
      if caret >= size, let p = preceding.map({ Array($0.utf16) }), p.count == size {
        if offset == 0 {
          toCaretBefore = p
        } else if let f = followingUnits, f.count >= offset {
          toCaretBefore = Array(p[offset...]) + Array(f[..<offset])
        }
        toCaret = controller.dictationText(in: NSRange(location: caret - size, length: size)).map { Array($0.utf16) }
        guard current() else { return .interrupted }
      }
      let cost = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
      func shows(_ before: [UInt16]?, _ after: [UInt16]?) -> Bool {
        guard let before, let after else { return false }
        return before != units && after == units
      }
      let arrived = shows(followingUnits, fromStart) || shows(toCaretBefore, toCaret)
      if DeveloperLog.enabled {
        func describe(_ value: [UInt16]?) -> String {
          value.map { "\($0.count) units, \($0 == units ? "equal" : "different")" } ?? "unreadable"
        }
        DeveloperLog.log("bridge", String(
          format: "receipt: caret at start+%d; from start before: %@, after: %@; to caret before: %@, after: %@ (expected %d units, read %.1f ms)",
          offset, describe(followingUnits), describe(fromStart), describe(toCaretBefore), describe(toCaret), size, cost))
      }
      return arrived ? .arrived : nil
    }
  }
}
