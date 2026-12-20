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
    print("  \(FuzzyPinyinPair.patchKey): \(FuzzyPinyinPair.encode(Set(values))!)")
  }
}
