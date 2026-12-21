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

  private static func initial(_ a: String, _ b: String) -> [String] {
    ["fuzz/^\(a)([aeiouv])/\(b)$1/", "fuzz/^\(b)([aeiouv])/\(a)$1/"]
  }

  private static func final(_ a: String) -> [String] {
    ["fuzz/\(a)([7890]?)$/\(a)g$1/", "fuzz/\(a)g([7890]?)$/\(a)$1/"]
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
