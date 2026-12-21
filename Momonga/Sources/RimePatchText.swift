import Foundation

/// Line-preserving edits to Rime `*.custom.yaml` files. Only the keys being changed
/// are rewritten. Comments, keys Momonga doesn't know and other top-level maps stay
/// exactly as the user wrote them.
enum RimePatchText {
  static func isPatchHeaderLine(_ line: String) -> Bool {
    guard line.hasPrefix("patch:") else { return false }
    let rest = line.dropFirst("patch:".count).trimmingCharacters(in: .whitespaces)
    return rest.isEmpty || rest.hasPrefix("#")
  }

  static func isEmptyPatchHeaderLine(_ line: String) -> Bool {
    guard line.hasPrefix("patch:") else { return false }
    let rest = YAMLScalar.withoutComment(String(line.dropFirst("patch:".count)))
    return rest == "{}"
  }

  /// Detects existing child indentation under `patch:` (e.g. 2 or 4 spaces), defaulting to 2 spaces.
  static func patchChildIndent(in lines: [String]) -> String {
    guard let patchIdx = lines.firstIndex(where: { isPatchHeaderLine($0) }) else { return "  " }
    for idx in lines.indices.dropFirst(patchIdx + 1) {
      let line = lines[idx]
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
      let spaces = line.prefix { $0 == " " }.count
      if spaces == 0 { break }
      return String(repeating: " ", count: spaces)
    }
    return "  "
  }

  private static func patchBlockRange(in lines: [String]) -> Range<Int>? {
    guard let patchIdx = lines.firstIndex(where: { isPatchHeaderLine($0) }) else { return nil }
    let start = patchIdx + 1
    for i in start..<lines.count {
      let line = lines[i]
      if line.hasPrefix(" ") || line.hasPrefix("\t") { continue }
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if !trimmed.isEmpty && !trimmed.hasPrefix("#") { return start..<i }
    }
    return start..<lines.count
  }

  // Rime accepts slash paths and nested patch maps, including additive maps.
  // Never interpret a field inside a preset or an unrelated map as active.
  private struct PatchKeys {
    static let maps: Set<String> = ["style", "style/+", "menu", "menu/+", "status_icon", "status_icon/+"]
    private var section: String?
    private var childIndent: Int?

    mutating func resolve(_ raw: String, value: Substring) -> String {
      if raw.hasPrefix("app_options/") { section = nil; return raw }
      let indent = raw.prefix(while: { $0 == " " }).count
      let name = raw.dropFirst(indent)
      if name.isEmpty || name.first == "#" { return raw }
      if indent > 0 && section == nil { return raw }
      let key = name.trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
      if indent == 0 {
        section = nil
        childIndent = nil
        if Self.maps.contains(key) {
          let tail = value.drop(while: { $0.isWhitespace })
          if tail.isEmpty || tail.first == "#" { section = String(key.prefix { $0 != "/" }) }
          return key
        }
        if key == FuzzyPinyinPair.patchKey || key.hasPrefix("switches/@") { return key }
        if key.hasPrefix("style/") || key == "menu/page_size" ||
            key == "status_icon/show" || key == "show_notifications_when" { return key }
      } else if let section {
        if childIndent == nil { childIndent = indent }
        if indent == childIndent { return section + "/" + key }
      }
      return raw
    }
  }

  static func asciiApps(in text: String) -> [String] {
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    guard let range = patchBlockRange(in: lines) else { return [] }
    let indent = patchChildIndent(in: lines)
    var apps = Set<String>()
    for line in lines[range] where line.hasPrefix(indent) {
      let raw = line.dropFirst(indent.count)
      guard raw.first != " ", let colon = raw.firstIndex(of: ":"),
            let (id, enabled) = asciiMode(String(raw[..<colon]), raw[raw.index(after: colon)...]) else { continue }
      if enabled { apps.insert(id) } else { apps.remove(id) }
    }
    return apps.sorted()
  }

  static func values(in text: String) -> [String: String] {
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    let range = patchBlockRange(in: lines)
    let indent = range == nil ? " " : patchChildIndent(in: lines)
    var values = [String: String]()
    var paths = PatchKeys()
    for index in range ?? lines.indices {
      let line = lines[index]
      guard line.hasPrefix(indent), let colon = line.firstIndex(of: ":") else { continue }
      let key = String(line[..<colon].dropFirst(indent.count))
      // Patch assignments use last-write wins. A plain schema uses the first nested match.
      let name = range == nil ? String(key.drop(while: { $0.isWhitespace }))
        : paths.resolve(key, value: line[line.index(after: colon)...])
      if name.isEmpty || name.first == " " || name.first == "#" { continue }
      if range == nil && values[name] != nil { continue }
      values[name] = YAMLScalar.withoutComment(String(line[line.index(after: colon)...]))
    }
    return values
  }

