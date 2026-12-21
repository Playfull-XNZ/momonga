import Foundation

/// 拼音方式: full pinyin, or one of the seven 双拼 layouts both 词库 ship. It is one setting
/// for both 词库: Momonga writes it to 万象's and 雾凇's files, so switching keeps it. The
/// built-in pinyin stays full pinyin.
enum PinyinLayout: String, CaseIterable, Identifiable, Sendable, Codable {
  case full, flypy, ziranma, mspy, sogou, abc, ziguang, jiajia

  var id: String { rawValue }
  static let shuangpin = allCases.filter { $0 != .full }

  var title: String {
    switch self {
    case .full: return L("全拼", "Full Pinyin")
    case .flypy: return L("小鹤双拼", "Xiaohe Shuangpin")
    case .ziranma: return L("自然码双拼", "Ziranma Shuangpin")
    case .mspy: return L("微软双拼", "Microsoft Shuangpin")
    case .sogou: return L("搜狗双拼", "Sogou Shuangpin")
    case .abc: return L("智能ABC双拼", "Intelligent ABC Shuangpin")
    case .ziguang: return L("紫光双拼", "Ziguang Shuangpin")
    case .jiajia: return L("拼音加加双拼", "Pinyin Jiajia Shuangpin")
    }
  }

  /// 万象's rules for the layout: `wanxiang_algebra.yaml › base/<name>`.
  var wanxiangName: String {
    switch self {
    case .full: return "全拼"
    case .flypy: return "小鹤双拼"
    case .ziranma: return "自然码"
    case .mspy: return "微软双拼"
    case .sogou: return "搜狗双拼"
    case .abc: return "智能ABC"
    case .ziguang: return "紫光双拼"
    case .jiajia: return "拼音加加"
    }
  }

  /// 微软, 搜狗 and 紫光 type some finals with the semicolon, so 雾凇 takes it as a key there,
  /// as upstream's own schemes for them do. 万象's alphabet has it already.
  var usesSemicolon: Bool { self == .mspy || self == .sogou || self == .ziguang }
}

/// 繁体字: 雾凇's traditionalization switch, and the 通繁 state of 万象's [简体, 通繁, 港繁, 臺繁]
/// switch. Each starts on with the 词库 while the key is there; without it the 词库 has its own way.
enum TraditionalCharacters {
  static let iceKey = "switches/@2/reset"
  static let wanxiangKey = "switches/@7/reset"
}

/// 中文时使用英文标点 and 全角字符: librime's ascii_punct and full_shape switches, which each
/// 词库 lists in its own order. 万象: [ascii_mode, ascii_punct, full_shape, …]; 雾凇: [ascii_mode,
/// ascii_punct, 繁体, emoji, full_shape]; the built-in pinyin, 朙月拼音's [ascii_mode, full_shape,
/// 简繁, ascii_punct]. A switch starts on with the 词库 while its key says 1.
enum TypingSwitches {
  /// 万象 and 雾凇.
  static let asciiPunct = "switches/@1/reset"
  static let bundledAsciiPunct = "switches/@3/reset"
  static let wanxiangFullShape = "switches/@2/reset"
  static let iceFullShape = "switches/@4/reset"
  static let bundledFullShape = "switches/@1/reset"
}

/// The spelling rules Momonga writes into a 词库's file: the layout, the 模糊拼音 pairs and, in
/// 雾凇, 拼音容错's typo rules. Rules Momonga didn't write are the user's own. Reading them gives
/// nil, and Momonga leaves them alone until a layout is picked.
///
/// In full pinyin, Momonga's rules follow the 词库's own. A 双拼 layout turns full pinyin into
/// keys, so there 模糊拼音 goes before the layout's rules and works on full pinyin.
struct PinyinSpelling: Equatable, Sendable {
  var layout = PinyinLayout.full
  var pairs: Set<FuzzyPinyinPair> = []
  /// 雾凇's typo rules. A 双拼 layout has no use for them, so 雾凇's file keeps the choice for
  /// going back to full pinyin. 万象's 拼音容错 is its `translator/enable_correction`.
  var correction = false

  static let algebraKey = "speller/algebra"
  static let preeditKey = "translator/preedit_format"
  static let alphabetKey = "speller/alphabet"
  /// 雾凇's 拼音容错 while a 双拼 layout is in use. Nothing in the input method reads it.
  static let savedCorrectionKey = "momonga/correction"
  static let wanxiangCorrectionKey = "translator/enable_correction"
  /// 雾凇's alphabet with the semicolon, as upstream's 微软, 搜狗 and 紫光 schemes have it.
  static let iceSemicolonAlphabet = "zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA;`"

