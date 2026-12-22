import Foundation
import os

/// A word 小飞鼠 learned while the person typed, as the 词典 page lists it.
struct LearnedTerm: Identifiable, Equatable, Sendable {
  let word: String
  /// What the input method deletes: the user dictionary can hold the word more than once, such
  /// as 異軌征途 and 異軌徵途 for 异轨征途 in the built-in pinyin.
  let entries: [LearnedEntry]
  let commits: Int
  let weight: Double
  var id: String { word }
}

/// Chooses, from what the user dictionary learned, the words a person would call words. librime
/// also learns pieces it met on the way, such as 轨征 and 轨征途 for 异轨征途, whole sentences
/// and mistakes. A missing word is better than a silly one.
enum LearnedTerms {
  /// The words dictation uses as hints after the hand-made ones, most used first. Only in
  /// memory: the companion asks the input method again after each start.
  static var hints: [String] {
    get { current.withLock { $0 } }
    set { current.withLock { $0 = newValue } }
  }
  private static let current = OSAllocatedUnfairLock(initialState: [String]())

  /// Picked as a whole this often, a word made of other words counts: 火花科技, 云栖智能.
  static let compoundPicks = 3
  /// Anything else needs two picks: one is too often a sentence or a mistake picked once.
  static let picks = 2

  /// What marks a piece of a sentence rather than a name: particles and pronouns, which names
  /// don't contain (「你好啊」, 「我去了」), ...
  static let particles = Set("的了吗呢吧啊呀嘛哦么我你他她它们这那不没也都就还很太是把被给")
  /// ... and these as a word's first or last character, or left on their own after the split
  /// (「一组创意」, 「上午试验了」, 「与海豚」). Names keep 小, 老, 阿, 会 and 能 (读书会, 云栖智能).
  static let function = particles.union("一个在有和跟去来要说让得地着过又再才上下到对从为与于以及而且但并或将向往像")

  /// The words to list, most used first. `listed` tells which of the given texts the 词库's
  /// dictionaries have. Rules, in order:
  /// - 2 to 8 Chinese characters, picked as a whole at least `picks` times;
  /// - not in the 词库 and not among the hand-made words;
  /// - no particle or pronoun anywhere, and no `function` character at either end or left on
  ///   its own after the split (「我去了」, 「给我看」);
  /// - made of words the 词库 has, such as 今天下午开会 or 这个问题很重要: only if it is two or more
  ///   such words and nothing else, picked at least `compoundPicks` times;
  /// - not a piece of another listed word picked at least as often.
  static func choose(_ entries: [LearnedEntry], handMade: [String],
                     listed: (Set<String>) -> Set<String>) -> [LearnedTerm] {
    var groups = [String: [LearnedEntry]]()
    for entry in entries where entry.commits > 0 && isWord(entry.shown) {
      groups[entry.shown, default: []].append(entry)
    }
    let own = Set(handMade.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    var terms = groups.map { word, entries in
      LearnedTerm(word: word, entries: entries, commits: entries.reduce(0) { $0 + $1.commits },
                  weight: entries.map(\.weight).max() ?? 0)
    }.filter { $0.commits >= picks && !own.contains($0.word.lowercased()) }
    // Stored texts too: the built-in pinyin's dictionary is in traditional characters.
    var asked = Set<String>()
    for term in terms {
      for text in Set([term.word] + term.entries.map(\.text)) { asked.formUnion(pieces(of: text)) }
    }
    let known = asked.isEmpty ? [] : listed(asked)
    terms = terms.filter { term in
      let texts = Set([term.word] + term.entries.map(\.text))
      guard texts.isDisjoint(with: known) else { return false }
      let words = texts.map { split($0, known: known) }.min { $0.singles.count < $1.singles.count } ?? (0, [])
      guard !term.word.contains(where: particles.contains), !function.contains(term.word.first!),
            !function.contains(term.word.last!), !words.singles.contains(where: function.contains) else { return false }
      return words.words < 2 || (words.singles.isEmpty && term.commits >= compoundPicks)
    }
    return terms.filter { term in
      !terms.contains { $0.word.count > term.word.count && $0.word.contains(term.word) && $0.commits >= term.commits }
    }.sorted { ($0.weight, $1.word) > ($1.weight, $0.word) }
  }

  /// Which of `texts` a word list such as the built-in pinyin's `essay.txt` has: one word per
  /// line, then a tab and its weight.
  static func words(_ texts: Set<String>, inWordList file: URL) -> Set<String> {
    guard !texts.isEmpty, let list = try? String(contentsOf: file, encoding: .utf8) else { return [] }
    var found = Set<String>()
    list.enumerateLines { line, _ in
      let word = String(line.prefix { $0 != "\t" })
      if texts.contains(word) { found.insert(word) }
    }
    return found
  }

  /// 2 to 8 Chinese characters and nothing else.
  static func isWord(_ text: String) -> Bool {
    (2...8).contains(text.count) && text.unicodeScalars.allSatisfy {
      (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) || (0x20000...0x3134F).contains($0.value)
    }
  }

  /// Every run of two or more characters, the text included.
  private static func pieces(of text: String) -> [String] {
    let characters = Array(text)
    var result = [String]()
    for start in characters.indices {
      for end in (start + 2)...max(start + 2, characters.count) where end <= characters.count {
        result.append(String(characters[start..<end]))
      }
    }
    return result
  }

  /// The text as dictionary words of two or more characters and single characters, with as few
  /// single characters as can be, then as few parts. `singles`: the characters left on their own.
  static func split(_ text: String, known: Set<String>) -> (words: Int, singles: [Character]) {
    let characters = Array(text)
    // best[i]: the split of the first i characters.
    var best: [(parts: Int, words: Int, singles: [Character])?] = Array(repeating: nil, count: characters.count + 1)
    best[0] = (0, 0, [])
    for end in 1...max(characters.count, 1) where end <= characters.count {
      for start in 0..<end {
        guard let before = best[start] else { continue }
        let length = end - start
        guard length == 1 || known.contains(String(characters[start..<end])) else { continue }
        let next = (parts: before.parts + 1, words: before.words + (length == 1 ? 0 : 1),
                    singles: before.singles + (length == 1 ? [characters[start]] : []))
        if let current = best[end], (current.singles.count, current.parts) <= (next.singles.count, next.parts) { continue }
        best[end] = next
      }
    }
    let result = best[characters.count] ?? (0, 0, [])
    return (result.words, result.singles)
  }
}

/// One word of the 词典 page's 「学到的词」: corrected after a dictation, learned from typing, or both.
struct LearnedWord: Identifiable, Equatable {
  let word: String
  let corrected: Bool
  /// What typing learned, for deleting it in the input method too.
  let typed: LearnedTerm?
  var id: String { word.lowercased() }

