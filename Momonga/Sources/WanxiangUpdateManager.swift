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

  /// The name the settings use: 通用 › 更新 lists it, and messages about it say it.
  var title: String {
    switch self {
    case .wanxiangDicts: return L("万象词库", "Wanxiang Dictionaries")
    case .wanxiangSchema: return PinyinScheme.wanxiang.title
    case .wanxiangGrammar: return L("长句增强", "Long Sentence Boost")
    case .icePinyin: return PinyinScheme.ice.title
    case .switchScheme: return L("切换词库", "Switching Dictionaries")
    case .momongaApp: return L("小飞鼠", "Momonga")
    }
  }
}

/// A download, or the lookup before it, that stopped for any reason but a cancellation: no
/// network, the server, or a file that arrived incomplete. The user sees one plain message.
struct DownloadFailure: Error {
  let underlying: Error
}

struct RemoteAssetInfo: Equatable, Codable {
  let versionLabel: String
  let updatedAt: Date?
  let downloadURL: URL
  let sizeBytes: Int64
  let releasePageURL: URL?
  var digest: String?
}

/// Serializes app updates, language downloads and explicit scheme changes.
@MainActor
final class WanxiangUpdateManager: ObservableObject {
  static let shared = WanxiangUpdateManager()

  // Local installed state
  @Published private(set) var localSchemaVersion: String = ""
  @Published private(set) var localDictsDate: Date?
  /// 长句增强's language model: the forms whose files are all here (`LanguageModel.installed`), and
  /// what the plugin last said about it.
  @Published private(set) var modelForms: [LanguageModel.Form] = []
  @Published private(set) var modelStatus: LanguageModel.Status?
  /// 长句增强 was on before an update that needs a new model: 2.0's grammar is gone, and the row
  /// asks for the model until it is here or the person turns 长句增强 off.
  @Published private(set) var boostWanted = false
  /// The person chose the CPU's form after the plugin said Core ML's can't run on this Mac.
  @Published private(set) var cpuChosen = false
  @Published private(set) var localAppVersion: String = ""
  @Published private(set) var activeScheme: PinyinScheme?
  @Published private(set) var wanxiangInstalled = false
  @Published private(set) var iceInstalled = false
  /// The installed 鼠须管, if any. It shares the Rime folder, so the UI shows
  /// a warning and the guide doesn't install a scheme into that folder.
  @Published private(set) var squirrelApp: URL?

  // Remote cloud metadata
  @Published private(set) var remoteDicts: RemoteAssetInfo?
  @Published private(set) var remoteSchema: RemoteAssetInfo?
  @Published private(set) var remoteMomongaRelease: CoreReleaseInfo?

  // Progress & status
  @Published private(set) var isChecking = false
  @Published private(set) var lastCheckedAt: Date?
  @Published private(set) var failedChecks: [CloudUpdateKind] = []
  var checkError: String? {
    guard !failedChecks.isEmpty else { return nil }
    let titles = failedChecks.map(\.title).joined(separator: L("、", ", "))
    return L("没能检查\(titles)的更新，可能是网络问题，请稍后再试。",
             "Couldn’t check \(titles) for updates. It may be a network problem. Try again later.")
  }

  func lastSuccess(for component: CloudUpdateKind) -> Date? {
    meta.lastSuccess?[component.rawValue]
  }
  // Publish one run. Preemption and completion invalidate its progress, task
  // and transfer identity together, before another run can take ownership.
  private struct UpdateRun {
    let id: UUID
    let task: Task<Void, Never>
    let selection: PinyinScheme?
    let count: Int
    var silent: Bool
    var kind: CloudUpdateKind
    var index = 0
    var phase = L("准备下载…", "Preparing download…")
    var progress: Double?
    var transfer: UUID?
  }
  @Published private var active: UpdateRun?
  var switchingTo: PinyinScheme? { active?.selection }
  var activeUpdateKind: CloudUpdateKind? { active?.kind }
  var activePhase: String { active?.phase ?? "" }
  var activeProgress: Double? { active?.progress }
  var isUpdatingAll: Bool { batchTotal > 1 }
  var batchIndex: Int { active?.index ?? 0 }
  var batchTotal: Int { active?.count ?? 0 }
  var isSilentBackgroundRun: Bool { active?.silent == true }
  @Published var lastActionFeedback: (ok: Bool, text: String)?
  @Published var lastSchemeFeedback: (ok: Bool, text: String)?

  @Published private var reloadingInputMethod = false
  var isBusy: Bool {
    reloadingInputMethod || active != nil || isCommitting
  }

  var isBlockingBusy: Bool {
    isBusy && !(isSilentBackgroundRun && !isCommitting)
  }

  private var autoCheckLoopTask: Task<Void, Never>?
  private var deferredSilentDictTask: Task<Void, Never>?
  private var settingsProvider: (@MainActor () -> AppSettings)?

  private let rimeDir: URL
  private let metaURL: URL
  /// Whether Core ML can use a Neural Engine here, which decides the form of 长句增强's model.
  private let hasNeuralEngine: Bool

  private struct PendingSetup: Codable, Equatable {
    var scheme: PinyinScheme?
    var grammar = false
  }

  private struct PersistedMeta: Codable {
    var lastCheckedAt: Date?
    var lastSuccess: [String: Date]?
    var failedChecks: [String]?
    var dictAssetUpdatedAt: Date?
    var tableDigests: [String: String]?
    /// Set when Momonga installed 2.0's grammar, which makes it Momonga's to delete.
    var grammarAssetUpdatedAt: Date?
    var boostWanted: Bool?
    var cpuModel: Bool?
    var remoteDicts: RemoteAssetInfo?
    var remoteSchema: RemoteAssetInfo?
    var remoteMomongaRelease: CoreReleaseInfo?
  }

  private var meta = PersistedMeta()
  private var setupTask: Task<Void, Never>?
  private var setupGeneration = UUID()
  private var needsAnotherPass = false
  private var cachedAssets = [PinyinScheme: PinyinPackageDownloads.Packages]()
  @Published private(set) var packageStates = [PinyinScheme: PinyinPackageDownloads.State]()
  @Published private var setup = PendingSetup()
  var pendingScheme: PinyinScheme? { setup.scheme }
  var pendingGrammar: Bool { setup.grammar }
  @Published private(set) var waitingForIdle = false
  @Published private(set) var setupStorageError: String?
  var setupDelay: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  var changesBlocked: () -> Bool = { false }
  var didApplySetup: () -> Void = {}

  private lazy var archiveCache = SchemeArchiveCache(directory: metaURL.deletingLastPathComponent()
    .appendingPathComponent("SchemeDownloads", isDirectory: true))
  private lazy var packages: PinyinPackageDownloads = {
    let loader = PinyinPackageDownloads(cache: archiveCache, assets: { try await Self.schemeAssets($0) }, fetch: { asset, file, progress in
      try await Self.transfer(from: Mirror.sources(for: asset.downloadURL, digest: asset.digest), to: file,
                              expectedSize: asset.sizeBytes, digest: asset.digest, progress: progress)
    })
    loader.onChange = { [weak self] scheme, state in self?.packageStates[scheme] = state }
    return loader
  }()