  // Apply a transaction in one pass, preserving the first occurrence of a key and
  // the insertion order produced by prepending each missing key to the map.
  static func applying(_ changes: [(String, String?)], to text: String, asciiApps: [String]? = nil) throws -> String {
    let edits = Dictionary(uniqueKeysWithValues: changes)
    let editsMenu = edits.keys.contains("menu/page_size")
    let newline = (editsMenu || asciiApps != nil) && text.contains("\r\n") ? "\r\n" : "\n"
    var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    // Appending a second patch key can silently shadow the user's entire map.
    let headers = lines.filter { $0.hasPrefix("patch:") || $0.hasPrefix("\"patch\":") || $0.hasPrefix("'patch':") }
    guard headers.count <= 1, headers.allSatisfy({ isPatchHeaderLine($0) || isEmptyPatchHeaderLine($0) }) else {
      throw CocoaError(.fileReadCorruptFile)
    }
    if let empty = lines.firstIndex(where: isEmptyPatchHeaderLine) {
      let suffix = lines[empty].drop(while: { $0 != "#" })
      lines[empty] = suffix.isEmpty ? "patch:" : "patch: " + suffix
    }
    if !lines.contains(where: isPatchHeaderLine) { lines.insert("patch:", at: 0) }
    guard let range = patchBlockRange(in: lines) else { return text }
    let indent = patchChildIndent(in: lines)
    let apps = Set((asciiApps ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    var missing = apps
    var seen = Set<String>()
    var paths = PatchKeys()
    var groups = Set<String>()
    // A replaced or removed key takes its nested value lines with it. Leaving
    // them behind would attach them to the new value and break the file.
    var replacedIndent: Int?
    var updated = try lines[range].compactMap { line -> String? in
      let depth = line.prefix { $0 == " " }.count
      if let parent = replacedIndent {
        if line.trimmingCharacters(in: .whitespaces).isEmpty { return line }
        if depth > parent { return nil }
        replacedIndent = nil
      }
      guard line.hasPrefix(indent), let colon = line.firstIndex(of: ":") else { return line }
      let key = paths.resolve(String(line[..<colon].dropFirst(indent.count)), value: line[line.index(after: colon)...])
      if editsMenu && (key == "menu" || key == "menu/+") {
        let value = YAMLScalar.withoutComment(String(line[line.index(after: colon)...]))
        guard value.isEmpty || value == "{}" else { throw CocoaError(.fileReadCorruptFile) }
        groups.insert(line)
      }
      if asciiApps != nil, key.first != " ", let (app, enabled) = asciiMode(key, line[line.index(after: colon)...]) {
        if missing.remove(app) != nil { return "\(indent)app_options/\(app)/ascii_mode: true" }
        return enabled || apps.contains(app) ? nil : line
      }
      guard let value = edits[key] else { return line }
      replacedIndent = depth
      guard seen.insert(key).inserted, let value else { return nil }
      return "\(line[..<colon]): \(value)"
    }
    let added = changes.reversed().compactMap { key, value -> String? in
      guard !seen.contains(key), let value else { return nil }
      return "\(indent)\(key): \(value)"
    }
    let rules = missing.sorted().map { "\(indent)app_options/\($0)/ascii_mode: true" }
    // A "menu:" map replaces earlier "menu/..." patches. Add missing paths
    // after the last parent map and keep an emptied map from becoming null.
    var insertion = 0
    if !groups.isEmpty {
      for header in updated.indices where groups.contains(updated[header]) {
        insertion = insertionIndex(in: updated, after: header, indent: indent.count)
        if insertion == header + 1, let colon = updated[header].firstIndex(of: ":") {
          let end = updated[header].index(after: colon)
          if YAMLScalar.withoutComment(String(updated[header][end...])).isEmpty {
            updated[header].insert(contentsOf: " {}", at: end)
          }
        }
      }
    }
    updated.insert(contentsOf: added + rules, at: insertion)
    if !updated.contains(where: { !YAMLScalar.withoutComment($0).isEmpty }) {
      // A bare "patch:" is null, not an empty map, and the input method rejects
      // the file. Removing the last entry must leave a valid patch map.
      let header = range.lowerBound - 1
      let end = lines[header].index(lines[header].startIndex, offsetBy: "patch:".count)
      lines[header].insert(contentsOf: " {}", at: end)
    }
    lines.replaceSubrange(range, with: updated)
    return lines.joined(separator: newline)
  }

  /// Keep trailing blank lines, comments and the next top-level map in place.
  static func insertionIndex(in lines: [String], after header: Int, indent: Int = 0) -> Int {
    var position = header + 1
    for i in lines.indices.dropFirst(position) {
      let line = lines[i]
      let text = line.trimmingCharacters(in: .whitespaces)
      if text.isEmpty || text.hasPrefix("#") { continue }
      if line.prefix(while: { $0.isWhitespace }).count <= indent { break }
      position = i + 1
    }
    return position
  }

  private static func asciiMode(_ key: String, _ value: Substring) -> (String, Bool)? {
    let name = key.trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
    let prefix = "app_options/", suffix = "/ascii_mode"
    guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
    let id = name.dropFirst(prefix.count).dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
    guard !id.isEmpty, !id.contains("/"),
          let enabled = Bool(YAMLScalar.value(String(value)).lowercased()) else { return nil }
    return (id, enabled)
  }
}
