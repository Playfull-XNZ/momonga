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

  private static func bare(_ key: String) -> String {
    key.trimmingCharacters(in: CharacterSet(charactersIn: "'\" "))
  }
}
