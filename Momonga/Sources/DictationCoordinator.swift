import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import Darwin
import Foundation
import os

@MainActor
final class DictationCoordinator: ObservableObject {
  lazy var profileSync = ProfileSyncService(owner: self, manager: rimeConfig)
  @Published var settings: AppSettings {
    didSet { if oldValue.personalTerms != settings.personalTerms { profileSync.localChange() } }
  }
  @Published var history: [DictationRecord]
  @Published private(set) var hasHistoryCopies = false
  @Published var rimeSnapshot: RimeSettingsSnapshot {
    didSet {
      if oldValue != rimeSnapshot { profileSync.localChange() }
      if oldValue.target != rimeSnapshot.target { cachedInputDefaults = nil }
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
  private let setupUpdates: WanxiangUpdateManager?
  private var appearanceSave: Task<Void, Never>?
  @Published private(set) var rimeSupportsWordGuard: Bool = false
  @Published var isRecording: Bool = false {
    didSet { keepDisplayAwake(isRecording) }
  }
  @Published var isProcessing: Bool = false
  @Published private(set) var hotKeyConflicts: Set<HotKeySpec> = []
  var preferredHotKey: HotKeySpec {
    settings.hotKeys.first { !hotKeyConflicts.contains($0) } ?? settings.hotKey
  }
  @Published var micAuthStatus: AVAuthorizationStatus

  var onRequestOpenPage: ((StudioPage) -> Void)?

  private let hotKeyManager: HotKeyManager
  private let imkBridge: IMKBridgeClient
  private let audioRecorder = AudioRecorder()
  private let hud = DictationHUDPanel()

  private struct StartSessionOutcome {
    let prep: IMKPrepareResult?
    let asr: ASRSession?
    let asrStartError: Error?
  }

  private let store: SettingsStore
  @Published private var volatileHistory = Set<UUID>()
  private var settingsAtStart: AppSettings?
  private(set) var requestConsent = DictationConsent()
  private var consentAtStart = DictationConsent()
  private var oauthGenerationAtStart: UUID?
  // One token per utterance, from the shortcut press to the end of processing, and per manual
  // retry. Starting, retrying or cancelling replaces it, so a late callback holding an older
  // token can never touch the current work.
  private var sessionToken = UUID()
  // The utterance that sleep, a lock or a user switch interrupted. It ends as a draft.
  private var interruptedToken: UUID?
  // The stand-in microphone the HUD last named.
  private var announcedStandIn: String?
  // The failure card on screen that opens its fix when clicked.
  private var failureFix: (card: UUID, fix: FailureFix)?
  // Idle display sleep would lock the screen mid-sentence. Held while recording, and only then.
  private var displayActivity: NSObjectProtocol?

  private func keepDisplayAwake(_ awake: Bool) {
    guard awake != (displayActivity != nil) else { return }
    if awake {
      displayActivity = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled,
                                                              reason: "Dictation is recording")
    } else if let activity = displayActivity {
      ProcessInfo.processInfo.endActivity(activity)
      displayActivity = nil
    }
  }
  @Published var storageError: String?
  @Published private(set) var applyingConfiguration = false
  @Published private(set) var inputIcon: InputIconChoice?
  @Published private(set) var changingIcon = false
  @Published private(set) var dictationPanel = DictationPanelAccess.Status.off
  @Published private(set) var changingDictationPanel = false
  @Published var dictationPanelError: String?
  private var panelCheck: Task<Void, Never>?
  @Published private(set) var iconNeedsRestart = false
  private var pendingTerms: [String]?
  private var termWriter: Task<Void, Never>?
  @Published private(set) var termSync: RimeConfigManager.TermSync?

  // Memory-only entries are volatile and never reach the file.
  private func persistHistory() {
    let records = history.filter { !volatileHistory.contains($0.id) }
    if !store.saveHistory(records) {
      storageError = L("无法保存听写记录", "Could not save history")
    }
  }

  private func clearHistoryFile() {
    hasHistoryCopies = !store.deletePersistedHistory()
    if hasHistoryCopies {
      storageError = L("无法删除本机听写记录，请检查文件权限", "Could not remove saved history. Check file permissions.")
    }
  }

  private func enqueueTerms(_ terms: [String]) {
    termSync = nil
    pendingTerms = terms
    guard termWriter == nil else { return }
    termWriter = Task {
      defer { termWriter = nil }
      while let next = pendingTerms {
        pendingTerms = nil
        let result = await rimeConfig.syncTermsToPersonalDict(next)
        if pendingTerms == nil && settings.personalTerms == next { termSync = result }
      }
    }
  }

  func syncTermsNow() async {
    if termWriter == nil { enqueueTerms(settings.personalTerms) }
    await termWriter?.value
  }

  private let diagnostics: ProductDiagnostics?
  // One Secure Input probe for the stream gate and the HUD copy guard. Tests own the switch,
  // because a locked screen holds Secure Input for the whole login session.
  private let secureInput: @Sendable () -> Bool
  private let audioGate: AudioStreamGate
  private var activeASR: ASRSession?
  private var activeStartTask: Task<StartSessionOutcome, Never>?
  private var activeProcessingTask: Task<Void, Never>?
  private var retryCommitTask: Task<Void, Never>?
  private var quickInsertTestTask: Task<Void, Never>?
  private var inFlightProcessingASR: ASRSession?
  private var inFlightPrep: IMKPrepareResult?
  private var maxDurationTimer: Timer?
  private var silenceWatchTimer: Timer?
  private var lastVoiceActivityUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
  private var workspaceObservers: [NSObjectProtocol] = []
  private let distributedCenter: NotificationCenter
  private var distributedObservers: [NSObjectProtocol] = []

  private var sessionStartTime: Date = Date()
  private var sessionStartUptime: TimeInterval = 0
  private var sessionTargetPID: pid_t = 0
  private var sessionTargetBundle: String = ""
  private var sessionTargetName = ""
  private var sessionWorkspaceSwitched = false
  private var sessionTriggeredByFn = false
  private var preparedContext: IMKPrepareResult?
  private var latestPartialText: String = ""
  private var latestPartialSeq: UInt64 = 0
  private var reportedPartial = false
  private var reportedPreview = false
  private var fragments: OSAllocatedUnfairLock<(sequence: UInt64, draft: String)>?
  private var lastInlineMarkedText: String = ""
  private var inlineMarkedActive = false
  private enum InlinePreview { case atCursor, deferred, unavailable }
  private var inlinePreview: InlinePreview = .atCursor
  private var mirrorToHUD = false
  private var nextFocusCheck: TimeInterval = 0
  private var focusCheck: Task<Void, Never>?
  #if MOMONGA_TESTS
  var testFocusProbe: ((pid_t, String) async -> DictationFocusAccess.Focus)?
  var testFocusTask: Task<Void, Never>? { focusCheck }
  #endif

  private struct Draft {
    let text: String
    let prep: IMKPrepareResult
    let recordID: UUID
    let alreadyCopied: Bool
  }
  // Only the current draft card can own a retry. Error cards never can.
  private var fallback: (id: UUID, retry: Draft?)?

  private var shortcutSession = DictationShortcutSession.idle
  private var isRecordingSessionActive: Bool { shortcutSession != .idle }
  private var capturingShortcut = false

  var isBusyForRestart: Bool {
    isRecordingSessionActive || isRecording || isProcessing || retryCommitTask != nil ||
      quickInsertTestTask != nil || fallback != nil || applyingConfiguration ||
      termWriter != nil || appearanceSave != nil || capturingShortcut
  }

  #if MOMONGA_TESTS
  var testHUDStyle: CandidateAppearance { hud.viewModel.appearance }
  var testAudioResult: AudioStopResult?
  lazy var testPasteboard = NSPasteboard.withUniqueName()
  var testRejectCopy = false
  var testPrepareRetry: (() -> IMKPrepareResult)?
  var testRetryTask: Task<Void, Never>? { retryCommitTask }
  let testSecureInput = OSAllocatedUnfairLock(initialState: false)
  func testEnterSecureInput() { _ = audioGate.blockIfSecure(reason: "secure_input") }
  /// Stands in for microphone startup and returns the stand-in input, if any. `testPrepared`
  /// counts startups that reached the recognizer and input method, which tests never touch.
  var testStartCapture: (() async -> AudioInputDevice?)?
  var testPrepared = 0
  var testWantsEscape: Bool { hotKeyManager.wantsEscape }
  var testKeepsDisplayAwake: Bool { displayActivity != nil }
  func testHUDOffscreen() -> HUDViewModel {
    hud.testOffscreen = true
    return hud.viewModel
  }
  func testSetupCallbacks() { setupCallbacks() }
  func testShortcut(_ events: [HotKeyRouter.Event]) {
    for event in events {
      switch event {
      case .press(let key, let time): handleHotKeyPressed(key, eventTime: time)
      case .release(let key, let time): handleHotKeyReleased(key, eventTime: time, cancelled: false)
      case .cancel(let key, let time): handleHotKeyReleased(key, eventTime: time, cancelled: true)
      case .escape: handleEscapePressed()
      }
    }
  }

  enum TimerLimit: CaseIterable { case silence, duration }

  func testPendingCaptureRelease() -> HUDViewModel {
    settings.soundFeedbackEnabled = false
    let (vm, _) = testBeginPreview(nil, inline: false)
    let pending = Task<StartSessionOutcome, Never> {
      try? await Task.sleep(for: .seconds(10))
      return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
    }
    activeStartTask = pending
    stopAndCommitSession()
    precondition(pending.isCancelled)
    return vm
  }

  func testFireSafetyTimer(quietFor: TimeInterval?, stale: Bool, level: Float? = nil) {
    let current = sessionToken
    if stale { sessionToken = UUID() }
    startSafetyTimers()
    sessionToken = current
    lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime - (quietFor ?? 0)
    if let level { audioRecorder.onLevel?(level) }
    (quietFor == nil ? maxDurationTimer : silenceWatchTimer)?.fire()
  }

  func testFinishRecording(_ prep: IMKPrepareResult, asr: ASRSession, activations: [pid_t], secure: Bool,
                           partial: String = "", deviceFailure: Bool = false, changedTarget: Bool = false,
                           stopTimer: TimerLimit? = nil, initialPolish: PolishMode = .raw,
                           retention: [Bool] = [false], previewBeforeActivation: String? = nil,
                           interruption: NSNotification.Name? = nil) async -> HUDViewModel {
    settings.persistHistoryToDisk = retention.first ?? false
    settings.soundFeedbackEnabled = false
    settings.asrProvider = .appleSpeech
    settings.polishMode = initialPolish
    settingsAtStart = settings
    consentAtStart = requestConsent
    setupCallbacks()
    let (vm, preview) = testBeginPreview(nil, inline: !prep.deferred)
    for persist in retention.dropFirst() { updateSettings { $0.persistHistoryToDisk = persist } }
    observePartials(asr, recording: sessionToken, inline: !prep.deferred)
    if !partial.isEmpty { asr.onPartialText?(partial) }
    sessionTargetPID = changedTarget ? prep.pid + 1 : prep.pid
    sessionTargetBundle = changedTarget ? "original" : prep.frontApp
    sessionTargetName = sessionTargetBundle
    preparedContext = prep
    imkBridge.setTestSession(prep)
    if let previewBeforeActivation {
      preview(previewBeforeActivation, 1)
      await imkBridge.testPreviewTask?.value
    }
    for pid in activations { applicationActivated(pid, active: true) }
    activeASR = asr
    if secure { testEnterSecureInput() }
    if deviceFailure {
      audioRecorder.onDeviceError?("Disconnected", 1350)
      return vm
    }
    if let stopTimer {
      testFireSafetyTimer(quietFor: stopTimer == .silence ? 30 : nil, stale: false)
    } else if let interruption {
      distributedCenter.post(name: interruption, object: nil)
      for _ in 0..<50 where activeProcessingTask == nil && isRecordingSessionActive {
        try? await Task.sleep(for: .milliseconds(2))
      }
    } else {
      stopAndCommitSession()
    }
    await activeProcessingTask?.value
    return vm
  }

  // Isolate settings and dictation from the system input source and shortcuts.
  init(testRimeConfig: RimeConfigManager, testBridge: IMKBridgeClient? = nil,
       testCenter: NotificationCenter = NotificationCenter(), diagnostics: ProductDiagnostics? = nil,
       testStore: SettingsStore = .shared, testUpdates: WanxiangUpdateManager? = nil) {
    setupUpdates = testUpdates
    store = testStore
    self.diagnostics = diagnostics
    distributedCenter = testCenter
    let secure = testSecureInput
    secureInput = { secure.withLock { $0 } }
    audioGate = AudioStreamGate(isSecureInput: secureInput)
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
    observeSleep(testCenter)
    observePreviewLoss()
    diagnostics?.context = { [weak self] in self?.diagnosticContext(scheme: nil) ?? .init() }
  }

  func testBeginPreview(_ prep: IMKPrepareResult?, inline: Bool) -> (HUDViewModel, (String, UInt64) -> Void) {
    sessionToken = UUID()
    let id = sessionToken
    beginRecordingCallbacks(id)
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
    setupUpdates = .shared
    store = .shared
    diagnostics = .shared
    distributedCenter = DistributedNotificationCenter.default()
    secureInput = { IsSecureEventInputEnabled() }
    audioGate = AudioStreamGate(isSecureInput: secureInput)
    micAuthStatus = AudioRecorder.authorizationStatus()
    hotKeyManager = HotKeyManager()
    imkBridge = IMKBridgeClient()
    self.rimeConfig = .shared
    let loadedSettings = store.loadSettings()
    L10n.shared.apply(preference: loadedSettings.appLanguage)
    self.settings = loadedSettings
    // Memory-only mode keeps saved entries until the user deletes them, so they always load.
    self.history = store.loadHistory()
    self.hasHistoryCopies = store.hasHistoryCopies
    let snap = rimeConfig.loadSnapshot()
    self.rimeSnapshot = snap
    self.rimeDraft = snap
    hud.applyAppearance(snap.appearance)
    self.rimeSupportsWordGuard = rimeConfig.supportsWordGuard

    storageError = store.settingsLoadError
    setupCallbacks()
    observeSleep(NSWorkspace.shared.notificationCenter)
    observePreviewLoss()
    registerConfiguredHotKey()
    refreshDictationPanel()
    profileSync.start()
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

  /// Called from `applicationWillTerminate` to ensure the input source is restored synchronously.
  func prepareForTermination() {
    flushAppearance()
    let prepToRestore = preparedContext ?? inFlightPrep
    cancelActiveSession()
    hotKeyManager.unregisterMain()
    hotKeyManager.unregisterEscape()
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

  private var cachedInputDefaults: RimeSettingsSnapshot?
  var isInputMethodAtDefault: Bool {
    if cachedInputDefaults == nil { cachedInputDefaults = rimeConfig.inputDefaults(for: rimeSnapshot.target) }
    guard let def = cachedInputDefaults else { return false }
    let cur = rimeDraft
    guard cur.pageSize == def.pageSize,
          cur.shiftLAction == def.shiftLAction,
          cur.shiftRAction == def.shiftRAction,
          cur.capsLockAction == def.capsLockAction,
          cur.fuzzyPinyin == def.fuzzyPinyin,
          cur.asciiPunctuation == def.asciiPunctuation,
          cur.asciiModeApps == def.asciiModeApps else {
      return false
    }
    switch cur.target {
    case .scheme(.wanxiang):
      return cur.pagingKeyPreset == def.pagingKeyPreset
        && cur.emojiEnabled == def.emojiEnabled
        && cur.backtickMiddleDot == def.backtickMiddleDot
        && cur.contextualSuggestions == def.contextualSuggestions
        && cur.enableCorrection == def.enableCorrection
        && cur.contextReorderEnabled == def.contextReorderEnabled
        && (!rimeSupportsWordGuard || cur.userDictGuardMinCommits == def.userDictGuardMinCommits)
    case .scheme(.ice):
      return cur.pagingKeyPreset == def.pagingKeyPreset && cur.emojiEnabled == def.emojiEnabled
    case .bundled, nil:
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

  func refreshDictationPanel() {
    guard !changingDictationPanel, DictationPanelAccess.isBundled else { return }
    panelCheck?.cancel()
    panelCheck = Task { [weak self] in
      let status = await DictationPanelAccess.shared.status()
      guard !Task.isCancelled else { return }
      self?.dictationPanel = status
    }
  }

  func setDictationPanel(_ enable: Bool) async {
    let updates = WanxiangUpdateManager.shared
    guard !isBusyForRestart, !changingIcon, !updates.isBusy else {
      dictationPanelError = L("请在听写或更新结束后再试。", "Finish dictating or updating and try again.")
      return
    }
    panelCheck?.cancel()
    applyingConfiguration = true
    changingDictationPanel = true
    defer {
      applyingConfiguration = false
      changingDictationPanel = false
      refreshDictationPanel()
    }
    do {
      try await DictationPanelAccess.shared.setEnabled(enable)
      dictationPanel = enable ? .ready : .off
    } catch {
      dictationPanelError = enable
        ? L("未能启用听写面板。仍可使用原有方式听写。", "Couldn’t enable the dictation panel. Regular dictation is still available.")
        : L("未能停用听写面板，请稍后重试。", "Couldn’t disable the dictation panel. Try again later.")
    }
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
    cachedInputDefaults = nil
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

  private func supersedePendingTyping(with newer: TypingChanges? = nil) {
    guard let setupUpdates, let pending = setupUpdates.pendingTyping else { return }
    let remaining = newer.flatMap { pending.remaining(after: $0) }
    if remaining != pending { setupUpdates.replacePendingTyping(with: remaining) }
  }

  var readyForProfile: Bool {
    !isBusyForRestart && rimeDraft == rimeSnapshot && setupUpdates?.isBusy != true &&
      !changingIcon && store.settingsLoadError == nil
  }

  func applyProfile(_ plan: ProfileSync.Plan, original: RimeSettingsSnapshot, terms: [String],
                    state: RimeConfigManager.SyncState) async -> Bool {
    var next = plan.snapshot
    next.canEditWordGuard = original.canEditWordGuard
    var typing = next
    typing.appearance = original.appearance
    if typing != original || terms != plan.terms {
      if let setupUpdates, !(await setupUpdates.mayRestartNow()) { return false }
    }
    let current = await Task.detached(priority: .utility) { [rimeConfig] in
      rimeConfig.syncState() == state && rimeConfig.loadSnapshot() == original
    }.value
    guard current, readyForProfile, rimeSnapshot == original, settings.personalTerms == terms else { return false }
    if typing != original {
      applyingConfiguration = true
      let saved = await rimeConfig.saveAndReload(typing)
      applyingConfiguration = false
      guard saved else { return false }
      let fresh = rimeConfig.loadSnapshot()
      rimeSnapshot = fresh
      guard rimeDraft == original else { return false }
      rimeDraft = fresh
      guard fresh == typing, readyForProfile, settings.personalTerms == terms else { return false }
    }
    if original.appearance != next.appearance {
      rimeDraft.appearance = next.appearance
      guard flushAppearance() else { return false }
    }
    if terms != plan.terms {
      updateSettings { $0.personalTerms = plan.terms }
      guard settings.personalTerms == plan.terms else { return false }
    }
    return true
  }

  func deployRimeDraft() async -> Bool {
    guard !applyingConfiguration, flushAppearance() else { return false }
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    let submitted = rimeDraft
    let changes = TypingChanges(rimeSnapshot, submitted)
    guard await rimeConfig.saveAndReload(submitted) else {
      diagnostics?.capture(.deploymentFailed)
      return false
    }
    supersedePendingTyping(with: changes)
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
    let defaults = rimeConfig.inputDefaults(for: rimeDraft.target)
    guard await rimeConfig.saveAndReload(defaults, resetting: .inputMethod) else { return false }
    supersedePendingTyping()
    rimeSnapshot = rimeConfig.loadSnapshot()
    var fresh = rimeSnapshot
    fresh.appearance = rimeDraft.appearance
    rimeDraft = fresh
    return true
  }

  enum ResetOutcome { case complete, failed, iconUnchanged }

  func resetAllSettingsToDefaults() async -> ResetOutcome {
    guard !applyingConfiguration, !changingIcon, flushAppearance() else { return .failed }
    refreshInputIcon()
    return await Self.resetSettings(restore: restoreDefaultPreferences) {
      guard self.inputIcon == .zhong else { return true }
      return await self.setInputIcon(.momonga)
    }
  }

  // A signed component swap is separate from the backed-up settings transaction.
  static func resetSettings(restore: () async -> Bool, resetIcon: () async -> Bool) async -> ResetOutcome {
    guard await restore() else { return .failed }
    return await resetIcon() ? .complete : .iconUnchanged
  }

  private func restoreDefaultPreferences() async -> Bool {
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    cancelActiveSession()
    await termWriter?.value
    var fresh = AppSettings()
    fresh.hasCompletedOnboarding = settings.hasCompletedOnboarding
    fresh.onboardingStep = settings.onboardingStep
    fresh.personalTerms = settings.personalTerms
    fresh.momongaReleaseRepo = settings.momongaReleaseRepo
    fresh.persistHistoryToDisk = settings.persistHistoryToDisk
    var defaults = rimeConfig.inputDefaults(for: rimeSnapshot.target)
    // The all-schemes writer restores Ice emoji independently of Wanxiang.
    defaults.emojiEnabled = false
    guard await rimeConfig.saveAndReload(defaults, replacing: fresh, resetting: .all) else { return false }
    supersedePendingTyping()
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
      supersedePendingTyping()
      if result.restoredAppSettings { reloadSettingsFromDisk() }
      else {
        rimeSnapshot = rimeConfig.loadSnapshot()
        rimeDraft = rimeSnapshot
      }
      return .success(result.filesRestored)
    }
  }

  func reloadSettingsFromDisk() {
    let loaded = store.loadSettings()
    if let error = store.settingsLoadError {
      storageError = error
      return
    }
    L10n.shared.apply(preference: loaded.appLanguage)
    cancelActiveSession()
    requestConsent.revoke(vocabulary: true, polish: true)
    termSync = nil
    settings = loaded
    if !loaded.dictationEnabled {
      QwenMLXWorkerManager.shared.unloadNow()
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
    if settings.allowCloudVocabulary && next.allowCloudVocabulary {
      let recipients = next.dictionaryRecipients
      if recipients.isEmpty || !recipients.isSubset(of: settings.dictionaryRecipients) {
        next.allowCloudVocabulary = false
      }
    }
    let disabled = oldEnabled && !next.dictationEnabled
    requestConsent.revoke(
      vocabulary: disabled || (settings.allowCloudVocabulary && (!next.allowCloudVocabulary || oldTerms != next.personalTerms)),
      polish: disabled || next.polishMode != settings.polishMode || next.llmProvider != settings.llmProvider ||
        next.effectiveLLMBaseURL != settings.effectiveLLMBaseURL || next.openAIAuthMode != settings.openAIAuthMode
    )
    if oldEnabled && !next.dictationEnabled { cancelActiveSession() }
    next.saveCurrentPolishModeProfile()
    guard store.saveSettings(next) else {
      storageError = L("无法保存设置，请检查文件权限", "Could not save settings. Check file permissions.")
      return
    }
    settings = next
    if !settings.assistDictationFocus, focusCheck != nil || mirrorToHUD {
      resetFocusCheck()
      if isRecordingSessionActive, inlinePreview == .atCursor, inlineMarkedActive {
        hud.updateRecording(partialText: "")
      }
    }
    if !settings.keepTranscriptAfterSwitch, case .delivered = hud.viewModel.state { hud.hide() }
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
    if oldPersist && !settings.persistHistoryToDisk {
      // A recording that saw memory-only mode stays out of the file.
      settingsAtStart?.persistHistoryToDisk = false
    }
  }

  @discardableResult
  func setHotKeys(_ keys: [HotKeySpec]) -> Bool {
    guard !isRecordingSessionActive, !keys.isEmpty, keys.allSatisfy(\.isRecordable),
          Set(keys).count == keys.count else { return false }
    updateSettings { $0.hotKeys = keys }
    return settings.hotKeys == keys
  }

  /// A preset replaces every start key. Adding another key stays a separate capture step.
  @discardableResult
  func applyHotKeyPreset(_ spec: HotKeySpec) -> Bool { setHotKeys([spec]) }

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
    let saved = !volatileHistory.contains(record.id)
    history.removeAll { $0.id == record.id }
    if settings.persistHistoryToDisk || saved {
      persistHistory()
    }
  }

  func clearHistory() {
    history.removeAll()
    volatileHistory.removeAll()
    clearHistoryFile()
  }

  /// Entries saved on this Mac. Memory-only mode keeps them until the user deletes them.
  var savedHistoryCount: Int { history.count { !volatileHistory.contains($0.id) } }

  /// Deletes the saved file and its recovery copies. The entries stay listed until quit.
  func deleteSavedHistory() {
    volatileHistory.formUnion(history.map(\.id))
    clearHistoryFile()
  }

  @discardableResult
  func copyText(_ text: String) -> Bool {
    #if MOMONGA_TESTS
    guard !testRejectCopy else { return false }
    let pb = testPasteboard
    #else
    let pb = NSPasteboard.general
    #endif
    pb.clearContents()
    let copied = pb.setString(text, forType: .string)
    if copied { diagnostics?.record(.clipboardCopy) }
    return copied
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

  func repolishRecord(_ recordID: UUID, choice: PolishChoice) async -> String? {
    SecretFieldFlusher.flushAll()
    guard settings.dictationEnabled else { return nil }
    guard let idx = history.firstIndex(where: { $0.id == recordID }) else { return nil }
    let record = history[idx]
    guard let effectiveSettings = choice.resolve(in: settings) else {
      let message = L("整理服务已变更，请重新选择。", "The polish service changed. Choose a mode again.")
      history[idx].polishError = message
      return message
    }
    let mode = choice.mode
    let consent = requestConsent
    let res = await AIPolishService.polish(
      rawText: record.rawText,
      settings: effectiveSettings,
      frontAppBundleID: record.appBundleID,
      oauthGeneration: OpenAIOAuthManager.generation(for: effectiveSettings),
      consent: consent
    )
    guard !Task.isCancelled, consent.allowsPolish else { return nil }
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
    if fallback != nil { dismissFallbackAndHideHUD() }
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

  private func retryCommitFallback() {
    guard let ctx = fallback?.retry else { return }
    let bundleID = ctx.prep.frontApp
    let expectedPID = ctx.prep.pid
    let text = ctx.text
    let recordID = ctx.recordID

    fallback = nil
    hotKeyManager.unregisterEscape()
    hud.showPolishing(label: L("重新填入…", "Retrying…"), placement: settings.hudScreenPlacement)
    retryCommitTask?.cancel()
    sessionToken = UUID()
    let gen = sessionToken
    retryCommitTask = Task { [weak self] in
      defer {
        if let self, self.sessionToken == gen {
          self.retryCommitTask = nil
          self.inFlightPrep = nil
        }
      }
      guard let self else { return }
      @MainActor func current() -> Bool {
        !Task.isCancelled && self.sessionToken == gen && !self.isRecordingSessionActive
      }
      guard current(), !self.abortIfSecure() else { return }
      self.diagnostics?.record(.voiceRetried)

      #if MOMONGA_TESTS
      guard let prepare = self.testPrepareRetry else { preconditionFailure("Unexpected retry activation") }
      let prep = prepare()
      if prep.ok { self.imkBridge.setTestSession(prep) }
      #else
      let alreadyFrontmost = expectedPID > 0
        && NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID
      if !alreadyFrontmost, !bundleID.isEmpty, expectedPID > 0,
         let app = NSRunningApplication(processIdentifier: expectedPID),
         !app.isTerminated, app.bundleIdentifier == bundleID {
        await Self.activateRetryTarget(
          activate: { NSApp.yieldActivation(to: app); _ = app.activate() },
          frontmost: { NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID },
          valid: current,
          reopen: {
            guard let appURL = app.bundleURL else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
          },
          now: { ProcessInfo.processInfo.systemUptime },
          wait: { try? await Task.sleep(for: .milliseconds($0)) })
      }

      guard current() else { return }
      let prep = await self.prepareWithColdBoot(switchNow: false, expectedPID: expectedPID, valid: current)
      #endif
      guard current() else {
        self.imkBridge.restore(prep)
        return
      }
      self.inFlightPrep = prep
      guard !self.abortIfSecure(reason: prep.reason) else { return }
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
      guard current() else {
        if !res.ok { self.imkBridge.restore(prep) }
        return
      }
      guard !self.abortIfSecure(reason: res.reason) else { return }
      // A lost retry acknowledgement supersedes the earlier known non-insertion.
      if let idx = self.history.firstIndex(where: { $0.id == recordID }) {
        let old = self.history[idx]
        self.history[idx] = DictationRecord(
          id: old.id,
          timestamp: old.timestamp,
          rawText: old.rawText,
          finalText: old.finalText,
          appName: old.appName,
          appBundleID: old.appBundleID,
          delivered: res.ok,
          failReason: res.ok ? nil : res.reason,
          failDetail: res.ok ? nil : res.reasonDetail,
          polishError: old.polishError,
          providerName: old.providerName,
          polishMode: old.polishMode,
          durationMs: old.durationMs,
          audioDurationMs: old.audioDurationMs,
          usage: old.usage
        )
        self.persistHistory()
      }
      if res.ok {
        self.didDeliver(text, original: ctx.prep, successful: prep)
      } else {
        self.recordFallback(res.reason, retry: true)
        self.presentDraft(ctx, reason: res.reason)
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

    hud.viewModel.onCopyDelivered = { [weak self] text in
      guard let self, self.settings.keepTranscriptAfterSwitch, !self.secureInput() else { return false }
      return self.copyText(text)
    }
    hud.viewModel.onCopyFallback = { [weak self] copiedText, fallbackID in
      guard let self, self.fallback?.id == fallbackID, self.copyText(copiedText) else { return false }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        self?.dismissFallbackAndHideHUD(matching: fallbackID)
      }
      return true
    }
    hud.viewModel.onFallbackAction = { [weak self] action, fallbackID in
      // A button release can arrive after its card has been replaced.
      guard let self, self.fallback?.id == fallbackID else { return }
      switch action {
      case .retry: self.retryCommitFallback()
      case .history:
        self.dismissFallbackAndHideHUD(matching: fallbackID)
        self.onRequestOpenPage?(.home)
      case .dismiss: self.dismissFallbackAndHideHUD(matching: fallbackID)
      }
    }
    hud.viewModel.onErrorClick = { [weak self] card in self?.openFix(card: card) }

    let gate = audioGate
    audioRecorder.onPCMChunk = { chunk in
      gate.ingestChunk(chunk)
    }
  }

  private func observeSleep(_ center: NotificationCenter) {
    let interruptions: [NSNotification.Name] = [
      NSWorkspace.willSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.screensDidSleepNotification,
    ]
    for name in interruptions {
      let obs = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.interruptSession()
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
        self?.interruptSession()
        self?.hotKeyManager.resetTransientState()
      }
    }
    distributedObservers.append(lockObs)
  }

  /// Sleep, a lock, a closed lid, display sleep or a user switch: nobody is watching the cursor.
  /// Recording stops, what was captured is transcribed and kept as a draft in history, and its
  /// copyable card stays up for the user's return. Nothing is typed and no audio is kept.
  private func interruptSession() {
    guard isRecordingSessionActive || isProcessing else { return }
    interruptedToken = sessionToken
    if isRecordingSessionActive { stopAndCommitSession() }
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
    if fallback != nil { dismissFallbackAndHideHUD() }
    let action = shortcutSession.press(key, mode: settings.effectiveTrigger(for: key),
                                       now: eventTime)
    performShortcutAction(action, key: key, at: eventTime)
  }

  private func handleHotKeyReleased(_ key: HotKeySpec, eventTime: TimeInterval, cancelled: Bool) {
    let action = shortcutSession.release(key, now: eventTime,
                                         hasText: !latestPartialText.isEmpty, cancelled: cancelled)
    performShortcutAction(action, key: key, at: eventTime)
  }

  private func performShortcutAction(_ action: DictationShortcutSession.Action, key: HotKeySpec, at time: TimeInterval) {
    switch action {
    case .ignore: break
    case .start:
      diagnostics?.record(.voiceShortcut)
      startRecordingSession(triggeredByFn: key.isStandaloneFn, pressedAt: time)
    case .lock: hud.updateRecording(isHandsFreeLocked: true)
    case .finish: stopAndCommitSession()
    case .cancel: cancelActiveSession()
    }
  }

  /// Fn is also a modifier: Fn+arrows, Fn+Delete and Fn+F-keys. Its press is confirmed after 45 ms,
  /// often before the other key goes down. Capture starts at once, but the sound, the HUD and the
  /// input method wait until this long after Fn went down, so a chord cancels without a trace.
  static let fnChordWindow: TimeInterval = 0.15

  private func startRecordingSession(triggeredByFn: Bool, pressedAt: TimeInterval) {
    sessionStartUptime = ProcessInfo.processInfo.systemUptime
    SecretFieldFlusher.flushAll()
    retryCommitTask?.cancel()
    retryCommitTask = nil
    quickInsertTestTask?.cancel()
    quickInsertTestTask = nil

    // Reject Secure Event Input synchronously before sound, mic capture, or ASR.
    guard audioGate.beginSession() else {
      shortcutSession = .idle
      showFailure(L("当前位于密码框等受保护区域，无法听写。离开后再试。", "Can't dictate in a password or other secure field. Leave it and try again."),
                  title: L("安全输入保护", "Secure Input Active"), autoDismissSeconds: 3.5)
      return
    }

    if settings.asrProvider == .qwenMLX && QwenLocalModelManager.shared.requiresSelection(settings) {
      shortcutSession = .idle
      audioGate.reset()
      showFailure(L("请在“语音识别”中安装或选择一个可用的本地模型。", "Install or choose a model in Speech Recognition."),
                  title: L("本地模型不可用", "Model Unavailable"), fix: .recognition)
      return
    }

    let frontAppAtStart = NSWorkspace.shared.frontmostApplication
    let originalPID = frontAppAtStart?.processIdentifier ?? 0
    let originalBundle = frontAppAtStart?.bundleIdentifier ?? ""
    sessionTargetPID = originalPID
    sessionTargetBundle = originalBundle
    sessionTargetName = frontAppAtStart?.localizedName ?? originalBundle
    diagnostics?.record(.voiceStart, target: originalBundle)
    diagnostics?.record(settings.usesLocalRecognition ? .localSpeech : .cloudSpeech)
    sessionWorkspaceSwitched = false
    sessionTriggeredByFn = triggeredByFn
    sessionToken = UUID()
    let id = sessionToken
    settingsAtStart = settings
    consentAtStart = requestConsent
    oauthGenerationAtStart = OpenAIOAuthManager.generation(for: settings)
    isRecording = true
    beginRecordingCallbacks(id)
    sessionStartTime = Date()
    hotKeyManager.registerTemporaryEscape()

    let revealAt = triggeredByFn ? pressedAt + Self.fnChordWindow : 0
    let quiet = revealAt - ProcessInfo.processInfo.systemUptime
    if quiet > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + quiet) { [weak self] in self?.revealRecording(id) }
    } else {
      revealRecording(id)
    }

    let currentSettings = settings
    activeStartTask?.cancel()
    activeStartTask = Task<StartSessionOutcome, Never> { [weak self] in
      guard let self, self.isRecordingSessionActive, self.sessionToken == id, !Task.isCancelled,
            !self.abortIfSecure() else {
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
      }
      #if MOMONGA_TESTS
      guard let capture = self.testStartCapture else { preconditionFailure("Unexpected microphone startup") }
      let device = await capture()
      guard await self.waitOutFnChord(until: revealAt, id: id) else {
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: CancellationError())
      }
      self.announce(device, preference: currentSettings.audioInputPreference)
      self.testPrepared += 1
      return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
      #endif

      // 1. Ensure microphone permission if not yet determined
      if AudioRecorder.authorizationStatus() != .authorized {
        let granted = await AudioRecorder.requestPermission()
        self.micAuthStatus = AudioRecorder.authorizationStatus()
        guard self.isRecordingSessionActive, self.sessionToken == id, !Task.isCancelled,
              !self.abortIfSecure() else {
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
        }
        guard granted else {
          self.diagnostics?.capture(.audioFailed, target: originalBundle)
          self.abortWithError(
            L("请在“系统设置”›“隐私与安全性”›“麦克风”中允许小飞鼠访问。", "Allow Momonga to access the microphone in System Settings › Privacy & Security › Microphone."),
            title: L("需要麦克风权限", "Microphone Access Required"), fix: .microphoneAccess
          )
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil)
        }
      }
      // Capture immediately after discovery, before starting ASR or waiting for IMK.
      let standIn: AudioInputDevice?
      do {
        standIn = try await self.audioRecorder.start(preference: currentSettings.audioInputPreference,
                                                     preferredUID: currentSettings.preferredMicUID) {
          self.isRecordingSessionActive && self.sessionToken == id && !self.abortIfSecure()
        }
        guard self.sessionToken == id, !Task.isCancelled, !self.abortIfSecure() else {
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: CancellationError())
        }
        // Permission prompts and device discovery do not consume the recording budget.
        if self.isRecordingSessionActive { self.startSafetyTimers() }
      } catch {
        if self.sessionToken == id, self.isRecordingSessionActive, !Task.isCancelled {
          self.diagnostics?.capture(.audioFailed, target: originalBundle)
          self.abortWithError(error.localizedDescription, fix: .microphone)
        }
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: error)
      }

      guard await self.waitOutFnChord(until: revealAt, id: id) else {
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: CancellationError())
      }
      self.announce(standIn, preference: currentSettings.audioInputPreference)

      // 2. Run IMK prepare AND ASR connection concurrently for lowest possible latency
      let wantsInlineLive = currentSettings.inlineLivePreview && currentSettings.asrProvider.isStreaming
      let switchNow = wantsInlineLive || (currentSettings.switchTiming == .switchFirst)
      let asr = self.makeASRSession(for: currentSettings)
      self.observePartials(asr, recording: id, inline: wantsInlineLive)
      asr.onError = { [weak weakSelf = self] error in
        Task { @MainActor in
          guard let owner = weakSelf, owner.sessionToken == id, owner.isRecordingSessionActive else { return }
          if owner.recoverableDraft.isEmpty {
            owner.diagnostics?.capture(.recognitionFailed, target: owner.sessionTargetBundle)
            owner.abortWithError(error.localizedDescription, title: L("语音识别失败", "Recognition Failed"), fix: .recognition)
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
        self.sessionToken == id && !self.sessionWorkspaceSwitched
      }
      guard self.sessionToken == id, !Task.isCancelled,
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
      guard self.sessionToken == id, !Task.isCancelled,
            !self.abortIfSecure() else {
        asr.cancel()
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: CancellationError())
      }
      if self.isRecordingSessionActive {
        if let error {
          self.diagnostics?.capture(.recognitionFailed, target: originalBundle)
          self.abortWithError(error.localizedDescription, fix: .recognition)
        } else if self.audioGate.markReadyAndFlush() {
          self.diagnostics?.record(.voiceReady)
        } else if !self.abortIfSecure() {
          self.diagnostics?.capture(.audioFailed, target: originalBundle)
          self.abortWithError(L("连接响应超时，录音未完整接收，请重试。", "Connection timed out and the recording was incomplete. Please try again."))
        }
      }
      return StartSessionOutcome(prep: prep, asr: asr, asrStartError: error)
    }
  }

  private func revealRecording(_ id: UUID) {
    guard sessionToken == id, isRecordingSessionActive else { return }
    if settings.soundFeedbackEnabled { AudioFeedback.playStart() }
    hud.showRecording(isHandsFreeLocked: shortcutSession.handsFree, startedAt: sessionStartTime,
                      placement: settings.hudScreenPlacement)
  }

  /// Names the input that stands in for an unavailable choice, so it never switches silently.
  /// The note returns whenever the stand-in changes, not on every recording.
  private func announce(_ standIn: AudioInputDevice?, preference: AudioInputPreference) {
    guard let standIn else { announcedStandIn = nil; return }
    guard standIn.id != announcedStandIn else { return }
    announcedStandIn = standIn.id
    hud.showNotice(preference == .preferBuiltIn
      ? L("没有可用的内建麦克风，改用“\(standIn.name)”", "No built-in mic available. Using \(standIn.name).")
      : L("所选麦克风不可用，改用“\(standIn.name)”", "Chosen mic unavailable. Using \(standIn.name)."))
  }

  /// Keeps the recognizer and the input method untouched until an Fn chord had its chance to cancel.
  private func waitOutFnChord(until revealAt: TimeInterval, id: UUID) async -> Bool {
    let delay = revealAt - ProcessInfo.processInfo.systemUptime
    if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
    return sessionToken == id && !Task.isCancelled
  }

  // Streaming providers can emit the first words inside finish(). Capture them
  // before the main-actor hop. Late fragments never update a submitted edit.
  private func observePartials(_ asr: ASRSession, recording id: UUID, inline: Bool) {
    let fragments = OSAllocatedUnfairLock(initialState: (sequence: UInt64(0), draft: ""))
    self.fragments = fragments
    asr.onPartialText = { [weak self] partial in
      let seq = fragments.withLock { state in
        state.sequence &+= 1
        if partial.contains(where: { !$0.isWhitespace }) { state.draft = partial }
        return state.sequence
      }
      Task { @MainActor in
        self?.receivePartial(partial, sequence: seq, recording: id, inline: inline)
      }
    }
  }

  private var recoverableDraft: String {
    fragments?.withLock { $0.draft } ?? latestPartialText
  }

  private func beginRecordingCallbacks(_ id: UUID) {
    resetFocusCheck()
    fragments = nil
    latestPartialText = ""
    latestPartialSeq = 0
    reportedPartial = false
    reportedPreview = false
    lastInlineMarkedText = ""
    inlineMarkedActive = false
    inlinePreview = .atCursor
    audioRecorder.onLevel = { [weak self] level in
      guard let self, self.sessionToken == id, self.isRecording, !self.abortIfSecure() else { return }
      self.hud.updateAudioLevel(level)
      if level > 0.02 { self.lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime }
    }
    // AudioRecorder reports route failures on the main queue after stopping.
    audioRecorder.onDeviceError = { [weak self] message, duration in
      guard let self, self.sessionToken == id, self.isRecordingSessionActive, !self.abortIfSecure() else { return }
      self.diagnostics?.capture(.audioFailed, target: self.sessionTargetBundle)
      let draft = self.recoverableDraft
      guard let prep = self.preparedContext, !draft.isEmpty else {
        self.abortWithError(message, fix: .microphone)
        return
      }
      self.cancelActiveSession()
      self.saveInterruptedDraft(draft, prep: prep, detail: "device_disconnected", audioDurationMs: duration)
    }
  }

  private func saveInterruptedDraft(_ text: String, prep: IMKPrepareResult, detail: String, audioDurationMs: Int) {
    saveTranscript(raw: text, final: text, prep: prep, failure: ("incomplete", detail),
      polishError: nil, provider: (settingsAtStart ?? settings).activeASRDisplayName,
      polishMode: .raw, durationMs: Int(Date().timeIntervalSince(sessionStartTime) * 1000),
      audioDurationMs: audioDurationMs, usage: nil)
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

  private func resetFocusCheck() {
    focusCheck?.cancel()
    focusCheck = nil
    nextFocusCheck = 0
    mirrorToHUD = false
  }

  // A hint may mirror text in the HUD, but cannot claim or invalidate an IMK receipt.
  // Sample only during live transcription, never on key events or an idle timer.
  private func checkFocusForPreview(_ prep: IMKPrepareResult, recording id: UUID) {
    guard settings.assistDictationFocus, DictationFocusAccess.supported, focusCheck == nil else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard now >= nextFocusCheck else { return }
    nextFocusCheck = now + 0.5
    #if MOMONGA_TESTS
    guard let probe = testFocusProbe else { preconditionFailure("Unexpected system focus request") }
    #else
    let probe = DictationFocusAccess.check
    #endif
    focusCheck = Task { [weak self] in
      guard !Task.isCancelled else { return }
      let focus = await probe(prep.pid, prep.frontApp)
      guard !Task.isCancelled, let self, self.sessionToken == id else { return }
      self.focusCheck = nil
      guard self.isRecordingSessionActive, self.settings.assistDictationFocus,
            !self.sessionWorkspaceSwitched, !self.abortIfSecure(reason: focus == .secure ? "secure_input" : nil)
      else { return }
      let mirror = focus == .outside
      guard self.mirrorToHUD != mirror else { return }
      self.mirrorToHUD = mirror
      if self.inlinePreview == .atCursor {
        self.hud.updateRecording(partialText: mirror ? self.latestPartialText : "")
      }
    }
  }

  private func receivePartial(_ text: String, sequence: UInt64, recording id: UUID, inline: Bool) {
    guard sessionToken == id, isRecordingSessionActive, sequence > latestPartialSeq, !abortIfSecure() else { return }
    if !text.isEmpty && text != latestPartialText { lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime }
    if !reportedPartial && !text.isEmpty {
      reportedPartial = true
      diagnostics?.record(.voicePartial)
    }
    latestPartialSeq = sequence
    latestPartialText = text
    guard inline, !sessionWorkspaceSwitched, inlinePreview != .unavailable,
          let prep = preparedContext, prep.ok, !prep.deferred else {
      hud.updateRecording(partialText: text)
      return
    }
    // Keep the overlay current until the editor confirms a replacement mark.
    if inlinePreview == .deferred || mirrorToHUD { hud.updateRecording(partialText: text) }
    if !text.isEmpty { checkFocusForPreview(prep, recording: id) }
    guard !text.isEmpty, text != lastInlineMarkedText else { return }
    lastInlineMarkedText = text
    let queued = imkBridge.updateMarkedText(text, prep: prep) { [weak self] reply in
      guard let self, self.sessionToken == id, self.isRecordingSessionActive || self.isProcessing else { return }
      if reply.ok && reply.reason.isEmpty {
        if !self.reportedPreview && self.inlinePreview == .atCursor {
          self.reportedPreview = true
          self.diagnostics?.record(.previewStarted)
        }
        guard self.inlinePreview == .deferred, self.latestPartialText == text else { return }
        self.reportedPreview = true
        self.diagnostics?.record(.inlineRestored)
        self.inlinePreview = .atCursor
        if !self.mirrorToHUD { self.hud.updateRecording(partialText: "") }
      } else if !self.abortIfSecure(reason: reply.reason), self.inlinePreview != .unavailable {
        self.showOverlayPreview(reply.ok ? .deferred : .unavailable)
      }
    }
    if queued { inlineMarkedActive = true }
    else { showOverlayPreview(.unavailable) }
  }

  private func abortIfSecure(reason: String? = nil) -> Bool {
    guard audioGate.blockIfSecure(reason: reason) else { return false }
    latestPartialText = ""
    abortWithError(
      L("当前位于密码框等受保护区域，已停止听写。离开后再试。", "Dictation stopped in a password or other secure field. Leave it and try again."),
      title: L("安全输入保护", "Secure Input Active"), autoDismissSeconds: 3.5)
    return true
  }

  /// Ends the recording. Escape keeps cancelling while the text is recognized and polished, under a
  /// fresh registration, so a late press from the recording cannot reach it. Processing releases it.
  static func beginProcessing(_ session: inout DictationShortcutSession, hotKeys: HotKeyManager) -> Bool {
    guard session != .idle else { return false }
    session = .idle
    hotKeys.unregisterEscape()
    hotKeys.registerTemporaryEscape()
    return true
  }

  private static var microphoneNotReady: String {
    L("麦克风还没准备好，请重新开始听写。", "The microphone wasn't ready. Start dictation again.")
  }

  private func stopAndCommitSession() {
    guard Self.beginProcessing(&shortcutSession, hotKeys: hotKeyManager) else { return }
    diagnostics?.record(.voiceStop)
    diagnostics?.record(.processing)
    isRecording = false
    isProcessing = true
    resetFocusCheck()
    stopSafetyTimers()

    // Detach activeStartTask WITHOUT cancelling it so fast key releases let `prepare()` and `asr.start()`
    // finish cleanly before `asr.finish(...)` runs.
    let pendingStartTask = activeStartTask
    activeStartTask = nil
    if settings.soundFeedbackEnabled { AudioFeedback.playStop() }

    // Synchronously flush recorder first (ensures all onPCMChunk calls have entered audioGate before draining).
    #if MOMONGA_TESTS
    let stopRes = testAudioResult ?? audioRecorder.stopAndFlushRemaining()
    #else
    let stopRes = audioRecorder.stopAndFlushRemaining()
    #endif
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
    // A macOS permission dialog can stay open indefinitely. Only wait for
    // startup when there is already audio, a connection or a draft to finish.
    if let pendingStartTask, activeASR == nil, preparedContext == nil, stopRes.totalPCMBytes == 0,
       drained.queued.isEmpty, recoverableDraft.isEmpty {
      pendingStartTask.cancel()
      diagnostics?.capture(.audioFailed, target: sessionTargetBundle)
      abortWithError(Self.microphoneNotReady, autoDismissSeconds: 3.5)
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
    let consent = consentAtStart
    let oauthGeneration = oauthGenerationAtStart
    let providerDisplay = currentSettings.activeASRDisplayName
    let startedAt = sessionStartTime
    let initialPartial = recoverableDraft
    let targetPID = sessionTargetPID
    let targetBundle = sessionTargetBundle
    let triggeredByFn = sessionTriggeredByFn

    // No-audio safeguard: if > 1.2s of pure silence with no text, notify user instead of silent vanish
    if stopRes.audioDurationMs > 1200 && !stopRes.containsSignal && initialPartial.isEmpty {
      diagnostics?.record(.noSpeech)
      sessionToken = UUID()
      fragments = nil
      pendingStartTask?.cancel()
      initialASR?.cancel()
      isProcessing = false
      hotKeyManager.unregisterEscape()
      if let p = prepSnapshot {
        imkBridge.restore(p)
      }
      showFailure(L("请检查麦克风是否已静音，或确认已选择正确的输入设备。", "Check that your microphone is not muted and the right input device is selected."),
                  title: L("未检测到声音", "No Audio Detected"), fix: .microphone)
      return
    }

    // Transition HUD to processing state immediately on release (including raw mode and local MLX cold start).
    let thinkingLabel: String? = (currentSettings.asrProvider == .qwenMLX && !QwenLocalModelManager.shared.workerLoaded)
      ? L("正在加载本地模型…", "Loading local model…")
      : nil
    hud.showPolishing(label: thinkingLabel, placement: currentSettings.hudScreenPlacement)

    let gen = sessionToken
    inFlightProcessingASR = initialASR
    inFlightPrep = prepSnapshot

    activeProcessingTask?.cancel()
    activeProcessingTask = Task { [weak self] in
      guard let self = self else { return }
      defer {
        if self.sessionToken == gen {
          self.fragments = nil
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
        if self.sessionToken == gen {
          self.inFlightProcessingASR = effectiveASR
          self.inFlightPrep = effectivePrep
        }
      }

      guard !Task.isCancelled, self.sessionToken == gen else {
        effectiveASR?.cancel()
        if let p = effectivePrep {
          self.imkBridge.restore(p)
        }
        return
      }

      guard let prep = effectivePrep else {
        effectiveASR?.cancel()
        self.diagnostics?.capture(.audioFailed, target: targetBundle)
        self.showFailure(Self.microphoneNotReady, autoDismissSeconds: 3.5)
        return
      }

      guard !self.abortIfSecure(reason: prep.reason) else { return }

      let asrResult: ASRResult
      do {
        if let startError { throw startError }
        guard let asr = effectiveASR else { throw CancellationError() }
        var finalAudio = Data()
        if !drained.wasReady {
          for chunk in drained.queued { finalAudio.append(chunk) }
        }
        finalAudio.append(stopRes.remainingPCM)
        asrResult = try await asr.finish(finalChunk: finalAudio)
      } catch {
        let draft = self.recoverableDraft
        effectiveASR?.cancel()
        self.imkBridge.restore(prep)
        // A provider can cancel its own stream while the user still wants the draft.
        guard !Task.isCancelled, self.sessionToken == gen else { return }
        guard !self.abortIfSecure() else { return }
        self.diagnostics?.capture(.recognitionFailed, target: targetBundle)
        if !draft.isEmpty {
          self.saveInterruptedDraft(draft, prep: prep, detail: "stream_interrupted", audioDurationMs: stopRes.audioDurationMs)
        } else {
          let cancelled = error is CancellationError
          self.showFailure(cancelled ? L("识别中断，请重试。", "Recognition stopped. Please try again.") : error.localizedDescription,
                           title: L("语音识别失败", "Recognition Failed"), fix: cancelled ? nil : .recognition)
        }
        return
      }

      guard !Task.isCancelled, self.sessionToken == gen else {
        self.imkBridge.restore(prep)
        return
      }

      guard !self.abortIfSecure() else { return }
      let rawText = asrResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawText.isEmpty else {
        self.imkBridge.restore(prep)
        self.diagnostics?.capture(.recognitionFailed, target: targetBundle)
        let draft = self.recoverableDraft
        if draft.isEmpty {
          self.showFailure(L("未识别到文字，请重试。", "No speech recognized. Please try again."))
        } else {
          self.saveInterruptedDraft(draft, prep: prep, detail: "empty_result", audioDurationMs: stopRes.audioDurationMs)
        }
        return
      }

      self.diagnostics?.record(.voiceFinal)
      let polishSettings = consent.applying(to: currentSettings)
      let willCallExternalPolish = polishSettings.polishMode != .raw && polishSettings.llmProvider != .asrBuiltIn
      if hadInlineMarked, self.inlinePreview == .atCursor, !self.sessionWorkspaceSwitched,
         willCallExternalPolish, rawText != previousInlineText {
        self.imkBridge.updateMarkedText(rawText, prep: prep, onlyIfVisible: true) { [weak self] reply in
          guard let self, !reply.ok, self.sessionToken == gen, self.isProcessing else { return }
          _ = self.abortIfSecure(reason: reply.reason)
        }
      }

      let asrUsage = PricingCatalog.computeASRUsage(
        settings: currentSettings,
        recordedAudioMs: stopRes.audioDurationMs,
        result: asrResult
      )

      // AI Polish (passes frontAppBundleID for context-aware style; graceful fallback on failure)
      var polished = await AIPolishService.polish(
        rawText: rawText,
        settings: polishSettings,
        frontAppBundleID: targetBundle,
        fromDictationASR: true,
        oauthGeneration: oauthGeneration,
        consent: consent
      )
      let finalMode: PolishMode = consent.allowsPolish ? polishSettings.polishMode : .raw
      if finalMode == .raw {
        polished = PolishResult(text: rawText, usedLLM: false, error: nil, usage: polished.usage)
      }
      guard !Task.isCancelled, self.sessionToken == gen else {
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

      await self.deliver(FinalText(
        raw: rawText, final: finalText, prep: prep, polishError: polished.error, provider: providerDisplay,
        polishMode: finalMode, durationMs: elapsedMs, audioDurationMs: stopRes.audioDurationMs, usage: usage,
        triggeredByFn: triggeredByFn, targetPID: targetPID, targetBundle: targetBundle,
        hadInlineMarked: hadInlineMarked), session: gen)
    }
  }

  func cancelActiveSession() {
    if isRecordingSessionActive || isProcessing { diagnostics?.record(.voiceCancel) }
    invalidateSession()
    hud.hide()
  }

  // Invalidate ownership before stopping providers. Cancellation and errors
  // must make exactly the same late callbacks inert, regardless of HUD state.
  private func invalidateSession() {
    fragments = nil
    sessionToken = UUID()
    shortcutSession = .idle
    isRecording = false
    isProcessing = false
    resetFocusCheck()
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
    fallback = nil
  }

  private func abortWithError(
    _ message: String,
    title: String = L("听写未完成", "Dictation Failed"),
    fix: FailureFix? = nil,
    autoDismissSeconds: TimeInterval = 4.5
  ) {
    invalidateSession()
    showFailure(message, title: title, fix: fix, autoDismissSeconds: autoDismissSeconds)
  }

  /// The setting that fixes a failure. Clicking the failure card opens it.
  enum FailureFix { case microphoneAccess, microphone, recognition }

  /// Where each fix lives; nil is the microphone pane of System Settings. Pages move here, not at the failures.
  private static func page(for fix: FailureFix) -> StudioPage? {
    switch fix {
    case .microphoneAccess: nil
    case .microphone, .recognition: .recognition
    }
  }

  /// Every failure card goes through here. The message says what happened and what to do next.
  /// When a setting fixes it, the card names the setting and opens it when clicked.
  private func showFailure(_ message: String, title: String = L("听写未完成", "Dictation Failed"),
                           fix: FailureFix? = nil, autoDismissSeconds: TimeInterval = 4.5) {
    let hint = fix.map { fix in
      Self.page(for: fix).map { L("点按打开“\($0.label)”", "Click to open \($0.label)") }
        ?? L("点按打开系统设置", "Click to open System Settings")
    }
    let card = hud.showFallback(text: message, title: title, hint: hint, isError: true, clickable: fix != nil,
                                placement: settings.hudScreenPlacement,
                                autoDismissSeconds: fix == nil ? autoDismissSeconds : 8)
    failureFix = fix.map { (card, $0) }
  }

  private func openFix(card: UUID) {
    guard let shown = failureFix, shown.card == card else { return }
    failureFix = nil
    hud.hideIfFallback(id: card)
    if let page = Self.page(for: shown.fix) { onRequestOpenPage?(page) } else { SystemLinks.openMicrophonePrivacy() }
  }

  private func canRetryInsert(reason: String, bundleID: String, pid: pid_t) -> Bool {
    guard !bundleID.isEmpty else { return false }
    switch reason {
    case "focus_changed", "no_client", "bridge_timeout", "non_editable": break
    default: return false
    }
    #if MOMONGA_TESTS
    return testPrepareRetry != nil
    #else
    if pid > 0 {
      guard let app = NSRunningApplication(processIdentifier: pid),
            !app.isTerminated,
            app.bundleIdentifier == bundleID else { return false }
    }
    return true
    #endif
  }

  private func recordFallback(_ reason: String, retry: Bool = false) {
    guard reason != "secure_input", let diagnostics else { return }
    if reason == "insert_unconfirmed" { diagnostics.record(.receiptUncertain) }
    // An interrupted draft already has a device or recognition report from its source.
    if retry { diagnostics.record(.insertionFailure(reason)) }
    else if reason != "incomplete" { diagnostics.capture(.insertionFailure(reason), target: sessionTargetBundle) }
    diagnostics.record(.voiceFallback)
  }

  private typealias DeliveryFailure = (reason: String, detail: String?)

  private func saveTranscript(
    raw: String,
    final: String,
    prep: IMKPrepareResult,
    failure: DeliveryFailure?,
    polishError: String?,
    provider: String,
    polishMode: PolishMode,
    durationMs: Int,
    audioDurationMs: Int,
    usage: UsageMetrics?,
    triggeredByFn: Bool = false
  ) {
    if let failure {
      // An interruption is not an insertion fault.
      if failure.reason == "interrupted" { diagnostics?.record(.voiceFallback) } else { recordFallback(failure.reason) }
    }
    let name = failure == nil ? prep.frontAppName : sessionTargetName
    let bundle = failure == nil ? prep.frontApp : sessionTargetBundle
    let record = DictationRecord(
      rawText: raw, finalText: final, appName: name.isEmpty ? bundle : name, appBundleID: bundle,
      delivered: failure == nil, failReason: failure?.reason, failDetail: failure?.detail,
      polishError: polishError, providerName: provider, polishMode: polishMode,
      durationMs: durationMs, audioDurationMs: audioDurationMs, usage: usage
    )
    appendHistory(record)
    guard let reason = failure?.reason else { return }

    // The editor may have accepted the text. Leave both the field and clipboard alone.
    let copied = settings.autoCopyOnFallback && !["incomplete", "insert_unconfirmed", "interrupted"].contains(reason)
      && copyText(final)
    let fnHint: String? = (triggeredByFn && (reason == "focus_changed" || reason == "no_client") && Self.fnUsage() != 0)
      ? L(
        "提示：检测到 Fn / 🌐 键仍绑定了系统功能，请在“系统设置 › 键盘”中将“按下 🌐 键时”设为“不执行任何操作”。",
        "Tip: Your Fn / 🌐 key is assigned to a macOS action. Set System Settings › Keyboard › Press 🌐 key to “Do Nothing”."
      )
      : nil

    let draft = Draft(text: final, prep: prep, recordID: record.id, alreadyCopied: copied)
    presentDraft(draft, reason: reason, hint: fnHint)
  }

  private func presentDraft(_ draft: Draft, reason: String, hint: String? = nil) {
    let prep = draft.prep
    let canRetry = prep.pid == sessionTargetPID && prep.frontApp == sessionTargetBundle
      && canRetryInsert(reason: reason, bundleID: prep.frontApp, pid: prep.pid)
    let id = hud.showFallback(
      text: draft.text,
      title: Self.draftTitle(reason: reason, copied: draft.alreadyCopied),
      hint: hint,
      canRetryInsert: canRetry,
      alreadyCopied: draft.alreadyCopied,
      placement: settings.hudScreenPlacement
    )
    fallback = (id, canRetry ? draft : nil)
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
  enum ColdWake: Equatable {
    case ready(previous: String, selected: String)
    case interrupted
  }

  private func prepareWithColdBoot(
    switchNow: Bool, expectedPID: pid_t, valid: @MainActor () -> Bool
  ) async -> IMKPrepareResult {
    let first = await imkBridge.prepare(switchNow: switchNow, useDictationPanel: dictationPanel.canRelay,
                                        expectedPID: expectedPID, recordingStarted: sessionStartUptime)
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
      prepare: {
        await self.imkBridge.prepare(switchNow: switchNow, useDictationPanel: self.dictationPanel.canRelay,
                                     expectedPID: expectedPID, fallbackPreviousSource: $0,
                                     recordingStarted: self.sessionStartUptime)
      },
      current: Self.currentTISInputSourceID, restoreSource: { Self.selectTISInputSource(id: $0) },
      restoreSession: imkBridge.restore, sourceChanged: {
        // A manual switch also invalidates a later automatic retry at commit.
        if phase == .coldOnly, self.retryCommitTask == nil, valid() { self.sessionWorkspaceSwitched = true }
      })
  }

  /// Until IMK accepts ownership, restore only the exact source borrowed by this wake.
  static func retryPrepare(
    _ phase: RetryPhase, reason: String, detail: String?, valid: @MainActor () -> Bool,
    wake: @MainActor () async -> ColdWake?, wait: @MainActor () async -> Void, prepare: @MainActor (String?) async -> IMKPrepareResult,
    current: () -> String?, restoreSource: (String) -> Void, restoreSession: (IMKPrepareResult) -> Void,
    sourceChanged: () -> Void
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
    var previous: String?
    switch source {
    case .interrupted:
      sourceChanged()
      return nil
    case let .ready(original, selected):
      guard current() == selected else { sourceChanged(); return nil }
      if original != selected { previous = original }
    case nil: break
    }
    guard !Task.isCancelled, valid() else {
      if let previous { restoreSource(previous) }
      return nil
    }
    let result = await prepare(previous)
    if case let .ready(original, selected) = source {
      let active = current()
      if active == selected {
        if !result.ok, let previous { restoreSource(previous) }
      } else if result.ok || active != original {
        // A rejected prepare may have already restored the original keyboard.
        if result.ok { restoreSession(result) }
        sourceChanged()
        return result.reason == "secure_input" && !Task.isCancelled ? result : nil
      }
    }
    if result.reason == "secure_input" && !Task.isCancelled { return result }
    guard !Task.isCancelled, valid() else {
      if result.ok { restoreSession(result) }
      return nil
    }
    return result
  }

  /// Wakes a cold-booted `MomongaIME` strictly via `TISSelectInputSource` (letting `imklaunchagent`
  /// spawn the input method without `open -g`), waits up to 1.5s for the IPC socket, and returns the
  /// original and borrowed IDs so `prepare(...)` can transfer ownership to the session.
  private func wakeIMEViaTISIfColdBoot(expectedPID: pid_t) async -> ColdWake? {
    await Self.wakeInputMethod(
      valid: { expectedPID > 0 && !IsSecureEventInputEnabled() &&
        NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID },
      installed: { RimeConfigManager.shared.imkInstallState() == .ready },
      running: { RimeConfigManager.shared.inputMethodPID() != nil },
      socketReady: Self.isIMKSocketPresent, current: Self.currentTISInputSourceID,
      select: Self.selectEnabledMomongaInputSource, alternate: Self.selectAlternateInputSource,
      restore: { Self.selectTISInputSource(id: $0) }, now: { ProcessInfo.processInfo.systemUptime },
      wait: { try? await Task.sleep(for: .milliseconds($0)) })
  }

  static func wakeInputMethod(
    valid: () -> Bool, installed: () -> Bool, running: () -> Bool, socketReady: () -> Bool,
    current: () -> String?, select: (String) -> String?, alternate: (String) -> String?, restore: (String) -> Void,
    now: () -> TimeInterval, wait: @MainActor (Int) async -> Void
  ) async -> ColdWake? {
    guard !Task.isCancelled, valid(), !running(), installed() else { return nil }
    guard let previous = current(), !previous.isEmpty, var selected = select(previous) else { return nil }
    let start = now()
    var nudged = false
    while !Task.isCancelled && valid() {
      let elapsed = now() - start
      if running() && socketReady() {
        if elapsed < 1.5 { await wait(30) }
        guard !Task.isCancelled, valid(), running(), socketReady() else { break }
        guard current() == selected else { return .interrupted }
        return .ready(previous: previous, selected: selected)
      }
      guard elapsed < 1.5 else { break }
      // Reselecting the active variant can be a no-op. Nudge through an alternate only once.
      if !nudged, selected == previous, !running(), elapsed >= 0.20 {
        nudged = true
        if let alt = alternate(previous) {
          selected = alt
          if !alt.hasPrefix(Self.momongaInputSourcePrefix) {
            await wait(60)
            guard current() == selected else { return .interrupted }
            guard !Task.isCancelled, valid(), let reselected = select(previous) else { break }
            selected = reselected
          }
        }
      }
      await wait(50)
      guard current() == selected else { return .interrupted }
    }
    guard current() == selected else { return .interrupted }
    if previous != selected { restore(previous) }
    return nil
  }

  /// What a finished utterance hands to delivery: the final text, the field the session prepared
  /// and what its history record needs.
  struct FinalText {
    let raw: String
    let final: String
    let prep: IMKPrepareResult
    let polishError: String?
    let provider: String
    let polishMode: PolishMode
    let durationMs: Int
    let audioDurationMs: Int
    let usage: UsageMetrics
    let triggeredByFn: Bool
    let targetPID: pid_t
    let targetBundle: String
    /// The live preview was marked text in the field, so a failed commit may have left part of it.
    let hadInlineMarked: Bool
  }

  /// Delivery takes the session's final text. It inserts it into the prepared field, retries once
  /// when nothing was inserted, and records the outcome; a draft card covers every failure.
  private func deliver(_ text: FinalText, session gen: UUID) async {
    let prep = text.prep, finalText = text.final, hadInlineMarked = text.hadInlineMarked
    let targetPID = text.targetPID, targetBundle = text.targetBundle
    @MainActor func canRetry() -> Bool {
      guard self.sessionToken == gen, !self.sessionWorkspaceSwitched,
            targetPID > 0, !targetBundle.isEmpty, !self.audioGate.blockIfSecure(),
            let front = NSWorkspace.shared.frontmostApplication else { return false }
      return front.processIdentifier == targetPID && front.bundleIdentifier == targetBundle
    }

    var effectiveCommitPrep = prep
    @MainActor func finish(_ failure: DeliveryFailure?) {
      self.saveTranscript(
        raw: text.raw, final: finalText, prep: effectiveCommitPrep, failure: failure,
        polishError: text.polishError, provider: text.provider,
        polishMode: text.polishMode, durationMs: text.durationMs,
        audioDurationMs: text.audioDurationMs, usage: text.usage, triggeredByFn: text.triggeredByFn)
    }

    if self.interruptedToken == gen {
      self.imkBridge.restore(prep)
      finish(("interrupted", nil))
      return
    }

    if !prep.ok {
      let retry = await self.retryPrepare(.beforeCommit, reason: prep.reason, detail: prep.reasonDetail,
                                         expectedPID: targetPID, valid: canRetry)
      guard !Task.isCancelled, self.sessionToken == gen else {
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
    let switched = self.sessionWorkspaceSwitched || effectiveCommitPrep.pid != targetPID || effectiveCommitPrep.frontApp != targetBundle
    guard effectiveCommitPrep.ok, !switched else {
      if effectiveCommitPrep.ok { self.imkBridge.restore(effectiveCommitPrep) }
      // An editor can commit a prefix on resign. A best-effort restore
      // does not establish that the original field is now empty.
      let lostTarget = hadInlineMarked ? "insert_unconfirmed" : "focus_changed"
      finish(switched ? (lostTarget, "workspace_switched")
                      : (effectiveCommitPrep.reason, effectiveCommitPrep.reasonDetail))
      return
    }

    var commitRes = await self.imkBridge.commit(text: finalText, prep: effectiveCommitPrep)
    guard !Task.isCancelled, self.sessionToken == gen else { return }

    guard !self.abortIfSecure(reason: commitRes.reason) else { return }

    // Only retry a guaranteed non-insertion once, with an uninterrupted target.
    if !commitRes.ok {
      let retry = await self.retryPrepare(hadInlineMarked ? .afterInlineCommit : .afterCommit,
                                         reason: commitRes.reason, detail: commitRes.reasonDetail,
                                         expectedPID: targetPID, valid: canRetry)
      guard !Task.isCancelled, self.sessionToken == gen else {
        if let retry { self.imkBridge.restore(retry) }
        return
      }
      if let retry, retry.ok {
        self.inFlightPrep = retry
      }
      guard !self.abortIfSecure(reason: retry?.reason) else { return }
      if let retry, retry.ok {
        self.diagnostics?.record(.voiceRetried)
        effectiveCommitPrep = retry
        commitRes = await self.imkBridge.commit(text: finalText, prep: retry)
        guard !Task.isCancelled, self.sessionToken == gen else { return }
      }
    }

    guard !self.abortIfSecure(reason: commitRes.reason) else { return }
    finish(commitRes.ok ? nil : (commitRes.reason, commitRes.reasonDetail))
    if commitRes.ok { self.didDeliver(finalText, original: prep, successful: effectiveCommitPrep) }
  }

  private func didDeliver(_ text: String, original: IMKPrepareResult, successful: IMKPrepareResult) {
    diagnostics?.record(.voiceInserted)
    clearFallbackContext()
    let source = original.previousInputSource.isEmpty ? successful.previousInputSource : original.previousInputSource
    if settings.keepTranscriptAfterSwitch, !source.isEmpty, !source.hasPrefix(Self.momongaInputSourcePrefix) {
      hud.showDelivered(text, placement: settings.hudScreenPlacement)
    } else {
      hud.hide()
    }
  }

  private func clearFallbackContext() {
    fallback = nil
    if !isRecordingSessionActive && !isProcessing && retryCommitTask == nil {
      hotKeyManager.unregisterEscape()
    }
  }

  private func dismissFallbackAndHideHUD(matching fallbackID: UUID? = nil) {
    if let fallbackID, fallback?.id != fallbackID { return }
    clearFallbackContext()
    if let fallbackID {
      hud.hideIfFallback(id: fallbackID)
    } else {
      hud.hide()
    }
  }

  private func startSafetyTimers() {
    stopSafetyTimers()
    let id = sessionToken
    lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime
    // 3-minute hard limit prevents runaway cloud billing or unbounded RAM growth
    maxDurationTimer = Timer.scheduledTimer(withTimeInterval: 180, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.sessionToken == id, self.isRecordingSessionActive else { return }
        self.stopAndCommitSession()
      }
    }
    // Non-streaming providers only return text after finish, including quiet speech.
    silenceWatchTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.sessionToken == id, self.shortcutSession.handsFree,
              ProcessInfo.processInfo.systemUptime - self.lastVoiceActivityUptime >= 30 else { return }
        self.stopAndCommitSession()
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
    // Device loss ends processing before its draft is saved. The recording's
    // privacy choice still applies after the recorder has shut down.
    if !settings.persistHistoryToDisk || settingsAtStart?.persistHistoryToDisk == false {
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
    case .doubao: return DoubaoASRSession(settings: settings, consent: consentAtStart)
    case .dashscopeRealtime: return DashScopeRealtimeASRSession(settings: settings)
    case .openAICompatible: return OpenAICompatibleASRSession(settings: settings, consent: consentAtStart)
    case .qwenMLX: return QwenLocalASRSession(settings: settings)
    case .appleSpeech: return AppleLocalASRSession(settings: settings)
    }
  }

  private static func draftTitle(reason: String, copied: Bool) -> String {
    switch reason {
    case "insert_unconfirmed": return L("请先检查输入框，未填入再复制", "Check the field before copying")
    case "incomplete": return L("识别中断，可复制草稿", "Recognition stopped · Copy draft")
    case "interrupted": return L("听写被打断，可复制下方文字", "Dictation interrupted · Copy the text below")
    default: return copied ? L("未能填入，已复制", "Couldn't insert · Copied")
                           : L("未能填入，可复制下方文字", "Couldn't insert · Copy the text below")
    }
  }

  static func friendlyFailureTitle(for reason: String?) -> String {
    switch reason {
    case "insert_unconfirmed": return L("请检查原输入框，确认是否已填入", "Check the original field for your text")
    case "non_editable": return L("当前位置不可输入", "Field Not Editable")
    case "no_client": return L("未找到输入光标", "No Text Cursor")
    case "bridge_timeout": return L("小飞鼠暂未响应", "Momonga Not Responding")
    case "secure_input": return L("安全输入保护", "Secure Input Active")
    default: return L("未能自动填入", "Unable to Insert")
    }
  }
}
