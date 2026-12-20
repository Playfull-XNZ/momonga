import Foundation

/// The personal words Momonga keeps for Pinyin in personal.dict.yaml.
///
/// Momonga writes only the lines between its two markers. Lines outside them are the user's
/// own: they stay as they are, and a word listed there wins over Momonga's copy.
enum PersonalDictionary {
  static let empty = "---\nname: personal\nversion: \"1\"\nsort: by_weight\n...\n"
  private static let begin = "# BEGIN SQUIRREL_APP_TERMS"
  private static let end = "# END SQUIRREL_APP_TERMS"

  /// Adds `personal` to the imports of a scheme's main dictionary.
  static func integrated(_ source: String) throws -> String {
    // Only the YAML header can contain imports. Never tokenize the dictionary body.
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
        if ["personal", "'personal'", "\"personal\""].contains(name) { imported = true }
      }
    }
    guard ended, let header else { throw CocoaError(.fileReadCorruptFile) }
    let field = header.dropFirst("import_tables:".count).prefix { $0 != "#" }
    let value = field.trimmingCharacters(in: .whitespaces)
    var result = source
    if value.isEmpty {
      if imported { return source }
      let newline = String(source[header.endIndex])
      result.insert(contentsOf: newline + (listIndent ?? "  ") + "- personal", at: header.endIndex)
    } else {
      guard value.first == "[", value.last == "]", let end = field.lastIndex(of: "]") else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let items = value.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
      if items.split(separator: ",").contains(where: {
        ["personal", "'personal'", "\"personal\""].contains($0.trimmingCharacters(in: .whitespaces))
      }) { return source }
      let separator = items.isEmpty || items.hasSuffix(",") ? "" : ", "
      result.insert(contentsOf: separator + "personal", at: end)
    }
    return result
  }

  /// The dictionary with Momonga's block rewritten for `terms`. `count` is the number of words written.
  static func text(for terms: [String], existing existingOnDisk: String?) throws -> (text: String, count: Int) {
    let baseText = existingOnDisk ?? empty

    var rawLines = baseText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    if rawLines.last == "" {
      rawLines.removeLast()
    }

    let beginIdx = rawLines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == begin }
    let endIdx: Int? = beginIdx.flatMap { start in
      guard start + 1 < rawLines.count else { return nil }
      return rawLines[(start + 1)...].firstIndex { $0.trimmingCharacters(in: .whitespaces) == end }
    }

    let prefixLines: [String]
    let suffixLines: [String]
    let hasManagedBlock: Bool
    if let begin = beginIdx, let end = endIdx {
      prefixLines = Array(rawLines[..<begin])
      suffixLines = Array(rawLines[(end + 1)...])
      hasManagedBlock = true
    } else {
      prefixLines = rawLines
      suffixLines = []
      hasManagedBlock = false
    }

    let outsideWords = words(in: prefixLines + suffixLines)
    var seenManaged = Set<String>()
    var managedEntries: [String] = []

    for term in terms {
      let clean = term
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\t", with: " ")
      guard !clean.contains(where: \.isNewline), !clean.isEmpty, !outsideWords.contains(clean), !seenManaged.contains(clean) else { continue }
      guard let code = reading(for: clean) else { continue }
      seenManaged.insert(clean)
      managedEntries.append("\(clean)\t\(code)\t1000")
    }

    guard beginIdx == nil || endIdx != nil else { throw CocoaError(.fileReadCorruptFile) }
    if !hasManagedBlock && managedEntries.isEmpty { return (baseText, 0) }
    let block = managedEntries.isEmpty ? [] : [begin] + managedEntries + [end]
    return ((prefixLines + block + suffixLines).joined(separator: "\n") + "\n", managedEntries.count)
  }

  /// Words listed in dictionary lines outside Momonga's block.
  private static func words(in lines: [String]) -> Set<String> {
    var words = Set<String>()
    let startIdx: Int
    if let endMarker = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "..." }) {
      startIdx = endMarker + 1
    } else {
      startIdx = 0
    }
    var inFrontMatter = false
    for line in lines[startIdx...] {
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed == "---" {
        inFrontMatter = true
        continue
      }
      if trimmed == "..." {
        inFrontMatter = false
        continue
      }
      if inFrontMatter || trimmed.isEmpty || trimmed.hasPrefix("#") {
        continue
      }
      if let first = trimmed.split(separator: "\t", maxSplits: 1).first {
        let word = String(first).trimmingCharacters(in: .whitespaces)
        if !word.isEmpty {
          words.insert(word)
        }
      }
    }
    return words
  }

  private static func isCJK(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    return (0x4E00...0x9FFF).contains(v)
      || (0x3400...0x4DBF).contains(v)
      || (0x20000...0x2A6DF).contains(v)
      || (0x2A700...0x2B73F).contains(v)
      || (0x2B740...0x2B81F).contains(v)
      || (0x2B820...0x2CEAF).contains(v)
      || (0xF900...0xFAFF).contains(v)
      || (0x2F800...0x2FA1F).contains(v)
  }

  private static func reading(for term: String) -> String? {
    let hasCJK = term.unicodeScalars.contains(where: isCJK)
    if !hasCJK {
      // Pure ASCII / Latin terms: strip diacritics and keep lowercase ASCII letters (e.g. ChatGPT -> chatgpt, Café -> cafe).
      let base = term.applyingTransform(.stripDiacritics, reverse: false) ?? term
      let code = base.lowercased().filter { $0.isASCII && $0.isLetter }
      return code.isEmpty ? nil : code
    }

    // Chinese or mixed Chinese+English terms: segment contiguous CJK vs non-CJK runs so
    // CJK syllables and ASCII tokens are cleanly space-separated with only lowercase [a-z].
    var tokens: [String] = []
    var segment = ""
    var segmentIsCJK: Bool? = nil

    func flushSegment() {
      guard !segment.isEmpty, let isCJK = segmentIsCJK else { return }
      let converted: String
      if isCJK {
        let latin = segment.applyingTransform(.toLatin, reverse: false) ?? segment
        // Normalize Mandarin ü (NFD `u` + U+0308 + optional tone mark) to Rime's `v` at the scalar level before stripping tones.
        let scalars = Array(latin.decomposedStringWithCanonicalMapping.unicodeScalars)
        var vScalars = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
          if (scalars[i] == "u" || scalars[i] == "U"),
             i + 1 < scalars.count, scalars[i + 1].value == 0x0308 {
            vScalars.append("v")
            i += 2
          } else {
            vScalars.append(scalars[i])
            i += 1
          }
        }
        let vNormalized = String(vScalars)
        converted = vNormalized.applyingTransform(.stripDiacritics, reverse: false) ?? vNormalized
      } else {
        converted = segment.applyingTransform(.stripDiacritics, reverse: false) ?? segment
      }

      var current = ""
      for scalar in converted.lowercased().unicodeScalars {
        if scalar.value >= 97 && scalar.value <= 122 {
          current.unicodeScalars.append(scalar)
        } else if !current.isEmpty {
          tokens.append(current)
          current = ""
        }
      }
      if !current.isEmpty {
        tokens.append(current)
      }
      segment = ""
    }

    for scalar in term.unicodeScalars {
      let cjk = isCJK(scalar)
      if let prev = segmentIsCJK, prev != cjk {
        flushSegment()
      }
      segmentIsCJK = cjk
      segment.unicodeScalars.append(scalar)
    }
    flushSegment()

    let code = tokens.joined(separator: " ")
    return code.isEmpty ? nil : code
  }
}
