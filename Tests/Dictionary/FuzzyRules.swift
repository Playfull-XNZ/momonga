import Foundation

// Use the exact same algebra as the SwiftUI settings, including escaping.
//   fuzzy                          the list with every pair, after checking every combination
//   fuzzy patch PAIRS [correction] the list Momonga writes; PAIRS is "z,r" or "-"
//   fuzzy legacy ZIP SCHEMA        SCHEMA's header with upstream's whole speller section, as
//                                  installs before 拼音容错 became a setting wrote it
//   fuzzy regenerate SCHEMA        what Momonga makes of SCHEMA when it starts
//   fuzzy apply ice|wanxiang FILE [layout=L] [pairs=PAIRS] [correction] [traditional] [algebra=YAML]
//               [punct] [fullshape]
//                                  FILE with the spelling, 繁体字, 英文标点 and 全角字符 Momonga writes
//                                  for those choices; YAML is the installed wanxiang_algebra.yaml
//   fuzzy apply bundled FILE [punct] [fullshape]
//                                  the same for the built-in pinyin, which has only these two
//   fuzzy recompose FILE YAML      what Momonga makes of 万象's FILE when it starts or updates
//   fuzzy layouts ZIP              checks each 双拼 layout against upstream's own scheme in ZIP
//   fuzzy compiled BEFORE AFTER    checks that 万象's deployed schema AFTER is BEFORE without the
//                                  typo rules of its full pinyin, and the same otherwise
@main
enum FuzzyRules {
  static func main() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch arguments.first {
    case nil:
      check()
      checkSpelling()
      print("  \(FuzzyPinyinPair.patchKey): \(FuzzyPinyinPair.encode(Set(FuzzyPinyinPair.allCases))!)")
    case "patch":
      let pairs = pairs(arguments[1])
      let correction = arguments.count > 2 ? IcePinyin.correction : []
      if let value = FuzzyPinyinPair.encode(pairs, correction: correction) {
        print("  \(FuzzyPinyinPair.patchKey): \(value)")
      }
    case "legacy":
      let upstream = try extract(URL(fileURLWithPath: arguments[1]), ["rime_ice.schema.yaml"])["rime_ice.schema.yaml"]!
      let schema = try String(contentsOfFile: arguments[2], encoding: .utf8)
      guard let header = schema.range(of: "\nspeller:\n"), let speller = upstream.range(of: "\nspeller:\n") else { exit(1) }
      print(schema[..<header.lowerBound] + upstream[speller.lowerBound...], terminator: "")
    case "regenerate":
      let schema = try String(contentsOfFile: arguments[1], encoding: .utf8)
      guard let generated = IcePinyin.schema(from: schema), generated.removed == IcePinyin.correction else { exit(1) }
      try generated.text.write(toFile: arguments[1], atomically: true, encoding: .utf8)
    case "apply":
      try apply(target: arguments[1], file: arguments[2], options: Array(arguments.dropFirst(3)))
    case "recompose":
      let text = try String(contentsOfFile: arguments[1], encoding: .utf8)
      let algebra = try String(contentsOfFile: arguments[2], encoding: .utf8)
      try PinyinSpelling.recomposingWanxiang(text, algebra: algebra).write(toFile: arguments[1], atomically: true, encoding: .utf8)
    case "layouts":
      try checkLayouts(URL(fileURLWithPath: arguments[1]))
    case "compiled":
      let before = try String(contentsOfFile: arguments[1], encoding: .utf8).components(separatedBy: "\n")
      let after = try String(contentsOfFile: arguments[2], encoding: .utf8).components(separatedBy: "\n")
      let old = list(before, "speller", "algebra"), new = list(after, "speller", "algebra")
      guard let index = old.lastIndex(of: WanxiangAlgebra.toneless),
            Array(old[(index + 1)...]) == WanxiangAlgebra.correction else { exit(1) }
      var expected = old
      expected[index] = "erase/^$/"
      precondition(new == expected + [WanxiangAlgebra.toneless], "algebra")
      precondition(rest(before) == rest(after), "the rest")
      print("\(old.count) rules: the toneless rule moves from \(index + 1) to the end, after \(WanxiangAlgebra.correction.count) typo rules")
    default:
      exit(2)
    }
  }

  static func pairs(_ names: String) -> Set<FuzzyPinyinPair> {
    Set(names.split(separator: ",").compactMap { name in FuzzyPinyinPair.allCases.first { "\($0)" == name } })
  }

  static func extract(_ zip: URL, _ names: Set<String>) throws -> [String: String] {
    try UpdateArchive.verify(zip, size: IcePinyin.size, digest: IcePinyin.digest)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    _ = try UpdateArchive.extract(zip, to: dir, maxBytes: 64 << 20, maxEntries: 96) { names.contains($0) }
    var files: [String: String] = [:]
    for name in names {
      files[name] = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }
    return files
  }

  // The same edits Momonga's settings make, one 词库 file at a time. 万象's 拼音容错 is its
  // translator/enable_correction, which the settings write next to the spelling rules.
  static func apply(target: String, file: String, options: [String]) throws {
    var settings: [String: String] = [:]
    for option in options {
      let parts = option.split(separator: "=", maxSplits: 1).map(String.init)
      settings[parts[0]] = parts.count > 1 ? parts[1] : ""
    }
    guard let layout = PinyinLayout(rawValue: settings["layout"] ?? "full") else { exit(2) }
    let spelling = PinyinSpelling(layout: layout, pairs: pairs(settings["pairs"] ?? ""),
                                  correction: settings["correction"] != nil)
    let text = (try? String(contentsOfFile: file, encoding: .utf8)) ?? "patch:\n"
    let values = RimePatchText.values(in: text)
    let traditional: String? = settings["traditional"] != nil ? "1" : nil
    // Momonga writes 0 only over a 1 it wrote before; a new file has neither.
    func on(_ option: String, _ key: String) -> (String, String?) {
      (key, settings[option] != nil ? "1" : values[key] == nil ? nil : "0")
    }
    var edits: [(String, String?)]
    switch target {
    case "ice":
      edits = spelling.iceEdits(values) + [(TraditionalCharacters.iceKey, traditional),
                                           on("punct", TypingSwitches.asciiPunct), on("fullshape", TypingSwitches.iceFullShape)]
    case "wanxiang":
      let algebra = try settings["algebra"].map { try String(contentsOfFile: $0, encoding: .utf8) }
      edits = spelling.wanxiangEdits(values, fix: algebra.flatMap(WanxiangAlgebra.fixIndex))
        + [(PinyinSpelling.wanxiangCorrectionKey, spelling.correction ? "true" : nil),
           (TraditionalCharacters.wanxiangKey, traditional),
           on("punct", TypingSwitches.asciiPunct), on("fullshape", TypingSwitches.wanxiangFullShape)]
    case "bundled":
      edits = [on("punct", TypingSwitches.bundledAsciiPunct), on("fullshape", TypingSwitches.bundledFullShape)]
    default:
      exit(2)
    }
    edits = edits.filter { values[$0.0] != $0.1 }
    try RimePatchText.applying(edits, to: text).write(toFile: file, atomically: true, encoding: .utf8)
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
      // The same pairs in the forms 双拼 and 万象's fixed full-pinyin rules use.
      precondition(FuzzyPinyinPair.decode(layoutRules: FuzzyPinyinPair.layoutRules(selected)) == selected)
      precondition(FuzzyPinyinPair.decode(rules: FuzzyPinyinPair.rules(selected)) == selected)
      precondition(PinyinSpelling.rules(in: PinyinSpelling.list(FuzzyPinyinPair.layoutRules(selected)))
        == FuzzyPinyinPair.layoutRules(selected))
      if !selected.isEmpty {
        precondition(FuzzyPinyinPair.decode(layoutRules: FuzzyPinyinPair.rules(selected)) == nil)
        precondition(FuzzyPinyinPair.decode(layoutRules: FuzzyPinyinPair.layoutRules(selected) + ["derive/^x$/y/"]) == nil)
        precondition(FuzzyPinyinPair.decode(layoutRules: Array(FuzzyPinyinPair.layoutRules(selected).reversed())) == nil)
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

  // 拼音方式 with 模糊拼音 and 拼音容错 reads back from each 词库's file as written, from any earlier
  // choice, and writing it again changes nothing. Rules of the user's own read as nil.
  static func checkSpelling() {
    let all = Set(FuzzyPinyinPair.allCases)
    let sets: [Set<FuzzyPinyinPair>] = [[]] + FuzzyPinyinPair.allCases.map { [$0] } + [FuzzyPinyinPair.recommended, all]
    func written(_ text: String, _ edits: [(String, String?)]) -> String {
      edits.isEmpty ? text : try! RimePatchText.applying(edits, to: text)
    }
    func ice(_ spelling: PinyinSpelling, from text: String = "patch:\n") -> String {
      written(text, spelling.iceEdits(RimePatchText.values(in: text)))
    }
    func wanxiang(_ spelling: PinyinSpelling, fix: Int?, from text: String = "patch:\n") -> String {
      let values = RimePatchText.values(in: text)
      let correction: String? = spelling.correction ? "true" : nil
      let edits = spelling.wanxiangEdits(values, fix: fix)
        + (values[PinyinSpelling.wanxiangCorrectionKey] == correction ? [] : [(PinyinSpelling.wanxiangCorrectionKey, correction)])
      return written(text, edits)
    }
    // 万象's full-pinyin rules: a release whose toneless rule is at `index`, then the typo rules.
    func algebra(_ rules: [String]) -> String {
      "config_version: 1\nbase:\n  全拼:\n    __append:\n" + rules.map { "      - \($0)  # x\n" }.joined()
        + "  小鹤双拼:\n    __append:\n      - xform/^x$/y/\n"
    }
    func release(_ index: Int?) -> String? {
      index.map { algebra(Array(repeating: "derive/^x$/y/", count: $0) + [WanxiangAlgebra.toneless] + WanxiangAlgebra.correction) }
    }
    var spellings: [PinyinSpelling] = []
    for layout in PinyinLayout.allCases {
      for pairs in sets {
        for correction in [false, true] { spellings.append(PinyinSpelling(layout: layout, pairs: pairs, correction: correction)) }
      }
    }
    for spelling in spellings {
      let text = ice(spelling)
      let values = RimePatchText.values(in: text)
      precondition(PinyinSpelling.ice(values) == spelling, text)
      precondition(spelling.iceEdits(values).isEmpty)
      precondition((values[PinyinSpelling.alphabetKey] != nil) == spelling.layout.usesSemicolon)
      for fix in [nil, 24] {
        let text = wanxiang(spelling, fix: fix)
        let values = RimePatchText.values(in: text)
        let decoded = PinyinSpelling.wanxiang(values)
        precondition(decoded?.spelling == spelling, text)
        precondition(decoded?.fixed == (spelling.layout == .full && fix != nil && !spelling.correction))
        precondition(spelling.wanxiangEdits(values, fix: fix).isEmpty)
        // At the first start and after an update, the rules Momonga writes for that release.
        for other in [nil, 24, 30] {
          precondition(WanxiangAlgebra.fixIndex(in: release(other) ?? "") == other)
          precondition(try! PinyinSpelling.recomposingWanxiang(text, algebra: release(other))
            == wanxiang(spelling, fix: other, from: text))
        }
      }
      // Full pinyin without 模糊拼音 or 拼音容错 writes nothing to a new file, as before 双拼.
      if spelling == PinyinSpelling() {
        precondition(ice(spelling) == "patch:\n" && wanxiang(spelling, fix: nil) == "patch:\n")
      }
    }
    // From each layout to each other one, nothing of the earlier one is left.
    let pairs: Set<FuzzyPinyinPair> = [.z, .r, .an]
    for from in PinyinLayout.allCases {
      for to in PinyinLayout.allCases {
        let old = PinyinSpelling(layout: from, pairs: pairs, correction: true)
        let new = PinyinSpelling(layout: to, pairs: pairs, correction: false)
        precondition(ice(new, from: ice(old)) == ice(new))
        for fix in [nil, 24] {
          precondition(wanxiang(new, fix: fix, from: wanxiang(old, fix: fix)) == wanxiang(new, fix: fix))
        }
      }
    }
    // Other keys stay where they are, and an alphabet of the user's own stays unless the
    // layout needs the semicolon.
    let own = "patch:\n  speller/alphabet: abcdefghijklmnopqrstuvwxyz\n  menu/page_size: 7\n"
    for layout in PinyinLayout.allCases {
      let values = RimePatchText.values(in: ice(PinyinSpelling(layout: layout), from: own))
      precondition(values["menu/page_size"] == "7")
      precondition((values[PinyinSpelling.alphabetKey] == "abcdefghijklmnopqrstuvwxyz") == !layout.usesSemicolon)
      precondition(PinyinSpelling.ice(values)?.layout == layout)
    }
    // Rules of the user's own.
    let user = [
      "patch:\n  speller/algebra/+: ['derive/^x$/y/']\n",
      "patch:\n  speller/algebra: ['erase/^xx$/']\n",
      "patch:\n  speller/algebra: {__patch: ['wanxiang_algebra:/base/小鹤双拼', 'derive/^x$/y/']}\n",
      "patch:\n  speller/algebra: {__patch: [{__append: ['derive/^x$/y/']}, 'wanxiang_algebra:/base/小鹤双拼']}\n",
      "patch:\n  speller/algebra: {__patch: ['wanxiang_algebra:/base/全拼', {'@24': 'erase/^$/', __append: ['derive/^x$/y/']}]}\n",
      "patch:\n  speller/algebra: {__patch: ['wanxiang_algebra:/base/全拼']}\n",
    ]
    for text in user {
      let values = RimePatchText.values(in: text)
      precondition(PinyinSpelling.ice(values) == nil && PinyinSpelling.wanxiang(values) == nil, text)
      precondition(try! PinyinSpelling.recomposingWanxiang(text, algebra: nil) == text)
    }
    // A layout's rules with one changed, a different preedit or a stray saved choice.
    var flypy = ice(PinyinSpelling(layout: .flypy))
    flypy = flypy.replacingOccurrences(of: "xform/iu$/Ⓠ/", with: "xform/iu$/Q/")
    precondition(PinyinSpelling.ice(RimePatchText.values(in: flypy)) == nil)
    let preedit = written(ice(PinyinSpelling(layout: .flypy)), [(PinyinSpelling.preeditKey, "['xform/x/y/']")])
    precondition(PinyinSpelling.ice(RimePatchText.values(in: preedit)) == nil)
    let saved = written("patch:\n", [(PinyinSpelling.savedCorrectionKey, "true")])
    precondition(PinyinSpelling.ice(RimePatchText.values(in: saved)) == nil)
    // Where the toneless rule is, only when exactly the typo rules follow it.
    let head = ["erase/^xx$/", "derive/^([jqxy])u$/$1v/", WanxiangAlgebra.toneless, "derive/^x$/y/"]
    precondition(WanxiangAlgebra.fixIndex(in: algebra(head + [WanxiangAlgebra.toneless] + WanxiangAlgebra.correction)) == 4)
    precondition(WanxiangAlgebra.fixIndex(in: algebra(head + WanxiangAlgebra.correction)) == nil)
    precondition(WanxiangAlgebra.fixIndex(in: algebra(head + [WanxiangAlgebra.toneless] + WanxiangAlgebra.correction.dropLast())) == nil)
    precondition(WanxiangAlgebra.fixIndex(in: algebra(head + [WanxiangAlgebra.toneless] + WanxiangAlgebra.correction + ["derive/^x$/y/"])) == nil)
    precondition(WanxiangAlgebra.fixIndex(in: "base:\n  全拼: [a, b]\n") == nil)
    precondition(WanxiangAlgebra.fixIndex(in: "") == nil)
  }

  // Each 双拼 layout's rules and preedit format are upstream's, and the layouts that type with
  // the semicolon are the ones whose upstream alphabet has it.
  static func checkLayouts(_ zip: URL) throws {
    let names: [PinyinLayout: String] = [
      .flypy: "double_pinyin_flypy", .ziranma: "double_pinyin", .mspy: "double_pinyin_mspy",
      .sogou: "double_pinyin_sogou", .abc: "double_pinyin_abc", .ziguang: "double_pinyin_ziguang",
      .jiajia: "double_pinyin_jiajia",
    ]
    let files = try extract(zip, Set(names.values.map { $0 + ".schema.yaml" }))
    precondition(Set(names.keys) == Set(PinyinLayout.shuangpin))
    for layout in PinyinLayout.shuangpin {
      let name = names[layout]!
      let lines = files[name + ".schema.yaml"]!.components(separatedBy: "\n")
      let own = IcePinyin.layout(layout)!
      let algebra = list(lines, "speller", "algebra"), preedit = list(lines, "translator", "preedit_format")
      precondition(algebra == own.algebra, "\(layout) algebra")
      precondition(preedit == own.preedit, "\(layout) preedit")
      let alphabet = scalar(lines, "speller", "alphabet")
      precondition(alphabet == (layout.usesSemicolon ? PinyinSpelling.iceSemicolonAlphabet
                                  : PinyinSpelling.iceSemicolonAlphabet.replacingOccurrences(of: ";", with: "")),
                   "\(layout) alphabet")
      print("\(layout): \(algebra.count) rules, \(preedit.count) preedit rules")
    }
    precondition(IcePinyin.layout(.full) == nil)
  }

  // A block list under `top: key:`, as upstream writes them, without commented-out items.
  static func list(_ lines: [String], _ top: String, _ key: String) -> [String] {
    var items: [String] = [], section = "", inKey = false
    for line in lines {
      let text = YAMLScalar.withoutComment(line)
      if text.isEmpty { continue }
      let indent = line.prefix { $0 == " " }.count
      if indent == 0 { section = text; inKey = false; continue }
      guard section == top + ":" else { continue }
      if indent == 2 { inKey = text == key + ":"; continue }
      if inKey && text.hasPrefix("- ") { items.append(YAMLScalar.unquote(String(text.dropFirst(2)))) }
    }
    return items
  }

  // A deployed schema without its build record and speller/algebra.
  static func rest(_ lines: [String]) -> [String] {
    var section = "", inKey = false
    return lines.filter { line in
      let indent = line.prefix { $0 == " " }.count
      let text = line.trimmingCharacters(in: .whitespaces)
      if text.isEmpty { return true }
      if indent == 0 { section = text; inKey = false; return section != "__build_info:" }
      if section == "__build_info:" { return false }
      if section == "speller:" && indent == 2 { inKey = text == "algebra:" }
      return !(inKey && indent > 2)
    }
  }

  static func scalar(_ lines: [String], _ top: String, _ key: String) -> String? {
    var section = ""
    for line in lines {
      let text = YAMLScalar.withoutComment(line)
      if text.isEmpty { continue }
      let indent = line.prefix { $0 == " " }.count
      if indent == 0 { section = text; continue }
      if indent == 2 && section == top + ":" && text.hasPrefix(key + ":") {
        return YAMLScalar.unquote(String(text.dropFirst(key.count + 1)))
      }
    }
    return nil
  }
}