  #if MOMONGA_TESTS
  @MainActor final class OfflineUpdates {
    let asset = RemoteAssetInfo(versionLabel: "test", updatedAt: Date(),
                                downloadURL: URL(string: "https://github.com/fixture/test/releases/download/v1/dict.zip")!,
                                sizeBytes: 100, releasePageURL: nil, digest: "sha256:" + String(repeating: "0", count: 64))
    var failedChecks = Set<CloudUpdateKind>()
    var running = true
    var enabled = true
    var startup: () async throws -> Void = {}
    var packages: ((PinyinScheme) async throws -> PinyinPackageDownloads.Packages)?
    var settings = AppSettings()
    var startsWithWanxiang = true
    var squirrelApp: URL?
    var download: (@escaping @MainActor (Int64, Int64) -> Void) async throws -> Void = { _ in }
    var prepare: () async -> Void = {}
    var deploy: () async throws -> Void = {}
    var pause: () async -> Void = {}
    /// The Mac has a Neural Engine, and the names of 长句增强's files asked for (`keptDownload`).
    var neuralEngine = true
    var kept: [String] = []
  }

  private var offline: OfflineUpdates?
  var testDownload: Task<Void, Never>? { active?.task }
  var testScheduled: Task<Void, Never>? { deferredSilentDictTask }
  func testSchedule() { scheduleSilentDictUpdateIfReady(fallbackSettings: offline!.settings) }
  func testBatch() { run([.wanxiangDicts, .icePinyin], silent: false) }

  /// For the renders of 长句增强's row: whether it waits for a model an update needs, and its model
  /// downloading at `progress` as turning it on does. Only what the page shows changes: nothing is
  /// written, run or downloaded, and the files and the plugin's status are read again.
  func testShowBoost(wanted: Bool, downloading progress: Double? = nil) {
    boostWanted = wanted
    setup = progress == nil ? PendingSetup() : PendingSetup(grammar: true)
    active = progress.map {
      UpdateRun(id: UUID(), task: Task {}, selection: nil, count: 1, silent: false, kind: .wanxiangGrammar, progress: $0)
    }
    refreshLanguageModel()
  }

  init(root: URL, offline: OfflineUpdates) {
    self.offline = offline
    rimeDir = root
    metaURL = root.appendingPathComponent("meta.json")
    hasNeuralEngine = offline.neuralEngine
    wanxiangInstalled = offline.startsWithWanxiang
    activeScheme = offline.startsWithWanxiang ? .wanxiang : nil
    squirrelApp = offline.squirrelApp
    remoteDicts = offline.asset
    settingsProvider = { offline.settings }
    isUserIdle = { true }
    keyboardQuiet = { true }
    inputMethodReady = { true }
    loadMeta()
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
    hasNeuralEngine = LanguageModel.hasNeuralEngine
    loadMeta()
    refreshLocalInfo()
  }

  // MARK: - Local Inspection

  func refreshLocalInfo() {
    let fm = FileManager.default
    wanxiangInstalled = RimeConfigManager.shared.isWanxiangInstalled()
    iceInstalled = IcePinyin.isInstalled(at: rimeDir)
    activeScheme = PinyinScheme.deployed(at: rimeDir)
    squirrelApp = RimeConfigManager.shared.installedSquirrel()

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

    refreshLanguageModel()
    localAppVersion = AppUpdate.localVersion
  }

