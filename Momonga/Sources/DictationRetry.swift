import Foundation
import os

// A dictation that couldn't be recognized keeps its recording: the bubble and 听写记录 offer
// 「再试一次」, which recognizes it again with the engine, key and consent of now.
extension DictationCoordinator {
  /// Streaming services take recorded audio no faster than it was spoken: 豆包 asks for packets of
  /// 100–200 ms every 100–200 ms, and 百炼's examples send 100 ms every 100 ms.
  static let retryPacket = Duration.milliseconds(200)
  static let retryPacketBytes = 6400

  /// Ends a failed dictation. With speech in its recording, the recording stays with an entry of
  /// 听写记录 and the card offers 「再试一次」; otherwise the card only says what happened.
  func failKeeping(_ message: String, title: String = L("听写未完成", "Dictation Failed"), fix: FailureFix? = nil,
                   prep: IMKPrepareResult?, recording: Data, heard: Bool, autoDismissSeconds: TimeInterval = 4.5) {
    guard heard, !recording.isEmpty, !audioGate.blockIfSecure() else {
      showFailure(message, title: title, fix: fix, autoDismissSeconds: autoDismissSeconds)
      return
    }
    let s = settingsAtStart ?? settings
    let name = sessionTargetName.isEmpty ? sessionTargetBundle : sessionTargetName
    let record = DictationRecord(
      id: devRecord?.id ?? UUID(), rawText: "", finalText: "", appName: name, appBundleID: sessionTargetBundle,
      delivered: false, failReason: DictationRecord.unrecognized, failDetail: message,
      providerName: s.activeASRDisplayName, polishMode: .raw,
      durationMs: Int(Date().timeIntervalSince(sessionStartTime) * 1000), audioDurationMs: recording.count / 32)
    keepRecording(recording, for: record.id)
    appendHistoryEntry(record)
    devRecord?.merge("recognition", ["kept_recording": true])
    showKept(record.id, message: message, fix: fix, prep: prep)
  }

  /// The same as `failKeeping` while recording: the recording ends with what it has.
  func abortKeeping(_ message: String, fix: FailureFix? = nil) {
    let recording = recordingTape.take()
    let heard = sessionHeardVoice
    let prep = preparedContext
    invalidateSession()
    failKeeping(message, fix: fix, prep: prep, recording: recording, heard: heard)
  }

  /// The engine stopped while the person was still speaking. The recording goes on and is kept
  /// when it ends, together with any text so far.
  func recognitionStopped(_ error: Error) {
    guard recognitionLost == nil else { return }
    recognitionLost = error
    hud.showNotice(L("识别中断了，说完后录音会保留", "Recognition stopped. The recording will be kept."), seconds: 6)
  }

  func showKept(_ id: UUID, message: String, fix: FailureFix?, prep: IMKPrepareResult?) {
    devFailed(message, title: L("没能识别，录音已保留", "Couldn't Recognize · Recording Kept"))
    let hint = fix.map { fix in
      Self.page(for: fix).map { L("点按打开“\($0.label)”", "Click to open \($0.label)") }
        ?? L("点按打开系统设置", "Click to open System Settings")
    }
    let card = hud.showFallback(text: message, title: L("没能识别，录音已保留", "Couldn't Recognize · Recording Kept"),
                                hint: hint, isError: true, clickable: fix != nil, retriesRecognition: true,
                                placement: settings.hudScreenPlacement, autoDismissSeconds: 20)
    failureFix = fix.map { (card, $0) }
    keptCard = (card, id, prep)
  }

  /// Handles a button of the card that offers 「再试一次」. False when the card isn't that one.
  func keptCardAction(_ action: HUDViewModel.FallbackAction, card: UUID) -> Bool {
    guard let kept = keptCard, kept.card == card else { return false }
    // A draft card keeps its history and close buttons.
    if action != .retry && fallback?.id == card { return false }
    keptCard = nil
    failureFix = nil
    switch action {
    case .retry:
      fallback = nil
      retryRecognition(kept.record, inBubble: true, target: kept.prep)
    case .history:
      hud.hideIfFallback(id: card)
      onRequestOpen?(.history)
    case .dismiss:
      hud.hideIfFallback(id: card)
    }
    return true
  }

