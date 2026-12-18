import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import Foundation

@MainActor
final class DictationCoordinator: ObservableObject {
  @Published var settings: AppSettings
  @Published var history: [DictationRecord]
  @Published var rimeSnapshot: RimeSettingsSnapshot
  @Published var rimeDraft: RimeSettingsSnapshot
  @Published var isRecording: Bool = false
  @Published var isProcessing: Bool = false
  @Published var hotKeyStatus: OSStatus = noErr
  @Published var micAuthStatus: AVAuthorizationStatus = AudioRecorder.authorizationStatus()

  var onRequestOpenHistory: (() -> Void)?

  private let hotKeyManager = HotKeyManager()
  private let imkBridge = IMKBridgeClient()
  private let audioRecorder = AudioRecorder()
  private let volumeDucker = VolumeDucker()
  private let hud = DictationHUDPanel()

  private struct StartSessionOutcome {
    let prep: IMKPrepareResult?
    let asr: ASRSession?
    let asrStartError: Error?
    let alreadyFlushedPreBuffer: Bool
  }

  /// Thread-safe audio stream bridge shared between AudioRecorder's serial queue and MainActor.
  /// Guarantees zero dropped 200ms tail chunks on rapid key release.
  private final class AudioStreamGate {
    private let lock = NSLock()
    private var accepting = false
    private var readyForStream = false
    private var activeASR: ASRSession?
    private var preBuffer: [Data] = []

    func beginSession() {
      lock.lock()
      accepting = true
      readyForStream = false
      activeASR = nil
      preBuffer.removeAll(keepingCapacity: true)
      lock.unlock()
    }

    func setASR(_ asr: ASRSession) {
      lock.lock()
      activeASR = asr
      lock.unlock()
    }

    func markReadyAndFlush() -> Bool {
      lock.lock()
      guard accepting, let asr = activeASR else {
        lock.unlock()
        return false
      }
      readyForStream = true
      let chunks = preBuffer
      preBuffer.removeAll(keepingCapacity: false)
      lock.unlock()
      for c in chunks {
        asr.sendAudioChunk(c)
      }
      return true
    }

    func ingestChunk(_ chunk: Data) {
      lock.lock()
      guard accepting else {
        lock.unlock()
        return
      }
      if readyForStream, let asr = activeASR {
        lock.unlock()
        asr.sendAudioChunk(chunk)
        return
      }
      if preBuffer.count < 60 {
        preBuffer.append(chunk)
      }
      lock.unlock()
    }

    func stopAndDrainPreBuffer() -> (wasReady: Bool, queued: [Data]) {
      lock.lock()
      accepting = false
      let wasReady = readyForStream
      let queued = preBuffer
      readyForStream = false
      activeASR = nil
      preBuffer.removeAll(keepingCapacity: false)
      lock.unlock()
      return (wasReady, queued)
    }

    func reset() {
      lock.lock()
      accepting = false
      readyForStream = false
      activeASR = nil
      preBuffer.removeAll(keepingCapacity: false)
      lock.unlock()
    }
  }

  private let audioGate = AudioStreamGate()
  private var activeASR: ASRSession?
  private var activeStartTask: Task<StartSessionOutcome, Never>?
  private var activeProcessingTask: Task<Void, Never>?
  private var retryCommitTask: Task<Void, Never>?
  private var inFlightProcessingASR: ASRSession?
  private var inFlightPrep: IMKPrepareResult?
  private var processingGeneration: UInt64 = 0
  private var sessionAborted = false
  private var hasDetectedVoiceActivity = false
  private var maxDurationTimer: Timer?
  private var silenceWatchTimer: Timer?
  private var lastVoiceActivityAt: Date = Date()
  private var sleepObserver: NSObjectProtocol?

  private var sessionStartTime: Date = Date()
  private var hotKeyPressTime: Date?
  private var preparedContext: IMKPrepareResult?
  private var latestPartialText: String = ""
  private var lastInlineMarkedText: String = ""
  private var inlineMarkedActive = false

  private var fallbackText: String = ""
  private var lastFallbackContext: (text: String, prep: IMKPrepareResult, recordID: UUID)?
  private var isFallbackVisible = false

  private var isRecordingSessionActive = false
  private var waitingForSecondTapToStop = false

  init() {
    var loadedSettings = SettingsStore.shared.loadSettings()
    if !loadedSettings.asrProvider.isStreaming && loadedSettings.inlineLivePreview {
      loadedSettings.inlineLivePreview = false
    }
    L10n.shared.apply(preference: loadedSettings.appLanguage)
    self.settings = loadedSettings
    self.history = loadedSettings.persistHistoryToDisk ? SettingsStore.shared.loadHistory() : []
    let snap = RimeConfigManager.shared.loadSnapshot()
    self.rimeSnapshot = snap
    self.rimeDraft = snap

    setupCallbacks()
    observeSleep()
    registerConfiguredHotKey()
  }