  /// Corrected words first, most recent first, then the ones learned from typing, most used
  /// first. Each word once, and none that the dictionary already has.
  static func merged(corrected: [CorrectedWord], typed: [LearnedTerm], handMade: [String]) -> [LearnedWord] {
    var seen = Set(handMade.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    let byWord = Dictionary(typed.map { ($0.word.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
    var result = [LearnedWord]()
    for word in corrected.sorted(by: { $0.lastUsed > $1.lastUsed }) where seen.insert(word.word.lowercased()).inserted {
      result.append(LearnedWord(word: word.word, corrected: true, typed: byWord[word.word.lowercased()]))
    }
    for term in typed where seen.insert(term.word.lowercased()).inserted {
      result.append(LearnedWord(word: term.word, corrected: false, typed: term))
    }
    return result
  }
}

/// The 词典 page's list of learned words. The input method reads them each time and sends the
/// ~3,000 most used; the companion keeps them only in memory.
@MainActor
final class LearnedTermsModel: ObservableObject {
  /// Empty while the input method doesn't answer, or has nothing to show.
  @Published private(set) var terms: [LearnedTerm] = []
  var fetch: () async -> [LearnedEntry]? = { await IMKBridgeClient.learnedWords() }
  var delete: ([LearnedEntry]) async -> Bool = { await IMKBridgeClient.forgetLearned($0) }
  var listed: @Sendable (Set<String>) -> Set<String> = { RimeConfigManager.shared.listedPhrases($0) }
  private var refreshing: Task<Void, Never>?
  /// Words deleted while a refresh runs: it may have read the dictionary before the deletion.
  private var deletedDuringRefresh = Set<String>()
  private var keeping: Task<Void, Never>?
  /// The last choice and what it came from. Reading the 词库's dictionaries for the ~3,000 entries
  /// the input method sends takes about 0.2 s; an unchanged list, as most refreshes are, skips it.
  private var chosenBefore: (entries: [LearnedEntry], handMade: [String], chosen: [LearnedTerm])?

  /// Dictation's words stay current: shortly after launch, then every half hour.
  func keepCurrent(handMade: @escaping @MainActor () -> [String]) {
    keeping = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      while !Task.isCancelled, let self {
        await self.refresh(handMade: handMade())
        try? await Task.sleep(for: .seconds(30 * 60))
      }
    }
  }

  /// Asks the input method again. A failure hides the list and keeps dictation's last words.
  func refresh(handMade: [String]) async {
    if let refreshing { return await refreshing.value }
    let task = Task {
      defer {
        refreshing = nil
        deletedDuringRefresh = []
      }
      guard let entries = await fetch() else {
        terms = []
        return
      }
      let chosen: [LearnedTerm]
      if let before = chosenBefore, before.entries == entries, before.handMade == handMade {
        chosen = before.chosen
      } else {
        let listed = self.listed
        chosen = await Task.detached { LearnedTerms.choose(entries, handMade: handMade, listed: listed) }.value
        chosenBefore = (entries, handMade, chosen)
      }
      show(chosen.filter { !deletedDuringRefresh.contains($0.word) })
    }
    refreshing = task
    await task.value
  }

  /// A word added to the dictionary leaves this list.
  func handMadeChanged(_ handMade: [String]) {
    let own = Set(handMade.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
    if terms.contains(where: { own.contains($0.word.lowercased()) }) { show(terms.filter { !own.contains($0.word.lowercased()) }) }
  }

  /// Deletes at once; the list asks again if the input method couldn't.
  func forget(_ words: [LearnedTerm], handMade: [String]) async {
    let gone = Set(words.map(\.word))
    if refreshing != nil { deletedDuringRefresh.formUnion(gone) }
    show(terms.filter { !gone.contains($0.word) })
    var deleted = true
    // Batches stay well under the bridge's frame size.
    let entries = words.flatMap(\.entries)
    for start in stride(from: 0, to: entries.count, by: 200) {
      deleted = await delete(Array(entries[start..<min(start + 200, entries.count)])) && deleted
    }
    if !deleted { await refresh(handMade: handMade) }
  }

  private func show(_ next: [LearnedTerm]) {
    if next != terms { terms = next }
    LearnedTerms.hints = next.map(\.word)
  }
}