  /// Why a new try with `s` can't start, or nil.
  func retryRefusal(_ s: AppSettings, recordedMs: Int) -> (message: String, fix: FailureFix?)? {
    guard s.dictationEnabled else { return (L("请先打开听写，再试一次。", "Turn on dictation, then try again."), nil) }
    if s.asrProvider == .qwenMLX && QwenLocalModelManager.shared.requiresSelection(s) {
      return (L("请在“设置 › 听写 › 识别”中安装或选择一个可用的本机模型。", "Install or choose a model in Settings › Dictation › Recognition."),
              .recognition)
    }
    let limit = RecordingLimit.duration(for: s)
    if Double(recordedMs) / 1000 > limit {
      let minutes = Int((limit / 60).rounded())
      let length = RecordRow.durationText(recordedMs)
      return (L("这段录音有 \(length)，“\(s.activeASRDisplayName)”最多识别 \(minutes) 分钟。请换一个识别服务再试。",
                "This recording is \(length) long, and \(s.activeASRDisplayName) takes up to \(minutes) min. Choose another engine and try again."),
              .recognition)
    }
    return nil
  }

  /// Recognizes the kept recording of `id` again. From the bubble, the bubble shows the try, Esc
  /// stops it, and the text goes to `target`, where it was meant to go, by the rules of
  /// 「重新填入」. From 听写记录 the text is only listed, to copy.
  func retryRecognition(_ id: UUID, inBubble: Bool = false, target: IMKPrepareResult? = nil) {
    guard retryTasks[id] == nil, let record = history.first(where: { $0.id == id }) else { return }
    SecretFieldFlusher.flushAll()
    var s = settings
    s.asrProvider = effectiveEngine
    let consent = requestConsent
    func refuse(_ message: String, fix: FailureFix?) {
      retryNotes[id] = message
      if inBubble { showKept(id, message: message, fix: fix, prep: target) }
    }
    guard let pcm = keptRecordings.pcm(for: id) else {
      refuse(L("录音读取失败，请重试。", "Couldn't read the recording. Try again."), fix: nil)
      return
    }
    let recordedMs = pcm.count / 32
    if let refusal = retryRefusal(s, recordedMs: recordedMs) {
      refuse(refusal.message, fix: refusal.fix)
      return
    }
    let paced = s.asrProvider == .doubao || s.asrProvider == .dashscopeRealtime
    retryNotes[id] = nil
    retrying[id] = Retrying(progress: paced ? 0 : nil)
    if inBubble {
      bubbleRetry = id
      hotKeyManager.registerTemporaryEscape()
      hud.showPolishing(label: Self.retryLabel(paced ? 0 : nil), placement: settings.hudScreenPlacement)
    }
    retryTasks[id] = Task { [weak self] in
      guard let self else { return }
      defer {
        self.retryTasks[id] = nil
        self.retrying[id] = nil
        if self.bubbleRetry == id {
          self.bubbleRetry = nil
          if !self.isRecordingSessionActive && !self.isProcessing && self.retryCommitTask == nil {
            self.hotKeyManager.unregisterEscape()
          }
        }
      }
      let heard: Result<String, Error>
      do {
        heard = .success(try await self.recognize(pcm, settings: s, consent: consent, paced: paced) { progress in
          self.retrying[id]?.progress = progress
          if self.bubbleRetry == id { self.hud.updatePolishing(label: Self.retryLabel(progress)) }
        })
      } catch {
        heard = .failure(error)
      }
      // Esc, a deleted entry or dictation turned off: the recording stays as it was.
      guard !Task.isCancelled else { return }
      let raw = ((try? heard.get()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      guard !raw.isEmpty else {
        let message: String
        switch heard {
        case .failure(let error):
          message = error is CancellationError ? L("识别中断，请重试。", "Recognition stopped. Please try again.") : error.localizedDescription
        case .success: message = L("未识别到文字，请重试。", "No speech recognized. Please try again.")
        }
        DeveloperArchive.shared.amend(id: id, action: "recognized_again", ["engine": s.asrProvider.rawValue, "error": message])
        self.retryNotes[id] = message
        if self.bubbleRetry == id { self.showKept(id, message: message, fix: .recognition, prep: target) }
        return
      }
      let polishSettings = consent.applying(to: s)
      var polished = await AIPolishService.polish(
        rawText: raw, settings: polishSettings, frontAppBundleID: record.appBundleID, fromDictationASR: true,
        oauthGeneration: OpenAIOAuthManager.generation(for: s), consent: consent)
      let mode: PolishMode = consent.allowsPolish ? polishSettings.polishMode : .raw
      if mode == .raw { polished = PolishResult(text: raw, usedLLM: false, error: nil) }
      guard !Task.isCancelled else { return }
      // The recording counts once, for the engine that recognized it.
      UsageStats.shared.recordSpeech(engine: s.engineChoice.id, ms: recordedMs)
      if polished.usedLLM { UsageStats.shared.recordPolish(service: polishSettings.polishServiceChoice.id) }
      DeveloperArchive.shared.amend(id: id, action: "recognized_again",
                                    ["engine": s.asrProvider.rawValue, "raw_text": raw, "text": polished.text])
      guard self.recognized(id, raw: raw, final: polished.text, polishError: polished.error,
                            provider: s.activeASRDisplayName, mode: mode) else { return }
      guard self.bubbleRetry == id else { return }
      self.bubbleRetry = nil
      if let prep = target {
        self.insertAgain(Draft(text: polished.text, prep: prep, recordID: id, alreadyCopied: false,
                               startedFrom: prep.previousInputSource),
                         label: L("正在填入…", "Inserting…"))
      } else {
        let card = self.hud.showFallback(text: polished.text, title: L("未能填入，可复制下方文字", "Couldn't insert · Copy the text below"),
                                         placement: self.settings.hudScreenPlacement)
        self.fallback = (card, nil)
      }
    }
  }

  static func retryLabel(_ progress: Double?) -> String {
    guard let progress else { return L("再试一次…", "Trying Again…") }
    return L("再试一次… \(Int(progress * 100))%", "Trying Again… \(Int(progress * 100))%")
  }

  /// Sends `pcm` to a new session of the engine in `s`, in packets, no faster than spoken where
  /// `paced`, and returns what it heard. `progress` follows paced sending.
  func recognize(_ pcm: Data, settings s: AppSettings, consent: DictationConsent, paced: Bool,
                 progress: @escaping @MainActor (Double) -> Void) async throws -> String {
    let asr = makeASRSession(for: s, consent: consent)
    let failed = OSAllocatedUnfairLock<Error?>(initialState: nil)
    asr.onError = { error in failed.withLock { $0 = error } }
    do {
      return try await withTaskCancellationHandler {
        try await asr.start()
        let started = ContinuousClock.now
        var offset = 0
        var packets = 0
        while offset < pcm.count {
          try Task.checkCancellation()
          if let error = failed.withLock({ $0 }) { throw error }
          let end = min(offset + Self.retryPacketBytes, pcm.count)
          asr.sendAudioChunk(pcm.subdata(in: offset..<end))
          offset = end
          packets += 1
          if paced {
            progress(Double(offset) / Double(pcm.count))
            try await Task.sleep(until: started + Self.retryPacket * packets, clock: .continuous)
          }
        }
        return try await asr.finish(finalChunk: Data()).text
      } onCancel: {
        asr.cancel()
      }
    } catch {
      asr.cancel()
      throw error
    }
  }

  /// The entry of `id` becomes an ordinary one with its text, and its recording goes. False when
  /// the entry was deleted meanwhile.
  func recognized(_ id: UUID, raw: String, final: String, polishError: String?, provider: String, mode: PolishMode) -> Bool {
    guard let idx = history.firstIndex(where: { $0.id == id }) else {
      forgetKept(id)
      return false
    }
    let old = history[idx]
    history[idx] = DictationRecord(
      id: old.id, timestamp: old.timestamp, rawText: raw, finalText: final, appName: old.appName,
      appBundleID: old.appBundleID, delivered: false, polishError: polishError, providerName: provider,
      polishMode: mode, durationMs: old.durationMs, audioDurationMs: old.audioDurationMs)
    // The entry is saved before its recording goes; a crash in between leaves a file the next start removes.
    saveHistoryEntryChange(id)
    forgetKept(id)
    return true
  }
}
