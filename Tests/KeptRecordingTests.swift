import Darwin
import Foundation

/// V2-KR: a dictation that couldn't be recognized keeps its recording, and 「再试一次」 recognizes it
/// again with the engine of now, from the bubble or from 听写记录.
enum KeptRecordingTests {
  private final class Transcript: ASRSession {
    let final: @MainActor () throws -> String
    init(_ final: @escaping @MainActor () throws -> String) { self.final = final }
    var onPartialText: ((String) -> Void)?
    func start() async throws {}
    func sendAudioChunk(_ data: Data) {}
    func finish(finalChunk: Data) async throws -> ASRResult { ASRResult(text: try await final()) }
    func cancel() {}
  }

  /// One second of speech, 16 kHz 16-bit mono.
  static func speech(seconds: Double = 1) -> Data {
    let samples = (0..<Int(16_000 * seconds)).map { Int16(truncatingIfNeeded: ($0 % 32) * 400 - 6400) }
    return samples.withUnsafeBytes { Data($0) }
  }

  @MainActor static func run() async throws {
    try store()
    try await failures()
    try startup()
    try await retries()
    await shortPress()
    print("V2-KR: kept recordings, their files, 「再试一次」 from the bubble and the list, limits and Esc passed")
  }

  @MainActor private static func owner(_ home: URL, commits: ((String) -> Void)? = nil) -> DictationCoordinator {
    let owner = DictationCoordinator(
      testRimeConfig: RimeConfigManager(home: home, request: { preconditionFailure() }),
      testBridge: IMKBridgeClient(testExchange: { request in
        if request.operation == .commit { commits?(request.text) }
        return IMKReply()
      }),
      testStore: SettingsStore(base: home))
    owner.settings.dictationEnabled = true
    owner.settings.soundFeedbackEnabled = false
    return owner
  }

  /// A press by mistake, with a key click loud enough to count as voice: no words and under a
  /// second of audio keeps nothing and says so in one line. A second of speech is kept.
  @MainActor private static func shortPress() async {
    let prep = IMKPrepareResult.fixture(ok: true, previous: "com.apple.keylayout.ABC")
    for (seconds, kept) in [(0.4, false), (0.99, false), (1.0, true)] {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      let owner = owner(home)
      let vm = await owner.testFinishRecording(prep, asr: Transcript { "" }, activations: [], secure: false,
                                               retention: [true], speech: speech(seconds: seconds))
      if kept {
        precondition(owner.history.count == 1 && owner.keptIDs.count == 1, "\(seconds) s: \(owner.history)")
        guard case .fallback(_, DictationCoordinator.nothingRecognized, _, _, true, false, false) = vm.state else {
          preconditionFailure("\(seconds) s: \(vm.state)")
        }
      } else {
        precondition(owner.history.isEmpty && owner.keptIDs.isEmpty, "\(seconds) s kept an entry: \(owner.history)")
        precondition(vm.state == .notice && vm.notice == DictationCoordinator.nothingHeard && vm.isPresented,
                     "\(seconds) s: \(vm.state) \(vm.notice ?? "-")")
      }
    }
  }

  private static func mode(_ url: URL) -> mode_t {
    var st = stat()
    precondition(lstat(url.path, &st) == 0, url.path)
    return st.st_mode & 0o777
  }

  /// Files are owner-only and only exist for entries; memory holds the rest.
  @MainActor private static func store() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let folder = home.appendingPathComponent("Recordings")
    let kept = KeptRecordings(folder: folder)
    let (a, b) = (UUID(), UUID())
    kept.keep(Data([1, 2]), for: a, onDisk: true)
    kept.keep(Data([3]), for: b, onDisk: false)
    let file = folder.appendingPathComponent("\(a.uuidString).pcm")
    precondition(mode(folder) == 0o700 && mode(file) == 0o600)
    precondition(kept.isOnDisk(a) && !kept.isOnDisk(b) && kept.pcm(for: a) == Data([1, 2]) && kept.pcm(for: b) == Data([3]))
    precondition((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [file.lastPathComponent])
    kept.moveToMemory()
    precondition(!FileManager.default.fileExists(atPath: folder.path) && kept.pcm(for: a) == Data([1, 2]) && kept.ids == [a, b])
    kept.remove(a)
    precondition(kept.ids == [b])
    kept.removeAll()
    precondition(kept.ids.isEmpty)
  }

