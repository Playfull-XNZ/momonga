import Foundation

extension ReleaseVerifier {
  // Each outer signature covers a different icon. Check the actual executable
  // bytes on disposable build copies before embedding the alternative.
  static func verifyIconExecutables(_ base: URL, _ alternate: URL) throws {
    let fm = FileManager.default
    let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: work, withIntermediateDirectories: false,
                           attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: work) }
    let copies = try [base, alternate].enumerated().map { index, source in
      let attrs = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard attrs.isRegularFile == true, attrs.isSymbolicLink == false else {
        throw rejected("Expected a regular IME executable")
      }
      let copy = work.appendingPathComponent(String(index))
      try fm.copyItem(at: source, to: copy)
      try run("/usr/bin/codesign", ["--remove-signature", copy.path])
      return copy
    }
    guard fm.contentsEqual(atPath: copies[0].path, andPath: copies[1].path) else {
      throw rejected("Input icon variants contain different executable code")
    }
  }
}