  /// 长句增强's files and the plugin's status: the page asks again when it appears, and when the
  /// person comes back to the app.
  func refreshLanguageModel() {
    modelForms = LanguageModel.available ? LanguageModel.installed(at: rimeDir) : []
    modelStatus = LanguageModel.available ? LanguageModel.status(at: rimeDir) : nil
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

  /// The form of 长句增强's model this Mac downloads. nil where 长句增强 isn't available.
  var wantedForm: LanguageModel.Form? { LanguageModel.wanted(neuralEngine: hasNeuralEngine, cpuChosen: cpuChosen) }

  /// 长句增强 is on: a form of its model is here, or it was on before an update that needs a new one.
  var boostOn: Bool { LanguageModel.available && (!modelForms.isEmpty || boostWanted) }

  /// What turning 长句增强 on still downloads: the form this Mac wants, when it isn't here whole or
  /// the plugin found it damaged.
  var modelToDownload: LanguageModel.Form? {
    guard let wanted = wantedForm else { return nil }
    if !modelForms.contains(wanted) { return wanted }
    if let status = modelStatus, status.reason == .damaged, status.form == wanted { return wanted }
    return nil
  }

  /// 长句增强 is on and needs that download: from 2.0 or 2.1, or its files are damaged. It comes after a
  /// click or with the other updates, never in the background.
  var modelUpdate: LanguageModel.Form? { boostOn ? modelToDownload : nil }

  var modelUpdateBytes: Int64 { modelUpdate.map(LanguageModel.downloadSize) ?? 0 }

  /// The plugin said Core ML's form can't run on this Mac, and the CPU's would: the row offers it.
  var neuralEngineUnsupported: Bool {
    guard let status = modelStatus, !cpuChosen, modelForms.contains(.neuralEngine) else { return false }
    return status.form == .neuralEngine && status.reason == .unsupported
  }

  var hasMomongaAppUpdate: Bool { AppUpdate.isNewer(remoteMomongaRelease, than: localAppVersion) }

  var availableUpdateKinds: [CloudUpdateKind] {
    var list: [CloudUpdateKind] = []
    if wanxiangInstalled && (activeScheme == .wanxiang || activeScheme == nil) {
      if hasSchemaUpdate { list.append(.wanxiangSchema) }
      if hasDictsUpdate { list.append(.wanxiangDicts) }
      if modelUpdate != nil { list.append(.wanxiangGrammar) }
    } else if activeScheme == .ice && modelUpdate != nil {
      // 长句增强 is one setting for both 词库: 雾凇 needs the model's update as much.
      list.append(.wanxiangGrammar)
    }
    if hasMomongaAppUpdate { list.append(.momongaApp) }
    return list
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
    let needsMomongaCheck = remoteMomongaRelease == nil
    let hasCachedRemote = (!wanxiangInstalled || (remoteDicts != nil && remoteSchema != nil)) && !needsMomongaCheck
    if hasCachedRemote, failedChecks.isEmpty, let last = lastCheckedAt, Date().timeIntervalSince(last) < 24 * 3600 {
      if settings.autoUpdateWanxiangDicts, wanxiangInstalled, activeScheme == .wanxiang, hasDictsUpdate {
        scheduleSilentDictUpdateIfReady(fallbackSettings: settings)
      }
      return
    }
    Task {
      await checkAll(silent: true)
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
    active?.task.cancel()
    active = nil
  }

  private func checkRun(_ id: UUID) throws {
    try Task.checkCancellation()
    guard active?.id == id else { throw CancellationError() }
  }

  // MARK: - Check GitHub Releases

  private enum CheckResult: Sendable {
    case asset(RemoteAssetInfo)
    case release(CoreReleaseInfo)
    case failed
  }

  private func check(_ kind: CloudUpdateKind) async -> CheckResult {
    #if MOMONGA_TESTS
    if let offline {
      if offline.failedChecks.contains(kind) { return .failed }
      return kind == .momongaApp
        ? .release(CoreReleaseInfo(latestTag: "v1", publishedAt: nil, releaseURL: nil))
        : .asset(offline.asset)
    }
    #endif
    do {
      switch kind {
      case .momongaApp:
        return .release(try await AppUpdate.fetchLatest())
      case .wanxiangDicts:
        // Only GitHub lists them, and it can trickle: the check doesn't wait longer than this.
        return .asset(try await Download.within(15) { try await Self.nightlyAsset() })
      case .wanxiangSchema:
        return .asset(Self.wanxiangBase)
      // 长句增强's files are pinned: there is nothing newer to ask for.
      case .wanxiangGrammar, .icePinyin, .switchScheme: return .failed
      }
    } catch { return .failed }
  }

  func checkAll(silent: Bool = false) async {
    if !silent { cancelSilentBackgroundRunIfPossible() }
    guard !isChecking, !isBusy else { return }
    isChecking = true
    defer { isChecking = false }
    if !silent { lastActionFeedback = nil }
    #if MOMONGA_TESTS
    if offline == nil { refreshLocalInfo() }
    #else
    refreshLocalInfo()
    #endif
    let hashes = meta.tableDigests
    let checkWanxiang = wanxiangInstalled
    async let intact = Self.matchesTables(at: rimeDir, expected: hashes)
    var targets: [CloudUpdateKind] = [.momongaApp]
    if checkWanxiang { targets += [.wanxiangDicts, .wanxiangSchema] }
    let results = await withTaskGroup(of: (CloudUpdateKind, CheckResult).self) { group in
      for kind in targets {
        group.addTask { (kind, await self.check(kind)) }
      }
      var results: [CloudUpdateKind: CheckResult] = [:]
      for await (kind, result) in group { results[kind] = result }
      return results
    }
    if !(await intact), checkWanxiang, hashes == meta.tableDigests {
      localDictsDate = nil
      meta.tableDigests = nil
    }
    // Never advertise a stale download or renew the global 24-hour cache
    // after a partial check. Only successful components advance their dates.
    var dates = meta.lastSuccess ?? [:]
    let now = Date()
    // 万象's daily dictionaries are checked on GitHub. When it can't be reached, the daily check
    // says so only if they update by themselves; checking by hand always says so.
    let quiet: Set<CloudUpdateKind> = silent && settingsProvider?().autoUpdateWanxiangDicts != true ? [.wanxiangDicts] : []
    failedChecks = targets.filter { kind in
      if case .failed = results[kind] { return !quiet.contains(kind) }
      dates[kind.rawValue] = now
      return false
    }
    if !targets.isEmpty, failedChecks.isEmpty {
      lastCheckedAt = now
      meta.lastCheckedAt = now
    }
    func asset(_ kind: CloudUpdateKind) -> RemoteAssetInfo? {
      guard case .asset(let value) = results[kind] else { return nil }
      return value
    }
    if case .release(let value) = results[.momongaApp] { remoteMomongaRelease = value }
    else { remoteMomongaRelease = nil }
    remoteDicts = asset(.wanxiangDicts)
    remoteSchema = asset(.wanxiangSchema)
    meta.lastSuccess = dates
    meta.failedChecks = failedChecks.map(\.rawValue)
    meta.remoteDicts = remoteDicts
    meta.remoteSchema = remoteSchema
    meta.remoteMomongaRelease = remoteMomongaRelease
    saveMeta()
  }

  // MARK: - Download and installation

  @Published private(set) var isCommitting = false

  func startUpdate(_ kind: CloudUpdateKind, silent: Bool = false) {
    run([kind], silent: silent)
  }

  func startUpdateAll() {
    run(availableUpdateKinds, silent: false)
  }

  func installed(_ scheme: PinyinScheme) -> Bool {
    scheme == .wanxiang ? wanxiangInstalled : iceInstalled
  }

  private nonisolated static var iceAsset: RemoteAssetInfo {
    RemoteAssetInfo(versionLabel: IcePinyin.version, updatedAt: nil, downloadURL: IcePinyin.url,
                    sizeBytes: IcePinyin.size, releasePageURL: nil, digest: IcePinyin.digest)
  }

  /// Its address, size and digest are fixed, so installing asks GitHub for nothing else.
  private nonisolated static var wanxiangBase: RemoteAssetInfo {
    RemoteAssetInfo(versionLabel: WanxiangInstall.version, updatedAt: nil, downloadURL: WanxiangInstall.baseURL,
                    sizeBytes: WanxiangInstall.baseSize, releasePageURL: nil, digest: WanxiangInstall.schemaDigest)
  }

  private nonisolated static func schemeAssets(_ scheme: PinyinScheme) async throws -> PinyinPackageDownloads.Packages {
    scheme == .ice ? [(.icePinyin, iceAsset)] : [(.wanxiangSchema, wanxiangBase)]
  }

  private var enabledForSetup: Bool {
    #if MOMONGA_TESTS
    if let offline { return offline.enabled }
    #endif
    return RimeConfigManager.shared.imkInstallState() == .ready
  }

  private func startForDeployment() async throws {
    #if MOMONGA_TESTS
    if let offline { try await offline.startup(); return }
    #endif
    _ = try await InputMethodStartup.ensureRunning()
  }

  var setupPlan: PinyinPlan { PinyinPlan(choice: pendingScheme, includeGrammar: pendingGrammar) }

  /// For the guide on a Mac that has no scheme yet: choose 万象, download it in the background
  /// and install it once the input method is ready. The built-in pinyin keeps working until then.
  /// Does nothing while 鼠须管 is installed: it would pick up the new scheme from the shared folder.
  @discardableResult
  func startDefaultScheme() -> Task<Void, Never>? {
    guard pendingScheme == nil, activeScheme == nil, !wanxiangInstalled, !iceInstalled, squirrelApp == nil else { return nil }
    return useScheme(.wanxiang, includeGrammar: false)
  }

  /// Sets 万象 up from the app's own copy before the input method starts for the first time, so
  /// the first word already comes from the full dictionary. Compiling takes a few seconds and is
  /// done by the input method's `rime_deployer`, as Squirrel's installer does. If anything stands in
  /// the way the folder stays as it was, and 万象 arrives the usual way once 小飞鼠 is enabled.
  func installBundledScheme(ime: URL) async {
    guard let archive = WanxiangInstall.bundledBase, !isBusy, !inputMethodRunning, activeScheme == nil,
          !wanxiangInstalled, !iceInstalled, squirrelApp == nil else { return }
    isCommitting = true
    let root = rimeDir, asset = Self.wanxiangBase
    let done = await RimeMutations.shared.run {
      let built = await Task.detached(priority: .userInitiated) {
        (try? Self.installBundled(archive, asset: asset, ime: ime, root: root)) != nil
      }.value
      // macOS may have started 小飞鼠 meanwhile, on the files it found then: it reloads them now.
      if built, await MainActor.run(body: { self.inputMethodRunning }) { _ = await RimeConfigManager.requestDeployment() }
      return built
    }
    isCommitting = false
    refreshLocalInfo()
    guard done, pendingScheme == .wanxiang || pendingScheme == nil else { return }
    if pendingScheme == .wanxiang { cancelSetup(.wanxiang) }
    didApplySetup()
  }

  nonisolated static func installBundled(_ archive: URL, asset: RemoteAssetInfo, ime: URL, root: URL,
                                         words: URL? = WanxiangInstall.bundledWords, manager: RimeConfigManager = .shared) throws {
    let stage = try temporaryStage()
    var keepStage = false
    defer { if !keepStage { try? FileManager.default.removeItem(at: stage) } }
    var install = WanxiangInstall(root: root, stage: stage)
    install.selection = .wanxiang
    install.words = words
    try UpdateArchive.verify(archive, size: asset.sizeBytes, digest: asset.digest ?? "")
    try install.prepare(.wanxiangSchema, download: archive, asset: asset)
    var undo = WanxiangInstall.Rollback()
    do {
      _ = try install.commit(&undo, manager: manager)
      // Built aside and moved in file by file, so an input method that starts meanwhile never
      // reads a half-written table.
      let deployed = stage.appendingPathComponent("deployed", isDirectory: true)
      let build = deployed.appendingPathComponent("build", isDirectory: true)
      try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
      let contents = ime.appendingPathComponent("Contents", isDirectory: true)
      let deployer = Process()
      deployer.executableURL = contents.appendingPathComponent("MacOS/rime_deployer")
      deployer.arguments = ["--build", root.path, contents.appendingPathComponent("SharedSupport").path, build.path]
      deployer.currentDirectoryURL = stage
      deployer.standardInput = FileHandle.nullDevice
      deployer.standardOutput = FileHandle.nullDevice
      deployer.standardError = FileHandle.nullDevice
      try deployer.run()
      let limit = DispatchWorkItem { deployer.terminate() }
      DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: limit)
      deployer.waitUntilExit()
      limit.cancel()
      guard deployer.terminationReason == .exit, deployer.terminationStatus == 0,
            PinyinScheme.deployed(at: deployed) == .wanxiang else { throw CocoaError(.executableRuntimeMismatch) }
      try RimeDirectoryLock.withLock(at: root) { try moveBuild(build, into: root.appendingPathComponent("build", isDirectory: true)) }
      guard PinyinScheme.deployed(at: root) == .wanxiang else { throw CocoaError(.executableRuntimeMismatch) }
    } catch {
      do { try undo.restore() } catch let failure { keepStage = true; throw failure }
      throw error
    }
  }

  /// Moves each built file over the one in `target` with rename(2), which replaces it in one step.
  nonisolated static func moveBuild(_ source: URL, into target: URL) throws {
    let fm = FileManager.default
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    for name in try fm.contentsOfDirectory(atPath: source.path) {
      let from = source.appendingPathComponent(name), to = target.appendingPathComponent(name)
      var isDirectory: ObjCBool = false
      if fm.fileExists(atPath: from.path, isDirectory: &isDirectory), isDirectory.boolValue {
        try moveBuild(from, into: to)
      } else if rename(from.path, to.path) != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }
  }

  /// Where a scheme stands. Choosing one doesn't install it: the download, the installation into
  /// the input method and switching to it each report their own state.
  struct SchemeProgress: Equatable {
    enum Step: Equatable { case notStarted, waiting, running(Double?), done, failed(String) }
    var download = Step.notStarted
    var install = Step.notStarted
    var inUse = false
  }

  func progress(of scheme: PinyinScheme) -> SchemeProgress {
    let installed = installed(scheme)
    var result = SchemeProgress(inUse: installed && activeScheme == scheme)
    switch packageStates[scheme] {
    case .fetching(let fraction): result.download = .running(fraction)
    case .failed(let message): result.download = .failed(message)
    case .ready: result.download = .done
    case nil: if installed || cachedAssets[scheme] != nil { result.download = .done }
    }
    if switchingTo == scheme {
      result.install = .running(activeProgress)
    } else if installed {
      result.install = .done
    } else if pendingScheme == scheme && result.download == .done {
      result.install = lastSchemeFeedback.map { $0.ok ? .waiting : .failed($0.text) } ?? .waiting
    }
    return result
  }

  func preload(_ scheme: PinyinScheme) {
    guard !installed(scheme), packageStates[scheme] != .ready else { return }
    let task = packages.start(scheme)
    Task {
      if let verified = try? await task.value, packageStates[scheme] == .ready {
        cachedAssets[scheme] = verified
      }
    }
  }

  // A pending choice is independent of the release cache. Cancel by unlinking
  // this one file, so even a full disk does not require space for a new JSON file.
  private var setupURL: URL { metaURL.deletingLastPathComponent().appendingPathComponent("pending-setup.json") }

  @discardableResult
  private func storeSetup(_ next: PendingSetup) -> Bool {
    do {
      if next == PendingSetup() {
        if unlink(setupURL.path) != 0 && errno != ENOENT { throw CocoaError(.fileWriteUnknown) }
      } else {
        try FileManager.default.createDirectory(at: setupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: setupURL, options: .atomic)
      }
      setup = next
      setupStorageError = nil
      return true
    } catch {
      let message = L("未能保存拼音设置，请检查磁盘空间和写入权限后重试。", "Pinyin settings weren’t saved. Check disk space and permissions, then retry.")
      setupStorageError = message
      lastSchemeFeedback = (false, message)
      return false
    }
  }

  @discardableResult
  func cancelSetup(_ scheme: PinyinScheme) -> Bool {
    if pendingScheme == scheme {
      setupGeneration = UUID()
      setupTask?.cancel()
      setupTask = nil
      waitingForIdle = false
      if switchingTo == scheme && !isCommitting { active?.task.cancel() }
    }
    packages.cancel(scheme)
    if case .fetching = packageStates[scheme] { packageStates[scheme] = nil }
    guard pendingScheme == scheme else { return true }
    guard storeSetup(PendingSetup()) else {
      setupStorageError = L("未能取消。请检查写入权限并在退出前重试，否则下次启动会继续安装。",
                            "Couldn’t cancel. Check write access and retry before quitting, or setup will resume on launch.")
      return false
    }
    lastSchemeFeedback = nil
    return true
  }

  @discardableResult
  func useScheme(_ scheme: PinyinScheme, includeGrammar: Bool) -> Task<Void, Never>? {
    if let previous = pendingScheme, previous != scheme, !cancelSetup(previous) { return nil }
    guard storeSetup(PendingSetup(scheme: scheme, grammar: includeGrammar)) else { return nil }
    return resumeSetup()
  }

  func retrySetup() {
    guard storeSetup(setup) else { return }
    resumeSetup()
  }

  func cancelPendingGrammar() {
    guard pendingScheme == nil, pendingGrammar, !isCommitting else { return }
    if activeUpdateKind == .wanxiangGrammar { active?.task.cancel() }
    try? FileManager.default.removeItem(at: grammarDownloads)
    if storeSetup(PendingSetup()) { lastSchemeFeedback = nil }
  }

  /// Only resume choices the user confirmed. The guide and Settings can both close mid-download.
  @discardableResult
  func resumeSetup() -> Task<Void, Never>? {
    guard setup != PendingSetup(), setupStorageError == nil else { return nil }
    if let setupTask { needsAnotherPass = true; return setupTask }
    needsAnotherPass = false
    let generation = UUID()
    setupGeneration = generation
    lastSchemeFeedback = nil
    let task = Task {
      defer {
        if setupGeneration == generation {
          setupTask = nil
          waitingForIdle = false
          if needsAnotherPass { resumeSetup() }
        }
      }
      do {
        if let scheme = pendingScheme, !installed(scheme), cachedAssets[scheme] == nil {
          let files: PinyinPackageDownloads.Packages
          #if MOMONGA_TESTS
          if let offline { files = try await offline.packages?(scheme) ?? [] }
          else { files = try await packages.start(scheme).value }
          #else
          files = try await downloading { try await packages.start(scheme).value }
          #endif
          try Task.checkCancellation()
          cachedAssets[scheme] = files
        }
        guard enabledForSetup else { return }
        try await waitUntilReady()
        if let scheme = pendingScheme, activeScheme != scheme || !installed(scheme) {
          // Commit the base and daily dictionary first. A large optional model
          // must never roll back a working keyboard.
          let queue = scheme.steps(installed: installed(scheme), downloadGrammar: false)
          run(queue, silent: false, selection: scheme)
          guard switchingTo == scheme, let commit = active?.task else { return }
          await commit.value
          try Task.checkCancellation()
          guard lastSchemeFeedback?.ok == true else { return }
        }
        if let scheme = pendingScheme {
          guard activeScheme == scheme else { return }
          let files = cachedAssets.removeValue(forKey: scheme) ?? []
          packageStates[scheme] = nil
          let cache = archiveCache
          Task { for (kind, asset) in files { await cache.remove(kind, asset: asset) } }
          guard storeSetup(PendingSetup(grammar: pendingGrammar && modelToDownload != nil)) else { return }
          didApplySetup()
        }
        if pendingGrammar, pendingScheme == nil {
          // Either 词库: 长句增强 is one setting for both.
          if activeScheme != nil && modelToDownload != nil {
            try await waitUntilReady(waitForCheck: true)
            guard pendingGrammar, pendingScheme == nil, activeScheme != nil else { return }
            if modelToDownload != nil {
              run([.wanxiangGrammar], silent: false)
              await active?.task.value
              try Task.checkCancellation()
              guard pendingGrammar, pendingScheme == nil else { return }
              guard lastActionFeedback?.ok == true else {
                if lastActionFeedback?.ok == false { lastSchemeFeedback = lastActionFeedback }
                return
              }
            }
          }
          storeSetup(PendingSetup())
        }
      } catch is CancellationError {
      } catch {
        if setupGeneration == generation, !Task.isCancelled {
          lastSchemeFeedback = (false, error is URLError || error is DownloadFailure
            ? Self.failureMessage(error, kind: pendingScheme == .ice ? .icePinyin : .wanxiangSchema)
            : error.localizedDescription)
        }
      }
    }
    setupTask = task
    return task
  }

  private func waitUntilReady(waitForCheck: Bool = false) async throws {
    // This task holds neither the writer lock nor the update queue. Stay
    // cancellable while a recording, composition or draft is still active.
    var attempt = 0
    while true {
      try Task.checkCancellation()
      guard enabledForSetup, setup != PendingSetup(), setupStorageError == nil else { throw CancellationError() }
      if !isBusy, !changesBlocked(), !waitForCheck || !isChecking {
        if !inputMethodRunning {
          do { try await startForDeployment() }
          catch InputMethodStartup.Failure.unavailable where attempt < 2 { }
        }
        if let pid = inputMethodPID, await inputMethodReady(), inputMethodPID == pid,
           enabledForSetup, !isBusy, !changesBlocked(), !waitForCheck || !isChecking {
          try Task.checkCancellation()
          waitingForIdle = false
          return
        }
      }
      try Task.checkCancellation()
      if !waitingForIdle { waitingForIdle = true }
      try await setupDelay(.milliseconds(min(3000, 100 << attempt)))
      attempt = min(5, attempt + 1)
    }
  }

  private func run(_ queue: [CloudUpdateKind], silent: Bool, selection: PinyinScheme? = nil) {
    if !silent { cancelSilentBackgroundRunIfPossible() }
    guard !isBusy, let first = queue.first else { return }
    let localOrPinned = queue.allSatisfy { $0 == .switchScheme || $0 == .icePinyin }
    // A fresh Mac only checks the app release. It has no installed Wanxiang
    // tables to inspect, and the installer fetches its own verified assets.
    let installingWanxiang = selection == .wanxiang && !wanxiangInstalled
    guard !isChecking || localOrPinned || installingWanxiang else {
      if !silent {
        let fb = (false, L("正在检查更新，请稍后重试", "Update check in progress. Try again shortly."))
        if selection != nil { lastSchemeFeedback = fb } else { lastActionFeedback = fb }
      }
      return
    }
    let id = UUID()
    let previousScheme = activeScheme
    if !silent {
      if selection != nil { lastSchemeFeedback = nil } else { lastActionFeedback = nil }
    }
    let task = Task {
      defer {
        if !awaitingRelaunch && active?.id == id {
          active = nil
          isCommitting = false
        }
      }
      do {
        try checkRun(id)
        onUpdateStage(.started)
        let dataQueue = queue.filter { $0 != .momongaApp }
        if !dataQueue.isEmpty {
          try await self.updateData(dataQueue, selection: selection, silent: silent, runID: id)
          try checkRun(id)
          if let selection {
            if selection != previousScheme && self.activeScheme == selection {
              self.onUpdateStage(.schemeChanged)
            }
            self.lastSchemeFeedback = (true, L("已切换至", "Switched to ") + selection.title)
          } else if !silent {
            let msg = dataQueue == [.icePinyin]
              ? L("雾凇拼音已重新安装", "Wusong Pinyin reinstalled")
              : L("万象拼音更新已安装", "Wanxiang updates installed")
            self.lastActionFeedback = (true, msg)
          }
        }
        if queue.contains(.momongaApp) {
          try checkRun(id)
          active?.index = queue.count
          active?.kind = .momongaApp
          try await AppUpdate.install(checked: remoteMomongaRelease, run: appUpdateRun)
        } else {
          // The external app swapper can still roll back after this process exits.
          self.onUpdateStage(.completed)
        }
      } catch {
        guard active?.id == id else { return }
        if Task.isCancelled || error is CancellationError {
          if !silent {
            if selection != nil { lastSchemeFeedback = nil } else { lastActionFeedback = nil }
          }
          return
        }
        onUpdateStage(.failed)
        if !silent {
          let message = Self.failureMessage(error, kind: self.activeUpdateKind)
          let fb = (false, message)
          if selection != nil { self.lastSchemeFeedback = fb } else { self.lastActionFeedback = fb }
        }
      }
    }
    active = UpdateRun(id: id, task: task, selection: selection, count: queue.count, silent: silent, kind: first)
  }

  /// What a failed run says. Downloads say that the network may be the cause and to try again
  /// later; Momonga's own messages are whole sentences already; anything else says what failed.
  nonisolated static func failureMessage(_ error: Error, kind: CloudUpdateKind?) -> String {
    let title = kind?.title ?? L("更新", "the update")
    let cause = (error as? DownloadFailure)?.underlying ?? error
    if let network = cause as? URLError {
      if [.notConnectedToInternet, .networkConnectionLost].contains(network.code) {
        return L("网络已断开，\(title)没有下载完。联网后再试。",
                 "You’re offline, so \(title) didn’t finish downloading. Try again when you’re connected.")
      }
      return L("没能下载\(title)，可能是网络问题，请稍后再试。",
               "Couldn’t download \(title). It may be a network problem. Try again later.")
    }
    if error is DownloadFailure {
      return L("没能下载\(title)，可能是网络问题，请稍后再试。",
               "Couldn’t download \(title). It may be a network problem. Try again later.")
    }
    let own = ["MomongaUpdater", "Momonga.Update"].contains((error as NSError).domain)
    return own ? error.localizedDescription
      : L("操作失败：\(error.localizedDescription)", "Operation failed: \(error.localizedDescription)")
  }

  /// A step that reaches the network. Whatever stops it, other than a cancellation, is a
  /// `DownloadFailure`.
  private func downloading<T>(_ step: () async throws -> T) async throws -> T {
    do {
      return try await step()
    } catch let error where error is CancellationError || (error as? URLError)?.code == .cancelled {
      throw error
    } catch {
      throw DownloadFailure(underlying: error)
    }
  }

  /// Turns 长句增强 off and removes its files: the language model, and 2.0's grammar if Momonga installed
  /// it and it is still there.
  func uninstallGrammar() async {
    let grammar = meta.grammarAssetUpdatedAt != nil
    await uninstall(requiresDeploy: { $0 != nil }, remove: { try WanxiangInstall.removeBoost(at: $0, grammar: grammar) }) { deployed in
      meta.grammarAssetUpdatedAt = nil
      forgetBoost()
      try? FileManager.default.removeItem(at: grammarDownloads)
      saveMeta()
      return deployed
        ? L("长句增强已移除。", "Long Sentence Boost removed.")
        : L("长句增强已移除。请在“设置 › 输入 › 高级”中选择“重新载入输入法”以生效。", "Long Sentence Boost removed. Choose Reload Input Method in Settings › Input › Advanced to apply it.")
    }
  }

  func uninstallInactiveScheme(_ scheme: PinyinScheme) async {
    await uninstall(requiresDeploy: { $0 != nil }, remove: { try WanxiangInstall.removeInactiveScheme(scheme, at: $0) }) { deployed in
      forgetRemoved(scheme)
      return deployed
        ? L("已卸载\(scheme.title)", "Uninstalled \(scheme.title)")
        : L("已移除\(scheme.title)。请在“设置 › 输入 › 高级”中选择“重新载入输入法”以生效。", "Removed \(scheme.title). Choose Reload Input Method in Settings › Input › Advanced to apply it.")
    }
  }

  private func uninstall(requiresDeploy: @Sendable (PinyinScheme?) -> Bool,
                         remove: @escaping @Sendable (URL) throws -> Void, didRemove: (Bool) -> String) async {
    cancelSilentBackgroundRunIfPossible()
    guard !isBusy, !isChecking else { return }
    let root = rimeDir
    if requiresDeploy(PinyinScheme.deployed(at: root)) && RimeConfigManager.shared.inputMethodPID() == nil {
      lastActionFeedback = (false, L("小飞鼠输入法未运行，请先切换至小飞鼠后再试。", "Momonga Input Method is not running. Switch to Momonga and try again."))
      return
    }
    isCommitting = true
    defer { isCommitting = false }
    do {
      let deployed = try await RimeMutations.shared.run {
        try await Task.detached { try remove(root) }.value
        return requiresDeploy(PinyinScheme.deployed(at: root)) ? await RimeConfigManager.shared.deploy() : true
      }
      let message = didRemove(deployed)
      refreshLocalInfo()
      lastActionFeedback = (deployed, message)
    } catch {
      lastActionFeedback = (false, L("卸载失败：\(error.localizedDescription)", "Uninstall failed: \(error.localizedDescription)"))
    }
  }

  /// What the app knew about a 词库 it removed: 万象's updates. 长句增强 stays as it was, waiting for its
  /// model or not, with what was downloaded of it: it is one setting for both 词库, and the one in use
  /// keeps it (`WanxiangInstall.removeInactiveScheme`).
  func forgetRemoved(_ scheme: PinyinScheme) {
    guard scheme == .wanxiang else { return }
    meta.dictAssetUpdatedAt = nil
    meta.tableDigests = nil
    meta.remoteDicts = nil
    meta.remoteSchema = nil
    remoteDicts = nil
    remoteSchema = nil
    saveMeta()
  }

  /// 长句增强 was on only to wait for its model, and the person turned it off. Also forgets the
  /// choice of the CPU's form, so turning it on again tries Core ML's first.
  func forgetBoost() {
    meta.boostWanted = nil
    meta.cpuModel = nil
    boostWanted = false
    cpuChosen = false
    saveMeta()
  }

  /// The plugin said Core ML's form can't run on this Mac, and the person asked for the CPU's: it
  /// downloads like turning 长句增强 on, and Core ML's files go once it is in place.
  @discardableResult
  func useCPUModel() -> Task<Void, Never>? {
    meta.cpuModel = true
    cpuChosen = true
    saveMeta()
    return useScheme(boostScheme, includeGrammar: true)
  }

  /// The 词库 whose row turns 长句增强 on: the one in use. 长句增强 is one setting for both.
  var boostScheme: PinyinScheme { activeScheme ?? .wanxiang }

  /// 2.0's 长句增强 was 万象's grammar for librime's octagram plugin, which this version has neither of.
  /// At its first start the grammar goes off in 万象's patch and its file goes, where Momonga
  /// installed it. 长句增强 stays on and the row asks for the language model: nothing downloads
  /// until the person asks.
  func retireOldGrammar() async {
    guard meta.grammarAssetUpdatedAt != nil else { return }
    let root = rimeDir
    let retired = await RimeMutations.shared.run {
      (try? await Task.detached { try WanxiangInstall.retireGrammar(at: root) }.value) != nil
    }
    guard retired else { return }
    meta.grammarAssetUpdatedAt = nil
    refreshLanguageModel()
    if LanguageModel.available && modelForms.isEmpty {
      meta.boostWanted = true
      boostWanted = true
    }
    saveMeta()
  }

  private func dictionaryAsset() async throws -> RemoteAssetInfo {
    #if MOMONGA_TESTS
    if let offline { return offline.asset }
    #endif
    return try await Self.nightlyAsset()
  }

  private nonisolated static func nightlyAsset() async throws -> RemoteAssetInfo {
    try await fetchGitHubAsset(
      apiURL: "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/tags/dict-nightly",
      assetName: "base-dicts.zip")
  }

  private func updateData(_ queue: [CloudUpdateKind], selection: PinyinScheme?, silent: Bool = false, runID: UUID) async throws {
    if !inputMethodRunning && selection == nil { try await startForDeployment() }
    let stage = try Self.temporaryStage()
    var preserveBackup = false
    defer { if !preserveBackup { try? FileManager.default.removeItem(at: stage) } }
    var pending = WanxiangInstall(root: rimeDir, stage: stage)
    pending.selection = selection
    for (index, kind) in queue.enumerated() {
      try checkRun(runID)
      active?.kind = kind
      active?.index = index + 1
      active?.phase = L("正在检查版本…", "Checking version…")
      active?.progress = nil
      let cached = selection.flatMap { cachedAssets[$0]?.first { $0.0 == kind }?.1 }
      let asset: RemoteAssetInfo
      switch kind {
      case .wanxiangDicts:
        if let cached { asset = cached } else { asset = try await downloading { try await dictionaryAsset() } }
        try checkRun(runID)
        if let date = asset.updatedAt, let prior = meta.dictAssetUpdatedAt, date < prior {
          throw Self.makeError(L("无法安装旧版词库", "Cannot install an older dictionary version"))
        }
        remoteDicts = asset
      case .wanxiangSchema:
        asset = cached ?? Self.wanxiangBase
        try checkRun(runID)
        guard asset.digest == WanxiangInstall.schemaDigest,
              Self.compareSemver(Self.normalizeVersion(asset.versionLabel), Self.normalizeVersion(localSchemaVersion)) >= 0 else {
          let name = PinyinScheme.wanxiang.title
          throw Self.makeError(L("这个版本的\(name)没能通过检查，已保留现有版本。",
                                 "This version of \(name) didn’t pass Momonga’s check, so your current version stays."))
        }
        remoteSchema = asset
      case .wanxiangGrammar:
        try await addLanguageModel(&pending, runID: runID)
        continue
      case .icePinyin:
        asset = Self.iceAsset
      case .momongaApp, .switchScheme: continue
      }
      let dest = stage.appendingPathComponent(asset.downloadURL.lastPathComponent)
      let restored = cached == nil ? false : try await archiveCache.materialize(kind, asset: asset, at: dest)
      if !restored {
        try await downloading {
          try await downloadFile(from: Mirror.sources(for: asset.downloadURL, digest: asset.digest), to: dest,
                                 expectedSize: asset.sizeBytes, digest: asset.digest)
        }
      }
      try checkRun(runID)
      active?.progress = nil
      active?.phase = L("正在验证更新文件…", "Verifying update files…")
      #if MOMONGA_TESTS
      if let offline { await offline.prepare(); continue }
      #endif
      pending = try await Self.prepare(pending, kind: kind, source: dest, asset: asset)
      try checkRun(runID)
    }

    defer { if active?.id == runID { isCommitting = false } }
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
          throw Self.makeError(L("更新未生效，已尝试恢复上一版本。", "The update didn’t take effect. Momonga tried to restore the previous version."))
        }
        if let selection, PinyinScheme.deployed(at: install.root) != selection {
          throw Self.makeError(L("没能换用\(selection.title)，已恢复原来的设置。",
                                 "Couldn’t switch to \(selection.title). Your previous settings are back."))
        }
        // The new form of 长句增强's model is in place: the other one goes (a gguf from 2.1 on a Mac
        // with a Neural Engine, or Core ML's files once the CPU's replaced them).
        if let form = install.modelForm {
          try? await Task.detached { try WanxiangInstall.removeModel(except: form, at: install.root) }.value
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
          throw Self.makeError(L("已恢复旧版文件。请在“设置 › 输入 › 高级”中选择“重新载入输入法”。", "Previous files restored. Choose Reload Input Method in Settings › Input › Advanced."))
        }
        throw error
      }
    }
    #if MOMONGA_TESTS
    if offline != nil {
      if let selection {
        activeScheme = selection
        if selection == .wanxiang { wanxiangInstalled = true } else { iceInstalled = true }
      }
      return
    }
    #endif
    if let date = install.nightlyDate {
      meta.dictAssetUpdatedAt = date
      meta.tableDigests = hashes
    }
    if install.modelForm != nil {
      try? FileManager.default.removeItem(at: grammarDownloads)
      meta.boostWanted = nil
      boostWanted = false
    }
    saveMeta()
    refreshLocalInfo()
  }

  /// 长句增强: the form of its language model this Mac wants, Core ML's in one archive or the gguf.
  private func addLanguageModel(_ pending: inout WanxiangInstall, runID: UUID) async throws {
    guard let form = modelToDownload ?? wantedForm else { return }
    let asset = form == .cpu
      ? RemoteAssetInfo(versionLabel: "v1", updatedAt: nil, downloadURL: LanguageModel.ggufURL,
                        sizeBytes: LanguageModel.gguf.size, releasePageURL: nil, digest: LanguageModel.gguf.digest)
      : RemoteAssetInfo(versionLabel: "v1", updatedAt: nil, downloadURL: LanguageModel.archiveURL,
                        sizeBytes: LanguageModel.archiveSize, releasePageURL: nil, digest: LanguageModel.archiveDigest)
    let file = try await downloading {
      try await keptDownload(asset.downloadURL, size: asset.sizeBytes, digest: asset.digest!, before: 0, total: asset.sizeBytes)
    }
    try checkRun(runID)
    active?.progress = nil
    active?.phase = L("正在验证更新文件…", "Verifying update files…")
    #if MOMONGA_TESTS
    if let offline {
      await offline.prepare()
      pending.modelForm = form
      return
    }
    #endif
    pending = try await Self.prepare(pending, kind: .wanxiangGrammar, source: file, asset: asset)
    try checkRun(runID)
  }

  /// 长句增强's files download into a folder that outlives the run, so a dropped connection, a retry or
  /// a relaunch continues where the download stopped. Removed once installed, or when 长句增强 is
  /// turned off.
  private var grammarDownloads: URL {
    metaURL.deletingLastPathComponent().appendingPathComponent("GrammarDownloads", isDirectory: true)
  }

  /// One of 长句增强's files in `grammarDownloads`, with one progress for both (`keptFile`).
  private func keptDownload(_ url: URL, size: Int64, digest: String, before: Int64, total: Int64) async throws -> URL {
    guard let id = active?.id else { throw CancellationError() }
    let progress: @Sendable (Int64, Int64) -> Void = { [weak self] written, _ in
      Task { @MainActor in
        guard let self, self.active?.id == id, !self.isCommitting, self.active?.task.isCancelled == false else { return }
        self.active?.progress = min(0.99, Double(before + written) / Double(total))
        self.active?.phase = L("正在下载", "Downloading")
          + " · \(Self.formatBytes(before + written)) / \(Self.formatBytes(total))"
      }
    }
    let file = grammarDownloads.appendingPathComponent(url.lastPathComponent)
    #if MOMONGA_TESTS
    if let offline {
      offline.kept.append(url.lastPathComponent)
      try await offline.download { progress($0, $1) }
      return file
    }
    #endif
    try FileManager.default.createDirectory(at: grammarDownloads, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    try await Self.keptFile(url, at: file, size: size, digest: digest, onProgress: progress)
    return file
  }

  /// A pinned file at `file`. One already there whole isn't fetched again. Otherwise ModelScope's
  /// copy first and the original address second (`Download.file`); a cut download stays for the
  /// next try, which continues it.
  nonisolated static func keptFile(_ url: URL, at file: URL, size: Int64, digest: String,
                                   fetch: Download.Fetch = Download.stream { Mirror.trusted($0) },
                                   onProgress: @escaping Download.Progress = { _, _ in }) async throws {
    if (try? await Task.detached { try UpdateArchive.verify(file, size: size, digest: digest) }.value) != nil { return }
    try? FileManager.default.removeItem(at: file)
    try await Download.file(from: Mirror.sources(for: url, digest: digest), to: file, size: size, digest: digest,
                            keep: true, fetch: fetch, onProgress: onProgress)
  }

  private func beginCommit(silent: Bool, runID: UUID) async throws {
    // The writer lock may have been held for a while. Idle keys alone cannot
    // distinguish an abandoned composition from a user reading the candidates.
    let pid = inputMethodPID
    let needsIdle = silent || switchingTo != nil
    let ready = needsIdle && pid != nil ? await inputMethodReady() : false
    try checkRun(runID)
    if let switchingTo {
      guard switchingTo == pendingScheme, enabledForSetup else { throw CancellationError() }
      guard ready, pid == inputMethodPID, !changesBlocked() else {
        // Lost readiness while the archive was staged. Release the writer
        // before waiting again. The user's selection remains cancellable.
        needsAnotherPass = true
        throw CancellationError()
      }
    }
    if silent {
      guard let settings = settingsProvider?(), settings.autoCheckUpdates, settings.autoUpdateWanxiangDicts,
            wanxiangInstalled, activeScheme == .wanxiang else { throw CancellationError() }
      guard ready, pid == inputMethodPID, !restartBlocked(), isUserIdle() else {
        scheduleSilentDictUpdateIfReady(fallbackSettings: settings, initialDelay: .seconds(15))
        throw CancellationError()
      }
    }
    active?.silent = false
    isCommitting = true
    active?.phase = L("正在应用更改，暂时无法取消…", "Applying changes. You can’t cancel this step.")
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

  /// Without `bridge` the input method isn't asked, and only the keyboard says it is idle.
  private func inputMethodIdle(bridge: Bool = true) async -> Bool {
    guard keyboardQuiet() else { return false }
    let pid = inputMethodPID
    if bridge, pid != nil, !(await inputMethodReady()) { return false }
    return pid == inputMethodPID && keyboardQuiet()
  }

  /// `bridge: false` is only for the launch repair of a copy older than 2.0.0, which never
  /// answers the bridge (`InputMethodInstaller.answersBridge`).
  func mayRestartNow(bridge: Bool = true) async -> Bool {
    func available() -> Bool { !restartBlocked() && !RimeMutations.hasActiveMutation }
    guard available(), await inputMethodIdle(bridge: bridge) else { return false }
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

  private var appUpdateRun: AppUpdate.Run {
    AppUpdate.Run(
      phase: { [weak self] text, progress in
        self?.active?.phase = text
        self?.active?.progress = progress
      },
      download: { [weak self] from, to, size, digest in
        guard let self else { throw CancellationError() }
        try await self.downloadFile(from: from, to: to, expectedSize: size, digest: digest)
      },
      mayRestartNow: { [weak self] in await self?.mayRestartNow() ?? false },
      commit: { [weak self] in
        self?.active?.silent = false
        self?.isCommitting = true
      },
      awaitingRelaunch: { [weak self] in self?.awaitingRelaunch = $0 }
    )
  }

  private nonisolated static func temporaryStage() throws -> URL {
    let stage = FileManager.default.temporaryDirectory.appendingPathComponent("momonga-update-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return stage
  }

  func cancelUpdate() {
    guard !isCommitting else { return }
    if let switchingTo { cancelSetup(switchingTo) }
    if activeUpdateKind == .wanxiangGrammar { cancelPendingGrammar() }
    active?.phase = L("正在取消…", "Canceling…")
    active?.task.cancel()
  }

  private func downloadFile(from sources: [URL], to dest: URL, expectedSize: Int64, digest: String?) async throws {
    guard let id = active?.id else { throw CancellationError() }
    let transfer = UUID()
    active?.transfer = transfer
    defer { if active?.transfer == transfer { active?.transfer = nil } }
    let progress: @MainActor @Sendable (Int64, Int64) -> Void = { [weak self] written, total in
      guard let self, self.active?.id == id, self.active?.transfer == transfer, total > 0, written >= 0,
            !self.isCommitting, self.active?.task.isCancelled == false else { return }
      self.active?.progress = min(0.99, Double(written) / Double(total))
      self.active?.phase = L("正在下载", "Downloading") + " · \(Self.formatBytes(written)) / \(Self.formatBytes(total))"
    }
    #if MOMONGA_TESTS
    if let offline { return try await offline.download(progress) }
    #endif
    try await Self.transfer(from: sources, to: dest, expectedSize: expectedSize, digest: digest, progress: progress)
    try checkRun(id)
  }

  /// From ModelScope first when it holds the file, then from GitHub (`Download.file`).
  private nonisolated static func transfer(from sources: [URL], to dest: URL, expectedSize: Int64, digest: String?,
                                          progress: @escaping PinyinPackageDownloads.Progress) async throws {
    guard expectedSize > 0, expectedSize <= 1024 * 1024 * 1024, let digest,
          digest.range(of: "^sha256:[0-9a-f]{64}$", options: .regularExpression) != nil,
          !sources.isEmpty, sources.allSatisfy(Mirror.isSource) else {
      throw Self.makeError(L("下载地址、文件大小或校验信息无效", "Invalid download URL, file size, or checksum"))
    }
    try Task.checkCancellation()
    // The app brings this one along. The checks are the same as for a download.
    if digest == WanxiangInstall.schemaDigest, let bundled = WanxiangInstall.bundledBase {
      try await Task.detached {
        try FileManager.default.copyItem(at: bundled, to: dest)
        try UpdateArchive.verify(dest, size: expectedSize, digest: digest)
      }.value
      return await progress(expectedSize, expectedSize)
    }
    try await Download.file(from: sources, to: dest, size: expectedSize, digest: digest,
                            fetch: Download.stream { Mirror.trusted($0) }) { written, total in
      Task { @MainActor in progress(written, total) }
    }
    try Task.checkCancellation()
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
      if [502, 503, 504].contains(code) { throw URLError(.resourceUnavailable) }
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

  private nonisolated static func parseISO8601(_ str: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: str) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: str)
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
    if let data = try? Data(contentsOf: setupURL),
       let request = try? JSONDecoder().decode(PendingSetup.self, from: data) {
      setup = request
    }
    guard let data = try? Data(contentsOf: metaURL),
          let decoded = try? JSONDecoder().decode(PersistedMeta.self, from: data) else { return }
    meta = decoded
    lastCheckedAt = decoded.lastCheckedAt
    failedChecks = decoded.failedChecks?.compactMap(CloudUpdateKind.init(rawValue:)) ?? []
    remoteDicts = decoded.remoteDicts
    remoteSchema = decoded.remoteSchema
    remoteMomongaRelease = decoded.remoteMomongaRelease
    boostWanted = decoded.boostWanted == true
    cpuChosen = decoded.cpuModel == true
  }

  @discardableResult
  private func saveMeta() -> Bool {
    do {
      try FileManager.default.createDirectory(at: metaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(meta).write(to: metaURL, options: .atomic)
      return true
    } catch { return false }
  }
}