  /// Every way a dictation with speech ends without its text keeps the recording; Esc, secure
  /// input and silence never do. On disk only where the entry is saved.
  @MainActor private static func failures() async throws {
    // From ABC, where a failed insert points to 「重新填入」. A card with a kept recording never does.
    let prep = IMKPrepareResult.fixture(ok: true, previous: "com.apple.keylayout.ABC")
    func noRetryHint(_ hint: String?) -> Bool { hint?.contains(L("重新填入", "Retry Insert")) != true }
    let dropped = { () throws -> String in throw URLError(.networkConnectionLost) }
    struct Case { let name: String; let asr: @MainActor () throws -> String; let partial: String; let speech: Bool
      let secure: Bool; let device: Bool; let retention: [Bool]; let kept: Bool; let onDisk: Bool }
    let cases = [
      Case(name: "dropped", asr: dropped, partial: "", speech: true, secure: false, device: false, retention: [true], kept: true, onDisk: true),
      Case(name: "memory only", asr: dropped, partial: "", speech: true, secure: false, device: false, retention: [false], kept: true, onDisk: false),
      Case(name: "saving off mid-recording", asr: dropped, partial: "", speech: true, secure: false, device: false, retention: [true, false], kept: true, onDisk: false),
      Case(name: "empty answer", asr: { "" }, partial: "", speech: true, secure: false, device: false, retention: [true], kept: true, onDisk: true),
      Case(name: "stream broke off", asr: dropped, partial: "说到一半", speech: true, secure: false, device: false, retention: [true], kept: true, onDisk: true),
      Case(name: "microphone gone", asr: dropped, partial: "", speech: true, secure: false, device: true, retention: [true], kept: true, onDisk: true),
      Case(name: "microphone gone with draft", asr: dropped, partial: "说到一半", speech: true, secure: false, device: true, retention: [true], kept: true, onDisk: true),
      Case(name: "no speech", asr: dropped, partial: "", speech: false, secure: false, device: false, retention: [true], kept: false, onDisk: false),
      Case(name: "secure input", asr: dropped, partial: "", speech: true, secure: true, device: false, retention: [true], kept: false, onDisk: false),
    ]
    for c in cases {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      let owner = owner(home)
      let vm = await owner.testFinishRecording(prep, asr: Transcript(c.asr), activations: [], secure: c.secure,
                                               partial: c.partial, deviceFailure: c.device, retention: c.retention,
                                               speech: c.speech ? speech() : nil)
      let folder = home.appendingPathComponent("Momonga/Recordings")
      let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      guard c.kept else {
        precondition(owner.keptIDs.isEmpty && files.isEmpty && vm.retriesRecognition == nil, c.name)
        precondition(owner.history.allSatisfy { $0.failReason != DictationRecord.unrecognized }, c.name)
        continue
      }
      guard let entry = owner.history.first, owner.keptIDs == [entry.id] else { preconditionFailure("\(c.name): \(owner.history) \(owner.keptIDs) \(vm.state)") }
      precondition(files == (c.onDisk ? ["\(entry.id.uuidString).pcm"] : []), "\(c.name): \(files)")
      if c.partial.isEmpty {
        precondition(entry.audioDurationMs == 1000, c.name)
        precondition(entry.failReason == DictationRecord.unrecognized && entry.finalText.isEmpty && entry.failDetail?.isEmpty == false, c.name)
        guard case .fallback(let card, _, _, let hint, true, false, false) = vm.state, vm.retriesRecognition == card,
              noRetryHint(hint) else {
          preconditionFailure("\(c.name): \(vm.state)")
        }
      } else {
        precondition(entry.failReason == "incomplete" && entry.finalText == c.partial, c.name)
        guard case .fallback(let card, "说到一半", _, let hint, false, false, _) = vm.state, vm.retriesRecognition == card,
              noRetryHint(hint) else {
          preconditionFailure("\(c.name): \(vm.state)")
        }
      }
      // The saved history holds the entry exactly when the file exists.
      let saved = SettingsStore(base: home).loadHistory().map(\.id)
      precondition(saved == (c.onDisk ? [entry.id] : []), c.name)
    }

    // Esc and turning dictation off end the recording without keeping it.
    for off in [false, true] {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      let owner = owner(home)
      _ = owner.testBeginPreview(nil, inline: false)
      owner.audioRecorder.onPCMChunk = { owner.recordingTape.append($0) }
      owner.audioRecorder.onPCMChunk?(speech())
      if off { owner.updateSettings { $0.dictationEnabled = false } } else { owner.testShortcut([.escape]) }
      precondition(owner.recordingTape.take().isEmpty && owner.history.isEmpty && owner.keptIDs.isEmpty)
    }
  }

