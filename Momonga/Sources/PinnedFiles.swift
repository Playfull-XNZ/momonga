import Foundation

/// The third-party files Momonga installs only with these exact bytes. ModelScope holds a copy of
/// each under `files/<first 16 hex digits of the SHA-256>/<name>`.
extension Mirror {
  /// The files ModelScope holds, by their original address. Another one is one more line.
  static let pinned: [(url: URL, size: Int64, digest: String)] = [
    (WanxiangInstall.baseURL, WanxiangInstall.baseSize, WanxiangInstall.schemaDigest),
    (WanxiangInstall.grammarURL, WanxiangInstall.grammarSize, WanxiangInstall.grammarDigest),
    (WanxiangInstall.modelURL, WanxiangInstall.modelSize, WanxiangInstall.modelDigest),
    (IcePinyin.url, IcePinyin.size, IcePinyin.digest),
  ]

  /// Where to get a file, in order: ModelScope's copy when it holds these exact bytes, then the
  /// original address.
  static func sources(for url: URL, digest: String?) -> [URL] {
    guard let digest, let file = pinned.first(where: { $0.digest == digest }), digest.hasPrefix("sha256:") else { return [url] }
    // Under the pinned file's own name, whatever the asset is called now.
    return [copy(digest: digest, name: file.url.lastPathComponent), url]
  }
}
