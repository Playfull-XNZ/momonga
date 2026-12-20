import CryptoKit
import Darwin
import Foundation

/// Keep only completed scheme downloads. The current release supplies the trusted size and digest.
struct SchemeArchiveCache: Sendable {
  let directory: URL

  private func entry(_ kind: CloudUpdateKind) -> URL? {
    switch kind {
    case .wanxiangSchema, .wanxiangDicts, .icePinyin:
      return directory.appendingPathComponent(kind.rawValue + ".zip", isDirectory: false)
    case .wanxiangGrammar, .momongaApp, .switchScheme: return nil
    }
  }

  func store(_ file: URL, for kind: CloudUpdateKind, asset: RemoteAssetInfo) async throws {
    try Task.checkCancellation()
    guard let url = entry(kind) else { return }
    try copy(file, to: url, asset: asset, replacing: true)
  }

  func materialize(_ kind: CloudUpdateKind, asset: RemoteAssetInfo, at destination: URL) async throws -> Bool {
    try Task.checkCancellation()
    guard let url = entry(kind) else { return false }
    do {
      try copy(url, to: destination, asset: asset, replacing: false)
      return true
    } catch {
      try Task.checkCancellation()
      return false
    }
  }

  // Preloading only needs proof that the archive is usable. Deployment
  // still verifies its own staged copy before it can modify Rime.
  func contains(_ kind: CloudUpdateKind, asset: RemoteAssetInfo) async throws -> Bool {
    try Task.checkCancellation()
    let found = verifiedEntry(kind, asset: asset, removing: false)
    try Task.checkCancellation()
    return found
  }

  func remove(_ kind: CloudUpdateKind, asset: RemoteAssetInfo) async {
    _ = verifiedEntry(kind, asset: asset, removing: true)
  }

  private func verifiedEntry(_ kind: CloudUpdateKind, asset: RemoteAssetInfo, removing: Bool) -> Bool {
    guard !Task.isCancelled, let url = entry(kind), let dir = try? parent(of: url, create: false) else { return false }
    defer { close(dir) }
    // Only cleanup needs an exclusive lock. Never delete a newer download.
    guard !removing || flock(dir, LOCK_EX | LOCK_NB) == 0,
          let file = try? openFile(url, in: dir, asset: asset) else { return false }
    defer { try? file.close() }
    guard (try? verify(file, asset: asset)) != nil, !Task.isCancelled,
          matches(file, in: dir, name: url.lastPathComponent) else { return false }
    return !removing || unlinkat(dir, url.lastPathComponent, 0) == 0
  }

  private func copy(_ source: URL, to destination: URL, asset: RemoteAssetInfo, replacing: Bool) throws {
    let from = try parent(of: source, create: false)
    defer { close(from) }
    let input = try openFile(source, in: from, asset: asset)
    defer { try? input.close() }
    let dir = try parent(of: destination, create: replacing)
    defer { close(dir) }
    let name = destination.lastPathComponent
    let temp = "." + UUID().uuidString
    let fd = openat(dir, temp, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let output = FileHandle(fileDescriptor: fd)
    defer {
      if matches(output, in: dir, name: temp) { unlinkat(dir, temp, 0) }
      try? output.close()
    }

    var remaining = asset.sizeBytes
    while remaining > 0 {
      try Task.checkCancellation()
      guard let bytes = try input.read(upToCount: Int(min(remaining, 1_048_576))), !bytes.isEmpty else {
        throw CocoaError(.fileReadCorruptFile)
      }
      try output.write(contentsOf: bytes)
      remaining -= Int64(bytes.count)
    }
    try verify(output, asset: asset)
    try Task.checkCancellation()
    guard matches(output, in: dir, name: temp) else { throw CocoaError(.fileWriteUnknown) }
    if replacing {
      guard flock(dir, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
      var old = stat()
      if fstatat(dir, name, &old, AT_SYMLINK_NOFOLLOW) == 0 {
        guard old.st_mode & S_IFMT == S_IFREG, old.st_nlink == 1 else { throw CocoaError(.fileWriteNoPermission) }
      } else if errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
    }
    guard renameatx_np(dir, temp, dir, name, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
      throw CocoaError(.fileWriteUnknown)
    }
  }

  private func openFile(_ url: URL, in dir: Int32, asset: RemoteAssetInfo) throws -> FileHandle {
    let fd = openat(dir, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
          asset.sizeBytes > 0, asset.sizeBytes == info.st_size, asset.digest != nil else {
      close(fd)
      throw CocoaError(.fileReadCorruptFile)
    }
    return FileHandle(fileDescriptor: fd)
  }

  // Hash the staged copy through its open descriptor, never by reopening an untrusted path.
  private func verify(_ file: FileHandle, asset: RemoteAssetInfo) throws {
    try file.seek(toOffset: 0)
    var hash = SHA256()
    var size: Int64 = 0
    while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
      try Task.checkCancellation()
      size += Int64(chunk.count)
      guard size <= asset.sizeBytes else { throw CocoaError(.fileReadCorruptFile) }
      hash.update(data: chunk)
    }
    let digest = "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard size == asset.sizeBytes, digest == asset.digest else { throw CocoaError(.fileReadCorruptFile) }
  }

  private func matches(_ file: FileHandle, in dir: Int32, name: String) -> Bool {
    var opened = stat(), named = stat()
    return fstat(file.fileDescriptor, &opened) == 0 && fstatat(dir, name, &named, AT_SYMLINK_NOFOLLOW) == 0
      && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino && named.st_nlink == 1
  }

  /// Pin the directory and reject links in all path components, including a replaced cache folder.
  private func parent(of file: URL, create: Bool) throws -> Int32 {
    let parts = file.pathComponents
    guard file.isFileURL, (file.host ?? "").isEmpty, !file.hasDirectoryPath, parts.first == "/", parts.count > 2,
          parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.utf8.contains(0) })
    else { throw CocoaError(.fileReadInvalidFileName) }
    // macOS presents its system temporary roots as /var and /tmp.
    let root = ["var", "tmp"].contains(parts[1]) ? "/private" : "/"
    let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC
    var dir = open(root, flags)
    guard dir >= 0 else { throw CocoaError(.fileReadNoPermission) }
    for part in parts.dropFirst().dropLast() {
      var next = openat(dir, part, flags)
      if next < 0 && errno == ENOENT && create {
        mkdirat(dir, part, 0o700)
        next = openat(dir, part, flags)
      }
      close(dir)
      guard next >= 0 else { throw CocoaError(.fileReadNoPermission) }
      dir = next
    }
    return dir
  }
}
