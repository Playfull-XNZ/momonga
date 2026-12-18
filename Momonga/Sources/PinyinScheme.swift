import Foundation

enum PinyinScheme: String, CaseIterable, Identifiable, Sendable {
  case wanxiang
  case ice = "momonga_ice"

  var id: String { rawValue }
  var title: String {
    switch self {
    case .wanxiang: return L("万象拼音", "Wanxiang Pinyin")
    case .ice: return L("雾凇拼音", "Rime Ice")
    }
  }

  func steps(installed: Bool, downloadGrammar: Bool) -> [CloudUpdateKind] {
    if installed { return [.switchScheme] }
    switch self {
    case .ice: return [.icePinyin]
    case .wanxiang:
      return [.wanxiangSchema, .wanxiangDicts] + (downloadGrammar ? [.wanxiangGrammar] : [])
    }
  }

  /// Only report a selection that made it into Rime's compiled configuration.
  static func deployed(at root: URL) -> Self? {
    let build = root.appendingPathComponent("build")
    guard let text = try? String(contentsOf: build.appendingPathComponent("default.yaml"), encoding: .utf8) else { return nil }
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .components(separatedBy: "\n")
    guard let index = lines.firstIndex(of: "schema_list:"), index + 1 < lines.count else { return nil }
    let entry = lines[index + 1].trimmingCharacters(in: .whitespaces)
    guard entry.hasPrefix("- schema: "), index + 2 >= lines.count || !lines[index + 2].hasPrefix("  - "),
          let selected = Self(rawValue: String(entry.dropFirst("- schema: ".count)).trimmingCharacters(in: CharacterSet(charactersIn: " '\""))),
          FileManager.default.fileExists(atPath: build.appendingPathComponent(selected.id + ".schema.yaml").path)
    else { return nil }
    return selected
  }

  private static let modelPatch = "  grammar/language: null  # Momonga"
  private static var conflict: Error {
    UpdateArchive.error(L("已有自定义拼音方案列表，已保留原配置。请检查 default.custom.yaml。",
                          "A custom schema list was preserved. Check default.custom.yaml."))
  }

  private static func parseSingleSchemaEntry(_ content: String, inlineList: Bool) -> Self? {
    var s = content.trimmingCharacters(in: .whitespaces)
    if inlineList {
      guard s.hasPrefix("schema_list:") else { return nil }
      s = String(s.dropFirst("schema_list:".count)).trimmingCharacters(in: .whitespaces)
      guard s.hasPrefix("[") && s.hasSuffix("]") else { return nil }
      s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
      guard !s.contains(",") else { return nil }
    } else {
      guard s.hasPrefix("-") else { return nil }
      s = String(s.dropFirst()).trimmingCharacters(in: .whitespaces)
    }
    if s.hasPrefix("{") && s.hasSuffix("}") {
      s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
      guard !s.contains(",") else { return nil }
    } else if inlineList {
      return nil
    }
    guard s.hasPrefix("schema:") else { return nil }
    let raw = String(s.dropFirst("schema:".count))
      .trimmingCharacters(in: .whitespaces)
      .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    return Self(rawValue: raw)
  }

  private static func isNullGrammarLine(_ line: String) -> Bool {
    let trimmed = Patch.content(line)
    guard let colon = trimmed.firstIndex(of: ":") else { return false }
    let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    let val = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    return key == "grammar/language" && (val == "null" || val == "~")
  }

  /// Returns the single managed PinyinScheme selected in a `default.custom.yaml` patch, if any.
  static func selectedInPatch(_ source: String) -> Self? {
    guard let patch = try? Patch(source) else { return nil }
    let list = patch.lines.indices.filter { patch.key($0).hasPrefix("schema_list") }
    guard list.count == 1, let i = list.first else { return nil }
    let key = patch.key(i)
    if key == "schema_list:" {
      let nested = patch.lines.indices.dropFirst(i + 1).prefix {
        patch.key($0).isEmpty || patch.lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("- ")
      }.filter { !patch.key($0).isEmpty }
      guard nested.count == 1, let j = nested.first else { return nil }
      return parseSingleSchemaEntry(patch.key(j), inlineList: false)
    }
    return parseSingleSchemaEntry(key, inlineList: true)
  }

  /// Preserve comments, order and unrelated settings. Refuse to flatten a custom list.
  func selecting(in source: String) throws -> String {
    var patch = try Patch(source)
    let list = patch.lines.indices.filter { patch.key($0).hasPrefix("schema_list") }
    guard list.count <= 1 else { throw Self.conflict }
    if let i = list.first {
      let key = patch.key(i)
      let row: Int
      if key == "schema_list:" {
        let nested = patch.lines.indices.dropFirst(i + 1).prefix {
          patch.key($0).isEmpty || patch.lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("- ")
        }.filter { !patch.key($0).isEmpty }
        guard nested.count == 1, let j = nested.first else { throw Self.conflict }
        row = j
      } else {
        row = i
      }
      let uncommented = String(patch.lines[row].prefix { $0 != "#" })
      guard let old = Self.parseSingleSchemaEntry(patch.key(row), inlineList: row == i),
            let range = uncommented.range(of: old.id) else { throw Self.conflict }
      patch.lines[row].replaceSubrange(range, with: id)
    } else {
      patch.lines.insert("  schema_list: [{schema: \(id)}]  # Momonga", at: patch.start + 1)
    }
    return patch.text
  }

  /// An absent optional grammar should not trigger a failed database open on each session.
  static func configuringGrammar(in source: String, installed: Bool) throws -> String {
    if installed {
      let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
      if !normalized.components(separatedBy: "\n").contains(where: isNullGrammarLine) {
        return source
      }
    }
    var patch = try Patch(source)
    if installed {
      patch.lines.removeAll { isNullGrammarLine($0) }
      var hasPatchEntry = false
      for idx in patch.lines.indices.dropFirst(patch.start + 1) {
        let line = patch.lines[idx]
        let content = Patch.content(line)
        if content.isEmpty { continue }
        if !line.hasPrefix(" ") && !line.hasPrefix("\t") { break }
        hasPatchEntry = true
        break
      }
      if !hasPatchEntry {
        patch.lines[patch.start] = patch.lines[patch.start].replacingOccurrences(of: "patch:", with: "patch: {}")
      }
    } else if !patch.lines.indices.contains(where: { patch.key($0).hasPrefix("grammar") }) {
      patch.lines.insert(modelPatch, at: patch.start + 1)
    }
    return patch.text
  }

  private struct Patch {
    var lines: [String]
    let start: Int
    let newline: String
    var text: String { lines.joined(separator: newline) }

    init(_ source: String) throws {
      newline = source.contains("\r\n") ? "\r\n" : "\n"
      var items = source.components(separatedBy: newline)
      let entries = items.indices.filter { items[$0].hasPrefix("patch:") }
      if let i = entries.first {
        let header = Self.content(items[i])
        guard entries.count == 1, header == "patch:" || header == "patch: {}" || header == "patch:{}" else { throw PinyinScheme.conflict }
        if header != "patch:" { items[i] = items[i].replacingOccurrences(of: header, with: "patch:") }
        start = i
      } else {
        guard items.allSatisfy({ Self.content($0).isEmpty }) else { throw PinyinScheme.conflict }
        start = 0
        items.insert("patch:", at: 0)
      }
      lines = items
    }

    static func content(_ line: String) -> String {
      String(line.prefix { $0 != "#" }).trimmingCharacters(in: .whitespaces)
    }

    func key(_ i: Int) -> String {
      Self.content(lines[i]).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    }
  }
}
