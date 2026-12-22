import Foundation

/// What a new install starts with, the same in every 词库: Shift and Caps Lock commit the code
/// and switch to English, nine candidates a page, emoji on, and the backtick types 「·」.
/// Seeding only adds a setting a file doesn't have yet, so a choice already made stays.
enum RimeDefaults {
  typealias Edits = [(String, String?)]

  static let pageSize: (String, String?) = ("menu/page_size", "9")

  /// `default.custom.yaml`, which every scheme reads. Each key seeds on its own.
  static let keys: Edits = [
    ("ascii_composer/switch_key/Shift_L", "commit_code"),
    ("ascii_composer/switch_key/Shift_R", "commit_code"),
    ("ascii_composer/switch_key/Caps_Lock", "commit_code"),
    pageSize,
  ]

  /// `luna_pinyin_simp.custom.yaml`. The built-in pinyin otherwise starts a stroke lookup.
  /// It has no emoji data. 雾凇 already types 「·」 and shows emoji.
  static let bundledMiddleDot: Edits = [
    ("recognizer/patterns/reverse_lookup", "\"\""),
    ("'punctuator/half_shape/`'", "'·'"),
    ("'punctuator/full_shape/`'", "'·'"),
  ]

  /// `wanxiang.custom.yaml` when 万象 is installed for the first time.
  static func wanxiang(schema: String) -> [Edits] {
    [[("switches/@3/reset", "1")], wanxiangMiddleDot(true, alphabet: wanxiangAlphabet(custom: [:], schema: schema))]
  }

  /// 万象 spells with the backtick and starts its reverse lookup with it. 「·」 takes it out
  /// of both, which gives up that lookup.
  static func wanxiangMiddleDot(_ on: Bool, alphabet: String) -> Edits {
    let letters = alphabet.replacingOccurrences(of: "`", with: "") + (on ? "" : "`")
    let dot: String? = on ? "'·'" : nil
    return [("speller/alphabet", "'" + letters.replacingOccurrences(of: "'", with: "''") + "'"),
            ("'punctuator/half_shape/`'", dot),
            ("'punctuator/full_shape/`'", dot),
            ("recognizer/patterns/wanxiang_reverse", on ? "\"\"" : nil)]
  }

  /// The alphabet in effect: the user's patch, else the schema's, else the pinned release's.
  static func wanxiangAlphabet(custom: [String: String], schema: String) -> String {
    let raw = custom["speller/alphabet"] ?? RimePatchText.values(in: schema)["alphabet"]
      ?? "zyxwvutsrqponmlkjihgfedcbaZYXWVUTSRQPONMLKJIHGFEDCBA1234567890`;/\\"
    return YAMLScalar.unquote(raw.trimmingCharacters(in: .whitespaces))
  }

  /// Adds each group none of whose keys `text` sets yet, in the order given.
  static func seeding(_ groups: [Edits], into text: String) throws -> String {
    let present = Set(RimePatchText.values(in: text).keys.map(bare))
    let missing = groups.filter { $0.allSatisfy { !present.contains(bare($0.0)) } }.flatMap { $0 }
    // The writer puts each new key first, so hand it the last one first.
    return missing.isEmpty ? text : try RimePatchText.applying(missing.reversed(), to: text)
  }

  private static let off = "never  # Momonga"

  /// 万象 binds Shift+space to the next scheme, even with nothing typed. Momonga lists one
  /// scheme, so the key did nothing and never reached the app. This switches each such
  /// binding off and follows the schema when an update moves it. To keep the binding, set
  /// the same key yourself: a key Momonga didn't write stays as it is.
  static func freeingShiftSpace(in custom: String, schema: String) throws -> String {
    let keys = Set(RimePatchText.values(in: custom).keys.map(bare))
    // A list of the user's own replaces the schema's, so its positions mean something else.
    guard !keys.contains("key_binder"), !keys.contains("key_binder/bindings") else { return custom }
    let wanted = shiftSpaceBindings(in: schema).map { "key_binder/bindings/@\($0)" }
    let ours = custom.components(separatedBy: "\n").compactMap { line -> String? in
      let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
      guard line.hasPrefix(" "), text.hasPrefix("key_binder/bindings/@"), text.hasSuffix(": " + off) else { return nil }
      return String(text.dropLast(off.count + 2))
    }
    var edits: Edits = ours.filter { !wanted.contains(String($0.dropLast("/when".count))) }.map { ($0, nil) }
    for item in wanted where !keys.contains(where: { $0 == item || $0.hasPrefix(item + "/") }) {
      edits.append((item + "/when", off))
    }
    return edits.isEmpty ? custom : try RimePatchText.applying(edits, to: custom)
  }

  /// 万象's line for Momonga's filter (`MomongaFilter`), which puts two or more capitals first
  /// as typed (`EA` gives EA before EAR, EAT and EACH) and keeps deleted words off first place.
  /// A 词库 update leaves the line and the filter alone. 雾凇's schema, which Momonga writes,
  /// lists it itself. The built-in pinyin's file lists it too, for the list of learned words;
  /// that pinyin already commits capitals as typed. With 长句增强's language model, its filter goes
  /// in front of this one (`PinyinScheme.languageModelFilter`), so this one has the last word.
  static let filter = ("'engine/filters/@before 0'", "lua_filter@*momonga_filter  # Momonga")

  /// Adds `filter` once. A filter list or engine of the user's own stays as it is; the language
  /// model's line is Momonga's.
  static func listingFilter(in custom: String) throws -> String {
    let keys = Set(RimePatchText.values(in: custom).keys.map(bare)).subtracting([PinyinScheme.languageModelFilter])
    guard !keys.contains(where: { $0 == "engine" || $0.hasPrefix("engine/filters") }) else { return custom }
    return try RimePatchText.applying([filter], to: custom)
  }

  /// Positions in the schema's own `key_binder/bindings` list that select a scheme on Shift+space.
  static func shiftSpaceBindings(in schema: String) -> [Int] {
    let lines = schema.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    guard let start = lines.firstIndex(where: { YAMLScalar.withoutComment($0) == "key_binder:" }) else { return [] }
    var childIndent: Int?
    var listIndent: Int?
    var bindings: Int?
    var items: [String] = []
    for line in lines[(start + 1)...] {
      let text = YAMLScalar.withoutComment(line)
      if text.isEmpty { continue }
      let indent = line.prefix { $0 == " " }.count
      if indent == 0 { break }
      if childIndent == nil { childIndent = indent }
      if let list = listIndent {
        if indent == list, text.hasPrefix("-") { items.append(text) }
        else if indent > list { items[items.count - 1] += "," + text }
        else { break }
      } else if let key = bindings {
        guard indent >= key, text.hasPrefix("-") else { break }
        listIndent = indent
        items.append(text)
      } else if indent == childIndent, text == "bindings:" {
        bindings = indent
      }
    }
    return items.indices.filter { index in
      let fields = items[index].components(separatedBy: CharacterSet(charactersIn: "{},-"))
        .map { $0.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "")
                 .trimmingCharacters(in: .whitespaces) }
      return fields.contains("accept: Shift+space") && fields.contains { $0.hasPrefix("select:") }
    }
  }

  private static func bare(_ key: String) -> String {
    key.trimmingCharacters(in: CharacterSet(charactersIn: "'\" "))
  }
}
