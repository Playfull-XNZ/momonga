import Foundation
import os

/// A word the person put right after a dictation misheard it.
struct CorrectedWord: Codable, Equatable, Sendable {
  var word: String
  var count: Int
  var lastUsed: Date
}

/// Words a person corrected with 小飞鼠 right after a dictation, kept as hints for later
/// dictations. They are only hints: a later result is never changed to them, because the old
/// text is right in other sentences.
///
/// The input method hands over the replaced pieces. This keeps a piece only if it fixes
/// something misheard, and stores the word that was meant.
@MainActor
final class CorrectedWords: ObservableObject {
  nonisolated static let limit = 200
  /// Longest word kept: the input method sends pieces of at most 32 characters.
  nonisolated static let longest = 32

  /// The words for dictation, most recently corrected first. Engines read it off the main actor.
  nonisolated static var hints: [String] { current.withLock { $0 } }
  private nonisolated static let current = OSAllocatedUnfairLock(initialState: [String]())

  /// Most recently corrected first.
  @Published private(set) var words: [CorrectedWord] = []
  let file: URL
  /// Whether the list may be written to disk. Off (history kept in memory only), it stays in memory.
  private let keepsFile: @MainActor () -> Bool
  /// Readings of the given texts that the 词库's phrase lists have.
  private let lookup: @Sendable (Set<String>) -> [String: String]
  var now: () -> Date = Date.init
  private var learning: Task<Void, Never>?

  init(file: URL, keepsFile: @escaping @MainActor () -> Bool,
       lookup: @escaping @Sendable (Set<String>) -> [String: String]) {
    self.file = file
    self.keepsFile = keepsFile
    self.lookup = lookup
    show(Self.load(file))
  }

  /// Learns from pieces the input method handed over. Looking words up reads the 词库's files, so
  /// it happens off the main actor; calls are handled in order.
  func learn(_ corrections: [IMKCorrection]) async {
    guard !corrections.isEmpty else { return }
    let previous = learning
    let lookup = self.lookup
    let task = Task {
      await previous?.value
      let meant = await Task.detached { corrections.compactMap { Self.meant($0, lookup: lookup) } }.value
      guard !meant.isEmpty else { return }
      add(meant)
    }
    learning = task
    await task.value
  }

  func forget(_ word: String) {
    let key = word.lowercased()
    guard words.contains(where: { $0.word.lowercased() == key }) else { return }
    show(words.filter { $0.word.lowercased() != key })
    save()
  }

  /// Clearing the history: the words came from what was said, so they go too.
  func clear() {
    show([])
    deleteFile()
  }

  /// Deleting the saved history keeps memory-only words until quit, as the history list does.
  func deleteFile() {
    if unlink(file.path) != 0 && errno != ENOENT { devLog("failure", "could not delete corrected words") }
  }

  /// Writes the list if memory-only mode allows it, such as after it was turned off again.
  func save() {
    guard keepsFile() else { return }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(words) else { return }
    // Created 0600 beside the file, then moved over it: never readable by others, never half written.
    let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
          rename(temporary.path, file.path) == 0 else {
      unlink(temporary.path)
      devLog("failure", "could not save corrected words")
      return
    }
  }

  private func add(_ meant: [String]) {
    var next = words
    let date = now()
    for word in meant {
      let key = word.lowercased()
      if let index = next.firstIndex(where: { $0.word.lowercased() == key }) {
        var entry = next.remove(at: index)
        entry.word = word
        entry.count += 1
        entry.lastUsed = date
        next.insert(entry, at: 0)
      } else {
        next.insert(CorrectedWord(word: word, count: 1, lastUsed: date), at: 0)
      }
    }
    show(Array(next.prefix(Self.limit)))
    devLog("dictation", "corrected words: \(meant.count) learned, \(words.count) kept")
    save()
  }

  private func show(_ next: [CorrectedWord]) {
    if next != words { words = next }
    Self.current.withLock { $0 = next.map(\.word) }
  }

  /// The saved words, most recent first. A broken or missing file is an empty list.
  static func load(_ file: URL) -> [CorrectedWord] {
    guard let data = try? Data(contentsOf: file) else { return [] }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    guard let saved = try? decoder.decode([CorrectedWord].self, from: data) else {
      devLog("failure", "corrected words file unreadable, starting empty")
      return []
    }
    var seen = Set<String>()
    let valid = saved.filter {
      $0.count > 0 && clean($0.word) == $0.word && seen.insert($0.word.lowercased()).inserted
    }
    return Array(valid.sorted { $0.lastUsed > $1.lastUsed }.prefix(limit))
  }

  // MARK: - Choosing the word

