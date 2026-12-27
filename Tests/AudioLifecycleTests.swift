import AppKit
import Darwin
import Foundation
import os

enum AudioPauseTests {
  static func run() {
    // At 16 kHz one sample separates a short gap from a half-second pause.
    // Splitting the same silence into different tap sizes must not change it.
    for samples in [0, 7999, 8000, 8001, 16000, 24017] {
      for chunk in [1, 317, 2048, 32000] {
        var activity = AudioRecorder.VoiceActivity()
        activity.record(rms: 0, pcmBytes: 32000)
        activity.record(rms: 0.09, pcmBytes: 256)
        for offset in stride(from: 0, to: samples, by: chunk) {
          activity.record(rms: 0.08, pcmBytes: min(chunk, samples - offset) * 2)
        }
        precondition(activity.result(remainingPCM: Data()).pauseCount == 0)
        activity.record(rms: 0.15, pcmBytes: 192)
        activity.record(rms: 0, pcmBytes: 64000)
        let pcm = Data([42, 0])
        let result = activity.result(remainingPCM: pcm)
        precondition(result.pauseCount == (samples >= 8000 ? 1 : 0))
        precondition(result.pauseDurationMs == (samples >= 8000 ? samples / 16 : 0))
        precondition(result.activeVoiceFrames == 2 && result.peakRMS == 0.15)
        precondition(result.totalPCMBytes == 96448 + samples * 2 && result.remainingPCM == pcm)
        precondition(result.audioDurationMs == result.totalPCMBytes / 32)
      }
    }
    var activity = AudioRecorder.VoiceActivity()
    activity.record(rms: 0, pcmBytes: 64000)
    precondition(activity.result(remainingPCM: Data()).pauseCount == 0)
    activity.record(rms: 0.1, pcmBytes: 320)
    for samples in [8008, 7999, 8008] {
      activity.record(rms: 0, pcmBytes: samples * 2)
      activity.record(rms: 0.1, pcmBytes: 320)
    }
    let result = activity.result(remainingPCM: Data())
    precondition(result.pauseCount == 2 && result.pauseDurationMs == 1001)
    precondition(result.activeVoiceFrames == 4)
  }
}

enum AudioLifecycleTests {
  @MainActor static func run() async throws {
    AudioPauseTests.run()
    historyRetention()
    await fnChords()
    await microphoneStandIn()
    failureCards()
    await escapeWhileProcessing()
    await systemInterruptions()
    secureInput()
    secureDuringFlush()
    await revokePendingPolish()
    await polishFallback()
    await recordingTimers()
    speechSettings()
    await coldBoot()
    try await commitOwnership()
    try await workspaceRoundTrip()
    secureInputElsewhere()
    await unverifiedDelivery()
    await notPolishedNotice()
    await draftTitles()
    try await workspaceWithDraft()
    await liveTextFailures()
    await uninterruptedDelivery()
    await switchedTranscript()
    await noClientHint()
    await noClientHintAfterAutomaticRetry()
    await failedInsertion()
    await interruptedDrafts()
    await interruptionDiagnostics()
    await unconfirmedInsertion()
    await manualRetry()
    await fallbackOwnership()
    await retryTiming()
    try await previews()
    try configuration()
    downloadResponses()
    try await unlock()
    try await oauthRetry()
    try await callbackSocket()
    try await streaming()
    print("Voice: secure input, engine switching, cold boot, completion requests, OAuth and WebSocket lifecycles passed")
  }

  @MainActor private static func speechSettings() {
    for provider in ASRProviderKind.allCases {
      var current = AppSettings()
      current.dictationEnabled = true
      current.asrProvider = provider
      for target in ASRProviderKind.allCases {
        for changes in 0..<16 {
          var next = current
          next.asrProvider = target
          if changes & 1 != 0 { next.qwenModelID += "-other" }
          if changes & 2 != 0 { next.appleSpeechLocale = "en_US" }
          if changes & 4 != 0 { next.audioInputPreference = .specific }
          if changes & 8 != 0 { next.preferredMicUID = "fixture" }
          next.persistHistoryToDisk.toggle()
          precondition(DictationCoordinator.canApplySettings(next, replacing: current, busy: false))
          precondition(DictationCoordinator.canApplySettings(next, replacing: current, busy: true) ==
                       (provider == target && changes == 0))
          next.dictationEnabled = false
          precondition(DictationCoordinator.canApplySettings(next, replacing: current, busy: true))
        }
      }
    }
  }

  @MainActor private static func oauthRetry() async throws {
    let original = OpenAIOAuthSession(accessToken: "original", refreshToken: "fixture", expiresAt: .distantFuture, clientID: "test")
    var replacement = original
    replacement.accessToken = "replacement"
    for status in [200, 401, 403] {
      for change in ["none", "before", "first", "retry"] {
        var sends: [String] = []
        var refreshes = 0
        let manager = OpenAIOAuthManager(session: original, load: { replacement },
          save: { _ in true }, remove: { true }, refresh: { session in
            refreshes += 1
            precondition(session == original)
            var renewed = session
            renewed.accessToken = "renewed"
            return renewed
          }, revoke: { _ in })
        let generation = manager.sessionGeneration
        func switchAccount() {
          manager.signOut()
          manager.reloadFromKeychainIfNeeded()
          precondition(manager.session == replacement)
        }
        if change == "before" { switchAccount() }
        let shouldRetry = status == 401 && (change == "none" || change == "retry")
        let cancelled = change == "before" || change == "first" || (change == "retry" && shouldRetry)
        do {
          let _ = try await manager.sendAuthorized(generation: generation) { token in
            sends.append(token)
            if change == (sends.count == 1 ? "first" : "retry") { switchAccount() }
            let response = HTTPURLResponse(url: URL(string: "https://example.invalid")!, statusCode: status,
                                           httpVersion: nil, headerFields: nil)!
            return (Data(), response)
          }
          precondition(!cancelled)
        } catch is CancellationError {
          precondition(cancelled)
        }
        precondition(refreshes == (shouldRetry ? 1 : 0))
        precondition(sends == (change == "before" ? [] : shouldRetry ? ["original", "renewed"] : ["original"]))
      }
    }
  }

  private static func secureInput() {
    let secure = OSAllocatedUnfairLock(initialState: false)
    let gate = AudioStreamGate(isSecureInput: { secure.withLock { $0 } })
    let first = Data([1, 2]), second = Data([3, 4])
    for releaseEarly in [false, true] {
      for explicitDenial in [false, true] {
        let sink = Sink()
        precondition(gate.beginSession())
        gate.setASR(sink)
        gate.ingestChunk(first)
        if releaseEarly {
          let drain = gate.stopAndDrainPreBuffer()
          precondition(!drain.wasReady && drain.queued == [first])
        }
        secure.withLock { $0 = !explicitDenial }
        precondition(gate.blockIfSecure(reason: explicitDenial ? "secure_input" : nil))
        secure.withLock { $0 = false }
        // Neither a late handshake nor returning to a non-secure field revives this session.
        precondition(!gate.markReadyAndFlush())
        gate.ingestChunk(second)
        precondition(gate.stopAndDrainPreBuffer().queued.isEmpty)
        precondition(gate.blockIfSecure() && sink.chunks.isEmpty)
      }
    }

    let sink = Sink()
    precondition(gate.beginSession())
    gate.setASR(sink)
    gate.ingestChunk(first)
    precondition(!gate.blockIfSecure(reason: "no_client") && gate.markReadyAndFlush())
    precondition(!gate.blockIfSecure() && sink.chunks == [first])
    secure.withLock { $0 = true }
    gate.ingestChunk(second)
    precondition(gate.stopAndDrainPreBuffer().queued.isEmpty)
    secure.withLock { $0 = false }
    precondition(gate.blockIfSecure() && sink.chunks == [first])
    precondition(gate.beginSession() && !gate.blockIfSecure())
  }

  // Switch into a secure field *inside* delivery. A single security check at the
  // start of the flush would leak every remaining packet from the prebuffer.
  private static func secureDuringFlush() {
    final class InterruptingSink: ASRSession {
      var chunks: [Data] = []
      var onPartialText: ((String) -> Void)?
      var afterSend: ((Int) -> Void)?
      func start() async throws {}
      func sendAudioChunk(_ data: Data) { chunks.append(data); afterSend?(chunks.count) }
      func finish(finalChunk: Data) async throws -> ASRResult { ASRResult(text: "") }
      func cancel() {}
    }
    let secure = OSAllocatedUnfairLock(initialState: false)
    let gate = AudioStreamGate(isSecureInput: { secure.withLock { $0 } })
    let packets = (1...8).map { Data([UInt8($0), 0]) }
    for buffered in 0...packets.count {
      for cut in 1...packets.count {
        let sink = InterruptingSink()
        sink.afterSend = { if $0 == cut { secure.withLock { $0 = true } } }
        precondition(gate.beginSession())
        gate.setASR(sink)
        packets.prefix(buffered).forEach(gate.ingestChunk)
        precondition(gate.markReadyAndFlush())
        packets.dropFirst(buffered).forEach(gate.ingestChunk)
        let end = gate.stopAndDrainPreBuffer()
        precondition(end.queued.isEmpty && gate.blockIfSecure() && sink.chunks == Array(packets.prefix(cut)))
        secure.withLock { $0 = false }
        gate.setASR(sink)
        precondition(!gate.markReadyAndFlush())
        let recovered = Sink()
        precondition(gate.beginSession())
        gate.setASR(recovered)
        precondition(gate.markReadyAndFlush())
        gate.ingestChunk(Data([99, 0]))
        precondition(gate.stopAndDrainPreBuffer().wasReady && recovered.chunks == [Data([99, 0])])
      }
    }
  }

