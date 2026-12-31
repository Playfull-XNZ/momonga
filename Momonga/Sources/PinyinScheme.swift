import Foundation

enum PinyinScheme: String, CaseIterable, Identifiable, Sendable, Codable {
  case wanxiang
  case ice = "momonga_ice"

  var id: String { rawValue }
  var title: String {
    switch self {
    case .wanxiang: return L("万象拼音", "Wanxiang Pinyin")
    case .ice: return L("雾凇拼音", "Wusong Pinyin")
    }
  }

  func steps(installed: Bool, downloadGrammar: Bool) -> [CloudUpdateKind] {
    if installed { return [.switchScheme] }
    switch self {
    case .ice: return [.icePinyin]
    // The pinned base brings its own dictionaries. Newer daily ones are an update the user asks for.
    case .wanxiang: return [.wanxiangSchema] + (downloadGrammar ? [.wanxiangGrammar] : [])
    }
  }

  /// Only report a selection that made it into Rime's compiled configuration.
  static func deployed(at root: URL) -> Self? {
    guard let text = try? String(contentsOf: root.appendingPathComponent("build/default.yaml"), encoding: .utf8)
    else { return nil }
    return compiledSelection(in: text)?.verified(at: root)
  }

  func verified(at root: URL) -> Self? {
    FileManager.default.fileExists(atPath: root.appendingPathComponent("build/\(id).schema.yaml").path) ? self : nil
  }

  static func compiledSelection(in text: String) -> Self? {
    var readingList = false
    var selected: Self?
    for raw in text.split(whereSeparator: \.isNewline) {
      if !readingList && !raw.hasPrefix("schema_list:") { continue }
      let entry = raw.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
      guard !entry.isEmpty else { continue }
      if raw.hasPrefix("schema_list:") {
        guard !readingList, selected == nil, entry == "schema_list:" else { return nil }
        readingList = true
      } else if readingList && entry.hasPrefix("-") {
        guard selected == nil, let scheme = parseSingleSchemaEntry(entry, inlineList: false) else { return nil }
        selected = scheme
      } else if readingList && raw.first?.isWhitespace == false {
        guard selected != nil else { return nil }
        readingList = false
      }
    }
    return selected
  }

