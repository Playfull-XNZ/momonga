import Foundation

/// Compiled by Rime alongside the scheme's exact spellings and abbreviations.
enum FuzzyPinyinPair: String, CaseIterable, Sendable, Codable {
  case z = "z ↔ zh", c = "c ↔ ch", s = "s ↔ sh"
  case n = "n ↔ l", f = "f ↔ h", r = "r ↔ l"
  case an = "an ↔ ang", en = "en ↔ eng", inIng = "in ↔ ing"

  static let recommended: Set<Self> = [.z, .c, .s, .an, .en, .inIng]
  /// The rules Momonga adds to the scheme's own: 雾凇's typo correction while it is on, then the
  /// fuzzy pairs. Both add to this one list, so they are written as one value.
  static let patchKey = "speller/algebra/+"

  private var rules: [String] {
    switch self {
    case .z: return Self.initial("z", "zh")
    case .c: return Self.initial("c", "ch")
    case .s: return Self.initial("s", "sh")
    case .n: return Self.initial("n", "l")
    case .f: return Self.initial("f", "h")
    case .r: return Self.initial("r", "l")
    case .an: return Self.final("an")
    case .en: return Self.final("en")
    case .inIng: return Self.final("in")
    }
  }

  /// The same pair for a 双拼 layout. It works on full pinyin before the layout turns syllables
  /// into keys, so it holds whichever keys a syllable ends up on. 万象 still spells with tone
  /// marks at that point, so a vowel may carry one.
  private var layoutRules: [String] {
    switch self {
    case .z: return Self.initial("z", "zh", vowel: Self.tonedVowel)
    case .c: return Self.initial("c", "ch", vowel: Self.tonedVowel)
    case .s: return Self.initial("s", "sh", vowel: Self.tonedVowel)
    case .n: return Self.initial("n", "l", vowel: Self.tonedVowel)
    case .f: return Self.initial("f", "h", vowel: Self.tonedVowel)
    case .r: return Self.initial("r", "l", vowel: Self.tonedVowel)
    case .an: return Self.tonedFinal("[aāáǎà]")
    case .en: return Self.tonedFinal("[eēéěè]")
    case .inIng: return Self.tonedFinal("[iīíǐì]")
    }
  }

  private static let tonedVowel = "[aāáǎàeēéěèiīíǐìoōóǒòuūúǔùüǖǘǚǜv]"

  private static func initial(_ a: String, _ b: String, vowel: String = "[aeiouv]") -> [String] {
    ["fuzz/^\(a)(\(vowel))/\(b)$1/", "fuzz/^\(b)(\(vowel))/\(a)$1/"]
  }

  private static func final(_ a: String) -> [String] {
    ["fuzz/\(a)([7890]?)$/\(a)g$1/", "fuzz/\(a)g([7890]?)$/\(a)$1/"]
  }

  private static func tonedFinal(_ vowel: String) -> [String] {
    ["fuzz/(\(vowel))n$/$1ng/", "fuzz/(\(vowel))ng$/$1n/"]
  }

  /// The rules that go before a 双拼 layout's own, in the order Momonga writes them.
  static func layoutRules(_ pairs: Set<Self>) -> [String] {
    allCases.filter(pairs.contains).flatMap(\.layoutRules)
  }

  /// The pairs `rules` holds, when Momonga wrote it for a 双拼 layout.
  static func decode(layoutRules rules: [String]) -> Set<Self>? {
    let pairs = Set(allCases.filter { rules.contains($0.layoutRules[0]) })
    return layoutRules(pairs) == rules ? pairs : nil
  }

  /// The rules that follow 万象's own for full pinyin, as the list has always held them.
  static func rules(_ pairs: Set<Self>) -> [String] {
    allCases.filter(pairs.contains).flatMap(\.rules)
  }

  /// The pairs `rules` holds, when Momonga wrote it for full pinyin.
  static func decode(rules: [String]) -> Set<Self>? {
    let pairs = Set(allCases.filter { rules.contains($0.rules[0]) })
    return Self.rules(pairs) == rules ? pairs : nil
  }

  /// `correction`: the scheme's typo rules, which go first, or none.
  static func encode(_ pairs: Set<Self>, correction: [String] = []) -> String? {
    let rules = correction + allCases.filter(pairs.contains).flatMap(\.rules)
    guard !rules.isEmpty else { return nil }
    return "['" + rules.joined(separator: "', '") + "']"
  }

  /// A pre-existing custom list belongs to the user even when some rules match. `correction`
  /// is true when the list starts with the scheme's typo rules.
  static func decode(_ value: String?, correction rules: [String] = []) -> (pairs: Set<Self>, correction: Bool)? {
    guard let value else { return ([], false) }
    let pairs = Set(allCases.filter { value.contains($0.rules[0]) })
    if encode(pairs) == value { return (pairs, false) }
    return !rules.isEmpty && encode(pairs, correction: rules) == value ? (pairs, true) : nil
  }
}
