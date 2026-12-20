import Foundation

/// Each device owns one document, plus a small note naming the Mac. A file that
/// cannot be used this time is skipped and reported; only a problem with the
/// folder itself stops the exchange.
struct ProfileFiles: Sendable {
  enum Issue: Error, Equatable, Sendable {
    /// Still downloading, or the provider is busy with it.
    case waiting
    /// The provider holds unresolved versions of the file.
    case conflict
    /// A link, a second hard link, a directory or an unusable path. Never followed or replaced.
    case invalid
    /// Readable, but not a sync document.
    case damaged
    case limit
    /// The folder is gone, renamed, or on a disk that is not connected.
    case missing
    /// macOS did not allow access to the folder.
    case denied
  }

  struct Contents: Equatable, Sendable {
    var documents: [String: Data] = [:]
    var problems: [String: Issue] = [:]
    var notes: [String: Data] = [:]
  }

  let folder: URL
  var requestDownload: @Sendable (URL) -> Void = { try? FileManager.default.startDownloadingUbiquitousItem(at: $0) }
  var cloudIssue: @Sendable (URL) throws -> Issue? = { url in
    let state = try url.resourceValues(forKeys: [.ubiquitousItemHasUnresolvedConflictsKey,
                                                  .ubiquitousItemDownloadingStatusKey])
    if state.ubiquitousItemHasUnresolvedConflicts == true { return .conflict }
    if let status = state.ubiquitousItemDownloadingStatus, status != .current { return .waiting }
    return nil
  }

  private static let maximum = 4 * 1024 * 1024
  private static let noteMaximum = 4 * 1024

  static func documentName(_ device: String) -> String { "Momonga-\(device).json" }
  static func noteName(_ device: String) -> String { "Momonga-\(device).mac.json" }

  func read() throws -> Contents {
    try withFolder { _, raw, problems, notes in
      Contents(documents: raw.filter { problems[$0.key] == nil }, problems: problems, notes: notes)
    }
  }

  func write(_ data: Data, device: String) throws {
    guard UUID(uuidString: device)?.uuidString == device else { throw Issue.invalid }
    try validate(data, limit: Self.maximum)
    try withFolder { dir, raw, problems, _ in
      switch problems[device] {
      case .waiting?, .conflict?, .invalid?: throw problems[device]!
      default: break
      }
      let documents = raw.filter { problems[$0.key] == nil }
      let replacing = raw[device] != nil || problems[device] != nil
      guard replacing || Set(raw.keys).union(problems.keys).count < 64,
            documents.values.reduce(data.count, { $0 + $1.count }) - (documents[device]?.count ?? 0) <= 8 * Self.maximum
      else { throw Issue.limit }
      try store(data, as: Self.documentName(device), in: dir, previous: raw[device], replacing: replacing)
    }
  }