  private static let modelPatchSuffix = "grammar/language: null  # Momonga"
  private static var conflict: Error {
    UpdateArchive.error(L("没能更改输入设置，原设置已保留。如果改过配置文件夹里的文件，请先改回再试。",
                          "Couldn’t change the input settings, so they stay as they were. If you edited files in the configuration folder, undo those edits and try again."))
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

  static func selectedInPatch(_ source: String) -> Self? {
    try? Patch(source).selection()?.scheme
  }

  static func removingSelection(in source: String) throws -> String {
    var patch = try Patch(source)
    guard let item = try patch.selection() else { return source }
    patch.remove(Set([item.key, item.row]))
    return patch.text
  }

  /// Edit only the value, using indices from the original line (including non-ASCII comments).
  func selecting(in source: String) throws -> String {
    var patch = try Patch(source)
    if let item = try patch.selection() {
      let line = patch.lines[item.row].prefix { $0 != "#" }
      guard let start = line.range(of: "schema:")?.upperBound,
            let range = line[start...].range(of: item.scheme.id) else { throw Self.conflict }
      patch.lines[item.row].replaceSubrange(range, with: id)
    } else {
      patch.insert("schema_list: [{schema: \(id)}]  # Momonga")
    }
    return patch.text
  }

  static func configuringGrammar(in source: String, installed: Bool) throws -> String {
    if installed && !source.contains("grammar/language") { return source }
    var patch = try Patch(source)
    let grammar = patch.entries.filter { ["grammar/language", "grammar"].contains(patch.key($0)) }
    if installed {
      let disabled = grammar.filter { index in
        let value = patch.content(index).drop(while: { $0 != ":" }).dropFirst().trimmingCharacters(in: .whitespaces)
        return patch.key(index) == "grammar/language" && ["null", "~"].contains(value)
      }
      guard !disabled.isEmpty else { return source }
      patch.remove(Set(disabled))
    } else if grammar.isEmpty {
      patch.insert(modelPatchSuffix)
    }
    return patch.text
  }

  /// The key of the language model's filter line. librime applies a patch's keys in sorted order and
  /// reads the index as a number, so this line goes in after Momonga's own filter's `@before 0`
  /// (`RimeDefaults.filter`) and puts the language model in front of it. Neither line names the other.
  static let languageModelFilter = "engine/filters/@before 00"

  /// This 词库's own file, where Momonga writes its settings and 长句增强's lines.
  var customFile: String { id + ".custom.yaml" }

  /// The character table 长句增强's model writes sentences from, where it isn't 万象's, the plugin's
  /// default: 雾凇's 8105 table as upstream ships it.
  var languageModelCharacters: String? {
    switch self {
    case .wanxiang: return nil
    case .ice: return IcePinyin.characterTable
    }
  }

  /// 长句增强's lines in this 词库's file (`configuringLanguageModel(in:installed:characters:report:)`).
  func configuringLanguageModel(in source: String, installed: Bool) throws -> String {
    try Self.configuringLanguageModel(in: source, installed: installed, characters: languageModelCharacters)
  }

  /// 长句增强's language model on a 词库, only while a form of the model and the plugin are there. The
  /// plugin finds either form next to `lm_rerank/model` (`LanguageModel`). Its filter comes first,
  /// so it sees librime's menu before anything else changes it, and makes the other sentences
  /// itself: librime's menu stays as it is, and so does Squirrel's or an older Momonga's, which read
  /// this file too and skip a filter they don't have. Momonga's own filter comes right after it and
  /// has the last word: a deleted word stays off first place, capitals stay first. `characters` is
  /// the character table the model writes sentences from, where it isn't 万象's (`languageModelCharacters`).
  /// The developer edition also turns on the filter's report, which its typing record keeps.
  static func configuringLanguageModel(in source: String, installed: Bool, characters: String? = nil,
                                       report: Bool = Edition.current == .developer) throws -> String {
    let wanted = installed
      ? ["'\(languageModelFilter)': lm_rerank_filter", "lm_rerank/model: \(LanguageModel.configPath)"]
        + (characters.map { ["lm_rerank/characters: \($0)"] } ?? [])
        + (report ? ["lm_rerank/report: true"] : [])
      : []
    // Test builds asked librime itself for the sentences (the translator lines); those go too.
    let keys: Set = [languageModelFilter, "lm_rerank/model", "lm_rerank/characters", "lm_rerank/report",
                     "translator/max_sentences", "translator/sentence_cutoff_threshold"]
    var patch = try Patch(source)
    let ours = patch.entries.filter { keys.contains(patch.key($0)) }
    guard ours.map({ patch.content($0) }) != wanted else { return source }
    if !ours.isEmpty { patch.remove(Set(ours)) }
    guard installed else { return patch.text }
    var added = try Patch(patch.text)
    for line in wanted.reversed() { added.insert(line + "  # Momonga") }
    return added.text
  }

  // Index direct children of the patch map. A similarly named key in a different
  // map, or in a nested customization, does not belong to the scheme selector.
  private struct Patch {
    var lines: [String]
    let start: Int
    let newline: String
    let childIndent: String
    let entries: [Int]
    var text: String { lines.joined(separator: newline) }

    init(_ source: String) throws {
      newline = source.contains("\r\n") ? "\r\n" : "\n"
      var items = source.components(separatedBy: newline)
      let headers = items.indices.filter { items[$0].hasPrefix("patch:") }
      if let i = headers.first {
        let header = Self.clean(items[i])
        guard headers.count == 1, ["patch:", "patch: {}", "patch:{}"].contains(header) else { throw conflict }
        if header != "patch:" {
          items[i] = "patch:" + items[i].dropFirst(header.count)
        }
        start = i
      } else {
        guard items.allSatisfy({ Self.clean($0).isEmpty }) else { throw conflict }
        start = 0
        items.insert("patch:", at: 0)
      }
      lines = items
      var direct = [Int]()
      var indent: String?
      for i in items.indices.dropFirst(start + 1) where !Self.clean(items[i]).isEmpty {
        let prefix = String(items[i].prefix { $0 == " " })
        if prefix.isEmpty { break }
        if indent == nil { indent = prefix }
        if prefix == indent { direct.append(i) }
      }
      childIndent = indent ?? "  "
      entries = direct
    }

    static func clean(_ line: String) -> String {
      String(line.prefix { $0 != "#" }).trimmingCharacters(in: .whitespaces)
    }

    func content(_ i: Int) -> String { Self.clean(lines[i]) }

    func key(_ i: Int) -> String {
      content(i).prefix { $0 != ":" }.trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
    }

    func selection() throws -> (key: Int, row: Int, scheme: PinyinScheme)? {
      let list = entries.filter { key($0) == "schema_list" || key($0).hasPrefix("schema_list/") }
      guard let i = list.first else { return nil }
      let header = content(i)
      guard list.count == 1, key(i) == "schema_list", let colon = header.firstIndex(of: ":") else { throw conflict }
      let suffix = String(header[colon...])
      let row: Int
      let entry: String
      // Read the entire value, including mapping continuations. Stopping at
      // the first non-dash line can hide a second schema after an extra field.
      let nested = lines.indices.dropFirst(i + 1).prefix {
        let text = content($0)
        return text.isEmpty || lines[$0].hasPrefix(childIndent + " ")
          || (lines[$0].hasPrefix(childIndent) && (text == "-" || text.hasPrefix("- ")))
      }.filter { !content($0).isEmpty }
      if suffix == ":" {
        guard nested.count == 1, let j = nested.first else { throw conflict }
        row = j
        entry = content(j)
      } else {
        guard nested.isEmpty else { throw conflict }
        row = i
        entry = "schema_list" + suffix
      }
      guard let old = parseSingleSchemaEntry(entry, inlineList: row == i) else { throw conflict }
      return (i, row, old)
    }

    mutating func insert(_ item: String) {
      lines.insert(childIndent + item, at: start + 1)
    }

    mutating func remove(_ indices: Set<Int>) {
      if entries.allSatisfy(indices.contains) {
        lines[start] = "patch: {}" + lines[start].dropFirst("patch:".count)
      }
      for i in indices.sorted(by: >) { lines.remove(at: i) }
    }
  }
}