  /// After a start of the app there is no file without an entry and no 「再试一次」 without a file.
  /// A history file of 2.0.2 reads as before.
  @MainActor private static func startup() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = SettingsStore(base: home)
    let (withFile, withoutFile, recognized, stray) = (UUID(), UUID(), UUID(), UUID())
    // 2.0.2 wrote these fields; an incomplete draft of 2.0.2 has no recording.
    let old = #"[{"id":"\#(UUID().uuidString)","timestamp":788000000,"rawText":"旧的","finalText":"旧的","appName":"Notes","appBundleID":"com.apple.Notes","delivered":false,"failReason":"incomplete","failDetail":"stream_interrupted","providerName":"豆包","polishMode":"raw","durationMs":1200,"audioDurationMs":1000}]"#
    var history = try JSONDecoder().decode([DictationRecord].self, from: Data(old.utf8))
    for (id, reason) in [(withFile, DictationRecord.unrecognized), (withoutFile, DictationRecord.unrecognized), (recognized, nil)] {
      history.insert(DictationRecord(id: id, rawText: reason == nil ? "好了" : "", finalText: reason == nil ? "好了" : "",
                                     appName: "Notes", appBundleID: "com.apple.Notes", delivered: false, failReason: reason,
                                     failDetail: reason == nil ? nil : "连接断了", providerName: "Groq", polishMode: .raw,
                                     durationMs: 1000, audioDurationMs: 1000), at: 0)
    }
    precondition(store.saveHistory(history))
    let folder = store.appSupportDir.appendingPathComponent("Recordings")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for name in [withFile, recognized, stray].map({ "\($0.uuidString).pcm" }) + [".\(UUID().uuidString).tmp", "notes.txt"] {
      try Data([1]).write(to: folder.appendingPathComponent(name))
    }
    let owner = owner(home)
    owner.testLoadHistory()
    precondition(owner.history.count == 4 && owner.history.last?.finalText == "旧的")
    precondition(owner.keptIDs == [withFile], "\(owner.keptIDs)")
    precondition((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["\(withFile.uuidString).pcm"])
  }

