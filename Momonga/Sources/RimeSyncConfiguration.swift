import Foundation

/// Both processes must agree on the installation ID and directory, including
/// quoted paths written by the settings app. The last occurrence wins.
struct RimeSyncConfiguration {
  private(set) var installationID: String?
  private(set) var path: String?

  private enum Key: String { case id = "installation_id", path = "sync_dir" }

  private static func field(_ line: Substring) -> (Key, String)? {
    guard let colon = line.firstIndex(of: ":"),
          let key = Key(rawValue: line[..<colon].trimmingCharacters(in: .whitespaces)) else { return nil }
    return (key, YAMLScalar.value(String(line[line.index(after: colon)...])))
  }

  private static func validID(_ value: String) -> Bool {
    let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return !id.isEmpty && !id.hasPrefix(".") && !id.contains("/")
  }

  static func disconnecting(_ text: String) -> String {
    let newline = text.contains("\r\n") ? "\r\n" : "\n"
    return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .filter { field($0)?.0 != .path }
      .joined(separator: newline)
  }

  init(at file: URL) {
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
    for line in text.split(whereSeparator: \.isNewline) {
      guard let (key, value) = Self.field(line) else { continue }
      switch key {
      case .id: installationID = Self.validID(value) ? value : nil
      // librime treats "~" as a literal directory name, not the home folder.
      case .path: path = value.isEmpty ? nil : value
      }
    }
  }

  // Keep the last valid device identity. Re-enabling a custom folder should
  // preserve the original quoting, comments, line endings and trailing newline.
  static func updating(_ text: String, directory: String) -> String {
    let newline = text.contains("\r\n") ? "\r\n" : "\n"
    var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    if lines.last == "" { lines.removeLast() }
    var ids = [Int](), paths = [Int]()
    var keepID: Int?, keepPath: Int?
    for (i, line) in lines.enumerated() {
      guard let (key, value) = field(line) else { continue }
      switch key {
      case .id:
        ids.append(i)
        if validID(value) { keepID = i }
      case .path:
        paths.append(i)
        if value == directory { keepPath = i }
      }
    }
    if ids.count == 1, paths.count == 1, keepID != nil, keepPath != nil { return text }
    var result = lines.map(String.init)
    if keepID == nil {
      let id = "installation_id: \(quoted(UUID().uuidString.lowercased()))"
      if let first = ids.first { result[first] = id; keepID = first } else { result.append(id) }
    }
    if keepPath == nil {
      let path = "sync_dir: \(quoted(directory))"
      if let first = paths.first { result[first] = path; keepPath = first } else { result.append(path) }
    }
    for i in (ids + paths).sorted(by: >) where i != keepID && i != keepPath { result.remove(at: i) }
    return result.joined(separator: newline) + newline
  }

  /// The same folder under a fresh installation ID, for a Mac that copied
  /// another Mac's Rime folder.
  static func renewingID(_ text: String, directory: String) -> String {
    let newline = text.contains("\r\n") ? "\r\n" : "\n"
    let kept = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .filter { field($0)?.0 != .id }
      .joined(separator: newline)
    return updating(kept, directory: directory)
  }

  private static func quoted(_ value: String) -> String {
    let escaped = value
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\n", with: "\\n")
      .replacingOccurrences(of: "\r", with: "\\r")
      .replacingOccurrences(of: "\t", with: "\\t")
    return "\"\(escaped)\""
  }

  var directory: URL? {
    guard let path, path.hasPrefix("/"), path != "/" else { return nil }
    let url = URL(fileURLWithPath: path, isDirectory: true)
    guard let state = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
          state.isDirectory == true, state.isSymbolicLink != true else { return nil }
    return url
  }
}

/// Scalar syntax used by Rime's line-oriented configuration files.
enum YAMLScalar {
  static func value(_ raw: String) -> String { unquote(withoutComment(raw)) }

  static func withoutComment(_ raw: String) -> String {
    var quote: Character?
    var escaped = false
    for index in raw.indices {
      let ch = raw[index]
      if escaped { escaped = false; continue }
      if ch == "\\" && quote == "\"" { escaped = true; continue }
      if let delimiter = quote {
        if ch == delimiter { quote = nil }
      } else if ch == "'" || ch == "\"" {
        quote = ch
      } else if ch == "#" {
        return raw[..<index].trimmingCharacters(in: .whitespaces)
      }
    }
    return raw.trimmingCharacters(in: .whitespaces)
  }

  static func unquote(_ raw: String) -> String {
    let text = raw.trimmingCharacters(in: .whitespaces)
    guard let quote = text.first, quote == "'" || quote == "\"", text.last == quote,
          text.index(after: text.startIndex) != text.endIndex else { return text }
    let inner = text.dropFirst().dropLast()
    if quote == "'" { return inner.replacingOccurrences(of: "''", with: "'") }
    guard inner.contains("\\") else { return String(inner) }
    var result = ""
    var chars = inner.makeIterator()
    while let ch = chars.next() {
      guard ch == "\\", let next = chars.next() else { result.append(ch); continue }
      switch next {
      case "\\", "\"", "/": result.append(next)
      case "n": result.append("\n")
      case "r": result.append("\r")
      case "t": result.append("\t")
      default: result.append("\\"); result.append(next)
      }
    }
    return result
  }
}

/// librime backs up the top-level YAML and text files as well as learned
/// dictionaries. Its copy routine follows links, even for hidden files.
enum RimeSyncSafety {
  enum Issue: Error { case symbolicLink }

  static func validate(userDir: URL, syncDir: URL) throws {
    let fm = FileManager.default
    func entries(_ dir: URL) throws -> [URL] {
      try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    }
    @discardableResult func isDirectory(_ entry: URL) throws -> Bool {
      let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isSymbolicLink != true else { throw Issue.symbolicLink }
      return values.isDirectory == true
    }
    func exists(_ dir: URL) throws -> Bool {
      // Allow destinations that have yet to be created. Check their parents
      // too, stopping at macOS volume roots and system aliases like /tmp.
      var current = dir
      var present = true
      repeat {
        do {
          let kind = try fm.attributesOfItem(atPath: current.path)[.type] as? FileAttributeType
          guard kind != .typeSymbolicLink else { throw Issue.symbolicLink }
          guard kind == .typeDirectory else { throw CocoaError(.fileReadUnknown) }
        } catch CocoaError.fileReadNoSuchFile {
          present = false
        }
        current.deleteLastPathComponent()
      } while current.pathComponents.count > 2
      return present
    }

    let textFiles = ["yaml", "txt"]
    if try exists(userDir) {
      for file in try entries(userDir) {
        if textFiles.contains(file.pathExtension.lowercased()) {
          try isDirectory(file)
        } else if file.pathExtension == "userdb", try isDirectory(file) {
          for item in try entries(file) { try isDirectory(item) }
        }
      }
    }
    if try exists(syncDir) {
      for device in try entries(syncDir) where try isDirectory(device) {
        for file in try entries(device) where textFiles.contains(file.pathExtension.lowercased()) {
          try isDirectory(file)
        }
      }
    }
  }
}
