import Foundation

/// 繁体 in 简体, for 长句增强's language model, which learned from 简体 alone. Only the copy of the
/// text before the cursor that goes to the model changes; dictation and the app keep the text.
///
/// Only text with a character that is never 简体 changes, so 简体 stays exactly as it is, also
/// where the system's Hant-Hans alone would change it: 俱乐部 to 具乐部, 大阪 to 大坂, 乾隆 to 干隆.
/// Text with kana or Hangul is Japanese or Korean, whose kanji and hanja are no 繁体, and stays
/// too. The rest goes through Hant-Hans, except for the characters below. Both lists hold every
/// character that Hant-Hans changes but that OpenCC's TSCharacters, the 繁→简 table librime ships,
/// does not always turn into another one (ICU of macOS 27.2).
enum SimplifiedText {
  /// What neither of librime's OpenCC tables turns into what Hant-Hans writes: variants and
  /// characters that 简体 writes the same, as in 俱乐部, 大阪, 摔跤 and 著名. They never change.
  private static let kept = Set("""
    㼆䬗䶧俱倣僇勗吢咷唚喨囍囓垵姊姪嬝尅嶴廻彞徬悳慇懃懮搆搥搧搨搾摀撚撢枒榖槖檝櫺欵歛毬氹沍濬灠燄燐燿牋瑯痀睪瞇砲硏\
    礡箎箝簆簷籐粧罣翺舖苎荳菓著蔴蠧袴貍賸跤跼踡蹧轝遯醼鉨銲鎗鑈関閧闘阨阪隄靷鞀韡韮餽鬀鬭鷈麤鼇鼈𰻞
    """.unicodeScalars)
  /// 简体 too (乾隆, 瞭望, 慰藉, 宫商角徵羽, the family name 於), so never a sign of 繁体. In text that
  /// has other 繁体 they change as Hant-Hans writes them (瞭解, 藉口), since there the 繁→简 table
  /// takes that first or the 简→繁 table (STCharacters) names them among its 繁体 forms.
  private static let alsoSimplified = Set("乾剋夥徵於暱瞭藉麽".unicodeScalars)
  private static let transform = StringTransform("Hant-Hans")

  /// `text` with its 繁体 in 简体, or `text` itself when there is none.
  static func of(_ text: String) -> String {
    var han = false
    for scalar in text.unicodeScalars {
      if isKanaOrHangul(scalar.value) { return text }
      if isHan(scalar.value) { han = true }
    }
    guard han, let changed = text.applyingTransform(transform, reverse: false), changed != text else { return text }
    // Hant-Hans writes one character for each.
    let before = Array(text.unicodeScalars), after = Array(changed.unicodeScalars)
    guard before.count == after.count else { return text }
    var result = String.UnicodeScalarView(), traditional = false
    for (old, new) in zip(before, after) {
      if old == new || kept.contains(old) {
        result.append(old)
      } else {
        if !alsoSimplified.contains(old) { traditional = true }
        result.append(new)
      }
    }
    return traditional ? String(result) : text
  }

  private static func isHan(_ v: UInt32) -> Bool {
    (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
      || (0x20000...0x3134F).contains(v)
  }

  /// Letters only: 繁体 text writes the middle dot ・ and the long mark ー too.
  private static func isKanaOrHangul(_ v: UInt32) -> Bool {
    (0x3041...0x3096).contains(v) || (0x30A1...0x30FA).contains(v) || (0x31F0...0x31FF).contains(v)
      || (0xFF66...0xFF6F).contains(v) || (0xFF71...0xFF9D).contains(v) || (0x1B000...0x1B16F).contains(v)
      || (0x1100...0x11FF).contains(v) || (0x3131...0x318E).contains(v) || (0xAC00...0xD7A3).contains(v)
  }
}