  /// 「再试一次」 against a local stand-in for the services: works, fails again, refuses a recording
  /// longer than the engine of now takes, stops with Esc, and goes on in the list when a new
  /// dictation starts. Deleting, clearing and the end of the list take the recording along.
  @MainActor private static func retries() async throws {
    let usage = UsageStats.shared.months
    defer { UsageStats.shared.testRestore(usage) }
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
    let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    let keychain = KeychainStore.testRead
    KeychainStore.testRead = { _ in .value("w19-key") }
    defer { KeychainStore.testRead = keychain }
    // From ABC, where a failed insert points to 「重新填入」. A card with a kept recording never does.
    let prep = IMKPrepareResult.fixture(ok: true, previous: "com.apple.keylayout.ABC")
    func noRetryHint(_ hint: String?) -> Bool { hint?.contains(L("重新填入", "Retry Insert")) != true }

    @MainActor func failed(_ home: URL, seconds: Double = 1, commits: ((String) -> Void)? = nil) async -> (DictationCoordinator, HUDViewModel, UUID) {
      let owner = owner(home, commits: commits)
      let vm = await owner.testFinishRecording(prep, asr: Transcript { throw URLError(.notConnectedToInternet) },
                                               activations: [], secure: false, retention: [true], speech: speech(seconds: seconds))
      guard let id = owner.history.first?.id, owner.keptIDs == [id] else { preconditionFailure("not kept") }
      return (owner, vm, id)
    }
    func batch(_ owner: DictationCoordinator, _ fixture: String, model: String = "fixture") {
      owner.updateSettings {
        $0.asrProvider = .openAICompatible
        $0.openAIASRPreset = .custom
        $0.openAIASRBaseURL = "http://127.0.0.1:\(port)/batch/\(fixture)"
        $0.openAIASRModel = model
      }
    }
    func attempts(_ fixture: String) -> Int {
      Int((try? String(contentsOf: gate.appendingPathComponent("\(fixture).count"), encoding: .utf8)) ?? "0") ?? 0
    }

    // From the list: fails again, then works with the engine of now; the entry becomes an ordinary
    // one, the recording goes, and its minutes count once, for that engine.
    do {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      var commits: [String] = []
      let (owner, _, id) = await failed(home) { commits.append($0) }
      batch(owner, "denied")
      owner.retryRecognition(id)
      precondition(owner.retrying[id] != nil && owner.isBusyForRestart)
      await owner.retryTasks[id]?.value
      precondition(attempts("denied") == 1 && owner.keptIDs == [id] && owner.retryNotes[id] != nil)
      precondition(owner.history.first?.failReason == DictationRecord.unrecognized)
      batch(owner, "list-ok")
      let engine = owner.settings.engineChoice.id
      let before = UsageStats.shared.month().speechMs[engine] ?? 0
      owner.retryRecognition(id)
      await owner.retryTasks[id]?.value
      guard let entry = owner.history.first else { preconditionFailure() }
      precondition(entry.id == id && entry.finalText == "2D" && entry.failReason == nil && !entry.delivered, "\(entry)")
      precondition(owner.keptIDs.isEmpty && commits.isEmpty && owner.retrying.isEmpty && !owner.isBusyForRestart)
      precondition(UsageStats.shared.month().speechMs[engine] == before + 1000)
      precondition(SettingsStore(base: home).loadHistory().first?.finalText == "2D")
      precondition(((try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("Momonga/Recordings").path)) ?? []).isEmpty)
    }

    // Another engine with a shorter limit: nothing is sent, and the note says what to do.
    do {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      let (owner, vm, id) = await failed(home, seconds: 200)
      batch(owner, "too-long", model: "qwen3-asr-flash")
      guard case .fallback(let card, _, _, _, true, false, false) = vm.state else { preconditionFailure() }
      vm.onFallbackAction?(.retry, card)
      precondition(owner.retryTasks.isEmpty && attempts("too-long") == 0 && owner.keptIDs == [id])
      guard case .fallback(let again, let message, _, let hint, true, false, false) = vm.state, vm.retriesRecognition == again,
            message.contains("3"), message == owner.retryNotes[id], noRetryHint(hint) else { preconditionFailure("\(vm.state)") }
    }

    // From the bubble: the text goes where it was meant to go, by the rules of 「重新填入」.
    do {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      var commits: [String] = []
      let (owner, vm, id) = await failed(home) { commits.append($0) }
      owner.testPrepareRetry = { prep }
      batch(owner, "bubble-ok")
      guard case .fallback(let card, _, _, _, true, false, false) = vm.state else { preconditionFailure() }
      vm.onFallbackAction?(.retry, card)
      precondition(vm.state == .polishing(label: DictationCoordinator.retryLabel(nil)))
      await owner.retryTasks[id]?.value
      await owner.testRetryTask?.value
      precondition(commits == ["2D"] && owner.history.first?.delivered == true && owner.keptIDs.isEmpty, "\(commits)")
    }