  @MainActor private static func commitOwnership() async throws {
    // The first commit may be suspended while the editor calls back into the
    // app. Neither a duplicate final nor a late partial may target that session.
    for inline in [true, false] {
      let original = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: !inline)
      let next = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
      var commits = 0, restores = 0
      var firstID: UUID?
      weak var owner: IMKBridgeClient?
      let bridge = IMKBridgeClient(testExchange: { request in
        if request.operation == .restore {
          precondition(request.session == firstID)
          restores += 1
          return IMKReply()
        }
        precondition(request.operation == .commit)
        commits += 1
        if commits == 1 {
          firstID = request.session
          let duplicate = await owner!.commit(text: "duplicate", prep: original)
          precondition(!duplicate.ok && commits == 1)
          precondition(!owner!.updateMarkedText("stale", prep: original))
          owner!.setTestSession(next)
          return IMKBridgeClient.transportFailure(IMKSocket.Failure.peerClosed, operation: .commit, sent: true)
        }
        precondition(request.session != firstID && request.text == "next")
        return .failure("secure_input")
      })
      owner = bridge
      bridge.setTestSession(original)
      let lost = await bridge.commit(text: "first", prep: original)
      precondition(!lost.ok && lost.reason == "insert_unconfirmed")
      for _ in 0..<500 where restores == 0 { try await Task.sleep(for: .milliseconds(2)) }
      let denied = await bridge.commit(text: "next", prep: next)
      precondition(!denied.ok && denied.reason == "secure_input" && restores == 1 && commits == 2)
    }
    // The same socket failure before dispatch must keep ordinary recovery.
    for operation in [IMKRequest.Operation.prepare, .preview, .commit] {
      for sent in [false, true] where !sent || operation != .commit {
        let failure = IMKBridgeClient.transportFailure(IMKSocket.Failure.peerClosed, operation: operation, sent: sent)
        precondition(!failure.ok && failure.reason == "bridge_timeout" && failure.reasonDetail == "peer_closed")
      }
    }
  }

  private final class Transcript: ASRSession {
    let final: @MainActor () throws -> String
    var duringFinish: [String] = []
    init(_ final: @escaping @MainActor () throws -> String = { "测试草稿" }) { self.final = final }
    var onPartialText: ((String) -> Void)?
    func start() async throws {}
    func sendAudioChunk(_ data: Data) {}
    func finish(finalChunk: Data) async throws -> ASRResult {
      for text in duringFinish { onPartialText?(text) }
      return ASRResult(text: try await final())
    }
    func cancel() {}
  }

  @MainActor private static func revokePendingPolish() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    for reenable in [false, true] {
      var commits = [String]()
      let bridge = IMKBridgeClient(testExchange: { request in
        if request.operation == .commit { commits.append(request.text) }
        return IMKReply()
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, testStore: SettingsStore(base: home))
      owner.settings.dictationEnabled = true
      // An invalid endpoint would yield a polish error without reading a key or contacting any service.
      owner.settings.llmBaseURL = "invalid"
      let text = "保留原文 Keep Original"
      let asr = Transcript {
        owner.updateSettings { $0.switchPolishMode(to: .raw) }
        if reenable { owner.updateSettings { $0.switchPolishMode(to: .smart) } }
        return text
      }
      _ = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: asr, activations: [],
                                           secure: false, initialPolish: .smart)
      precondition(commits == [text] && owner.history.first?.polishMode == .raw && owner.history.first?.polishError == nil)
    }
  }

  @MainActor private static func recordingTimers() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    var failures: [String] = []
    let early = DictationCoordinator(testRimeConfig: manager,
      testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }))
    let warning = early.testPendingCaptureRelease()
    guard !early.isProcessing, !early.isRecording, case .fallback(_, _, _, _, true, false, false) = warning.state
    else { preconditionFailure("Release blocked while waiting for microphone permission") }
    _ = await early.testFinishRecording(.fixture(ok: true, previous: nil), asr: Transcript(),
      activations: [], secure: false)
    precondition(early.history.first?.delivered == true)
    for (quiet, stale, level) in [(nil, true, nil), (30, true, nil), (29, false, nil),
                                   (30, false, 0.061)] as [(TimeInterval?, Bool, Float?)] {
      let owner = DictationCoordinator(testRimeConfig: manager)
      owner.settings.soundFeedbackEnabled = false
      let (vm, _) = owner.testBeginPreview(nil, inline: false)
      owner.isRecording = true
      owner.testFireSafetyTimer(quietFor: quiet, stale: stale, level: level)
      await Task.yield()
      if !owner.isRecording || !owner.history.isEmpty { failures.append("stale / early: \(String(describing: quiet))") }
      // The bubble knows when this engine's limit comes, to count down its last minute.
      if vm.recordingWindow?.duration != RecordingLimit.duration(for: owner.settings) || vm.notice != nil {
        failures.append("window: \(String(describing: vm.recordingWindow))")
      }
      owner.cancelActiveSession()
      if vm.recordingWindow != nil { failures.append("window kept after cancel") }
    }

    for amplitude: Int16 in [0, 40, 130, 300, 500] {
      let signal = [Int16](repeating: amplitude, count: 320).withUnsafeBytes { Data($0) }
      let level = AudioLevel.of(int16PCM: signal)
      for timer in DictationCoordinator.TimerLimit.allCases {
        for draft in ["", "草稿 draft"] {
          var activity = AudioRecorder.VoiceActivity()
          activity.record(rms: level, pcm: signal)
          let duration = timer == .silence ? 30 : 30 * 60
          activity.record(rms: 0, pcmBytes: duration * 32000 - signal.count)
          let expected = amplitude == 0 && draft.isEmpty ? [] : ["终稿 final"]
          var commits: [String] = []
          let owner = DictationCoordinator(testRimeConfig: manager, testBridge: IMKBridgeClient(testExchange: { request in
            if request.operation == .commit { commits.append(request.text) }
            return IMKReply()
          }))
          owner.testAudioResult = activity.result(remainingPCM: Data())
          let vm = await owner.testFinishRecording(.fixture(ok: true, previous: nil),
            asr: Transcript { "终稿 final" }, activations: [], secure: false, partial: draft, stopTimer: timer)
          if commits != expected || owner.history.map(\.finalText) != expected || (expected.isEmpty && !vm.isPresented) {
            failures.append("level=\(level), draft=\(!draft.isEmpty), commits=\(commits)")
          }
          // Once the text is in, the bubble still says why the recording stopped. Apple's speech
          // streams, so its limit is 30 minutes. Without anything to type, the failure card says it.
          let reason = timer == .silence ? RecordingLimit.silenced : RecordingLimit.reached(30 * 60)
          if expected.isEmpty ? vm.notice != nil : (vm.state != .notice || vm.notice != reason || !vm.isPresented) {
            failures.append("reason: \(timer), \(String(describing: vm.notice)), \(vm.state)")
          }
          owner.cancelActiveSession()
        }
      }
    }
    // Room noise and nobody speaking: the bubble only says why it stopped. A recording that ran to
    // its limit and has no text did fail.
    for timer in DictationCoordinator.TimerLimit.allCases {
      let hum = [Int16](repeating: 130, count: 320).withUnsafeBytes { Data($0) }
      var activity = AudioRecorder.VoiceActivity()
      activity.record(rms: AudioLevel.of(int16PCM: hum), pcm: hum)
      activity.record(rms: 0, pcmBytes: 30 * 32000)
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }))
      owner.testAudioResult = activity.result(remainingPCM: Data())
      let vm = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: Transcript { "" },
        activations: [], secure: false, stopTimer: timer)
      let onlyReason = vm.state == .notice && vm.notice == RecordingLimit.silenced && vm.isPresented
      if onlyReason != (timer == .silence) || !owner.history.isEmpty { failures.append("no speech: \(timer), \(vm.state)") }
      owner.cancelActiveSession()
    }
    precondition(failures.isEmpty, "Recording timeout failures: \(failures)")
    print("Recording timers: 30 s silence, each engine's limit, why it stopped, very quiet audio, recovery and stale callbacks passed")
  }

  /// A polish that fails or runs out of time still types the transcript as it was said, and the
  /// record keeps why it wasn't polished.
  @MainActor private static func polishFallback() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let keychain = KeychainStore.testRead
    KeychainStore.testRead = { _ in .notFound }
    // A server on this Mac that takes the request and never answers.
    let silent = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(silent, $0, length) == 0 && listen(silent, 4) == 0 && getsockname(silent, $0, &length) == 0
      }
    }
    precondition(silent >= 0 && bound)
    AIPolishService.testTimeout = 0.5
    defer {
      AIPolishService.testTimeout = nil
      KeychainStore.testRead = keychain
      close(silent)
      try? FileManager.default.removeItem(at: home)
    }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let port = UInt16(bigEndian: address.sin_port)
    for (url, label) in [("http://127.0.0.1:\(port)/v1", "no answer"), ("http://127.0.0.1:1/v1", "refused")] {
      var commits = [String]()
      let bridge = IMKBridgeClient(testExchange: { request in
        if request.operation == .commit { commits.append(request.text) }
        return IMKReply()
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, testStore: SettingsStore(base: home))
      owner.settings.dictationEnabled = true
      owner.settings.llmProvider = .custom
      owner.settings.llmBaseURL = url
      owner.settings.llmModel = "model"
      let text = "原样填入 As Said"
      let start = ContinuousClock.now
      _ = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: Transcript { text }, activations: [],
                                           secure: false, initialPolish: .smart)
      precondition(commits == [text], "\(label): \(commits)")
      precondition(owner.history.first?.finalText == text && owner.history.first?.polishError != nil, label)
      precondition(ContinuousClock.now - start < .seconds(10), "\(label) waited too long")
    }
  }

  @MainActor private static func interruptedDrafts() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    var failures: [String] = []
    for mode in ["empty", "late", "disconnect", "device", "secureDevice", "cancel", "final", "foreign"] {
      var commits: [String] = []
      let bridge = IMKBridgeClient(testExchange: { request in
        if request.operation == .commit { commits.append(request.text) }
        return IMKReply()
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
      let board = owner.testPasteboard
      defer { board.releaseGlobally() }
      owner.settings.autoCopyOnFallback = true
      board.setString("original", forType: .string)
      let device = mode == "device" || mode == "secureDevice"
      let foreign = mode == "foreign"
      let asr = Transcript {
        if mode == "cancel" { owner.cancelActiveSession() }
        if mode == "disconnect" || mode == "cancel" { throw CancellationError() }
        return mode == "final" || foreign ? "终稿" : "   "
      }
      if !device && mode != "empty" { asr.duringFinish = ["起初", "保留这句", ""] }
      let prep = IMKPrepareResult.fixture(ok: !foreign, previous: nil)
      let vm = await owner.testFinishRecording(prep, asr: asr, activations: foreign ? [prep.pid] : [],
        secure: mode == "secureDevice", partial: device ? "保留这句" : "",
        deviceFailure: device, changedTarget: foreign)
      try? await Task.sleep(for: .milliseconds(20))
      if commits != (mode == "final" ? ["终稿"] : []) { failures.append(mode + "-commit") }
      if mode == "device", owner.history.first?.audioDurationMs != 1350 { failures.append("device-duration") }
      switch mode {
      case "empty":
        // Nothing heard and no words: one line, nothing kept.
        if vm.state == .notice, vm.notice == DictationCoordinator.nothingHeard, owner.history.isEmpty, vm.isPresented { break }
        failures.append(mode)
      case "secureDevice":
        if case .fallback(_, _, _, _, true, false, false) = vm.state, owner.history.isEmpty, vm.isPresented { break }
        failures.append(mode)
      case "cancel":
        if vm.isPresented || !owner.history.isEmpty { failures.append(mode) }
      case "final":
        if owner.history.first?.delivered != true { failures.append(mode) }
      case "foreign":
        if case .fallback(_, "终稿", _, _, false, false, _) = vm.state,
           owner.history.first?.appBundleID == "original" { break }
        failures.append(mode)
      default:
        if case .fallback(_, "保留这句", _, _, false, false, false) = vm.state, vm.isPresented,
           owner.history.first?.failReason == "incomplete", board.string(forType: .string) == "original" { break }
        failures.append(mode)
      }
    }
    let store = SettingsStore(base: home)
    for retention in [[false, true], [true, false, true], [true], [true, false]] {
      precondition(store.deletePersistedHistory())
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }),
                                       testStore: store)
      let prep = IMKPrepareResult.fixture(ok: true, previous: nil)
      _ = await owner.testFinishRecording(prep, asr: Transcript { "" }, activations: [], secure: false,
         partial: "断开前的草稿", deviceFailure: true, retention: retention)
      precondition(owner.settings.persistHistoryToDisk == retention.last && owner.history.count == 1)
      let expected = retention.contains(false) ? [] : owner.history.map(\.id)
      if store.loadHistory().map(\.id) != expected { failures.append("device-retention-\(retention)") }
    }
    precondition(failures.isEmpty, "Missing interruption handling: \(failures)")
    print("Voice: late fragments, empty final, device loss, target changes and cancellation passed")
  }

  @MainActor private static func interruptionDiagnostics() async {
    // Saving a partial is recovery, not a second fault. Silence has its own non-failure event.
    enum Input: CaseIterable { case device, deviceWithDraft, streamError, emptyFinal, silence, boundary, quietDraft }
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let (defaults, domain) = TestDefaults.make()
    var failures: [String] = []
    for input in Input.allCases {
      var uploads: [String] = []
      let diagnostics = ProductDiagnostics(defaults: defaults, domain: domain, destination: "https://example.test/v1/reports",
        upload: { data, _, _ in
          let report = try JSONSerialization.jsonObject(with: data) as! [String: Any]
          uploads.append(report["reason"] as! String)
          return UUID()
        }, notify: {}, secure: { false })
      let bridge = IMKBridgeClient(testExchange: { request in
        precondition(request.operation == .restore)
        return IMKReply()
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, diagnostics: diagnostics)
      let device = input == .device || input == .deviceWithDraft
      let draft = [.deviceWithDraft, .streamError, .emptyFinal, .quietDraft].contains(input)
      if [.silence, .boundary, .quietDraft].contains(input) {
        var activity = AudioRecorder.VoiceActivity()
        activity.record(rms: 0, pcmBytes: (input == .boundary ? 1200 : 1201) * 32)
        owner.testAudioResult = activity.result(remainingPCM: Data())
      }
      let asr = Transcript {
        if input == .streamError { throw URLError(.timedOut) }
        precondition(input != .silence, "Silence should stop before recognition")
        return ""
      }
      let vm = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: asr, activations: [],
        secure: false, partial: draft ? "保留这句" : "", deviceFailure: device)
      let expected: DiagnosticKind = device ? .audioFailed : (input == .silence ? .noSpeech : .recognitionFailed)
      let report = await diagnostics.export()!
      let events = report.events.map(\.kind).filter { [.audioFailed, .recognitionFailed, .noSpeech, .voiceFallback].contains($0) }
      // Failures stay on this Mac until the user sends a report.
      if !uploads.isEmpty || events != [expected] + (draft ? [.voiceFallback] : [])
          || !vm.isPresented || owner.history.count != (draft ? 1 : 0) {
        failures.append("\(input) events=\(events) uploads=\(uploads)")
      }
    }
    precondition(failures.isEmpty, "Unexpected interruption reports: \(failures)")
  }

  @MainActor private static func workspaceRoundTrip() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure("Unexpected deployment") })
    // After a round trip to another app, the input method decides whether the
    // user is back in the field where the dictation started. Another field
    // gets the copyable card and no automatic retry. Secure input must discard
    // any draft.
    for deferred in [false, true] {
      let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: deferred)
      for (switched, sameField) in [(true, true), (true, false), (false, true)] {
        for secure in [false, true] {
          var sent: [IMKRequest.Operation] = []
          let bridge = IMKBridgeClient(testExchange: { request in
            sent.append(request.operation)
            return request.operation == .commit && !sameField
              ? .failure("focus_changed", detail: "focus_lost_workspace(test.other)") : IMKReply()
          })
          let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
          let apps = [prep.pid, switched ? prep.pid + 1 : prep.pid, prep.pid]
          let vm = await coordinator.testFinishRecording(prep, asr: Transcript(), activations: apps, secure: secure,
                                                         partial: secure ? "受保护的预览" : "")
          for _ in 0..<500 where sent.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
          precondition(sent == [secure ? .restore : .commit],
                       "Unexpected submission after activation sequence \(apps), secure=\(secure): \(sent)")
          if secure {
            precondition(coordinator.history.isEmpty)
            guard case .fallback(_, _, _, _, true, false, false) = vm.state else { preconditionFailure() }
          } else if sameField {
            precondition(coordinator.history.first?.delivered == true && !vm.isPresented)
          } else {
            let record = coordinator.history.first
            precondition(record?.delivered == false && record?.failReason == "focus_changed")
            guard case .fallback(let id, "测试草稿", _, _, false, _, false) = vm.state else { preconditionFailure() }
            let board = coordinator.testPasteboard
            defer { board.releaseGlobally() }
            vm.copyFallback(id: id)
            precondition(board.string(forType: .string) == "测试草稿" && sent == [.commit])
          }
        }
      }
    }
    print("Voice: a round trip to another app delivers only to the original field")
  }

  // Another app can hold Secure Input for minutes. While 小飞鼠 is the current
  // input source, only a change during the dictation counts.
  @MainActor private static func secureInputElsewhere() {
    let state = OSAllocatedUnfairLock(initialState: (on: true, momonga: true))
    let check = SecureInputCheck(isOn: { state.withLock { $0.on } },
                                 momongaIsCurrent: { state.withLock { $0.momonga } })
    let gate = AudioStreamGate(isSecureInput: { check.isActive })
    check.begin()
    precondition(gate.beginSession() && !gate.blockIfSecure(), "Secure Input held by another app blocked dictation")
    // macOS switches a password field to ABC.
    state.withLock { $0.momonga = false }
    check.refresh()
    precondition(gate.blockIfSecure())
    // Another keyboard was current, so no field of this input method decides.
    check.begin()
    precondition(!gate.beginSession())
    // Secure Input that starts during the dictation counts.
    state.withLock { $0 = (on: false, momonga: true) }
    check.begin()
    precondition(gate.beginSession() && !gate.blockIfSecure())
    state.withLock { $0.on = true }
    precondition(gate.blockIfSecure())
    // So does Secure Input that stops and starts again.
    check.begin()
    precondition(gate.beginSession())
    state.withLock { $0.on = false }
    precondition(!gate.blockIfSecure())
    state.withLock { $0.on = true }
    precondition(gate.blockIfSecure())
    print("Voice: Secure Input held by another app does not block dictation")
  }

  // An editor that cannot confirm the text gets no warning. With 「填入后保留听写结果」
  // on, the text stays one tap away for five seconds instead.
  @MainActor private static func unverifiedDelivery() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    for reason in ["inserted", "inserted_unverified"] {
      let bridge = IMKBridgeClient(testExchange: { request in
        request.operation == .commit ? IMKReply(reason: reason) : IMKReply()
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
      owner.settings.keepUnconfirmedTranscript = true
      let board = owner.testPasteboard
      defer { board.releaseGlobally() }
      board.setString("original", forType: .string)
      let prep = IMKPrepareResult.fixture(ok: true, previous: "app.momonga.inputmethod.Momonga.Hans")
      let vm = await owner.testFinishRecording(prep, asr: Transcript(), activations: [], secure: false)
      precondition(owner.history.first?.delivered == true && board.string(forType: .string) == "original")
      if reason == "inserted" {
        precondition(!vm.isPresented && vm.state == .hidden)
      } else {
        guard case .delivered(_, "测试草稿") = vm.state, vm.isPresented else {
          preconditionFailure("An unconfirmed insert left nothing to copy: \(vm.state)")
        }
      }
    }
    print("Voice: an editor without read-back gets no warning and keeps the text one tap away")
  }

  /// V2.1-PN-1: raw text that went in because 智能整理 failed says so in one line, once; nothing
  /// else does. The line stays after the pill and goes when the next dictation starts.
  @MainActor private static func notPolishedNotice() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    KeychainStore.testRead = { _ in .notFound }
    defer { KeychainStore.testRead = nil }
    enum Case: CaseIterable { case failed, off, worked, cancelled, notInserted }
    for kind in Case.allCases {
      var commits: [String] = []
      weak var weakOwner: DictationCoordinator?
      let bridge = IMKBridgeClient(testExchange: { request in
        guard request.operation == .commit else { return IMKReply() }
        commits.append(request.text)
        if kind == .cancelled { weakOwner?.cancelActiveSession() }
        return kind == .notInserted ? .failure("insert_failed") : IMKReply(reason: "inserted")
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
      weakOwner = owner
      // OpenAI without a key fails at once; Doubao's own polish works without a request.
      owner.settings.llmProvider = kind == .worked ? .asrBuiltIn : .openai
      let prep = IMKPrepareResult.fixture(ok: true, previous: "app.momonga.inputmethod.Momonga.Hans")
      let vm = await owner.testFinishRecording(prep, asr: Transcript(), activations: [], secure: false,
                                               initialPolish: kind == .off ? .raw : .light,
                                               engine: kind == .worked ? .doubao : .appleSpeech)
      precondition(commits == ["测试草稿"], "\(kind): \(commits)")
      if [.failed, .notInserted].contains(kind) {
        precondition(owner.history.first?.polishError != nil, "\(kind): the history lost its line")
      }
      switch kind {
      case .failed:
        precondition(vm.state == .notice && vm.notice == PolishFailure.noKey.line(service: "OpenAI") && vm.isPresented,
                     "\(vm.state) \(vm.notice ?? "-")")
        // The next dictation takes its place at once.
        let (next, _) = owner.testBeginPreview(nil, inline: false)
        precondition(next.notice == nil, "The line stayed on the next dictation")
        owner.cancelActiveSession()
      case .notInserted:
        guard case .fallback = vm.state, vm.notice == nil else { preconditionFailure("\(vm.state) \(vm.notice ?? "-")") }
      case .off, .worked, .cancelled:
        precondition(vm.notice == nil && vm.state != .notice, "\(kind): \(vm.state) \(vm.notice ?? "-")")
      }
    }
    print("Voice: raw text after a failed polish says so once, and only then")
  }

  /// V2.1-PAL-7: the 小飞鼠听写 palette is turned on only from the settings row, never while a
  /// dictation is recording or being finished, and the row shows its state.
  @MainActor private static func paletteSettings() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                     testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }))
    var enabled = false, requests = 0, allows = true, lines: [String] = []
    owner.paletteCatalog = DictationPaletteAccess.Catalog(installed: { true }, enabled: { enabled }, register: { 0 },
                                                          requestEnable: { requests += 1; return 0 }, log: { lines.append($0) },
                                                          supported: { true })
    await owner.refreshPalette()
    precondition(owner.paletteState == .off)
    for busy in [\DictationCoordinator.isRecording, \.isProcessing] {
      owner[keyPath: busy] = true
      await owner.enablePalette()
      owner[keyPath: busy] = false
      precondition(requests == 0 && owner.paletteState == .off, "Asked macOS during a dictation")
    }
    // V2.1-PAL-10: the row is busy only while the request is sent, then says to click Allow.
    await owner.enablePalette()
    precondition(requests == 1 && owner.paletteAsked && !owner.enablingPalette && owner.paletteState == .off)
    // Allowed: macOS's notice (or the page appearing) shows it on.
    enabled = allows
    lines = []
    await owner.refreshPalette(.sourcesChanged)
    precondition(owner.paletteState == .on && !owner.paletteAsked && !owner.paletteNotAllowed && owner.paletteError == nil)
    // V2.1-PAL-42: the log says what the re-check after macOS's notice did.
    precondition(lines.last == "re-check (sourcesChanged): on, asked true; row off → on", "\(lines)")
    await owner.enablePalette()
    precondition(requests == 1, "Asked again although it is on")

    // Declined or closed: back in 小飞鼠 the row is off at once and says why it may be off.
    enabled = false
    await owner.refreshPalette(.appeared)
    precondition(owner.paletteState == .off && !owner.paletteNotAllowed)
    await owner.enablePalette()
    precondition(requests == 2 && owner.paletteAsked)
    lines = []
    await owner.refreshPalette(.sourcesChanged)
    precondition(owner.paletteAsked, "Another source's change is no answer")
    precondition(lines.last == "re-check (sourcesChanged): off, asked true; row off → off, still waiting for Allow", "\(lines)")
    lines = []
    await owner.refreshPalette(.activated)
    precondition(owner.paletteState == .off && !owner.paletteAsked && owner.paletteNotAllowed)
    // V2.1-PAL-37: the developer edition's log has the re-check when 小飞鼠 is active again.
    precondition(lines == ["re-check (activated): off, asked true; row off → off, not-allowed note"], "\(lines)")
    // The person may try again; the note gives way to the request.
    await owner.enablePalette()
    precondition(requests == 3 && owner.paletteAsked && !owner.paletteNotAllowed)

    // An approval left from an earlier copy shows as on whenever the page appears.
    let leftover = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                        testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }))
    leftover.paletteCatalog = DictationPaletteAccess.Catalog(installed: { true }, enabled: { true }, register: { preconditionFailure() },
                                                             requestEnable: { preconditionFailure() }, supported: { true })
    await leftover.refreshPalette(.appeared)
    precondition(leftover.paletteState == .on)

    owner.paletteCatalog = DictationPaletteAccess.Catalog(installed: { false }, enabled: { nil }, register: { 0 },
                                                          requestEnable: { preconditionFailure() }, supported: { true })
    await owner.enablePalette()
    precondition(owner.paletteState == .notInstalled && owner.paletteError == DictationPaletteAccess.Failure.notInstalled.message
                 && !owner.paletteAsked)

    // V2.1-PAL-39: below macOS 27.2 the row stays off and a click asks nothing of macOS, also
    // when an earlier macOS had it on.
    let old = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                   testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }))
    old.paletteCatalog = DictationPaletteAccess.Catalog(installed: { true }, enabled: { true }, register: { preconditionFailure() },
                                                        requestEnable: { preconditionFailure() }, supported: { false })
    for reason in [DictationCoordinator.PaletteRefresh.appeared, .activated, .sourcesChanged] {
      await old.refreshPalette(reason)
      precondition(old.paletteState == .unsupported)
    }
    await old.enablePalette()
    precondition(old.paletteState == .unsupported && !old.paletteAsked && !old.paletteNotAllowed && !old.enablingPalette
                 && old.paletteError == nil)
  }

  /// V2.1-PAL-43: macOS 27 can't turn the palette off again, so while macOS has it on the row is
  /// the person's switch. Default on, saved with the settings, on again after every successful
  /// 允许; an "off" never changes what the row shows while macOS has it off or doesn't offer it.
  /// The dictation's request carries the switch as it was when the dictation started.
  @MainActor private static func paletteSwitch() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    precondition(AppSettings().useDictationPalette)
    let empty = try! JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
    precondition(empty.useDictationPalette, "A missing value must read as on")
    let store = SettingsStore(base: home)
    var sent: [Bool?] = []
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                     testBridge: IMKBridgeClient(testExchange: { request in
                                       if request.operation == .prepare { sent.append(request.usePalette) }
                                       return IMKReply()
                                     }), testStore: store)
    var enabled = true, supported = true, requests = 0
    owner.paletteCatalog = DictationPaletteAccess.Catalog(installed: { true }, enabled: { enabled }, register: { 0 },
                                                          requestEnable: { requests += 1; return 0 },
                                                          supported: { supported })
    await owner.refreshPalette(.appeared)
    precondition(owner.paletteState == .on && owner.settings.useDictationPalette)
    // Off: saved, and the re-checks keep it off while macOS still has the palette on.
    owner.updateSettings { $0.useDictationPalette = false }
    precondition(!store.loadSettings().useDictationPalette, "The switch was not saved")
    for reason in [DictationCoordinator.PaletteRefresh.appeared, .activated, .sourcesChanged] {
      await owner.refreshPalette(reason)
      precondition(owner.paletteState == .on && !owner.settings.useDictationPalette, "\(reason) turned the switch on")
    }
    // A stored off doesn't touch the other states: macOS off shows Turn On, an old macOS the note.
    enabled = false
    await owner.refreshPalette(.appeared)
    precondition(owner.paletteState == .off && !owner.paletteAsked && !owner.settings.useDictationPalette)
    supported = false
    await owner.refreshPalette(.appeared)
    precondition(owner.paletteState == .unsupported && !owner.settings.useDictationPalette)
    supported = true
    await owner.refreshPalette(.appeared)
    // Turned on again through 允许: the switch starts on.
    await owner.enablePalette()
    precondition(requests == 1 && owner.paletteAsked && !owner.settings.useDictationPalette)
    enabled = true
    await owner.refreshPalette(.sourcesChanged)
    precondition(owner.paletteState == .on && owner.settings.useDictationPalette && store.loadSettings().useDictationPalette)
    // Also when macOS answers at once (an earlier approval).
    owner.updateSettings { $0.useDictationPalette = false }
    enabled = false
    await owner.refreshPalette(.appeared)
    let at = DictationPaletteAccess.Catalog(installed: { true }, enabled: { true }, register: { 0 },
                                            requestEnable: { preconditionFailure() }, supported: { true })
    owner.paletteCatalog = at
    await owner.enablePalette()
    precondition(owner.paletteState == .on && owner.settings.useDictationPalette)

    // The request: what the dictation started with, not a switch flipped meanwhile.
    guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
    for (started, now) in [(false, true), (true, false)] {
      owner.updateSettings { $0.useDictationPalette = started }
      owner.sessionUsesPalette = owner.settings.useDictationPalette
      owner.updateSettings { $0.useDictationPalette = now }
      sent = []
      _ = await owner.prepareWithColdBoot(switchNow: false, expectedPID: front, valid: { true })
      precondition(sent == [started], "sent \(sent) for a dictation started with \(started)")
    }
  }

  /// V2.1-PAL-12: after an app switch with live text, the palette's answer to the restore names the
  /// card. VM, 2.0.25, G2: the card said it couldn't confirm the insert and TextEdit kept the draft.
  @MainActor private static func paletteLiveText() async {
    typealias C = DictationCoordinator
    precondition(C.afterRestore(IMKReply(reason: "draft_cleared"), otherwise: "insert_unconfirmed") == "focus_changed")
    precondition(C.afterRestore(.failure("draft_left", detail: "palette_draft_left"), otherwise: "insert_unconfirmed") == "draft_left")
    // The ordinary path's restore answers neither: unchanged.
    for reply in [IMKReply(), .failure("focus_changed", detail: "focus_lost_workspace"), .failure("secure_input")] {
      precondition(C.afterRestore(reply, otherwise: "insert_unconfirmed") == "insert_unconfirmed")
    }
    for (answer, title) in [
      (IMKReply(reason: "draft_cleared"), L("当前应用已切换，文字未填入", "Active app changed. Text not inserted.")),
      (.failure("draft_left", detail: "palette_draft_left"),
       L("应用已切换，原输入框可能留有部分文字", "App changed. Some text may remain.")),
      (IMKReply(), L("无法确认是否已填入，请检查输入框", "Can't confirm insertion. Check the field.")),
    ] {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      var restores = 0
      let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                       testBridge: IMKBridgeClient(testExchange: { request in
                                         if request.operation == .restore { restores += 1; return answer }
                                         precondition(request.operation != .commit, "Inserted after the switch")
                                         return IMKReply()
                                       }))
      let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
      let vm = await owner.testFinishRecording(prep, asr: Transcript(), activations: [prep.pid + 7, prep.pid], secure: false,
                                               previewBeforeActivation: "今天天气")
      guard case .fallback(_, _, let shown, _, _, _, _) = vm.state, shown == title, restores >= 1 else {
        preconditionFailure("After \(answer): \(vm.state)")
      }
    }

    // V2.1-PAL-13: with live text shown, a password field taking the focus may leave part of it:
    // the message says so and doesn't ask to try again.
    let left = DictationCoordinator.secureInputMessage(liveTextShown: true)
    precondition(left == L("当前位于密码框等受保护区域，已停止听写。上一个输入框中可能留有部分文字。",
                           "Dictation stopped in a password or other secure field. Part of the text may be left in the previous field."))
    precondition(DictationCoordinator.secureInputMessage(liveTextShown: false)
                 == L("当前位于密码框等受保护区域，已停止听写。离开后再试。", "Dictation stopped in a password or other secure field. Leave it and try again."))

    // V2.1-PAL-21: Esc after live text. The palette says whether the field is back as it was; only
    // its draft_left shows a card. The ordinary path's answer shows nothing, as before.
    for (answer, card) in [(IMKReply.failure("draft_left", detail: "palette_draft_left"), true),
                           (IMKReply(reason: "draft_cleared"), false), (IMKReply(), false)] {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      var restores = 0
      let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                       testBridge: IMKBridgeClient(testExchange: { request in
                                         if request.operation == .restore { restores += 1; return answer }
                                         return IMKReply()
                                       }))
      owner.settings.soundFeedbackEnabled = false
      let (vm, _) = owner.testBeginPreview(nil, inline: true)
      let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
      owner.preparedContext = prep
      owner.liveTextShown = true
      owner.isRecording = true
      owner.cancelActiveSession()
      for _ in 0..<200 where restores == 0 || (card && vm.state.fallbackTitle == nil) {
        try? await Task.sleep(for: .milliseconds(5))
      }
      try? await Task.sleep(for: .milliseconds(20))
      precondition(restores == 1, "restores \(restores)")
      precondition((vm.state.fallbackTitle == L("听写已取消，请检查输入框", "Dictation cancelled. Check the field.")) == card,
                   "\(answer): \(vm.state)")
    }
    // Without live text, the cancel restores as before and shows nothing.
    do {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      var restores = 0
      let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                       testBridge: IMKBridgeClient(testExchange: { request in
                                         if request.operation == .restore { restores += 1; return .failure("draft_left") }
                                         return IMKReply()
                                       }))
      owner.settings.soundFeedbackEnabled = false
      let (vm, _) = owner.testBeginPreview(nil, inline: true)
      owner.preparedContext = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
      owner.isRecording = true
      owner.cancelActiveSession()
      for _ in 0..<100 where restores == 0 { try? await Task.sleep(for: .milliseconds(5)) }
      precondition(restores == 1 && vm.state.fallbackTitle == nil, "\(vm.state)")
    }

    // V2.1-PAL-16: not running and no socket: wake before the first prepare instead of spending
    // its 600 ms connect budget on a socket nobody creates.
    precondition(C.wakesFirst(socketPresent: false, running: false))
    for (socket, running) in [(true, false), (false, true), (true, true)] {
      precondition(!C.wakesFirst(socketPresent: socket, running: running))
    }
  }

  /// V2.1-PN-3: the card names why the text didn't go in only where the reason makes it certain.
  @MainActor private static func draftTitles() async {
    let neutral = L("未能填入，可复制下方文字", "Couldn't insert · Copy the text below")
    let expected: [(String, String?, String)] = [
      ("focus_changed", "app_switched", L("当前应用已切换，文字未填入", "Active app changed. Text not inserted.")),
      ("focus_changed", "front_pid_mismatch", L("当前应用已切换，文字未填入", "Active app changed. Text not inserted.")),
      ("focus_changed", "front_bundle_mismatch", L("当前应用已切换，文字未填入", "Active app changed. Text not inserted.")),
      ("focus_changed", "left_app", L("当前应用已切换，文字未填入", "Active app changed. Text not inserted.")),
      ("focus_changed", "expected_pid_mismatch", L("当前应用已切换，文字未填入", "Active app changed. Text not inserted.")),
      ("focus_changed", "input_source_changed", L("输入法已切换，文字未填入", "Input source changed. Text not inserted.")),
      ("focus_changed", "focus_lost_key_interrupt", L("听写被按键中断，文字未填入", "Key press interrupted. Text not inserted.")),
      ("focus_changed", "palette_other_input", L("听写期间输入框有其他输入，文字未填入", "Other input arrived. Not inserted.")),
      ("non_editable", "no_editable_range", L("当前位置无法输入，文字未填入", "Can't enter text here. Text not inserted.")),
      ("no_client", nil, L("未能连接输入框，文字未填入", "Field not reachable. Text not inserted.")),
      ("no_client", "no_frontmost_app", L("未能连接输入框，文字未填入", "Field not reachable. Text not inserted.")),
      ("focus_changed", "activation_timeout", L("未能连接输入框，文字未填入", "Field not reachable. Text not inserted.")),
      ("focus_changed", "activation_tries", L("未能连接输入框，文字未填入", "Field not reachable. Text not inserted.")),
      ("bridge_timeout", "read_timeout", L("输入法未响应，文字未填入", "Input method didn't reply. Not inserted.")),
      ("bridge_timeout", "connect_enoent", L("输入法未响应，文字未填入", "Input method didn't reply. Not inserted.")),
      ("insert_unconfirmed", "workspace_switched", L("无法确认是否已填入，请检查输入框", "Can't confirm insertion. Check the field.")),
      // V2.1-PAL-12: the palette could not take its live text back.
      ("draft_left", "app_switched", L("应用已切换，原输入框可能留有部分文字", "App changed. Some text may remain.")),
      ("draft_left", "workspace_switched", L("未填入，原输入框可能留有部分文字", "Not inserted. Some text may remain.")),
      ("interrupted", nil, L("听写因锁屏或睡眠中断，文字未填入", "Stopped by sleep or lock. Not inserted.")),
      ("interrupted", "draft_left", L("因锁屏或睡眠中断，原输入框可能留有文字", "Sleep or lock. Some text may remain.")),
      // V2.1-PAL-3: the palette refused the lock screen or screen saver.
      ("focus_changed", "locked_screen", L("听写因锁屏或睡眠中断，文字未填入", "Stopped by sleep or lock. Not inserted.")),
      ("incomplete", "device_disconnected", L("麦克风已断开，识别未完成", "Microphone disconnected. Incomplete.")),
      ("incomplete", "network_lost", L("网络中断，识别未完成", "Network lost. Recognition incomplete.")),
      ("incomplete", "stream_interrupted", L("识别中断，可复制草稿", "Recognition stopped · Copy draft")),
      // Not certain: the neutral title.
      ("focus_changed", "workspace_switched", neutral), ("focus_changed", "session_ended", neutral),
      ("focus_changed", "client_changed", neutral), ("focus_changed", "web_mark_changed", neutral),
      ("non_editable", "activation_deadline", neutral), ("bridge_timeout", "socket_init_error", neutral),
      ("input_busy", nil, neutral), ("invalid_action", "menu_toggle_invalid", neutral),
    ]
    for (reason, detail, title) in expected {
      let got = DictationCoordinator.draftTitle(reason: reason, detail: detail, copied: false)
      precondition(got == title, "\(reason) \(detail ?? "-"): \(got)")
    }
    precondition(DictationCoordinator.draftTitle(reason: "input_busy", detail: nil, copied: true) == L("未能填入，已复制", "Couldn't insert · Copied"))
    await paletteSettings()
    await paletteSwitch()
    await paletteLiveText()
    // V2.1-PAL-23: the new texts follow a language switch made while the app runs.
    for (language, word) in [(AppLanguage.zhHans, "退出“系统设置”"), (.en, "quit System Settings"), (.zhHans, "退出“系统设置”")] {
      L10n.shared.apply(preference: language)
      precondition(DictationPaletteAccess.notAllowed.contains(word), "\(language): \(DictationPaletteAccess.notAllowed)")
      precondition(DictationCoordinator.cancelledDraftLeft.contains(language == .en ? "selected text" : "选中的文字"))
    }
    L10n.shared.apply(preference: .system)
    // Each title fits the card's title row in both languages, with room to spare.
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      for (reason, detail, _) in expected {
        let title = DictationCoordinator.draftTitle(reason: reason, detail: detail, copied: false)
        let width = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)]).width
        precondition(width <= 235, "Too wide: \(title) \(width)")
      }
    }
    L10n.shared.apply(preference: .system)
    // Another app answering at commit time is a certain switch.
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                     testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }))
    let prep = IMKPrepareResult.fixture(ok: true, previous: "app.momonga.inputmethod.Momonga.Hans")
    let vm = await owner.testFinishRecording(prep, asr: Transcript(), activations: [], secure: false, changedTarget: true)
    guard case .fallback(_, _, let title, _, _, _, _) = vm.state,
          title == L("当前应用已切换，文字未填入", "Active app changed. Text not inserted.") else {
      preconditionFailure("\(vm.state) \(owner.history.first?.failDetail ?? "-")")
    }
    print("Voice: the card names a certain cause and keeps the neutral title otherwise")
  }

  @MainActor private static func workspaceWithDraft() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    // The host can keep the preedit as ordinary text when it resigns.
    // Even a lost preview reply cannot prove that the field is empty.
    for reply in [IMKReply(), .failure("bridge_timeout", detail: "peer_closed")] {
      for autoCopy in [false, true] {
        for secure in [false, true] {
          let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
          var sent: [IMKRequest.Operation] = []
          let bridge = IMKBridgeClient(testExchange: { request in
            sent.append(request.operation)
            return request.operation == .preview ? reply : IMKReply()
          })
          let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
          owner.settings.autoCopyOnFallback = autoCopy
          owner.testPrepareRetry = { preconditionFailure("May duplicate an existing prefix") }
          let board = owner.testPasteboard
          defer { board.releaseGlobally() }
          board.setString("original", forType: .string)
          let vm = await owner.testFinishRecording(prep, asr: Transcript(),
            activations: [prep.pid + 1, prep.pid], secure: secure, previewBeforeActivation: "测试")
          for _ in 0..<500 where sent.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
          precondition(sent == [.preview, .restore] && board.string(forType: .string) == "original")
          if secure {
            precondition(owner.history.isEmpty)
            guard case .fallback(_, _, _, _, true, false, false) = vm.state else { preconditionFailure() }
            continue
          }
          precondition(owner.history.first?.failReason == "insert_unconfirmed", "Unsafe retry after preview and workspace switch")
          guard case .fallback(let id, "测试草稿", _, _, false, false, false) = vm.state else { preconditionFailure() }
          vm.onFallbackAction?(.retry, id)
          precondition(vm.isPresented && sent == [.preview, .restore])
          precondition(vm.copyFallback(id: id) && board.string(forType: .string) == "测试草稿")
        }
      }
    }
    print("Voice: interrupted drafts preserve the clipboard and suppress whole-sentence retries")
  }

  /// V2.1-LT-2: after live text at the cursor, a field that stops answering, or a focus change the
  /// input method did not cause, may have kept that text. The card asks to check the field and
  /// offers no 重新填入. When a key ended the dictation, the live text was taken away, so 重新填入 stays.
  @MainActor private static func liveTextFailures() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let cases: [(reason: String, detail: String, live: Bool, expected: String)] = [
      ("non_editable", "no_editable_range", true, "insert_unconfirmed"),
      ("focus_changed", "session_ended", true, "insert_unconfirmed"),
      ("focus_changed", "focus_lost_key_interrupt", true, "focus_changed"),
      // V2.1-PAL-34: the palette confirmed it removed its live text after other input.
      ("focus_changed", "palette_other_input", true, "focus_changed"),
      ("non_editable", "no_editable_range", false, "non_editable"),
      ("focus_changed", "session_ended", false, "focus_changed"),
    ]
    for c in cases {
      let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: !c.live)
      var commits = 0
      let bridge = IMKBridgeClient(testExchange: { request in
        guard request.operation == .commit else { return IMKReply() }
        commits += 1
        return .failure(c.reason, detail: c.detail)
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
      owner.testPrepareRetry = { .fixture(ok: true, previous: nil) }
      let board = owner.testPasteboard
      defer { board.releaseGlobally() }
      let vm = await owner.testFinishRecording(prep, asr: Transcript(), activations: [], secure: false,
                                               previewBeforeActivation: c.live ? "测试" : nil)
      let entry = owner.history.first
      precondition(entry?.failReason == c.expected && entry?.failDetail == c.detail, "\(c): \(String(describing: entry?.failReason))")
      guard case .fallback(_, "测试草稿", let title, _, false, let canRetry, _) = vm.state else {
        preconditionFailure("\(c): \(vm.state)")
      }
      if c.expected == "insert_unconfirmed" {
        precondition(title == L("无法确认是否已填入，请检查输入框", "Can't confirm insertion. Check the field.") && !canRetry, "\(c)")
      } else {
        precondition(canRetry, "\(c): 重新填入 is missing")
      }
    }
    print("Voice: a failure after live text the field may have kept asks to check the field, without 重新填入")
  }

  @MainActor private static func uninterruptedDelivery() async {
    // A lost preview reply alone must never block a final to the same target.
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    for preview in [IMKReply(), IMKReply(reason: "preview_deferred"),
                    .failure("bridge_timeout", detail: "peer_closed")] {
      for autoCopy in [false, true] {
        let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
        var sent: [IMKRequest.Operation] = []
        var previewSession: UUID?
        let bridge = IMKBridgeClient(testExchange: { request in
          sent.append(request.operation)
          if request.operation == .preview {
            previewSession = request.session
            return preview
          }
          precondition(request.session == previewSession)
          precondition(request.operation == .commit && request.text == "测试草稿")
          return IMKReply(reason: "inserted")
        })
        let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
        owner.settings.autoCopyOnFallback = autoCopy
        let board = owner.testPasteboard
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let vm = await owner.testFinishRecording(prep, asr: Transcript(),
          activations: [prep.pid, prep.pid], secure: false, previewBeforeActivation: "测试")
        precondition(sent == [.preview, .commit] && board.string(forType: .string) == "original")
        precondition(owner.history.count == 1 && owner.history.first?.delivered == true && !vm.isPresented)
      }
    }
    print("Voice: uninterrupted target receives one final even after a missing preview reply")
  }

  // Fn also works as a modifier. A chord must end without a sound, a HUD or an input method
  // change, while a plain hold or tap still shows the HUD within 150 ms of Fn going down.
  @MainActor private static func fnChords() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                     testStore: SettingsStore(base: home))
    owner.settings.dictationEnabled = true
    owner.settings.soundFeedbackEnabled = false
    owner.settings.asrProvider = .appleSpeech
    owner.testStartCapture = { nil }
    let vm = owner.testHUDOffscreen()
    let fn = CGEventFlags.maskSecondaryFn
    func router() -> HotKeyRouter {
      var router = HotKeyRouter()
      precondition(router.register([.fnSpec]) { _, _ in noErr }.isEmpty)
      return router
    }
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    func wait(until time: TimeInterval) async {
      let delay = time - now()
      if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
    }
    // Fn+arrows, Fn+Delete and Fn+F-keys: the other key goes down after the 45 ms press.
    for keyAt in [0.05, 0.08, 0.12] {
      var keys = router()
      let start = now()
      owner.testShortcut(keys.update(flags: fn, now: start, keyIdle: 60, source: .event))
      let press = keys.update(flags: fn, now: start + 0.05, keyIdle: 60, source: .poll)
      precondition(press == [.press(.fnSpec, start)])
      owner.testShortcut(press)
      precondition(owner.isRecording && !vm.isPresented, "Fn showed the HUD before a chord could cancel it")
      precondition(owner.testKeepsDisplayAwake)
      await wait(until: start + keyAt)
      let at = max(now(), start + keyAt)
      let cancel = keys.update(flags: fn, now: at, keyIdle: at - start - keyAt, source: .poll)
      precondition(cancel == [.cancel(.fnSpec, at)])
      owner.testShortcut(cancel)
      owner.testShortcut(keys.update(flags: [], now: at + 0.05, keyIdle: 0.05, source: .event))
      await wait(until: start + 0.3)
      precondition(!vm.isPresented && vm.state == .hidden && !owner.isRecording && owner.history.isEmpty)
      precondition(owner.testPrepared == 0, "An Fn chord reached the input method")
      precondition(!owner.testKeepsDisplayAwake)
    }
    // A hold and a quick tap still show the HUD, 150 ms after Fn went down.
    for tap in [false, true] {
      var keys = router()
      let start = now()
      owner.testShortcut(keys.update(flags: fn, now: start, keyIdle: 60, source: .event))
      owner.testShortcut(keys.update(flags: tap ? [] : fn, now: start + (tap ? 0.03 : 0.05), keyIdle: 60,
                                     source: tap ? .event : .poll))
      precondition(owner.isRecording && !vm.isPresented)
      await wait(until: start + 0.25)
      guard case .recording(_, let locked, _) = vm.state, vm.isPresented, locked == tap else {
        preconditionFailure("Fn hold or tap did not show the HUD")
      }
      precondition(owner.testPrepared == (tap ? 2 : 1) && owner.testKeepsDisplayAwake)
      owner.cancelActiveSession()
      precondition(!owner.testKeepsDisplayAwake)
    }
    print("Fn: chords stay silent and invisible, holds and taps show the HUD within 150 ms")
  }

  // A stand-in microphone is named above the pill, again whenever it changes, never silently.
  @MainActor private static func microphoneStandIn() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                     testStore: SettingsStore(base: home))
    owner.settings.dictationEnabled = true
    owner.settings.soundFeedbackEnabled = false
    owner.settings.asrProvider = .appleSpeech
    let vm = owner.testHUDOffscreen()
    func mic(_ name: String) -> AudioInputDevice {
      AudioInputDevice(id: name, deviceID: 4, name: name, isBuiltIn: false, isBluetooth: false, isVirtual: false)
    }
    let runs: [(AudioInputPreference, AudioInputDevice?)] = [
      (.specific, mic("USB")), (.specific, mic("USB")), (.specific, nil), (.preferBuiltIn, mic("USB")),
      (.preferBuiltIn, mic("Desk")),
    ]
    var notices: [String?] = []
    for (preference, standIn) in runs {
      owner.settings.audioInputPreference = preference
      owner.testStartCapture = { standIn }
      let prepared = owner.testPrepared
      owner.testShortcut([.press(.controlOptionD, ProcessInfo.processInfo.systemUptime)])
      for _ in 0..<100 where owner.testPrepared == prepared { try? await Task.sleep(for: .milliseconds(2)) }
      precondition(owner.testPrepared == prepared + 1 && owner.isRecording && vm.isPresented)
      notices.append(vm.notice)
      owner.cancelActiveSession()
      precondition(vm.notice == nil)
    }
    let expected = [L("所选麦克风不可用，改用“USB”", "Chosen mic unavailable. Using USB."), nil, nil,
                    L("没有可用的内建麦克风，改用“USB”", "No built-in mic available. Using USB."),
                    L("没有可用的内建麦克风，改用“Desk”", "No built-in mic available. Using Desk.")]
    precondition(notices == expected, "A stand-in microphone was not named: \(notices)")
    print("Microphone: a stand-in input is named above the pill, again whenever it changes")
  }

  // A failure card says what to do next. One that a setting fixes opens it when clicked, once,
  // and only from the card on screen. Other failure cards let clicks through.
  @MainActor private static func failureCards() {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                     testStore: SettingsStore(base: home))
    owner.settings.dictationEnabled = true
    owner.settings.soundFeedbackEnabled = false
    owner.testSetupCallbacks()
    let vm = owner.testHUDOffscreen()
    var opened: [StudioLink] = []
    owner.onRequestOpen = { opened.append($0) }
    func press() { owner.testShortcut([.press(.controlOptionD, ProcessInfo.processInfo.systemUptime)]) }
    owner.testSecureInput.withLock { $0 = true }
    press()
    guard case .fallback(let secure, let text, _, nil, true, _, _) = vm.state, vm.clickableError == nil else {
      preconditionFailure("Secure input card")
    }
    precondition(text.hasSuffix(L("切换到小飞鼠后再试。", "switch to Momonga and try again.")))
    owner.testSecureInput.withLock { $0 = false }
    owner.settings.asrProvider = .qwenMLX
    precondition(QwenLocalModelManager.shared.requiresSelection(owner.settings))
    press()
    guard case .fallback(let model, _, _, let hint?, true, _, _) = vm.state, vm.clickableError == model else {
      preconditionFailure("A missing model card does not open its setting")
    }
    precondition(hint == L("点按打开“\(StudioPage.dictation.label)”", "Click to open \(StudioPage.dictation.label)"))
    vm.onErrorClick?(secure)
    precondition(opened.isEmpty && vm.isPresented)
    vm.onErrorClick?(model)
    vm.onErrorClick?(model)
    precondition(opened == [.page(.dictation)] && !vm.isPresented)
    print("Failure cards: next steps; a click opens the setting that fixes the failure")
  }

  // Escape while recognizing or polishing cancels the work and any later insert.
  @MainActor private static func escapeWhileProcessing() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    var commits = 0
    let bridge = IMKBridgeClient(testExchange: { request in
      if request.operation == .commit { commits += 1 }
      return IMKReply()
    })
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                     testBridge: bridge, testStore: SettingsStore(base: home))
    // An invalid endpoint would fail without contacting a service if polishing ever started.
    owner.settings.llmBaseURL = "invalid"
    var held = false
    let asr = Transcript {
      held = owner.testWantsEscape
      owner.testShortcut([.escape])
      return "不要填入"
    }
    let vm = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: asr, activations: [],
                                             secure: false, initialPolish: .smart)
    precondition(held, "Escape was not available while recognizing")
    precondition(commits == 0 && owner.history.isEmpty && !owner.isProcessing && !vm.isPresented && !owner.testWantsEscape)
    // A finished result gives Escape back to the frontmost app.
    _ = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: Transcript(), activations: [], secure: false)
    precondition(commits == 1 && owner.history.count == 1 && !owner.testWantsEscape)
    print("Escape: cancels recognition and polishing without a later insert, then returns to the app")
  }

  // Sleep, lock, display sleep or a user switch keeps the words as a draft, instead of
  // discarding them or typing into a Mac nobody is watching.
  @MainActor private static func systemInterruptions() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let names = [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                 NSWorkspace.sessionDidResignActiveNotification, Notification.Name("com.apple.screenIsLocked")]
    for name in names {
      // V2.1-PAL-13: the lock screen turns secure input on. VM, 2.0.25, G6: the secure-input message
      // showed instead of the interruption's, because the secure check after recognition came first.
      for (processing, secureToo) in [(false, false), (true, false), (false, true), (true, true)] {
        var commits = 0
        let bridge = IMKBridgeClient(testExchange: { request in
          if request.operation == .commit { commits += 1 }
          return IMKReply()
        })
        let center = NotificationCenter()
        let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, testCenter: center,
                                         testStore: SettingsStore(base: home))
        owner.settings.autoCopyOnFallback = true
        let board = owner.testPasteboard
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let text = "锁屏前说完的话"
        // After the app's own observer, as secure input follows the lock.
        let secureOn = center.addObserver(forName: name, object: nil, queue: nil) { _ in
          if secureToo { owner.testSecureInput.withLock { $0 = true } }
        }
        defer { center.removeObserver(secureOn) }
        let asr = Transcript {
          if processing { center.post(name: name, object: nil) }
          return text
        }
        let vm = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: asr, activations: [],
                                                 secure: false, interruption: processing ? nil : name)
        precondition(commits == 0, "Typed into an unattended Mac after \(name.rawValue)")
        guard case .fallback(_, text, let title, _, false, false, false) = vm.state, vm.isPresented,
              title == L("听写因锁屏或睡眠中断，文字未填入", "Stopped by sleep or lock. Not inserted."),
              let record = owner.history.first, record.finalText == text, !record.delivered,
              board.string(forType: .string) == "original", !owner.isProcessing else {
          preconditionFailure("Lost the draft after \(name.rawValue), secure input \(secureToo): \(vm.state)")
        }
      }
    }
    // V2.1-PAL-27: VM, 2.0.28, G6: live text was left behind the lock under the plain lock card.
    // After live text the restore's answer decides: draft_left says text may remain.
    for (answer, title) in [
      (IMKReply.failure("draft_left", detail: "palette_draft_left"), L("因锁屏或睡眠中断，原输入框可能留有文字", "Sleep or lock. Some text may remain.")),
      (IMKReply(reason: "draft_cleared"), L("听写因锁屏或睡眠中断，文字未填入", "Stopped by sleep or lock. Not inserted.")),
      (IMKReply(), L("听写因锁屏或睡眠中断，文字未填入", "Stopped by sleep or lock. Not inserted.")),
    ] {
      var restores = 0
      let bridge = IMKBridgeClient(testExchange: { request in
        precondition(request.operation != .commit)
        if request.operation == .restore { restores += 1; return answer }
        return IMKReply()
      })
      let center = NotificationCenter()
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, testCenter: center,
                                       testStore: SettingsStore(base: home))
      let vm = await owner.testFinishRecording(.fixture(ok: true, previous: nil, deferred: false), asr: Transcript { "锁屏前" },
                                               activations: [], secure: false, previewBeforeActivation: "锁屏",
                                               interruption: Notification.Name("com.apple.screenIsLocked"))
      guard case .fallback(_, _, let shown, _, _, _, _) = vm.state, shown == title, restores >= 1 else {
        preconditionFailure("Lock after live text, \(answer): \(vm.state)")
      }
    }
    print("Interruptions: sleep, lock, display sleep and user switch keep a copyable draft and type nothing")
  }

  @MainActor private static func historyRetention() {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = SettingsStore(base: home)
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
                                     testStore: store)
    let entry = { (text: String) in
      DictationRecord(rawText: text, finalText: text, appName: "Test", appBundleID: "example.test",
                      delivered: true, providerName: "Demo", polishMode: .raw, durationMs: 1)
    }
    let kept = entry("保留这条"), dropped = entry("删掉这条")
    owner.history = [kept, dropped]
    precondition(store.saveHistory(owner.history) && owner.savedHistoryCount == 2)
    // Memory-only mode keeps what was saved until the user confirms a delete.
    owner.updateSettings { $0.persistHistoryToDisk = false }
    precondition(store.loadHistory().map(\.id) == [kept.id, dropped.id] && owner.savedHistoryCount == 2)
    // Deleting a saved entry reaches the file, so it cannot come back on the next launch.
    owner.deleteRecord(dropped)
    precondition(store.loadHistory().map(\.id) == [kept.id] && owner.savedHistoryCount == 1)
    precondition(store.saveSettings(owner.settings))
    owner.reloadSettingsFromDisk()
    precondition(store.loadHistory().map(\.id) == [kept.id] && owner.savedHistoryCount == 1)
    // Saving again keeps the saved entry saved.
    owner.updateSettings { $0.persistHistoryToDisk = true }
    owner.clearPolishError(for: kept.id)
    precondition(store.loadHistory().map(\.id) == [kept.id])
    // The confirmed delete removes the file and recovery copies; entries stay listed until quit.
    owner.updateSettings { $0.persistHistoryToDisk = false }
    let copy = store.appSupportDir.appendingPathComponent("history-unreadable-\(UUID().uuidString).json")
    precondition(FileManager.default.createFile(atPath: copy.path, contents: Data("[]".utf8)))
    owner.deleteSavedHistory()
    precondition(!FileManager.default.fileExists(atPath: store.historyURL.path) && !store.hasHistoryCopies)
    precondition(owner.history.map(\.id) == [kept.id] && owner.savedHistoryCount == 0)
    owner.updateSettings { $0.persistHistoryToDisk = true }
    owner.clearPolishError(for: kept.id)
    precondition(store.loadHistory().isEmpty)
    print("History: memory-only keeps saved entries, deletions reach the file, confirmed delete removes copies")
  }

  @MainActor private static func switchedTranscript() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let store = SettingsStore(base: home)
    let abc = "com.apple.keylayout.ABC"
    let text = String(repeating: "保留完整的听写 🎙️ ", count: 12) + "\n第二行"
    precondition(!AppSettings().keepUnconfirmedTranscript)
    // Settings saved by 2.0.3 hold the old keepTranscriptAfterSwitch = true. It no longer shows the
    // text, neither after an unconfirmed insertion nor after dictating from ABC.
    var saved = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as! [String: Any]
    saved.removeValue(forKey: "keepUnconfirmedTranscript")
    saved["keepTranscriptAfterSwitch"] = true
    try! FileManager.default.createDirectory(at: store.appSupportDir, withIntermediateDirectories: true)
    try! JSONSerialization.data(withJSONObject: saved).write(to: store.appSupportDir.appendingPathComponent("settings.json"))
    let loaded = store.loadSettings()
    precondition(store.settingsLoadError == nil && !loaded.keepUnconfirmedTranscript)
    for (receipt, source) in [("inserted_unverified", ""), ("inserted", abc), ("inserted_unverified", abc)] {
      let bridge = IMKBridgeClient(testExchange: { request in
        if request.operation == .preview || request.operation == .restore { return IMKReply() }
        return IMKReply(reason: receipt)
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, testStore: store)
      owner.settings = loaded
      let vm = await owner.testFinishRecording(.fixture(ok: true, previous: source), asr: Transcript { text },
                                               activations: [], secure: false)
      precondition(owner.history.first?.delivered == true && !vm.isPresented && vm.state == .hidden,
                   "Old setting kept a bubble: \(receipt) from \(source)")
    }
    // Text that went in leaves no bubble, from whichever source the dictation started.
    // Only an editor that didn't say whether it arrived keeps it, and only when the setting is on.
    for receipt in ["inserted", "inserted_unverified"] {
    for deferred in [false, true] {
      for autoCopy in [false, true] {
        for source in [abc, "app.momonga.inputmethod.Momonga.Hans", "app.momonga.inputmethod.Momonga.Hant", "com.apple.keylayout.US", "test.other.ime", ""] {
          for enabled in [false, true] {
            var commits = 0
            let bridge = IMKBridgeClient(testExchange: { request in
              if request.operation == .preview || request.operation == .restore { return IMKReply() }
              precondition(request.operation == .commit)
              commits += 1
              return commits == 1 ? IMKReply(reason: receipt) : .failure("insert_unconfirmed")
            })
            let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, testStore: store)
            owner.settings.keepUnconfirmedTranscript = enabled
            owner.settings.autoCopyOnFallback = autoCopy
            let board = owner.testPasteboard
            defer { board.releaseGlobally() }
            board.setString("original", forType: .string)
            let prep = IMKPrepareResult.fixture(ok: true, previous: source, deferred: deferred)
            let vm = await owner.testFinishRecording(prep, asr: Transcript { text }, activations: [], secure: false,
                                                     previewBeforeActivation: deferred ? nil : "预览")
            precondition(commits == 1 && owner.history.first?.delivered == true && board.string(forType: .string) == "original")
            var staleID: UUID?
            if receipt == "inserted_unverified" && enabled {
              guard case .delivered(let id, let full) = vm.state else { preconditionFailure("Missing transcript when unverified") }
              precondition(vm.isPresented && full == text && !vm.copyDelivered(id: UUID()))
              owner.testRejectCopy = true
              precondition(!vm.copyDelivered(id: id) && board.string(forType: .string) == "original")
              owner.testRejectCopy = false
              // Secure Input refuses the copy through the same probe the stream gate uses.
              owner.testSecureInput.withLock { $0 = true }
              precondition(!vm.copyDelivered(id: id) && board.string(forType: .string) == "original")
              owner.testSecureInput.withLock { $0 = false }
              precondition(vm.copyDelivered(id: id) && board.string(forType: .string) == text && commits == 1)
              staleID = id
            } else {
              precondition(!vm.isPresented && vm.state == .hidden, "\(receipt) from \(source): \(vm.state)")
            }
            guard source == abc else { continue }
            // A later failure still owns its full recovery card, even with the success pill disabled.
            let next = IMKPrepareResult.fixture(ok: true, previous: abc, deferred: deferred)
            _ = await owner.testFinishRecording(next, asr: Transcript(), activations: [], secure: false)
            guard case .fallback(_, "测试草稿", _, _, false, false, false) = vm.state else { preconditionFailure() }
            if let staleID { precondition(!vm.copyDelivered(id: staleID)) }
            precondition(commits == 2 && vm.isPresented && board.string(forType: .string) == (staleID != nil ? text : "original"))
            _ = await owner.testFinishRecording(next, asr: Transcript { text }, activations: [], secure: true)
            guard case .fallback(_, let warning, _, _, true, false, false) = vm.state else { preconditionFailure() }
            precondition(!warning.contains(text) && commits == 2 && owner.history.count == 2 && store.loadHistory().isEmpty)
          }
        }
      }
    }
    }
    print("Voice: no bubble after inserting, optional transcript when unverified, manual copy, stale clicks, recovery and secure input passed")
  }

  /// When dictation switched to 小飞鼠 from another input source and no field took the text, the
  /// card says how to use 重新填入: click the field, on 小飞鼠, then press it. Never to dictate again.
  /// Every ending where macOS gave 小飞鼠 no usable field points to the input menu and 重新填入,
  /// whichever source the dictation started from. Other failures keep their own card.
  @MainActor private static func noClientHint() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let abc = "com.apple.keylayout.ABC", hans = "app.momonga.inputmethod.Momonga.Hans"
    precondition(AppSettings().switchBackAfterDictation)
    let menuHint = DictationCoordinator.noClientHint
    // One line on the card in Chinese, so the button's name isn't broken.
    precondition(menuHint == L("在菜单栏再选一次小飞鼠，点回输入框，按「重新填入」。",
                               "Choose Momonga again in the menu-bar input menu, click the text field, then Retry Insert."))
    let failures: [(String, String?, Bool)] = [
      ("no_client", "activation_timeout", true), ("no_client", nil, true), ("no_client", "activation_tries", true),
      ("focus_changed", "activation_tries", true), ("non_editable", "activation_tries", true),
      ("focus_changed", "activation_timeout", true), ("non_editable", "activation_timeout", true),
      ("focus_changed", "client_changed", false), ("non_editable", "activation_deadline", false),
      ("insert_unconfirmed", "session_ended_after_write", false),
    ]
    for (reason, detail, noField) in failures {
      for source in [abc, "test.other.ime", hans, ""] {
        for switchBack in [false, true] {
          do {
            for retry in [false, true] {
              var commits = 0
              let bridge = IMKBridgeClient(testExchange: { request in
                if request.operation == .restore { return IMKReply() }
                precondition(request.operation == .commit && request.text == "测试草稿")
                commits += 1
                return commits == 1 ? .failure(reason, detail: detail) : IMKReply(reason: "inserted")
              })
              let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
              owner.settings.switchBackAfterDictation = switchBack
              // The retry prepares again: the field focused then, in the same app.
              if retry { owner.testPrepareRetry = { .fixture(ok: true, previous: hans) } }
              let prep = IMKPrepareResult.fixture(ok: true, previous: source)
              let vm = await owner.testFinishRecording(prep, asr: Transcript(), activations: [], secure: false)
              guard case .fallback(let id, "测试草稿", let title, let hint, false, let canRetry, _) = vm.state else {
                preconditionFailure("\(reason): \(vm.state)")
              }
              // Points to 重新填入 only when the card has it.
              let expected = noField && canRetry ? menuHint : nil
              precondition(hint == expected, "\(reason) \(detail ?? "") from \(source), back \(switchBack), retry \(canRetry): \(hint ?? "none")")
              precondition(!retry || reason == "insert_unconfirmed" || canRetry)
              // A missing field says so; a changed client is not a certain cause.
              precondition(title == (noField ? L("未能连接输入框，文字未填入", "Field not reachable. Text not inserted.")
                : reason == "insert_unconfirmed" ? L("无法确认是否已填入，请检查输入框", "Can't confirm insertion. Check the field.")
                : L("未能填入，可复制下方文字", "Couldn't insert · Copy the text below")), "\(reason) \(detail ?? ""): \(title)")
              guard noField, canRetry, source == abc, !switchBack else { continue }
              // Clicking into a field of the same app, or a source change, leaves the card and its button.
              owner.applicationActivated(prep.pid, active: true)
              try? await Task.sleep(for: .milliseconds(300))
              guard case .fallback(id, "测试草稿", _, hint, false, true, _) = vm.state, vm.isPresented else {
                preconditionFailure("The card closed before Retry Insert: \(vm.state)")
              }
              vm.onFallbackAction?(.retry, id)
              await owner.testRetryTask?.value
              precondition(commits == 2 && owner.history.first?.delivered == true && !vm.isPresented)
            }
          }
        }
      }
    }
    print("Voice: a failure without a usable field points to the input menu and Retry Insert, which still works")
  }

  /// The automatic retry after a failed commit prepares again while 小飞鼠 is selected, and
  /// 重新填入 can fail the same way. Both cards show the same hint, from any source.
  @MainActor private static func noClientHintAfterAutomaticRetry() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let abc = "com.apple.keylayout.ABC", hans = "app.momonga.inputmethod.Momonga.Hans"
    let menuHint = DictationCoordinator.noClientHint
    for source in [abc, "test.other.ime", hans] {
      for switchBack in [false, true] {
        for secondInserts in [false, true] {
          var commits = 0
          var prepares = 0
          let bridge = IMKBridgeClient(testExchange: { request in
            if request.operation == .restore { return IMKReply() }
            precondition(request.operation == .commit && request.text == "测试草稿")
            commits += 1
            return commits == 2 && secondInserts ? IMKReply(reason: "inserted")
              : .failure("no_client", detail: "activation_timeout")
          })
          let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
          owner.settings.switchBackAfterDictation = switchBack
          // Off, 小飞鼠 stays selected after the failure; on, the input method went back first.
          let current = switchBack && source != hans ? source : hans
          owner.testAutomaticRetry = { prepares += 1; return .fixture(ok: true, previous: current) }
          owner.testPrepareRetry = { .fixture(ok: true, previous: current) }
          let prep = IMKPrepareResult.fixture(ok: true, previous: source)
          let vm = await owner.testFinishRecording(prep, asr: Transcript(), activations: [], secure: false)
          precondition(prepares == 1 && commits == 2, "The automatic retry didn't run: \(prepares) \(commits)")
          if secondInserts {
            precondition(owner.history.first?.delivered == true && !vm.isPresented)
            continue
          }
          guard case .fallback(let id, "测试草稿", _, let hint, false, true, _) = vm.state else {
            preconditionFailure("from \(source), back \(switchBack): \(vm.state)")
          }
          let expected: String? = menuHint
          precondition(hint == expected, "from \(source), back \(switchBack): \(hint ?? "none")")
          // 重新填入 that fails the same way shows the same hint on the replacement card.
          vm.onFallbackAction?(.retry, id)
          await owner.testRetryTask?.value
          guard commits == 3, case .fallback(_, "测试草稿", _, let again, false, true, _) = vm.state else {
            preconditionFailure("重新填入 from \(source), back \(switchBack): \(commits) \(vm.state)")
          }
          precondition(again == expected, "重新填入 from \(source), back \(switchBack): \(again ?? "none")")
        }
      }
    }
    print("Voice: the same hint after the automatic retry and when Retry Insert fails again, from any source")
  }

  @MainActor private static func failedInsertion() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let prep = IMKPrepareResult.fixture(ok: true, previous: nil)
    // A WebKit editor can miss the activation deadline with the same app still in front.
    for autoCopy in [true, false] {
      var commits = 0
      let bridge = IMKBridgeClient(testExchange: { request in
        precondition(request.operation == .commit)
        commits += 1
        return .failure("focus_changed", detail: "activation_timeout")
      })
      let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
      let board = coordinator.testPasteboard
      defer { board.releaseGlobally() }
      board.setString("previous", forType: .string)
      coordinator.settings.autoCopyOnFallback = autoCopy
      coordinator.testRejectCopy = true
      let vm = await coordinator.testFinishRecording(prep, asr: Transcript(), activations: [prep.pid], secure: false)
      guard case .fallback(let id, "测试草稿", let title, _, false, _, false) = vm.state else { preconditionFailure() }
      precondition(title == L("未能连接输入框，文字未填入", "Field not reachable. Text not inserted."), "Same-window timeout: \(title)")
      precondition(vm.isPresented && coordinator.history.first?.failDetail == "activation_timeout")
      precondition(!vm.copyFallback(id: id))
      try? await Task.sleep(for: .milliseconds(350))
      precondition(vm.isPresented && board.string(forType: .string) == "previous")
      coordinator.testRejectCopy = false
      precondition(vm.copyFallback(id: id) && board.string(forType: .string) == "测试草稿")
      var openings = 0
      coordinator.onRequestOpen = { link in
        precondition(link == .history)
        openings += 1
      }
      let oldAction = vm.onFallbackAction
      let next = await coordinator.testFinishRecording(prep, asr: Transcript { "下一条" }, activations: [], secure: false)
      try? await Task.sleep(for: .milliseconds(350))
      guard case .fallback(let nextID, "下一条", _, _, false, _, let copied) = next.state else { preconditionFailure() }
      precondition(!next.copyFallback(id: id) && next.isPresented && commits == 2 && copied == autoCopy)
      precondition(board.string(forType: .string) == (autoCopy ? "下一条" : "测试草稿"))
      let nextDraft = next.state
      for action in HUDViewModel.FallbackAction.allCases {
        oldAction?(action, id)
        precondition(next.isPresented && next.state == nextDraft && openings == 0 && commits == 2,
                     "Stale action affected a different draft")
      }
      next.onFallbackAction?(.history, nextID)
      precondition(!next.isPresented && openings == 1)
    }
    for cancelSession in [false, true] {
      let bridge = IMKBridgeClient(testExchange: { request in
        precondition(request.operation == .restore)
        return IMKReply()
      })
      let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
      coordinator.settings.autoCopyOnFallback = true
      let board = coordinator.testPasteboard
      defer { board.releaseGlobally() }
      board.setString("previous", forType: .string)
      let asr = Transcript {
        if cancelSession { coordinator.cancelActiveSession() }
        throw CancellationError()
      }
      let vm = await coordinator.testFinishRecording(prep, asr: asr, activations: [], secure: false, partial: "还没说完")
      precondition(board.string(forType: .string) == "previous")
      if cancelSession {
        precondition(!vm.isPresented && coordinator.history.isEmpty)
      } else {
        guard case .fallback(let id, "还没说完", _, _, false, false, false) = vm.state else { preconditionFailure() }
        precondition(vm.isPresented && coordinator.history.first?.failReason == "incomplete")
        precondition(vm.copyFallback(id: id) && board.string(forType: .string) == "还没说完")
      }
    }
    print("Voice: same-window timeout, copy failure and provider cancellation passed")
  }

  @MainActor private static func unconfirmedInsertion() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure("Unexpected deployment") })
    // Whether the editor gives no evidence or the reply vanishes in transit,
    // preserve the draft and clipboard until the user checks the field.
    let failures: [IMKSocket.Failure] = [.readTimeout, .peerClosed, .framing, .cancelled]
    let replies = [IMKReply.failure("insert_unconfirmed", detail: "no_commit_evidence")] +
      failures.map { IMKBridgeClient.transportFailure($0, operation: .commit, sent: true) }
    for reply in replies {
      for deferred in [false, true] {
        for autoCopy in [true, false] {
          let text = "测试草稿 🎙️"
          let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: deferred)
          var commits = 0
          let bridge = IMKBridgeClient(testExchange: { request in
            if request.operation == .restore { return IMKReply() }
            precondition(request.operation == .commit && request.text == text)
            commits += 1
            return reply
          })
          let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
          coordinator.settings.autoCopyOnFallback = autoCopy
          let board = coordinator.testPasteboard
          defer { board.releaseGlobally() }
          board.setString("previous", forType: .string)
          let vm = await coordinator.testFinishRecording(prep, asr: Transcript { text }, activations: [prep.pid], secure: false)
          precondition(board.string(forType: .string) == "previous", "Unconfirmed insertion overwrote clipboard")
          guard case .fallback(let id, let draft, let title, _, false, false, false) = vm.state else {
            preconditionFailure("Expected a copyable draft without retry or automatic copy")
          }
          precondition(title == L("无法确认是否已填入，请检查输入框", "Can't confirm insertion. Check the field."))
          precondition(vm.isPresented && draft == text && coordinator.history.count == 1)
          let record = coordinator.history[0]
          precondition(!record.delivered && record.finalText == text && record.failReason == "insert_unconfirmed")
          precondition(record.failDetail == reply.reasonDetail)
          vm.onFallbackAction?(.retry, id)
          precondition(vm.isPresented && commits == 1)
          vm.copyFallback(id: id)
          precondition(board.string(forType: .string) == text && commits == 1)
        }
      }
    }
  }

  @MainActor private static func manualRetry() async {
    // Retrying a visible draft is a new write attempt. Its acknowledgement, not
    // the first failure, controls both the card and the existing history entry.
    enum Outcome: CaseIterable { case securePrepare, secureCommit, lost, rejected, accepted, lateSecure, lateSuccess }
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    let (defaults, domain) = TestDefaults.make()
    var failures: [Outcome] = []
    for outcome in Outcome.allCases {
      var commits = 0
      var delayed: CheckedContinuation<IMKReply, Never>?
      let bridge = IMKBridgeClient(testExchange: { request in
        if request.operation == .restore { return IMKReply() }
        precondition(request.operation == .commit)
        commits += 1
        if commits == 1 { return .failure("focus_changed", detail: "activation_timeout") }
        if commits == 3 { return .failure("focus_changed", detail: "next_failure") }
        precondition(request.text == "测试草稿")
        switch outcome {
        case .securePrepare, .secureCommit: return .failure("secure_input")
        case .lost: return .failure("commit_reply_lost", detail: "read_timeout")
        case .rejected: return .failure("no_client", detail: "activation_timeout")
        case .accepted: return IMKReply(reason: "inserted")
        case .lateSecure, .lateSuccess: return await withCheckedContinuation { delayed = $0 }
        }
      })
      let diagnostics = ProductDiagnostics(defaults: defaults, domain: domain, destination: "https://example.test/v1/reports",
        upload: { _, _, _ in preconditionFailure() }, notify: {}, secure: { false })
      func expectTimeline(_ result: [DiagnosticKind]) async {
        let report = await diagnostics.export()!
        let sequence: [DiagnosticKind] = [.voiceStop, .processing, .voiceFinal, .focusLost, .voiceFallback, .voiceRetried]
        precondition(report.events.map(\.kind) == sequence + result + [.manual])
        let json = String(decoding: report.json, as: UTF8.self)
        precondition(!["测试草稿", "previous", "read_timeout", "activation_timeout", "\"app\"", "\"host\""].contains(where: json.contains))
      }
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, diagnostics: diagnostics)
      owner.testPrepareRetry = { [weak owner] in
        if outcome == .securePrepare { owner?.testEnterSecureInput() }
        return .fixture(ok: true, previous: nil)
      }
      let board = owner.testPasteboard
      defer { board.releaseGlobally() }
      board.setString("previous", forType: .string)
      let vm = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: Transcript(),
                                               activations: [], secure: false)
      guard case .fallback(let id, "测试草稿", _, _, false, true, false) = vm.state else { preconditionFailure() }
      let initial = owner.history
      vm.onFallbackAction?(.retry, id)
      vm.onFallbackAction?(.retry, id)
      guard let pending = owner.testRetryTask else { preconditionFailure() }
      if outcome == .lateSecure || outcome == .lateSuccess {
        for _ in 0..<500 where delayed == nil { await Task.yield() }
        guard let delayed else { preconditionFailure("Retry was never submitted") }
        owner.cancelActiveSession()
        _ = await owner.testFinishRecording(.fixture(ok: true, previous: nil), asr: Transcript { "下一条" },
                                             activations: [], secure: false)
        let next = vm.state, records = owner.history
        delayed.resume(returning: outcome == .lateSecure ? .failure("secure_input") : IMKReply(reason: "inserted"))
        await pending.value
        precondition(commits == 3 && vm.state == next && vm.isPresented && owner.history == records)
        continue
      }
      await pending.value
      precondition(owner.history.count == 1 && owner.history[0].id == initial[0].id)
      precondition(board.string(forType: .string) == "previous")
      switch outcome {
      case .securePrepare, .secureCommit:
        if case .fallback(_, let message, _, _, true, false, false) = vm.state, !message.contains("测试草稿"),
           commits == (outcome == .securePrepare ? 1 : 2), owner.history == initial { continue }
      case .lost, .rejected:
        let unknown = outcome == .lost
        guard case .fallback(let nextID, "测试草稿", _, _, false, let retry, false) = vm.state,
              nextID != id, retry != unknown, vm.isPresented, commits == 2 else { preconditionFailure() }
        if unknown {
          vm.onFallbackAction?(.retry, nextID)
          owner.testRejectCopy = true
          precondition(owner.testRetryTask == nil && !vm.copyFallback(id: nextID))
          precondition(board.string(forType: .string) == "previous")
          await expectTimeline([.receiptUncertain, .insertFailed, .voiceFallback])
          owner.testRejectCopy = false
          precondition(vm.copyFallback(id: nextID) && board.string(forType: .string) == "测试草稿")
          await expectTimeline([.receiptUncertain, .insertFailed, .voiceFallback, .clipboardCopy])
        } else {
          await expectTimeline([.noClient, .voiceFallback])
        }
        let record = owner.history[0]
        if !record.delivered && record.failReason == (unknown ? "insert_unconfirmed" : "no_client")
           && record.failDetail == (unknown ? "read_timeout" : "activation_timeout") { continue }
      case .accepted:
        await expectTimeline([.voiceInserted])
        if !vm.isPresented && owner.history[0].delivered && owner.history[0].failReason == nil &&
           owner.history[0].failDetail == nil && commits == 2 { continue }
      case .lateSecure, .lateSuccess: preconditionFailure()
      }
      failures.append(outcome)
    }
    precondition(failures.isEmpty, "Manual retry: \(failures)")
    print("Voice: retry receipts, secure input and superseded retries passed")
  }

  // A draft card owns its retry exactly until dismissal or cancellation. An
  // error card may be visible too, but cannot own, copy or retry the old text.
  @MainActor private static func fallbackOwnership() async {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure() })
    for text in ["下一条", "next draft", "混合 English"] {
      for secure in [false, true] {
        var commits: [String] = []
        let bridge = IMKBridgeClient(testExchange: { request in
          if request.operation == .commit {
            commits.append(request.text)
            return .failure("focus_changed", detail: "activation_timeout")
          }
          return IMKReply()
        })
        let owner = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
        owner.testPrepareRetry = { preconditionFailure("Stale retry") }
        owner.settings.autoCopyOnFallback = false
        let board = owner.testPasteboard
        defer { board.releaseGlobally() }
        board.setString("untouched", forType: .string)
        let vm = await owner.testFinishRecording(.fixture(ok: true, previous: nil),
          asr: Transcript { text }, activations: [], secure: false)
        guard case .fallback(let id, _, _, _, false, true, false) = vm.state else { preconditionFailure() }
        precondition(owner.isBusyForRestart)
        let records = owner.history
        if secure {
          _ = await owner.testFinishRecording(.fixture(ok: true, previous: nil),
            asr: Transcript { preconditionFailure() }, activations: [], secure: true)
        } else {
          owner.cancelActiveSession()
          owner.cancelActiveSession()
        }
        precondition(vm.isPresented == secure && !owner.isBusyForRestart)
        let state = vm.state
        for action in HUDViewModel.FallbackAction.allCases { vm.onFallbackAction?(action, id) }
        precondition(!vm.copyFallback(id: id) && vm.state == state && owner.history == records)
        precondition(owner.testRetryTask == nil && commits == [text] && board.string(forType: .string) == "untouched")
      }
    }
    print("Voice: cancelled and secure drafts reject stale copy, dismissal and retry actions")
  }

  @MainActor private static func retryTiming() async {
    // Cancel at each polling boundary, including the last tick before reopen.
    for cut in 0...18 {
      await Task { @MainActor in
        var ticks = 0, activations = 0, reopens = 0
        if cut == 0 { withUnsafeCurrentTask { $0?.cancel() } }
        await DictationCoordinator.activateRetryTarget(
          activate: { activations += 1 }, frontmost: { false }, valid: { true },
          reopen: { reopens += 1 }, now: { Double(ticks) / 40 },
          wait: { _ in
            ticks += 1
            if ticks == cut { withUnsafeCurrentTask { $0?.cancel() } }
          })
        precondition(ticks == cut && activations == (cut > 0 ? 1 : 0) && reopens == (cut > 5 ? 1 : 0))
      }.value
    }
    for foreground in [0, 25, 99, 120, 125, 126, 300, 450, 999] {
      for cancel in [0, 110, 200, 1000] {
        var ms = 0, activated = 0, escalated: [Int] = []
        await DictationCoordinator.activateRetryTarget(
          activate: { activated += 1 },
          frontmost: { ms >= foreground },
          valid: { ms < cancel },
          reopen: { escalated.append(ms) },
          now: { Double(ms) / 1000 },
          wait: { ms += $0; precondition(ms <= 480) })
        precondition(activated == (cancel == 0 ? 0 : 1))
        precondition(escalated == (cancel > 125 && foreground > 125 ? [125] : []))
        if cancel > 450 && foreground > 450 { precondition(ms == 450) }
      }
    }
  }

  @MainActor private static func previews() async throws {
    var suspended: [String: CheckedContinuation<IMKReply, Never>] = [:]
    var sent: [String] = [], callbacks: [String] = []
    var active: [UUID: Int] = [:]
    let bridge = IMKBridgeClient(testExchange: { request in
      let expected = request.operation == .commit ? 4.5 : 0.8
      precondition(abs(request.deadline - request.issued - expected) < 0.000001)
      if request.operation == .commit { return IMKReply() }
      precondition(request.operation == .preview)
      active[request.session, default: 0] += 1
      precondition(active[request.session] == 1)
      defer { active[request.session] = nil }
      sent.append(request.text)
      if request.text.hasSuffix("-hold") {
        return await withCheckedContinuation { suspended[request.text] = $0 }
      }
      return IMKReply()
    })
    @MainActor func awaitHold(_ label: String) async throws {
      for _ in 0..<500 {
        if suspended[label] != nil { return }
        try await Task.sleep(for: .milliseconds(2))
      }
      preconditionFailure("Preview did not start")
    }
    @MainActor func push(_ label: String, _ prep: IMKPrepareResult) {
      bridge.updateMarkedText(label, prep: prep) { reply in
        precondition(reply.ok)
        callbacks.append(label)
      }
    }
    for count in [1, 2, 128, 8192, 32768] {
      sent.removeAll()
      callbacks.removeAll()
      let old = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
      let current = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
      bridge.setTestSession(old)
      push("old-hold", old)
      try await awaitHold("old-hold")
      let obsolete = bridge.testPreviewTask!
      bridge.setTestSession(current)
      push("new-hold", current)
      try await awaitHold("new-hold")
      let running = bridge.testPreviewTask!
      suspended.removeValue(forKey: "old-hold")!.resume(returning: IMKReply())
      await obsolete.value
      precondition(bridge.testPreviewTask != nil && callbacks.isEmpty)
      for n in 1...count {
        push("obsolete", old)
        push("word-\(n)", current)
        if n.isMultiple(of: 128) { await Task.yield() }
      }
      precondition(sent == ["old-hold", "new-hold"])
      suspended.removeValue(forKey: "new-hold")!.resume(returning: IMKReply())
      await running.value
      precondition(sent == ["old-hold", "new-hold", "word-\(count)"])
      precondition(callbacks == ["new-hold", "word-\(count)"] && bridge.testPreviewTask == nil)
      push("commit-hold", current)
      try await awaitHold("commit-hold")
      let final = bridge.testPreviewTask!
      push("drop-on-commit", current)
      let result = await bridge.commit(text: "fixture", prep: current)
      precondition(result.ok)
      suspended.removeValue(forKey: "commit-hold")!.resume(returning: IMKReply())
      await final.value
      push("drop-after-commit", current)
      precondition(sent.last == "commit-hold" && callbacks.last == "word-\(count)")
      precondition(active.isEmpty && suspended.isEmpty && bridge.testPreviewTask == nil)
    }
    let gate = AudioStreamGate()
    let sink = Sink()
    let secure = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
    bridge.setTestSession(secure)
    precondition(gate.beginSession())
    gate.setASR(sink)
    bridge.updateMarkedText("secure-hold", prep: secure) { reply in
      precondition(gate.blockIfSecure(reason: reply.reason))
    }
    try await awaitHold("secure-hold")
    let preview = bridge.testPreviewTask!
    suspended.removeValue(forKey: "secure-hold")!.resume(returning: .failure("secure_input", detail: "secure_input_os"))
    await preview.value
    precondition(gate.blockIfSecure() && !gate.markReadyAndFlush() && sink.chunks.isEmpty)
    // A delayed denial belongs only to the session that issued the preview.
    let previous = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
    let replacement = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
    bridge.setTestSession(previous)
    precondition(gate.beginSession())
    bridge.updateMarkedText("previous-hold", prep: previous) { reply in
      _ = gate.blockIfSecure(reason: reply.reason)
    }
    try await awaitHold("previous-hold")
    let stale = bridge.testPreviewTask!
    bridge.setTestSession(replacement)
    precondition(gate.beginSession())
    gate.setASR(sink)
    gate.ingestChunk(Data([7, 0]))
    suspended.removeValue(forKey: "previous-hold")!.resume(returning: .failure("secure_input", detail: "secure_input_os"))
    await stale.value
    precondition(gate.markReadyAndFlush() && gate.stopAndDrainPreBuffer().wasReady)
    precondition(sink.chunks == [Data([7, 0])])
  }

  @MainActor private static func coldBoot() async {
    let abc = "com.apple.keylayout.ABC"
    let hans = "app.momonga.inputmethod.Momonga.Hans"
    let hant = "app.momonga.inputmethod.Momonga.Hant"
    // Advance a virtual TIS clock. Losing focus or losing the socket while settling must abort.
    for original in [abc, hans] {
      for alternative in [abc, hant] {
        for outcome in ["ready", "never", "lost", "switched", "no_source", "not_installed", "already_running", "unknown"] {
          var ms = 0, nudges = 0, selects = 0
          var restored: [String] = []
          var selected = original
          let source = await DictationCoordinator.wakeInputMethod(
            valid: { outcome != "switched" || ms < 320 },
            installed: { outcome != "not_installed" },
            running: { outcome == "already_running" || (outcome != "never" && ms >= 300) },
            socketReady: { ms >= 300 && (outcome != "lost" || ms < 320) },
            current: { outcome == "unknown" ? nil : selected },
            launch: { precondition(original == abc, "Already current: only selecting starts it"); return false },
            select: { value in
              selects += 1
              precondition(value == original)
              if outcome == "no_source" { return nil }
              selected = hans
              return selected
            },
            alternate: { value in
              nudges += 1
              precondition(value == original && ms >= 200)
              selected = alternative
              return selected
            },
            restore: { restored.append($0); selected = $0 }, now: { Double(ms) / 1000 },
            wait: { ms += $0; precondition(ms <= 1600) })
          precondition(nudges <= 1 && selects <= 2)
          switch outcome {
          case "ready":
            precondition(source == .ready(previous: original, selected: selected) && restored.isEmpty)
            precondition(nudges == (original == hans ? 1 : 0))
          case "not_installed", "already_running", "no_source", "unknown":
            precondition(source == nil && restored.isEmpty && ms == 0)
            precondition(selects == (outcome == "no_source" ? 1 : 0))
          default:
            let needsRestore = original != hans || alternative != abc
            precondition(source == nil && restored == (needsRestore ? [original] : []) && selected == original)
            if outcome == "never" { precondition(ms >= 1500) }
          }
        }
      }
    }
    // V2.1-ST-2: from another source 小飞鼠 is started in the background. Nothing is selected, so
    // there is nothing to restore either.
    for outcome in ["ready", "no_socket", "left", "switched", "left_starting"] {
      var ms = 0, launches = 0, current = abc
      var up = false
      let result = await DictationCoordinator.wakeInputMethod(
        valid: { !(outcome == "left" && ms >= 100) && !(outcome == "left_starting" && up) }, installed: { true },
        running: { up }, socketReady: { up && outcome != "no_socket" && ms >= 150 },
        current: { current }, launch: { launches += 1; up = true; return true },
        select: { _ in preconditionFailure("Started without selecting") },
        alternate: { _ in preconditionFailure("Started without selecting") },
        restore: { _ in preconditionFailure("Nothing was borrowed") }, now: { Double(ms) / 1000 },
        wait: { ms += $0; if outcome == "switched" { current = "com.apple.keylayout.US" }; precondition(ms <= 1600) })
      precondition(launches == 1)
      switch outcome {
      case "ready": precondition(result == .ready(previous: abc, selected: abc) && ms == 150)
      case "switched": precondition(result == .interrupted)
      default: precondition(result == nil)
      }
    }
    // A manual selection during startup belongs to the user, including the 60 ms
    // interval on a borrowed keyboard and the final socket settle interval.
    let us = "com.apple.keylayout.US"
    for (original, alternative, changeAt) in [(abc, hant, 50), (hans, abc, 60), (hans, hant, 30)] {
      for choice in [us, abc, hant] where choice != (changeAt == 50 ? hans : alternative) {
        var ms = 0, current = original
        var changed = false
        let result = await DictationCoordinator.wakeInputMethod(
          valid: { true }, installed: { true }, running: { ms >= 300 }, socketReady: { true },
          current: { current }, launch: { false }, select: { _ in current = hans; return current },
          alternate: { _ in current = alternative; return current },
          restore: { current = $0 }, now: { Double(ms) / 1000 },
          wait: { interval in
            ms += interval
            if interval == changeAt && !changed { changed = true; current = choice }
          })
        precondition(changed && current == choice && result == .interrupted, "Cold wake overwrote a manual keyboard selection")
      }
    }
    // Cancellation during a keyboard nudge must restore Hans, unless the user took over.
    for manual in [false, true] {
      await Task { @MainActor in
        var ms = 0, current = hans
        let result = await DictationCoordinator.wakeInputMethod(
          valid: { true }, installed: { true }, running: { false }, socketReady: { false },
          current: { current }, launch: { false }, select: { current = $0; return current },
          alternate: { _ in current = abc; return current },
          restore: { current = $0 }, now: { Double(ms) / 1000 },
          wait: { interval in
            ms += interval
            if interval == 60 {
              if manual { current = us }
              withUnsafeCurrentTask { $0?.cancel() }
            }
          })
        precondition(result == (manual ? .interrupted : nil) && current == (manual ? us : hans))
      }.value
    }
    typealias Phase = DictationCoordinator.RetryPhase
    let failures: [(String, String?, [Phase])] = [
      ("bridge_timeout", "connect_enoent", [.coldOnly, .beforeCommit, .afterCommit, .afterInlineCommit]),
      ("bridge_timeout", "connect_econnrefused", [.coldOnly, .beforeCommit, .afterCommit, .afterInlineCommit]),
      ("bridge_timeout", "read_timeout", [.beforeCommit]),
      ("bridge_timeout", nil, [.beforeCommit]),
      ("focus_changed", "session_unknown", [.afterCommit]),
      ("focus_changed", "client_changed", []),
      ("insert_unconfirmed", "no_commit_evidence", []),
      ("secure_input", nil, []), ("no_client", nil, [.beforeCommit, .afterCommit, .afterInlineCommit]), ("incomplete", nil, []),
      // The input method already made several tries.
      ("no_client", "activation_tries", [])
    ]
    for phase in [Phase.coldOnly, .beforeCommit, .afterCommit, .afterInlineCommit] {
      for (reason, detail, allowed) in failures {
        for source in [abc, hans, nil] {
          for success in [true, false] {
            for stop in [0, 1, 2, 3] {
              var stage = 0, wakes = 0, waits = 0, attempts = 0, sessions = 0
              var restored: [String] = []
              let cold = allowed.contains(.coldOnly)
              let result = await DictationCoordinator.retryPrepare(phase, reason: reason, detail: detail,
                valid: { stage != stop },
                wake: { wakes += 1; stage = 1; return source.map { .ready(previous: $0, selected: hans) } },
                wait: { waits += 1; stage = 1 },
                prepare: { previous in
                  precondition(previous == (cold && source == abc ? abc : nil))
                  attempts += 1
                  stage = 2
                  return .fixture(ok: success, previous: previous)
                },
                current: { hans }, restoreSource: { restored.append($0) },
                restoreSession: { precondition($0.ok); sessions += 1 },
                sourceChanged: { preconditionFailure("Unexpected input source change") })
              let entered = allowed.contains(phase) && stop != 0
              let woke = entered && cold
              let delayed = entered && (phase == .afterCommit || phase == .afterInlineCommit) && (!cold || source == nil)
              let attempt = entered && !(phase == .coldOnly && source == nil) && !(stop == 1 && (woke || delayed))
              precondition(wakes == (woke ? 1 : 0) && waits == (delayed ? 1 : 0))
              precondition(attempts == (attempt ? 1 : 0))
              precondition(result?.ok == (attempt && stop != 2 ? success : nil))
              precondition(restored == (woke && source == abc && !(attempt && success) ? [abc] : []))
              precondition(sessions == (attempt && stop == 2 && success ? 1 : 0))
            }
          }
        }
      }
      for stage in ["wake", "handoff", "prepare"] {
        for success in [true, false] {
          var current = hans, attempts = 0, sessions = 0, changes = 0
          let result = await DictationCoordinator.retryPrepare(phase, reason: "bridge_timeout", detail: "connect_enoent",
            valid: { true },
            wake: {
              if stage != "prepare" { current = hant }
              return stage == "wake" ? .interrupted : .ready(previous: abc, selected: hans)
            },
            wait: { preconditionFailure() },
            prepare: { previous in
              attempts += 1
              current = hant
              return .fixture(ok: success, previous: previous)
            },
            current: { current }, restoreSource: { current = $0 },
            restoreSession: { precondition($0.ok); sessions += 1 }, sourceChanged: { changes += 1 })
          precondition(result == nil && current == hant && changes == 1)
          precondition(attempts == (stage == "prepare" ? 1 : 0) && sessions == (success ? attempts : 0))
        }
      }
    }
  }

  @MainActor private static func unlock() async throws {
    for forced in [false, true] {
      let loaded = OpenAIOAuthSession(accessToken: "loaded", refreshToken: "fixture", expiresAt: .distantFuture, clientID: "test")
      let fresh = OpenAIOAuthSession(accessToken: "fresh", refreshToken: "fixture", expiresAt: .distantFuture, clientID: "test")
      var reads = 0
      let manager = OpenAIOAuthManager(session: nil, load: { reads += 1; return reads == 1 ? nil : loaded },
        save: { _ in true }, remove: { true }, refresh: { _ in fresh }, revoke: { _ in })
      do { _ = try await manager.accessToken(); preconditionFailure("Locked credential unexpectedly available") }
      catch { precondition(!manager.isSignedIn) }
      let first = try await manager.accessToken(forceRefresh: forced)
      let second = try await manager.accessToken()
      precondition(first == (forced ? "fresh" : "loaded") && first == second && reads == 2)
    }
  }

  private static func downloadResponses() {
    for domain in ["MomongaUpdater", "QwenInstall"] {
      for status: Int? in [nil, 199, 200, 204, 206, 299, 300, 404, 429, 503] {
        for received: Int64 in [0, 10, 11, .max] {
          for total: Int64 in [-1, 10, 11, .max] {
            let error = UpdateArchive.downloadError(status: status, received: received, total: total,
              limit: 10, domain: domain, oversized: UpdateArchive.error("size"))
            if let status, !(200...299).contains(status) {
              precondition(error?.code == status && error?.domain == domain)
            } else if received > 10 || total > 10 {
              precondition(error?.localizedDescription == "size")
            } else {
              precondition(error == nil)
            }
          }
        }
      }
    }
  }

  private static func configuration() throws {
    let defaults = TestDefaults.make().defaults
    precondition(DictationCoordinator.fnUsage(defaults: nil) == 2)
    precondition(DictationCoordinator.fnUsage(defaults: defaults) == 2)
    for value in [-1, 0, 1, 2, 3, 99] {
      defaults.set(value, forKey: "AppleFnUsageType")
      precondition(DictationCoordinator.fnUsage(defaults: defaults) == value)
    }
    let models = ["qwen3", "QWEN3:8b", "qwen2", "Doubao-seed-1-6-flash", "deepseek-reasoner", "o3-mini", "gpt-5", "gpt-4"]
    for endpoint in ["http://127.0.0.1:9000/v1/chat/completions", "https://example.test/v1/chat/completions"] {
      let service = ServiceEndpoint(endpoint)!
      // A per-request timeout does not cap the lifetime of a trickling response.
      for config in [ServiceTransport.session(for: service).configuration,
                     ServiceTransport.ephemeralConfiguration(for: service)] {
        precondition(config.timeoutIntervalForRequest == 30 && config.timeoutIntervalForResource == 60)
      }
      for (request, resource) in [(1.5, 5.0), (30.0, 120.0)] {
        let config = ServiceTransport.ephemeralConfiguration(for: service, requestTimeout: request, resourceTimeout: resource)
        precondition(config.timeoutIntervalForRequest == request && config.timeoutIntervalForResource == resource)
      }
      // Polishing may take longer the longer the text, up to two minutes. A polish that fits the
      // shared session reuses it; a longer one gets a session that lets it finish.
      precondition(AIPolishService.timeout(base: 20, for: "") == 20)
      precondition(abs(AIPolishService.timeout(base: 20, for: String(repeating: "字", count: 1000)) - 40) < 0.001)
      precondition(AIPolishService.timeout(base: 45, for: String(repeating: "字", count: 10_000)) == AIPolishService.maxTimeout)
      precondition(AIPolishService.maxTimeout == 120)
      let brief = AIPolishService.session(for: service, seconds: 20, waitingUpTo: 20)
      precondition(!brief.own && brief.session === ServiceTransport.session(for: service))
      let stream = AIPolishService.session(for: service, seconds: 50, waitingUpTo: 30)
      precondition(!stream.own && stream.session === ServiceTransport.session(for: service))
      for (seconds, reply) in [(40.0, 40.0), (100.0, 30.0), (120.0, 120.0)] {
        let lengthy = AIPolishService.session(for: service, seconds: seconds, waitingUpTo: reply)
        let config = lengthy.session.configuration
        precondition(lengthy.own && config.timeoutIntervalForRequest == reply && config.timeoutIntervalForResource == seconds + 5)
        if service.isLoopback { precondition(config.connectionProxyDictionary?.isEmpty == true) }
        lengthy.session.invalidateAndCancel()
      }
      for provider in LLMProviderPreset.allCases where ![.asrBuiltIn, .appleIntelligence].contains(provider) {
        var settings = AppSettings()
        settings.llmProvider = provider
        for model in models {
          let request = AIPolishService.completionRequest(endpoint: service, settings: settings, model: model,
            systemPrompt: "system", text: "input", apiKey: "")!
          let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
          precondition(request.url == service.url && request.httpMethod == "POST" && body["model"] as? String == model)
          precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
          let ark = provider == .volcArk && model == models[3]
          let openAI = [models[5], models[6]].contains(model)
          let long = (model == models[3] && !ark) || [models[4], models[5]].contains(model) || openAI
          precondition((body["temperature"] == nil) == openAI)
          precondition((body["thinking"] as? [String: String]) == (ark ? ["type": "disabled"] : nil))
          let effort = provider == .ollama && models.prefix(2).contains(model)
          precondition(body["think"] == nil && (body["reasoning_effort"] as? String) == (effort ? "none" : nil))
          let base: TimeInterval = long ? 45 : service.isLoopback || provider == .ollama ? 30 : 20
          precondition(request.timeoutInterval == AIPolishService.timeout(base: base, for: "input"))
        }
      }
    }
  }

  private static func connect(_ port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    precondition(fd >= 0)
    var peer = sockaddr_in()
    peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    peer.sin_family = sa_family_t(AF_INET)
    peer.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
    peer.sin_port = port.bigEndian
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    let rc = withUnsafePointer(to: &peer) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    precondition(rc == 0)
    return fd
  }

  private static func callbackSocket() async throws {
    for n in 0..<16 {
      let target = "/test"
      let state = UUID().uuidString
      let listener = try LoopbackHTTPListener(preferredPort: 0, expectedPath: target, expectedState: state)
      let fds = listener.testDescriptors
      for fd in fds {
        precondition(fd >= 0 && fcntl(fd, F_GETFL) & O_NONBLOCK != 0 && fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
      }
      let mode = n % 4
      if mode == 0 || mode == 3 {
        for _ in 0..<(n / 4) {
          let fd = connect(listener.boundPort)
          var reset = linger(l_onoff: 1, l_linger: 0)
          setsockopt(fd, SOL_SOCKET, SO_LINGER, &reset, socklen_t(MemoryLayout<linger>.size))
          close(fd)
        }
      }
      let waiter = Task.detached { try await listener.waitForCallback(timeoutSeconds: mode == 0 ? 0.02 : 3) }
      if mode == 3 {
        let denied = n / 4 % 2 == 1
        let outcome = denied ? "error=access_denied" : "code=fixture%2Bvalue%3D"
        for expected in [405, 404, 400, 200] {
          let fd = connect(listener.boundPort)
          defer { close(fd) }
          let path = expected == 404 ? "/stray" : target
          let value = expected == 400 ? "no" : state
          let padding = String(repeating: "x", count: 2048 * (1 + n / 4))
          let method = expected == 405 ? "POST" : "GET"
          let request = "\(method) \(path)?state=\(value)&\(outcome) HTTP/1.1\r\nX-Test: \(padding)\r\n\r\n"
          let bytes = Array(request.utf8)
          let sent = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, $0.count, 0) }
          precondition(sent == bytes.count)
          var response = Data(), buf = [UInt8](repeating: 0, count: 4096)
          while true {
            let len = recv(fd, &buf, buf.count, 0)
            precondition(len >= 0)
            if len == 0 { break }
            response.append(contentsOf: buf.prefix(len))
          }
          precondition(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 \(expected) "))
        }
        let callback = try await waiter.value
        precondition(callback == (denied ? ["error": "access_denied", "state": state]
                                         : ["code": "fixture+value=", "state": state]))
      } else {
        if mode == 1 { waiter.cancel() }
        if mode == 2 { listener.stop() }
        do { _ = try await waiter.value; preconditionFailure("Missing OAuth failure") }
        catch is CancellationError {}
        catch { precondition(mode == 0 && (error as NSError).code == -12) }
      }
      listener.stop()
      // Timeout/cancel can return while the accept loop is unwinding.
      for _ in 0..<200 where fds.contains(where: { fcntl($0, F_GETFD) != -1 }) {
        try await Task.sleep(for: .milliseconds(5))
      }
      for fd in fds { precondition(fcntl(fd, F_GETFD) == -1 && errno == EBADF) }
    }
  }

  private static func streaming() async throws {
    let gate = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: gate, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: gate) }
    let server = Process()
    let out = Pipe()
    let control = Pipe()
    server.standardInput = control
    server.standardOutput = out
    server.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    server.arguments = ["python3", "-I", "-u", "Tests/VoiceServer.py", gate.path]
    try server.run()
    defer {
      control.fileHandleForWriting.closeFile()
      server.waitUntilExit()
      precondition(server.terminationStatus == 0)
    }
    let first = out.fileHandleForReading.availableData
    let port = UInt16(String(decoding: first, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))!
    // The WebSocket is opening when the user revokes sharing. The first packet is still pending.
    var consent = DictationConsent()
    var settings = AppSettings()
    settings.allowCloudVocabulary = true
    settings.personalTerms = ["测试词Example"]
    settings.doubaoEndpoint = "ws://127.0.0.1:\(port)/doubao/revoke"
    let held = DoubaoASRSession(settings: settings, consent: consent, credential: { _ in "local" })
    defer { held.cancel() }
    let opening = Task { try await held.start() }
    try await AsyncTimeout.run(seconds: 3) {
      while !FileManager.default.fileExists(atPath: gate.appendingPathComponent("opening").path) {
        try await Task.sleep(for: .milliseconds(10))
      }
    }
    consent.revoke(vocabulary: true, polish: false)
    try Data().write(to: gate.appendingPathComponent("revoked"))
    try await opening.value
    let delivered = try await held.finish(finalChunk: Data())
    precondition(delivered.text == "2D")
    for doubao in [true, false] {
      func makeSession(_ fixture: String) -> ASRSession {
        let endpoint = "ws://127.0.0.1:\(port)/\(doubao ? "doubao" : "dashscope")/\(fixture)"
        var s = AppSettings()
        s.doubaoEndpoint = endpoint
        s.dashscopeASREndpoint = endpoint
        if doubao { return DoubaoASRSession(settings: s, credential: { _ in "local" }) }
        return DashScopeRealtimeASRSession(settings: s, credential: { _ in "local" })
      }

      // Each partial must arrive before the next audio chunk, and before finish.
      let live = makeSession("live")
      let (partials, sink) = AsyncStream<String>.makeStream()
      defer { sink.finish(); live.cancel() }
      live.onPartialText = { sink.yield($0) }
      try await live.start()
      // A duplicate start must not replace the socket its owner is still using.
      do {
        try await live.start()
        preconditionFailure("A streaming session opened twice")
      } catch is CancellationError {}
      for expected in ["二", "二 D"] {
        live.sendAudioChunk(Data(repeating: 0, count: 6400))
        let partial = try await AsyncTimeout.run(seconds: 2) { await partials.first { _ in true } }
        precondition(partial == expected, "Unexpected partial from \(doubao ? "Doubao" : "DashScope")")
      }
      let final = try await live.finish(finalChunk: Data())
      precondition(final.text == "2D" && final.serverAudioDurationMs == 1200)

      for size in [-2, -1, 0, 2, 6398, 6400, 6402, 12800, 12802] {
        let session = makeSession(String(size))
        defer { session.cancel() }
        if size == -2 {
          do {
            if let client = session as? DoubaoASRSession { try await client.start(handshakeTimeout: 0.15) }
            else { try await (session as! DashScopeRealtimeASRSession).start(handshakeTimeout: 0.15) }
            preconditionFailure("Stalled handshake did not time out")
          } catch let error as URLError { precondition(error.code == .timedOut) }
          continue
        }
        if size == -1 {
          let task = Task { try await session.start() }
          try await Task.sleep(for: .milliseconds(50))
          task.cancel()
          do { try await task.value; preconditionFailure("Handshake survived cancellation") }
          catch is CancellationError {}
          continue
        }
        try await session.start()
        let chunk = Data(repeating: 0, count: size + 1).dropFirst()
        async let first = session.finish(finalChunk: chunk)
        async let second = session.finish(finalChunk: chunk)
        let (result, replay) = try await (first, second)
        precondition(result.text == "2D" && result.serverAudioDurationMs == 1200)
        precondition(replay.text == result.text && replay.serverAudioDurationMs == result.serverAudioDurationMs)
      }
    }
  }
}

private extension HUDVisualState {
  var fallbackTitle: String? {
    if case .fallback(_, _, let title, _, _, _, _) = self { return title }
    return nil
  }
}
