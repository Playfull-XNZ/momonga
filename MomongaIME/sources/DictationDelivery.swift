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

/// A sent write can only be acknowledged or recovered by the user. Only the
/// first two cases permit finding another client before calling insertText.
enum DictationWrite: Equatable {
  case interrupted, notEditable
  case sent(Anchor)

  enum Phase { case mark, insert }

  enum Anchor: Equatable {
    case selection(start: Int)
    case document(length: Int)

    func confirmed(
      by controller: SquirrelInputController, text: String, policy: DictationHostPolicy, current: () -> Bool
    ) -> Bool {
      let size = text.utf16.count
      guard size > 0, current() else { return false }
      let mark = controller.dictationMarkedRange
      guard current(), mark.location == NSNotFound || mark.length == 0 else { return false }
      switch self {
      case .selection(let start):
        guard start >= 0, start < NSNotFound - size else { return false }
        guard controller.dictationSelectedRange == NSRange(location: start + size, length: 0),
              current() else { return false }
        // A discarded preedit can leave the caret at exactly the expected end.
        // Only verify the submitted span, once, after the editor settled.
        guard policy == .webKit else { return true }
        let span = NSRange(location: start, length: size)
        return controller.matchesDictation(text, in: span) && current()
      case .document(let before):
        guard policy == .standard, before >= 0, before < NSNotFound - size else { return false }
        return controller.dictationDocumentLength == before + size && current()
      }
    }
  }
}