  // MARK: 雾凇

  /// The spelling in 雾凇's file, or nil when its rules are the user's own.
  static func ice(_ values: [String: String]) -> Self? {
    let ownAlphabet = values[alphabetKey].map(YAMLScalar.unquote) == iceSemicolonAlphabet
    let saved = values[savedCorrectionKey]
    guard let algebra = values[algebraKey] else {
      guard values[preeditKey] == nil, !ownAlphabet, saved == nil,
            let list = FuzzyPinyinPair.decode(values[FuzzyPinyinPair.patchKey], correction: IcePinyin.correction)
      else { return nil }
      return Self(pairs: list.pairs, correction: list.correction)
    }
    guard values[FuzzyPinyinPair.patchKey] == nil, saved == nil || saved == "true",
          let rules = Self.rules(in: algebra) else { return nil }
    for layout in PinyinLayout.shuangpin {
      guard let own = IcePinyin.layout(layout), rules.count >= own.algebra.count,
            Array(rules.suffix(own.algebra.count)) == own.algebra,
            let pairs = FuzzyPinyinPair.decode(layoutRules: Array(rules.dropLast(own.algebra.count))),
            values[preeditKey] == Self.list(own.preedit), ownAlphabet == layout.usesSemicolon
      else { continue }
      return Self(layout: layout, pairs: pairs, correction: saved == "true")
    }
    return nil
  }

  /// What turns 雾凇's file into this spelling, a key at a time. Only the keys that change.
  /// An alphabet of the user's own stays, unless a layout needs the semicolon.
  func iceEdits(_ values: [String: String]) -> [(String, String?)] {
    var keys: [(String, String?)]
    let alphabet = values[Self.alphabetKey]
    let ownAlphabet = alphabet.map(YAMLScalar.unquote) == Self.iceSemicolonAlphabet
    if let own = IcePinyin.layout(layout) {
      keys = [(FuzzyPinyinPair.patchKey, nil),
              (Self.algebraKey, Self.list(FuzzyPinyinPair.layoutRules(pairs) + own.algebra)),
              (Self.preeditKey, Self.list(own.preedit)),
              (Self.savedCorrectionKey, correction ? "true" : nil)]
      if layout.usesSemicolon { keys.append((Self.alphabetKey, Self.quoted(Self.iceSemicolonAlphabet))) }
    } else {
      keys = [(FuzzyPinyinPair.patchKey, FuzzyPinyinPair.encode(pairs, correction: correction ? IcePinyin.correction : [])),
              (Self.algebraKey, nil), (Self.preeditKey, nil), (Self.savedCorrectionKey, nil)]
    }
    if !layout.usesSemicolon && ownAlphabet { keys.append((Self.alphabetKey, nil)) }
    return keys.filter { values[$0.0] != $0.1 }
  }

  // MARK: 万象

  /// The spelling in 万象's file, or nil when its rules are the user's own. `fixed`: the
  /// full-pinyin rules leave out upstream's typo rules, as they do while 拼音容错 is off.
  static func wanxiang(_ values: [String: String]) -> (spelling: Self, fixed: Bool)? {
    let correction = values[wanxiangCorrectionKey] == "true"
    guard let algebra = values[algebraKey] else {
      guard let list = FuzzyPinyinPair.decode(values[FuzzyPinyinPair.patchKey]) else { return nil }
      return (Self(pairs: list.pairs, correction: correction), false)
    }
    guard values[FuzzyPinyinPair.patchKey] == nil else { return nil }
    let full = "{__patch: [" + reference(.full) + ", {'@"
    if algebra.hasPrefix(full) {
      // The position where upstream drops tones, then the rules that come after its own.
      let rest = algebra.dropFirst(full.count)
      let digits = rest.prefix { $0.isASCII && $0.isNumber }
      let middle = "': 'erase/^$/', __append: "
      guard !digits.isEmpty, rest.dropFirst(digits.count).hasPrefix(middle), algebra.hasSuffix("}]}"),
            let rules = Self.rules(in: String(rest.dropFirst(digits.count + middle.count).dropLast(3))),
            rules.first == WanxiangAlgebra.toneless,
            let pairs = FuzzyPinyinPair.decode(rules: Array(rules.dropFirst())) else { return nil }
      return (Self(pairs: pairs, correction: correction), true)
    }
    for layout in PinyinLayout.shuangpin {
      let start = "{__patch: [", end = reference(layout) + "]}"
      guard algebra.hasPrefix(start), algebra.hasSuffix(end) else { continue }
      let middle = algebra.dropFirst(start.count).dropLast(end.count)
      if middle.isEmpty { return (Self(layout: layout, correction: correction), false) }
      let open = "{__append: ", close = "}, "
      guard middle.hasPrefix(open), middle.hasSuffix(close),
            let rules = Self.rules(in: String(middle.dropFirst(open.count).dropLast(close.count))),
            !rules.isEmpty, let pairs = FuzzyPinyinPair.decode(layoutRules: rules) else { return nil }
      return (Self(layout: layout, pairs: pairs, correction: correction), false)
    }
    return nil
  }

