import AppKit
import Carbon
import Foundation

/// Cloud update targets managed by Momonga.
enum CloudUpdateKind: String, CaseIterable, Identifiable {
  case wanxiangDicts
  case wanxiangSchema
  case wanxiangGrammar
  case momongaApp

  var id: String { rawValue }

  var title: String {
    switch self {
    case .wanxiangDicts: return L("万象词库", "Wanxiang Dictionaries")
    case .wanxiangSchema: return L("万象拼音方案", "Wanxiang Schema")
    case .wanxiangGrammar: return L("万象语法模型", "Wanxiang Grammar Model")
    case .momongaApp: return L("小飞鼠应用与输入法", "Momonga App & IME")
    }
  }
}

struct RemoteAssetInfo: Equatable, Codable {
  let versionLabel: String
  let updatedAt: Date?
  let downloadURL: URL
  let sizeBytes: Int64
  let releasePageURL: URL?
}

struct CoreReleaseInfo: Equatable, Codable {
  let latestTag: String
  let publishedAt: Date?
  let releaseURL: URL?
  var downloadURL: URL? = nil
  var assetSizeBytes: Int64? = nil
}

/// Checks & applies cloud updates for Wanxiang dictionaries, schema, and grammar model
/// via GitHub Releases, plus checks Momonga app releases.
/// Strictly preserves user `*.custom.yaml`, `personal.dict.yaml`, `custom_dicts/`,
/// `*.userdb/`, `installation.yaml`, `user.yaml`, and `lua/user_dict_guard.lua`.
@MainActor
final class WanxiangUpdateManager: ObservableObject {
  static let shared = WanxiangUpdateManager()

  // Local installed state
  @Published private(set) var localSchemaVersion: String = ""
  @Published private(set) var localDictsDate: Date?
  @Published private(set) var localGrammarDate: Date?
  @Published private(set) var localGrammarSizeBytes: Int64 = 0
  @Published private(set) var localAppVersion: String = ""
  @Published private(set) var localIMEVersion: String = ""

  // Remote cloud metadata
  @Published private(set) var remoteDicts: RemoteAssetInfo?
  @Published private(set) var remoteSchema: RemoteAssetInfo?
  @Published private(set) var remoteGrammar: RemoteAssetInfo?
  @Published private(set) var remoteMomongaRelease: CoreReleaseInfo?

  // Progress & status
  @Published private(set) var isChecking = false
  @Published private(set) var lastCheckedAt: Date?
  @Published private(set) var checkError: String?
  @Published private(set) var activeUpdateKind: CloudUpdateKind?
  @Published private(set) var activePhase: String = ""
  @Published private(set) var activeProgress: Double?
  @Published private(set) var isUpdatingAll = false
  @Published private(set) var batchIndex: Int = 0
  @Published private(set) var batchTotal: Int = 0
  @Published var lastActionFeedback: (ok: Bool, text: String)?

  var isBusy: Bool {
    activeUpdateKind != nil || isUpdatingAll
  }

  private var activeDownloadTask: Task<Void, Never>?
  private var activeSessionDownload: URLSessionDownloadTask?
  private var activeRunID: UUID?

  private let rimeDir: URL
  private let metaURL: URL

  private struct PersistedMeta: Codable {
    var lastCheckedAt: Date?
    var dictAssetUpdatedAt: Date?
    var grammarAssetUpdatedAt: Date?
    var remoteDicts: RemoteAssetInfo?
    var remoteSchema: RemoteAssetInfo?
    var remoteGrammar: RemoteAssetInfo?
    var remoteMomongaRelease: CoreReleaseInfo?
  }

  private var meta = PersistedMeta()

  private init() {
    rimeDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Rime", isDirectory: true)
    metaURL = SettingsStore.shared.appSupportDir.appendingPathComponent("update_state.json")
    loadMeta()
    refreshLocalInfo()
  }

  // MARK: - Local Inspection

  func refreshLocalInfo() {
    let fm = FileManager.default

    // 1. Wanxiang version.txt
    let versionFile = rimeDir.appendingPathComponent("version.txt")
    if let raw = try? String(contentsOf: versionFile, encoding: .utf8) {
      localSchemaVersion = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
      localSchemaVersion = ""
    }

    // 2. Local dicts/ newest mtime
    let dictsDir = rimeDir.appendingPathComponent("dicts", isDirectory: true)
    if let items = try? fm.contentsOfDirectory(at: dictsDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
      let newest = items
        .filter { $0.pathExtension == "yaml" }
        .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        .max()
      localDictsDate = (newest != nil) ? (meta.dictAssetUpdatedAt ?? newest) : nil
    } else {
      localDictsDate = nil
    }

    // 3. Local wanxiang-lts-zh-hans.gram
    let gramURL = rimeDir.appendingPathComponent("wanxiang-lts-zh-hans.gram")
    if let vals = try? gramURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) {
      localGrammarDate = meta.grammarAssetUpdatedAt ?? vals.contentModificationDate
      localGrammarSizeBytes = Int64(vals.fileSize ?? 0)
    } else {
      localGrammarDate = nil
      localGrammarSizeBytes = 0
    }

    // 4. Local Momonga App & IME versions
    let appShort = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.2.0"
    localAppVersion = "v\(appShort)"

