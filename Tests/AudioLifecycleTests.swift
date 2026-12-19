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
    secureInput()
    secureDuringFlush()
    speechSettings()
    await coldBoot()
    try await commitOwnership()
    try await workspaceRoundTrip()
    await unconfirmedInsertion()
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

  @MainActor private static func workspaceRoundTrip() async throws {
    final class Transcript: ASRSession {
      var onPartialText: ((String) -> Void)?
      func start() async throws {}
      func sendAudioChunk(_ data: Data) {}
      func finish(finalChunk: Data) async throws -> ASRResult { ASRResult(text: "测试草稿") }
      func cancel() {}
    }
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let manager = RimeConfigManager(home: home, request: { preconditionFailure("Unexpected deployment") })
    // Switching away and back before prepare completes is invisible to the IME.
    // A same-process activation is allowed. Secure input must discard any draft.
    for deferred in [false, true] {
      let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: deferred)
      for switched in [true, false] {
        for secure in [false, true] {
          var sent: [IMKRequest.Operation] = []
          let bridge = IMKBridgeClient(testExchange: { request in
            sent.append(request.operation)
            return IMKReply()
          })
          let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
          let apps = [prep.pid, switched ? prep.pid + 1 : prep.pid, prep.pid]
          let vm = await coordinator.testFinishRecording(prep, asr: Transcript(), activations: apps, secure: secure)
          for _ in 0..<500 where sent.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
          precondition(sent == [switched || secure ? .restore : .commit],
                       "Unexpected submission after activation sequence \(apps), secure=\(secure): \(sent)")
          if secure {
            precondition(coordinator.history.isEmpty)
          } else if switched {
            let record = coordinator.history.first
            precondition(record?.delivered == false && record?.failReason == "focus_changed")
            guard case .fallback(let id, "测试草稿", _, _, false, _, false) = vm.state else { preconditionFailure() }
            let board = coordinator.testPasteboard
            defer { board.releaseGlobally() }
            vm.copyFallback(id: id)
            precondition(board.string(forType: .string) == "测试草稿" && sent == [.restore])
          } else {
            precondition(coordinator.history.first?.delivered == true)
          }
        }
      }
    }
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
          bridge.setTestSession(prep)
          let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge)
          coordinator.settings.autoCopyOnFallback = autoCopy
          let board = coordinator.testPasteboard
          defer { board.releaseGlobally() }
          board.setString("previous", forType: .string)
          let result = await bridge.commit(text: text, prep: prep)
          let vm = coordinator.testInsertionFallback(result, text: text, prep: prep)
          precondition(board.string(forType: .string) == "previous", "Unconfirmed insertion overwrote clipboard")
          guard case .fallback(let id, let draft, let title, _, false, false, false) = vm.state else {
            preconditionFailure("Expected a copyable draft without retry or automatic copy")
          }
          precondition(title == L("请检查原输入框，确认是否已填入", "Check the original field for your text"))
          precondition(vm.isPresented && draft == text && coordinator.history.count == 1)
          let record = coordinator.history[0]
          precondition(!record.delivered && record.finalText == text && record.failReason == "insert_unconfirmed")
          precondition(record.failDetail == reply.reasonDetail)
          vm.onRetryFallback?()
          precondition(vm.isPresented && commits == 1)
          vm.copyFallback(id: id)
          precondition(board.string(forType: .string) == text && commits == 1)
        }
      }
    }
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
        for outcome in ["ready", "never", "lost", "switched", "no_source", "not_installed", "already_running"] {
          var ms = 0, nudges = 0, selects = 0
          var restored: [String] = []
          var selected = original
          let source = await DictationCoordinator.wakeInputMethod(
            valid: { outcome != "switched" || ms < 320 },
            installed: { outcome != "not_installed" },
            running: { outcome == "already_running" || (outcome != "never" && ms >= 300) },
            socketReady: { ms >= 300 && (outcome != "lost" || ms < 320) },
            current: { original },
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
            precondition(source == (selected == original ? "" : original) && restored.isEmpty)
            precondition(nudges == (original == hans ? 1 : 0))
          case "not_installed", "already_running", "no_source":
            precondition(source == nil && restored.isEmpty && ms == 0)
            precondition(selects == (outcome == "no_source" ? 1 : 0))
          default:
            precondition(source == nil && restored == [original] && selected == original)
            if outcome == "never" { precondition(ms >= 1500) }
          }
        }
      }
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
      ("secure_input", nil, []), ("no_client", nil, [.beforeCommit, .afterCommit, .afterInlineCommit]), ("incomplete", nil, [])
    ]
    for phase in [Phase.coldOnly, .beforeCommit, .afterCommit, .afterInlineCommit] {
      for (reason, detail, allowed) in failures {
        for source in [abc, "", nil] {
          for success in [true, false] {
            for stop in [0, 1, 2, 3] {
              var stage = 0, wakes = 0, waits = 0, attempts = 0, sessions = 0
              var restored: [String] = []
              let cold = allowed.contains(.coldOnly)
              let result = await DictationCoordinator.retryPrepare(phase, reason: reason, detail: detail,
                valid: { stage != stop },
                wake: { wakes += 1; stage = 1; return source },
                wait: { waits += 1; stage = 1 },
                prepare: { previous in
                  precondition(previous == (cold && source == abc ? abc : nil))
                  attempts += 1
                  stage = 2
                  return .fixture(ok: success, previous: previous)
                },
                restoreSource: { restored.append($0) },
                restoreSession: { precondition($0.ok); sessions += 1 })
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
    let suite = "app.momonga.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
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
          let openAI = provider == .openai && [models[5], models[6]].contains(model)
          let long = (model == models[3] && !ark) || [models[4], models[5]].contains(model) || openAI
          precondition((body["temperature"] == nil) == openAI)
          precondition((body["thinking"] as? [String: String]) == (ark ? ["type": "disabled"] : nil))
          let effort = provider == .ollama && models.prefix(2).contains(model)
          precondition(body["think"] == nil && (body["reasoning_effort"] as? String) == (effort ? "none" : nil))
          precondition(request.timeoutInterval == (long ? 45 : service.isLoopback || provider == .ollama ? 30 : 20))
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
    let server = Process()
    let out = Pipe()
    let control = Pipe()
    server.standardInput = control
    server.standardOutput = out
    server.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    server.arguments = ["python3", "-I", "-u", "Tests/VoiceServer.py"]
    try server.run()
    defer {
      control.fileHandleForWriting.closeFile()
      server.waitUntilExit()
      precondition(server.terminationStatus == 0)
    }
    let first = out.fileHandleForReading.availableData
    let port = UInt16(String(decoding: first, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))!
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
