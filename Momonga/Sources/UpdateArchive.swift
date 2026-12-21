import CryptoKit
import Foundation

// The macOS SDK ships libarchive without its C headers. Only use the stream
// reader, never the API that restores paths, ownership or links from the ZIP.
@_silgen_name("archive_read_new") private func zipNew() -> OpaquePointer?
@_silgen_name("archive_read_support_format_zip") private func zipSupport(_ a: OpaquePointer) -> Int32
@_silgen_name("archive_read_open_filename") private func zipOpen(_ a: OpaquePointer, _ name: UnsafePointer<CChar>, _ block: Int) -> Int32
@_silgen_name("archive_read_next_header") private func zipNext(_ a: OpaquePointer, _ entry: UnsafeMutablePointer<OpaquePointer?>) -> Int32
@_silgen_name("archive_read_data") private func zipRead(_ a: OpaquePointer, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int
@_silgen_name("archive_read_free") private func zipFree(_ a: OpaquePointer) -> Int32
@_silgen_name("archive_entry_pathname") private func zipPath(_ e: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("archive_entry_filetype") private func zipType(_ e: OpaquePointer) -> mode_t
@_silgen_name("archive_entry_hardlink") private func zipLink(_ e: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("archive_entry_is_encrypted") private func encrypted(_ e: OpaquePointer) -> Int32
@_silgen_name("archive_entry_size") private func zipSize(_ e: OpaquePointer) -> Int64

enum UpdateArchive {
  static func error(_ description: String) -> NSError {
    NSError(domain: "Momonga.Update", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
  }

  /// An oversized error document is still an HTTP failure, not a corrupt download.
  static func downloadError(status: Int?, received: Int64, total: Int64, limit: Int64,
                            domain: String, oversized: @autoclosure () -> NSError) -> NSError? {
    if let status, !(200...299).contains(status) {
      return NSError(domain: domain, code: status, userInfo: [NSLocalizedDescriptionKey:
        L("下载失败 (HTTP \(status))", "Download failed (HTTP \(status))")])
    }
    return received > limit || total > limit ? oversized() : nil
  }

  static func sha256(_ url: URL, isCancelled: (() -> Bool)? = nil) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
      try Task.checkCancellation()
      if isCancelled?() == true { throw CancellationError() }
      hash.update(data: chunk)
    }
    return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  static func verify(_ file: URL, size: Int64, digest: String, isCancelled: (() -> Bool)? = nil) throws {
    try Task.checkCancellation()
    if isCancelled?() == true { throw CancellationError() }
    guard let actual = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
          actual == size, try sha256(file, isCancelled: isCancelled) == digest else {
      throw error(L("文件不完整或已损坏，请重新下载。", "The file is incomplete or damaged. Download it again."))
    }
  }

  static func extractBackup(_ archive: URL, to directory: URL, allowedPaths: Set<String>,
                            maxBytes: Int64 = 64 * 1024 * 1024) throws {
    let paths = try extract(archive, to: directory, maxBytes: maxBytes, maxEntries: 128) { path in
      guard allowedPaths.contains(path) else {
        throw error(L("备份中含有非预期文件", "Unexpected file in backup"))
      }
      return true
    }
    guard !paths.isEmpty else { throw error(L("备份为空", "Empty backup")) }
  }

  /// Only create regular, non-executable files in a new, private directory.
  static func extract(_ archive: URL, to directory: URL, maxBytes: Int64, maxEntries: Int,
                      allow: (String) throws -> Bool) throws -> [String] {
    let invalid = error(L("压缩包无效或超出安全限制", "Invalid or oversized archive"))
    let fm = FileManager.default
    let attrs = try archive.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard attrs.isRegularFile == true, let size = attrs.fileSize, size > 0, size <= maxBytes + 1_048_576,
          let reader = zipNew() else { throw invalid }
    defer { _ = zipFree(reader) }
    guard zipSupport(reader) == 0, zipOpen(reader, archive.path, 64 * 1024) == 0 else { throw invalid }
    try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
          try fm.contentsOfDirectory(atPath: directory.path).isEmpty else { throw invalid }

    var names = Set<String>()
    var paths = [String]()
    var remaining = maxBytes
    var buffer = [UInt8](repeating: 0, count: 65536)
    var count = 0
    while true {
      try Task.checkCancellation()
      var ptr: OpaquePointer?
      let rc = zipNext(reader, &ptr)
      if rc == 1 { break } // ARCHIVE_EOF
      count += 1
      guard rc == 0, count <= maxEntries, let entry = ptr, let raw = zipPath(entry),
            var path = String(validatingUTF8: raw), path.utf8.count <= 1024,
            !path.contains("\\"), !path.contains(":"), path.rangeOfCharacter(from: .controlCharacters) == nil,
            zipLink(entry) == nil, encrypted(entry) == 0 else { throw invalid }
      let type = zipType(entry)
      if type == S_IFDIR, path.hasSuffix("/") { path.removeLast() }
      let parts = path.split(separator: "/", omittingEmptySubsequences: false)
      guard !parts.isEmpty, parts.count <= 12,
            parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }),
            names.insert(path.lowercased()).inserted else { throw invalid }
      if type == S_IFDIR { continue }
      let bytes = zipSize(entry)
      guard type == S_IFREG, bytes >= 0, bytes <= remaining else { throw invalid }
      remaining -= bytes
      if parts.first == "__MACOSX" || parts.last == ".DS_Store" { continue }
      guard try allow(path) else { continue }

      let output = directory.appendingPathComponent(path)
      try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
      let fd = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw invalid }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var written: Int64 = 0
      while true {
        try Task.checkCancellation()
        let length = buffer.withUnsafeMutableBytes { zipRead(reader, $0.baseAddress!, $0.count) }
        guard length >= 0, length <= bytes - written else { throw invalid }
        if length == 0 { break }
        try handle.write(contentsOf: Data(buffer[0..<length]))
        written += Int64(length)
      }
      try handle.close()
      guard written == bytes else { throw invalid }
      paths.append(path)
    }
    return paths
  }
}