  /// The word the person meant, or nil when the piece is a change of mind rather than something
  /// misheard. `lookup` returns the readings the 词库's phrase lists have for the given texts.
  nonisolated static func meant(_ correction: IMKCorrection, lookup: (Set<String>) -> [String: String]) -> String? {
    let heard = correction.heard, typed = correction.typed
    guard !heard.isEmpty, !typed.isEmpty, heard != typed else { return nil }
    let around = candidates(correction)
    let found = lookup(Set(around).union(phrases(of: heard)).union(phrases(of: typed)))
    guard misheard(heard, typed, found: found) else { return nil }
    // The longest listed word that holds the whole change; the leftmost of equal ones.
    if let word = around.filter({ found[$0] != nil }).max(by: { $0.count < $1.count }) { return word }
    guard let word = clean(typed), word.count >= 2 else { return nil }
    return word
  }

  /// Whether `typed` fixes something misheard as `heard`: a side is Latin (「克劳德」 → Claude),
  /// or both sound the same or nearly, without tones and with the 模糊拼音 pairs counted as one.
  nonisolated static func misheard(_ heard: String, _ typed: String, found: [String: String]) -> Bool {
    if isLatin(heard) || isLatin(typed) { return true }
    guard heard.unicodeScalars.contains(where: isCJK), typed.unicodeScalars.contains(where: isCJK),
          let a = PersonalDictionary.reading(for: heard, found: found),
          let b = PersonalDictionary.reading(for: typed, found: found) else { return false }
    return soundAlike(a, b)
  }

  /// Two readings, syllables split by spaces, sound alike: as many syllables, each the same after
  /// the 模糊拼音 pairs or one letter apart, and at most half of them one letter apart.
  nonisolated static func soundAlike(_ a: String, _ b: String) -> Bool {
    let x = a.split(separator: " ").map { fuzzy(String($0)) }, y = b.split(separator: " ").map { fuzzy(String($0)) }
    guard !x.isEmpty, x.count == y.count else { return false }
    var near = 0
    for (p, q) in zip(x, y) where p != q {
      guard distance(p, q) == 1 else { return false }
      near += 1
    }
    return near * 2 <= x.count + 1
  }

  /// One spelling for both sides of every 模糊拼音 pair: zh, ch, sh as z, c, s; n and r as l;
  /// f as h; ang, eng, ing as an, en, in.
  nonisolated static func fuzzy(_ syllable: String) -> String {
    var s = syllable.replacingOccurrences(of: "ü", with: "v")
    if ["zh", "ch", "sh"].contains(where: s.hasPrefix) {
      s.remove(at: s.index(after: s.startIndex))
    } else if let first = s.first, "nrf".contains(first) {
      s = (first == "f" ? "h" : "l") + s.dropFirst()
    }
    if s.hasSuffix("ng") && !s.hasSuffix("ong") { s.removeLast() }
    return s
  }

  /// Runs of 2 to 8 characters of the corrected text that hold the whole typed piece.
  nonisolated static func candidates(_ correction: IMKCorrection) -> [String] {
    let characters = Array(correction.before + correction.typed + correction.after)
    let start = correction.before.count, end = start + correction.typed.count
    var result = [String]()
    for from in 0...start {
      for to in end...characters.count where (2...8).contains(to - from) {
        let run = String(characters[from..<to])
        if run.unicodeScalars.contains(where: isCJK) { result.append(run) }
      }
    }
    return result
  }

  /// The piece and every run of two or more characters inside it, for readings.
  private nonisolated static func phrases(of text: String) -> [String] {
    let characters = Array(text)
    guard characters.count >= 2 else { return [text] }
    var result = [String]()
    for from in characters.indices where from + 2 <= characters.count {
      for to in (from + 2)...min(from + 8, characters.count) { result.append(String(characters[from..<to])) }
    }
    return result
  }

  /// Letters of the Latin alphabet and no Chinese characters.
  nonisolated static func isLatin(_ text: String) -> Bool {
    text.unicodeScalars.contains { $0.isASCII && CharacterSet.letters.contains($0) } && !text.unicodeScalars.contains(where: isCJK)
  }

  /// The word as kept: no spaces or punctuation at its ends, nothing longer than `longest`.
  nonisolated static func clean(_ text: String) -> String? {
    let word = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols))
    return word.isEmpty || word.count > longest || word.contains(where: \.isNewline) ? nil : word
  }

  private nonisolated static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
    (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
      || (0x20000...0x3134F).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
  }

  private nonisolated static func distance(_ a: String, _ b: String) -> Int {
    let a = Array(a), b = Array(b)
    var row = Array(0...b.count)
    for i in a.indices {
      var diagonal = row[0]
      row[0] = i + 1
      for j in b.indices {
        let above = row[j + 1]
        row[j + 1] = min(above + 1, row[j] + 1, diagonal + (a[i] == b[j] ? 0 : 1))
        diagonal = above
      }
    }
    return row[b.count]
  }
}