  deinit {
    if let obs = sleepObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(obs)
    }
  }

  var isRimeDraftDirty: Bool { rimeDraft != rimeSnapshot }

  func refreshSystemStatus() {
    micAuthStatus = AudioRecorder.authorizationStatus()
    let fresh = RimeConfigManager.shared.loadSnapshot()
    let wasClean = (rimeDraft == rimeSnapshot)
    rimeSnapshot = fresh
    if wasClean { rimeDraft = fresh }
  }

  func revertRimeDraft() {
    rimeDraft = rimeSnapshot
  }

  func deployRimeDraft() -> Bool {
    let ok = RimeConfigManager.shared.saveAndReload(rimeDraft)
    let fresh = RimeConfigManager.shared.loadSnapshot()
    rimeSnapshot = fresh
    rimeDraft = fresh
    return ok
  }

  @discardableResult
  func resetAppearanceToDefaults() -> Bool {
    let def = RimeSettingsSnapshot()
    var target = rimeSnapshot
    target.capsuleEnabled = def.capsuleEnabled
    target.capsulePlacement = def.capsulePlacement
    target.capsuleWidth = def.capsuleWidth
    target.capsuleHeight = def.capsuleHeight
    target.fontFace = def.fontFace
    target.fontPoint = def.fontPoint
    target.pageSize = def.pageSize
    target.capsuleShowChevron = def.capsuleShowChevron
    target.hideMenuStatusIcon = def.hideMenuStatusIcon
    target.hideStatusPopup = def.hideStatusPopup
    let ok = RimeConfigManager.shared.saveAndReload(target)
    let fresh = RimeConfigManager.shared.loadSnapshot()
    rimeSnapshot = fresh
    // Reset only appearance fields in rimeDraft so unsaved Pinyin & Keys edits are preserved.
    rimeDraft.capsuleEnabled = fresh.capsuleEnabled
    rimeDraft.capsulePlacement = fresh.capsulePlacement
    rimeDraft.capsuleWidth = fresh.capsuleWidth
    rimeDraft.capsuleHeight = fresh.capsuleHeight
    rimeDraft.fontFace = fresh.fontFace
    rimeDraft.fontPoint = fresh.fontPoint
    rimeDraft.pageSize = fresh.pageSize
    rimeDraft.capsuleShowChevron = fresh.capsuleShowChevron
    rimeDraft.hideMenuStatusIcon = fresh.hideMenuStatusIcon
    rimeDraft.hideStatusPopup = fresh.hideStatusPopup
    return ok
  }

  @discardableResult
  func resetInputMethodToDefaults() -> Bool {
    let def = RimeSettingsSnapshot()
    var target = rimeSnapshot
    target.shiftLAction = def.shiftLAction
    target.shiftRAction = def.shiftRAction
    target.capsLockAction = def.capsLockAction
    target.pagingKeyPreset = def.pagingKeyPreset
    target.emojiEnabled = def.emojiEnabled
    target.backtickMiddleDot = def.backtickMiddleDot
    target.contextualSuggestions = def.contextualSuggestions
    target.enableCorrection = def.enableCorrection
    target.contextReorderEnabled = def.contextReorderEnabled
    target.userDictGuardMinCommits = def.userDictGuardMinCommits
    target.asciiModeApps = def.asciiModeApps
    let ok = RimeConfigManager.shared.saveAndReload(target)
    let fresh = RimeConfigManager.shared.loadSnapshot()
    rimeSnapshot = fresh
    // Reset only Pinyin & Keys fields in rimeDraft so unsaved Appearance edits are preserved.
    rimeDraft.shiftLAction = fresh.shiftLAction
    rimeDraft.shiftRAction = fresh.shiftRAction
    rimeDraft.capsLockAction = fresh.capsLockAction
    rimeDraft.pagingKeyPreset = fresh.pagingKeyPreset
    rimeDraft.emojiEnabled = fresh.emojiEnabled
    rimeDraft.backtickMiddleDot = fresh.backtickMiddleDot
    rimeDraft.contextualSuggestions = fresh.contextualSuggestions
    rimeDraft.enableCorrection = fresh.enableCorrection
    rimeDraft.contextReorderEnabled = fresh.contextReorderEnabled
    rimeDraft.userDictGuardMinCommits = fresh.userDictGuardMinCommits
    rimeDraft.asciiModeApps = fresh.asciiModeApps
    return ok
  }

  @discardableResult
  func resetAllSettingsToDefaults() -> Bool {
    // Save an automatic pre-reset safety backup before reverting preferences.
    let fm = FileManager.default
    let backupsDir = fm.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Momonga/Backups", isDirectory: true)
    try? fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    _ = RimeConfigManager.shared.exportBackup(to: backupsDir.appendingPathComponent("pre-reset-\(stamp).zip"))

    let preservedOnboarding = settings.hasCompletedOnboarding
    let preservedTerms = settings.personalTerms
    let preservedRepo = settings.momongaReleaseRepo

    updateSettings { s in
      var fresh = AppSettings()
      fresh.hasCompletedOnboarding = preservedOnboarding
      fresh.personalTerms = preservedTerms
      fresh.momongaReleaseRepo = preservedRepo
      s = fresh
    }

    rimeDraft = RimeSettingsSnapshot()
    return deployRimeDraft()
  }

  func reloadSettingsFromDisk() {
    var loaded = SettingsStore.shared.loadSettings()
    if !loaded.asrProvider.isStreaming && loaded.inlineLivePreview {
      loaded.inlineLivePreview = false
    }
    L10n.shared.apply(preference: loaded.appLanguage)
    settings = loaded
    history = loaded.persistHistoryToDisk ? SettingsStore.shared.loadHistory() : []
    let fresh = RimeConfigManager.shared.loadSnapshot()
    rimeSnapshot = fresh
    rimeDraft = fresh
    registerConfiguredHotKey()
  }

  func updateSettings(_ mutate: (inout AppSettings) -> Void) {
    let oldEnabled = settings.dictationEnabled
    let oldHotKey = settings.hotKey
    let oldPersist = settings.persistHistoryToDisk
    let oldLang = settings.appLanguage
    let oldTerms = settings.personalTerms
    mutate(&settings)
    if !settings.asrProvider.isStreaming && settings.inlineLivePreview {
      settings.inlineLivePreview = false
    }
    settings.saveCurrentPolishModeProfile()
    SettingsStore.shared.saveSettings(settings)
    if settings.appLanguage != oldLang {
      L10n.shared.apply(preference: settings.appLanguage)
    }
    if settings.personalTerms != oldTerms {
      let terms = settings.personalTerms
      Task.detached(priority: .utility) {
        _ = RimeConfigManager.shared.syncTermsToPersonalDict(terms)
      }
    }

    if settings.dictationEnabled != oldEnabled {
      if !settings.dictationEnabled {
        cancelActiveSession()
        hotKeyManager.unregisterMain()
        hotKeyStatus = noErr
        QwenMLXWorkerManager.shared.unloadNow()
      } else {
        registerConfiguredHotKey()
      }
    } else if settings.hotKey != oldHotKey {
      registerConfiguredHotKey()
    }
    if settings.persistHistoryToDisk != oldPersist {
      if settings.persistHistoryToDisk {
        SettingsStore.shared.saveHistory(history)
      } else {
        SettingsStore.shared.deletePersistedHistory()
      }
    }
  }

  func suspendHotKeyForRecording() {
    hotKeyManager.unregisterMain()
  }

  func resumeHotKeyAfterRecording() {
    registerConfiguredHotKey()
  }

  func registerConfiguredHotKey() {
    guard settings.dictationEnabled else {
      hotKeyManager.unregisterMain()
      hotKeyStatus = noErr
      return
    }
    hotKeyStatus = hotKeyManager.registerMain(settings.hotKey)
  }

  func requestMicrophonePermission() async {
    _ = await AudioRecorder.requestPermission()
    micAuthStatus = AudioRecorder.authorizationStatus()
  }

  func deleteRecord(_ record: DictationRecord) {
    history.removeAll { $0.id == record.id }
    if settings.persistHistoryToDisk {
      SettingsStore.shared.saveHistory(history)
    }
  }

  func clearHistory() {
    history.removeAll()
    SettingsStore.shared.deletePersistedHistory()
  }

  func copyText(_ text: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(text, forType: .string)
  }

  @discardableResult
  func addPersonalTerm(_ rawTerm: String, syncToRime: Bool = true) -> Bool {
    let clean = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return false }
    if settings.personalTerms.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
      return false
    }
    // `updateSettings` automatically syncs personalTerms to Rime's personal.dict.yaml
    updateSettings { $0.personalTerms.append(clean) }
    return true
  }

  func restoreOriginalText(for recordID: UUID) {
    guard let idx = history.firstIndex(where: { $0.id == recordID }) else { return }
    history[idx].finalText = history[idx].rawText
    history[idx].polishMode = .raw
    history[idx].polishError = nil
    if settings.persistHistoryToDisk {
      SettingsStore.shared.saveHistory(history)
    }
  }

  func repolishRecord(_ recordID: UUID, mode: PolishMode) async -> String? {
    guard let idx = history.firstIndex(where: { $0.id == recordID }) else { return nil }
    let record = history[idx]
    var effectiveSettings = settings
    effectiveSettings.switchPolishMode(to: mode)
    let res = await AIPolishService.polish(
      rawText: record.rawText,
      settings: effectiveSettings,
      modeOverride: mode,
      frontAppBundleID: record.appBundleID
    )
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
        history[freshIdx].usage = UsageMetrics(
          asr: existingASR,
          llm: llmUsage,
          fxRateUSDToCNY: effectiveSettings.usdToCnyRate
        )
        UsageLedgerStore.shared.recordLLMOnly(llmUsage, fxRate: effectiveSettings.usdToCnyRate)
      }
      if settings.persistHistoryToDisk {
        SettingsStore.shared.saveHistory(history)
      }
    }
    return res.error
  }

  func triggerQuickInsertTest() {
    Task {
      let prep = await imkBridge.prepare(switchNow: true)
      let testText = L("这是一次小飞鼠语音输入测试。", "This is a Momonga voice input test.")
      let testProvider = L("输入测试", "Input Test")
      if !prep.ok {
        showFallbackAndSave(
          raw: testText, final: testText, prep: prep,
          reason: prep.reason, polishError: nil, provider: testProvider,
          durationMs: 0, audioDurationMs: 0, usage: nil
        )
        return
      }
      let res = await imkBridge.commit(
        text: testText,
        expectedFrontApp: prep.frontApp,
        previousInputSource: prep.previousInputSource,
        deferred: prep.deferred
      )
      if res.ok {
        appendHistory(DictationRecord(
          rawText: testText,
          finalText: testText,
          appName: prep.frontAppName.isEmpty ? prep.frontApp : prep.frontAppName,
          appBundleID: prep.frontApp,
          delivered: true,
          providerName: testProvider,
          polishMode: .raw,
          durationMs: res.activationMs
        ))
        dismissFallbackAndHideHUD()
      } else {
        showFallbackAndSave(
          raw: testText, final: testText, prep: prep,
          reason: res.reason, polishError: nil, provider: testProvider,
          durationMs: 0, audioDurationMs: 0, usage: nil
        )
      }
    }
  }

  func retryCommitFallback() {
    guard let ctx = lastFallbackContext else { return }
    let bundleID = ctx.prep.frontApp
    let text = ctx.text
    let prevSource = ctx.prep.previousInputSource
    let recordID = ctx.recordID

    if !bundleID.isEmpty,
       let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
      app.activate()
    }

    isFallbackVisible = false
    hud.showPolishing(label: L("重新填入…", "Retrying…"), placement: settings.hudScreenPlacement)
    retryCommitTask?.cancel()
    retryCommitTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(180))
      guard let self, !Task.isCancelled, !self.isRecordingSessionActive else { return }
      let res = await self.imkBridge.commit(
        text: text,
        expectedFrontApp: bundleID,
        previousInputSource: prevSource,
        deferred: true
      )
      guard !Task.isCancelled, !self.isRecordingSessionActive else { return }
      self.retryCommitTask = nil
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
            SettingsStore.shared.saveHistory(self.history)
          }
        }
        self.dismissFallbackAndHideHUD()
      } else {
        self.isFallbackVisible = true
        self.hotKeyManager.registerTemporaryEscape()
        self.hud.showFallback(
          text: text,
          title: Self.friendlyFailureTitle(for: res.reason),
          isError: false,
          canRetryInsert: !bundleID.isEmpty,
          placement: self.settings.hudScreenPlacement
        )
      }
    }
  }

  // MARK: - HotKey Trigger State Machine

  private func setupCallbacks() {
    hotKeyManager.onMainPressed = { [weak self] in
      self?.handleHotKeyPressed()
    }
    hotKeyManager.onMainReleased = { [weak self] in
      self?.handleHotKeyReleased()
    }
    hotKeyManager.onEscapePressed = { [weak self] in
      self?.handleEscapePressed()
    }

    hud.viewModel.onCopyFallback = { [weak self] in
      guard let self = self else { return }
      self.copyText(self.fallbackText)
      self.dismissFallbackAndHideHUD()
    }
    hud.viewModel.onRetryFallback = { [weak self] in
      self?.retryCommitFallback()
    }
    hud.viewModel.onOpenHistory = { [weak self] in
      self?.dismissFallbackAndHideHUD()
      self?.onRequestOpenHistory?()
    }
    hud.viewModel.onDismissFallback = { [weak self] in
      self?.dismissFallbackAndHideHUD()
    }

    audioRecorder.onLevel = { [weak self] level in
      guard let self = self else { return }
      self.hud.updateAudioLevel(level)
      if level > 0.08 {
        self.lastVoiceActivityAt = Date()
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
        self.abortWithError(message)
      }
    }
  }

  private func observeSleep() {
    sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.willSleepNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.cancelActiveSession()
      }
    }
  }

  private func handleEscapePressed() {
    if isRecordingSessionActive || isProcessing {
      if settings.soundFeedbackEnabled { AudioFeedback.playCancel() }
      cancelActiveSession()
    } else if isFallbackVisible {
      dismissFallbackAndHideHUD()
    }
  }

  private func handleHotKeyPressed() {
    guard settings.dictationEnabled else { return }
    if isProcessing { return }

    if isFallbackVisible {
      dismissFallbackAndHideHUD()
    }

    if isRecordingSessionActive && waitingForSecondTapToStop {
      waitingForSecondTapToStop = false
      stopAndCommitSession()
      return
    }
    guard !isRecordingSessionActive else { return }

    hotKeyPressTime = Date()
    let locked = (settings.triggerMode == .toggle)
    waitingForSecondTapToStop = locked
    startRecordingSession(handsFreeLocked: locked)
  }

  private func handleHotKeyReleased() {
    guard settings.dictationEnabled, isRecordingSessionActive else { return }
    let heldMs = Int(Date().timeIntervalSince(hotKeyPressTime ?? Date()) * 1000)

    switch settings.triggerMode {
    case .hold:
      if heldMs < 120 && latestPartialText.isEmpty {
        cancelActiveSession()
      } else {
        stopAndCommitSession()
      }
    case .toggle:
      waitingForSecondTapToStop = true
      hud.updateRecording(isHandsFreeLocked: true)
    case .smart:
      if heldMs >= 350 {
        stopAndCommitSession()
      } else {
        waitingForSecondTapToStop = true
        hud.updateRecording(isHandsFreeLocked: true)
      }
    }
  }

  private func startRecordingSession(handsFreeLocked: Bool) {
    retryCommitTask?.cancel()
    retryCommitTask = nil
    sessionAborted = false
    hasDetectedVoiceActivity = false
    isRecordingSessionActive = true
    isRecording = true
    latestPartialText = ""
    lastInlineMarkedText = ""
    inlineMarkedActive = false
    audioGate.beginSession()
    sessionStartTime = Date()
    lastVoiceActivityAt = Date()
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
        abortWithError(error.localizedDescription)
        return
      }
    }

    startSafetyTimers()

    let currentSettings = settings
    activeStartTask?.cancel()
    activeStartTask = Task<StartSessionOutcome, Never> { [weak self] in
      guard let self = self else {
        return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil, alreadyFlushedPreBuffer: false)
      }

      // 1. Ensure microphone permission if not yet determined
      if !recorderStarted {
        let granted = await AudioRecorder.requestPermission()
        self.micAuthStatus = AudioRecorder.authorizationStatus()
        guard self.isRecordingSessionActive, !self.sessionAborted else {
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil, alreadyFlushedPreBuffer: false)
        }
        guard granted else {
          self.abortWithError(
            L("请在「系统设置 › 隐私与安全性 › 麦克风」中允许小飞鼠访问。", "Allow Momonga to access the microphone in System Settings › Privacy & Security › Microphone."),
            title: L("需要麦克风权限", "Microphone Access Needed")
          )
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil, alreadyFlushedPreBuffer: false)
        }
        do {
          try self.audioRecorder.start(preference: currentSettings.audioInputPreference, preferredUID: currentSettings.preferredMicUID)
        } catch {
          self.abortWithError(error.localizedDescription)
          return StartSessionOutcome(prep: nil, asr: nil, asrStartError: nil, alreadyFlushedPreBuffer: false)
        }
      }

      // 2. Run IMK prepare AND ASR connection concurrently for lowest possible latency
      let wantsInlineLive = currentSettings.inlineLivePreview && currentSettings.asrProvider.isStreaming
      let switchNow = wantsInlineLive || (currentSettings.switchTiming == .switchFirst)
      let asr = self.makeASRSession(for: currentSettings)
      asr.onPartialText = { [weak weakSelf = self] partial in
        Task { @MainActor in
          guard let owner = weakSelf, owner.isRecordingSessionActive else { return }
          owner.latestPartialText = partial
          if wantsInlineLive,
             let prep = owner.preparedContext,
             prep.ok && !prep.deferred {
            if !partial.isEmpty && partial != owner.lastInlineMarkedText {
              owner.lastInlineMarkedText = partial
              owner.inlineMarkedActive = true
              owner.imkBridge.updateMarkedText(partial, expectedFrontApp: prep.frontApp)
            }
            // Keep bottom HUD as a minimal waveform capsule while text renders live at the cursor
            owner.hud.updateRecording(partialText: "")
          } else {
            owner.hud.updateRecording(partialText: partial)
          }
        }
      }
      self.activeASR = asr
      self.audioGate.setASR(asr)

      async let prepFuture = self.imkBridge.prepare(switchNow: switchNow)
      async let asrStartResult: Result<Void, Error> = {
        do {
          try await asr.start()
          return .success(())
        } catch {
          return .failure(error)
        }
      }()

      let (prep, asrResult) = await (prepFuture, asrStartResult)

      // Only cancel & restore if explicitly aborted (Escape / sleep / error) — NOT when the user
      // simply released the hotkey fast and `stopAndCommitSession()` is awaiting this task!
      if self.sessionAborted || Task.isCancelled {
        asr.cancel()
        if prep.ok && !prep.deferred { self.imkBridge.restore(previousInputSource: prep.previousInputSource) }
        return StartSessionOutcome(prep: prep, asr: asr, asrStartError: CancellationError(), alreadyFlushedPreBuffer: false)
      }

      if !self.isRecordingSessionActive {
        // User already released the hotkey: return `(prep, asr, err)` cleanly so `stopAndCommitSession()`
        // can reuse `prep` and call `asr.finish(...)` AFTER `asr.start()` has completed!
        let err: Error? = {
          if case .failure(let e) = asrResult { return e }
          return nil
        }()
        return StartSessionOutcome(prep: prep, asr: asr, asrStartError: err, alreadyFlushedPreBuffer: false)
      }

      self.preparedContext = prep

      if wantsInlineLive && prep.ok && !prep.deferred && !self.latestPartialText.isEmpty {
        self.lastInlineMarkedText = self.latestPartialText
        self.inlineMarkedActive = true
        self.imkBridge.updateMarkedText(self.latestPartialText, expectedFrontApp: prep.frontApp)
        self.hud.updateRecording(partialText: "")
      }

      if prep.reason == "secure_input" {
        self.abortWithError(
          L("当前位于密码框等受保护区域，无法自动填入。", "Cannot insert into a password or secure input field."),
          title: L("安全输入保护", "Secure Input Active"),
          autoDismissSeconds: 3.5
        )
        return StartSessionOutcome(prep: prep, asr: asr, asrStartError: nil, alreadyFlushedPreBuffer: false)
      }

      switch asrResult {
      case .success:
        let flushed = self.audioGate.markReadyAndFlush()
        return StartSessionOutcome(prep: prep, asr: asr, asrStartError: nil, alreadyFlushedPreBuffer: flushed)
      case .failure(let err):
        self.abortWithError(err.localizedDescription)
        return StartSessionOutcome(prep: prep, asr: asr, asrStartError: err, alreadyFlushedPreBuffer: false)
      }
    }
  }

  private func stopAndCommitSession() {
    guard isRecordingSessionActive else { return }
    isRecordingSessionActive = false
    waitingForSecondTapToStop = false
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

    let initialASR = activeASR
    activeASR = nil
    let prepSnapshot = preparedContext
    preparedContext = nil
    let hadInlineMarked = inlineMarkedActive
    let previousInlineText = lastInlineMarkedText
    inlineMarkedActive = false
    lastInlineMarkedText = ""

    let currentSettings = settings
    let providerDisplay = currentSettings.activeASRDisplayName
    let startedAt = sessionStartTime
    let initialPartial = latestPartialText
    let switchedUpfront = hadInlineMarked || (currentSettings.switchTiming == .switchFirst)

    // No-audio safeguard: if > 1.2s of pure silence with no text, notify user instead of silent vanish
    if stopRes.audioDurationMs > 1200 && stopRes.peakRMS < 0.02 && stopRes.activeVoiceFrames == 0 && initialPartial.isEmpty {
      sessionAborted = true
      pendingStartTask?.cancel()
      initialASR?.cancel()
      isProcessing = false
      hotKeyManager.unregisterEscape()
      if let p = prepSnapshot {
        imkBridge.restore(previousInputSource: p.previousInputSource)
      }
      hud.showFallback(
        text: L("请检查麦克风是否已静音，或确认已选择正确的输入设备。", "Check that your microphone isn't muted and the right input device is selected."),
        title: L("未检测到声音", "No Audio Detected"),
        isError: true,
        placement: currentSettings.hudScreenPlacement,
        autoDismissSeconds: 3.0
      )
      return
    }

    // Transition HUD to processing state immediately on release (including raw mode and local MLX cold start).
    let thinkingLabel: String? = (currentSettings.asrProvider == .qwenMLX && !QwenLocalModelManager.shared.workerLoaded)
      ? L("加载本地模型…", "Loading local model…")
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
          if !self.isFallbackVisible {
            self.hotKeyManager.unregisterEscape()
          }
        }
      }

      var effectiveASR = initialASR
      var effectivePrep = prepSnapshot
      var startError: Error? = nil

      if let startTask = pendingStartTask {
        let outcome = await startTask.value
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
        if switchedUpfront, let p = effectivePrep {
          self.imkBridge.restore(previousInputSource: p.previousInputSource)
        }
        return
      }

      let prep: IMKPrepareResult
      if let existing = effectivePrep {
        prep = existing
      } else {
        prep = await self.imkBridge.prepare(switchNow: false)
        if self.processingGeneration == gen {
          self.inFlightPrep = prep
        }
      }
      guard !Task.isCancelled, self.processingGeneration == gen else {
        effectiveASR?.cancel()
        if switchedUpfront { self.imkBridge.restore(previousInputSource: prep.previousInputSource) }
        return
      }

      if prep.reason == "secure_input" {
        effectiveASR?.cancel()
        self.imkBridge.restore(previousInputSource: prep.previousInputSource)
        self.hud.showFallback(
          text: L("当前位于密码框等受保护区域，无法自动填入。", "Cannot insert into a password or secure input field."),
          title: L("安全输入保护", "Secure Input Active"),
          isError: true,
          placement: currentSettings.hudScreenPlacement,
          autoDismissSeconds: 3.5
        )
        return
      }

      var rawText = initialPartial
      var asrResult = ASRResult(text: rawText)
      if let err = startError {
        effectiveASR?.cancel()
        if rawText.isEmpty {
          self.imkBridge.restore(previousInputSource: prep.previousInputSource)
          self.hud.showFallback(
            text: err.localizedDescription,
            title: L("语音识别失败", "Recognition Failed"),
            isError: true,
            placement: currentSettings.hudScreenPlacement
          )
          return
        }
      } else if let asr = effectiveASR {
        do {
          // If ASR wasn't ready for live streaming yet when user released, flush all pre-buffered chunks into finalChunk.
          var finalAudio = Data()
          if !drained.wasReady {
            for c in drained.queued { finalAudio.append(c) }
          }
          finalAudio.append(stopRes.remainingPCM)
          let finalized = try await asr.finish(finalChunk: finalAudio)
          asrResult = finalized
          if !finalized.text.isEmpty { rawText = finalized.text }
        } catch {
          if Task.isCancelled || self.processingGeneration != gen {
            if switchedUpfront { self.imkBridge.restore(previousInputSource: prep.previousInputSource) }
            return
          }
          if rawText.isEmpty {
            self.imkBridge.restore(previousInputSource: prep.previousInputSource)
            self.hud.showFallback(
              text: error.localizedDescription,
              title: L("语音识别失败", "Recognition Failed"),
              isError: true,
              placement: currentSettings.hudScreenPlacement
            )
            return
          }
        }
      }

      guard !Task.isCancelled, self.processingGeneration == gen else {
        if switchedUpfront { self.imkBridge.restore(previousInputSource: prep.previousInputSource) }
        return
      }

      rawText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !rawText.isEmpty else {
        self.imkBridge.restore(previousInputSource: prep.previousInputSource)
        self.hud.hide()
        return
      }

      let willCallExternalPolish = currentSettings.polishMode != .raw && currentSettings.llmProvider != .asrBuiltIn
      if hadInlineMarked && prep.ok && !prep.deferred && willCallExternalPolish && rawText != previousInlineText {
        self.imkBridge.updateMarkedText(rawText, expectedFrontApp: prep.frontApp)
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
        fromDictationASR: true
      )
      guard !Task.isCancelled, self.processingGeneration == gen else {
        if switchedUpfront { self.imkBridge.restore(previousInputSource: prep.previousInputSource) }
        return
      }

      let finalText = polished.text
      let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
      let usage = UsageMetrics(
        asr: asrUsage,
        llm: polished.usage,
        fxRateUSDToCNY: currentSettings.usdToCnyRate
      )
      UsageLedgerStore.shared.record(usage)

      guard prep.ok else {
        self.showFallbackAndSave(
          raw: rawText, final: finalText, prep: prep,
          reason: prep.reason, polishError: polished.error,
          provider: providerDisplay, durationMs: elapsedMs,
          audioDurationMs: stopRes.audioDurationMs, usage: usage
        )
        return
      }

      let commitRes = await self.imkBridge.commit(
        text: finalText,
        expectedFrontApp: prep.frontApp,
        previousInputSource: prep.previousInputSource,
        deferred: prep.deferred
      )
      guard !Task.isCancelled, self.processingGeneration == gen else { return }

      if commitRes.ok {
        self.appendHistory(DictationRecord(
          rawText: rawText,
          finalText: finalText,
          appName: prep.frontAppName.isEmpty ? prep.frontApp : prep.frontAppName,
          appBundleID: prep.frontApp,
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
          raw: rawText, final: finalText, prep: prep,
          reason: commitRes.reason, polishError: polished.error,
          provider: providerDisplay, durationMs: elapsedMs,
          audioDurationMs: stopRes.audioDurationMs, usage: usage
        )
      }
    }
  }

  func cancelActiveSession() {
    sessionAborted = true
    processingGeneration &+= 1
    isRecordingSessionActive = false
    waitingForSecondTapToStop = false
    isRecording = false
    isProcessing = false
    stopSafetyTimers()
    activeStartTask?.cancel()
    activeStartTask = nil
    activeProcessingTask?.cancel()
    activeProcessingTask = nil
    retryCommitTask?.cancel()
    retryCommitTask = nil
    audioGate.reset()
    let wasInline = inlineMarkedActive
    inlineMarkedActive = false
    lastInlineMarkedText = ""
    volumeDucker.restore()
    audioRecorder.stop()
    activeASR?.cancel()
    activeASR = nil
    inFlightProcessingASR?.cancel()
    inFlightProcessingASR = nil
    if let prep = preparedContext ?? inFlightPrep {
      imkBridge.restore(previousInputSource: prep.previousInputSource)
    } else if wasInline {
      imkBridge.restore(previousInputSource: "")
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
    isRecordingSessionActive = false
    waitingForSecondTapToStop = false
    isRecording = false
    isProcessing = false
    stopSafetyTimers()
    activeStartTask?.cancel()
    activeStartTask = nil
    activeProcessingTask?.cancel()
    activeProcessingTask = nil
    audioGate.reset()
    let wasInline = inlineMarkedActive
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
      imkBridge.restore(previousInputSource: prep.previousInputSource)
    } else if wasInline {
      imkBridge.restore(previousInputSource: "")
    }
    preparedContext = nil
    inFlightPrep = nil
    isFallbackVisible = false
    lastFallbackContext = nil
    hud.showFallback(
      text: message,
      title: title,
      isError: true,
      placement: settings.hudScreenPlacement,
      autoDismissSeconds: autoDismissSeconds
    )
  }

  private func showFallbackAndSave(
    raw: String,
    final: String,
    prep: IMKPrepareResult,
    reason: String,
    polishError: String?,
    provider: String,
    durationMs: Int,
    audioDurationMs: Int,
    usage: UsageMetrics?
  ) {
    fallbackText = final
    let record = DictationRecord(
      rawText: raw,
      finalText: final,
      appName: prep.frontAppName.isEmpty ? prep.frontApp : prep.frontAppName,
      appBundleID: prep.frontApp,
      delivered: false,
      failReason: reason,
      polishError: polishError,
      providerName: provider,
      polishMode: settings.polishMode,
      durationMs: durationMs,
      audioDurationMs: audioDurationMs,
      usage: usage
    )
    appendHistory(record)
    lastFallbackContext = (final, prep, record.id)
    isFallbackVisible = true
    hotKeyManager.registerTemporaryEscape()

    if settings.autoCopyOnFallback {
      copyText(final)
    }

    let baseTitle = Self.friendlyFailureTitle(for: reason)
    let title = settings.autoCopyOnFallback ? L("\(baseTitle) · 已拷贝", "\(baseTitle) · Copied") : baseTitle
    let canRetry = (reason == "focus_changed" || reason == "no_client") && !prep.frontApp.isEmpty

    hud.showFallback(
      text: final,
      title: title,
      isError: false,
      canRetryInsert: canRetry,
      placement: settings.hudScreenPlacement
    )
  }

  private func dismissFallbackAndHideHUD() {
    isFallbackVisible = false
    lastFallbackContext = nil
    if !isRecordingSessionActive && !isProcessing {
      hotKeyManager.unregisterEscape()
    }
    hud.hide()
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
        guard let self, self.isRecordingSessionActive, self.waitingForSecondTapToStop else { return }
        if Date().timeIntervalSince(self.lastVoiceActivityAt) >= 30.0 {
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
    history.insert(record, at: 0)
    if history.count > settings.maxHistoryCount {
      history.removeLast(history.count - settings.maxHistoryCount)
    }
    if settings.persistHistoryToDisk {
      SettingsStore.shared.saveHistory(history)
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
    case "focus_changed": return L("窗口已切换", "Window Changed")
    case "non_editable": return L("当前位置不可输入", "Field Not Editable")
    case "no_client": return L("未找到输入光标", "No Text Cursor")
    case "bridge_timeout": return L("小飞鼠暂未响应", "Momonga Not Responding")
    case "secure_input": return L("安全输入保护", "Secure Input Active")
    default: return L("未能自动填入", "Couldn't Insert")
    }
  }
}
