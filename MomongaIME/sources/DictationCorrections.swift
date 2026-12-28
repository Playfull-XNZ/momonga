import Foundation

/// Follows the last dictation in its field until the person is done with it, and keeps the pieces
/// they replaced by typing with this input method: what the speech model most likely misheard.
///
/// The text is read back shortly after each change, while the field is still active, never at a
/// key: an app the person left may be busy or quitting. Done means leaving the field, the next
/// dictation, or two minutes; then the last read counts, or, if something changed after it or
/// the app gives nothing back, our own memory, which covers the most common case: Backspace from
/// the end, then typing something else. Pasting, undo and rewriting discard it.
/// Everything stays in memory until the next prepare reply takes it. Main thread only, driven by
/// `TextBeforeCursor`, which also decides about secure input.
final class DictationCorrections {
  static let window: TimeInterval = 120
  /// Longer dictations are not followed; their diff would cost too much at the end.
  static let longest = 400
  static let pendingLimit = 20

  var window = DictationCorrections.window
  var quiet: TimeInterval = 0.05
  var isSecure: () -> Bool = { false }

  private struct Followed {
    weak var owner: SquirrelInputController?
    let client: ObjectIdentifier?
    let text: String
    let start: Int?
    let serial: UInt64
    /// The document length once the insert finished, to tell how much the field grew since.
    var length = NSNotFound
    /// Everything typed with this input method since, the only text a correction may come from.
    var typed = ""
    /// Our own memory: Backspaces from the end before anything was typed, and what came after.
    var deleted = 0
    var retyped = ""
    var following = true
    var tainted = false
    /// The pieces the last read found, nil before one or where the app gives nothing back.
    var read: [IMKCorrection]?
    var changed = false
  }

  private var followed: Followed?
  private var serial: UInt64 = 0
  private var edits: UInt64 = 0
  private(set) var pending: [IMKCorrection] = []

  // MARK: Hooks

  func dictated(_ owner: SquirrelInputController, text: String, start: Int?) {
    finish()
    guard text.count <= Self.longest else { return }
    serial &+= 1
    let mark = serial
    followed = Followed(owner: owner, client: owner.dictationClientIdentity, text: text, start: start, serial: mark)
    DispatchQueue.main.asyncAfter(deadline: .now() + quiet) {
      // Never while the dictation's commit waits for its answer (V2.1-PAL-54).
      SquirrelDictationBridge.afterCommitReply { [weak self] in
        guard let self, self.followed?.serial == mark, let o = self.followed?.owner, !o.hasActiveComposition,
              o.dictationClientIdentity == self.followed?.client else { return }
        // Read before writing: the call runs the event loop, and a deactivation inside it uses
        // `followed` too. Assigning it directly holds that access during the call and crashes.
        let length = o.dictationDocumentLength
        guard self.followed?.serial == mark else { return }
        self.followed?.length = length
      }
    }
    scheduleEnd(mark, after: window)
  }

  func typed(_ owner: SquirrelInputController, _ text: String) {
    guard followed?.owner === owner else { return }
    followed!.typed += text
    if followed!.following { followed!.retyped += text }
    changed()
  }

  func backspace(_ owner: SquirrelInputController) {
    guard var f = followed, f.owner === owner, f.following else { return }
    if !f.retyped.isEmpty {
      f.retyped.removeLast()
    } else if f.deleted < f.text.count {
      f.deleted += 1
    } else {
      f.following = false
    }
    followed = f
    changed()
  }

  /// Any other change our own memory cannot follow. Pasting and undo bring in text nobody typed.
  func lost(tainted: Bool = false) {
    followed?.following = false
    if tainted { followed?.tainted = true }
    changed()
  }

  /// The person left the field.
  func left(_ owner: SquirrelInputController) {
    if followed?.owner === owner { finish() }
  }

  /// Secure input: nothing is kept.
  func drop() {
    followed = nil
    pending = []
  }

  /// For the next prepare reply: finish the dictation being followed and hand over every piece.
  func take() -> [IMKCorrection] {
    if isSecure() { drop(); return [] }
    finish()
    defer { pending = [] }
    return pending
  }

  // MARK: Internals

