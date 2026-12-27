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
    didSet {
      if oldValue.personalTerms != settings.personalTerms {
        profileSync.localChange()
        learnedTerms.handMadeChanged(settings.personalTerms)
      }
    }
  }
  let learnedTerms = LearnedTermsModel()
  @Published var history: [DictationRecord]
  /// Recordings of dictations that couldn't be recognized, by entry. `keptIDs` lists them for 听写记录.
  private(set) var keptRecordings: KeptRecordings!
  @Published private(set) var keptIDs = Set<UUID>()
  /// Entries being recognized again, with how far the recording has been sent when that takes time.
  struct Retrying: Equatable { var progress: Double? }
  @Published var retrying: [UUID: Retrying] = [:]
  /// Why the last new try of an entry didn't work, until quit.
  @Published var retryNotes: [UUID: String] = [:]
  var retryTasks: [UUID: Task<Void, Never>] = [:]
  /// The entry the bubble is trying again. A new dictation leaves that try to finish in the list.
  var bubbleRetry: UUID?
  /// The card that offers 「再试一次」, its entry, and where the text was meant to go.
  var keptCard: (card: UUID, record: UUID, prep: IMKPrepareResult?)?
  /// The whole recording of the dictation in progress.
  let recordingTape = RecordingTape()
  var sessionHeardVoice = false
  /// The engine failed while the recording went on; what was said is kept when it ends.
  var recognitionLost: Error?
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
      scheduleInputSave()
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
  let rimeConfig: RimeConfigManager
  let setupUpdates: WanxiangUpdateManager?
  private var appearanceSave: Task<Void, Never>?
  @Published var isRecording: Bool = false {
    didSet { keepDisplayAwake(isRecording) }
  }
  @Published var isProcessing: Bool = false
  @Published private(set) var hotKeyConflicts: Set<HotKeySpec> = []
  var preferredHotKey: HotKeySpec {
    settings.hotKeys.first { !hotKeyConflicts.contains($0) } ?? settings.hotKey
  }
  @Published var micAuthStatus: AVAuthorizationStatus
  /// The 小飞鼠听写 palette (`DictationPaletteAccess`): its state, a registration or request being
  /// sent (a moment), whether macOS was asked and its sheet decides, and what the row says.
  @Published private(set) var paletteState = DictationPaletteAccess.State.off
  @Published private(set) var enablingPalette = false
  @Published private(set) var paletteAsked = false
  /// Not the text: the row words it when it is drawn, so a language switch applies (V2.1-PAL-23).
  @Published private(set) var paletteNotAllowed = false
  @Published private(set) var paletteFailure: DictationPaletteAccess.Failure?
  var paletteError: String? { paletteFailure?.message }
  #if MOMONGA_TESTS
  var paletteCatalog = DictationPaletteAccess.Catalog(installed: { true }, enabled: { false },
                                                      register: { 0 }, requestEnable: { 0 }, supported: { true })
  #else
  let paletteCatalog = DictationPaletteAccess.Catalog.live
  #endif

  var onRequestOpen: ((StudioLink) -> Void)?

  let hotKeyManager: HotKeyManager
  let imkBridge: IMKBridgeClient
  let audioRecorder = AudioRecorder()
  let hud = DictationHUDPanel()

  struct StartSessionOutcome {
    let prep: IMKPrepareResult?
    let asr: ASRSession?
    let asrStartError: Error?
  }

  let store: SettingsStore
  private(set) var correctedWords: CorrectedWords!
  @Published private var volatileHistory = Set<UUID>()
  var settingsAtStart: AppSettings?
  private(set) var requestConsent = DictationConsent()
  var consentAtStart = DictationConsent()
  var oauthGenerationAtStart: UUID?
  // One token per utterance, from the shortcut press to the end of processing, and per manual
  // retry. Starting, retrying or cancelling replaces it, so a late callback holding an older
  // token can never touch the current work.
  var sessionToken = UUID()
  // The utterance that sleep, a lock or a user switch interrupted. It ends as a draft.
  var interruptedToken: UUID?
  #if MOMONGA_TESTS
  /// Nil: the input method is running with its socket. False: neither, as on a cold start.
  var testIMESocketPresent: Bool?
  #endif
  // The stand-in microphone the HUD last named.
  var announcedStandIn: String?
  // The failure card on screen that opens its fix when clicked.
  var failureFix: (card: UUID, fix: FailureFix)?
  // Idle display sleep would lock the screen mid-sentence. Held while recording, and only then.
  var displayActivity: NSObjectProtocol?
  /// The developer edition's record of the current dictation, while saving is on.
  var devRecord: DictationArchive?
  var devStopReasonSet: UUID?

  @Published var storageError: String?
  @Published var applyingConfiguration = false
  @Published private(set) var inputIcon: InputIconChoice?
  @Published private(set) var changingIcon = false
  @Published private(set) var iconNeedsRestart = false
  private var pendingTerms: [String]?
  private var pendingReadings = [String: String?]()
  var termWriter: Task<Void, Never>?
  @Published private(set) var termSync: RimeConfigManager.TermSync?

  // Memory-only entries are volatile and never reach the file.
  private func persistHistory() {
    let records = history.filter { !volatileHistory.contains($0.id) }
    if !store.saveHistory(records) {
      storageError = L("无法保存听写记录", "Could not save history")
    }
  }

  /// What the person corrects after a dictation becomes a hint for later ones. Kept beside the
  /// history and, like it, only in memory while history is.
  private func startCorrectedWords() {
    let rime = rimeConfig
    correctedWords = CorrectedWords(
      file: store.appSupportDir.appendingPathComponent("corrected-words.json"),
      keepsFile: { [weak self] in self?.settings.persistHistoryToDisk ?? false },
      lookup: { rime.phraseReadings($0) })
    imkBridge.onCorrections = { [weak self] pieces in
      guard let words = self?.correctedWords else { return }
      Task { await words.learn(pieces) }
    }
  }

  /// Loads the kept recordings that belong to `history` and removes any other file. Tests start
  /// without a history and load it later.
  func startKeptRecordings(reconciling: Bool = true) {
    keptRecordings = KeptRecordings(folder: store.appSupportDir.appendingPathComponent("Recordings", isDirectory: true))
    guard reconciling else { return }
    keptRecordings.reconcile(entries: Set(history.filter(KeptRecordings.canKeep).map(\.id)))
    keptIDs = keptRecordings.ids
  }

  /// Keeps `pcm` for a new entry, on disk only where the entry itself is saved.
  func keepRecording(_ pcm: Data, for id: UUID) {
    let saved = settings.persistHistoryToDisk && settingsAtStart?.persistHistoryToDisk != false
    keptRecordings.keep(pcm, for: id, onDisk: saved)
    if !keptRecordings.isOnDisk(id) { volatileHistory.insert(id) }
    keptIDs = keptRecordings.ids
  }

  /// A recording whose text is there goes.
  func forgetKept(_ id: UUID) {
    keptRecordings.remove(id)
    keptIDs = keptRecordings.ids
  }

  /// Saves a changed entry where it is saved.
  func saveHistoryEntryChange(_ id: UUID) {
    if !volatileHistory.contains(id) { persistHistory() }
  }

  private func forgetRecordings(_ ids: some Sequence<UUID>) {
    for id in ids {
      retryTasks[id]?.cancel()
      retryNotes[id] = nil
    }
    keptRecordings.remove(ids)
    keptIDs = keptRecordings.ids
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
        let readings = pendingReadings
        pendingReadings = [:]
        let result = await rimeConfig.syncTermsToPersonalDict(next, readings: readings)
        if pendingTerms == nil && settings.personalTerms == next { termSync = result }
      }
    }
  }

  func syncTermsNow() async {
    if termWriter == nil { enqueueTerms(settings.personalTerms) }
    await termWriter?.value
  }

  /// The pinyin a word has in the personal dictionary, and whether the user typed it.
  func termReading(_ term: String) -> PersonalDictionary.Reading? {
    rimeConfig.personalReading(for: term)
  }

  /// Saves the pinyin the user typed for a word. Empty text returns the word to the reading
  /// from the dictionaries. Returns false, and says why in `termSync`, when the text can't be a reading.
  @discardableResult
  func setTermReading(_ input: String, for term: String) -> Bool {
    let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let code = typed.isEmpty ? nil : PersonalDictionary.reading(typed, for: term)
    guard typed.isEmpty || code != nil else {
      termSync = .invalidReading
      return false
    }
    pendingReadings.updateValue(code, forKey: term)
    enqueueTerms(settings.personalTerms)
    return true
  }

  let diagnostics: ProductDiagnostics?
  // One Secure Input probe for the stream gate and the HUD copy guard. Tests own the switch,
  // because a locked screen holds Secure Input for the whole login session.
  let secureInput: @Sendable () -> Bool
  let audioGate: AudioStreamGate
  var activeASR: ASRSession?
  var activeStartTask: Task<StartSessionOutcome, Never>?
  var activeProcessingTask: Task<Void, Never>?
  var retryCommitTask: Task<Void, Never>?
  var inFlightProcessingASR: ASRSession?
  var inFlightPrep: IMKPrepareResult?
  var maxDurationTimer: Timer?
  var silenceWatchTimer: Timer?
  /// The session that stopped because nobody was speaking.
  var quietSession: UUID?
  var lastVoiceActivityUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
  var workspaceObservers: [NSObjectProtocol] = []
  let distributedCenter: NotificationCenter
  var distributedObservers: [NSObjectProtocol] = []

  var sessionStartTime: Date = Date()
  var sessionStartUptime: TimeInterval = 0
  /// The palette switch as it was when this dictation started: flipping it during a dictation
  /// applies from the next one, also to a retried prepare (V2.1-PAL-43).
  var sessionUsesPalette = true
  var sessionTargetPID: pid_t = 0
  var sessionTargetBundle: String = ""
  var sessionTargetName = ""
  var sessionWorkspaceSwitched = false
  /// Another app was activated during this dictation (not just a manual input source switch).
  var sessionOtherAppActivated = false
  var sessionTriggeredByFn = false
  var preparedContext: IMKPrepareResult?
  var latestPartialText: String = ""
  var latestPartialSeq: UInt64 = 0
  var reportedPartial = false
  var reportedPreview = false
  var fragments: OSAllocatedUnfairLock<(sequence: UInt64, draft: String)>?
  /// The loudest level of this recording so far, for checking live results off the main actor.
  let loudestLevel = OSAllocatedUnfairLock(initialState: Float(0))
  var lastInlineMarkedText: String = ""
  var inlineMarkedActive = false
  /// Live text went to the field at some point in this dictation, so some may still be there.
  var liveTextShown = false
  enum InlinePreview { case atCursor, deferred, unavailable }
  var inlinePreview: InlinePreview = .atCursor

  struct Draft {
    let text: String
    let prep: IMKPrepareResult
    let recordID: UUID
    let alreadyCopied: Bool
  }
  // Only the current draft card can own a retry. Error cards never can.
  var fallback: (id: UUID, retry: Draft?)?

  var shortcutSession = DictationShortcutSession.idle
  var isRecordingSessionActive: Bool { shortcutSession != .idle }
  var capturingShortcut = false

  var isBusyForRestart: Bool {
    isRecordingSessionActive || isRecording || isProcessing || retryCommitTask != nil ||
      !retryTasks.isEmpty || fallback != nil || applyingConfiguration ||
      termWriter != nil || appearanceSave != nil || inputSaver != nil || capturingShortcut
  }

  #if MOMONGA_TESTS
  var testHUDStyle: CandidateAppearance { hud.viewModel.appearance }
  var testAudioResult: AudioStopResult?
  lazy var testPasteboard = NSPasteboard.withUniqueName()
  var testRejectCopy = false
  var testPrepareRetry: (() -> IMKPrepareResult)?
  /// The prepare of the automatic retry after a failed commit; set, the target counts as in front.
  var testAutomaticRetry: (() -> IMKPrepareResult)?
  var testRetryTask: Task<Void, Never>? { retryCommitTask }
  let testSecureInput = OSAllocatedUnfairLock(initialState: false)
  func testEnterSecureInput() { _ = audioGate.blockIfSecure(reason: "secure_input") }
  /// Stands in for microphone startup and returns the stand-in input, if any. `testPrepared`
  /// counts startups that reached the recognizer and input method, which tests never touch.
  var testStartCapture: (() async -> AudioInputDevice?)?
  var testPrepared = 0
  var testWantsEscape: Bool { hotKeyManager.wantsEscape }
  /// Renders show a key another app holds without registering anything.
  func testHotKeyConflicts(_ keys: Set<HotKeySpec>) { hotKeyConflicts = keys }
  var testKeepsDisplayAwake: Bool { displayActivity != nil }
  /// Tests never read the installed input method, so they name the icon it would show.
  func testShowInputIcon(_ choice: InputIconChoice?) { inputIcon = choice }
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
                           interruption: NSNotification.Name? = nil,
                           engine: ASRProviderKind = .appleSpeech, speech: Data? = nil) async -> HUDViewModel {
    settings.persistHistoryToDisk = retention.first ?? false
    settings.soundFeedbackEnabled = false
    settings.asrProvider = engine
    settings.polishMode = initialPolish
    settingsAtStart = settings
    consentAtStart = requestConsent
    setupCallbacks()
    let (vm, preview) = testBeginPreview(nil, inline: !prep.deferred)
    for persist in retention.dropFirst() { updateSettings { $0.persistHistoryToDisk = persist } }
    observePartials(asr, recording: sessionToken, inline: !prep.deferred, sent: settings.speechContext(prep.context))
    if let speech {
      audioRecorder.onPCMChunk?(speech)
      sessionHeardVoice = true
    }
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
    startCorrectedWords()
    startKeptRecordings(reconciling: false)
    diagnostics?.context = { [weak self] in self?.diagnosticContext(scheme: nil) ?? .init() }
  }

  /// Renders list entries with a kept recording without keeping any.
  func testShowKept(_ ids: Set<UUID>) { keptIDs = ids }

  /// Reads the saved history as a start of the app does.
  func testLoadHistory() {
    history = store.loadHistory()
    startKeptRecordings()
  }

  func testBeginPreview(_ prep: IMKPrepareResult?, inline: Bool) -> (HUDViewModel, (String, UInt64) -> Void) {
    sessionToken = UUID()
    let id = sessionToken
    sessionStartUptime = ProcessInfo.processInfo.systemUptime
    beginRecordingCallbacks(id)
    devBegin(id, key: nil)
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
    let check = SecureInputCheck(momongaIsCurrent: {
      Self.currentTISInputSourceID()?.hasPrefix(Self.momongaInputSourcePrefix) == true
    })
    secureInput = { check.isActive }
    audioGate = AudioStreamGate(isSecureInput: secureInput)
    micAuthStatus = AudioRecorder.authorizationStatus()
    hotKeyManager = HotKeyManager()
    imkBridge = IMKBridgeClient(secureInput: check)
    hotKeyManager.secureInput = {
      IsSecureEventInputEnabled() && MainActor.assumeIsolated {
        Self.currentTISInputSourceID()?.hasPrefix(Self.momongaInputSourcePrefix) != true
      }
    }
    self.rimeConfig = .shared
    var loadedSettings = store.loadSettings()
    let stored = loadedSettings
    loadedSettings.upgradeFrom1x(hasKey: { !KeychainStore.get($0).isEmpty })
    if loadedSettings != stored { store.saveSettings(loadedSettings) }
    L10n.shared.apply(preference: loadedSettings.appLanguage)
    self.settings = loadedSettings
    // Memory-only mode keeps saved entries until the user deletes them, so they always load.
    self.history = store.loadHistory()
    self.hasHistoryCopies = store.hasHistoryCopies
    let snap = rimeConfig.loadSnapshot()
    self.rimeSnapshot = snap
    self.rimeDraft = snap
    hud.applyAppearance(snap.appearance)

    storageError = store.settingsLoadError
    startKeptRecordings()
    setupCallbacks()
    observeSleep(NSWorkspace.shared.notificationCenter)
    observePreviewLoss()
    startCorrectedWords()
    registerConfiguredHotKey()
    profileSync.start()
    learnedTerms.keepCurrent { [weak self] in self?.settings.personalTerms ?? [] }
    diagnostics?.context = { [weak self] in
      self?.diagnosticContext(scheme: WanxiangUpdateManager.shared.activeScheme) ?? .init()
    }
  }

  private func diagnosticContext(scheme: PinyinScheme?) -> DiagnosticReport.Context {
    let busy = isRecording || isProcessing
    return .init(scheme: scheme, recording: isRecording, processing: isProcessing,
                 settings: busy ? settingsAtStart ?? settings : settings)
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
    guard cur.shiftLAction == def.shiftLAction,
          cur.shiftRAction == def.shiftRAction,
          cur.capsLockAction == def.capsLockAction,
          cur.fuzzyPinyin == def.fuzzyPinyin,
          cur.asciiPunctuation == def.asciiPunctuation,
          cur.fullShape == def.fullShape,
          cur.pinyinLayout == def.pinyinLayout,
          cur.traditional == def.traditional,
          cur.asciiModeApps == def.asciiModeApps else {
      return false
    }
    switch cur.target {
    case .scheme(.wanxiang):
      return cur.emojiEnabled == def.emojiEnabled
        && cur.backtickMiddleDot == def.backtickMiddleDot
        && cur.contextualSuggestions == def.contextualSuggestions
        && cur.enableCorrection == def.enableCorrection
        && cur.contextReorderEnabled == def.contextReorderEnabled
    case .scheme(.ice):
      return cur.emojiEnabled == def.emojiEnabled
        && cur.enableCorrection == def.enableCorrection
    case .bundled, nil:
      return true
    }
  }

  /// Why the row looks again: the page appeared, 小飞鼠 became active, or macOS reported a
  /// change to the enabled input sources.
  enum PaletteRefresh { case appeared, activated, sourcesChanged }

  /// Reads the real state. Coming back to 小飞鼠 with the palette still off after a request means
  /// the sheet was declined, closed or left open; macOS doesn't say which, so the row says so.
  func refreshPalette(_ reason: PaletteRefresh = .appeared) async {
    // The developer edition's log says what each re-check did; the page appearing only while a
    // request is open (V2.1-PAL-37, V2.1-PAL-42).
    let logs = reason != .appeared || paletteAsked
    guard !enablingPalette else {
      if logs { paletteCatalog.log("re-check (\(reason)): skipped, the request is being sent") }
      return
    }
    let state = await DictationPaletteAccess.state(paletteCatalog)
    guard !enablingPalette else {
      if logs { paletteCatalog.log("re-check (\(reason)): \(state), skipped, the request is being sent") }
      return
    }
    let before = paletteState, asked = paletteAsked
    paletteState = state
    if state == .on {
      // 允许 after this row's request turns the switch on, also after an earlier "off".
      if asked { paletteSwitchOn() }
      paletteAsked = false
      paletteNotAllowed = false
      paletteFailure = nil
    } else if paletteAsked && reason == .activated {
      paletteAsked = false
      paletteNotAllowed = true
    }
    if logs {
      let note = paletteNotAllowed ? ", not-allowed note" : paletteAsked ? ", still waiting for Allow" : ""
      paletteCatalog.log("re-check (\(reason)): \(state), asked \(asked); row \(before) → \(state)\(note)")
    }
  }

  /// The person's switch (V2.1-PAL-43) starts on whenever turning the palette on succeeds.
  private func paletteSwitchOn() {
    if !settings.useDictationPalette { updateSettings { $0.useDictationPalette = true } }
  }

  /// Only the settings button calls this, never a dictation: macOS shows its sheet once. The row is
  /// busy only while the request is sent; the answer comes through `refreshPalette`.
  func enablePalette() async {
    guard !enablingPalette, !isRecording, !isProcessing, paletteState != .unsupported else { return }
    paletteFailure = nil
    paletteNotAllowed = false
    enablingPalette = true
    defer { enablingPalette = false }
    do {
      switch try await DictationPaletteAccess.enable(paletteCatalog) {
      case .on:
        paletteState = .on
        paletteAsked = false
        paletteSwitchOn()
      case .asked:
        paletteState = .off
        paletteAsked = true
      }
    } catch let failure as DictationPaletteAccess.Failure {
      paletteAsked = false
      paletteFailure = failure
      paletteState = await DictationPaletteAccess.state(paletteCatalog)
    } catch {
      paletteAsked = false
      paletteState = await DictationPaletteAccess.state(paletteCatalog)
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
    cachedInputDefaults = nil
    let wasClean = !isRimeDraftDirty
    let fresh = rimeConfig.loadSnapshot()
    rimeSnapshot = fresh
    if wasClean { rimeDraft = fresh }
    else { rimeDraft.appearance = fresh.appearance }
  }

  /// The latest input settings change: being saved, in effect, saved for the next
  /// time the input method starts, or not saved (the settings show what is in effect).
  enum InputSaveStatus: Equatable { case saving, applied, deferred, failed }
  @Published private(set) var inputSaveStatus: InputSaveStatus?

  /// A save made elsewhere, such as settings synced from another Mac, shown on 输入 as its own.
  func showInputSave(_ outcome: RimeConfigManager.SaveOutcome) {
    switch outcome {
    case .applied: inputSaveStatus = .applied
    case .deferred: inputSaveStatus = .deferred
    case .failed:
      diagnostics?.capture(.deploymentFailed)
      inputSaveStatus = .failed
    }
  }
  private var inputSaver: Task<Void, Never>?
  private var inputSaveDelay: Task<Void, Never>?

  // Input settings apply as soon as they change. A short pause merges quick edits
  // into one deployment. Edits made during a save are saved right after it.
  private func scheduleInputSave() {
    guard inputSaver == nil, !applyingConfiguration, isRimeDraftDirty else { return }
    let delay = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(300)) }
    inputSaveDelay = delay
    inputSaver = Task { [weak self] in
      await delay.value
      guard let self else { return }
      await saveInputDraft()
    }
  }

  private func saveInputDraft() async {
    defer { inputSaver = nil }
    while isRimeDraftDirty, !applyingConfiguration {
      let submitted = rimeDraft
      inputSaveStatus = .saving
      let outcome = await rimeConfig.save(submitted)
      let fresh = rimeConfig.loadSnapshot()
      rimeSnapshot = fresh
      // Appearance has its own save. Keep it while showing the settings in effect.
      var shown = fresh
      shown.appearance = rimeDraft.appearance
      guard outcome != .failed else {
        diagnostics?.capture(.deploymentFailed)
        rimeDraft = shown
        inputSaveStatus = .failed
        return
      }
      if rimeDraft == submitted { rimeDraft = shown }
      inputSaveStatus = outcome == .deferred ? .deferred : .applied
    }
  }

  /// Saves pending input edits now instead of after the pause. False if they were not saved.
  @discardableResult
  func flushInputSave() async -> Bool {
    scheduleInputSave()
    guard let saver = inputSaver else { return !isRimeDraftDirty }
    inputSaveDelay?.cancel()
    await saver.value
    return inputSaveStatus != .failed && !isRimeDraftDirty
  }

  /// Saves the guide's choices. Its scheme may still be downloading.
  func saveTyping(_ guide: TypingGuideDraft) async -> Bool {
    await flushInputSave()
    guard !applyingConfiguration else { return false }
    let outcome = await rimeConfig.save(guide.applying(to: rimeConfig.snapshot(for: guide.settings.target)))
    let wasClean = !isRimeDraftDirty
    var fresh = rimeConfig.loadSnapshot()
    rimeSnapshot = fresh
    if wasClean {
      fresh.appearance = rimeDraft.appearance
      rimeDraft = fresh
    }
    return outcome != .failed
  }

  /// Asks the running input method to load its files again.
  func reloadInputMethod() async -> Bool {
    await flushInputSave()
    guard !applyingConfiguration, flushAppearance() else { return false }
    applyingConfiguration = true
    defer { applyingConfiguration = false }
    guard await rimeConfig.save(rimeDraft) == .applied else {
      diagnostics?.capture(.deploymentFailed)
      return false
    }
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
    await inputSaver?.value
    let defaults = rimeConfig.inputDefaults(for: rimeDraft.target)
    guard await rimeConfig.saveAndReload(defaults, resetting: .inputMethod) else { return false }
    rimeSnapshot = rimeConfig.loadSnapshot()
    var fresh = rimeSnapshot
    fresh.appearance = rimeDraft.appearance
    rimeDraft = fresh
    return true
  }

  func reloadSettingsFromDisk() {
    let loaded = store.loadSettings()
    if let error = store.settingsLoadError {
      storageError = error
      return
    }
    L10n.shared.apply(preference: loaded.appLanguage)
    cancelActiveSession()
    requestConsent.revoke(vocabulary: true, polish: true, context: true)
    termSync = nil
    settings = loaded
    // Typing gets the loaded words too. A file that already has them is left as it is.
    enqueueTerms(settings.personalTerms)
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
    var next = settings
    mutate(&next)
    next.normalizeProviders()
    guard Self.canApplySettings(next, replacing: settings, busy: isRecording || isProcessing) else { return }
    // A grant covers the services shown when it was given: none left, or a new one, takes it back.
    let recipients = next.dictionaryRecipients
    if settings.allowCloudVocabulary, recipients.isEmpty || !recipients.isSubset(of: settings.dictionaryRecipients) {
      next.allowCloudVocabulary = false
    }
    // Sharing the learned words again needs its own consent again.
    if !next.allowCloudVocabulary { next.allowCloudLearnedWords = false }
    // The text before the cursor has its own services: Doubao takes it only without shared words.
    let readers = next.cursorContextRecipients
    if settings.allowCursorContext, readers.isEmpty || !readers.isSubset(of: settings.cursorContextRecipients) {
      next.allowCursorContext = false
    }
    let disabled = oldEnabled && !next.dictationEnabled
    requestConsent.revoke(
      vocabulary: disabled || (settings.allowCloudVocabulary && (!next.allowCloudVocabulary || oldTerms != next.personalTerms
        || (settings.allowCloudLearnedWords && !next.allowCloudLearnedWords))),
      polish: disabled || next.polishMode != settings.polishMode || next.llmProvider != settings.llmProvider ||
        next.effectiveLLMBaseURL != settings.effectiveLLMBaseURL || next.openAIAuthMode != settings.openAIAuthMode,
      context: disabled || (settings.allowCursorContext && !next.allowCursorContext)
    )
    if oldEnabled && !next.dictationEnabled {
      cancelActiveSession()
      for task in retryTasks.values { task.cancel() }
    }
    next.saveCurrentPolishModeProfile()
    guard store.saveSettings(next) else {
      storageError = L("无法保存设置，请检查文件权限", "Could not save settings. Check file permissions.")
      devLog("failure", storageError ?? "")
      return
    }
    if DeveloperArchive.shared.isOn, let changes = DeveloperEnvironment.changes(from: settings, to: next) {
      devLog("settings", changes)
    }
    settings = next
    if !settings.keepUnconfirmedTranscript, case .delivered = hud.viewModel.state { hud.hide() }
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
    if !oldPersist && settings.persistHistoryToDisk { correctedWords.save() }
  }

  @discardableResult
  func setHotKeys(_ keys: [HotKeySpec]) -> Bool {
    guard !isRecordingSessionActive, !keys.isEmpty, keys.allSatisfy(\.isWellFormed),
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
    devLog("shortcut", "registered \(settings.hotKeys.map(\.displayString)) conflicts \(hotKeyConflicts.map(\.displayString))")
  }

  func requestMicrophonePermission() async {
    _ = await AudioRecorder.requestPermission()
    micAuthStatus = AudioRecorder.authorizationStatus()
  }

  func deleteRecord(_ record: DictationRecord) {
    let saved = !volatileHistory.contains(record.id)
    history.removeAll { $0.id == record.id }
    DeveloperArchive.shared.delete(ids: [record.id])
    if settings.persistHistoryToDisk || saved {
      persistHistory()
    }
    forgetRecordings([record.id])
  }

  func clearHistory() {
    DeveloperArchive.shared.deleteDictations()
    forgetRecordings(history.map(\.id))
    keptRecordings.removeAll()
    keptIDs = []
    history.removeAll()
    volatileHistory.removeAll()
    correctedWords.clear()
    clearHistoryFile()
  }

  /// Entries saved on this Mac. Memory-only mode keeps them until the user deletes them.
  var savedHistoryCount: Int { history.count { !volatileHistory.contains($0.id) } }

  /// Deletes the saved file and its recovery copies. The entries stay listed until quit.
  func deleteSavedHistory() {
    DeveloperArchive.shared.deleteDictations()
    volatileHistory.formUnion(history.map(\.id))
    keptRecordings.moveToMemory()
    correctedWords.deleteFile()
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

  /// Adds each line of `text` as a word, skipping words already listed. Returns how many were added.
  @discardableResult
  func addPersonalTerms(_ text: String) -> Int {
    var known = Set(settings.dictationTerms().map { $0.lowercased() })
    let added = text.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && known.insert($0.lowercased()).inserted }
    // `updateSettings` syncs the words to the Pinyin personal dictionary.
    if !added.isEmpty { updateSettings { $0.personalTerms += added } }
    return added.count
  }

  @discardableResult
  func addPersonalTerm(_ rawTerm: String) -> Bool {
    addPersonalTerms(rawTerm) > 0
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
    DeveloperArchive.shared.amend(id: recordID, action: "restored_original")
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
    DeveloperArchive.shared.amend(id: recordID, action: "polished_again",
                                  ["mode": mode.rawValue, "text": res.text, "error": res.error ?? ""])
    if let freshIdx = history.firstIndex(where: { $0.id == recordID }) {
      if let err = res.error {
        history[freshIdx].polishError = err
      } else {
        history[freshIdx].finalText = res.text
        history[freshIdx].polishMode = mode
        history[freshIdx].polishError = nil
      }
      if res.usedLLM { UsageStats.shared.recordPolish(service: effectiveSettings.polishServiceChoice.id) }
      if settings.persistHistoryToDisk {
        persistHistory()
      }
    }
    return res.error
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
    guard let ctx = fallback?.retry else { return }
    insertAgain(ctx)
  }

  /// 「重新填入」: the same app and field get the text, otherwise the card offers it to copy.
  func insertAgain(_ ctx: Draft, label: String = L("重新填入…", "Retrying…")) {
    let bundleID = ctx.prep.frontApp
    let expectedPID = ctx.prep.pid
    let text = ctx.text
    let recordID = ctx.recordID

    fallback = nil
    hotKeyManager.unregisterEscape()
    hud.showPolishing(label: label, placement: settings.hudScreenPlacement)
    retryCommitTask?.cancel()
    sessionToken = UUID()
    // A new attempt: the palette switch as it is now.
    sessionUsesPalette = settings.useDictationPalette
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
        res = await self.imkBridge.commit(text: text, prep: prep, explicitRetry: true)
      } else {
        self.imkBridge.restore(prep)
        res = IMKCommitResult(
          ok: false,
          reason: prep.ok ? "focus_changed" : prep.reason,
          reasonDetail: prep.ok ? "retry_target_mismatch" : prep.reasonDetail
        )
      }
      guard current() else {
        if !res.ok { self.imkBridge.restore(prep) }
        return
      }
      guard !self.abortIfSecure(reason: res.reason) else { return }
      var outcome: [String: Any] = ["ok": res.ok, "reason": res.reason]
      if let other = res.otherClient { outcome["otherClient"] = other }
      DeveloperArchive.shared.amend(id: recordID, action: "inserted_again", outcome)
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
          audioDurationMs: old.audioDurationMs
        )
        self.persistHistory()
      }
      if res.ok {
        self.didDeliver(text, receipt: res.reason)
      } else {
        self.recordFallback(res.reason, retry: true)
        // The replacement card judges the failure the same way as the first one.
        self.presentDraft(ctx, reason: res.reason, detail: res.reasonDetail,
                          retryHint: Self.noClientHint(reason: res.reason, detail: res.reasonDetail))
      }
    }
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

  typealias DeliveryFailure = (reason: String, detail: String?)

  func saveTranscript(
    raw: String,
    final: String,
    prep: IMKPrepareResult,
    failure: DeliveryFailure?,
    polishError: String?,
    provider: String,
    polishMode: PolishMode,
    durationMs: Int,
    audioDurationMs: Int,
    triggeredByFn: Bool = false,
    recording: Data? = nil
  ) {
    if let failure {
      // An interruption is not an insertion fault.
      if failure.reason == "interrupted" { diagnostics?.record(.voiceFallback) } else { recordFallback(failure.reason) }
    }
    let name = failure == nil ? prep.frontAppName : sessionTargetName
    let bundle = failure == nil ? prep.frontApp : sessionTargetBundle
    let record = DictationRecord(
      id: devRecord?.id ?? UUID(), rawText: raw, finalText: final, appName: name.isEmpty ? bundle : name, appBundleID: bundle,
      delivered: failure == nil, failReason: failure?.reason, failDetail: failure?.detail,
      polishError: polishError, providerName: provider, polishMode: polishMode,
      durationMs: durationMs, audioDurationMs: audioDurationMs
    )
    // The recording is written before the entry, so neither is ever left without the other.
    if let recording { keepRecording(recording, for: record.id) }
    appendHistoryEntry(record)
    devRecord?.merge("polish", ["mode": polishMode.rawValue])
    if let polishError { devRecord?.merge("polish", ["error": polishError]) }
    var outcome: [String: Any] = ["final_text": final, "inserted": failure == nil, "app": name, "bundle_id": bundle]
    if let failure {
      outcome["reason"] = failure.reason
      outcome["detail"] = failure.detail
    }
    devFinish(failure == nil ? "delivered" : "not_delivered", outcome)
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
    presentDraft(draft, reason: reason, detail: failure?.detail, hint: fnHint,
                 retryHint: Self.noClientHint(reason: reason, detail: failure?.detail),
                 retriesRecognition: recording != nil)
  }

  /// macOS gave 小飞鼠 no usable field, whichever source the dictation started from. Sometimes the
  /// system keeps the field on another source while 小飞鼠 is reported selected, and no program can
  /// see it. Choosing 小飞鼠 in the input menu again ends that (measured 30/30); a click alone
  /// doesn't. Another app in front, a secure field or leaving keep their own endings.
  static func noClientHint(reason: String, detail: String?) -> String? {
    let noField = reason == "no_client"
      || ((detail == "activation_timeout" || detail == "activation_tries")
          && (reason == "non_editable" || reason == "focus_changed"))
    return noField ? noClientHint : nil
  }

  static var noClientHint: String {
    L("在菜单栏再选一次小飞鼠，点回输入框，按「重新填入」。",
      "Choose Momonga again in the menu-bar input menu, click the text field, then Retry Insert.")
  }

  /// `retryHint` points to 重新填入, so it shows only with that button.
  private func presentDraft(_ draft: Draft, reason: String, detail: String?, hint: String? = nil, retryHint: String? = nil,
                            retriesRecognition: Bool = false) {
    let prep = draft.prep
    let canRetry = prep.pid == sessionTargetPID && prep.frontApp == sessionTargetBundle
      && canRetryInsert(reason: reason, bundleID: prep.frontApp, pid: prep.pid)
    let id = hud.showFallback(
      text: draft.text,
      title: Self.draftTitle(reason: reason, detail: detail, copied: draft.alreadyCopied),
      hint: hint ?? (canRetry && !retriesRecognition ? retryHint : nil),
      canRetryInsert: canRetry && !retriesRecognition,
      retriesRecognition: retriesRecognition,
      alreadyCopied: draft.alreadyCopied,
      placement: settings.hudScreenPlacement
    )
    fallback = (id, canRetry && !retriesRecognition ? draft : nil)
    if retriesRecognition { keptCard = (id, draft.recordID, prep) }
  }

  // MARK: - Cold-Boot IME Wake & Transient Recovery Helpers

  private static let momongaInputSourcePrefix = "app.momonga.inputmethod.Momonga."

  private static func isSocketConnectFailure(_ detail: String?) -> Bool {
    detail == "connect_enoent" || detail == "connect_econnrefused"
  }

  /// After live text at the cursor, a field that stopped answering or a focus change we did not
  /// cause can have kept that text: editors commit a composition when their focus moves, and
  /// moving focus inside a web page tells the input method nothing. The person checks the field
  /// first, and 重新填入 is not offered, so the text is never put in twice. When a key ended the
  /// dictation, the input method itself took the live text away, so nothing is there; so did the
  /// palette when it confirms it removed its live text after other input (V2.1-PAL-34).
  static func afterLiveText(_ failure: DeliveryFailure?, hadInlineMarked: Bool) -> DeliveryFailure? {
    guard hadInlineMarked, let failure, failure.reason == "non_editable" || failure.reason == "focus_changed",
          failure.detail != "focus_lost_key_interrupt", failure.detail != "palette_other_input" else { return failure }
    return ("insert_unconfirmed", failure.detail)
  }

  /// What the card says after an app switch with live text: the palette's answer to the restore
  /// names it. Any other answer (the ordinary path's) leaves `otherwise`.
  static func afterRestore(_ reply: IMKReply, otherwise: String) -> String {
    if reply.ok && reply.reason == "draft_cleared" { return "focus_changed" }
    if reply.reason == "draft_left" { return "draft_left" }
    return otherwise
  }

  private static func isGuaranteedNonInsertedTransient(reason: String, detail: String?) -> Bool {
    // The input method already tried several times; one more series would only double the wait.
    if reason == "no_client" { return detail != "activation_tries" }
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

  /// The input method's rule for a source this app borrowed on a cold start: with switching back
  /// off, 小飞鼠 stays selected.
  private func restoreBorrowedSource(_ id: String) {
    guard settings.switchBackAfterDictation || id.hasPrefix(Self.momongaInputSourcePrefix) else { return }
    Self.selectTISInputSource(id: id)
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

  static func wakesFirst(socketPresent: Bool, running: Bool) -> Bool { !socketPresent && !running }

  private func imeSocketPresent() -> Bool {
    #if MOMONGA_TESTS
    if let present = testIMESocketPresent { return present }
    return true
    #else
    return Self.isIMKSocketPresent()
    #endif
  }

  private func imeRunning() -> Bool {
    #if MOMONGA_TESTS
    return testIMESocketPresent != nil ? false : true
    #else
    return RimeConfigManager.shared.inputMethodPID() != nil
    #endif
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

  func prepareWithColdBoot(
    switchNow: Bool, expectedPID: pid_t, valid: @MainActor () -> Bool
  ) async -> IMKPrepareResult {
    // Not running and no socket: a prepare would spend its 600 ms connect budget on a socket
    // nothing is about to create (VM, 2.0.25: connect_enoent 601-611 ms, then the wake). Wake first.
    if Self.wakesFirst(socketPresent: imeSocketPresent(), running: imeRunning()),
       let woken = await retryPrepare(.coldOnly, reason: "bridge_timeout", detail: "connect_enoent",
                                      expectedPID: expectedPID, switchNow: switchNow, valid: valid) {
      devLog("imk", "woke the input method before the first prepare")
      return woken
    }
    let first = await imkBridge.prepare(switchNow: switchNow, switchBack: settings.switchBackAfterDictation,
                                        usePalette: sessionUsesPalette,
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
        #if MOMONGA_TESTS
        if let automatic = self.testAutomaticRetry {
          let prep = automatic()
          if prep.ok { self.imkBridge.setTestSession(prep) }
          return prep
        }
        #endif
        return await self.imkBridge.prepare(switchNow: switchNow, switchBack: self.settings.switchBackAfterDictation,
                                     usePalette: self.sessionUsesPalette,
                                     expectedPID: expectedPID, fallbackPreviousSource: $0,
                                     recordingStarted: self.sessionStartUptime)
      },
      current: Self.currentTISInputSourceID, restoreSource: { self.restoreBorrowedSource($0) },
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
    case .beforeCommit:
      guard (reason == "no_client" && detail != "activation_tries") || reason == "bridge_timeout" else { return nil }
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

  /// Starts an input method that isn't running, and waits up to 1.5s for its IPC socket. From
  /// another source it is started in the background and the source stays as it is: selected by
  /// code, macOS switches the menu but doesn't start it (0 of 5). When 小飞鼠 is already current,
  /// or can't be started that way, selecting it makes `imklaunchagent` start it, and the original
  /// and borrowed IDs are returned so `prepare(...)` can transfer ownership to the session.
  private func wakeIMEViaTISIfColdBoot(expectedPID: pid_t) async -> ColdWake? {
    await Self.wakeInputMethod(
      valid: { expectedPID > 0 && !self.imkBridge.secureInput.isActive &&
        NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPID },
      installed: { RimeConfigManager.shared.imkInstallState() == .ready },
      running: { RimeConfigManager.shared.inputMethodPID() != nil },
      socketReady: Self.isIMKSocketPresent, current: Self.currentTISInputSourceID,
      launch: Self.launchInputMethod,
      select: Self.selectEnabledMomongaInputSource, alternate: Self.selectAlternateInputSource,
      restore: { self.restoreBorrowedSource($0) }, now: { ProcessInfo.processInfo.systemUptime },
      wait: { try? await Task.sleep(for: .milliseconds($0)) })
  }

  /// Test builds never start the installed input method.
  private static func launchInputMethod() async -> Bool {
    #if MOMONGA_TESTS
    false
    #else
    await InputMethodSetup.Launch.live.start()
    #endif
  }

  static func wakeInputMethod(
    valid: () -> Bool, installed: () -> Bool, running: () -> Bool, socketReady: () -> Bool,
    current: () -> String?, launch: @MainActor () async -> Bool, select: (String) -> String?, alternate: (String) -> String?, restore: (String) -> Void,
    now: () -> TimeInterval, wait: @MainActor (Int) async -> Void
  ) async -> ColdWake? {
    guard !Task.isCancelled, valid(), !running(), installed() else { return nil }
    guard let previous = current(), !previous.isEmpty else { return nil }
    if !previous.hasPrefix(Self.momongaInputSourcePrefix), await launch() {
      let launched = now()
      while !Task.isCancelled, valid(), !socketReady(), now() - launched < 1.5 { await wait(50) }
      guard current() == previous else { return .interrupted }
      return !Task.isCancelled && valid() && running() && socketReady() ? .ready(previous: previous, selected: previous) : nil
    }
    guard !Task.isCancelled, valid() else { return nil }
    guard current() == previous else { return .interrupted }
    guard var selected = select(previous) else { return nil }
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
    /// The line that says why polish failed, when it did.
    var notPolished: String? = nil
    let provider: String
    let polishMode: PolishMode
    let durationMs: Int
    let audioDurationMs: Int
    let triggeredByFn: Bool
    let targetPID: pid_t
    let targetBundle: String
    /// The live preview was marked text in the field, so a failed commit may have left part of it.
    let hadInlineMarked: Bool
  }

  /// Delivery takes the session's final text. It inserts it into the prepared field, retries once
  /// when nothing was inserted, and records the outcome; a draft card covers every failure.
  func deliver(_ text: FinalText, session gen: UUID) async {
    let prep = text.prep, finalText = text.final, hadInlineMarked = text.hadInlineMarked
    let targetPID = text.targetPID, targetBundle = text.targetBundle
    @MainActor func canRetry() -> Bool {
      #if MOMONGA_TESTS
      if self.testAutomaticRetry != nil { return self.sessionToken == gen && !self.sessionWorkspaceSwitched }
      #endif
      guard self.sessionToken == gen, !self.sessionWorkspaceSwitched,
            targetPID > 0, !targetBundle.isEmpty, !self.audioGate.blockIfSecure(),
            let front = NSWorkspace.shared.frontmostApplication else { return false }
      return front.processIdentifier == targetPID && front.bundleIdentifier == targetBundle
    }

    var effectiveCommitPrep = prep
    // The palette said no live text is left in the field.
    var liveTextGone = false
    @MainActor func finish(_ failure: DeliveryFailure?) {
      self.saveTranscript(
        raw: text.raw, final: finalText, prep: effectiveCommitPrep,
        failure: Self.afterLiveText(failure, hadInlineMarked: hadInlineMarked && !liveTextGone),
        polishError: text.polishError, provider: text.provider,
        polishMode: text.polishMode, durationMs: text.durationMs,
        audioDurationMs: text.audioDurationMs, triggeredByFn: text.triggeredByFn)
    }

    if self.interruptedToken == gen {
      guard hadInlineMarked else {
        self.imkBridge.restore(prep)
        finish(("interrupted", nil))
        return
      }
      // V2.1-PAL-27: after live text the palette says whether it could take it back; the card
      // says so when it couldn't (VM, 2.0.28, G6: left 2 of 9 under the plain lock card).
      let restored = await self.imkBridge.restoreReporting(prep)
      guard !Task.isCancelled, self.sessionToken == gen else { return }
      liveTextGone = restored.ok && restored.reason == "draft_cleared"
      finish(("interrupted", restored.reason == "draft_left" ? "draft_left" : nil))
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
    // After the user left and came back, the input method writes only into
    // the field where the dictation started. An editor can keep part of a
    // visible preview when the user leaves, so that field may not be empty.
    let switched = effectiveCommitPrep.pid != targetPID || effectiveCommitPrep.frontApp != targetBundle
      || (self.sessionWorkspaceSwitched && (hadInlineMarked || !effectiveCommitPrep.ok))
    guard effectiveCommitPrep.ok, !switched else {
      var lostTarget = hadInlineMarked ? "insert_unconfirmed" : "focus_changed"
      if effectiveCommitPrep.ok && hadInlineMarked {
        // The palette takes its live text back when it loses the field and says whether it could.
        let restored = await self.imkBridge.restoreReporting(effectiveCommitPrep)
        guard !Task.isCancelled, self.sessionToken == gen else { return }
        lostTarget = Self.afterRestore(restored, otherwise: lostTarget)
        liveTextGone = lostTarget == "focus_changed"
      } else if effectiveCommitPrep.ok {
        self.imkBridge.restore(effectiveCommitPrep)
      }
      // An editor can commit a prefix on resign. Without the palette's answer a best-effort
      // restore does not establish that the original field is now empty.
      // A field that answered from another app shows for certain that the person moved on.
      // So does the palette's answer after another app was activated: it lost that client.
      let otherApp = effectiveCommitPrep.ok
        && (effectiveCommitPrep.pid != targetPID || effectiveCommitPrep.frontApp != targetBundle
            || (lostTarget != "insert_unconfirmed" && hadInlineMarked && self.sessionOtherAppActivated))
      finish(switched ? (lostTarget, otherApp ? "app_switched" : "workspace_switched")
                      : (effectiveCommitPrep.reason, effectiveCommitPrep.reasonDetail))
      return
    }

    self.devRecord?.event("insert_start")
    var commitRes = await self.imkBridge.commit(text: finalText, prep: effectiveCommitPrep)
    self.devRecord?.event("insert_end", ["ok": commitRes.ok, "reason": commitRes.reason, "detail": commitRes.reasonDetail ?? "",
                                             "otherClient": commitRes.otherClient ?? ""])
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
        self.devRecord?.event("insert_retry")
        commitRes = await self.imkBridge.commit(text: finalText, prep: retry)
        self.devRecord?.event("insert_end", ["ok": commitRes.ok, "reason": commitRes.reason, "detail": commitRes.reasonDetail ?? "",
                                             "otherClient": commitRes.otherClient ?? ""])
        guard !Task.isCancelled, self.sessionToken == gen else { return }
      }
    }

    guard !self.abortIfSecure(reason: commitRes.reason) else { return }
    finish(commitRes.ok ? nil : (commitRes.reason, commitRes.reasonDetail))
    if commitRes.ok { self.didDeliver(finalText, receipt: commitRes.reason, notPolished: text.notPolished) }
  }

  private func didDeliver(_ text: String, receipt: String, notPolished: String? = nil) {
    diagnostics?.record(.voiceInserted)
    // The editor did not say whether the text arrived. Nothing shows it is
    // missing, so keep the text one tap away instead of warning.
    let unverified = receipt == "inserted_unverified"
    if unverified { diagnostics?.record(.receiptUncertain) }
    clearFallbackContext()
    // Text that went in needs no bubble, from whichever input source the dictation started.
    if settings.keepUnconfirmedTranscript, unverified {
      hud.showDelivered(text, placement: settings.hudScreenPlacement)
    } else {
      // Raw text after a failed polish could pass for polished text: one line says so.
      if let notPolished { hud.showNotice(notPolished, seconds: 4, outlasting: true) }
      // Why a recording stopped by itself stays for a moment after the text has gone in.
      hud.hide(keepingNotice: true)
    }
  }

  private func clearFallbackContext() {
    fallback = nil
    if !isRecordingSessionActive && !isProcessing && retryCommitTask == nil {
      hotKeyManager.unregisterEscape()
    }
  }

  func dismissFallbackAndHideHUD(matching fallbackID: UUID? = nil) {
    if let fallbackID, fallback?.id != fallbackID { return }
    clearFallbackContext()
    if let fallbackID {
      hud.hideIfFallback(id: fallbackID)
    } else {
      hud.hide()
    }
  }

  func appendHistoryEntry(_ record: DictationRecord) {
    // Device loss ends processing before its draft is saved. The recording's
    // privacy choice still applies after the recorder has shut down.
    if !settings.persistHistoryToDisk || settingsAtStart?.persistHistoryToDisk == false {
      volatileHistory.insert(record.id)
    }
    history.insert(record, at: 0)
    let limit = min(10_000, max(1, settings.maxHistoryCount))
    if history.count > limit {
      forgetRecordings(history.suffix(history.count - limit).map(\.id))
      history.removeLast(history.count - limit)
      volatileHistory.formIntersection(history.map(\.id))
    }
    if settings.persistHistoryToDisk {
      persistHistory()
    }
  }

  /// `context` is the text before the cursor; the session sends it only where `speechContext` allows.
  func makeASRSession(for settings: AppSettings, context: String? = nil, consent: DictationConsent? = nil) -> ASRSession {
    let consent = consent ?? consentAtStart
    switch settings.asrProvider {
    case .doubao: return DoubaoASRSession(settings: settings, consent: consent, context: context)
    case .dashscopeRealtime: return DashScopeRealtimeASRSession(settings: settings)
    case .openAICompatible: return OpenAICompatibleASRSession(settings: settings, consent: consent, context: context)
    case .qwenMLX: return QwenLocalASRSession(settings: settings)
    case .appleSpeech: return AppleLocalASRSession(settings: settings)
    }
  }

  /// The card's title names the cause only where the reason makes it certain; a wrong cause is
  /// worse than none, so anything else keeps the neutral title.
  static func draftTitle(reason: String, detail: String?, copied: Bool) -> String {
    switch (reason, detail) {
    case ("insert_unconfirmed", _):
      return L("无法确认是否已填入，请检查输入框", "Can't confirm insertion. Check the field.")
    // The palette could not take its live text back from the first field.
    case ("draft_left", "app_switched"):
      return L("应用已切换，原输入框可能留有部分文字", "App changed. Some text may remain.")
    case ("draft_left", _):
      return L("未填入，原输入框可能留有部分文字", "Not inserted. Some text may remain.")
    // Sleep, a lock, a closed lid, display sleep or a user switch. `locked_screen`: the palette
    // was activated for the lock screen or screen saver, which never gets the text.
    case ("interrupted", "draft_left"):
      return L("因锁屏或睡眠中断，原输入框可能留有文字", "Sleep or lock. Some text may remain.")
    case ("interrupted", _), ("focus_changed", "locked_screen"):
      return L("听写因锁屏或睡眠中断，文字未填入", "Stopped by sleep or lock. Not inserted.")
    case ("incomplete", "device_disconnected"):
      return L("麦克风已断开，识别未完成", "Microphone disconnected. Incomplete.")
    case ("incomplete", "network_lost"):
      return L("网络中断，识别未完成", "Network lost. Recognition incomplete.")
    case ("incomplete", _):
      return L("识别中断，可复制草稿", "Recognition stopped · Copy draft")
    case ("focus_changed", "front_pid_mismatch"), ("focus_changed", "front_bundle_mismatch"),
         ("focus_changed", "left_app"), ("focus_changed", "expected_pid_mismatch"), ("focus_changed", "app_switched"):
      return L("当前应用已切换，文字未填入", "Active app changed. Text not inserted.")
    case ("focus_changed", "input_source_changed"):
      return L("输入法已切换，文字未填入", "Input source changed. Text not inserted.")
    case ("focus_changed", "focus_lost_key_interrupt"):
      return L("听写被按键中断，文字未填入", "Key press interrupted. Text not inserted.")
    case ("focus_changed", "palette_other_input"):
      return L("听写期间输入框有其他输入，文字未填入", "Other input arrived. Not inserted.")
    case ("non_editable", "no_editable_range"):
      return L("当前位置无法输入，文字未填入", "Can't enter text here. Text not inserted.")
    case ("no_client", _), (_, "activation_timeout"), (_, "activation_tries"):
      return L("未能连接输入框，文字未填入", "Field not reachable. Text not inserted.")
    case ("bridge_timeout", "read_timeout"), ("bridge_timeout", "connect_enoent"), ("bridge_timeout", "connect_econnrefused"):
      return L("输入法未响应，文字未填入", "Input method didn't reply. Not inserted.")
    default:
      return copied ? L("未能填入，已复制", "Couldn't insert · Copied")
                    : L("未能填入，可复制下方文字", "Couldn't insert · Copy the text below")
    }
  }
}