    let imePlist = fm.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Input Methods/Momonga.app/Contents/Info.plist")
    if let dict = NSDictionary(contentsOf: imePlist) as? [String: Any],
       let ver = (dict["CFBundleShortVersionString"] as? String) ?? (dict["CFBundleVersion"] as? String) {
      localIMEVersion = "v\(ver)"
    } else {
      localIMEVersion = ""
    }
  }

  // MARK: - Update Availability Checks

  var hasDictsUpdate: Bool {
    guard let remote = remoteDicts, let remoteDate = remote.updatedAt else { return false }
    guard let localDate = localDictsDate else { return true }
    return remoteDate.timeIntervalSince(localDate) > 3600
  }

  var hasSchemaUpdate: Bool {
    guard let remote = remoteSchema else { return false }
    let localClean = Self.normalizeVersion(localSchemaVersion)
    let remoteClean = Self.normalizeVersion(remote.versionLabel)
    guard !remoteClean.isEmpty else { return false }
    if localClean.isEmpty { return true }
    return Self.compareSemver(remoteClean, localClean) > 0
  }

  var hasGrammarUpdate: Bool {
    guard let remote = remoteGrammar, let remoteDate = remote.updatedAt else { return false }
    guard let localDate = localGrammarDate else { return true }
    return remoteDate.timeIntervalSince(localDate) > 3600
  }

  var hasMomongaAppUpdate: Bool {
    guard let remote = remoteMomongaRelease else { return false }
    let localClean = Self.normalizeVersion(localAppVersion)
    let remoteClean = Self.normalizeVersion(remote.latestTag)
    guard !remoteClean.isEmpty, !localClean.isEmpty else { return false }
    return Self.compareSemver(remoteClean, localClean) > 0
  }

  var availableUpdateKinds: [CloudUpdateKind] {
    var list: [CloudUpdateKind] = []
    // Always apply Schema BEFORE Dicts so fresh nightly dicts aren't overwritten by older schema-bundled dicts!
    if hasSchemaUpdate { list.append(.wanxiangSchema) }
    if hasDictsUpdate { list.append(.wanxiangDicts) }
    if hasGrammarUpdate { list.append(.wanxiangGrammar) }
    if hasMomongaAppUpdate { list.append(.momongaApp) }
    return list
  }

  var availableUpdateCount: Int {
    availableUpdateKinds.count
  }

  var hasAnyAvailableUpdate: Bool {
    !availableUpdateKinds.isEmpty
  }

  // MARK: - Automatic Background Check (24h throttle)

  func runAutoCheckIfNeeded(settings: AppSettings) {
    guard settings.autoCheckUpdates else { return }
    let needsMomongaCheck = !Self.cleanRepoSlug(settings.momongaReleaseRepo).isEmpty && remoteMomongaRelease == nil
    let hasCachedRemote = (remoteDicts != nil || remoteSchema != nil || remoteGrammar != nil) && !needsMomongaCheck
    if hasCachedRemote, let last = lastCheckedAt, Date().timeIntervalSince(last) < 24 * 3600 {
      return
    }
    Task {
      await checkAll(momongaRepo: settings.momongaReleaseRepo, silent: true)
      if settings.autoUpdateWanxiangDicts, hasDictsUpdate, activeUpdateKind == nil {
        startUpdate(.wanxiangDicts, silent: true)
      }
    }
  }

  // MARK: - Check GitHub Releases

  func clearMomongaRelease() {
    remoteMomongaRelease = nil
    meta.remoteMomongaRelease = nil
    saveMeta()
  }

  func checkAll(momongaRepo: String = "", silent: Bool = false) async {
    guard !isChecking else { return }
    isChecking = true
    if !silent {
      checkError = nil
      lastActionFeedback = nil
    }
    refreshLocalInfo()

    async let dictRes = Self.fetchGitHubAsset(
      apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/tags/dict-nightly",
      assetName: "base-dicts.zip"
    )
    async let schemaRes = Self.fetchGitHubAsset(
      apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/latest",
      assetName: "rime-wanxiang-base.zip"
    )
    async let gramRes = Self.fetchGitHubAsset(
      apiURL: "https://api.github.com/repos/amzxyz/RIME-LMDG/releases/tags/LTS",
      assetName: "wanxiang-lts-zh-hans.gram"
    )

    let cleanRepo = Self.cleanRepoSlug(momongaRepo)
    var momongaError: String?
    async let momongaResult: Result<CoreReleaseInfo, Error>? = {
      guard !cleanRepo.isEmpty else { return nil }
      do {
        let rel = try await Self.fetchGitHubReleaseTag(apiURL: "https://api.github.com/repos/\(cleanRepo)/releases/latest")
        return .success(rel)
      } catch {
        return .failure(error)
      }
    }()

    var firstError: String?
    do {
      remoteDicts = try await dictRes
    } catch {
      firstError = firstError ?? error.localizedDescription
    }
    do {
      remoteSchema = try await schemaRes
    } catch {
      firstError = firstError ?? error.localizedDescription
    }
    do {
      remoteGrammar = try await gramRes
    } catch {
      firstError = firstError ?? error.localizedDescription
    }
    if let res = await momongaResult {
      switch res {
      case .success(let rel):
        remoteMomongaRelease = rel
      case .failure(let err):
        remoteMomongaRelease = nil
        momongaError = L("小飞鼠发布源检查失败：\(err.localizedDescription)", "Momonga repo check failed: \(err.localizedDescription)")
      }
    } else {
      remoteMomongaRelease = nil
    }

    isChecking = false
    if remoteDicts != nil || remoteSchema != nil || remoteGrammar != nil {
      let now = Date()
      lastCheckedAt = now
      meta.lastCheckedAt = now
      meta.remoteDicts = remoteDicts
      meta.remoteSchema = remoteSchema
      meta.remoteGrammar = remoteGrammar
      meta.remoteMomongaRelease = remoteMomongaRelease
      saveMeta()
      checkError = silent ? nil : momongaError
    } else if !silent {
      checkError = firstError ?? momongaError ?? L("无法连接到更新服务器", "Unable to reach update server")
    }
  }

  // MARK: - Download & Safe Install

  func startUpdate(_ kind: CloudUpdateKind, momongaRepo: String = "", silent: Bool = false) {
    guard !isBusy else { return }
    let runID = UUID()
    activeRunID = runID
    activeUpdateKind = kind
    activePhase = L("准备下载…", "Preparing download…")
    activeProgress = 0
    if !silent { lastActionFeedback = nil }

    activeDownloadTask = Task { [weak self] in
      guard let self else { return }
      do {
        let msg = try await self.performSingleUpdate(kind, momongaRepo: momongaRepo, deployAfter: true)
        if self.activeRunID == runID, !silent, let msg {
          self.lastActionFeedback = (true, msg)
        }
      } catch is CancellationError {
        if self.activeRunID == runID, !silent {
          self.lastActionFeedback = nil
        }
      } catch {
        if self.activeRunID == runID, !silent {
          self.lastActionFeedback = (
            false,
            L("更新失败：\(error.localizedDescription)", "Update failed: \(error.localizedDescription)")
          )
        }
      }
      if self.activeRunID == runID {
        self.activeRunID = nil
        self.activeUpdateKind = nil
        self.activePhase = ""
        self.activeProgress = nil
        self.activeSessionDownload = nil
        self.activeDownloadTask = nil
      }
    }
  }

  /// Updates all outdated components in sequence (Dicts -> Schema -> Grammar -> single Rime deploy -> Momonga App self-update).
  func startUpdateAll(momongaRepo: String = "") {
    guard !isBusy else { return }
    let runID = UUID()
    activeRunID = runID
    isUpdatingAll = true
    lastActionFeedback = nil
    checkError = nil

    activeDownloadTask = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.activeRunID == runID {
          self.activeRunID = nil
          self.isUpdatingAll = false
          self.batchIndex = 0
          self.batchTotal = 0
          self.activeUpdateKind = nil
          self.activePhase = ""
          self.activeProgress = nil
          self.activeSessionDownload = nil
          self.activeDownloadTask = nil
        }
      }

      if self.remoteDicts == nil && self.remoteSchema == nil && self.remoteGrammar == nil {
        await self.checkAll(momongaRepo: momongaRepo, silent: false)
      }

      let queue = self.availableUpdateKinds
      guard !queue.isEmpty else {
        self.lastActionFeedback = (true, L("全部组件均已是最新版本", "Everything is already up to date"))
        return
      }

      self.batchTotal = queue.count
      var updatedNames: [String] = []
      var failedNames: [String] = []
      var needsRimeDeploy = false
      var willRelaunchApp = false

      for (idx, kind) in queue.enumerated() {
        if Task.isCancelled { break }
        self.batchIndex = idx + 1
        self.activeUpdateKind = kind
        self.activePhase = L("准备下载…", "Preparing download…")
        self.activeProgress = 0

        // Deploy Rime once BEFORE self-updating Momonga (since app update relaunches the process)
        if kind == .momongaApp && needsRimeDeploy {
          self.activePhase = L("正在重新部署输入法…", "Deploying input method…")
          self.activeProgress = nil
          _ = RimeConfigManager.shared.deploy()
          self.refreshLocalInfo()
          needsRimeDeploy = false
        }

        do {
          _ = try await self.performSingleUpdate(kind, momongaRepo: momongaRepo, deployAfter: false)
          updatedNames.append(kind.title)
          if kind != .momongaApp {
            needsRimeDeploy = true
          } else if self.remoteMomongaRelease?.downloadURL != nil {
            willRelaunchApp = true
          }
        } catch is CancellationError {
          break
        } catch {
          failedNames.append("\(kind.title)（\(error.localizedDescription)）")
        }
      }

      if needsRimeDeploy {
        self.activePhase = L("正在重新部署输入法…", "Deploying input method…")
        self.activeProgress = nil
        _ = RimeConfigManager.shared.deploy()
        self.refreshLocalInfo()
      }

      if willRelaunchApp {
        return
      }

      if Task.isCancelled {
        if !updatedNames.isEmpty {
          self.lastActionFeedback = (
            true,
            L("已取消剩余更新（已完成：\(updatedNames.joined(separator: "、"))）", "Cancelled remaining updates (completed: \(updatedNames.joined(separator: ", ")))")
          )
        }
      } else if failedNames.isEmpty {
        self.lastActionFeedback = (
          true,
          L("全部更新完成：\(updatedNames.joined(separator: "、"))", "Updated all: \(updatedNames.joined(separator: ", "))")
        )
      } else if updatedNames.isEmpty {
        self.lastActionFeedback = (
          false,
          L("更新失败：\(failedNames.joined(separator: "；"))", "Update failed: \(failedNames.joined(separator: "; "))")
        )
      } else {
        self.lastActionFeedback = (
          false,
          L("已完成 \(updatedNames.joined(separator: "、"))；失败：\(failedNames.joined(separator: "；"))", "Completed \(updatedNames.joined(separator: ", ")); failed: \(failedNames.joined(separator: "; "))")
        )
      }
    }
  }

  /// Downloads and installs Wanxiang Schema + Dictionaries + Grammar Model from scratch (for fresh setups),
  /// then triggers a single Rime deploy.
  func startFreshWanxiangInstall() {
    guard !isBusy else { return }
    let runID = UUID()
    activeRunID = runID
    isUpdatingAll = true
    lastActionFeedback = nil
    checkError = nil

    activeDownloadTask = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.activeRunID == runID {
          self.activeRunID = nil
          self.isUpdatingAll = false
          self.batchIndex = 0
          self.batchTotal = 0
          self.activeUpdateKind = nil
          self.activePhase = ""
          self.activeProgress = nil
          self.activeSessionDownload = nil
          self.activeDownloadTask = nil
        }
      }

      let queue: [CloudUpdateKind] = [.wanxiangSchema, .wanxiangDicts, .wanxiangGrammar]
      self.batchTotal = queue.count
      var installedAny = false

      for (idx, kind) in queue.enumerated() {
        if Task.isCancelled { break }
        self.batchIndex = idx + 1
        self.activeUpdateKind = kind
        self.activePhase = L("准备下载 \(kind.title)…", "Preparing \(kind.title)…")
        self.activeProgress = 0
        do {
          _ = try await self.performSingleUpdate(kind, momongaRepo: "", deployAfter: false)
          installedAny = true
        } catch is CancellationError {
          break
        } catch {
          self.lastActionFeedback = (
            false,
            L("\(kind.title) 下载失败：\(error.localizedDescription)", "\(kind.title) failed: \(error.localizedDescription)")
          )
          break
        }
      }

      if installedAny {
        self.activePhase = L("正在部署万象拼音…", "Deploying Wanxiang Pinyin…")
        self.activeProgress = nil
        _ = RimeConfigManager.shared.deploy()
        self.refreshLocalInfo()
        if self.lastActionFeedback == nil && !Task.isCancelled {
          self.lastActionFeedback = (true, L("万象拼音与词库已安装就绪", "Wanxiang Pinyin & dictionaries ready"))
        }
      }
    }
  }

  private func performSingleUpdate(_ kind: CloudUpdateKind, momongaRepo: String, deployAfter: Bool) async throws -> String? {
    if kind == .momongaApp {
      return try await performMomongaSelfUpdate(momongaRepo: momongaRepo)
    }

    let asset: RemoteAssetInfo
    switch kind {
    case .wanxiangDicts:
      if let existing = self.remoteDicts {
        asset = existing
      } else {
        asset = try await Self.fetchGitHubAsset(
          apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/tags/dict-nightly",
          assetName: "base-dicts.zip"
        )
        self.remoteDicts = asset
      }
    case .wanxiangSchema:
      if let existing = self.remoteSchema {
        asset = existing
      } else {
        asset = try await Self.fetchGitHubAsset(
          apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/latest",
          assetName: "rime-wanxiang-base.zip"
        )
        self.remoteSchema = asset
      }
    case .wanxiangGrammar:
      if let existing = self.remoteGrammar {
        asset = existing
      } else {
        asset = try await Self.fetchGitHubAsset(
          apiURL: "https://api.github.com/repos/amzxyz/RIME-LMDG/releases/tags/LTS",
          assetName: "wanxiang-lts-zh-hans.gram"
        )
        self.remoteGrammar = asset
      }
    case .momongaApp:
      return nil
    }

    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("momonga-update-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let downloadDest = tmpDir.appendingPathComponent(asset.downloadURL.lastPathComponent)
    try await self.downloadFile(from: asset.downloadURL, to: downloadDest, expectedSize: asset.sizeBytes)
    try Task.checkCancellation()

    self.activeProgress = nil
    self.activePhase = L("正在安装并保留个人配置…", "Installing while preserving custom files…")

    switch kind {
    case .wanxiangDicts:
      let count = try await Task.detached(priority: .userInitiated) { [rimeDir = self.rimeDir] in
        try Self.installWanxiangDictsZip(downloadDest, into: rimeDir)
      }.value
      self.meta.dictAssetUpdatedAt = asset.updatedAt ?? Date()
      self.saveMeta()
      if deployAfter {
        self.activePhase = L("正在重新部署…", "Deploying…")
        _ = RimeConfigManager.shared.deploy()
      }
      self.refreshLocalInfo()
      return L("万象词库已更新（\(count) 个词表）并重新部署", "Wanxiang dictionaries updated (\(count) files) and deployed")

    case .wanxiangSchema:
      let count = try await Task.detached(priority: .userInitiated) { [rimeDir = self.rimeDir] in
        try Self.installWanxiangSchemaZip(downloadDest, into: rimeDir)
      }.value
      if deployAfter {
        self.activePhase = L("正在重新部署…", "Deploying…")
        _ = RimeConfigManager.shared.deploy()
      }
      self.refreshLocalInfo()
      return L("万象拼音已更新至 \(asset.versionLabel)（\(count) 项文件）并重新部署", "Wanxiang schema updated to \(asset.versionLabel) (\(count) files) and deployed")

    case .wanxiangGrammar:
      try await Task.detached(priority: .userInitiated) { [rimeDir = self.rimeDir] in
        try Self.installGrammarModel(downloadDest, into: rimeDir)
      }.value
      self.meta.grammarAssetUpdatedAt = asset.updatedAt ?? Date()
      self.saveMeta()
      if deployAfter {
        self.activePhase = L("正在重新部署…", "Deploying…")
        _ = RimeConfigManager.shared.deploy()
      }
      self.refreshLocalInfo()
      return L("万象语法模型已更新并重新部署", "Wanxiang grammar model updated and deployed")

    case .momongaApp:
      return nil
    }
  }

  /// Downloads a Momonga GitHub Release `.zip`, verifies `小飞鼠.app` (and optional `Momonga.app`),
  /// updates the input method in-place if bundled, and atomically swaps + relaunches `/Applications/小飞鼠.app`.
  private func performMomongaSelfUpdate(momongaRepo: String) async throws -> String? {
    var release = self.remoteMomongaRelease
    if release == nil {
      let slug = Self.cleanRepoSlug(momongaRepo)
      guard !slug.isEmpty else {
        throw Self.makeError(L("请先设置小飞鼠发布仓库", "Configure a Momonga release repo first"))
      }
      let fetched = try await Self.fetchGitHubReleaseTag(apiURL: "https://api.github.com/repos/\(slug)/releases/latest")
      self.remoteMomongaRelease = fetched
      self.meta.remoteMomongaRelease = fetched
      self.saveMeta()
      release = fetched
    }

    guard let release else {
      throw Self.makeError(L("未找到小飞鼠新版本", "No Momonga release found"))
    }
    guard let downloadURL = release.downloadURL else {
      if let pageURL = release.releaseURL {
        NSWorkspace.shared.open(pageURL)
        return L("已打开发布页，请手动下载安装包", "Opened release page for manual download")
      }
      throw Self.makeError(L("该版本未提供 .zip 自动更新包", "Release has no .zip update archive"))
    }

    let stageDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("momonga-self-update-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)

    do {
      let zipDest = stageDir.appendingPathComponent(downloadURL.lastPathComponent)
      try await self.downloadFile(from: downloadURL, to: zipDest, expectedSize: release.assetSizeBytes ?? 0)
      try Task.checkCancellation()

      self.activeProgress = nil
      self.activePhase = L("正在校验安装包…", "Verifying update package…")

      let currentIconStyle = RimeConfigManager.shared.currentExternalIconStyle()
      let extracted = try await Task.detached(priority: .userInitiated) {
        try Self.extractAndVerifyMomongaZip(zipDest, stageDir: stageDir)
      }.value
      try Task.checkCancellation()

      // 1. Update bundled Momonga.app input method if included in the release zip.
      // Pass restartIME: false because applyExternalIconStyle immediately follows and performs a single clean restart.
      if let newIMEURL = extracted.imeAppURL {
        self.activePhase = L("正在更新小飞鼠输入法…", "Updating Momonga Input Method…")
        try await Task.detached(priority: .userInitiated) {
          try Self.installUpdatedInputMethod(from: newIMEURL, restartIME: false)
        }.value
        _ = RimeConfigManager.shared.applyExternalIconStyle(currentIconStyle)
      }

      // 2. Atomically swap & relaunch `/Applications/小飞鼠.app` via a detached helper script
      let targetAppURL = Self.resolveInstalledAppBundleURL()
      self.activePhase = L("正在安装小飞鼠 \(release.latestTag) 并重启…", "Installing Momonga \(release.latestTag) and relaunching…")
      try Self.scheduleAppSwapAndRelaunch(stagedAppURL: extracted.studioAppURL, targetAppURL: targetAppURL, stageDir: stageDir)

      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
        NSApp.terminate(nil)
      }
      return L("正在重启至小飞鼠 \(release.latestTag)…", "Relaunching into Momonga \(release.latestTag)…")
    } catch {
      try? FileManager.default.removeItem(at: stageDir)
      throw error
    }
  }

  func cancelUpdate() {
    activeRunID = nil
    activeSessionDownload?.cancel()
    activeSessionDownload = nil
    activeDownloadTask?.cancel()
    activeDownloadTask = nil
    isUpdatingAll = false
    batchIndex = 0
    batchTotal = 0
    activeUpdateKind = nil
    activePhase = ""
    activeProgress = nil
  }

  // MARK: - Safe Installers (Nonisolated, Preserving All User Data)

  private nonisolated static func installWanxiangDictsZip(_ zipURL: URL, into rimeDir: URL) throws -> Int {
    let fm = FileManager.default
    let stageDir = zipURL.deletingLastPathComponent().appendingPathComponent("unzipped", isDirectory: true)
    try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
    try unzipWithDitto(zipURL, to: stageDir)

    let targetDictsDir = rimeDir.appendingPathComponent("dicts", isDirectory: true)
    try fm.createDirectory(at: targetDictsDir, withIntermediateDirectories: true)

    // Recursively find *.dict.yaml (supports flat zip root, nested dicts/, or single wrapper folder).
    var dictFiles: [URL] = []
    if let enumerator = fm.enumerator(
      at: stageDir,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) {
      for case let url as URL in enumerator {
        if url.lastPathComponent == "__MACOSX" {
          enumerator.skipDescendants()
          continue
        }
        if url.lastPathComponent.hasSuffix(".dict.yaml") {
          dictFiles.append(url)
        }
      }
    }
    guard !dictFiles.isEmpty else {
      throw makeError(L("词库包中未找到词表文件", "No dictionary files found in archive"))
    }

    var copied = 0
    for src in dictFiles {
      let dst = targetDictsDir.appendingPathComponent(src.lastPathComponent)
      try replaceFileAtomically(from: src, to: dst)
      copied += 1
    }
    return copied
  }

  private nonisolated static func installWanxiangSchemaZip(_ zipURL: URL, into rimeDir: URL) throws -> Int {
    let fm = FileManager.default
    try fm.createDirectory(at: rimeDir, withIntermediateDirectories: true)
    let stageDir = zipURL.deletingLastPathComponent().appendingPathComponent("unzipped", isDirectory: true)
    try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
    try unzipWithDitto(zipURL, to: stageDir)

    // Determine content root (handle archives wrapped in a single top folder)
    var contentRoot = stageDir
    if let topItems = try? fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: [.isDirectoryKey]) {
      let visible = topItems.filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "__MACOSX" }
      if visible.count == 1,
         let isDir = try? visible[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory,
         isDir {
        contentRoot = visible[0]
      }
    }

    let protectedTopLevel: Set<String> = [
      "installation.yaml",
      "user.yaml",
      "personal.dict.yaml",
      "custom_phrase.dict.yaml",
      "custom_dicts",
      "custom",
      "sync",
      "build",
      "__MACOSX",
    ]
    let preserveExistingFiles: Set<String> = [
      "custom_phrase.txt",
    ]

    var count = 0
    guard let enumerator = fm.enumerator(
      at: contentRoot,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) else {
      throw makeError(L("无法读取方案压缩包", "Unable to read schema archive"))
    }

    let rootPath = contentRoot.standardizedFileURL.path
    for case let itemURL as URL in enumerator {
      let fullPath = itemURL.standardizedFileURL.path
      guard fullPath.hasPrefix(rootPath + "/") else { continue }
      let rel = String(fullPath.dropFirst(rootPath.count + 1))
      let firstComp = rel.split(separator: "/").first.map(String.init) ?? rel

      // Never overwrite user configs, custom dicts, userdbs, sync folders, or custom Lua guards
      let isExistingPreserved = !rel.contains("/")
        && preserveExistingFiles.contains(firstComp)
        && fm.fileExists(atPath: rimeDir.appendingPathComponent(rel).path)
      if protectedTopLevel.contains(firstComp)
        || firstComp.hasSuffix(".userdb")
        || firstComp.hasSuffix(".userdb.txt")
        || (!rel.contains("/") && firstComp.hasSuffix(".custom.yaml"))
        || rel == "lua/user_dict_guard.lua"
        || isExistingPreserved {
        if (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
          enumerator.skipDescendants()
        }
        continue
      }

      let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
      let dstURL = rimeDir.appendingPathComponent(rel)
      if isDir {
        try fm.createDirectory(at: dstURL, withIntermediateDirectories: true)
      } else {
        try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try replaceFileAtomically(from: itemURL, to: dstURL)
        count += 1
      }
    }

    guard count > 0 else {
      throw makeError(L("方案包中未找到可更新的文件", "No updatable files found in schema archive"))
    }
    return count
  }

  private nonisolated static func installGrammarModel(_ downloadedURL: URL, into rimeDir: URL) throws {
    try FileManager.default.createDirectory(at: rimeDir, withIntermediateDirectories: true)
    let vals = try downloadedURL.resourceValues(forKeys: [.fileSizeKey])
    let size = Int64(vals.fileSize ?? 0)
    guard size > 50_000_000 else {
      throw makeError(L("下载的语法模型文件不完整", "Downloaded grammar model appears incomplete"))
    }
    let dst = rimeDir.appendingPathComponent("wanxiang-lts-zh-hans.gram")
    try replaceFileAtomically(from: downloadedURL, to: dst)
  }

  private nonisolated static func replaceFileAtomically(from src: URL, to dst: URL) throws {
    let fm = FileManager.default
    let tmpDst = dst.deletingLastPathComponent()
      .appendingPathComponent(".\(dst.lastPathComponent).tmp-\(UUID().uuidString)")
    try? fm.removeItem(at: tmpDst)
    try fm.copyItem(at: src, to: tmpDst)
    if fm.fileExists(atPath: dst.path) {
      _ = try fm.replaceItemAt(dst, withItemAt: tmpDst)
    } else {
      try fm.moveItem(at: tmpDst, to: dst)
    }
  }

  private nonisolated static func unzipWithDitto(_ zipURL: URL, to destDir: URL) throws {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    proc.arguments = ["-xk", zipURL.path, destDir.path]
    let pipe = Pipe()
    proc.standardError = pipe
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
      throw makeError(L("解压更新包失败", "Failed to extract update archive"))
    }
  }

  // MARK: - Download with Progress

  private func downloadFile(from url: URL, to dest: URL, expectedSize: Int64) async throws {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        let delegate = UpdateDownloadDelegate(
          destURL: dest,
          fallbackTotal: expectedSize,
          onProgress: { [weak self] written, total in
            Task { @MainActor [weak self] in
              guard let self else { return }
              if total > 0 {
                self.activeProgress = min(0.99, Double(written) / Double(total))
                self.activePhase = L(
                  "正在下载 · \(Self.formatBytes(written)) / \(Self.formatBytes(total))",
                  "Downloading · \(Self.formatBytes(written)) / \(Self.formatBytes(total))"
                )
              } else {
                self.activeProgress = nil
                self.activePhase = L(
                  "正在下载 · \(Self.formatBytes(written))",
                  "Downloading · \(Self.formatBytes(written))"
                )
              }
            }
          },
          onComplete: { result in
            cont.resume(with: result)
          }
        )
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.setValue("Momonga/1.2", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        Task { @MainActor [weak self] in
          self?.activeSessionDownload = task
        }
        task.resume()
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        self?.activeSessionDownload?.cancel()
      }
    }
  }

  // MARK: - GitHub API Helpers

  private nonisolated static func fetchGitHubAsset(apiURL: String, assetName: String) async throws -> RemoteAssetInfo {
    guard let url = URL(string: apiURL) else {
      throw makeError(L("无效的更新地址", "Invalid update URL"))
    }
    var req = URLRequest(url: url, timeoutInterval: 12)
    req.setValue("Momonga/1.2", forHTTPHeaderField: "User-Agent")
    req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      throw makeError(L("检查更新失败（\(code)）", "Update check failed (\(code))"))
    }
    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let assets = obj["assets"] as? [[String: Any]] else {
      throw makeError(L("无法解析更新信息", "Unable to parse release metadata"))
    }
    let tag = obj["tag_name"] as? String ?? ""
    let htmlURL = (obj["html_url"] as? String).flatMap { URL(string: $0) }
    guard let matched = assets.first(where: { ($0["name"] as? String) == assetName }),
          let dlStr = matched["browser_download_url"] as? String,
          let dlURL = URL(string: dlStr) else {
      throw makeError(L("未找到更新文件 \(assetName)", "Asset \(assetName) not found"))
    }
    let size = (matched["size"] as? NSNumber)?.int64Value ?? 0
    let dateStr = (matched["updated_at"] as? String) ?? (obj["published_at"] as? String)
    let updatedAt = dateStr.flatMap { parseISO8601($0) }
    return RemoteAssetInfo(
      versionLabel: tag,
      updatedAt: updatedAt,
      downloadURL: dlURL,
      sizeBytes: size,
      releasePageURL: htmlURL
    )
  }

  private nonisolated static func fetchGitHubReleaseTag(apiURL: String) async throws -> CoreReleaseInfo {
    guard let url = URL(string: apiURL) else {
      throw makeError(L("无效的更新地址", "Invalid update URL"))
    }
    var req = URLRequest(url: url, timeoutInterval: 10)
    req.setValue("Momonga/1.2", forHTTPHeaderField: "User-Agent")
    req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
          let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tag = obj["tag_name"] as? String, !tag.isEmpty else {
      throw makeError(L("检查版本失败", "Failed to check version"))
    }
    let publishedAt = (obj["published_at"] as? String).flatMap { parseISO8601($0) }
    let htmlURL = (obj["html_url"] as? String).flatMap { URL(string: $0) }
    var zipURL: URL?
    var zipSize: Int64?
    if let assets = obj["assets"] as? [[String: Any]] {
      let zipAssets = assets.filter {
        guard let name = ($0["name"] as? String)?.lowercased() else { return false }
        return name.hasSuffix(".zip")
      }
      let preferred = zipAssets.first(where: {
        let name = ($0["name"] as? String)?.lowercased() ?? ""
        return name.contains("momonga") || name.contains("arm64") || name.contains("macos")
      }) ?? zipAssets.first
      if let chosen = preferred,
         let dlStr = chosen["browser_download_url"] as? String,
         let dl = URL(string: dlStr) {
        zipURL = dl
        zipSize = (chosen["size"] as? NSNumber)?.int64Value
      }
    }
    return CoreReleaseInfo(
      latestTag: tag,
      publishedAt: publishedAt,
      releaseURL: htmlURL,
      downloadURL: zipURL,
      assetSizeBytes: zipSize
    )
  }

  // MARK: - Momonga App & IME Self-Installer Helpers

  private struct ExtractedMomongaBundles: Sendable {
    let studioAppURL: URL
    let imeAppURL: URL?
  }

  private nonisolated static func extractAndVerifyMomongaZip(_ zipURL: URL, stageDir: URL) throws -> ExtractedMomongaBundles {
    let fm = FileManager.default
    let extractDir = stageDir.appendingPathComponent("extracted", isDirectory: true)
    try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    proc.arguments = ["-xk", zipURL.path, extractDir.path]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0 else {
      throw makeError(L("解压小飞鼠安装包失败", "Failed to extract Momonga archive"))
    }

    var studioApp: URL?
    var imeApp: URL?
    if let enumerator = fm.enumerator(
      at: extractDir,
      includingPropertiesForKeys: [.isDirectoryKey],
      options: [.skipsHiddenFiles]
    ) {
      for case let url as URL in enumerator {
        guard url.pathExtension == "app" else { continue }
        enumerator.skipDescendants()
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plistURL),
              let bid = dict["CFBundleIdentifier"] as? String else { continue }
        if bid == "app.momonga.studio",
           fm.isExecutableFile(atPath: url.appendingPathComponent("Contents/MacOS/Momonga").path) {
          studioApp = url
        } else if bid == "app.momonga.inputmethod.Momonga",
                  fm.isExecutableFile(atPath: url.appendingPathComponent("Contents/MacOS/MomongaIME").path) {
          imeApp = url
        }
      }
    }

    guard let validStudio = studioApp else {
      throw makeError(L("更新包中未找到有效的小飞鼠应用", "Valid Momonga app bundle not found in archive"))
    }
    return ExtractedMomongaBundles(studioAppURL: validStudio, imeAppURL: imeApp)
  }

  private nonisolated static func installUpdatedInputMethod(from newIMEURL: URL, restartIME: Bool = true) throws {
    let fm = FileManager.default
    let inputMethodsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods", isDirectory: true)
    let targetURL = inputMethodsDir.appendingPathComponent("Momonga.app", isDirectory: true)
    let backupURL = inputMethodsDir.appendingPathComponent("Momonga.app.update-bak", isDirectory: true)
    try fm.createDirectory(at: inputMethodsDir, withIntermediateDirectories: true)
    try? fm.removeItem(at: backupURL)

    // Remove quarantine attribute on extracted bundle if present
    let xattr = Process()
    xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
    xattr.arguments = ["-dr", "com.apple.quarantine", newIMEURL.path]
    xattr.standardOutput = FileHandle.nullDevice
    xattr.standardError = FileHandle.nullDevice
    try? xattr.run()
    xattr.waitUntilExit()

    if fm.fileExists(atPath: targetURL.path) {
      try fm.moveItem(at: targetURL, to: backupURL)
    }
    do {
      try fm.copyItem(at: newIMEURL, to: targetURL)
      try? fm.removeItem(at: backupURL)
    } catch {
      if fm.fileExists(atPath: backupURL.path) {
        try? fm.moveItem(at: backupURL, to: targetURL)
      }
      throw error
    }

    let dirCFURL = URL(fileURLWithPath: targetURL.path, isDirectory: true) as CFURL
    RimeConfigManager.runOnMainSync {
      _ = TISRegisterInputSource(dirCFURL)
    }

    if restartIME {
      RimeConfigManager.clearIMELaunchGuard()
      let pkill = Process()
      pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
      pkill.arguments = ["-x", "MomongaIME"]
      pkill.standardOutput = FileHandle.nullDevice
      pkill.standardError = FileHandle.nullDevice
      try? pkill.run()
      pkill.waitUntilExit()
    }
  }

  private static func resolveInstalledAppBundleURL() -> URL {
    let cur = Bundle.main.bundleURL
    if cur.pathExtension == "app" && FileManager.default.isWritableFile(atPath: cur.deletingLastPathComponent().path) {
      return cur
    }
    return URL(fileURLWithPath: "/Applications/小飞鼠.app", isDirectory: true)
  }

  private static func scheduleAppSwapAndRelaunch(stagedAppURL: URL, targetAppURL: URL, stageDir: URL) throws {
    let pid = ProcessInfo.processInfo.processIdentifier
    let scriptURL = stageDir.appendingPathComponent("apply_update.sh")
    let backupPath = targetAppURL.path + ".update-bak"
    let script = """
    #!/bin/sh
    TARGET="$1"
    STAGED="$2"
    BACKUP="$3"
    STAGE_DIR="$4"
    PID="$5"

    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
      kill -0 "$PID" 2>/dev/null || break
      sleep 0.25
    done

    /usr/bin/xattr -dr com.apple.quarantine "$STAGED" 2>/dev/null || true
    rm -rf "$BACKUP"
    if [ -e "$TARGET" ]; then
      mv "$TARGET" "$BACKUP" || exit 1
    fi
    if /usr/bin/ditto "$STAGED" "$TARGET"; then
      rm -rf "$BACKUP"
      /usr/bin/open "$TARGET"
    else
      rm -rf "$TARGET"
      [ -e "$BACKUP" ] && mv "$BACKUP" "$TARGET"
      /usr/bin/open "$TARGET"
    fi
    rm -rf "$STAGE_DIR"
    """
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
    proc.arguments = [scriptURL.path, targetAppURL.path, stagedAppURL.path, backupPath, stageDir.path, "\(pid)"]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    try proc.run()
  }

  private nonisolated static func parseISO8601(_ str: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: str) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: str)
  }

  private static func cleanRepoSlug(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("https://github.com/") { s = String(s.dropFirst("https://github.com/".count)) }
    if s.hasPrefix("http://github.com/") { s = String(s.dropFirst("http://github.com/".count)) }
    s = s.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let parts = s.split(separator: "/")
    guard parts.count >= 2 else { return "" }
    return "\(parts[0])/\(parts[1])"
  }

  static func normalizeVersion(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
      return String(trimmed.dropFirst())
    }
    return trimmed
  }

  static func compareSemver(_ lhs: String, _ rhs: String) -> Int {
    let a = lhs.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
    let b = rhs.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
    let n = max(a.count, b.count)
    for i in 0..<n {
      let va = i < a.count ? a[i] : 0
      let vb = i < b.count ? b[i] : 0
      if va != vb { return va > vb ? 1 : -1 }
    }
    return 0
  }

  static func formatDate(_ date: Date?) -> String {
    guard let date else { return L("未知", "Unknown") }
    let f = DateFormatter()
    f.locale = L10n.shared.locale
    f.dateFormat = L10n.shared.isEnglish ? "MMM d, yyyy" : "yyyy-MM-dd"
    return f.string(from: date)
  }

  static func formatBytes(_ bytes: Int64) -> String {
    let f = ByteCountFormatter()
    f.countStyle = .file
    f.allowedUnits = [.useMB, .useGB]
    return f.string(fromByteCount: max(0, bytes))
  }

  private nonisolated static func makeError(_ message: String) -> NSError {
    NSError(domain: "MomongaUpdater", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
  }

  // MARK: - Persistence

  private func loadMeta() {
    guard let data = try? Data(contentsOf: metaURL),
          let decoded = try? JSONDecoder().decode(PersistedMeta.self, from: data) else { return }
    meta = decoded
    lastCheckedAt = decoded.lastCheckedAt
    remoteDicts = decoded.remoteDicts
    remoteSchema = decoded.remoteSchema
    remoteGrammar = decoded.remoteGrammar
    remoteMomongaRelease = decoded.remoteMomongaRelease
  }

  private func saveMeta() {
    if let data = try? JSONEncoder().encode(meta) {
      try? data.write(to: metaURL, options: .atomic)
    }
  }
}