  /// What turns 万象's file into this spelling, a key at a time. Only the keys that change;
  /// `translator/enable_correction` is written on its own. `fix`: where the installed full-pinyin
  /// rules drop tones (`WanxiangAlgebra.fixIndex`), or nil to keep upstream's rules as they are.
  func wanxiangEdits(_ values: [String: String], fix: Int?) -> [(String, String?)] {
    let keys: [(String, String?)]
    switch layout {
    case .full where fix != nil && !correction:
      // The rule that drops tones moves after upstream's typo rules, which then match nothing.
      let rules = [WanxiangAlgebra.toneless] + FuzzyPinyinPair.rules(pairs)
      keys = [(FuzzyPinyinPair.patchKey, nil),
              (Self.algebraKey, "{__patch: [" + Self.reference(.full) + ", {'@\(fix!)': 'erase/^$/', __append: "
                + Self.list(rules) + "}]}")]
    case .full:
      keys = [(FuzzyPinyinPair.patchKey, FuzzyPinyinPair.encode(pairs)), (Self.algebraKey, nil)]
    default:
      let rules = FuzzyPinyinPair.layoutRules(pairs)
      keys = [(FuzzyPinyinPair.patchKey, nil),
              (Self.algebraKey, "{__patch: [" + (rules.isEmpty ? "" : "{__append: " + Self.list(rules) + "}, ")
                + Self.reference(layout) + "]}")]
    }
    return keys.filter { values[$0.0] != $0.1 }
  }

  /// 万象's file with its spelling rules as Momonga writes them for `algebra`, the installed
  /// `wanxiang_algebra.yaml`, whose full-pinyin rules may have moved. A file with rules of the
  /// user's own comes back as it is.
  static func recomposingWanxiang(_ text: String, algebra: String?) throws -> String {
    let values = RimePatchText.values(in: text)
    guard let spelling = wanxiang(values)?.spelling else { return text }
    let edits = spelling.wanxiangEdits(values, fix: algebra.flatMap(WanxiangAlgebra.fixIndex))
    return edits.isEmpty ? text : try RimePatchText.applying(edits, to: text)
  }

  private static func reference(_ layout: PinyinLayout) -> String {
    "'wanxiang_algebra:/base/" + layout.wanxiangName + "'"
  }

  // MARK: Lists

  /// A one-line list of single-quoted rules, the form Momonga writes.
  static func list(_ rules: [String]) -> String {
    "[" + rules.map(quoted).joined(separator: ", ") + "]"
  }

  private static func quoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
  }

  /// The rules in a list written as `list` writes it, or nil for anything else.
  static func rules(in text: String) -> [String]? {
    var rules: [String] = []
    var rest = Substring(text)
    guard rest.first == "[" else { return nil }
    rest = rest.dropFirst()
    if rest == "]" { return [] }
    while true {
      guard rest.first == "'" else { return nil }
      rest = rest.dropFirst()
      var rule = ""
      while true {
        guard let ch = rest.first else { return nil }
        rest = rest.dropFirst()
        if ch != "'" { rule.append(ch); continue }
        guard rest.first == "'" else { break }
        rule.append("'")
        rest = rest.dropFirst()
      }
      rules.append(rule)
      if rest == "]" { return rules }
      guard rest.hasPrefix(", ") else { return nil }
      rest = rest.dropFirst(2)
    }
  }
}

