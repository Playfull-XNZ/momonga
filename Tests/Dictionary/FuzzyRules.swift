// Use the exact same algebra as the SwiftUI settings, including escaping.
@main
enum FuzzyRules {
  static func main() {
    let values = FuzzyPinyinPair.allCases
    for mask in 0..<(1 << values.count) {
      let selected = Set(values.indices.compactMap { mask & (1 << $0) != 0 ? values[$0] : nil })
      let patch = FuzzyPinyinPair.encode(selected)
      precondition(FuzzyPinyinPair.decode(patch) == selected)
      precondition((patch == nil) == selected.isEmpty)
    }
    // r ↔ l came later. A list saved before it reads and writes exactly as it did.
    let earlier: [Set<FuzzyPinyinPair>: String] = [
      [.n]: "['fuzz/^n([aeiouv])/l$1/', 'fuzz/^l([aeiouv])/n$1/']",
      [.f, .an]: "['fuzz/^f([aeiouv])/h$1/', 'fuzz/^h([aeiouv])/f$1/', 'fuzz/an([7890]?)$/ang$1/', 'fuzz/ang([7890]?)$/an$1/']",
      FuzzyPinyinPair.recommended: "['fuzz/^z([aeiouv])/zh$1/', 'fuzz/^zh([aeiouv])/z$1/', 'fuzz/^c([aeiouv])/ch$1/', "
        + "'fuzz/^ch([aeiouv])/c$1/', 'fuzz/^s([aeiouv])/sh$1/', 'fuzz/^sh([aeiouv])/s$1/', 'fuzz/an([7890]?)$/ang$1/', "
        + "'fuzz/ang([7890]?)$/an$1/', 'fuzz/en([7890]?)$/eng$1/', 'fuzz/eng([7890]?)$/en$1/', 'fuzz/in([7890]?)$/ing$1/', "
        + "'fuzz/ing([7890]?)$/in$1/']",
    ]
    for (pairs, value) in earlier {
      precondition(FuzzyPinyinPair.encode(pairs) == value && FuzzyPinyinPair.decode(value) == pairs)
    }
    precondition(FuzzyPinyinPair.encode([.n, .r]) == "['fuzz/^n([aeiouv])/l$1/', 'fuzz/^l([aeiouv])/n$1/', "
      + "'fuzz/^r([aeiouv])/l$1/', 'fuzz/^l([aeiouv])/r$1/']")
    print("  \(FuzzyPinyinPair.patchKey): \(FuzzyPinyinPair.encode(Set(values))!)")
  }
}
