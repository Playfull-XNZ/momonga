import AppKit
import Darwin
import Foundation

/// Finds and installs app updates. Installed copies since 1.3.9 look for the same release
/// feed, archive name and signature and run the same swap protocol, so keep them unchanged.
/// scripts/legacy/v1.4.1 checks every release against the 1.4.1 rules.
enum AppUpdate {
  /// The only release source, with its copy on ModelScope (`Mirror`). A custom source could be
  /// cleared, which turned update checks off.
  static let repo = "Playfull-XNZ/momonga"
  static let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!

  static var localVersion: String {
    "v" + ((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0")
  }

  /// A release without a package for this edition and chip is not an update.
  static func isNewer(_ remote: CoreReleaseInfo?, than local: String) -> Bool {
    guard let remote, remote.downloadURL != nil else { return false }
    let remoteClean = normalize(remote.latestTag)
    let localClean = normalize(local)
    guard !remoteClean.isEmpty, !localClean.isEmpty else { return false }
    return compare(remoteClean, localClean) > 0
  }

  static func normalize(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
  }

  static func compare(_ lhs: String, _ rhs: String) -> Int {
    let a = lhs.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
    let b = rhs.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
    for i in 0..<max(a.count, b.count) {
      let left = i < a.count ? a[i] : 0
      let right = i < b.count ? b[i] : 0
      if left != right { return left > right ? 1 : -1 }
    }
    return 0
  }

  static func error(_ message: String) -> NSError {
    NSError(domain: "MomongaUpdater", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
  }

  // MARK: - Release feed

  /// The newest release. ModelScope's `app/latest.json` is asked first. When it can't be read, or
  /// lists nothing newer than `local`, GitHub is asked too, so a release whose copy is still on
  /// its way is found; an unreachable GitHub then leaves ModelScope's answer. The newer one wins.
  /// Whichever answers, the signature, publisher and version checks that follow are the same.
  /// Where GitHub only trickles, that second question gets `githubWithin` seconds, so ModelScope's
  /// answer is never held up for long.
  static func fetchLatest(local: String = localVersion) async throws -> CoreReleaseInfo {
    try await latest(local: local, mirror: { try await fetchMirror() }, github: { try await fetchGitHub() })
  }

  static func latest(local: String, githubWithin: Double = 5, mirror: () async throws -> CoreReleaseInfo,
                     github: @escaping @Sendable () async throws -> CoreReleaseInfo) async throws -> CoreReleaseInfo {
    let copy = try? await mirror()
    if let copy, isNewer(copy, than: local) { return copy }
    do {
      let release = copy == nil ? try await github() : try await Download.within(githubWithin, github)
      return isNewer(release, than: local) ? release : copy ?? release
    } catch {
      if let copy { return copy }
      throw error
    }
  }

  static func fetchGitHub() async throws -> CoreReleaseInfo {
    let data: Data
    do {
      data = try await Download.data(from: apiURL, limit: 1 << 20, headers: ["Accept": "application/vnd.github+json"]) {
        $0?.scheme == "https" && $0?.host == "api.github.com"
      }
    } catch let error as URLError {
      throw error
    } catch {
      throw self.error(L("检查版本失败", "Failed to check version"))
    }
    return try parseGitHubRelease(data, apiURL: apiURL)
  }

  /// `app/latest.json` on ModelScope: version, build, tag, and for each file its name, path,
  /// size and SHA-256. It is untrusted until the signature check, so anything unexpected in it
  /// makes the whole list unusable.
  static let feedLimit = 64 << 10

  static func fetchMirror() async throws -> CoreReleaseInfo {
    try parseMirrorFeed(try await Download.data(from: Mirror.url("app/latest.json"), limit: feedLimit) { Mirror.trusted($0) })
  }

  static func parseMirrorFeed(_ data: Data, edition: Edition = .current) throws -> CoreReleaseInfo {
    let invalid = error(L("检查版本失败", "Failed to check version"))
    guard data.count <= feedLimit, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let version = obj["version"] as? String, let tag = obj["tag"] as? String, tag == "v" + version,
          tag.range(of: #"^v[0-9]+(\.[0-9]+){2,3}$"#, options: .regularExpression) != nil,
          let assets = obj["assets"] as? [[String: Any]], assets.count <= 16 else { throw invalid }
    var names = Set<String>()
    for flavor in [Edition.standard, .developer] {
      for chip in ReleaseVerifier.Architecture.allCases {
        let name = ReleaseVerifier.archiveName(version: version, architecture: chip, edition: flavor)
        names.formUnion([name, name + ".sig"])
      }
    }
    var files: [String: (size: Int64, digest: String)] = [:]
    for asset in assets {
      guard let name = asset["name"] as? String, names.contains(name), files[name] == nil,
            asset["path"] as? String == "app/\(tag)/\(name)",
            let size = (asset["size"] as? NSNumber)?.int64Value, size > 0, size <= 1 << 30,
            let sha = asset["sha256"] as? String, sha.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
      else { throw invalid }
      files[name] = (size, "sha256:" + sha)
    }
    let name = ReleaseVerifier.archiveName(version: version, edition: edition)
    let archive = files[name], signature = files[name + ".sig"]
    return CoreReleaseInfo(latestTag: tag, publishedAt: nil,
      releaseURL: URL(string: "https://github.com/\(repo)/releases/tag/\(tag)"),
      downloadURL: archive == nil ? nil : asset(tag, name), assetSizeBytes: archive?.size, digest: archive?.digest,
      signatureURL: signature == nil ? nil : asset(tag, name + ".sig"), signatureSize: signature?.size,
      signatureDigest: signature?.digest)
  }

  /// A file of a release on GitHub, the address both lists lead to.
  static func asset(_ tag: String, _ name: String) -> URL {
    URL(string: "https://github.com/\(repo)/releases/download/\(tag)/\(name)")!
  }

  /// Where a release file is downloaded from: ModelScope's copy, then GitHub.
  static func sources(_ url: URL, tag: String) -> [URL] {
    [Mirror.url("app/\(tag)/\(url.lastPathComponent)"), url]
  }

  static func parseGitHubRelease(_ data: Data, apiURL url: URL, edition: Edition = .current) throws -> CoreReleaseInfo {
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tag = obj["tag_name"] as? String, !tag.isEmpty else {
      throw error(L("检查版本失败", "Failed to check version"))
    }
    let publishedAt = (obj["published_at"] as? String).flatMap { parseISO8601($0) }
    let htmlURL = (obj["html_url"] as? String).flatMap { URL(string: $0) }
    guard tag.range(of: #"^v[0-9]+(\.[0-9]+){2,3}$"#, options: .regularExpression) != nil else {
      throw error(L("版本格式无效", "Invalid release version"))
    }
    let assets = obj["assets"] as? [[String: Any]] ?? []
    let name = ReleaseVerifier.archiveName(version: String(tag.dropFirst()), edition: edition)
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

  private static func parseISO8601(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
  }

  // MARK: - Installation

  /// Hooks into the shared update run that drives the update list.
  struct Run {
    var phase: @MainActor (_ text: String, _ progress: Double?) -> Void
    /// From the first of `from` that delivers exactly `size` bytes with `digest`.
    var download: @MainActor (_ from: [URL], _ to: URL, _ size: Int64, _ digest: String?) async throws -> Void
    var mayRestartNow: @MainActor () async -> Bool
    /// The swap is about to start and can no longer be cancelled.
    var commit: @MainActor () -> Void
    var awaitingRelaunch: @MainActor (Bool) -> Void
  }

  /// Download, verify and hand over to the swapper, then quit. The new version starts by itself.
  @MainActor static func install(checked: CoreReleaseInfo?, run: Run) async throws {
    let release = try await fetchLatest()
    // The two lists describe the same release alike, apart from the date only GitHub has.
    guard let checked, checked.latestTag == release.latestTag, checked.downloadURL == release.downloadURL,
          checked.assetSizeBytes == release.assetSizeBytes, checked.digest == release.digest,
          checked.signatureURL == release.signatureURL, checked.signatureSize == release.signatureSize,
          checked.signatureDigest == release.signatureDigest else {
      throw error(L("发布源或版本已变化，请重新检查更新", "Release changed. Check for updates again."))
    }
    try Task.checkCancellation()
    guard let url = release.downloadURL, let sigURL = release.signatureURL,
          let size = release.assetSizeBytes, let sigSize = release.signatureSize,
          sigSize == 64 else {
      throw error(L("缺少完整的签名更新包，请稍后重新检查", "Signed update unavailable. Check again later."))
    }
    if let blocker = TrustedUpdate.selfUpdateBlocker() { throw error(blocker.message) }
    let stage = try temporaryStage()
    defer { try? FileManager.default.removeItem(at: stage) }
    let archive = stage.appendingPathComponent(url.lastPathComponent)
    let signature = archive.appendingPathExtension("sig")
    try await run.download(sources(sigURL, tag: release.latestTag), signature, sigSize, release.signatureDigest)
    try await run.download(sources(url, tag: release.latestTag), archive, size, release.digest)
    try Task.checkCancellation()
    run.phase(L("正在校验发布者和安装包…", "Verifying publisher and packages…"), nil)
    let plan = try await TrustedUpdate.prepare(archive: archive, signature: signature, release: release, stage: stage)
    var startedSwap = false
    do {
      let deadline = ContinuousClock.now.advanced(by: .seconds(120))
      while !(await run.mayRestartNow()) {
        try Task.checkCancellation()
        if ContinuousClock.now >= deadline {
          throw error(L("输入法仍在使用或未响应，请结束输入后重试", "Input method busy or unavailable. Finish typing and try again."))
        }
        run.phase(L("等待当前操作结束后重启…", "Waiting for current work to finish…"), nil)
        try await Task.sleep(for: .milliseconds(300))
      }
      try Task.checkCancellation()
      run.commit()
      run.phase(L("正在后台重启…", "Restarting in the background…"), nil)
      let swapPID = try plan.start()
      startedSwap = true
      run.awaitingRelaunch(true)
      try? FileManager.default.removeItem(at: stage)
      NSApp.terminate(nil)
      // NSApp.terminate(nil) exits synchronously unless AppKit refused termination
      // (for example, a modal panel appeared concurrently). Wait briefly, then stop
      // the detached swapper and discard its stage before releasing busy state.
      try? await Task.sleep(for: .seconds(2))
      if swapPID > 1 {
        _ = kill(swapPID, SIGTERM)
        for _ in 0..<30 {
          var status: Int32 = 0
          let reaped = waitpid(swapPID, &status, WNOHANG)
          if reaped == swapPID || kill(swapPID, 0) != 0 { break }
          try? await Task.sleep(for: .milliseconds(50))
        }
        if kill(swapPID, 0) == 0 {
          _ = kill(swapPID, SIGKILL)
          for _ in 0..<10 {
            var status: Int32 = 0
            let reaped = waitpid(swapPID, &status, WNOHANG)
            if reaped == swapPID || kill(swapPID, 0) != 0 { break }
            try? await Task.sleep(for: .milliseconds(50))
          }
        }
      }
      plan.discard()
      run.awaitingRelaunch(false)
      throw error(L("无法自动重启应用，请关闭弹窗后重试。", "Unable to restart automatically. Close open dialogs and try again."))
    } catch {
      if !startedSwap { plan.discard() }
      throw error
    }
  }

  private static func temporaryStage() throws -> URL {
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent("momonga-update-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return stage
  }

  // MARK: - Outcome

  /// How the last update went. Shown once, in the update list.
  enum Outcome: Equatable {
    case updated(version: String)
    case restored(version: String, reason: String)

    var succeeded: Bool { if case .updated = self { return true } else { return false } }

    var message: String {
      switch self {
      case .updated(let version):
        return L("已更新到 \(version)", "Updated to \(version)")
      case .restored(let version, let reason):
        return L("更新失败，已恢复 \(version)。", "Update failed. Restored \(version). ") + reason
      }
    }
  }

  static var shortVersion: String { normalize(localVersion) }

  /// The swapper's last step before a rollback, recorded as failed-at since 2.0.
  static func reason(failedAt step: String?, restored: Bool) -> String {
    guard restored else {
      return L("部分文件没能恢复，如有异常请下载新版重新安装。", "Some files couldn’t be restored. If anything looks wrong, download and reinstall Momonga.")
    }
    switch step {
    case "prepared":
      return L("输入法没有及时退出，请结束输入后再试。", "The input method didn’t quit in time. Finish typing and try again.")
    case "switching":
      return L("无法替换应用文件，请确认“应用程序”文件夹可以写入后再试。", "Couldn’t replace the app. Make sure the Applications folder is writable, then try again.")
    case "launching":
      return L("新版本没有正常启动，请稍后再试。", "The new version didn’t start. Try again later.")
    default:
      return L("请稍后再试。", "Try again later.")
    }
  }

  /// Clear what earlier updates left behind and report a rollback that restored this
  /// version. The transaction that launched this process belongs to the running swapper.
  /// Folders of unfinished transactions are kept for `grace`, the swapper's longest run.
  static func sweep(app: URL = Bundle.main.bundleURL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                    temporary: URL = FileManager.default.temporaryDirectory, except launching: UUID? = nil,
                    version: String = shortVersion, now: Date = Date(), grace: TimeInterval = 600) -> Outcome? {
    let fm = FileManager.default
    func age(_ url: URL) -> TimeInterval {
      let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
      return now.timeIntervalSince(date)
    }
    func ids(in folder: URL, prefix: String) -> [(UUID, URL)] {
      ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
        .compactMap { url in
          let name = url.lastPathComponent
          guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))) else { return nil }
          return (id, url)
        }
    }
    var outcome: Outcome?
    var swept = Set<UUID>()
    for (id, stage) in ids(in: app.deletingLastPathComponent(), prefix: ".momonga-update-") where id != launching {
      let state = (try? String(contentsOf: stage.appendingPathComponent("state"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      let finished = ["committed", "rolled-back", "recovery-required"].contains(state ?? "")
      guard finished || age(stage) > grace else { continue }
      let record = (try? Data(contentsOf: stage.appendingPathComponent("transaction.plist")))
        .flatMap { try? PropertyListDecoder().decode([String: String].self, from: $0) }
      // Only the version that started the update was restored. Older folders stay silent.
      if state == "rolled-back" || state == "recovery-required", record?["fromVersion"] == version {
        let step = (try? String(contentsOf: stage.appendingPathComponent("failed-at"), encoding: .utf8))?
          .trimmingCharacters(in: .whitespacesAndNewlines)
        outcome = .restored(version: version, reason: reason(failedAt: step, restored: state == "rolled-back"))
      }
      try? fm.removeItem(at: stage)
      try? fm.removeItem(at: TrustedUpdate.Swap.imeStageDirectory(in: home, id: id))
      swept.insert(id)
    }
    let support = home.appendingPathComponent("Library/Application Support/Momonga", isDirectory: true)
    for (id, stage) in ids(in: support, prefix: ".update-") where id != launching && !swept.contains(id) {
      let partner = TrustedUpdate.Swap.directory(for: app, id: id)
      if !fm.fileExists(atPath: partner.path), age(stage) > grace { try? fm.removeItem(at: stage) }
    }
    // Downloads and input method installs only run inside this single instance.
    for (_, stage) in ids(in: support, prefix: ".install-") + ids(in: temporary, prefix: "momonga-update-")
    where age(stage) > grace {
      try? fm.removeItem(at: stage)
    }
    return outcome
  }

  /// After the swapper launched this version: wait until it commits, then report success.
  /// A rollback quits this process, so there is nothing to report in that case.
  static func awaitTransaction(_ id: UUID, app: URL = Bundle.main.bundleURL, version: String = shortVersion,
                               poll: Duration = .milliseconds(500), timeout: Duration = .seconds(300)) async -> Outcome? {
    let stage = TrustedUpdate.Swap.directory(for: app, id: id)
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      guard FileManager.default.fileExists(atPath: stage.path) else { return .updated(version: version) }
      let state = (try? String(contentsOf: stage.appendingPathComponent("state"), encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if state == "committed" { return .updated(version: version) }
      if ["recovering", "rolled-back", "recovery-required"].contains(state ?? "") { return nil }
      try? await Task.sleep(for: poll)
    }
    return nil
  }
}