/// 万象's full-pinyin rules, `wanxiang_algebra.yaml › base/全拼`, end with typo rules that read
/// some full-plus-initial input as swapped letters: 「sih 似乎」 becomes 「shi 是」. They only
/// match toneless spellings, which the rule just before them makes. With 拼音容错 off, Momonga
/// leaves a rule that does nothing in that place and adds the toneless rule after the typo
/// rules, so they no longer match. With it on, upstream's rules stay as they are.
enum WanxiangAlgebra {
  static let fileName = "wanxiang_algebra.yaml"
  static let toneless = #"derive/(.+)(\d)/$1/"#

  /// The typo rules after `toneless` in the pinned release, the active ones in their order.
  static let correction = [
    #"derive/([zcs])h(a|e|i|u|ai|ei|an|en|ou|uo|ua|un|ui|uan|uai|uang|ang|eng|ong)$/h$1$2/"#,
    #"derive/([zcs])h([aeiu])$/$1$2h/"#,
    #"derive/^([wghk])ai$/$1ia/"#,
    #"derive/([qjx])ia$/$1ai/"#,
    #"derive/([wtfghkz])ei$/$1ie/"#,
    #"derive/([jqx])ie$/$1ei/"#,
    #"derive/([rtypsdghklzcbnm])ao$/$1oa/"#,
    #"derive/([ypfm])ou$/$1uo/"#,
    #"derive/([wrtypsdfghklzcbnm])ang$/$1nag/"#,
    #"derive/([wrtypsdfghklzcbnm])ang$/$1agn/"#,
    #"derive/([wrtpsdfghklzcbnm])eng$/$1wng/"#,
    #"derive/([wrtpsdfghklzcbnm])eng$/$1neg/"#,
    #"derive/([wrtpsdfghklzcbnm])eng$/$1egn/"#,
    #"derive/([qtypdjlxbnm])ing$/$1nig/"#,
    #"derive/([qtypdjlxbnm])ing$/$1ign/"#,
    #"derive/([rtysdghklzcn])ong$/$1nog/"#,
    #"derive/([rtysdghklzcn])ong$/$1ogn/"#,
    #"derive/([qtpdjlxbnm])iao$/$1ioa/"#,
    #"derive/([qtpdjlxbnm])iao$/$1oia/"#,
    #"derive/([rtsghkzc])ui$/$1iu/"#,
    #"derive/([qjlxnm])iu$/$1ui/"#,
    #"derive/([qjlxn])iang$/$1aing/"#,
    #"derive/([qjlxn])iang$/$1inag/"#,
    #"derive/(g|k|h|zh|sh)ua$/$1au/"#,
    #"derive/(g|h|k|zh|ch|sh)uai$/$1aui/"#,
    #"derive/(g|h|k|zh|ch|sh)uai$/$1uia/"#,
    #"derive/([qrtysdghjklzxc])un$/$1nu/"#,
    #"derive/([nlyjqx])ue$/$1eu/"#,
    #"derive/(g|h|k|zh|ch|sh)uang$/$1aung/"#,
    #"derive/(g|h|k|zh|ch|sh)uang$/$1uagn/"#,
    #"derive/(g|h|k|zh|ch|sh)uang$/$1unag/"#,
    #"derive/(g|h|k|zh|ch|sh)uang$/$1augn/"#,
    #"derive/([jqx])iong$/$1inog/"#,
    #"derive/([jqx])iong$/$1oing/"#,
    #"derive/([jqx])iong$/$1iogn/"#,
    #"derive/([jqx])iong$/$1oign/"#,
    #"derive/ong$/on/"#,
    #"derive/([tl])eng$/$1en/"#,
  ]

  /// The position of `toneless` in `base/全拼` of an installed `wanxiang_algebra.yaml`, when
  /// exactly the typo rules above follow it. nil for anything else, such as a release that
  /// changed them: 拼音容错 then only switches librime's own correction, and typing keeps
  /// upstream's rules.
  static func fixIndex(in text: String) -> Int? {
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    var section: String?, node: String?
    var rules: [String] = []
    for line in lines {
      let text = YAMLScalar.withoutComment(line)
      if text.isEmpty { continue }
      let indent = line.prefix { $0 == " " }.count
      switch indent {
      case 0: section = text; node = nil
      case 2: node = section == "base:" ? text : nil
      default:
        guard node == "全拼:" else { continue }
        if indent == 4 { guard text == "__append:" else { return nil }; continue }
        guard text.hasPrefix("- ") else { return nil }
        rules.append(YAMLScalar.unquote(String(text.dropFirst(2))))
      }
    }
    guard let index = rules.lastIndex(of: toneless), Array(rules[(index + 1)...]) == correction else { return nil }
    return index
  }
}
