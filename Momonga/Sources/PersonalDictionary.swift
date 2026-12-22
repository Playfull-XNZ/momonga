import Foundation

/// The personal words Momonga keeps for Pinyin in personal.dict.yaml.
///
/// Momonga writes only the lines between its two markers. Lines outside them are the user's
/// own: they stay as they are, and a word listed there wins over Momonga's copy. Inside the
/// block, readings after `setByUser` were typed by the user, so every sync keeps them.
enum PersonalDictionary {
  static let empty = "---\nname: personal\nversion: \"1\"\nsort: by_weight\n...\n"
  private static let begin = "# BEGIN SQUIRREL_APP_TERMS"
  private static let end = "# END SQUIRREL_APP_TERMS"
  private static let setByUser = "# READINGS SET BY THE USER"
  /// The longest phrase looked up when a word isn't in the dictionaries as a whole.
  private static let longestPhrase = 8

  struct Reading: Equatable, Sendable {
    let code: String
    let setByUser: Bool
  }

  /// Adds `personal` to the imports of a scheme's main dictionary.
  static func integrated(_ source: String, table: String = "personal") throws -> String {
    // Only the YAML header can contain imports. Never tokenize the dictionary body.
    let names = [table, "'\(table)'", "\"\(table)\""]
    var rest = source[...]
    var header: Substring?
    var inList = false
    var ended = false
    var imported = false
    var listIndent: Substring?
    while !rest.isEmpty {
      let line = rest.prefix { !$0.isNewline }
      if line.trimmingCharacters(in: .whitespaces) == "..." {
        ended = true
        break
      }
      guard line.endIndex < source.endIndex else { break }
      rest = source[source.index(after: line.endIndex)...]
      if line.hasPrefix("import_tables:") {
        guard header == nil else { throw CocoaError(.fileReadCorruptFile) }
        header = line
        inList = true
      } else if inList {
        let item = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
        if item.isEmpty { continue }
        guard item.hasPrefix("- ") else { inList = false; continue }
        listIndent = line.prefix { $0 == " " }
        let name = item.dropFirst().trimmingCharacters(in: .whitespaces)
        if names.contains(name) { imported = true }
      }
    }
    guard ended, let header else { throw CocoaError(.fileReadCorruptFile) }
    let field = header.dropFirst("import_tables:".count).prefix { $0 != "#" }
    let value = field.trimmingCharacters(in: .whitespaces)
    var result = source
    if value.isEmpty {
      if imported { return source }
      let newline = String(source[header.endIndex])
      result.insert(contentsOf: newline + (listIndent ?? "  ") + "- " + table, at: header.endIndex)
    } else {
      guard value.first == "[", value.last == "]", let end = field.lastIndex(of: "]") else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let items = value.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
      if items.split(separator: ",").contains(where: {
        names.contains($0.trimmingCharacters(in: .whitespaces))
      }) { return source }
      let separator = items.isEmpty || items.hasSuffix(",") ? "" : ", "
      result.insert(contentsOf: separator + table, at: end)
    }
    return result
  }

  // MARK: - Momonga's block

  private struct Block {
    var before: [String]
    var after: [String]
    var exists = false
    var words: [String] = []
    var readings: [String: Reading] = [:]
  }

