import Foundation

// Use the exact same algebra as the SwiftUI settings, including escaping.
//   fuzzy                          the list with every pair, after checking every combination
//   fuzzy patch PAIRS [correction] the list Momonga writes; PAIRS is "z,r" or "-"
//   fuzzy legacy ZIP SCHEMA        SCHEMA's header with upstream's whole speller section, as
//                                  installs before 拼音容错 became a setting wrote it
//   fuzzy regenerate SCHEMA        what Momonga makes of SCHEMA when it starts
@main
enum FuzzyRules {
  static func main() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch arguments.first {
    case nil:
      check()
      print("  \(FuzzyPinyinPair.patchKey): \(FuzzyPinyinPair.encode(Set(FuzzyPinyinPair.allCases))!)")
    case "patch":
      let pairs = Set(arguments[1].split(separator: ",").compactMap { name in
        FuzzyPinyinPair.allCases.first { "\($0)" == name }
      })
      let correction = arguments.count > 2 ? IcePinyin.correction : []
      if let value = FuzzyPinyinPair.encode(pairs, correction: correction) {
        print("  \(FuzzyPinyinPair.patchKey): \(value)")
      }
    case "legacy":
      let zip = URL(fileURLWithPath: arguments[1])
      try UpdateArchive.verify(zip, size: IcePinyin.size, digest: IcePinyin.digest)
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: dir) }
      _ = try UpdateArchive.extract(zip, to: dir, maxBytes: 64 << 20, maxEntries: 96) { $0 == "rime_ice.schema.yaml" }
      let upstream = try String(contentsOf: dir.appendingPathComponent("rime_ice.schema.yaml"), encoding: .utf8)
      let schema = try String(contentsOfFile: arguments[2], encoding: .utf8)
      guard let header = schema.range(of: "\nspeller:\n"), let speller = upstream.range(of: "\nspeller:\n") else { exit(1) }
      print(schema[..<header.lowerBound] + upstream[speller.lowerBound...], terminator: "")
    case "regenerate":
      let schema = try String(contentsOfFile: arguments[1], encoding: .utf8)
      guard let generated = IcePinyin.schema(from: schema), generated.removed == IcePinyin.correction else { exit(1) }
      try generated.text.write(toFile: arguments[1], atomically: true, encoding: .utf8)
    default:
      exit(2)
    }
  }

  // Every combination reads back as written, with and without 雾凇's typo rules in front.
  // A list Momonga did not write stays the user's.
  static func check() {
    let values = FuzzyPinyinPair.allCases
    let rules = IcePinyin.correction
    for mask in 0..<(1 << values.count) {
      let selected = Set(values.indices.compactMap { mask & (1 << $0) != 0 ? values[$0] : nil })
      let patch = FuzzyPinyinPair.encode(selected)
      precondition((patch == nil) == selected.isEmpty)
      let plain = FuzzyPinyinPair.decode(patch)
      precondition(plain?.pairs == selected && plain?.correction == false)
      precondition(FuzzyPinyinPair.decode(patch, correction: rules).map { $0.pairs == selected && !$0.correction } == true)
      let corrected = FuzzyPinyinPair.encode(selected, correction: rules)
      precondition(corrected?.hasPrefix("['" + rules[0] + "', ") == true)
      let decoded = FuzzyPinyinPair.decode(corrected, correction: rules)
      precondition(decoded?.pairs == selected && decoded?.correction == true)
      // Without the rules, as in 万象 and 基础拼音, the list is the user's.
      precondition(FuzzyPinyinPair.decode(corrected) == nil)
      if let patch {
        precondition(FuzzyPinyinPair.decode(String(patch.dropLast()) + ", 'derive/^x$/y/']", correction: rules) == nil)
      }
    }
    precondition(FuzzyPinyinPair.decode(FuzzyPinyinPair.encode([], correction: Array(rules.dropLast())), correction: rules) == nil)
    precondition(FuzzyPinyinPair.decode(FuzzyPinyinPair.encode([], correction: rules.reversed()), correction: rules) == nil)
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
      precondition(FuzzyPinyinPair.encode(pairs) == value)
      precondition(FuzzyPinyinPair.decode(value)?.pairs == pairs)
    }
    precondition(FuzzyPinyinPair.encode([.n, .r]) == "['fuzz/^n([aeiouv])/l$1/', 'fuzz/^l([aeiouv])/n$1/', "
      + "'fuzz/^r([aeiouv])/l$1/', 'fuzz/^l([aeiouv])/r$1/']")
  }
}
