import CryptoKit
import Foundation

// The update code that shipped in 1.4.1. Installed 1.4.1 copies run it to find, download,
// check and unpack a new release, so every later release must keep passing it. Do not edit.
// parseGitHubRelease, sha256 and extractUpdate are copied unchanged from WanxiangUpdateManager,
// UpdateArchive and TrustedUpdate. checkAssets and checkNewer restate the conditions in
// updateApp, transfer and prepare. ReleaseVerifier.swift and swap.sh are unchanged copies.

struct CoreReleaseInfo: Equatable, Codable {
  let latestTag: String
  let publishedAt: Date?
  let releaseURL: URL?
  var downloadURL: URL? = nil
  var assetSizeBytes: Int64? = nil
  var digest: String?
  var signatureURL: URL?
  var signatureSize: Int64?
  var signatureDigest: String?
}

enum LegacyUpdater {
  static let version = "1.4.1"
  static let build = 17
  static let repo = "Playfull-XNZ/momonga"

  // WanxiangUpdateManager.parseGitHubRelease
  static func parseGitHubRelease(_ data: Data, apiURL url: URL) throws -> CoreReleaseInfo {
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tag = obj["tag_name"] as? String, !tag.isEmpty else {
      throw makeError(L("检查版本失败", "Failed to check version"))
    }
    let publishedAt = (obj["published_at"] as? String).flatMap { parseISO8601($0) }
    let htmlURL = (obj["html_url"] as? String).flatMap { URL(string: $0) }
    guard tag.range(of: #"^v[0-9]+(\.[0-9]+){2,3}$"#, options: .regularExpression) != nil else {
      throw makeError(L("版本格式无效", "Invalid release version"))
    }
    let assets = obj["assets"] as? [[String: Any]] ?? []
    let name = ReleaseVerifier.archiveName(version: String(tag.dropFirst()))
    let archive = assets.first { ($0["name"] as? String) == name }
    let sig = assets.first { ($0["name"] as? String) == name + ".sig" }
    let prefix = String(url.path.dropFirst("/repos".count).dropLast("latest".count)) + "download/" + tag + "/"
    func download(_ entry: [String: Any]?) -> URL? {
      guard let text = entry?["browser_download_url"] as? String,
            let url = URL(string: text), url.host == "github.com", url.scheme == "https",
            let filename = entry?["name"] as? String,
            url.path == prefix + filename else { return nil }
      return url
    }
    return CoreReleaseInfo(latestTag: tag, publishedAt: publishedAt, releaseURL: htmlURL,
      downloadURL: download(archive), assetSizeBytes: (archive?["size"] as? NSNumber)?.int64Value,
      digest: archive?["digest"] as? String, signatureURL: download(sig),
      signatureSize: (sig?["size"] as? NSNumber)?.int64Value, signatureDigest: sig?["digest"] as? String)
  }

  private static func parseISO8601(_ str: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: str) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: str)
  }

  private static func makeError(_ message: String) -> NSError {
    NSError(domain: "MomongaUpdater", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
  }

  // WanxiangUpdateManager.updateApp, before the download starts.
  static func checkAssets(_ release: CoreReleaseInfo) throws {
    guard release.downloadURL != nil, release.signatureURL != nil,
          release.assetSizeBytes != nil, let sigSize = release.signatureSize,
          sigSize == 64 else {
      throw makeError(L("缺少完整的签名更新包，请稍后重新检查", "Signed update unavailable. Check again later."))
    }
    // WanxiangUpdateManager.transfer
    for (url, size, digest) in [(release.downloadURL!, release.assetSizeBytes!, release.digest),
                                (release.signatureURL!, sigSize, release.signatureDigest)] {
      guard size > 0, size <= 1024 * 1024 * 1024, let digest,
            digest.range(of: "^sha256:[0-9a-f]{64}$", options: .regularExpression) != nil,
            url.scheme == "https", url.host == "github.com", url.path.contains("/releases/download/"),
            url.user == nil, url.password == nil, url.port == nil else {
        throw makeError(L("下载地址、文件大小或校验信息无效", "Invalid download URL, file size, or checksum"))
      }
    }
  }

  // UpdateArchive.sha256
  static func sha256(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
      hash.update(data: chunk)
    }
    return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  // TrustedUpdate.extractUpdate
  static func extractUpdate(_ archive: URL, to directory: URL, release: CoreReleaseInfo,
                            signature: Data, key: Curve25519.Signing.PublicKey) throws {
    let version = String(release.latestTag.dropFirst())
    let digest = try sha256(archive)
    guard release.digest == digest,
          key.isValidSignature(signature, for: ReleaseVerifier.manifest(version: version, digest: digest)) else {
      throw ReleaseVerifier.rejected(L("更新签名无效", "Invalid update signature"))
    }
    try ReleaseVerifier.extractRelease(archive, to: directory)
  }

  // TrustedUpdate.prepare, after verifyRelease: the new release against the installed 1.4.1.
  static func checkNewer(_ identity: ReleaseVerifier.Identity, tag: String) throws {
    let version = String(tag.dropFirst())
    guard identity.version == version, identity.build > build,
          version.compare(Self.version, options: .numeric) == .orderedDescending else {
      throw ReleaseVerifier.rejected(L("更新版本或发布者与已安装版本不匹配", "Release version or publisher mismatch"))
    }
  }
}
