import AppKit
import Carbon
import CoreGraphics
import Darwin
import Foundation

/// Cloud update targets managed by Momonga.
enum CloudUpdateKind: String, CaseIterable, Identifiable {
  case wanxiangDicts
  case wanxiangSchema
  case wanxiangGrammar
  case icePinyin
  case switchScheme
  case momongaApp

  var id: String { rawValue }

  var title: String {
    switch self {
    case .wanxiangDicts: return L("万象词库", "Wanxiang Dictionaries")
    case .wanxiangSchema: return L("万象拼音方案", "Wanxiang Pinyin Scheme")
    case .wanxiangGrammar: return L("万象语法模型", "Wanxiang Grammar Model")
    case .icePinyin: return PinyinScheme.ice.title
    case .switchScheme: return L("切换拼音方案", "Switch Pinyin Scheme")
    case .momongaApp: return L("小飞鼠", "Momonga")
    }
  }
}

struct RemoteAssetInfo: Equatable, Codable {
  let versionLabel: String
  let updatedAt: Date?
  let downloadURL: URL
  let sizeBytes: Int64
  let releasePageURL: URL?
  var digest: String?
}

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

/// Serializes app updates, language downloads and explicit scheme changes.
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
  @Published private(set) var activeScheme: PinyinScheme?
  @Published private(set) var switchingTo: PinyinScheme?
  @Published private(set) var wanxiangInstalled = false
  @Published private(set) var iceInstalled = false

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
  @Published var lastSchemeFeedback: (ok: Bool, text: String)?

  @Published private(set) var isSilentBackgroundRun = false

  @Published private var reloadingInputMethod = false
  var isBusy: Bool {
    reloadingInputMethod || activeUpdateKind != nil || isUpdatingAll || isCommitting
  }

  var isBlockingBusy: Bool {
    isBusy && !(isSilentBackgroundRun && !isCommitting)
  }

  private var activeDownloadTask: Task<Void, Never>?
  private var activeSessionDownload: URLSessionDownloadTask?
  private var activeRunID: UUID?
  private var activeTransferID: UUID?
  private var autoCheckLoopTask: Task<Void, Never>?
  private var deferredSilentDictTask: Task<Void, Never>?
  private var settingsProvider: (@MainActor () -> AppSettings)?

  private let rimeDir: URL
  private let metaURL: URL

  private struct PersistedMeta: Codable {
    var lastCheckedAt: Date?
    var dictAssetUpdatedAt: Date?
    var tableDigests: [String: String]?
    var grammarAssetUpdatedAt: Date?
    var remoteDicts: RemoteAssetInfo?
    var remoteSchema: RemoteAssetInfo?
    var remoteGrammar: RemoteAssetInfo?
    var releaseRepo: String?
    var remoteMomongaRelease: CoreReleaseInfo?
  }

  private var meta = PersistedMeta()

  #if MOMONGA_TESTS
  @MainActor final class OfflineUpdates {
    let asset = RemoteAssetInfo(versionLabel: "test", updatedAt: Date(),
                                downloadURL: URL(string: "https://github.com/fixture/test/releases/download/v1/dict.zip")!,
                                sizeBytes: 100, releasePageURL: nil, digest: "sha256:" + String(repeating: "0", count: 64))
    var running = true
    var settings = AppSettings()
    var download: (@escaping @MainActor (Int64, Int64) -> Void) async throws -> Void = { _ in }
    var prepare: () async -> Void = {}
    var deploy: () async throws -> Void = {}
    var pause: () async -> Void = {}
  }

  private var offline: OfflineUpdates?
  var testDownload: Task<Void, Never>? { activeDownloadTask }
  var testScheduled: Task<Void, Never>? { deferredSilentDictTask }
  func testSchedule() { scheduleSilentDictUpdateIfReady(fallbackSettings: offline!.settings) }
  func testBatch() { run([.wanxiangDicts, .icePinyin], repo: "", silent: false) }

  init(root: URL, offline: OfflineUpdates) {
    self.offline = offline
    rimeDir = root
    metaURL = root.appendingPathComponent("meta.json")
    wanxiangInstalled = true
    activeScheme = .wanxiang
    remoteDicts = offline.asset
    settingsProvider = { offline.settings }
    isUserIdle = { true }
    keyboardQuiet = { true }
    inputMethodReady = { true }
  }
  #endif

  private var inputMethodRunning: Bool { inputMethodPID != nil }

  private var inputMethodPID: Int32? {
    #if MOMONGA_TESTS
    if let offline { return offline.running ? 1 : nil }
    #endif
    return RimeConfigManager.shared.inputMethodPID()
  }

  private init() {
    rimeDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Rime", isDirectory: true)
    metaURL = SettingsStore.shared.appSupportDir.appendingPathComponent("update_state.json")
    loadMeta()
    refreshLocalInfo()
  }

  // MARK: - Local Inspection

  func refreshLocalInfo() {
    let fm = FileManager.default
    wanxiangInstalled = RimeConfigManager.shared.isWanxiangInstalled()
    iceInstalled = IcePinyin.isInstalled(at: rimeDir)
    activeScheme = PinyinScheme.deployed(at: rimeDir)

    localSchemaVersion = WanxiangInstall.installedVersion(at: rimeDir)

    // 2. Local dicts/ newest mtime
    let dictsDir = rimeDir.appendingPathComponent("dicts", isDirectory: true)
    if let items = try? fm.contentsOfDirectory(at: dictsDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
      let newest = items
        .filter { $0.pathExtension == "yaml" }
        .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        .max()
      let names = Set(items.map(\.lastPathComponent))
      if WanxiangInstall.tables.isSubset(of: names), meta.tableDigests != nil {
        localDictsDate = meta.dictAssetUpdatedAt ?? newest
      } else {
        localDictsDate = nil
      }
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
    let appShort = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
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
    if wanxiangInstalled && (activeScheme == .wanxiang || activeScheme == nil) {
      if hasSchemaUpdate { list.append(.wanxiangSchema) }
      if hasDictsUpdate { list.append(.wanxiangDicts) }
      if localGrammarDate != nil && hasGrammarUpdate { list.append(.wanxiangGrammar) }
    }
    if hasMomongaAppUpdate { list.append(.momongaApp) }
    return list
  }

  var hasAnyAvailableUpdate: Bool {
    !availableUpdateKinds.isEmpty
  }

  // MARK: - Automatic Background Check (24h throttle)

  /// Evaluates keyboard/modifier idle duration without requiring Input Monitoring or Accessibility permissions.
  var isUserIdle: () -> Bool = {
    let keyIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    let modIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged)
    return min(keyIdle, modIdle) >= 30
  }

  func startAutoCheckSchedule(settingsProvider: @escaping @MainActor () -> AppSettings) {
    self.settingsProvider = settingsProvider
    runAutoCheckIfNeeded(settings: settingsProvider())
    guard autoCheckLoopTask == nil else { return }
    autoCheckLoopTask = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(6 * 3600))
        guard !Task.isCancelled, let self, let provider = self.settingsProvider else { break }
        self.runAutoCheckIfNeeded(settings: provider())
      }
    }
  }

  func runAutoCheckIfNeeded(settings: AppSettings) {
    guard settings.autoCheckUpdates else { return }
    let source = Self.cleanRepoSlug(settings.momongaReleaseRepo)
    if meta.releaseRepo != source { clearMomongaRelease() }
    let needsMomongaCheck = !source.isEmpty && remoteMomongaRelease == nil
    let hasCachedRemote = (!wanxiangInstalled || (remoteDicts != nil && remoteSchema != nil && remoteGrammar != nil)) && !needsMomongaCheck
    if hasCachedRemote, let last = lastCheckedAt, Date().timeIntervalSince(last) < 24 * 3600 {
      if settings.autoUpdateWanxiangDicts, wanxiangInstalled, activeScheme == .wanxiang, hasDictsUpdate {
        scheduleSilentDictUpdateIfReady(fallbackSettings: settings)
      }
      return
    }
    Task {
      await checkAll(momongaRepo: settings.momongaReleaseRepo, silent: true)
      let latest = self.settingsProvider?() ?? settings
      if latest.autoCheckUpdates, latest.autoUpdateWanxiangDicts,
         self.wanxiangInstalled, self.activeScheme == .wanxiang, self.hasDictsUpdate {
        self.scheduleSilentDictUpdateIfReady(fallbackSettings: latest)
      }
    }
  }

  private func scheduleSilentDictUpdateIfReady(fallbackSettings: AppSettings, initialDelay: Duration? = nil) {
    guard deferredSilentDictTask == nil else { return }
    deferredSilentDictTask = Task { [weak self] in
      defer { self?.deferredSilentDictTask = nil }
      if let initialDelay {
        try? await Task.sleep(for: initialDelay)
      }
      for _ in 0..<480 {
        guard !Task.isCancelled, let self else { return }
        let current = self.settingsProvider?() ?? fallbackSettings
        guard current.autoCheckUpdates, current.autoUpdateWanxiangDicts,
              self.wanxiangInstalled, self.activeScheme == .wanxiang, self.hasDictsUpdate else {
          return
        }
        if !self.isBusy, !self.isChecking,
           !self.restartBlocked(), !RimeMutations.hasActiveMutation,
           self.isUserIdle(), self.inputMethodRunning {
          self.startUpdate(.wanxiangDicts, silent: true)
          return
        }
        #if MOMONGA_TESTS
        if let offline = self.offline { await offline.pause(); continue }
        #endif
        try? await Task.sleep(for: .seconds(15))
      }
    }
  }

  /// Cancels an in-progress non-committing silent background update and resets run state
  /// synchronously so explicit user actions are never blocked by background downloads.
  private func cancelSilentBackgroundRunIfPossible() {
    guard isSilentBackgroundRun, !isCommitting else { return }
    activeDownloadTask?.cancel()
    activeSessionDownload?.cancel()
    activeRunID = nil
    activeTransferID = nil
    isSilentBackgroundRun = false
    switchingTo = nil
    activeUpdateKind = nil
    activePhase = ""
    activeProgress = nil
    activeSessionDownload = nil
    activeDownloadTask = nil
    isUpdatingAll = false
    batchTotal = 0
    batchIndex = 0
  }

  // MARK: - Check GitHub Releases

  func clearMomongaRelease() {
    remoteMomongaRelease = nil
    meta.remoteMomongaRelease = nil
    saveMeta()
  }

  func checkAll(momongaRepo: String = "", silent: Bool = false) async {
    if !silent {
      cancelSilentBackgroundRunIfPossible()
    }
    guard !isChecking, !isBusy else { return }
    isChecking = true
    if !silent {
      checkError = nil
      lastActionFeedback = nil
    }
    refreshLocalInfo()

    let checkWanxiang = wanxiangInstalled
    let hashes = meta.tableDigests
    async let intact = Self.matchesTables(at: rimeDir, expected: hashes)
    async let dictRes = checkWanxiang ? Self.fetchGitHubAsset(
      apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/tags/dict-nightly",
      assetName: "base-dicts.zip"
    ) : nil
    async let schemaRes = checkWanxiang ? Self.fetchGitHubAsset(
      apiURL: WanxiangInstall.schemaAPI,
      assetName: "rime-wanxiang-base.zip"
    ) : nil
    async let gramRes = checkWanxiang ? Self.fetchGitHubAsset(
      apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang-data/releases/tags/LTS",
      assetName: "wanxiang-lts-zh-hans.gram"
    ) : nil

    let rawRepo = momongaRepo.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanRepo = Self.cleanRepoSlug(rawRepo)
    if !checkWanxiang && cleanRepo.isEmpty {
      isChecking = false
      remoteMomongaRelease = nil
      meta.remoteMomongaRelease = nil
      meta.releaseRepo = ""
      saveMeta()
      checkError = (!silent && !rawRepo.isEmpty)
        ? L("更新源格式无效，请使用 owner/repo 格式", "Invalid update source. Use owner/repo format.")
        : nil
      return
    }
    var momongaError: String? = (!rawRepo.isEmpty && cleanRepo.isEmpty)
      ? L("更新源格式无效，请使用 owner/repo 格式", "Invalid update source. Use owner/repo format.")
      : nil
    async let momongaResult: Result<CoreReleaseInfo, Error>? = {
      guard !cleanRepo.isEmpty else { return nil }
      do {
        let rel = try await Self.fetchGitHubReleaseTag(apiURL: "https://api.github.com/repos/\(cleanRepo)/releases/latest")
        return .success(rel)
      } catch {
        return .failure(error)
      }
    }()

    if !checkWanxiang {
      remoteDicts = nil
      remoteSchema = nil
      remoteGrammar = nil
    }
    var anySucceeded = false
    var firstError: String?
    if checkWanxiang {
      do {
        if let fetched = try await dictRes {
          remoteDicts = fetched
          anySucceeded = true
        }
      } catch {
        firstError = firstError ?? error.localizedDescription
      }
      do {
        if let fetched = try await schemaRes {
          remoteSchema = fetched
          anySucceeded = true
        }
      } catch {
        firstError = firstError ?? error.localizedDescription
      }
      do {
        if let fetched = try await gramRes {
          remoteGrammar = fetched
          anySucceeded = true
        }
      } catch {
        firstError = firstError ?? error.localizedDescription
      }
    }
    if let res = await momongaResult {
      switch res {
      case .success(let rel):
        remoteMomongaRelease = rel
        anySucceeded = true
      case .failure(let err):
        if meta.releaseRepo != cleanRepo {
          remoteMomongaRelease = nil
        }
        momongaError = L("小飞鼠发布源检查失败：\(err.localizedDescription)", "Failed to check Momonga updates: \(err.localizedDescription)")
      }
    } else {
      remoteMomongaRelease = nil
    }

    if !(await intact) {
      localDictsDate = nil
      meta.tableDigests = nil
    }
    isChecking = false
    if anySucceeded {
      let now = Date()
      lastCheckedAt = now
      meta.lastCheckedAt = now
      meta.remoteDicts = remoteDicts
      meta.remoteSchema = remoteSchema
      meta.remoteGrammar = remoteGrammar
      meta.releaseRepo = cleanRepo
      meta.remoteMomongaRelease = remoteMomongaRelease
      saveMeta()
      checkError = silent ? nil : (momongaError ?? firstError)
    } else if !silent {
      checkError = firstError ?? momongaError ?? L("无法连接到更新服务器", "Unable to reach update server")
    }
  }

  // MARK: - Download and installation

  @Published private(set) var isCommitting = false

  func startUpdate(_ kind: CloudUpdateKind, momongaRepo: String = "", silent: Bool = false) {
    run([kind], repo: momongaRepo, silent: silent)
  }

  func startUpdateAll(momongaRepo: String = "") {
    run(availableUpdateKinds, repo: momongaRepo, silent: false)
  }

  func useScheme(_ scheme: PinyinScheme, includeGrammar: Bool) {
    refreshLocalInfo()
    let queue = scheme.steps(installed: scheme == .wanxiang ? wanxiangInstalled : iceInstalled,
                             downloadGrammar: includeGrammar && localGrammarDate == nil)
    run(queue, repo: "", silent: false, selection: scheme)
  }

  private func run(_ queue: [CloudUpdateKind], repo: String, silent: Bool, selection: PinyinScheme? = nil) {
    if !silent {
      cancelSilentBackgroundRunIfPossible()
    }
    guard !isBusy, let first = queue.first else { return }
    let localOrPinned = queue.allSatisfy { $0 == .switchScheme || $0 == .icePinyin }
    guard !isChecking || localOrPinned else {
      if !silent {
        let fb = (false, L("正在检查更新，请稍后重试", "Update check in progress. Try again shortly."))
        if selection != nil { lastSchemeFeedback = fb } else { lastActionFeedback = fb }
      }
      return
    }
    let id = UUID()
    let previousScheme = activeScheme
    activeRunID = id
    isSilentBackgroundRun = silent
    switchingTo = selection
    activeUpdateKind = first
    isUpdatingAll = queue.count > 1
    batchTotal = queue.count
    activePhase = L("准备下载…", "Preparing download…")
    if !silent {
      if selection != nil { lastSchemeFeedback = nil } else { lastActionFeedback = nil }
    }
    activeDownloadTask = Task {
      defer {
        if !self.awaitingRelaunch && self.activeRunID == id {
          self.activeRunID = nil
          self.isSilentBackgroundRun = false
          self.switchingTo = nil
          self.activeUpdateKind = nil
          self.activePhase = ""
          self.activeProgress = nil
          self.activeSessionDownload = nil
          self.activeDownloadTask = nil
          self.isUpdatingAll = false
          self.isCommitting = false
          self.batchTotal = 0
          self.batchIndex = 0
        }
      }
      do {
        if self.activeRunID == id && !Task.isCancelled { self.onUpdateStage(.started) }
        let dataQueue = queue.filter { $0 != .momongaApp }
        if !dataQueue.isEmpty {
          try await self.updateData(dataQueue, selection: selection, silent: silent, runID: id)
          guard self.activeRunID == id else { throw CancellationError() }
          if let selection {
            if selection != previousScheme && self.activeScheme == selection {
              self.onUpdateStage(.schemeChanged)
            }
            self.lastSchemeFeedback = (true, L("已切换至", "Switched to ") + selection.title)
          } else if !silent {
            let msg = dataQueue == [.icePinyin]
              ? L("雾凇拼音已重新安装", "Rime Ice reinstalled")
              : L("万象拼音更新已安装", "Wanxiang updates installed")
            self.lastActionFeedback = (true, msg)
          }
        }
        if queue.contains(.momongaApp) {
          guard self.activeRunID == id else { throw CancellationError() }
          self.batchIndex = queue.count
          self.activeUpdateKind = .momongaApp
          try await self.updateApp(repo: repo)
        } else {
          // The external app swapper can still roll back after this process exits.
          self.onUpdateStage(.completed)
        }
      } catch is CancellationError {
        if !silent && self.activeRunID == id {
          if selection != nil { self.lastSchemeFeedback = nil } else { self.lastActionFeedback = nil }
        }
      } catch {
        if self.activeRunID == id && !Task.isCancelled { self.onUpdateStage(.failed) }
        if !silent && self.activeRunID == id {
          let fb = (false, L("操作失败：\(error.localizedDescription)", "Operation failed: \(error.localizedDescription)"))
          if selection != nil { self.lastSchemeFeedback = fb } else { self.lastActionFeedback = fb }
        }
      }
    }
  }

  func uninstallGrammar() async {
    cancelSilentBackgroundRunIfPossible()
    guard !isBusy, !isChecking else { return }
    let root = rimeDir
    if PinyinScheme.deployed(at: root) == .wanxiang && RimeConfigManager.shared.inputMethodPID() == nil {
      lastActionFeedback = (false, L("小飞鼠输入法未运行，请先切换至小飞鼠后再试。", "Momonga Input Method is not running. Switch to Momonga and try again."))
      return
    }
    isCommitting = true
    defer { isCommitting = false }
    let result: Result<Bool, Error> = await RimeMutations.shared.run {
      do {
        try await Task.detached { try WanxiangInstall.removeGrammar(at: root) }.value
        let deployed = (PinyinScheme.deployed(at: root) == .wanxiang)
          ? await RimeConfigManager.shared.deploy()
          : true
        return .success(deployed)
      } catch {
        return .failure(error)
      }
    }
    switch result {
    case .success(let deployed):
      meta.grammarAssetUpdatedAt = nil
      saveMeta()
      refreshLocalInfo()
      lastActionFeedback = deployed
        ? (true, L("已卸载万象语法模型", "Wanxiang Grammar Model uninstalled"))
        : (false, L("语法模型已移除，但输入法未确认部署，请手动重新部署。", "Grammar model removed, but deployment was not confirmed. Redeploy manually."))
    case .failure(let err):
      lastActionFeedback = (false, L("卸载失败：\(err.localizedDescription)", "Uninstall failed: \(err.localizedDescription)"))
    }
  }

  func uninstallInactiveScheme(_ scheme: PinyinScheme) async {
    cancelSilentBackgroundRunIfPossible()
    guard !isBusy, !isChecking else { return }
    let root = rimeDir
    if PinyinScheme.deployed(at: root) != nil && RimeConfigManager.shared.inputMethodPID() == nil {
      lastActionFeedback = (false, L("小飞鼠输入法未运行，请先切换至小飞鼠后再试。", "Momonga Input Method is not running. Switch to Momonga and try again."))
      return
    }
    isCommitting = true
    defer { isCommitting = false }
    let result: Result<Bool, Error> = await RimeMutations.shared.run {
      do {
        try await Task.detached { try WanxiangInstall.removeInactiveScheme(scheme, at: root) }.value
        let deployed = (PinyinScheme.deployed(at: root) != nil)
          ? await RimeConfigManager.shared.deploy()
          : true
        return .success(deployed)
      } catch {
        return .failure(error)
      }
    }
    switch result {
    case .success(let deployed):
      if scheme == .wanxiang {
        meta.dictAssetUpdatedAt = nil
        meta.tableDigests = nil
        meta.grammarAssetUpdatedAt = nil
        meta.remoteDicts = nil
        meta.remoteSchema = nil
        meta.remoteGrammar = nil
        remoteDicts = nil
        remoteSchema = nil
        remoteGrammar = nil
        saveMeta()
      }
      refreshLocalInfo()
      lastActionFeedback = deployed
        ? (true, L("已卸载\(scheme.title)", "Uninstalled \(scheme.title)"))
        : (false, L("已移除\(scheme.title)文件，但输入法未确认部署，请手动重新部署。", "Removed \(scheme.title) files, but deployment was not confirmed. Redeploy manually."))
    case .failure(let err):
      lastActionFeedback = (false, L("卸载失败：\(err.localizedDescription)", "Uninstall failed: \(err.localizedDescription)"))
    }
  }

  private func dictionaryAsset() async throws -> RemoteAssetInfo {
    #if MOMONGA_TESTS
    if let offline { return offline.asset }
    #endif
    return try await Self.fetchGitHubAsset(
      apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/tags/dict-nightly",
      assetName: "base-dicts.zip")
  }

  private func updateData(_ queue: [CloudUpdateKind], selection: PinyinScheme?, silent: Bool = false, runID: UUID) async throws {
    guard inputMethodRunning else {
      throw Self.makeError(L("小飞鼠输入法未运行，请先切换至小飞鼠后再试。", "Momonga Input Method is not running. Switch to Momonga and try again."))
    }
    let stage = try Self.temporaryStage()
    var preserveBackup = false
    defer { if !preserveBackup { try? FileManager.default.removeItem(at: stage) } }
    var pending = WanxiangInstall(root: rimeDir, stage: stage)
    pending.selection = selection
    for (index, kind) in queue.enumerated() {
      try Task.checkCancellation()
      guard activeRunID == runID else { throw CancellationError() }
      activeUpdateKind = kind
      batchIndex = index + 1
      activePhase = L("正在检查版本…", "Checking version…")
      activeProgress = nil
      let asset: RemoteAssetInfo
      switch kind {
      case .wanxiangDicts:
        asset = try await dictionaryAsset()
        try Task.checkCancellation()
        guard activeRunID == runID else { throw CancellationError() }
        if let date = asset.updatedAt, let prior = meta.dictAssetUpdatedAt, date < prior {
          throw Self.makeError(L("无法安装旧版词库", "Cannot install an older dictionary version"))
        }
        remoteDicts = asset
      case .wanxiangSchema:
        asset = try await Self.fetchGitHubAsset(
          apiURL: WanxiangInstall.schemaAPI,
          assetName: "rime-wanxiang-base.zip")
        try Task.checkCancellation()
        guard activeRunID == runID else { throw CancellationError() }
        guard asset.digest == WanxiangInstall.schemaDigest,
              Self.compareSemver(Self.normalizeVersion(asset.versionLabel), Self.normalizeVersion(localSchemaVersion)) >= 0 else {
          throw Self.makeError(L("该方案版本未通过本地校验，已保留现有方案", "Scheme verification failed or version is older. Kept current version."))
        }
        remoteSchema = asset
      case .wanxiangGrammar:
        asset = try await Self.fetchGitHubAsset(
          apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang-data/releases/tags/LTS",
          assetName: WanxiangInstall.grammarName)
        try Task.checkCancellation()
        guard activeRunID == runID else { throw CancellationError() }
        guard asset.digest == WanxiangInstall.grammarDigest else {
          throw Self.makeError(L("语法模型未通过校验", "Grammar model failed verification"))
        }
        remoteGrammar = asset
      case .icePinyin:
        asset = RemoteAssetInfo(versionLabel: IcePinyin.version, updatedAt: nil, downloadURL: IcePinyin.url,
                                sizeBytes: IcePinyin.size, releasePageURL: nil, digest: IcePinyin.digest)
      case .momongaApp, .switchScheme: continue
      }
      let dest = stage.appendingPathComponent(asset.downloadURL.lastPathComponent)
      try await downloadFile(from: asset.downloadURL, to: dest, expectedSize: asset.sizeBytes, digest: asset.digest)
      try Task.checkCancellation()
      guard activeRunID == runID else { throw CancellationError() }
      activeProgress = nil
      activePhase = L("正在验证更新文件…", "Verifying update files…")
      #if MOMONGA_TESTS
      if let offline { await offline.prepare(); continue }
      #endif
      pending = try await Self.prepare(pending, kind: kind, source: dest, asset: asset)
      try Task.checkCancellation()
      guard activeRunID == runID else { throw CancellationError() }
    }

    defer { if activeRunID == runID { isCommitting = false } }
    let install = pending
    let hashes = try await RimeMutations.shared.run {
      // A different mutation may have held the queue while the user resumed typing.
      try await self.beginCommit(silent: silent, runID: runID)
      #if MOMONGA_TESTS
      if let offline = self.offline { try await offline.deploy(); return [String: String]() }
      #endif
      let (hashes, rollback, failure) = await Task.detached {
        var undo = WanxiangInstall.Rollback()
        do {
          let digests = try install.commit(&undo)
          return (digests, undo, nil as Error?)
        } catch {
          return ([:], undo, error as Error?)
        }
      }.value
      do {
        if let failure { throw failure }
        guard await RimeConfigManager.shared.deploy() else {
          throw Self.makeError(L("部署失败，已尝试恢复上个版本", "Deployment failed. Attempted to restore previous version."))
        }
        if let selection, PinyinScheme.deployed(at: install.root) != selection {
          throw Self.makeError(L("拼音方案未生效，已尝试恢复原有配置", "Pinyin scheme switch could not be confirmed. Restored previous configuration."))
        }
        return hashes
      } catch {
        do {
          try await Task.detached { try rollback.restore() }.value
        } catch {
          preserveBackup = true
          throw Self.makeError("\(error.localizedDescription) (\(stage.path))")
        }
        if !rollback.backups.isEmpty, !(await RimeConfigManager.shared.deploy()) {
          throw Self.makeError(L("旧版文件已还原，请重新部署", "Files restored. Redeploy the previous version."))
        }
        throw error
      }
    }
    #if MOMONGA_TESTS
    if offline != nil { return }
    #endif
    if let date = install.nightlyDate {
      meta.dictAssetUpdatedAt = date
      meta.tableDigests = hashes
    }
    if let date = install.grammarDate { meta.grammarAssetUpdatedAt = date }
    saveMeta()
    refreshLocalInfo()
  }

  private func beginCommit(silent: Bool, runID: UUID) async throws {
    // The writer lock may have been held for a while. Idle keys alone cannot
    // distinguish an abandoned composition from a user reading the candidates.
    let pid = inputMethodPID
    let ready = silent && pid != nil ? await inputMethodReady() : false
    try Task.checkCancellation()
    guard activeRunID == runID else { throw CancellationError() }
    if silent {
      guard let settings = settingsProvider?(), settings.autoCheckUpdates, settings.autoUpdateWanxiangDicts,
            wanxiangInstalled, activeScheme == .wanxiang else { throw CancellationError() }
      guard ready, pid == inputMethodPID, !restartBlocked(), isUserIdle() else {
        scheduleSilentDictUpdateIfReady(fallbackSettings: settings, initialDelay: .seconds(15))
        throw CancellationError()
      }
    }
    isSilentBackgroundRun = false
    isCommitting = true
    activePhase = L("正在部署，暂不可取消…", "Deploying, cancellation unavailable…")
  }

  private nonisolated static func matchesTables(at root: URL, expected: [String: String]?) async -> Bool {
    guard let expected, Set(expected.keys) == WanxiangInstall.tables else { return false }
    for (name, digest) in expected {
      let file = root.appendingPathComponent("dicts/" + name)
      guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
            (try? UpdateArchive.sha256(file)) == digest else { return false }
    }
    return true
  }

  private nonisolated static func prepare(_ initial: WanxiangInstall, kind: CloudUpdateKind, source: URL,
                                          asset: RemoteAssetInfo) async throws -> WanxiangInstall {
    var result = initial
    try result.prepare(kind, download: source, asset: asset)
    return result
  }

  private var awaitingRelaunch = false
  var restartBlocked: () -> Bool = { false }
  enum UpdateStage { case started, completed, schemeChanged, failed }
  var onUpdateStage: (UpdateStage) -> Void = { _ in }

  var inputMethodReady: () async -> Bool = { false }
  var keyboardQuiet: () -> Bool = {
    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) >= 1
  }

  private func inputMethodIdle() async -> Bool {
    guard keyboardQuiet() else { return false }
    let pid = inputMethodPID
    if pid != nil, !(await inputMethodReady()) { return false }
    return pid == inputMethodPID && keyboardQuiet()
  }

  func mayRestartNow() async -> Bool {
    func available() -> Bool { !restartBlocked() && !RimeMutations.hasActiveMutation }
    guard available(), await inputMethodIdle() else { return false }
    return available()
  }

  func withInputMethodReload(_ operation: @escaping @MainActor () async throws -> Void) async throws {
    guard !isBusy && !RimeMutations.hasActiveMutation else { throw CocoaError(.userCancelled) }
    reloadingInputMethod = true
    defer { reloadingInputMethod = false }
    try await RimeMutations.shared.run { try await operation() }
  }

  func idleDuringReload() async -> Bool {
    guard reloadingInputMethod, !Task.isCancelled, await inputMethodIdle() else { return false }
    return reloadingInputMethod && !Task.isCancelled
  }

  private func updateApp(repo: String) async throws {
    let slug = Self.cleanRepoSlug(repo)
    guard !slug.isEmpty else { throw Self.makeError(L("更新源无效", "Invalid update source")) }
    let release = try await Self.fetchGitHubReleaseTag(apiURL: "https://api.github.com/repos/\(slug)/releases/latest")
    guard let previous = remoteMomongaRelease, previous == release else {
      throw Self.makeError(L("发布源或版本已变化，请重新检查更新", "Release changed. Check for updates again."))
    }
    try Task.checkCancellation()
    guard let url = release.downloadURL, let sigURL = release.signatureURL,
          let size = release.assetSizeBytes, let sigSize = release.signatureSize,
          sigSize == 64 else {
      throw Self.makeError(L("缺少完整的签名更新包，请稍后重新检查", "Signed update unavailable. Check again later."))
    }
    guard await TrustedUpdate.canSelfUpdate() else {
      throw Self.makeError(L("当前安装不支持更新，请先安装签名正式版", "Install a signed release to enable in-app updates."))
    }
    let stage = try Self.temporaryStage()
    defer { try? FileManager.default.removeItem(at: stage) }
    let archive = stage.appendingPathComponent(url.lastPathComponent)
    let signature = archive.appendingPathExtension("sig")
    try await downloadFile(from: sigURL, to: signature, expectedSize: sigSize, digest: release.signatureDigest)
    try await downloadFile(from: url, to: archive, expectedSize: size, digest: release.digest)
    try Task.checkCancellation()
    activePhase = L("正在校验发布者和安装包…", "Verifying publisher and packages…")
    activeProgress = nil
    let plan = try await TrustedUpdate.prepare(archive: archive, signature: signature, release: release, stage: stage)
    var startedSwap = false
    do {
      let deadline = ContinuousClock.now.advanced(by: .seconds(120))
      while !(await mayRestartNow()) {
        try Task.checkCancellation()
        if ContinuousClock.now >= deadline {
          throw Self.makeError(L("输入法仍在使用或未响应，请结束输入后重试", "Input method busy or unavailable. Finish typing and try again."))
        }
        activePhase = L("等待当前操作结束后重启…", "Waiting for current work to finish…")
        try await Task.sleep(for: .milliseconds(300))
      }
      try Task.checkCancellation()
      isSilentBackgroundRun = false
      isCommitting = true
      activePhase = L("正在后台重启…", "Restarting in the background…")
      let swapPID = try plan.start()
      startedSwap = true
      awaitingRelaunch = true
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
      awaitingRelaunch = false
      throw Self.makeError(L("无法自动重启应用，请关闭弹窗后重试。", "Unable to restart automatically. Close open dialogs and try again."))
    } catch {
      if !startedSwap {
        plan.discard()
      }
      throw error
    }
  }

  private static func temporaryStage() throws -> URL {
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent("momonga-update-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return stage
  }

  func cancelUpdate() {
    guard !isCommitting else { return }
    activePhase = L("正在取消…", "Canceling…")
    activeDownloadTask?.cancel()
    activeSessionDownload?.cancel()
  }

  private func downloadFile(from url: URL, to dest: URL, expectedSize: Int64, digest: String?) async throws {
    let id = activeRunID
    guard expectedSize > 0, expectedSize <= 1024 * 1024 * 1024, let digest,
          digest.range(of: "^sha256:[0-9a-f]{64}$", options: .regularExpression) != nil,
          url.scheme == "https", url.host == "github.com", url.path.contains("/releases/download/"),
          url.user == nil, url.password == nil, url.port == nil else {
      throw Self.makeError(L("下载地址、文件大小或校验信息无效", "Invalid download URL, file size, or checksum"))
    }
    try Task.checkCancellation()
    let transfer = UUID()
    activeTransferID = transfer
    defer {
      if activeTransferID == transfer {
        activeTransferID = nil
        activeSessionDownload = nil
      }
    }
    let progress: @MainActor @Sendable (Int64, Int64) -> Void = { [weak self] written, total in
      guard let self, self.activeRunID == id, self.activeTransferID == transfer, total > 0, written >= 0,
            !self.isCommitting, self.activeDownloadTask?.isCancelled == false else { return }
      self.activeProgress = min(0.99, Double(written) / Double(total))
      self.activePhase = L("正在下载", "Downloading") + " · \(Self.formatBytes(written)) / \(Self.formatBytes(total))"
    }
    #if MOMONGA_TESTS
    if let offline { return try await offline.download(progress) }
    #endif
    final class CancelBox: @unchecked Sendable {
      let lock = NSLock()
      var task: URLSessionDownloadTask?
      var cancelled = false
    }
    let cancelBox = CancelBox()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        let delegate = UpdateDownloadDelegate(destURL: dest, fallbackTotal: expectedSize,
          onProgress: { written, total in
            Task { @MainActor in progress(written, total) }
          }, onComplete: { cont.resume(with: $0) })
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.setValue("Momonga", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        let shouldCancel: Bool = cancelBox.lock.withLock {
          cancelBox.task = task
          return cancelBox.cancelled
        }
        if self.activeRunID == id {
          activeSessionDownload = task
        }
        if shouldCancel || self.activeRunID != id {
          task.cancel()
        } else {
          task.resume()
        }
      }
    } onCancel: {
      let taskToCancel: URLSessionDownloadTask? = cancelBox.lock.withLock {
        cancelBox.cancelled = true
        return cancelBox.task
      }
      taskToCancel?.cancel()
    }
    if activeTransferID == transfer { activeSessionDownload = nil; activeTransferID = nil }
    try Task.checkCancellation()
    try await Self.verifyFile(dest, size: expectedSize, digest: digest)
    try Task.checkCancellation()
    guard activeRunID == id else { throw CancellationError() }
  }

  private nonisolated static func verifyFile(_ file: URL, size: Int64, digest: String) async throws {
    try UpdateArchive.verify(file, size: size, digest: digest)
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
          let dlURL = URL(string: dlStr), dlURL.host == "github.com",
          dlURL.path == "/" + url.pathComponents.dropFirst(2).prefix(2).joined(separator: "/")
            + "/releases/download/" + tag + "/" + assetName else {
      throw makeError(L("未找到更新文件 \(assetName)", "Update file \(assetName) not found"))
    }
    let size = (matched["size"] as? NSNumber)?.int64Value ?? 0
    let dateStr = (matched["updated_at"] as? String) ?? (obj["published_at"] as? String)
    let updatedAt = dateStr.flatMap { parseISO8601($0) }
    return RemoteAssetInfo(
      versionLabel: tag,
      updatedAt: updatedAt,
      downloadURL: dlURL,
      sizeBytes: size,
      releasePageURL: htmlURL,
      digest: matched["digest"] as? String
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
    guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
      throw makeError(L("检查版本失败", "Failed to check version"))
    }
    return try parseGitHubRelease(data, apiURL: url)
  }

  nonisolated static func parseGitHubRelease(_ data: Data, apiURL url: URL) throws -> CoreReleaseInfo {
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
    guard parts.count == 2, parts.allSatisfy({ !$0.hasPrefix(".") && $0.utf8.count <= 100
      && $0.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) }) else { return "" }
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

  private static let dateFormatterZH: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_Hans")
    f.dateFormat = "yyyy-MM-dd"
    return f
  }()

  private static let dateFormatterEN: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MMM d, yyyy"
    return f
  }()

  private static let byteFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    f.allowedUnits = [.useMB, .useGB]
    return f
  }()

  static func formatDate(_ date: Date?) -> String {
    guard let date else { return L("未知", "Unknown") }
    return (L10n.shared.isEnglish ? dateFormatterEN : dateFormatterZH).string(from: date)
  }

  static func formatBytes(_ bytes: Int64) -> String {
    byteFormatter.string(fromByteCount: max(0, bytes))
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
    if let error = UpdateArchive.downloadError(
      status: (downloadTask.response as? HTTPURLResponse)?.statusCode, received: totalBytesWritten,
      total: totalBytesExpectedToWrite, limit: fallbackTotal, domain: "MomongaUpdater",
      oversized: UpdateArchive.error(L("下载超出预期大小", "Download too large"))
    ) {
      downloadTask.cancel()
      finish(.failure(error), session: session)
      return
    }
    onProgress(totalBytesWritten, fallbackTotal)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    let hosts = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
    guard let url = request.url, url.scheme == "https", let host = url.host, hosts.contains(host) else {
      completionHandler(nil)
      return
    }
    completionHandler(request)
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
    } else {
      finish(.failure(UpdateArchive.error(L("下载未完成", "Download did not complete"))), session: session)
    }
  }
}