    // A streaming engine gets the recording no faster than it was spoken. Esc stops the try and
    // the recording stays; a new dictation leaves the try to finish in the list, typing nothing.
    func dashscope(_ owner: DictationCoordinator, bytes: Int) {
      owner.updateSettings {
        $0.asrProvider = .dashscopeRealtime
        $0.dashscopeASRModel = "paraformer-realtime-v2"
        $0.dashscopeASREndpoint = "ws://127.0.0.1:\(port)/dashscope/\(bytes)"
      }
    }
    do {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      let (owner, vm, id) = await failed(home, seconds: 2)
      dashscope(owner, bytes: 64_000)
      guard case .fallback(let card, _, _, _, true, false, false) = vm.state else { preconditionFailure() }
      vm.onFallbackAction?(.retry, card)
      try await Task.sleep(for: .milliseconds(500))
      guard let progress = owner.retrying[id]?.progress, progress > 0, progress < 0.6 else {
        preconditionFailure("\(String(describing: owner.retrying[id]))")
      }
      owner.testShortcut([.escape])
      await owner.retryTasks[id]?.value
      precondition(owner.keptIDs == [id] && owner.history.first?.failReason == DictationRecord.unrecognized && !vm.isPresented)

      var commits: [String] = []
      let (next, nextVM, nextID) = await failed(home.appendingPathComponent("next"), seconds: 2) { commits.append($0) }
      dashscope(next, bytes: 64_000)
      next.testStartCapture = { nil }
      guard case .fallback(let nextCard, _, _, _, true, false, false) = nextVM.state else { preconditionFailure() }
      let started = ContinuousClock.now
      nextVM.onFallbackAction?(.retry, nextCard)
      try await Task.sleep(for: .milliseconds(300))
      next.testShortcut([.press(next.settings.hotKey, ProcessInfo.processInfo.systemUptime)])
      precondition(next.isRecording && next.bubbleRetry == nil)
      await next.retryTasks[nextID]?.value
      precondition(ContinuousClock.now - started >= .milliseconds(1800), "sent faster than spoken \(ContinuousClock.now - started) \(String(describing: next.retryNotes[nextID])) \(next.history)")
      precondition(next.history.first(where: { $0.id == nextID })?.finalText == "2D" && commits.isEmpty && next.keptIDs.isEmpty)
      guard case .recording = nextVM.state else { preconditionFailure("\(nextVM.state)") }
      next.cancelActiveSession()
    }

    // Deleting the entry, clearing the list and the end of the list take the recording along.
    do {
      let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: home) }
      let (owner, _, id) = await failed(home)
      let folder = home.appendingPathComponent("Momonga/Recordings")
      owner.deleteRecord(owner.history[0])
      precondition(owner.keptIDs.isEmpty && ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)
      _ = id
      _ = await owner.testFinishRecording(prep, asr: Transcript { throw URLError(.timedOut) }, activations: [], secure: false,
                                           retention: [true], speech: speech())
      precondition(owner.keptIDs.count == 1)
      owner.clearHistory()
      precondition(owner.keptIDs.isEmpty && !FileManager.default.fileExists(atPath: folder.path))
      owner.settings.maxHistoryCount = 1
      _ = await owner.testFinishRecording(prep, asr: Transcript { throw URLError(.timedOut) }, activations: [], secure: false,
                                           retention: [true], speech: speech())
      let first = owner.history[0].id
      _ = await owner.testFinishRecording(prep, asr: Transcript { "下一条" }, activations: [], secure: false, retention: [true])
      precondition(!owner.keptIDs.contains(first) && owner.history.count == 1)
      precondition(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty)
      // Turning saving off moves a kept recording off the disk; 「再试一次」 still works until quit.
      owner.settings.maxHistoryCount = 100
      _ = await owner.testFinishRecording(prep, asr: Transcript { throw URLError(.timedOut) }, activations: [], secure: false,
                                           retention: [true], speech: speech())
      let kept = owner.history[0].id
      owner.deleteSavedHistory()
      precondition(owner.keptIDs.contains(kept) && !FileManager.default.fileExists(atPath: folder.path))
    }
  }
}