  /// Notes are small and optional. Earlier versions ignore them.
  func writeNote(_ data: Data, device: String) throws {
    guard UUID(uuidString: device)?.uuidString == device else { throw Issue.invalid }
    try validate(data, limit: Self.noteMaximum)
    try withFolder { dir, _, _, notes in
      let name = Self.noteName(device)
      var info = stat()
      let exists = fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0
      if exists { guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Issue.invalid } }
      try store(data, as: name, in: dir, previous: notes[device], replacing: exists)
    }
  }

  func removeNote(device: String) throws {
    guard UUID(uuidString: device)?.uuidString == device else { throw Issue.invalid }
    try withFolder { dir, _, _, _ in
      var info = stat()
      let name = Self.noteName(device)
      guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
      guard info.st_mode & S_IFMT == S_IFREG, unlinkat(dir, name, 0) == 0 else { throw Issue.invalid }
    }
  }

  private func store(_ data: Data, as name: String, in dir: Int32, previous: Data?, replacing: Bool) throws {
    let temporary = "." + UUID().uuidString
    let fd = openat(dir, temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let output = FileHandle(fileDescriptor: fd)
    func ownsTemporary() -> Bool {
      var opened = stat(), named = stat()
      return fstat(fd, &opened) == 0 && fstatat(dir, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0
        && named.st_dev == opened.st_dev && named.st_ino == opened.st_ino && named.st_nlink == 1
    }
    defer {
      if ownsTemporary() { unlinkat(dir, temporary, 0) }
      try? output.close()
    }
    try output.write(contentsOf: data)
    try output.synchronize()
    // A document that changed during staging belongs to the next merge.
    if let previous, try readFile(name, in: dir, limit: Self.maximum) != previous {
      throw Issue.conflict
    }
    guard ownsTemporary(), renameatx_np(dir, temporary, dir, name, replacing ? 0 : UInt32(RENAME_EXCL)) == 0
    else { throw CocoaError(.fileWriteUnknown) }
  }

  private func validate(_ data: Data, limit: Int) throws {
    guard data.count <= limit else { throw Issue.limit }
    guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw Issue.invalid }
  }

  private func withFolder<T>(_ body: (Int32, [String: Data], [String: Issue], [String: Data]) throws -> T) throws -> T {
    guard folder.isFileURL, (folder.host ?? "").isEmpty, folder.pathComponents.count > 1,
          !folder.pathComponents.contains(".."), !folder.path.utf8.contains(0) else { throw Issue.invalid }
    // /tmp and /var are aliases on macOS. Refuse links anywhere in the user-selected path.
    let path = (["tmp", "var"].contains(folder.pathComponents[1]) ? "/private" : "") + folder.path
    let dir = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard dir >= 0 else {
      switch errno {
      case ENOENT, ENOTDIR: throw Issue.missing
      case EACCES, EPERM: throw Issue.denied
      case ELOOP: throw Issue.invalid
      default: throw CocoaError(.fileReadUnknown)
      }
    }
    defer { close(dir) }
    var root = stat()
    guard fstat(dir, &root) == 0 else { throw CocoaError(.fileReadUnknown) }
    if root.st_flags & UInt32(SF_DATALESS) != 0 {
      requestDownload(folder)
      throw Issue.waiting
    }
    var raw: [String: Data] = [:], problems: [String: Issue] = [:], notes: [String: Data] = [:]
    var remaining = 8 * Self.maximum
    for entry in try FileManager.default.contentsOfDirectory(atPath: path).sorted() {
      let placeholder = entry.hasPrefix(".") && entry.hasSuffix(".icloud")
      let name = placeholder ? String(entry.dropFirst().dropLast(7)) : entry
      guard name.hasPrefix("Momonga-"), name.hasSuffix(".json") else { continue }
      let stem = String(name.dropFirst(8).dropLast(5))
      if stem.hasSuffix(".mac"), let uuid = UUID(uuidString: String(stem.dropLast(4))),
         name == Self.noteName(uuid.uuidString), !placeholder, notes.count < 64,
         let data = try? readFile(name, in: dir, limit: Self.noteMaximum),
         (try? validate(data, limit: Self.noteMaximum)) != nil {
        notes[uuid.uuidString] = data
        continue
      }
      // Other spellings are not written by 小飞鼠 and are left alone.
      guard let uuid = UUID(uuidString: stem), name == Self.documentName(uuid.uuidString) else { continue }
      let id = uuid.uuidString
      guard raw[id] == nil, problems[id] == nil else { continue }
      guard Set(raw.keys).union(problems.keys).count < 64 else { throw Issue.limit }
      do {
        let data = try readFile(name, in: dir, limit: min(remaining, Self.maximum), placeholder: placeholder)
        raw[id] = data
        remaining -= data.count
        if (try? validate(data, limit: Self.maximum)) == nil { problems[id] = .damaged }
      } catch let issue as Issue {
        problems[id] = issue
      }
    }
    return try body(dir, raw, problems, notes)
  }

  private func readFile(_ name: String, in dir: Int32, limit: Int, placeholder: Bool = false) throws -> Data {
    let url = folder.appendingPathComponent(name, isDirectory: false)
    let entry = placeholder ? ".\(name).icloud" : name
    var info = stat()
    do {
      guard fstatat(dir, entry, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Issue.waiting }
      guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Issue.invalid }
      if placeholder || info.st_flags & UInt32(SF_DATALESS) != 0 { throw Issue.waiting }
      if let issue = try cloudIssue(url) { throw issue }
      guard info.st_size <= limit else { throw Issue.limit }
      let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw Issue.waiting }
      let input = FileHandle(fileDescriptor: fd)
      defer { try? input.close() }
      var actual = stat()
      guard fstat(fd, &actual) == 0, actual.st_dev == info.st_dev, actual.st_ino == info.st_ino,
            actual.st_nlink == 1 else { throw Issue.invalid }
      // An empty file reads as nil. It is damaged, not unsafe.
      let data = try input.read(upToCount: Int(info.st_size) + 1) ?? Data()
      guard data.count == info.st_size else { throw Issue.invalid }
      return data
    } catch let issue as Issue where issue != .waiting {
      throw issue
    } catch {
      requestDownload(url)
      throw Issue.waiting
    }
  }
}