  private static func block(in text: String) throws -> Block {
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }
    let marker = { (line: String) in line.trimmingCharacters(in: .whitespaces) }
    guard let start = lines.firstIndex(where: { marker($0) == begin }) else { return Block(before: lines, after: []) }
    guard let stop = lines[(start + 1)...].firstIndex(where: { marker($0) == end }) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    var block = Block(before: Array(lines[..<start]), after: Array(lines[(stop + 1)...]), exists: true)
    var typed = false
    for line in lines[(start + 1)..<stop] {
      if marker(line) == setByUser { typed = true; continue }
      let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard !line.hasPrefix("#"), fields.count >= 2, !fields[0].isEmpty, !fields[1].isEmpty else { continue }
      let word = String(fields[0])
      if block.readings[word] == nil { block.words.append(word) }
      if typed || block.readings[word] == nil { block.readings[word] = Reading(code: String(fields[1]), setByUser: typed) }
    }
    return block
  }

  /// The readings in Momonga's block, by word.
  static func readings(in text: String) -> [String: Reading] {
    (try? block(in: text))?.readings ?? [:]
  }

  /// The word as the dictionary stores it, or nil when it can't be stored.
  static func clean(_ term: String) -> String? {
    let word = term.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\t", with: " ")
    return word.isEmpty || word.contains(where: \.isNewline) ? nil : word
  }

  /// The dictionary with Momonga's block rewritten for `terms`.
  ///
  /// `changes` holds readings the user just typed, by word; a nil reading returns the word to
  /// the one from the dictionaries. `lookup` gets the phrases to look up and returns the
  /// readings it found. `count` is the number of words written.
  static func text(for terms: [String], existing: String?, changes: [String: String?] = [:],
                   lookup: (Set<String>) -> [String: String]) throws -> (text: String, count: Int) {
    let base = existing ?? empty
    let block = try block(in: base)
    var typed = block.readings.compactMapValues { $0.setByUser ? $0.code : nil }
    for (term, code) in changes {
      if let word = clean(term) { typed[word] = code }
    }
    let outside = words(in: block.before + block.after)
    var seen = Set<String>()
    let words = terms.compactMap(clean).filter { !outside.contains($0) && seen.insert($0).inserted }
    let found = lookup(Set(words.filter { typed[$0] == nil }.flatMap { phrases(of: $0) }))
    var looked = [String](), kept = [String]()
    for word in words {
      if let code = typed[word] {
        kept.append("\(word)\t\(code)\t1000")
      } else if let code = reading(for: word, found: found) {
        looked.append("\(word)\t\(code)\t1000")
      }
    }
    let entries = looked + (kept.isEmpty ? [] : [setByUser] + kept)
    if !block.exists && entries.isEmpty { return (base, 0) }
    let managed = entries.isEmpty ? [] : [begin] + entries + [end]
    return ((block.before + managed + block.after).joined(separator: "\n") + "\n", looked.count + kept.count)
  }

  /// The same words with their readings looked up again, for when a scheme's dictionaries arrive.
  static func refreshed(_ text: String, lookup: (Set<String>) -> [String: String]) throws -> String {
    try self.text(for: block(in: text).words, existing: text, lookup: lookup).text
  }

  // MARK: - Readings

  /// The reading the user typed, as the dictionary stores it. nil when it can't be one:
  /// a word written only in Chinese characters needs one syllable per character.
  static func reading(_ input: String, for term: String) -> String? {
    let syllables = syllables(in: input)
    guard !syllables.isEmpty else { return nil }
    let chinese = term.trimmingCharacters(in: .whitespacesAndNewlines)
    if chinese.allSatisfy({ $0.unicodeScalars.first.map(isCJK) ?? false }) && syllables.count != chinese.count {
      return nil
    }
    return syllables.joined(separator: " ")
  }

  /// The word itself and every phrase inside its runs of Chinese characters.
  private static func phrases(of word: String) -> [String] {
    guard word.unicodeScalars.contains(where: isCJK) else { return [] }
    var keys = [word]
    for (run, chinese) in runs(of: word) where chinese {
      let characters = Array(run)
      for start in characters.indices where start + 1 < characters.count {
        for length in 2...min(longestPhrase, characters.count - start) {
          keys.append(String(characters[start..<(start + length)]))
        }
      }
    }
    return keys
  }

  /// The whole word if a dictionary lists it, else the longest listed phrases from the left.
  /// Characters no listed phrase covers take their most common reading.
  static func reading(for word: String, found: [String: String]) -> String? {
    guard word.unicodeScalars.contains(where: isCJK) else {
      let code = (word.applyingTransform(.stripDiacritics, reverse: false) ?? word)
        .lowercased().filter { $0.isASCII && $0.isLetter }
      return code.isEmpty ? nil : code
    }
    if let whole = found[word] { return whole }
    var tokens = [String]()
    for (run, chinese) in runs(of: word) {
      guard chinese else {
        tokens += letters(in: run.applyingTransform(.stripDiacritics, reverse: false) ?? run)
        continue
      }
      let characters = Array(run)
      var unlisted = ""
      var start = 0
      while start < characters.count {
        let phrase = stride(from: min(longestPhrase, characters.count - start), to: 1, by: -1).lazy
          .compactMap { length in found[String(characters[start..<(start + length)])].map { (code: $0, length: length) } }
          .first
        if let phrase {
          tokens += transliterated(unlisted) + [phrase.code]
          unlisted = ""
          start += phrase.length
        } else {
          unlisted.append(characters[start])
          start += 1
        }
      }
      tokens += transliterated(unlisted)
    }
    let code = tokens.joined(separator: " ")
    return code.isEmpty ? nil : code
  }

  /// Readings of `texts` from Rime dictionary files. The first file that lists a text decides,
  /// and within a file its most frequent reading.
  static func readings(of texts: Set<String>, in files: [URL]) -> [String: String] {
    let wanted = Set(texts.map { Array($0.utf8) }.filter { $0.count >= 3 })
    guard !wanted.isEmpty else { return [:] }
    func lead(_ bytes: UnsafeRawPointer) -> UInt32 {
      UInt32(bytes.load(as: UInt8.self)) << 16 | UInt32(bytes.load(fromByteOffset: 1, as: UInt8.self)) << 8
        | UInt32(bytes.load(fromByteOffset: 2, as: UInt8.self))
    }
    let leads = Set(wanted.map { $0.withUnsafeBytes { lead($0.baseAddress!) } })
    var result = [String: String]()
    for file in files {
      guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { continue }
      var best = [[UInt8]: (code: String, weight: Double)]()
      data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        guard let start = raw.baseAddress else { return }
        let limit = start + raw.count
        var line = start
        var body = false
        while line < limit {
          let next = memchr(line, 10, limit - line).map { UnsafeRawPointer($0) } ?? limit
          defer { line = next + 1 }
          var length = next - line
          if length > 0 && line.load(fromByteOffset: length - 1, as: UInt8.self) == 13 { length -= 1 }
          guard body else {
            // Entries start after the YAML header ends with "...".
            body = length >= 3 && memcmp(line, "...", 3) == 0
              && (3..<length).allSatisfy { [32, 9].contains(line.load(fromByteOffset: $0, as: UInt8.self)) }
            continue
          }
          guard length >= 3, line.load(as: UInt8.self) != 35, let tab = memchr(line, 9, length) else { continue }
          let textLength = UnsafeRawPointer(tab) - line
          guard textLength >= 3, leads.contains(lead(line)) else { continue }
          let text = [UInt8](UnsafeRawBufferPointer(start: line, count: textLength))
          guard wanted.contains(text) else { continue }
          let fields = String(decoding: UnsafeRawBufferPointer(start: line, count: length), as: UTF8.self)
            .split(separator: "\t", omittingEmptySubsequences: false)
          let code = syllables(in: String(fields[1])).joined(separator: " ")
          let weight = fields.count > 2 ? Double(fields[2].trimmingCharacters(in: .whitespaces)) ?? 0 : 0
          if !code.isEmpty && weight > best[text]?.weight ?? -.infinity { best[text] = (code, weight) }
        }
      }
      for (text, entry) in best {
        let key = String(decoding: text, as: UTF8.self)
        if result[key] == nil { result[key] = entry.code }
      }
    }
    return result
  }

  // MARK: - Text helpers

  /// Lowercase syllables without tone marks, with ü written as v.
  private static func syllables(in pinyin: String) -> [String] {
    let scalars = Array(pinyin.decomposedStringWithCanonicalMapping.unicodeScalars)
    var plain = String.UnicodeScalarView()
    var index = 0
    while index < scalars.count {
      if scalars[index] == "u" || scalars[index] == "U", index + 1 < scalars.count, scalars[index + 1].value == 0x0308 {
        plain.append("v")
        index += 2
      } else {
        plain.append(scalars[index])
        index += 1
      }
    }
    let text = String(plain)
    return letters(in: text.applyingTransform(.stripDiacritics, reverse: false) ?? text)
  }

  private static func letters(in text: String) -> [String] {
    text.lowercased().unicodeScalars.split { !(97...122).contains($0.value) }.map { String($0) }
  }

  /// The most common reading of each character.
  private static func transliterated(_ chinese: String) -> [String] {
    chinese.isEmpty ? [] : syllables(in: chinese.applyingTransform(.toLatin, reverse: false) ?? chinese)
  }

  private static func runs(of word: String) -> [(text: String, chinese: Bool)] {
    var runs = [(text: String, chinese: Bool)]()
    for character in word {
      let chinese = character.unicodeScalars.first.map(isCJK) ?? false
      if runs.last?.chinese == chinese { runs[runs.count - 1].text.append(character) } else { runs.append((String(character), chinese)) }
    }
    return runs
  }

  private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0x20000...0x2A6DF, 0x2A700...0x2B73F, 0x2B740...0x2B81F,
         0x2B820...0x2CEAF, 0xF900...0xFAFF, 0x2F800...0x2FA1F:
      return true
    default:
      return false
    }
  }

  /// Words listed in dictionary lines outside Momonga's block.
  private static func words(in lines: [String]) -> Set<String> {
    var words = Set<String>()
    let first = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "..." }.map { $0 + 1 } ?? 0
    var header = false
    for line in lines[first...] {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed == "---" { header = true; continue }
      if trimmed == "..." { header = false; continue }
      if header || trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      if let word = trimmed.split(separator: "\t", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces), !word.isEmpty {
        words.insert(word)
      }
    }
    return words
  }
}
