import Foundation

/// Each device owns one document. Only a complete, readable set can be merged.
struct ProfileFiles: Sendable {
  enum Issue: Error { case waiting, conflict, invalid, limit }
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

  func read() throws -> [String: Data] {
    try withFolder { _, files in files }
  }

  func write(_ data: Data, device: String) throws {
    guard UUID(uuidString: device)?.uuidString == device else { throw Issue.invalid }
    try validate(data)
    try withFolder { dir, files in
      let replacing = files[device] != nil
      guard replacing || files.count < 64,
            files.values.reduce(data.count, { $0 + $1.count }) - (files[device]?.count ?? 0) <= 8 * Self.maximum
      else { throw Issue.limit }
      let name = "Momonga-\(device).json"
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
      if let previous = files[device], try readFile(name, in: dir, limit: Self.maximum) != previous {
        throw Issue.conflict
      }
      guard ownsTemporary(), renameatx_np(dir, temporary, dir, name, replacing ? 0 : UInt32(RENAME_EXCL)) == 0
      else { throw CocoaError(.fileWriteUnknown) }
    }
  }

  private func validate(_ data: Data) throws {
    guard data.count <= Self.maximum else { throw Issue.limit }
    guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw Issue.invalid }
  }

  private func withFolder<T>(_ body: (Int32, [String: Data]) throws -> T) throws -> T {
    guard folder.isFileURL, (folder.host ?? "").isEmpty, folder.pathComponents.count > 1,
          !folder.pathComponents.contains(".."), !folder.path.utf8.contains(0) else { throw Issue.invalid }
    // /tmp and /var are aliases on macOS. Refuse links anywhere in the user-selected path.
    let path = (["tmp", "var"].contains(folder.pathComponents[1]) ? "/private" : "") + folder.path
    let dir = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard dir >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(dir) }
    var root = stat()
    guard fstat(dir, &root) == 0 else { throw CocoaError(.fileReadUnknown) }
    if root.st_flags & UInt32(SF_DATALESS) != 0 {
      requestDownload(folder)
      throw Issue.waiting
    }
    var files: [String: Data] = [:]
    var remaining = 8 * Self.maximum
    for entry in try FileManager.default.contentsOfDirectory(atPath: path) {
      let placeholder = entry.hasPrefix(".") && entry.hasSuffix(".icloud")
      let name = placeholder ? String(entry.dropFirst().dropLast(7)) : entry
      guard name.hasPrefix("Momonga-"), name.hasSuffix(".json"),
            let uuid = UUID(uuidString: String(name.dropFirst(8).dropLast(5))) else { continue }
      let id = uuid.uuidString
      guard files.count < 64 else { throw Issue.limit }
      guard files[id] == nil, name == "Momonga-\(id).json" else { throw Issue.conflict }
      let data = try readFile(name, in: dir, limit: min(remaining, Self.maximum), placeholder: placeholder)
      try validate(data)
      files[id] = data
      remaining -= data.count
    }
    return try body(dir, files)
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
            actual.st_nlink == 1, let data = try input.read(upToCount: Int(info.st_size) + 1),
            data.count == info.st_size else { throw Issue.invalid }
      return data
    } catch let issue as Issue where issue != .waiting {
      throw issue
    } catch {
      requestDownload(url)
      throw Issue.waiting
    }
  }
}