private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let destURL: URL
  private let fallbackTotal: Int64
  private let onProgress: @Sendable (Int64, Int64) -> Void
  private let onComplete: @Sendable (Result<Void, Error>) -> Void
  private let lock = NSLock()
  private var finished = false

  init(
    destURL: URL,
    fallbackTotal: Int64,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void,
    onComplete: @escaping @Sendable (Result<Void, Error>) -> Void
  ) {
    self.destURL = destURL
    self.fallbackTotal = fallbackTotal
    self.onProgress = onProgress
    self.onComplete = onComplete
  }

  private func finish(_ result: Result<Void, Error>, session: URLSession) {
    let shouldCall: Bool = lock.withLock {
      if finished { return false }
      finished = true
      return true
    }
    session.finishTasksAndInvalidate()
    if shouldCall { onComplete(result) }
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : fallbackTotal
    onProgress(totalBytesWritten, total)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
      finish(.failure(NSError(
        domain: "MomongaUpdater",
        code: http.statusCode,
        userInfo: [NSLocalizedDescriptionKey: L("下载失败（\(http.statusCode)）", "Download failed (\(http.statusCode))")]
      )), session: session)
      return
    }
    do {
      try? FileManager.default.removeItem(at: destURL)
      try FileManager.default.moveItem(at: location, to: destURL)
      finish(.success(()), session: session)
    } catch {
      finish(.failure(error), session: session)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error {
      if (error as NSError).code == NSURLErrorCancelled {
        finish(.failure(CancellationError()), session: session)
      } else {
        finish(.failure(error), session: session)
      }
    }
  }
}
