import Foundation

/// Keep only the fields the user edited. Never copy one scheme's defaults into another.
struct TypingChanges: Codable, Equatable {
  let scheme: PinyinScheme?
  let bundled: Bool
  private(set) var left, right: AsciiSwitchAction?
  private(set) var fuzzy: Set<FuzzyPinyinPair>?
  private(set) var punctuation, emoji, correction: Bool?

  init(_ original: RimeSettingsSnapshot, _ draft: RimeSettingsSnapshot) {
    if case .scheme(let choice) = draft.target { scheme = choice } else { scheme = nil }
    bundled = draft.target == .bundled
    left = original.shiftLAction == draft.shiftLAction ? nil : draft.shiftLAction
    right = original.shiftRAction == draft.shiftRAction ? nil : draft.shiftRAction
    fuzzy = original.fuzzyPinyin == draft.fuzzyPinyin ? nil : draft.fuzzyPinyin
    punctuation = original.asciiPunctuation == draft.asciiPunctuation ? nil : draft.asciiPunctuation
    emoji = original.emojiEnabled == draft.emojiEnabled ? nil : draft.emojiEnabled
    correction = original.enableCorrection == draft.enableCorrection ? nil : draft.enableCorrection
  }

  // A later deployment supersedes only matching fields. Shift is shared by
  // both schemes, while punctuation, corrections and emoji are per scheme.
  func remaining(after newer: TypingChanges) -> Self? {
    var result = self
    if newer.left != nil { result.left = nil }
    if newer.right != nil { result.right = nil }
    if scheme == newer.scheme && bundled == newer.bundled {
      if newer.fuzzy != nil { result.fuzzy = nil }
      if newer.punctuation != nil { result.punctuation = nil }
      if newer.emoji != nil { result.emoji = nil }
      if newer.correction != nil { result.correction = nil }
    }
    if result.left == nil && result.right == nil && result.fuzzy == nil &&
       result.punctuation == nil && result.emoji == nil && result.correction == nil { return nil }
    return result
  }

  func applying(to current: RimeSettingsSnapshot) -> RimeSettingsSnapshot? {
    if let scheme, current.target != .scheme(scheme) { return nil }
    if bundled && current.target != .bundled { return nil }
    guard fuzzy == nil || current.canEditFuzzyPinyin else { return nil }
    var result = current
    if let left { result.shiftLAction = left }
    if let right { result.shiftRAction = right }
    if let fuzzy { result.fuzzyPinyin = fuzzy }
    if let punctuation { result.asciiPunctuation = punctuation }
    if let emoji { result.emojiEnabled = emoji }
    if let correction { result.enableCorrection = correction }
    return result
  }
}
