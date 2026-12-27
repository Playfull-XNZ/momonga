import AppKit
import AVFoundation
import Foundation
import os

// The per-utterance state machine: shortcuts start and end an utterance, the session records it,
// shows its progress and failures, and produces the final text that delivery inserts.
extension DictationCoordinator {
  func keepDisplayAwake(_ awake: Bool) {
    guard awake != (displayActivity != nil) else { return }
    if awake {
      displayActivity = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled,
                                                              reason: "Dictation is recording")
    } else if let activity = displayActivity {
      ProcessInfo.processInfo.endActivity(activity)
      displayActivity = nil
    }
  }

  func setupCallbacks() {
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
      guard let self, self.settings.keepUnconfirmedTranscript, !self.secureInput() else { return false }
      return self.copyText(text)
    }
    hud.viewModel.onCopyFallback = { [weak self] copiedText, fallbackID in
      guard let self, self.fallback?.id == fallbackID, self.copyText(copiedText) else { return false }
      if let id = self.fallback?.retry?.recordID { DeveloperArchive.shared.amend(id: id, action: "copied") }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        self?.dismissFallbackAndHideHUD(matching: fallbackID)
      }
      return true
    }
    hud.viewModel.onFallbackAction = { [weak self] action, fallbackID in
      guard let self, !self.keptCardAction(action, card: fallbackID) else { return }
      // A button release can arrive after its card has been replaced.
      guard self.fallback?.id == fallbackID else { return }
      switch action {
      case .retry: self.retryCommitFallback()
      case .history:
        self.dismissFallbackAndHideHUD(matching: fallbackID)
        self.onRequestOpen?(.history)
      case .dismiss: self.dismissFallbackAndHideHUD(matching: fallbackID)
      }
    }
    hud.viewModel.onErrorClick = { [weak self] card in self?.openFix(card: card) }

    let gate = audioGate
    let tape = recordingTape
    audioRecorder.onPCMChunk = { chunk in
      gate.ingestChunk(chunk)
      tape.append(chunk)
      DeveloperArchive.shared.current?.appendPCM(chunk)
    }
  }

  func observeSleep(_ center: NotificationCenter) {
    let interruptions: [NSNotification.Name] = [
      NSWorkspace.willSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.screensDidSleepNotification,
    ]
    for name in interruptions {
      let obs = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        devLog("system", name.rawValue)
        MainActor.assumeIsolated {
          self?.interruptSession()
          self?.hotKeyManager.resetTransientState()
        }
      }
      workspaceObservers.append(obs)
    }
    let wakeObs = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
      devLog("system", "wake")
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
      devLog("system", "screen locked")
      MainActor.assumeIsolated {
        self?.interruptSession()
        self?.hotKeyManager.resetTransientState()
      }
    }
    distributedObservers.append(lockObs)
    distributedObservers.append(distributedCenter.addObserver(
      forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in devLog("system", "screen unlocked") })
    // Only logged; the observer lives as long as the app.
    _ = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                               queue: .main) { _ in
      devLog("system", "displays changed")
    }
  }

  /// Sleep, a lock, a closed lid, display sleep or a user switch: nobody is watching the cursor.
  /// Recording stops, what was captured is transcribed and kept as a draft in history, and its
  /// copyable card stays up for the user's return. Nothing is typed. The audio is kept only when
  /// it couldn't be recognized, like that of any dictation.
  private func interruptSession() {
    guard isRecordingSessionActive || isProcessing else { return }
    devLog("system", "sleep, lock or user switch during a dictation")
    devStopReason("sleep_or_lock")
    interruptedToken = sessionToken
    if isRecordingSessionActive { stopAndCommitSession() }
  }

  func applicationActivated(_ pid: pid_t, active: @autoclosure () -> Bool) {
    guard pid != sessionTargetPID else { return }
    // Ignore a queued activation from before the shortcut was pressed.
    if !active(), NSWorkspace.shared.frontmostApplication?.processIdentifier == sessionTargetPID,
       Date().timeIntervalSince(sessionStartTime) < 0.12 { return }
    if !sessionWorkspaceSwitched {
      diagnostics?.record(.appChanged)
      devRecord?.event("app_switched")
    }
    sessionWorkspaceSwitched = true
    sessionOtherAppActivated = true
    if isRecordingSessionActive, inlineMarkedActive, !abortIfSecure() {
      showOverlayPreview(.unavailable)
    }
  }

  func handleEscapePressed() {
    if isRecordingSessionActive || isProcessing || retryCommitTask != nil || bubbleRetry != nil {
      devLog("shortcut", "Esc cancels")
      devStopReason("esc")
      if settings.soundFeedbackEnabled { AudioFeedback.playCancel() }
      cancelActiveSession()
    }
  }

  func handleHotKeyPressed(_ key: HotKeySpec, eventTime: TimeInterval) {
    guard !applyingConfiguration, !capturingShortcut, settings.dictationEnabled,
          !isProcessing, retryCommitTask == nil else { return }
    if fallback != nil { dismissFallbackAndHideHUD() }
    let action = shortcutSession.press(key, mode: settings.triggerMode, now: eventTime)
    devLog("shortcut", "press \(key.displayString) → \(action)")
    performShortcutAction(action, key: key, at: eventTime)
  }

  func handleHotKeyReleased(_ key: HotKeySpec, eventTime: TimeInterval, cancelled: Bool) {
    let action = shortcutSession.release(key, now: eventTime,
                                         hasText: !latestPartialText.isEmpty, cancelled: cancelled)
    devLog("shortcut", "\(cancelled ? "cancel" : "release") \(key.displayString) → \(action)")
    if action == .finish { devStopReason(shortcutSession.handsFree ? "tapped" : "released") }
    performShortcutAction(action, key: key, at: eventTime)
  }

  private func performShortcutAction(_ action: DictationShortcutSession.Action, key: HotKeySpec, at time: TimeInterval) {
    switch action {
    case .ignore: break
    case .start:
      diagnostics?.record(.voiceShortcut)
      startRecordingSession(key, pressedAt: time)
    case .lock: hud.updateRecording(isHandsFreeLocked: true)
    case .finish: stopAndCommitSession()
    case .cancel: cancelActiveSession()
    }
  }

  /// Fn is also a modifier: Fn+arrows, Fn+Delete and Fn+F-keys. Its press is confirmed after 45 ms,
  /// often before the other key goes down. Capture starts at once, but the sound, the HUD and the
  /// input method wait until this long after Fn went down, so a chord cancels without a trace.
  static let fnChordWindow: TimeInterval = 0.15

  private func startRecordingSession(_ key: HotKeySpec, pressedAt: TimeInterval) {
    let triggeredByFn = key == .fnSpec
    // A try the bubble was showing finishes in 听写记录.
    bubbleRetry = nil
    keptCard = nil
    sessionStartUptime = ProcessInfo.processInfo.systemUptime
    sessionUsesPalette = settings.useDictationPalette
    SecretFieldFlusher.flushAll()
    retryCommitTask?.cancel()
    retryCommitTask = nil

    // Reject Secure Event Input synchronously before sound, mic capture, or ASR.
    imkBridge.secureInput.begin()
    guard audioGate.beginSession() else {
      devLog("dictation", "refused: secure input")
      shortcutSession = .idle
      showFailure(L("密码框等受保护的位置无法听写。如果这里不是密码框，切换到小飞鼠后再试。",
                    "Dictation can't start in a password or other protected field. If this isn't one, switch to Momonga and try again."),
                  title: L("安全输入保护", "Secure Input Active"), autoDismissSeconds: 3.5)
      return
    }

    var engineSettings = settings
    engineSettings.asrProvider = effectiveEngine
    if engineSettings.asrProvider == .qwenMLX && QwenLocalModelManager.shared.requiresSelection(engineSettings) {
      shortcutSession = .idle
      audioGate.reset()
      showFailure(L("请在“设置 › 听写 › 识别”中安装或选择一个可用的本机模型。", "Install or choose a model in Settings › Dictation › Recognition."),
                  title: L("本机模型不可用", "Model Unavailable"), fix: .recognition)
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
    sessionOtherAppActivated = false
    sessionTriggeredByFn = triggeredByFn
    sessionToken = UUID()
    let id = sessionToken
    settingsAtStart = engineSettings
    consentAtStart = requestConsent
    oauthGenerationAtStart = OpenAIOAuthManager.generation(for: settings)
    isRecording = true
    beginRecordingCallbacks(id)
    devBegin(id, key: key)
    sessionStartTime = Date()
    hotKeyManager.registerTemporaryEscape()

    let revealAt = triggeredByFn ? pressedAt + Self.fnChordWindow : 0
    let quiet = revealAt - ProcessInfo.processInfo.systemUptime
    if quiet > 0 {
      DispatchQueue.main.asyncAfter(deadline: .now() + quiet) { [weak self] in self?.revealRecording(id) }
    } else {
      revealRecording(id)
    }

    let currentSettings = engineSettings
    let consent = consentAtStart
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
        self.devRecord?.merge("microphone", self.audioRecorder.devDescription.merging(["stand_in": standIn != nil]) { a, _ in a })
        self.devRecord?.event("microphone_open")
      } catch {
        if self.sessionToken == id, self.isRecordingSessionActive, !Task.isCancelled {
          self.devRecord?.error(error, step: "microphone")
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
      let wantsInlineLive = currentSettings.showsLiveText
      // The input method switches now only for live text; otherwise when the text goes in.
      func prepare() async -> IMKPrepareResult {
        await self.prepareWithColdBoot(switchNow: wantsInlineLive, expectedPID: originalPID) {
          self.sessionToken == id && !self.sessionWorkspaceSwitched
        }
      }
      // An engine that reads the text before the cursor needs it before it connects. Audio waits
      // for the input method's reply in any case, so this costs only the connection time.
      let early = consent.applying(to: currentSettings).speechTakesContext ? await prepare() : nil
      let asr = self.makeASRSession(for: currentSettings, context: early?.context)
      self.observePartials(asr, recording: id, inline: wantsInlineLive, sent: currentSettings.speechContext(early?.context))
      asr.onError = { [weak weakSelf = self] error in
        Task { @MainActor in
          guard let owner = weakSelf, owner.sessionToken == id, owner.isRecordingSessionActive else { return }
          owner.devRecord?.error(error, step: "recognition")
          // What is said from now on stays in the recording; finishing reports this error.
          owner.recognitionStopped(error)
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
      let prep: IMKPrepareResult
      if let early { prep = early } else { prep = await prepare() }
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
      if let error { self.devRecord?.error(error, step: "connect") } else { self.devRecord?.event("engine_connected") }
      if self.isRecordingSessionActive {
        if let error {
          // The recording goes on; when it ends, finishing reports this error and keeps it.
          self.recognitionStopped(error)
        } else if self.audioGate.markReadyAndFlush() {
          self.diagnostics?.record(.voiceReady)
        } else if !self.abortIfSecure() {
          self.diagnostics?.capture(.audioFailed, target: originalBundle)
          self.abortKeeping(Self.incompleteRecording)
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
  /// `sent` is the text before the cursor the engine got. What a live result repeats from it is
  /// removed here, as from the final text, so nothing after this shows it, counts it as speech,
  /// records it or keeps it as the draft.
  func observePartials(_ asr: ASRSession, recording id: UUID, inline: Bool, sent: String? = nil) {
    let fragments = OSAllocatedUnfairLock(initialState: (sequence: UInt64(0), draft: ""))
    self.fragments = fragments
    let loudest = loudestLevel, started = sessionStartTime, record = devRecord
    asr.onPartialText = { [weak self] heard in
      let partial = CursorContext.trimmingEchoPartial(heard, context: sent, spoke: loudest.withLock { $0 } > 0.02,
                                                      seconds: Date().timeIntervalSince(started))
      // The engine's raw messages hold the repeat too, so they go, as when the final text has it.
      if partial != heard { record?.merge("recognition", ["reply": "", "echo_removed": true]) }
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

  func beginRecordingCallbacks(_ id: UUID) {
    recordingTape.begin()
    sessionHeardVoice = false
    recognitionLost = nil
    fragments = nil
    latestPartialText = ""
    latestPartialSeq = 0
    reportedPartial = false
    reportedPreview = false
    lastInlineMarkedText = ""
    inlineMarkedActive = false
    liveTextShown = false
    inlinePreview = .atCursor
    loudestLevel.withLock { $0 = 0 }
    audioRecorder.onLevel = { [weak self] level in
      guard let self, self.sessionToken == id, self.isRecording, !self.abortIfSecure() else { return }
      self.loudestLevel.withLock { $0 = max($0, level) }
      self.hud.updateAudioLevel(level)
      if level > 0.02 {
        self.lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime
        self.sessionHeardVoice = true
      }
    }
    // AudioRecorder reports route failures on the main queue after stopping.
    audioRecorder.onDeviceError = { [weak self] message, duration in
      guard let self, self.sessionToken == id, self.isRecordingSessionActive, !self.abortIfSecure() else { return }
      self.diagnostics?.capture(.audioFailed, target: self.sessionTargetBundle)
      devLog("audio", "device lost during a dictation: \(message)")
      self.devStopReason("device_lost")
      self.devRecord?.merge("audio", ["duration_ms": duration])
      let draft = self.recoverableDraft
      guard let prep = self.preparedContext, !draft.isEmpty else {
        self.abortKeeping(message, fix: .microphone)
        return
      }
      let recording = self.recordingTape.take()
      let heard = self.sessionHeardVoice
      self.cancelActiveSession(keepingRecord: true)
      self.saveInterruptedDraft(draft, prep: prep, detail: "device_disconnected", audioDurationMs: duration,
                                recording: heard ? recording : nil)
    }
  }

  /// A draft that stopped early keeps the recording it came from, when somebody spoke.
  private func saveInterruptedDraft(_ text: String, prep: IMKPrepareResult, detail: String, audioDurationMs: Int,
                                    recording: Data?) {
    let kept = recording.flatMap { $0.isEmpty || audioGate.blockIfSecure() ? nil : $0 }
    saveTranscript(raw: text, final: text, prep: prep, failure: ("incomplete", detail),
      polishError: nil, provider: (settingsAtStart ?? settings).activeASRDisplayName,
      polishMode: .raw, durationMs: Int(Date().timeIntervalSince(sessionStartTime) * 1000),
      audioDurationMs: audioDurationMs, recording: kept)
  }

  static var incompleteRecording: String {
    L("连接响应超时，录音没有完整送到。", "The connection timed out before the whole recording arrived.")
  }

  /// A recording shorter than this with no words is not kept: 1 s of 16 kHz 16-bit audio.
  static let shortestKept = 32_000

  /// The cards never ask to say it again: a kept recording has 「再试一次」, and otherwise there is
  /// nothing to try again.
  static var nothingHeard: String { L("没有听到说话", "Didn't hear any speech") }
  static var nothingRecognized: String { L("没有认出文字。", "No words recognized.") }
  static var recognitionStopped: String { L("识别中断了。", "Recognition stopped.") }

  func observePreviewLoss() {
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

  func receivePartial(_ text: String, sequence: UInt64, recording id: UUID, inline: Bool) {
    guard sessionToken == id, isRecordingSessionActive, sequence > latestPartialSeq, !abortIfSecure() else { return }
    if !text.isEmpty && text != latestPartialText { lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime }
    if !reportedPartial && !text.isEmpty {
      reportedPartial = true
      diagnostics?.record(.voicePartial)
    }
    latestPartialSeq = sequence
    latestPartialText = text
    devRecord?.event("partial", ["text": text])
    guard inline, !sessionWorkspaceSwitched, inlinePreview != .unavailable,
          let prep = preparedContext, prep.ok, !prep.deferred else {
      hud.updateRecording(partialText: text)
      return
    }
    // Keep the overlay current until the editor confirms a replacement mark.
    if inlinePreview == .deferred { hud.updateRecording(partialText: text) }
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
        self.hud.updateRecording(partialText: "")
      } else if !self.abortIfSecure(reason: reply.reason), self.inlinePreview != .unavailable {
        self.showOverlayPreview(reply.ok ? .deferred : .unavailable)
      }
    }
    if queued {
      inlineMarkedActive = true
      liveTextShown = true
    }
    else { showOverlayPreview(.unavailable) }
  }

  func abortIfSecure(reason: String? = nil) -> Bool {
    // The lock screen and sleep turn secure input on. A dictation they interrupted ends as an
    // interruption (`interruptSession`), with its own message, not as a password field.
    if let interrupted = interruptedToken, interrupted == sessionToken { return false }
    imkBridge.secureInput.refresh()
    guard audioGate.blockIfSecure(reason: reason) else { return false }
    devDiscard()
    latestPartialText = ""
    abortWithError(Self.secureInputMessage(liveTextShown: liveTextShown),
                   title: L("安全输入保护", "Secure Input Active"), autoDismissSeconds: 3.5)
    return true
  }

  /// Live text already in a field may stay there: macOS doesn't let the palette or the input
  /// method be sure it is gone once a password field has the focus.
  static func secureInputMessage(liveTextShown: Bool) -> String {
    liveTextShown
      ? L("当前位于密码框等受保护区域，已停止听写。上一个输入框中可能留有部分文字。",
          "Dictation stopped in a password or other secure field. Part of the text may be left in the previous field.")
      : L("当前位于密码框等受保护区域，已停止听写。离开后再试。", "Dictation stopped in a password or other secure field. Leave it and try again.")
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

  static var microphoneNotReady: String {
    L("麦克风还没准备好，这次没有录到声音。", "The microphone wasn't ready, so nothing was recorded.")
  }

  func stopAndCommitSession() {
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
    if settings.soundFeedbackEnabled { AudioFeedback.playStop() }

    // Synchronously flush recorder first (ensures all onPCMChunk calls have entered audioGate before draining).
    #if MOMONGA_TESTS
    let stopRes = testAudioResult ?? audioRecorder.stopAndFlushRemaining()
    #else
    let stopRes = audioRecorder.stopAndFlushRemaining()
    #endif
    let drained = audioGate.stopAndDrainPreBuffer()
    recordingTape.append(stopRes.remainingPCM)
    let recording = recordingTape.take()
    if stopRes.peakRMS > 0.02 { sessionHeardVoice = true }
    let heard = sessionHeardVoice
    if abortIfSecure() {
      pendingStartTask?.cancel()
      return
    }
    devStopped(stopRes)
    diagnostics?.finishVoice(duration: stopRes.audioDurationMs, pauses: stopRes.pauseCount,
                             pauseMs: stopRes.pauseDurationMs)
    if drained.overflow {
      diagnostics?.capture(.audioFailed, target: sessionTargetBundle)
      pendingStartTask?.cancel()
      let prep = preparedContext
      let message = recognitionLost?.localizedDescription ?? Self.incompleteRecording
      invalidateSession()
      failKeeping(message, fix: recognitionLost == nil ? nil : .recognition, prep: prep, recording: recording, heard: heard)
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
      devFinish("no_audio")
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
      ? L("正在加载本机模型…", "Loading on-device model…")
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
        let heard = try await asr.finish(finalChunk: finalAudio)
        // What an engine repeats from the text before the cursor never goes into the field. Consent
        // taken back while it listened doesn't recall what was sent when it connected.
        let sent = currentSettings.speechContext(prep.context)
        // Voice activity is the level the silence timer uses; the length is what was recorded.
        asrResult = ASRResult(text: CursorContext.trimmingEcho(heard.text, context: sent, spoke: stopRes.peakRMS > 0.02,
                                                               seconds: Double(stopRes.audioDurationMs) / 1000),
                              serverAudioDurationMs: heard.serverAudioDurationMs)
        if asrResult.text != heard.text { self.devRecord?.merge("recognition", ["reply": "", "echo_removed": true]) }
        self.devRecord?.event("final", ["text": asrResult.text])
        self.devRecord?.merge("recognition", ["raw_text": asrResult.text])
      } catch {
        self.devRecord?.error(error, step: "recognition")
        let draft = self.recoverableDraft
        effectiveASR?.cancel()
        self.imkBridge.restore(prep)
        // A provider can cancel its own stream while the user still wants the draft.
        guard !Task.isCancelled, self.sessionToken == gen else { return }
        guard !self.abortIfSecure() else { return }
        self.diagnostics?.capture(.recognitionFailed, target: targetBundle)
        if !draft.isEmpty {
          // The system says so when the network went away; any other end is not named.
          let code = (error as? URLError)?.code
          let lost = code == .notConnectedToInternet || code == .networkConnectionLost
          self.saveInterruptedDraft(draft, prep: prep, detail: lost ? "network_lost" : "stream_interrupted",
                                    audioDurationMs: stopRes.audioDurationMs,
                                    recording: heard ? recording : nil)
        } else {
          let cancelled = error is CancellationError
          self.failKeeping(cancelled ? Self.recognitionStopped : error.localizedDescription,
                           title: L("语音识别失败", "Recognition Failed"), fix: cancelled ? nil : .recognition,
                           prep: prep, recording: recording, heard: heard)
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
        let draft = self.recoverableDraft
        // Nobody spoke, and the bubble already says that is why it stopped: nothing failed.
        if draft.isEmpty, self.quietSession == gen {
          self.diagnostics?.record(.noSpeech)
          self.devFinish("no_speech")
          self.hud.hide(keepingNotice: true)
          return
        }
        self.diagnostics?.capture(.recognitionFailed, target: targetBundle)
        if draft.isEmpty, !heard || recording.count < Self.shortestKept {
          // Too little to try again, such as a press by mistake: one line, nothing kept.
          self.devFinish("no_speech")
          self.hud.showNotice(Self.nothingHeard, seconds: 4, outlasting: true)
          self.hud.hide(keepingNotice: true)
        } else if draft.isEmpty {
          self.failKeeping(Self.nothingRecognized, prep: prep, recording: recording, heard: heard)
        } else {
          self.saveInterruptedDraft(draft, prep: prep, detail: "empty_result", audioDurationMs: stopRes.audioDurationMs,
                                    recording: heard ? recording : nil)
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

      // AI Polish (passes frontAppBundleID for context-aware style; graceful fallback on failure)
      self.devRecord?.event("polish_start", ["mode": polishSettings.polishMode.rawValue])
      var polished = await AIPolishService.polish(
        rawText: rawText,
        settings: polishSettings,
        frontAppBundleID: targetBundle,
        fromDictationASR: true,
        oauthGeneration: oauthGeneration,
        consent: consent,
        context: prep.context
      )
      // Cleaned text that repeats the text before the cursor gives way to what was recognized.
      if CursorContext.echoes(polished.text, raw: rawText, context: polishSettings.polishContext(prep.context)) {
        self.devRecord?.merge("polish", ["reply": "", "echo": true])
        polished = PolishResult(text: rawText, usedLLM: polished.usedLLM, error: nil)
      }
      self.devRecord?.event("polish_end", polished.error.map { ["error": $0] } ?? [:])
      let finalMode: PolishMode = consent.allowsPolish ? polishSettings.polishMode : .raw
      if finalMode == .raw {
        polished = PolishResult(text: rawText, usedLLM: false, error: nil)
      }
      guard !Task.isCancelled, self.sessionToken == gen else {
        self.imkBridge.restore(prep)
        return
      }

      guard !self.abortIfSecure() else { return }
      if polished.error != nil { self.diagnostics?.capture(.processingFailed, target: targetBundle) }
      let finalText = polished.text
      let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
      UsageStats.shared.recordSpeech(engine: currentSettings.engineChoice.id, ms: stopRes.audioDurationMs)
      if polished.usedLLM { UsageStats.shared.recordPolish(service: polishSettings.polishServiceChoice.id) }

      await self.deliver(FinalText(
        raw: rawText, final: finalText, prep: prep, polishError: polished.error,
        notPolished: polished.failure?.line(service: PolishFailure.serviceName(polishSettings)), provider: providerDisplay,
        polishMode: finalMode, durationMs: elapsedMs, audioDurationMs: stopRes.audioDurationMs,
        triggeredByFn: triggeredByFn, targetPID: targetPID, targetBundle: targetBundle,
        hadInlineMarked: hadInlineMarked), session: gen)
    }
  }

  /// Esc, quitting or turning dictation off. A lost device keeps its record for the draft it saves.
  func cancelActiveSession(keepingRecord: Bool = false) {
    if isRecordingSessionActive || isProcessing { diagnostics?.record(.voiceCancel) }
    // After live text, the palette says whether the field is back as it was (V2.1-PAL-21).
    let liveText = liveTextShown ? (preparedContext ?? inFlightPrep) : nil
    invalidateSession(restore: liveText == nil)
    if !keepingRecord { devFinish("cancelled") }
    hud.hide()
    if let liveText { reportCancelledLiveText(liveText) }
  }

  /// `draft_left`: the palette could not take its live text back or put the selection back, or the
  /// input method could not confirm the selected text is back (V2.1-PAL-28).
  private func reportCancelledLiveText(_ prep: IMKPrepareResult) {
    let token = sessionToken
    Task { @MainActor [weak self] in
      guard let self else { return }
      let reply = await self.imkBridge.restoreReporting(prep)
      guard reply.reason == "draft_left", self.sessionToken == token, !self.isRecording, !self.isProcessing else { return }
      devLog("dictation", "cancelled; live text may be left")
      self.showFailure(Self.cancelledDraftLeft, title: L("听写已取消，请检查输入框", "Dictation cancelled. Check the field."))
    }
  }

  static var cancelledDraftLeft: String { L("输入框中可能留有部分听写文字，或选中的文字未能恢复。",
                                    "Some dictated text may remain in the field, or the selected text may not be back.") }

  // Invalidate ownership before stopping providers. Cancellation and errors
  // must make exactly the same late callbacks inert, regardless of HUD state.
  func invalidateSession(restore: Bool = true) {
    recordingTape.discard()
    if let id = bubbleRetry {
      bubbleRetry = nil
      retryTasks[id]?.cancel()
    }
    keptCard = nil
    fragments = nil
    sessionToken = UUID()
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
    audioGate.reset()
    inlineMarkedActive = false
    lastInlineMarkedText = ""
    hotKeyManager.unregisterEscape()
    audioRecorder.stop()
    activeASR?.cancel()
    activeASR = nil
    inFlightProcessingASR?.cancel()
    inFlightProcessingASR = nil
    if restore, let prep = preparedContext ?? inFlightPrep {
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
  static func page(for fix: FailureFix) -> StudioPage? {
    switch fix {
    case .microphoneAccess: nil
    case .microphone, .recognition: .dictation
    }
  }

  /// Every failure card goes through here. The message says what happened and what to do next.
  /// When a setting fixes it, the card names the setting and opens it when clicked.
  func showFailure(_ message: String, title: String = L("听写未完成", "Dictation Failed"),
                           fix: FailureFix? = nil, autoDismissSeconds: TimeInterval = 4.5) {
    devFailed(message, title: title)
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
    if let page = Self.page(for: shown.fix) { onRequestOpen?(.page(page)) } else { SystemLinks.openMicrophonePrivacy() }
  }

  func startSafetyTimers() {
    stopSafetyTimers()
    let id = sessionToken
    lastVoiceActivityUptime = ProcessInfo.processInfo.systemUptime
    // Each engine has a limit it can take; the bubble counts down its last minute.
    let limit = RecordingLimit.duration(for: settingsAtStart ?? settings)
    hud.showRecordingWindow(DateInterval(start: Date(), duration: limit))
    maxDurationTimer = Timer.scheduledTimer(withTimeInterval: limit, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.sessionToken == id, self.isRecordingSessionActive else { return }
        self.stopByItself(RecordingLimit.reached(limit))
      }
    }
    // Non-streaming providers only return text after finish, including quiet speech.
    silenceWatchTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.sessionToken == id, self.shortcutSession.handsFree,
              ProcessInfo.processInfo.systemUptime - self.lastVoiceActivityUptime >= RecordingLimit.silence else { return }
        self.quietSession = id
        self.stopByItself(RecordingLimit.silenced)
      }
    }
  }

  /// Ends a recording that reached its limit or went quiet, keeps what was said like a stop by
  /// hand, and says why in the bubble, also for a moment after the text has gone in.
  private func stopByItself(_ reason: String) {
    devStopReason(quietSession == sessionToken ? "silence" : "limit")
    stopAndCommitSession()
    guard isProcessing else { return }
    hud.showNotice(reason, seconds: 5, outlasting: true)
  }

  private func stopSafetyTimers() {
    maxDurationTimer?.invalidate()
    maxDurationTimer = nil
    silenceWatchTimer?.invalidate()
    silenceWatchTimer = nil
    hud.showRecordingWindow(nil)
  }
}

// The developer edition's record of each dictation. Every call is a no-op without one.
extension DictationCoordinator {
  /// Starts the record once secure input was checked.
  func devBegin(_ id: UUID, key: HotKeySpec?) {
    devRecord?.finish(outcome: "replaced")
    let s = settingsAtStart ?? settings
    devRecord = DeveloperArchive.shared.begin(id: id, pressUptime: sessionStartUptime, started: Date())
    guard let record = devRecord else { return }
    record.merge("trigger", ["key": key?.displayString ?? "", "fn": sessionTriggeredByFn, "mode": s.triggerMode.rawValue])
    record.merge("engine", Self.devEngine(s))
    if let data = try? JSONEncoder().encode(s), let json = try? JSONSerialization.jsonObject(with: data) {
      record.set("settings", json)
    }
    record.event("pressed")
    devLog("dictation", "start \(id.uuidString.prefix(8)) engine=\(s.asrProvider.rawValue) mode=\(s.triggerMode.rawValue)")
  }

  static func devEngine(_ s: AppSettings) -> [String: Any] {
    let model: String = switch s.asrProvider {
    case .doubao: s.doubaoResourceID
    case .dashscopeRealtime: s.dashscopeASRModel
    case .openAICompatible: s.openAIASRModel
    case .qwenMLX: s.qwenModelID
    case .appleSpeech: s.appleSpeechLocale
    }
    let offered = s.usesLocalRecognition || (s.allowCloudVocabulary && s.cloudASRSupportsVocabulary)
    var fields: [String: Any] = ["provider": s.asrProvider.rawValue, "name": s.activeASRDisplayName, "model": model,
                                 "host": s.audioDestination, "streaming": s.asrProvider.isStreaming]
    if offered { fields["hints"] = s.personalTerms }
    return fields
  }

  /// Why recording stopped; the first reason wins.
  func devStopReason(_ reason: String) {
    guard let record = devRecord, devStopReasonSet != record.id else { return }
    devStopReasonSet = record.id
    record.merge("trigger", ["stop_reason": reason, "hands_free": shortcutSession.handsFree])
  }

  /// Recording stopped: the audio's facts, and a first dictation.json in case 小飞鼠 stops before the end.
  func devStopped(_ stop: AudioStopResult) {
    guard let record = devRecord else { return }
    record.appendPCM(stop.remainingPCM)
    record.merge("target", ["name": sessionTargetName, "bundle_id": sessionTargetBundle,
                            "switched_apps": sessionWorkspaceSwitched])
    record.merge("audio", ["duration_ms": stop.audioDurationMs, "peak_rms": Double(stop.peakRMS),
                           "pauses": stop.pauseCount, "pause_ms": stop.pauseDurationMs,
                           "pcm_bytes": stop.totalPCMBytes, "has_signal": stop.containsSignal])
    record.event("stopped")
    record.save()
    devLog("dictation", "stopped audio=\(stop.audioDurationMs)ms pauses=\(stop.pauseCount) bytes=\(stop.totalPCMBytes)")
  }

  /// The last write of the record.
  func devFinish(_ outcome: String, _ fields: [String: Any] = [:]) {
    guard let record = devRecord else { return }
    devRecord = nil
    // An Fn chord or a tap that recorded nothing leaves only a log line.
    if outcome == "cancelled", !record.hasAudio {
      record.discard()
      devLog("dictation", "cancelled before any audio")
      return
    }
    record.merge("target", ["switched_apps": sessionWorkspaceSwitched])
    record.finish(outcome: outcome, fields)
    devLog("dictation", "end \(record.id.uuidString.prefix(8)) \(outcome) \(fields["reason"] as? String ?? "")")
  }

  /// A failure the person sees ends the record, word for word.
  func devFailed(_ message: String, title: String) {
    devLog("failure", "\(title): \(message)")
    devFinish("failed", ["message": message, "title": title])
  }

  /// Secure input: nothing of this dictation stays, and the log says only why it stopped.
  func devDiscard() {
    guard let record = devRecord else { return }
    devRecord = nil
    record.discard()
    devLog("dictation", "secure input stopped a dictation")
  }
}