  private func scheduleEnd(_ mark: UInt64, after delay: TimeInterval) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, self.followed?.serial == mark else { return }
      // Never read while something is being composed; look again shortly.
      if self.followed?.owner?.hasActiveComposition == true { self.scheduleEnd(mark, after: 1); return }
      self.finish()
    }
  }

  /// Read back once things are quiet, while the field is the active one: `left` and `activated`
  /// finish it before another becomes active.
  private func changed() {
    guard followed != nil else { return }
    followed!.changed = true
    edits &+= 1
    scheduleRead(edits, after: quiet)
  }

  private func scheduleRead(_ mark: UInt64, after delay: TimeInterval) {
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, mark == self.edits, let f = self.followed, !f.tainted, !self.isSecure() else { return }
      // A word being composed comes in with a change of its own; look again if it doesn't.
      if f.owner?.hasActiveComposition == true { self.scheduleRead(mark, after: 1); return }
      let pieces = self.readBack(f)
      guard self.followed?.serial == f.serial, mark == self.edits else { return }
      self.followed?.read = pieces
      self.followed?.changed = false
    }
  }

  /// The field is gone or a new one became active: finish what is followed, without asking the app.
  func finish() {
    guard let f = followed else { return }
    followed = nil
    if isSecure() { drop(); return }
    guard !f.tainted else { return }
    let pieces = (f.changed ? nil : f.read) ?? ownMemory(f)
    pending = Array((pending + pieces).suffix(Self.pendingLimit))
  }

  /// What became of the dictation, as the app shows it now. nil when the app doesn't say.
  private func readBack(_ f: Followed) -> [IMKCorrection]? {
    guard let owner = f.owner, let start = f.start, start >= 0, f.length != NSNotFound,
          !owner.hasActiveComposition, owner.dictationClientIdentity == f.client else { return nil }
    let length = owner.dictationDocumentLength
    guard length != NSNotFound, length >= start else { return nil }
    let count = min(max(0, f.text.utf16.count + length - f.length), length - start, f.text.utf16.count + 200)
    guard count > 0, let now = owner.dictationText(in: NSRange(location: start, length: count)),
          now.utf16.count == count else { return nil }
    return Self.compare(heard: f.text, now: now, typed: f.typed)
  }

  /// Backspace from the end and typing something else, the one case we can follow ourselves.
  private func ownMemory(_ f: Followed) -> [IMKCorrection] {
    guard f.deleted > 0, !f.retyped.isEmpty else { return [] }
    let kept = String(f.text.dropLast(f.deleted))
    return Self.compare(heard: f.text, now: kept + f.retyped, typed: f.typed)
  }

  /// The replaced pieces between what was heard and what stands there now, each with up to four
  /// characters around it. Text added after the end is not a correction. More than three changes,
  /// or more than a third of the text, is rewriting and yields nothing; so does a piece that was
  /// not typed with this input method.
  static func compare(heard: String, now: String, typed: String) -> [IMKCorrection] {
    let a = Array(heard), b = Array(now)
    guard a != b, !a.isEmpty else { return [] }
    // Longest common subsequence, then the runs between matches.
    var table = [[UInt16]](repeating: [UInt16](repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in stride(from: a.count - 1, through: 0, by: -1) {
      for j in stride(from: b.count - 1, through: 0, by: -1) {
        table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
      }
    }
    var hunks: [(Range<Int>, Range<Int>)] = []
    var i = 0, j = 0, si = 0, sj = 0
    func close() { if si < i || sj < j { hunks.append((si..<i, sj..<j)) } }
    while i < a.count || j < b.count {
      if i < a.count, j < b.count, a[i] == b[j] {
        close()
        i += 1; j += 1; si = i; sj = j
      } else if j < b.count && (i == a.count || table[i][j + 1] >= table[i + 1][j]) {
        j += 1
      } else {
        i += 1
      }
    }
    close()
    // What was typed after the end of the dictation.
    if let last = hunks.last, last.0.isEmpty, last.0.lowerBound == a.count { hunks.removeLast() }
    // A fix of the last words runs into whatever was typed after it. Keep as many characters as
    // were replaced, or the Latin word that replaced them.
    if let (old, new) = hunks.last, old.upperBound == a.count, new.upperBound == b.count, new.count > old.count {
      let latin = b[new].prefix { $0.isASCII && ($0.isLetter || $0.isNumber) }.count
      hunks[hunks.count - 1].1 = new.lowerBound..<(new.lowerBound + max(old.count, latin))
    }
    let changed = hunks.reduce(0) { $0 + max($1.0.count, $1.1.count) }
    guard !hunks.isEmpty, hunks.count <= 3, changed * 3 <= a.count else { return [] }
    return hunks.compactMap { old, new in
      guard !old.isEmpty, !new.isEmpty, new.count <= 2 * old.count + 2 else { return nil }
      let piece = String(b[new])
      guard typed.contains(piece) else { return nil }
      return IMKCorrection(heard: String(a[old]), typed: piece,
                           before: String(b[max(0, new.lowerBound - 4)..<new.lowerBound]),
                           after: String(b[new.upperBound..<min(b.count, new.upperBound + 4)]))
    }
  }
}
