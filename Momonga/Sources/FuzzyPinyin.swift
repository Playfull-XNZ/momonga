import Foundation

/// Compiled by Rime alongside the scheme's exact spellings and abbreviations.
enum FuzzyPinyinPair: String, CaseIterable, Sendable, Codable {
  case z = "z ↔ zh", c = "c ↔ ch", s = "s ↔ sh"
  case n = "n ↔ l", f = "f ↔ h", r = "r ↔ l"
  case an = "an ↔ ang", en = "en ↔ eng", inIng = "in ↔ ing"

  static let recommended: Set<Self> = [.z, .c, .s, .an, .en, .inIng]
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

  static func encode(_ pairs: Set<Self>) -> String? {
    guard !pairs.isEmpty else { return nil }
    let rules = allCases.filter(pairs.contains).flatMap(\.rules)
    return "['" + rules.joined(separator: "', '") + "']"
  }

  /// A pre-existing custom list belongs to the user even when some rules match.
  static func decode(_ value: String?) -> Set<Self>? {
    guard let value else { return [] }
    let pairs = Set(allCases.filter { value.contains($0.rules[0]) })
    return encode(pairs) == value ? pairs : nil
  }
}
