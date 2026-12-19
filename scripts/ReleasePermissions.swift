import Darwin
import Foundation

func verifyPermissions(bundle: URL) throws {
  let fm = FileManager.default
  func checkItem(_ url: URL) throws {
    var st = stat()
    guard lstat(url.path, &st) == 0 else {
      throw ReleaseVerifier.rejected("Cannot stat \(url.path)")
    }
    let kind = st.st_mode & S_IFMT
    let mode = st.st_mode & 0o7777
    if kind == S_IFLNK { return }
    guard (mode & 0o022) == 0 else {
      throw ReleaseVerifier.rejected("Group/world-writable mode \(String(mode, radix: 8)) at \(url.path)")
    }
    if kind == S_IFDIR {
      guard (mode & 0o555) == 0o555 else {
        throw ReleaseVerifier.rejected("Directory lacks 0555 (\(String(mode, radix: 8))) at \(url.path)")
      }
    } else if kind == S_IFREG {
      guard (mode & 0o444) == 0o444 else {
        throw ReleaseVerifier.rejected("File lacks 0444 (\(String(mode, radix: 8))) at \(url.path)")
      }
      let rel = url.path.hasPrefix(bundle.path + "/") ? String(url.path.dropFirst(bundle.path.count + 1)) : ""
      let isExecLocation = rel.hasPrefix("Contents/MacOS/") || url.pathExtension == "dylib"
      if (mode & 0o111) != 0 || isExecLocation {
        guard (mode & 0o555) == 0o555 else {
          throw ReleaseVerifier.rejected("Executable/dylib lacks 0555 (\(String(mode, radix: 8))) at \(url.path)")
        }
      }
    }
  }
  try checkItem(bundle)
  var traversalError: Error?
  guard let enumerator = fm.enumerator(
    at: bundle,
    includingPropertiesForKeys: nil,
    options: [],
    errorHandler: { _, error in traversalError = error; return false }
  ) else {
    throw ReleaseVerifier.rejected("Failed to enumerate \(bundle.path)")
  }
  for case let item as URL in enumerator {
    try checkItem(item)
  }
  if let traversalError { throw traversalError }
}
