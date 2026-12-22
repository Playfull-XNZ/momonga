import Foundation

/// Momonga's copy of its downloads on ModelScope, which is fast in mainland China. Every download
/// asks it first and GitHub second. It holds the app's releases under `app/` and the pinned
/// third-party files under `files/<first 16 hex digits of the SHA-256>/<name>`. The size and
/// digest decide what is installed, never the source.
enum Mirror {
  static let base = "https://www.modelscope.cn/models/Playfull/momonga-downloads/resolve/master/"

  static func url(_ path: String) -> URL { URL(string: base + path)! }

  /// Where ModelScope keeps a pinned file: `files/<first 16 hex digits of its SHA-256>/<name>`.
  static func copy(digest: String, name: String) -> URL {
    url("files/\(digest.dropFirst("sha256:".count).prefix(16))/\(name)")
  }

  /// An address Momonga downloads from: a GitHub release asset or a file in its ModelScope copy.
  static func isSource(_ url: URL) -> Bool {
    guard trusted(url), !url.pathComponents.contains("..") else { return false }
    #if MOMONGA_TESTS
    if url.host == "127.0.0.1" { return true }
    #endif
    switch url.host {
    case "github.com": return url.path.contains("/releases/download/")
    case "www.modelscope.cn": return url.absoluteString.hasPrefix(base)
    default: return false
    }
  }

  /// The hosts app and dictionary downloads may reach, redirects included: GitHub's releases and
  /// ModelScope with its download servers, over HTTPS only.
  static func trusted(_ url: URL?) -> Bool {
    guard let url else { return false }
    #if MOMONGA_TESTS
    if url.scheme == "http" && url.host == "127.0.0.1" { return true }
    #endif
    guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
          let host = url.host?.lowercased() else { return false }
    if ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com",
        "www.modelscope.cn"].contains(host) { return true }
    // cdn-lfs-cn-1.modelscope.cn and its siblings: one label, nothing above modelscope.cn.
    let prefix = "cdn-lfs-cn-", suffix = ".modelscope.cn"
    guard host.hasPrefix(prefix), host.hasSuffix(suffix), host.count > prefix.count + suffix.count else { return false }
    let region = host.dropFirst(prefix.count).dropLast(suffix.count)
    return region.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
  }
}
