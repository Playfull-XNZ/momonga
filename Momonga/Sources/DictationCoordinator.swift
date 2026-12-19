import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import Darwin
import Foundation
import os

@MainActor
final class DictationCoordinator: ObservableObject {
  @Published var settings: AppSettings
  @Published var history: [DictationRecord]
  @Published var rimeSnapshot: RimeSettingsSnapshot {
    didSet {
      if oldValue.appearance != rimeSnapshot.appearance { hud.applyAppearance(rimeSnapshot.appearance) }
    }
  }
  @Published var rimeDraft: RimeSettingsSnapshot {
    didSet {
      guard oldValue.appearance != rimeDraft.appearance,
            rimeDraft.appearance != rimeSnapshot.appearance, appearanceSave == nil else { return }
      // Coalesce slider events, but keep applying changes during a long drag.
      appearanceSave = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
        guard !Task.isCancelled, let self else { return }
        self.appearanceSave = nil
        self.flushAppearance()
      }
    }
  }
  private let rimeConfig: RimeConfigManager
  private var appearanceSave: Task<Void, Never>?
  @Published private(set) var rimeSupportsWordGuard: Bool = false
  @Published var isRecording: Bool = false
  @Published var isProcessing: Bool = false
  @Published private(set) var hotKeyConflicts: Set<HotKeySpec> = []
  var preferredHotKey: HotKeySpec {
    settings.hotKeys.first { !hotKeyConflicts.contains($0) } ?? settings.hotKey
  }
  @Published var micAuthStatus: AVAuthorizationStatus

  var onRequestOpenHistory: (() -> Void)?

  private let hotKeyManager: HotKeyManager
  private let imkBridge: IMKBridgeClient
  private let audioRecorder = AudioRecorder()
  private let volumeDucker = VolumeDucker()
  private let hud = DictationHUDPanel()

  private struct StartSessionOutcome {
    let prep: IMKPrepareResult?
    let asr: ASRSession?
    let asrStartError: Error?
  }

  private var volatileHistory = Set<UUID>()
  private var settingsAtStart: AppSettings?
  private var oauthGenerationAtStart: UUID?
  private var recordingID = UUID()
  @Published var storageError: String?
  @Published private(set) var applyingConfiguration = false
  @Published private(set) var inputIcon: InputIconChoice?
  @Published private(set) var changingIcon = false
  @Published private(set) var iconNeedsRestart = false
  private var pendingTerms: [String]?
  private var termWriter: Task<Void, Never>?

  private func persistHistory() {
    guard settings.persistHistoryToDisk else { return }
    let records = history.filter { !volatileHistory.contains($0.id) }
    if !SettingsStore.shared.saveHistory(records) {
      storageError = L("无法保存听写记录", "Could not save history")
    }
  }

  private func clearHistoryFile() {
    if !SettingsStore.shared.deletePersistedHistory() {
      storageError = L("无法删除本机听写记录，请检查文件权限", "Could not remove saved history. Check file permissions.")
    }
  }

  private func enqueueTerms(_ terms: [String]) {
    pendingTerms = terms
    guard termWriter == nil else { return }
    termWriter = Task {
      defer { termWriter = nil }
      while let next = pendingTerms {
        pendingTerms = nil
        if await rimeConfig.syncTermsToPersonalDict(next) < 0 && pendingTerms == nil {
          storageError = L("个人词典同步失败，请稍后重试", "Could not sync your dictionary. Try again later.")
        }
      }
    }
  }

  func syncTermsNow() async -> Int {
    await termWriter?.value
    return await rimeConfig.syncTermsToPersonalDict(settings.personalTerms)
  }

  private let diagnostics: ProductDiagnostics?
  private let audioGate: AudioStreamGate
  private var activeASR: ASRSession?
  private var activeStartTask: Task<StartSessionOutcome, Never>?
  private var activeProcessingTask: Task<Void, Never>?
  private var retryCommitTask: Task<Void, Never>?
  private var quickInsertTestTask: Task<Void, Never>?
  private var retryCommitGeneration: UInt64 = 0
  private var inFlightProcessingASR: ASRSession?
  private var inFlightPrep: IMKPrepareResult?
  private var processingGeneration: UInt64 = 0
  private var sessionAborted = false
  private var hasDetectedVoiceActivity = false
  private var maxDurationTimer: Timer?
  private var silenceWatchTimer: Timer?
  private var lastVoiceActivityUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
  private var workspaceObservers: [NSObjectProtocol] = []
  private let distributedCenter: NotificationCenter
  private var distributedObservers: [NSObjectProtocol] = []

  private var sessionStartTime: Date = Date()
  private var sessionTargetPID: pid_t = 0
  private var sessionTargetBundle: String = ""
  private var sessionWorkspaceSwitched = false
  private var sessionTriggeredByFn = false
  private var preparedContext: IMKPrepareResult?
  private var latestPartialText: String = ""
  private var latestPartialSeq: UInt64 = 0
  private var lastInlineMarkedText: String = ""
  private var inlineMarkedActive = false
  private enum InlinePreview { case atCursor, deferred, unavailable }
  private var inlinePreview: InlinePreview = .atCursor

  private var fallbackText: String = ""
  private var activeFallbackID: UUID?
  private var lastFallbackContext: (text: String, prep: IMKPrepareResult, recordID: UUID, alreadyCopied: Bool)?
  private var isFallbackVisible = false

  private var shortcutSession = DictationShortcutSession.idle
  private var isRecordingSessionActive: Bool { shortcutSession != .idle }
  private var capturingShortcut = false

  var isBusyForRestart: Bool {
    isRecordingSessionActive || isRecording || isProcessing || retryCommitTask != nil ||
      quickInsertTestTask != nil || isFallbackVisible || applyingConfiguration ||
      termWriter != nil || appearanceSave != nil || capturingShortcut
  }

  #if MOMONGA_TESTS
  var testHUDStyle: CandidateAppearance { hud.viewModel.appearance }
  lazy var testPasteboard = NSPasteboard.withUniqueName()

  func testInsertionFallback(_ result: IMKCommitResult, text: String, prep: IMKPrepareResult) -> HUDViewModel {
    precondition(!result.ok)
    settings.persistHistoryToDisk = false
    hud.testOffscreen = true
    setupCallbacks()
    showFallbackAndSave(raw: text, final: text, prep: prep, reason: result.reason, failDetail: result.reasonDetail,
                        polishError: nil, provider: "test", polishMode: .raw, durationMs: 1000,
                        audioDurationMs: 900, usage: nil)
    return hud.viewModel
  }

  func testFinishRecording(_ prep: IMKPrepareResult, asr: ASRSession, activations: [pid_t], secure: Bool) async -> HUDViewModel {
    settings.persistHistoryToDisk = false
    settings.soundFeedbackEnabled = false
    settings.autoCopyOnFallback = false
    settings.asrProvider = .appleSpeech
    settings.polishMode = .raw
    setupCallbacks()
    let (vm, _) = testBeginPreview(nil, inline: !prep.deferred)
    sessionTargetPID = prep.pid
    sessionTargetBundle = prep.frontApp
    for pid in activations { applicationActivated(pid, active: true) }
    preparedContext = prep
    imkBridge.setTestSession(prep)
    activeASR = asr
    if secure { _ = audioGate.blockIfSecure(reason: "secure_input") }
    stopAndCommitSession()
    await activeProcessingTask?.value
    return vm
  }

  // Isolate settings and dictation from the system input source and shortcuts.
  init(testRimeConfig: RimeConfigManager, testBridge: IMKBridgeClient? = nil,
       testCenter: NotificationCenter = NotificationCenter(), diagnostics: ProductDiagnostics? = nil) {
    self.diagnostics = diagnostics
    distributedCenter = testCenter
    audioGate = AudioStreamGate()
    micAuthStatus = .notDetermined
    hotKeyManager = HotKeyManager(testCenter: NotificationCenter())
    imkBridge = testBridge ?? IMKBridgeClient(testExchange: { _ in preconditionFailure("Unexpected IMK request") })
    self.rimeConfig = testRimeConfig
    self.settings = AppSettings()
    self.history = []
    let snap = testRimeConfig.loadSnapshot()
    self.rimeSnapshot = snap
    self.rimeDraft = snap
    hud.applyAppearance(snap.appearance)
    observePreviewLoss()
    diagnostics?.context = { [weak self] in self?.diagnosticContext(scheme: nil) ?? .init() }
  }

  func testBeginPreview(_ prep: IMKPrepareResult?, inline: Bool) -> (HUDViewModel, (String, UInt64) -> Void) {
    resetPreview()
    recordingID = UUID()
    let id = recordingID
    shortcutSession = .locked
    preparedContext = prep
    if let prep { imkBridge.setTestSession(prep) }
    hud.testOffscreen = true
    hud.showRecording(isHandsFreeLocked: true)
    return (hud.viewModel, { [weak self] text, seq in
      self?.receivePartial(text, sequence: seq, recording: id, inline: inline)
    })
  }
  #endif

  init() {
    diagnostics = .shared
    distributedCenter = DistributedNotificationCenter.default()
    audioGate = AudioStreamGate(isSecureInput: { IsSecureEventInputEnabled() })
    micAuthStatus = AudioRecorder.authorizationStatus()
    hotKeyManager = HotKeyManager()
    imkBridge = IMKBridgeClient()
    self.rimeConfig = .shared
    let loadedSettings = SettingsStore.shared.loadSettings()
    L10n.shared.apply(preference: loadedSettings.appLanguage)
    self.settings = loadedSettings
    self.history = loadedSettings.persistHistoryToDisk ? SettingsStore.shared.loadHistory() : []
    let snap = rimeConfig.loadSnapshot()
    self.rimeSnapshot = snap
    self.rimeDraft = snap
    hud.applyAppearance(snap.appearance)
    self.rimeSupportsWordGuard = rimeConfig.supportsWordGuard

    storageError = SettingsStore.shared.settingsLoadError
    if !loadedSettings.persistHistoryToDisk && storageError == nil { clearHistoryFile() }
    setupCallbacks()
    observeSleep()
    observePreviewLoss()
    registerConfiguredHotKey()
    diagnostics?.context = { [weak self] in
      self?.diagnosticContext(scheme: WanxiangUpdateManager.shared.activeScheme) ?? .init()
    }
  }

  private func diagnosticContext(scheme: PinyinScheme?) -> DiagnosticReport.Context {
    var context = DiagnosticReport.Context()
    switch scheme {
    case .wanxiang: context.scheme = .wanxiang
    case .ice: context.scheme = .rimeIce
    case nil: break
    }
    context.stage = isRecording ? .recording : isProcessing ? .processing : .idle
    let config = (isRecording || isProcessing) ? settingsAtStart ?? settings : settings
    if config.dictationEnabled {
      context.stream = config.inlineLivePreview && config.asrProvider.isStreaming
      context.polish = config.polishMode != .raw
      switch config.asrProvider {
      case .doubao: context.voice = .doubao
      case .appleSpeech: context.voice = .apple
      case .qwenMLX: context.voice = .qwen
      case .openAICompatible: context.voice = .openAI
      case .dashscopeRealtime: context.voice = .dashscope
      }
    }
    return context
  }

  deinit {
    for obs in workspaceObservers {
      NSWorkspace.shared.notificationCenter.removeObserver(obs)
    }
    for obs in distributedObservers {
      distributedCenter.removeObserver(obs)
    }
  }

  /// Called from `applicationWillTerminate` to ensure system audio volume and input source are restored synchronously.
  func prepareForTermination() {
    flushAppearance()
    let prepToRestore = preparedContext ?? inFlightPrep
    cancelActiveSession()
    hotKeyManager.unregisterMain()
    hotKeyManager.unregisterEscape()
    volumeDucker.restoreImmediately()
    if let prep = prepToRestore {
      imkBridge.restoreSyncBestEffort(prep)
    }
  }

  @discardableResult
  func flushAppearance() -> Bool {
    appearanceSave?.cancel()
    appearanceSave = nil
    let next = rimeDraft.appearance.normalized
    if next != rimeSnapshot.appearance {
      guard rimeConfig.saveAppearance(next) else {
        rimeDraft.appearance = rimeSnapshot.appearance
        storageError = L("无法保存外观设置", "Could not save appearance settings")
        return false
      }
      rimeSnapshot.appearance = next
    }
    if rimeDraft.appearance != next { rimeDraft.appearance = next }
    return true
  }

  var isRimeDraftDirty: Bool {
    var draft = rimeDraft
    draft.appearance = rimeSnapshot.appearance
    return draft != rimeSnapshot
  }

  var isAppearanceAtDefault: Bool { rimeDraft.isAppearanceAtDefault }

  var isInputMethodAtDefault: Bool {
    let def = RimeSettingsSnapshot()
    let cur = rimeDraft
    guard cur.pageSize == def.pageSize,
          cur.shiftLAction == def.shiftLAction,
          cur.shiftRAction == def.shiftRAction,
          cur.capsLockAction == def.capsLockAction,
          cur.asciiModeApps == def.asciiModeApps else {
      return false
    }
    switch WanxiangUpdateManager.shared.activeScheme {
    case .wanxiang:
      return cur.pagingKeyPreset == def.pagingKeyPreset
        && cur.emojiEnabled == def.emojiEnabled
        && cur.backtickMiddleDot == def.backtickMiddleDot
        && cur.contextualSuggestions == def.contextualSuggestions
        && cur.enableCorrection == def.enableCorrection
        && cur.contextReorderEnabled == def.contextReorderEnabled
        && (!rimeSupportsWordGuard || cur.userDictGuardMinCommits == def.userDictGuardMinCommits)
    case .ice:
      return cur.pagingKeyPreset == def.pagingKeyPreset
        && cur.emojiEnabled == def.emojiEnabled
    case nil:
      return true
    }
  }

  func refreshInputIcon() {
    #if !MOMONGA_TESTS
    guard !changingIcon else { return }
    guard let zhong = InputIconInstaller.verifiedCurrent(at: rimeConfig.imeAppURL) else {
      inputIcon = nil
      iconNeedsRestart = false
      return
    }
    let choice = InputIconChoice.load(installedZhong: zhong)
    inputIcon = choice
    iconNeedsRestart = choice.needsRestart()
    #endif
  }

  @discardableResult
  func setInputIcon(_ next: InputIconChoice) async -> Bool {
    guard let old = inputIcon, !changingIcon, !applyingConfiguration else { return false }
    guard old != next else { return true }
    guard flushAppearance() else { return false }
    let updates = WanxiangUpdateManager.shared
    changingIcon = true
    defer {
      changingIcon = false
      refreshInputIcon()
    }
    guard !isBusyForRestart, !updates.isBusy, await updates.mayRestartNow(), !updates.isBusy, !isBusyForRestart else {
      storageError = L("请在输入或更新结束后再更换图标。", "Finish typing or updating before changing the icon.")
      return false
    }
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    let ime = rimeConfig.imeAppURL
    do {
      try await updates.withInputMethodReload {
        try await InputIconInstaller.replace(at: ime, zhong: next.usesZhong) {
          await updates.idleDuringReload()
        }
      }
    } catch {
      diagnostics?.capture(.iconFailed)
      storageError = error.localizedDescription
      return false
    }
    diagnostics?.record(.iconChanged)
    iconNeedsRestart = next.save(replacing: old)
    inputIcon = next
    return true
  }

  func refreshSystemStatus() {
    #if !MOMONGA_TESTS
    micAuthStatus = AudioRecorder.authorizationStatus()
    #endif
    guard !applyingConfiguration, flushAppearance() else { return }
    let wasClean = !isRimeDraftDirty
    let fresh = rimeConfig.loadSnapshot()
    rimeSnapshot = fresh
    if wasClean { rimeDraft = fresh }
    else { rimeDraft.appearance = fresh.appearance }
    rimeSupportsWordGuard = rimeConfig.supportsWordGuard
  }

  func revertRimeDraft() {
    flushAppearance()
    rimeDraft = rimeSnapshot
  }

  func deployRimeDraft() async -> Bool {
    guard !applyingConfiguration, flushAppearance() else { return false }
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    let submitted = rimeDraft
    guard await rimeConfig.saveAndReload(submitted) else {
      diagnostics?.capture(.deploymentFailed)
      return false
    }
    let fresh = rimeConfig.loadSnapshot()
    rimeSnapshot = fresh
    if rimeDraft == submitted { rimeDraft = fresh }
    return true
  }

  @discardableResult
  func resetAppearanceToDefaults() async -> Bool {
    guard !applyingConfiguration else { return false }
    rimeDraft.appearance = CandidateAppearance()
    return flushAppearance()
  }

  @discardableResult
  func resetInputMethodToDefaults() async -> Bool {
    guard !applyingConfiguration, flushAppearance() else { return false }
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    guard await rimeConfig.saveAndReload(RimeSettingsSnapshot()) else { return false }
    rimeSnapshot = rimeConfig.loadSnapshot()
    var fresh = rimeSnapshot
    fresh.appearance = rimeDraft.appearance
    rimeDraft = fresh
    return true
  }

  @discardableResult
  func resetAllSettingsToDefaults() async -> Bool {
    guard !applyingConfiguration, !changingIcon, flushAppearance() else { return false }
    refreshInputIcon()
    if inputIcon == .zhong, !(await setInputIcon(.momonga)) { return false }
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    cancelActiveSession()
    await termWriter?.value
    var fresh = AppSettings()
    fresh.hasCompletedOnboarding = settings.hasCompletedOnboarding
    fresh.personalTerms = settings.personalTerms
    fresh.momongaReleaseRepo = settings.momongaReleaseRepo
    fresh.persistHistoryToDisk = settings.persistHistoryToDisk
    guard await rimeConfig.saveAndReload(RimeSettingsSnapshot(), replacing: fresh, resetting: .all) else { return false }
    diagnostics?.setEnabled(false)
    updateSettings { $0 = fresh }
    rimeSnapshot = rimeConfig.loadSnapshot()
    rimeDraft = rimeSnapshot
    return true
  }

  func importConfiguration(_ preview: RimeConfigManager.BackupPreview) async -> Result<Int, Error> {
    guard !applyingConfiguration else { return .failure(CocoaError(.userCancelled)) }
    guard flushAppearance() else { return .failure(CocoaError(.fileWriteUnknown)) }
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    cancelActiveSession()
    await termWriter?.value
    switch await rimeConfig.restoreBackup(preview) {
    case .failure(let error): return .failure(error)
    case .success(let result):
      if result.restoredAppSettings { reloadSettingsFromDisk() }
      else {
        rimeSnapshot = rimeConfig.loadSnapshot()
        rimeDraft = rimeSnapshot
      }
      return .success(result.filesRestored)
    }
  }

  func reloadSettingsFromDisk() {
    let loaded = SettingsStore.shared.loadSettings()
    if let error = SettingsStore.shared.settingsLoadError {
      storageError = error
      return
    }
    L10n.shared.apply(preference: loaded.appLanguage)
    let previousHistory = settings.persistHistoryToDisk
    cancelActiveSession()
    settings = loaded
    if !loaded.dictationEnabled {
      QwenMLXWorkerManager.shared.unloadNow()
    }
    if !loaded.persistHistoryToDisk {
      volatileHistory.formUnion(history.map(\.id))
      clearHistoryFile()
    } else if !previousHistory {
      volatileHistory.formUnion(history.map(\.id))
    }
    let fresh = rimeConfig.loadSnapshot()
    rimeSnapshot = fresh
    rimeDraft = fresh
    registerConfiguredHotKey()
  }

  /// Also guards actions already queued by a menu or a completed model download.
  static func canApplySettings(_ next: AppSettings, replacing current: AppSettings, busy: Bool) -> Bool {
    guard busy && next.dictationEnabled else { return true }
    return next.asrProvider == current.asrProvider && next.qwenModelID == current.qwenModelID &&
      next.appleSpeechLocale == current.appleSpeechLocale && next.audioInputPreference == current.audioInputPreference &&
      next.preferredMicUID == current.preferredMicUID
  }

  func updateSettings(_ mutate: (inout AppSettings) -> Void) {
    let oldEnabled = settings.dictationEnabled
    let oldHotKeys = settings.hotKeys
    let oldPersist = settings.persistHistoryToDisk
    let oldLang = settings.appLanguage
    let oldTerms = settings.personalTerms
    let oldProvider = settings.asrProvider
    let oldQwenModel = settings.qwenModelID
    let wasLocalASR = settings.usesLocalRecognition
    var next = settings
    mutate(&next)
    // Switching from cloud to on-device ASR automatically turns off cloud polish so transcripts never leak silently.
    if !wasLocalASR && next.usesLocalRecognition && next.polishMode != .raw && !next.isLocalPolish {
      next.saveCurrentPolishModeProfile()
      next.polishMode = .raw
    }
    next.normalizeProviders()
    guard Self.canApplySettings(next, replacing: settings, busy: isRecording || isProcessing) else { return }
    if oldEnabled && !next.dictationEnabled { cancelActiveSession() }
    next.saveCurrentPolishModeProfile()
    guard SettingsStore.shared.saveSettings(next) else {
      storageError = L("无法保存设置，请检查文件权限", "Could not save settings. Check file permissions.")
      return
    }
    settings = next
    if settings.appLanguage != oldLang {
      L10n.shared.apply(preference: settings.appLanguage)
    }
    if settings.personalTerms != oldTerms {
      enqueueTerms(settings.personalTerms)
    }
    if oldProvider == .qwenMLX && (settings.asrProvider != .qwenMLX || settings.qwenModelID != oldQwenModel) {
      QwenMLXWorkerManager.shared.unloadNow()
    }

    if settings.dictationEnabled != oldEnabled {
      if !settings.dictationEnabled {
        hotKeyManager.unregisterMain()
        hotKeyConflicts = []
        QwenMLXWorkerManager.shared.unloadNow()
      } else {
        registerConfiguredHotKey()
      }
    } else if settings.hotKeys != oldHotKeys {
      registerConfiguredHotKey()
    }
    if settings.persistHistoryToDisk != oldPersist {
      volatileHistory.formUnion(history.map(\.id))
      if !settings.persistHistoryToDisk {
        settingsAtStart?.persistHistoryToDisk = false
        clearHistoryFile()
      }
    }
  }

  @discardableResult
  func setHotKeys(_ keys: [HotKeySpec]) -> Bool {
    guard !isRecordingSessionActive, !keys.isEmpty, keys.allSatisfy(\.isRecordable),
          Set(keys).count == keys.count else { return false }
    updateSettings { $0.hotKeys = keys }
    return settings.hotKeys == keys
  }

  func suspendHotKeyForRecording() {
    capturingShortcut = true
    hotKeyManager.unregisterMain()
    hotKeyManager.unregisterEscape()
  }

  func resumeHotKeyAfterRecording() {
    guard capturingShortcut else { return }
    capturingShortcut = false
    registerConfiguredHotKey()
  }

  func registerConfiguredHotKey() {
    guard settings.dictationEnabled else {
      hotKeyManager.unregisterMain()
      hotKeyConflicts = []
      return
    }
    guard !capturingShortcut else { return }
    hotKeyConflicts = Set(hotKeyManager.registerMain(settings.hotKeys).keys)
  }

  func requestMicrophonePermission() async {
    _ = await AudioRecorder.requestPermission()
    micAuthStatus = AudioRecorder.authorizationStatus()
  }

  func deleteRecord(_ record: DictationRecord) {
    history.removeAll { $0.id == record.id }
    if settings.persistHistoryToDisk {
      persistHistory()
    }
  }

  func clearHistory() {
    history.removeAll()
    volatileHistory.removeAll()
    clearHistoryFile()
  }

  func copyText(_ text: String) {
    #if MOMONGA_TESTS
    let pb = testPasteboard
    #else
    let pb = NSPasteboard.general
    #endif
    pb.clearContents()
    pb.setString(text, forType: .string)
  }

  @discardableResult
  func addPersonalTerm(_ rawTerm: String, syncToRime: Bool = true) -> Bool {
    let clean = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return false }
    if settings.dictationTerms().contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
      return false
    }
    // `updateSettings` automatically syncs personalTerms to Rime's personal.dict.yaml
    updateSettings { $0.personalTerms.append(clean) }
    return true
  }

  func clearPolishError(for recordID: UUID) {
    guard let idx = history.firstIndex(where: { $0.id == recordID }) else { return }
    history[idx].polishError = nil
    if settings.persistHistoryToDisk {
      persistHistory()
    }
  }

  func restoreOriginalText(for recordID: UUID) {
    guard let idx = history.firstIndex(where: { $0.id == recordID }) else { return }
    history[idx].finalText = history[idx].rawText
    history[idx].polishMode = .raw
    history[idx].polishError = nil
    if settings.persistHistoryToDisk {
      persistHistory()
    }
  }

  func repolishRecord(_ recordID: UUID, mode: PolishMode) async -> String? {
    SecretFieldFlusher.flushAll()
    guard settings.dictationEnabled else { return nil }
    guard let idx = history.firstIndex(where: { $0.id == recordID }) else { return nil }
    let record = history[idx]
    var effectiveSettings = settings
    effectiveSettings.switchPolishMode(to: mode)
    let res = await AIPolishService.polish(
      rawText: record.rawText,
      settings: effectiveSettings,
      modeOverride: mode,
      frontAppBundleID: record.appBundleID,
      oauthGeneration: OpenAIOAuthManager.generation(for: effectiveSettings)
    )
    guard !Task.isCancelled else { return nil }
    if let freshIdx = history.firstIndex(where: { $0.id == recordID }) {
      if let err = res.error {
        history[freshIdx].polishError = err
      } else {
        history[freshIdx].finalText = res.text
        history[freshIdx].polishMode = mode
        history[freshIdx].polishError = nil
      }
      if let llmUsage = res.usage {
        let existingASR = history[freshIdx].usage?.asr
        let fxRate = history[freshIdx].usage?.fxRateUSDToCNY ?? effectiveSettings.usdToCnyRate
        history[freshIdx].usage = UsageMetrics(
          asr: existingASR,
          llm: llmUsage,
          fxRateUSDToCNY: fxRate
        )
        UsageLedgerStore.shared.recordLLMOnly(llmUsage, fxRate: effectiveSettings.usdToCnyRate)
      }
      if settings.persistHistoryToDisk {
        persistHistory()
      }
    }
    return res.error
  }

  func triggerQuickInsertTest() {
    guard !applyingConfiguration, !isRecordingSessionActive, !isProcessing,
          retryCommitTask == nil, quickInsertTestTask == nil else { return }
    if isFallbackVisible { dismissFallbackAndHideHUD() }
    quickInsertTestTask = Task { [weak self] in
      defer { self?.quickInsertTestTask = nil }
      guard let self else { return }
      let prep = await self.imkBridge.prepare(switchNow: true)
      guard !Task.isCancelled, !self.isRecordingSessionActive else {
        self.imkBridge.restore(prep)
        return
      }
      let testText = L("这是一次小飞鼠语音输入测试。", "This is a Momonga voice input test.")
      if !prep.ok {
        self.hud.showFallback(
          text: L("无法定位输入光标，请先点击任意输入框后再测试。", "No text cursor found. Click any text field and try again."),
          title: Self.friendlyFailureTitle(for: prep.reason),
          isError: true,
          placement: self.settings.hudScreenPlacement,
          autoDismissSeconds: 3.5
        )
        return
      }
      let res = await self.imkBridge.commit(text: testText, prep: prep)
      guard !Task.isCancelled, !self.isRecordingSessionActive else { return }
      if res.ok {
        self.dismissFallbackAndHideHUD()
      } else {
        self.hud.showFallback(
          text: res.reason == "insert_unconfirmed" ? testText :
            L("测试文本未能自动填入，请确认当前光标位于可编辑输入框中。", "Could not insert the test text. Make sure the cursor is inside an editable field."),
          title: Self.friendlyFailureTitle(for: res.reason),
          isError: true,
          placement: self.settings.hudScreenPlacement,
          autoDismissSeconds: 3.5
        )
      }
    }
  }

  /// Give ordinary activation 120 ms to succeed before asking Workspace to open the app.
  static func activateRetryTarget(
    activate: () -> Void, frontmost: () -> Bool, valid: () -> Bool, reopen: @MainActor () async -> Void,
    now: () -> TimeInterval, wait: @MainActor (Int) async -> Void
  ) async {
    guard !Task.isCancelled, valid() else { return }
    let start = now()
    activate()
    var reopened = false
    while !Task.isCancelled && valid() {
      if frontmost() {
        await wait(30)
        return
      }
      let elapsed = now() - start
      if elapsed >= 0.45 { return }
      if !reopened && elapsed >= 0.12 {
        reopened = true
        await reopen()
      } else {
        await wait(25)
      }
    }
  }

  func retryCommitFallback() {
    guard isFallbackVisible, let ctx = lastFallbackContext else { return }
    let bundleID = ctx.prep.frontApp
    let expectedPID = ctx.prep.pid
    let text = ctx.text
    let recordID = ctx.recordID
    let alreadyCopied = ctx.alreadyCopied

    isFallbackVisible = false
    activeFallbackID = nil
    hotKeyManager.unregisterEscape()
    hud.showPolishing(label: L("重新填入…", "Retrying…"), placement: settings.hudScreenPlacement)
    retryCommitTask?.cancel()
    retryCommitGeneration &+= 1
    let gen = retryCommitGeneration
    retryCommitTask = Task { [weak self] in
      defer {
        if let self, self.retryCommitGeneration == gen {
          self.retryCommitTask = nil
          self.inFlightPrep = nil
        }
      }
      guard let self else { return }

      let alreadyFrontmost = expectedPID > 0
        && NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID
      if !alreadyFrontmost, !bundleID.isEmpty, expectedPID > 0,
         let app = NSRunningApplication(processIdentifier: expectedPID),
         !app.isTerminated, app.bundleIdentifier == bundleID {
        await Self.activateRetryTarget(
          activate: { NSApp.yieldActivation(to: app); _ = app.activate() },
          frontmost: { NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID },
          valid: { self.retryCommitGeneration == gen && !self.isRecordingSessionActive },
          reopen: {
            guard let appURL = app.bundleURL else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
          },
          now: { ProcessInfo.processInfo.systemUptime },
          wait: { try? await Task.sleep(for: .milliseconds($0)) })
      }

      guard !Task.isCancelled, self.retryCommitGeneration == gen, !self.isRecordingSessionActive else { return }
      let prep = await self.prepareWithColdBoot(switchNow: false, expectedPID: expectedPID) {
        self.retryCommitGeneration == gen && !self.isRecordingSessionActive
      }
      guard !Task.isCancelled, self.retryCommitGeneration == gen, !self.isRecordingSessionActive else {
        self.imkBridge.restore(prep)
        return
      }
      self.inFlightPrep = prep
      let res: IMKCommitResult
      if prep.ok && !bundleID.isEmpty && prep.frontApp == bundleID && prep.pid == expectedPID {
        res = await self.imkBridge.commit(text: text, prep: prep)
      } else {
        self.imkBridge.restore(prep)
        res = IMKCommitResult(
          ok: false,
          reason: prep.ok ? "focus_changed" : prep.reason,
          reasonDetail: prep.ok ? "retry_target_mismatch" : prep.reasonDetail,
          clientBundleID: "",
          activationMs: 0
        )
      }
      guard !Task.isCancelled, self.retryCommitGeneration == gen, !self.isRecordingSessionActive else {
        if !res.ok { self.imkBridge.restore(prep) }
        return
      }
      if res.ok {
        if let idx = self.history.firstIndex(where: { $0.id == recordID }) {
          let old = self.history[idx]
          self.history[idx] = DictationRecord(
            id: old.id,
            timestamp: old.timestamp,
            rawText: old.rawText,
            finalText: old.finalText,
            appName: old.appName,
            appBundleID: old.appBundleID,
            delivered: true,
            failReason: nil,
            polishError: old.polishError,
            providerName: old.providerName,
            polishMode: old.polishMode,
            durationMs: old.durationMs,
            audioDurationMs: old.audioDurationMs,
            usage: old.usage
          )
          if self.settings.persistHistoryToDisk {
            self.persistHistory()
          }
        }
        self.dismissFallbackAndHideHUD()
      } else {
        self.isFallbackVisible = true
        let canRetry = Self.canRetryInsert(reason: res.reason, bundleID: bundleID, pid: expectedPID)
        if !canRetry { self.lastFallbackContext = nil }
        let baseTitle = Self.friendlyFailureTitle(for: res.reason)
        let title = alreadyCopied ? L("\(baseTitle) · 已拷贝", "\(baseTitle) · Copied") : baseTitle
        self.activeFallbackID = self.hud.showFallback(
          text: text,
          title: title,
          isError: false,
          canRetryInsert: canRetry,
          alreadyCopied: alreadyCopied,
          placement: self.settings.hudScreenPlacement
        )
      }
    }
  }

  // MARK: - HotKey Trigger State Machine

  private func setupCallbacks() {
    hotKeyManager.onMainPressed = { [weak self] key, eventTime in
      self?.handleHotKeyPressed(key, eventTime: eventTime)
    }
    hotKeyManager.onMainReleased = { [weak self] key, eventTime in
      self?.handleHotKeyReleased(key, eventTime: eventTime, cancelled: false)
    }
    hotKeyManager.onMainCancelled = { [weak self] key, eventTime in
      self?.handleHotKeyReleased(key, eventTime: eventTime, cancelled: true)
    }
    hotKeyManager.onEscapePressed = { [weak self] in
      self?.handleEscapePressed()
    }

    hud.viewModel.onCopyFallback = { [weak self] copiedText, fallbackID in
      guard let self = self else { return }
      self.copyText(copiedText)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        guard let self, self.activeFallbackID == fallbackID else { return }
        self.dismissFallbackAndHideHUD(matching: fallbackID)
      }
    }
    hud.viewModel.onRetryFallback = { [weak self] in
      self?.retryCommitFallback()
    }
    hud.viewModel.onOpenHistory = { [weak self] in
      self?.dismissFallbackAndHideHUD()
      self?.onRequestOpenHistory?()
    }
    hud.viewModel.onDismissFallback = { [weak self] fallbackID in
      self?.dismissFallbackAndHideHUD(matching: fallbackID)
    }

    audioRecorder.onLevel = { [weak self] level in
      guard let self, self.isRecording, !self.abortIfSecure() else { return }
      self.hud.updateAudioLevel(level)
      if level > 0.08 {
        self.lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime
        self.hasDetectedVoiceActivity = true
      }
    }
    let gate = audioGate
    audioRecorder.onPCMChunk = { chunk in
      gate.ingestChunk(chunk)
    }
    audioRecorder.onDeviceError = { [weak self] message in
      DispatchQueue.main.async {
        guard let self = self, self.isRecordingSessionActive else { return }
        self.diagnostics?.capture(.audioFailed, target: self.sessionTargetBundle)
        self.abortWithError(message)
      }
    }
  }

  private func observeSleep() {
    let center = NSWorkspace.shared.notificationCenter
    let cancelNames: [NSNotification.Name] = [
      NSWorkspace.willSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.screensDidSleepNotification,
    ]
    for name in cancelNames {
      let obs = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.cancelActiveSession()
          self?.hotKeyManager.resetTransientState()
        }
      }
      workspaceObservers.append(obs)
    }
    let wakeObs = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.hotKeyManager.resetTransientState()
      }
    }
    workspaceObservers.append(wakeObs)
    let activateObs = center.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      MainActor.assumeIsolated {
        guard let self, self.isRecordingSessionActive || self.isProcessing, self.sessionTargetPID > 0,
              let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        self.applicationActivated(app.processIdentifier, active: app.isActive)
      }
    }
    workspaceObservers.append(activateObs)
    let lockObs = distributedCenter.addObserver(
      forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.cancelActiveSession()
        self?.hotKeyManager.resetTransientState()
      }
    }
    distributedObservers.append(lockObs)
  }

  private func applicationActivated(_ pid: pid_t, active: @autoclosure () -> Bool) {
    guard pid != sessionTargetPID else { return }
    // Ignore a queued activation from before the shortcut was pressed.
    if !active(), NSWorkspace.shared.frontmostApplication?.processIdentifier == sessionTargetPID,
       Date().timeIntervalSince(sessionStartTime) < 0.12 { return }
    if !sessionWorkspaceSwitched { diagnostics?.record(.appChanged) }
    sessionWorkspaceSwitched = true
    if isRecordingSessionActive, inlineMarkedActive, !abortIfSecure() {
      showOverlayPreview(.unavailable)
    }
  }

  private func handleEscapePressed() {
    if isRecordingSessionActive || isProcessing || retryCommitTask != nil {
      if settings.soundFeedbackEnabled { AudioFeedback.playCancel() }
      cancelActiveSession()
    }
  }

  private func handleHotKeyPressed(_ key: HotKeySpec, eventTime: TimeInterval) {
    guard !applyingConfiguration, !capturingShortcut, settings.dictationEnabled,
          !isProcessing, retryCommitTask == nil else { return }
    if isFallbackVisible { dismissFallbackAndHideHUD() }
    let action = shortcutSession.press(key, mode: settings.effectiveTrigger(for: key),
                                       now: eventTime)
    performShortcutAction(action, key: key)
  }

  private func handleHotKeyReleased(_ key: HotKeySpec, eventTime: TimeInterval, cancelled: Bool) {
    let action = shortcutSession.release(key, now: eventTime,
                                         hasText: !latestPartialText.isEmpty, cancelled: cancelled)
    performShortcutAction(action, key: key)
  }

  private func performShortcutAction(_ action: DictationShortcutSession.Action, key: HotKeySpec) {
    switch action {
    case .ignore: break
    case .start: startRecordingSession(handsFreeLocked: shortcutSession.handsFree, triggeredByFn: key.isStandaloneFn)
    case .lock: hud.updateRecording(isHandsFreeLocked: true)
    case .finish: stopAndCommitSession()
    case .cancel: cancelActiveSession()
    }
  }

  private func startRecordingSession(handsFreeLocked: Bool, triggeredByFn: Bool) {
    SecretFieldFlusher.flushAll()
    retryCommitTask?.cancel()
    retryCommitTask = nil
    retryCommitGeneration &+= 1
    quickInsertTestTask?.cancel()
    quickInsertTestTask = nil

    // Reject Secure Event Input synchronously before sound, volume ducking, mic capture, or ASR.
    guard audioGate.beginSession() else {
      shortcutSession = .idle
      hud.showFallback(
        text: L("当前位于密码框等受保护区域，无法自动填入。", "Cannot insert into a password or secure input field."),
        title: L("安全输入保护", "Secure Input Active"),
        isError: true,
        placement: settings.hudScreenPlacement,
        autoDismissSeconds: 3.5
      )
      return
    }

    let frontAppAtStart = NSWorkspace.shared.frontmostApplication
    let originalPID = frontAppAtStart?.processIdentifier ?? 0
    let originalBundle = frontAppAtStart?.bundleIdentifier ?? ""
    sessionTargetPID = originalPID
    sessionTargetBundle = originalBundle
    diagnostics?.record(.voiceStart, target: originalBundle)
    diagnostics?.record(settings.usesLocalRecognition ? .localSpeech : .cloudSpeech)
    sessionWorkspaceSwitched = false
    sessionTriggeredByFn = triggeredByFn
    recordingID = UUID()
    let id = recordingID
    settingsAtStart = settings
    oauthGenerationAtStart = OpenAIOAuthManager.generation(for: settings)
    sessionAborted = false
    hasDetectedVoiceActivity = false
    isRecording = true
    resetPreview()
    sessionStartTime = Date()
    lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime
    hotKeyManager.registerTemporaryEscape()

    if settings.soundFeedbackEnabled { AudioFeedback.playStart() }
    if settings.duckVolumeWhileRecording { volumeDucker.duck() }

    hud.showRecording(
      partialText: "",
      isHandsFreeLocked: handsFreeLocked,
      startedAt: sessionStartTime,
      placement: settings.hudScreenPlacement
    )

    // Start microphone capture immediately when already authorized to avoid clipping initial speech.
    var recorderStarted = false
    if AudioRecorder.authorizationStatus() == .authorized {
      do {
        try audioRecorder.start(preference: settings.audioInputPreference, preferredUID: settings.preferredMicUID)
        recorderStarted = true
      } catch {
        diagnostics?.capture(.audioFailed, target: originalBundle)
        abortWithError(error.localizedDescription)
        return
      }
    }

    startSafetyTimers()

    let currentSettings = settings
    activeStartTask?.cancel()
    activeStartTask = Task<StartSessionOutcome, Never> { [weak self] in
      guard let self, self.recordingID == id, !Task.isCancelled, !self.sessionAborted, !self.abortIfSecure() else {
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
      }

      // 1. Ensure microphone permission if not yet determined
      if !recorderStarted {
        let granted = await AudioRecorder.requestPermission()
        self.micAuthStatus = AudioRecorder.authorizationStatus()
        guard self.isRecordingSessionActive, self.recordingID == id, !Task.isCancelled, !self.sessionAborted,
              !self.abortIfSecure() else {
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
        }
        guard granted else {
          self.diagnostics?.capture(.audioFailed, target: originalBundle)
          self.abortWithError(
            L("请在“系统设置”›“隐私与安全性”›“麦克风”中允许小飞鼠访问。", "Allow Momonga to access the microphone in System Settings › Privacy & Security › Microphone."),
            title: L("需要麦克风权限", "Microphone Access Required")
          )
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
        }
        do {
          try self.audioRecorder.start(preference: currentSettings.audioInputPreference, preferredUID: currentSettings.preferredMicUID)
        } catch {
          self.diagnostics?.capture(.audioFailed, target: originalBundle)
          self.abortWithError(error.localizedDescription)
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
        }
      }

      // 2. Run IMK prepare AND ASR connection concurrently for lowest possible latency
      let wantsInlineLive = currentSettings.inlineLivePreview && currentSettings.asrProvider.isStreaming
      let switchNow = wantsInlineLive || (currentSettings.switchTiming == .switchFirst)
      let asr = self.makeASRSession(for: currentSettings)
      let partialCounter = OSAllocatedUnfairLock(initialState: UInt64(0))
      asr.onPartialText = { [weak weakSelf = self] partial in
        let seq = partialCounter.withLock { value -> UInt64 in
          value &+= 1
          return value
        }
        Task { @MainActor in
          weakSelf?.receivePartial(partial, sequence: seq, recording: id, inline: wantsInlineLive)
        }
      }
      asr.onError = { [weak weakSelf = self] error in
        Task { @MainActor in
          guard let owner = weakSelf, owner.recordingID == id, owner.isRecordingSessionActive else { return }
          if owner.latestPartialText.isEmpty {
            owner.diagnostics?.capture(.recognitionFailed, target: owner.sessionTargetBundle)
            owner.abortWithError(error.localizedDescription, title: L("语音识别失败", "Recognition Failed"))
          } else {
            owner.stopAndCommitSession()
          }
        }
      }
      if self.isRecordingSessionActive {
        self.activeASR = asr
      }
      self.audioGate.setASR(asr)

      // Connect while IMK prepares. Keep the first syllables local until the secure-input
      // check returns, including when the user has already released the shortcut.
      async let connectionError: Error? = {
        do {
          try await asr.start()
          return nil
        } catch {
          return error
        }
      }()
      let prep = await self.prepareWithColdBoot(switchNow: switchNow, expectedPID: originalPID) {
        self.recordingID == id && !self.sessionAborted && !self.sessionWorkspaceSwitched
      }
      guard self.recordingID == id, !Task.isCancelled, !self.sessionAborted,
            !self.abortIfSecure(reason: prep.reason) else {
        asr.cancel()
        if prep.ok { self.imkBridge.restore(prep) }
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: CancellationError())
      }
      if self.isRecordingSessionActive {
        self.preparedContext = prep
      } else {
        self.inFlightPrep = prep
      }
      let error = await connectionError
      guard self.recordingID == id, !Task.isCancelled, !self.sessionAborted,
            !self.abortIfSecure() else {
        asr.cancel()
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: CancellationError())
      }
      if self.isRecordingSessionActive {
        if let error {
          self.diagnostics?.capture(.recognitionFailed, target: originalBundle)
          self.abortWithError(error.localizedDescription)
        } else if !self.audioGate.markReadyAndFlush(), !self.abortIfSecure() {
          self.abortWithError(L("连接响应超时，录音未完整接收，请重试。", "Connection timed out and the recording was incomplete. Please try again."))
        }
      }
      return StartSessionOutcome(prep: prep, asr: asr, asrStartError: error)
    }
  }

  private func resetPreview() {
    latestPartialText = ""
    latestPartialSeq = 0
    lastInlineMarkedText = ""
    inlineMarkedActive = false
    inlinePreview = .atCursor
  }

  private func observePreviewLoss() {
    let observer = distributedCenter.addObserver(forName: IMKRequest.previewLost, object: nil, queue: .main) { [weak self] note in
      guard let token = note.object as? String else { return }
      MainActor.assumeIsolated {
        guard let self, self.isRecordingSessionActive || self.isProcessing,
              self.imkBridge.consumePreviewLoss(token),
              !self.abortIfSecure(), self.inlinePreview != .unavailable else { return }
        self.diagnostics?.record(.focusLost)
        self.showOverlayPreview(.deferred)
      }
    }
    distributedObservers.append(observer)
  }

  private func showOverlayPreview(_ status: InlinePreview) {
    if inlinePreview != status {
      diagnostics?.record(.overlayShown)
      if status == .unavailable, !sessionWorkspaceSwitched {
        diagnostics?.capture(.previewFailed, target: sessionTargetBundle)
      }
    }
    inlinePreview = status
    lastInlineMarkedText = ""
    hud.updateRecording(partialText: latestPartialText)
  }

  private func receivePartial(_ text: String, sequence: UInt64, recording id: UUID, inline: Bool) {
    guard recordingID == id, isRecordingSessionActive, sequence > latestPartialSeq, !abortIfSecure() else { return }
    if latestPartialSeq == 0 && !text.isEmpty { diagnostics?.record(.voicePartial) }
    latestPartialSeq = sequence
    latestPartialText = text
    guard inline, !sessionWorkspaceSwitched, inlinePreview != .unavailable,
          let prep = preparedContext, prep.ok, !prep.deferred else {
      hud.updateRecording(partialText: text)
      return
    }
    // Keep the overlay current until the editor confirms a replacement mark.
    if inlinePreview == .deferred { hud.updateRecording(partialText: text) }
    guard !text.isEmpty, text != lastInlineMarkedText else { return }
    lastInlineMarkedText = text
    inlineMarkedActive = true
    let queued = imkBridge.updateMarkedText(text, prep: prep) { [weak self] reply in
      guard let self, self.recordingID == id, self.isRecordingSessionActive || self.isProcessing else { return }
      if reply.ok && reply.reason.isEmpty {
        guard self.inlinePreview == .deferred, self.latestPartialText == text else { return }
        self.diagnostics?.record(.inlineRestored)
        self.inlinePreview = .atCursor
        self.hud.updateRecording(partialText: "")
      } else if !self.abortIfSecure(reason: reply.reason), self.inlinePreview != .unavailable {
        self.showOverlayPreview(reply.ok ? .deferred : .unavailable)
      }
    }
    if !queued { showOverlayPreview(.unavailable) }
  }

  private func abortIfSecure(reason: String? = nil) -> Bool {
    guard audioGate.blockIfSecure(reason: reason) else { return false }
    latestPartialText = ""
    fallbackText = ""
    abortWithError(
      L("当前位于密码框等受保护区域，已停止听写。", "Dictation stopped because secure input is active."),
      title: L("安全输入保护", "Secure Input Active"), autoDismissSeconds: 3.5)
    return true
  }

  /// Escape belongs only to the recording, never to processing or a detached startup task.
  static func beginProcessing(_ session: inout DictationShortcutSession, hotKeys: HotKeyManager) -> Bool {
    guard session != .idle else { return false }
    session = .idle
    hotKeys.unregisterEscape()
    return true
  }

  private func stopAndCommitSession() {
    guard Self.beginProcessing(&shortcutSession, hotKeys: hotKeyManager) else { return }
    diagnostics?.record(.voiceStop)
    diagnostics?.record(.processing)
    isRecording = false
    isProcessing = true
    stopSafetyTimers()

    // Detach activeStartTask WITHOUT cancelling it so fast key releases let `prepare()` and `asr.start()`
    // finish cleanly before `asr.finish(...)` runs.
    let pendingStartTask = activeStartTask
    activeStartTask = nil
    volumeDucker.restore()
    if settings.soundFeedbackEnabled { AudioFeedback.playStop() }

    // Synchronously flush recorder first (ensures all onPCMChunk calls have entered audioGate before draining).
    let stopRes = audioRecorder.stopAndFlushRemaining()
    let drained = audioGate.stopAndDrainPreBuffer()
    if abortIfSecure() {
      pendingStartTask?.cancel()
      return
    }
    diagnostics?.finishVoice(duration: stopRes.audioDurationMs, pauses: stopRes.pauseCount,
                             pauseMs: stopRes.pauseDurationMs)
    if drained.overflow {
      diagnostics?.capture(.audioFailed, target: sessionTargetBundle)
      pendingStartTask?.cancel()
      abortWithError(L("连接响应超时，录音未完整接收，请重试。", "Connection timed out and the recording was incomplete. Please try again."))
      return
    }

    let initialASR = activeASR
    activeASR = nil
    let prepSnapshot = preparedContext
    preparedContext = nil
    let hadInlineMarked = inlineMarkedActive
    let previousInlineText = lastInlineMarkedText
    inlineMarkedActive = false
    lastInlineMarkedText = ""

    let currentSettings = settingsAtStart ?? settings
    let oauthGeneration = oauthGenerationAtStart
    let providerDisplay = currentSettings.activeASRDisplayName
    let startedAt = sessionStartTime
    let initialPartial = latestPartialText
    let targetPID = sessionTargetPID
    let targetBundle = sessionTargetBundle
    let triggeredByFn = sessionTriggeredByFn

    // No-audio safeguard: if > 1.2s of pure silence with no text, notify user instead of silent vanish
    if stopRes.audioDurationMs > 1200 && stopRes.peakRMS < 0.02 && stopRes.activeVoiceFrames == 0 && initialPartial.isEmpty {
      sessionAborted = true
      pendingStartTask?.cancel()
      initialASR?.cancel()
      isProcessing = false
      hotKeyManager.unregisterEscape()
      if let p = prepSnapshot {
        imkBridge.restore(p)
      }
      hud.showFallback(
        text: L("请检查麦克风是否已静音，或确认已选择正确的输入设备。", "Check that your microphone is not muted and the right input device is selected."),
        title: L("未检测到声音", "No Audio Detected"),
        isError: true,
        placement: currentSettings.hudScreenPlacement,
        autoDismissSeconds: 3.0
      )
      return
    }

    // Transition HUD to processing state immediately on release (including raw mode and local MLX cold start).
    let thinkingLabel: String? = (currentSettings.asrProvider == .qwenMLX && !QwenLocalModelManager.shared.workerLoaded)
      ? L("正在加载本地模型…", "Loading local model…")
      : nil
    hud.showPolishing(label: thinkingLabel, placement: currentSettings.hudScreenPlacement)

    processingGeneration &+= 1
    let gen = processingGeneration
    inFlightProcessingASR = initialASR
    inFlightPrep = prepSnapshot

    activeProcessingTask?.cancel()
    activeProcessingTask = Task { [weak self] in
      guard let self = self else { return }
      defer {
        if self.processingGeneration == gen {
          self.isProcessing = false
          self.activeProcessingTask = nil
          self.inFlightProcessingASR = nil
          self.inFlightPrep = nil
          if !self.isRecordingSessionActive {
            self.hotKeyManager.unregisterEscape()
          }
        }
      }

      var effectiveASR = initialASR
      var effectivePrep = prepSnapshot
      var startError: Error? = nil

      if let startTask = pendingStartTask {
        let outcome = await withTaskCancellationHandler {
          await startTask.value
        } onCancel: { startTask.cancel() }
        if effectiveASR == nil { effectiveASR = outcome.asr }
        if effectivePrep == nil { effectivePrep = outcome.prep }
        startError = outcome.asrStartError
        if self.processingGeneration == gen {
          self.inFlightProcessingASR = effectiveASR
          self.inFlightPrep = effectivePrep
        }
      }

      guard !Task.isCancelled, self.processingGeneration == gen else {
        effectiveASR?.cancel()
        if let p = effectivePrep {
          self.imkBridge.restore(p)
        }
        return
      }

      guard let prep = effectivePrep else {
        effectiveASR?.cancel()
        self.hud.showFallback(
          text: L("未开始录音，请检查权限并重试。", "Recording did not start. Check permissions and try again."),
          title: L("听写未完成", "Dictation Failed"), isError: true,
          placement: currentSettings.hudScreenPlacement, autoDismissSeconds: 3.5)
        return
      }

      guard !self.abortIfSecure(reason: prep.reason) else { return }

      var rawText = ""
      var asrResult = ASRResult(text: rawText)
      do {
        if let startError { throw startError }
        guard let asr = effectiveASR else { throw CancellationError() }
        var finalAudio = Data()
        if !drained.wasReady {
          for chunk in drained.queued { finalAudio.append(chunk) }
        }
        finalAudio.append(stopRes.remainingPCM)
        asrResult = try await asr.finish(finalChunk: finalAudio)
        rawText = asrResult.text
        if rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !initialPartial.isEmpty {
          throw URLError(.cannotParseResponse)
        }
      } catch is CancellationError {
        effectiveASR?.cancel()
        self.imkBridge.restore(prep)
        if !Task.isCancelled && self.processingGeneration == gen {
          self.hud.hide()
        }
        return
      } catch {
        effectiveASR?.cancel()
        self.imkBridge.restore(prep)
        guard !Task.isCancelled, self.processingGeneration == gen else { return }
        guard !self.abortIfSecure() else { return }
        if !initialPartial.isEmpty {
          self.showFallbackAndSave(raw: initialPartial, final: initialPartial, prep: prep,
            reason: "incomplete", polishError: nil, provider: providerDisplay,
            polishMode: .raw, durationMs: Int(Date().timeIntervalSince(startedAt) * 1000),
            audioDurationMs: stopRes.audioDurationMs, usage: nil)
        } else {
          self.diagnostics?.capture(.recognitionFailed, target: targetBundle)
          self.hud.showFallback(text: error.localizedDescription, title: L("语音识别失败", "Recognition Failed"),
                                isError: true, placement: currentSettings.hudScreenPlacement)
        }
        return
      }

      guard !Task.isCancelled, self.processingGeneration == gen else {
        self.imkBridge.restore(prep)
        return
      }

      guard !self.abortIfSecure() else { return }
      rawText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawText.isEmpty else {
        self.imkBridge.restore(prep)
        self.hud.hide()
        return
      }

      let willCallExternalPolish = currentSettings.polishMode != .raw && currentSettings.llmProvider != .asrBuiltIn
      if hadInlineMarked, self.inlinePreview == .atCursor, !self.sessionWorkspaceSwitched,
         willCallExternalPolish, rawText != previousInlineText {
        self.imkBridge.updateMarkedText(rawText, prep: prep, onlyIfVisible: true) { [weak self] reply in
          guard let self, !reply.ok, self.processingGeneration == gen, self.isProcessing else { return }
          _ = self.abortIfSecure(reason: reply.reason)
        }
      }

      let asrUsage = PricingCatalog.computeASRUsage(
        settings: currentSettings,
        recordedAudioMs: stopRes.audioDurationMs,
        result: asrResult
      )

      // AI Polish (passes frontAppBundleID for context-aware style; graceful fallback on failure)
      let polished = await AIPolishService.polish(
        rawText: rawText,
        settings: currentSettings,
        frontAppBundleID: prep.frontApp,
        fromDictationASR: true,
        oauthGeneration: oauthGeneration
      )
      guard !Task.isCancelled, self.processingGeneration == gen else {
        self.imkBridge.restore(prep)
        return
      }

      guard !self.abortIfSecure() else { return }
      if polished.error != nil { self.diagnostics?.capture(.processingFailed, target: targetBundle) }
      let finalText = polished.text
      let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
      let usage = UsageMetrics(
        asr: asrUsage,
        llm: polished.usage,
        fxRateUSDToCNY: currentSettings.usdToCnyRate
      )
      UsageLedgerStore.shared.record(usage)

      @MainActor func canRetry() -> Bool {
        guard self.processingGeneration == gen, !self.sessionWorkspaceSwitched,
              targetPID > 0, !targetBundle.isEmpty, !self.audioGate.blockIfSecure(),
              let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == targetPID && front.bundleIdentifier == targetBundle
      }

      var effectiveCommitPrep = prep
      if !prep.ok {
        let retry = await self.retryPrepare(.beforeCommit, reason: prep.reason, detail: prep.reasonDetail,
                                           expectedPID: targetPID, valid: canRetry)
        guard !Task.isCancelled, self.processingGeneration == gen else {
          if let retry { self.imkBridge.restore(retry) }
          return
        }
        if let retry {
          effectiveCommitPrep = retry
          if retry.ok { self.inFlightPrep = retry }
        }
      }

      guard !self.abortIfSecure(reason: effectiveCommitPrep.reason) else { return }
      // The user may have left and returned before the IME started observing
      // activations. Only an explicit retry may target that app again.
      let switched = self.sessionWorkspaceSwitched
      guard effectiveCommitPrep.ok, !switched else {
        if effectiveCommitPrep.ok { self.imkBridge.restore(effectiveCommitPrep) }
        self.showFallbackAndSave(
          raw: rawText, final: finalText, prep: effectiveCommitPrep,
          reason: switched ? "focus_changed" : effectiveCommitPrep.reason,
          failDetail: switched ? "workspace_switched" : effectiveCommitPrep.reasonDetail,
          polishError: polished.error, provider: providerDisplay,
          polishMode: currentSettings.polishMode, durationMs: elapsedMs,
          audioDurationMs: stopRes.audioDurationMs, usage: usage,
          triggeredByFn: triggeredByFn
        )
        return
      }

      var commitRes = await self.imkBridge.commit(text: finalText, prep: effectiveCommitPrep)
      guard !Task.isCancelled, self.processingGeneration == gen else { return }

      guard !self.abortIfSecure(reason: commitRes.reason) else { return }

      // Only retry a guaranteed non-insertion once, with an uninterrupted target.
      if !commitRes.ok {
        let retry = await self.retryPrepare(hadInlineMarked ? .afterInlineCommit : .afterCommit,
                                           reason: commitRes.reason, detail: commitRes.reasonDetail,
                                           expectedPID: targetPID, valid: canRetry)
        guard !Task.isCancelled, self.processingGeneration == gen else {
          if let retry { self.imkBridge.restore(retry) }
          return
        }
        if let retry, retry.ok {
          self.inFlightPrep = retry
        }
        guard !self.abortIfSecure(reason: retry?.reason) else { return }
        if let retry, retry.ok {
          effectiveCommitPrep = retry
          commitRes = await self.imkBridge.commit(text: finalText, prep: retry)
          guard !Task.isCancelled, self.processingGeneration == gen else { return }
        }
      }

      guard !self.abortIfSecure(reason: commitRes.reason) else { return }
      if commitRes.ok {
        self.diagnostics?.record(.voiceInserted)
        self.appendHistory(DictationRecord(
          rawText: rawText,
          finalText: finalText,
          appName: effectiveCommitPrep.frontAppName.isEmpty ? effectiveCommitPrep.frontApp : effectiveCommitPrep.frontAppName,
          appBundleID: effectiveCommitPrep.frontApp,
          delivered: true,
          failReason: nil,
          polishError: polished.error,
          providerName: providerDisplay,
          polishMode: currentSettings.polishMode,
          durationMs: elapsedMs,
          audioDurationMs: stopRes.audioDurationMs,
          usage: usage
        ))
        self.dismissFallbackAndHideHUD()
      } else {
        self.showFallbackAndSave(
          raw: rawText, final: finalText, prep: effectiveCommitPrep,
          reason: commitRes.reason, failDetail: commitRes.reasonDetail,
          polishError: polished.error, provider: providerDisplay,
          polishMode: currentSettings.polishMode, durationMs: elapsedMs,
          audioDurationMs: stopRes.audioDurationMs, usage: usage,
          triggeredByFn: triggeredByFn
        )
      }
    }
  }

  func cancelActiveSession() {
    if isRecordingSessionActive || isProcessing { diagnostics?.record(.voiceCancel) }
    sessionAborted = true
    processingGeneration &+= 1
    retryCommitGeneration &+= 1
    shortcutSession = .idle
    isRecording = false
    isProcessing = false
    stopSafetyTimers()
    activeStartTask?.cancel()
    activeStartTask = nil
    activeProcessingTask?.cancel()
    activeProcessingTask = nil
    retryCommitTask?.cancel()
    retryCommitTask = nil
    quickInsertTestTask?.cancel()
    quickInsertTestTask = nil
    audioGate.reset()
    inlineMarkedActive = false
    lastInlineMarkedText = ""
    volumeDucker.restore()
    hotKeyManager.unregisterEscape()
    audioRecorder.stop()
    activeASR?.cancel()
    activeASR = nil
    inFlightProcessingASR?.cancel()
    inFlightProcessingASR = nil
    if let prep = preparedContext ?? inFlightPrep {
      imkBridge.restore(prep)
    }
    preparedContext = nil
    inFlightPrep = nil
    dismissFallbackAndHideHUD()
  }

  private func abortWithError(
    _ message: String,
    title: String = L("听写未完成", "Dictation Failed"),
    autoDismissSeconds: TimeInterval = 4.5
  ) {
    sessionAborted = true
    processingGeneration &+= 1
    retryCommitGeneration &+= 1
    shortcutSession = .idle
    isRecording = false
    isProcessing = false
    stopSafetyTimers()
    activeStartTask?.cancel()
    activeStartTask = nil
    activeProcessingTask?.cancel()
    activeProcessingTask = nil
    retryCommitTask?.cancel()
    retryCommitTask = nil
    quickInsertTestTask?.cancel()
    quickInsertTestTask = nil
    audioGate.reset()
    inlineMarkedActive = false
    lastInlineMarkedText = ""
    volumeDucker.restore()
    hotKeyManager.unregisterEscape()
    audioRecorder.stop()
    activeASR?.cancel()
    activeASR = nil
    inFlightProcessingASR?.cancel()
    inFlightProcessingASR = nil
    if let prep = preparedContext ?? inFlightPrep {
      imkBridge.restore(prep)
    }
    preparedContext = nil
    inFlightPrep = nil
    isFallbackVisible = false
    activeFallbackID = nil
    lastFallbackContext = nil
    hud.showFallback(
      text: message,
      title: title,
      isError: true,
      placement: settings.hudScreenPlacement,
      autoDismissSeconds: autoDismissSeconds
    )
  }

  private static func canRetryInsert(reason: String, bundleID: String, pid: pid_t) -> Bool {
    guard !bundleID.isEmpty,
          reason != "secure_input",
          reason != "incomplete" else { return false }
    guard reason == "focus_changed" || reason == "no_client" || reason == "bridge_timeout" || reason == "non_editable" else {
      return false
    }
    if pid > 0 {
      guard let app = NSRunningApplication(processIdentifier: pid),
            !app.isTerminated,
            app.bundleIdentifier == bundleID else { return false }
    }
    return true
  }

  private func showFallbackAndSave(
    raw: String,
    final: String,
    prep: IMKPrepareResult,
    reason: String,
    failDetail: String? = nil,
    polishError: String?,
    provider: String,
    polishMode: PolishMode,
    durationMs: Int,
    audioDurationMs: Int,
    usage: UsageMetrics?,
    triggeredByFn: Bool = false
  ) {
    if reason != "secure_input" {
      diagnostics?.capture(.insertionFailure(reason), target: prep.frontApp)
    }
    fallbackText = final
    var record = DictationRecord(
      rawText: raw,
      finalText: final,
      appName: prep.frontAppName.isEmpty ? prep.frontApp : prep.frontAppName,
      appBundleID: prep.frontApp,
      delivered: false,
      failReason: reason,
      polishError: polishError,
      providerName: provider,
      polishMode: polishMode,
      durationMs: durationMs,
      audioDurationMs: audioDurationMs,
      usage: usage
    )
    record.failDetail = failDetail
    appendHistory(record)

    // The editor may have accepted the text. Leave both the field and clipboard alone.
    let shouldCopy = settings.autoCopyOnFallback && reason != "incomplete" && reason != "insert_unconfirmed"
    if shouldCopy {
      copyText(final)
    }
    isFallbackVisible = true

    let baseTitle = Self.friendlyFailureTitle(for: reason)
    let title = shouldCopy ? L("\(baseTitle) · 已拷贝", "\(baseTitle) · Copied") : baseTitle
    let canRetry = Self.canRetryInsert(reason: reason, bundleID: prep.frontApp, pid: prep.pid)
    lastFallbackContext = canRetry ? (final, prep, record.id, shouldCopy) : nil
    let fnHint: String? = (triggeredByFn && (reason == "focus_changed" || reason == "no_client") && Self.fnUsage() != 0)
      ? L(
        "提示：检测到 Fn / 🌐 键仍绑定了系统功能，请在“系统设置 › 键盘”中将“按下 🌐 键时”设为“不执行任何操作”。",
        "Tip: Your Fn / 🌐 key is assigned to a macOS action. Set System Settings › Keyboard › Press 🌐 key to “Do Nothing”."
      )
      : nil

    activeFallbackID = hud.showFallback(
      text: final,
      title: title,
      hint: fnHint,
      isError: false,
      canRetryInsert: canRetry,
      alreadyCopied: shouldCopy,
      placement: settings.hudScreenPlacement
    )
  }

  // MARK: - Cold-Boot IME Wake & Transient Recovery Helpers

  private static let momongaInputSourcePrefix = "app.momonga.inputmethod.Momonga."

  private static func isSocketConnectFailure(_ detail: String?) -> Bool {
    detail == "connect_enoent" || detail == "connect_econnrefused"
  }

  private static func isGuaranteedNonInsertedTransient(reason: String, detail: String?) -> Bool {
    if reason == "no_client" { return true }
    if reason == "bridge_timeout", isSocketConnectFailure(detail) { return true }
    if reason == "focus_changed", detail == "session_unknown" { return true }
    return false
  }

  nonisolated static func fnUsage(defaults: UserDefaults? = UserDefaults(suiteName: "com.apple.HIToolbox")) -> Int {
    (defaults?.object(forKey: "AppleFnUsageType") as? NSNumber)?.intValue ?? 2
  }

  private static func currentTISInputSourceID() -> String? {
    guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
  }

  @discardableResult
  private static func selectTISInputSource(id: String) -> OSStatus {
    let filter = [
      kTISPropertyInputSourceID as String: id,
      kTISPropertyInputSourceIsSelectCapable as String: true,
    ] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
          let source = list.first else { return OSStatus(paramErr) }
    return TISSelectInputSource(source)
  }

  private static func restoreTISSourceIfNeeded(_ previousSource: String) {
    guard !previousSource.isEmpty else { return }
    guard previousSource != currentTISInputSourceID() else { return }
    _ = selectTISInputSource(id: previousSource)
  }

  private static func selectEnabledMomongaInputSource(preferred: String = "") -> String? {
    if preferred.hasPrefix(momongaInputSourcePrefix), selectTISInputSource(id: preferred) == noErr {
      return preferred
    }
    for id in RimeConfigManager.inputModeIDs where id != preferred {
      if selectTISInputSource(id: id) == noErr { return id }
    }
    let filter = [kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
      return nil
    }
    for src in list {
      guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
      let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
      if id.hasPrefix(momongaInputSourcePrefix), TISSelectInputSource(src) == noErr {
        return id
      }
    }
    return nil
  }

  private static func selectAlternateInputSource(excluding excludedID: String) -> String? {
    for candidate in RimeConfigManager.inputModeIDs where candidate != excludedID {
      if selectTISInputSource(id: candidate) == noErr {
        return candidate
      }
    }
    let filter = [
      kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
      kTISPropertyInputSourceIsSelectCapable as String: true,
    ] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else {
      return nil
    }
    var nonMomongaFallback: (TISInputSource, String)?
    for src in list {
      guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
      let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
      guard id != excludedID else { continue }
      if id.hasPrefix(momongaInputSourcePrefix) {
        if TISSelectInputSource(src) == noErr {
          return id
        }
      } else if nonMomongaFallback == nil {
        nonMomongaFallback = (src, id)
      }
    }
    if let (src, id) = nonMomongaFallback, TISSelectInputSource(src) == noErr {
      return id
    }
    return nil
  }

  private static func isIMKSocketPresent() -> Bool {
    var st = stat()
    return lstat(IMKEndpoint.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK
  }

  enum RetryPhase { case coldOnly, beforeCommit, afterCommit, afterInlineCommit }

  private func prepareWithColdBoot(
    switchNow: Bool, expectedPID: pid_t, valid: @MainActor () -> Bool
  ) async -> IMKPrepareResult {
    let first = await imkBridge.prepare(switchNow: switchNow, expectedPID: expectedPID)
    guard !first.ok else { return first }
    return await retryPrepare(.coldOnly, reason: first.reason, detail: first.reasonDetail,
                              expectedPID: expectedPID, switchNow: switchNow, valid: valid) ?? first
  }

  private func retryPrepare(
    _ phase: RetryPhase, reason: String, detail: String?, expectedPID: pid_t, switchNow: Bool = false,
    valid: @MainActor () -> Bool
  ) async -> IMKPrepareResult? {
    await Self.retryPrepare(phase, reason: reason, detail: detail, valid: valid,
      wake: { await self.wakeIMEViaTISIfColdBoot(expectedPID: expectedPID) },
      wait: { try? await Task.sleep(for: .milliseconds(120)) },
      prepare: { await self.imkBridge.prepare(switchNow: switchNow, expectedPID: expectedPID, fallbackPreviousSource: $0) },
      restoreSource: Self.restoreTISSourceIfNeeded, restoreSession: imkBridge.restore)
  }

  /// Until a new IMK session accepts ownership, a temporary wake must restore the prior source.
  static func retryPrepare(
    _ phase: RetryPhase, reason: String, detail: String?, valid: @MainActor () -> Bool,
    wake: @MainActor () async -> String?, wait: @MainActor () async -> Void, prepare: @MainActor (String?) async -> IMKPrepareResult,
    restoreSource: (String) -> Void, restoreSession: (IMKPrepareResult) -> Void
  ) async -> IMKPrepareResult? {
    guard !Task.isCancelled, valid() else { return nil }
    let cold = reason == "bridge_timeout" && isSocketConnectFailure(detail)
    switch phase {
    case .coldOnly: guard cold else { return nil }
    case .beforeCommit: guard reason == "no_client" || reason == "bridge_timeout" else { return nil }
    case .afterCommit, .afterInlineCommit:
      // A lost preview can invalidate its session. A fresh prepare might target another field.
      if phase == .afterInlineCommit && reason == "focus_changed" { return nil }
      guard isGuaranteedNonInsertedTransient(reason: reason, detail: detail) else { return nil }
    }
    let source = cold ? await wake() : nil
    guard phase != .coldOnly || source != nil else { return nil }
    if (phase == .afterCommit || phase == .afterInlineCommit) && source == nil { await wait() }
    let previous = source?.isEmpty == false ? source : nil
    guard !Task.isCancelled, valid() else {
      if let previous { restoreSource(previous) }
      return nil
    }
    let result = await prepare(previous)
    if !result.ok, let previous { restoreSource(previous) }
    if result.reason == "secure_input" && !Task.isCancelled { return result }
    guard !Task.isCancelled, valid() else {
      if result.ok { restoreSession(result) }
      return nil
    }
    return result
  }

  /// Wakes a cold-booted `MomongaIME` strictly via `TISSelectInputSource` (letting `imklaunchagent`
  /// spawn the input method without `open -g`), waits up to 1.5s for the IPC socket, and returns the
  /// previous input source ID so `prepare(...)` can still restore it when the session finishes.
  private func wakeIMEViaTISIfColdBoot(expectedPID: pid_t) async -> String? {
    await Self.wakeInputMethod(
      valid: { expectedPID > 0 && !IsSecureEventInputEnabled() &&
        NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID },
      installed: { RimeConfigManager.shared.imkInstallState() == .ready },
      running: { RimeConfigManager.shared.inputMethodPID() != nil },
      socketReady: Self.isIMKSocketPresent, current: Self.currentTISInputSourceID,
      select: Self.selectEnabledMomongaInputSource, alternate: Self.selectAlternateInputSource,
      restore: Self.restoreTISSourceIfNeeded, now: { ProcessInfo.processInfo.systemUptime },
      wait: { try? await Task.sleep(for: .milliseconds($0)) })
  }

  static func wakeInputMethod(
    valid: () -> Bool, installed: () -> Bool, running: () -> Bool, socketReady: () -> Bool,
    current: () -> String?, select: (String) -> String?, alternate: (String) -> String?, restore: (String) -> Void,
    now: () -> TimeInterval, wait: @MainActor (Int) async -> Void
  ) async -> String? {
    guard !Task.isCancelled, valid(), !running(), installed() else { return nil }
    let previous = current() ?? ""
    guard var selected = select(previous) else { return nil }
    let start = now()
    var nudged = false
    while !Task.isCancelled && valid() {
      let elapsed = now() - start
      if running() && socketReady() {
        if elapsed < 1.5 { await wait(30) }
        guard !Task.isCancelled, valid(), running(), socketReady() else { break }
        return previous == selected ? "" : previous
      }
      guard elapsed < 1.5 else { break }
      // Reselecting the active variant can be a no-op. Nudge through an alternate only once.
      if !nudged, selected == previous, !running(), elapsed >= 0.20 {
        nudged = true
        if let alt = alternate(previous) {
          if alt.hasPrefix(Self.momongaInputSourcePrefix) {
            selected = alt
          } else {
            await wait(60)
            guard !Task.isCancelled, valid(), let reselected = select(previous) else { break }
            selected = reselected
          }
        }
      }
      await wait(50)
    }
    restore(previous)
    return nil
  }

  private func dismissFallbackAndHideHUD(matching fallbackID: UUID? = nil) {
    if let fallbackID, let activeFallbackID, activeFallbackID != fallbackID {
      return
    }
    isFallbackVisible = false
    activeFallbackID = nil
    lastFallbackContext = nil
    fallbackText = ""
    if !isRecordingSessionActive && !isProcessing && retryCommitTask == nil {
      hotKeyManager.unregisterEscape()
    }
    if let fallbackID {
      hud.hideIfFallback(id: fallbackID)
    } else {
      hud.hide()
    }
  }

  private func startSafetyTimers() {
    stopSafetyTimers()
    // 3-minute hard limit prevents runaway cloud billing or unbounded RAM growth
    maxDurationTimer = Timer.scheduledTimer(withTimeInterval: 180, repeats: false) { [weak self] _ in
      Task { @MainActor in
        guard let self, self.isRecordingSessionActive else { return }
        self.stopAndCommitSession()
      }
    }
    // In hands-free locked mode, auto-finish after 30s of continuous silence
    silenceWatchTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self, self.isRecordingSessionActive, self.shortcutSession.handsFree else { return }
        if ProcessInfo.processInfo.systemUptime - self.lastVoiceActivityUptime >= 30.0 {
          if self.latestPartialText.isEmpty && !self.hasDetectedVoiceActivity {
            self.cancelActiveSession()
          } else {
            self.stopAndCommitSession()
          }
        }
      }
    }
  }

  private func stopSafetyTimers() {
    maxDurationTimer?.invalidate()
    maxDurationTimer = nil
    silenceWatchTimer?.invalidate()
    silenceWatchTimer = nil
  }

  private func appendHistory(_ record: DictationRecord) {
    if !settings.persistHistoryToDisk || (isProcessing && settingsAtStart?.persistHistoryToDisk == false) {
      volatileHistory.insert(record.id)
    }
    history.insert(record, at: 0)
    let limit = min(10_000, max(1, settings.maxHistoryCount))
    if history.count > limit {
      history.removeLast(history.count - limit)
      volatileHistory.formIntersection(history.map(\.id))
    }
    if settings.persistHistoryToDisk {
      persistHistory()
    }
  }

  private func makeASRSession(for settings: AppSettings) -> ASRSession {
    switch settings.asrProvider {
    case .doubao: return DoubaoASRSession(settings: settings)
    case .dashscopeRealtime: return DashScopeRealtimeASRSession(settings: settings)
    case .openAICompatible: return OpenAICompatibleASRSession(settings: settings)
    case .qwenMLX: return QwenLocalASRSession(settings: settings)
    case .appleSpeech: return AppleLocalASRSession(settings: settings)
    }
  }

  static func friendlyFailureTitle(for reason: String?) -> String {
    switch reason {
    case "incomplete": return L("识别中断 · 请检查草稿", "Recognition interrupted · Review draft")
    case "insert_unconfirmed": return L("请检查原输入框，确认是否已填入", "Check the original field for your text")
    case "focus_changed": return L("窗口已切换", "Window Changed")
    case "non_editable": return L("当前位置不可输入", "Field Not Editable")
    case "no_client": return L("未找到输入光标", "No Text Cursor")
    case "bridge_timeout": return L("小飞鼠暂未响应", "Momonga Not Responding")
    case "secure_input": return L("安全输入保护", "Secure Input Active")
    default: return L("未能自动填入", "Unable to Insert")
    }
  }
}
