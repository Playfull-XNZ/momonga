import Foundation

/// The developer edition's recordings: what each dictation leaves, and that the public edition,
/// secure input, a refused notice and a broken disk leave nothing or change nothing else.
enum DeveloperArchiveTests {
  private final class Speech: ASRSession {
    let final: () throws -> String
    init(_ final: @escaping () throws -> String) { self.final = final }
    var onPartialText: ((String) -> Void)?
    func start() async throws {}
    func sendAudioChunk(_ data: Data) {}
    func finish(finalChunk: Data) async throws -> ASRResult { ASRResult(text: try final()) }
    func cancel() {}
  }

  static let fakeKey = "sk-momonga-fake-key-7f3a9c"
  static let pcm = Data((0..<6400).map { UInt8(truncatingIfNeeded: $0 &* 7) })

  @MainActor static func run(home: URL) async throws {
    let saved = DeveloperArchive.shared
    defer { DeveloperArchive.shared = saved }
    try await publicEditionWritesNothing(home)
    try await noticeGatesSaving(home)
    try await deliveredDictation(home)
    try await failedAndCancelled(home)
    try await secureInputDeletes(home)
    try crashLeavesPlayableAudio(home)
    try await fakeKeyNeverWritten(home)
    try await deleting(home)
    try await cursorContextNeverReturns(home)
    try await brokenDiskChangesNothing(home)
    try logStaysQuietWhenOff(home)
    try uninstallLeavesNoFolder(home)
    try nonFiniteNumbers(home)
    try await exporting(home)
    print("Developer edition: public edition silent, notice, every outcome, secure input, crash, keys, deletion, disk failures and export passed")
  }

  private static func fresh(_ home: URL, _ name: String, edition: Edition = .developer,
                            switches: DeveloperArchive.Switches? = .init(dictations: true, typing: true)) -> DeveloperArchive {
    let dir = home.appendingPathComponent("developer-\(name)", isDirectory: true)
    try? FileManager.default.removeItem(at: dir)
    let archive = DeveloperArchive(edition: edition, root: dir.appendingPathComponent("Developer"),
                                   defaults: TestDefaults.make().defaults)
    archive.launch()
    if let switches { archive.set(switches) }
    archive.queue.sync {}
    DeveloperArchive.shared = archive
    return archive
  }

  @MainActor private static func dictate(_ home: URL, text: @escaping () throws -> String = { "开发者版测试" },
                                         secure: Bool = false, polish: PolishMode = .raw, context: String? = nil,
                                         engine: ASRProviderKind = .appleSpeech, peak: Float = 0.3, ms: Int = 200,
                                         partial: String = "",
                                         configure: (DictationCoordinator) -> Void = { _ in }) async -> DictationCoordinator {
    let store = home.appendingPathComponent("store-\(UUID().uuidString)")
    let manager = RimeConfigManager(home: store, request: { preconditionFailure() })
    let owner = DictationCoordinator(testRimeConfig: manager, testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }),
                                     testStore: SettingsStore(base: store))
    owner.settings.dictationEnabled = true
    configure(owner)
    owner.testAudioResult = AudioStopResult(remainingPCM: pcm, totalPCMBytes: pcm.count, audioDurationMs: ms, peakRMS: peak,
                                            containsSignal: true, activeVoiceFrames: 8, pauseCount: 0, pauseDurationMs: 0)
    _ = await owner.testFinishRecording(.fixture(ok: true, previous: nil, context: context), asr: Speech(text), activations: [],
                                         secure: secure, partial: partial, initialPolish: polish, engine: engine)
    DeveloperArchive.shared.queue.sync {}
    return owner
  }

  private static func files(under url: URL) -> [URL] {
    let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
    return (walk?.allObjects as? [URL] ?? []).filter { !$0.hasDirectoryPath }
  }

  private static func records(_ archive: DeveloperArchive) -> [[String: Any]] {
    files(under: archive.dictations).filter { $0.lastPathComponent == "dictation.json" }.compactMap {
      (try? Data(contentsOf: $0)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
  }

  private static func mode(_ url: URL) -> Int {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1
  }

  /// V2-W21-1: the public edition creates no file, folder or default through a whole dictation.
  @MainActor private static func publicEditionWritesNothing(_ home: URL) async throws {
    let (defaults, suite) = TestDefaults.make()
    let dir = home.appendingPathComponent("developer-public")
    let archive = DeveloperArchive(edition: .standard, root: dir.appendingPathComponent("Developer"), defaults: defaults)
    DeveloperArchive.shared = archive
    archive.launch()
    archive.set(.init(dictations: true, typing: true))
    precondition(!archive.needsNotice && !archive.isOn)
    let owner = await dictate(home)
    archive.log("test", "never")
    archive.amend(id: owner.history[0].id, action: "copied")
    archive.queue.sync {}
    precondition(owner.history.first?.delivered == true)
    precondition(!FileManager.default.fileExists(atPath: dir.path), "The public edition wrote developer files")
    precondition(defaults.persistentDomain(forName: suite)?.isEmpty ?? true, "The public edition wrote a default")

    // A file a developer build left for the input method is deleted, and nothing else is made.
    let leftover = archive.recordingFile
    try FileManager.default.createDirectory(at: leftover.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("{\"typing\":true,\"logs\":true}".utf8).write(to: leftover)
    archive.launch()
    precondition(!FileManager.default.fileExists(atPath: leftover.path))
    let left = try FileManager.default.contentsOfDirectory(atPath: archive.root.path)
    precondition(left.isEmpty)
  }

  /// V2-W21-2: nothing is kept before the notice is answered, or after 先不保存.
  @MainActor private static func noticeGatesSaving(_ home: URL) async throws {
    let archive = fresh(home, "notice", switches: nil)
    precondition(archive.needsNotice && !archive.isOn)
    _ = await dictate(home)
    archive.log("test", "before the notice")
    archive.queue.sync {}
    precondition(!FileManager.default.fileExists(atPath: archive.root.path))

    archive.set(.init())
    archive.queue.sync {}
    precondition(!archive.needsNotice && !archive.isOn)
    _ = await dictate(home)
    precondition(files(under: archive.root).isEmpty)

    archive.set(.init(dictations: true, typing: true))
    archive.queue.sync {}
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: archive.recordingFile)) as? [String: Bool]
    precondition(json == ["typing": true, "logs": true] && mode(archive.recordingFile) == 0o600)
    precondition(mode(archive.root) == 0o700)
    precondition(FileManager.default.fileExists(atPath: archive.root.appendingPathComponent(".metadata_never_index").path))
    let readme = try String(contentsOf: archive.root.appendingPathComponent("README.txt"), encoding: .utf8)
    precondition(readme.contains("不会上传"))

    // Typing alone still logs; dictations stay off. Nothing at all deletes the file.
    archive.set(.init(dictations: false, typing: true))
    archive.queue.sync {}
    precondition(archive.isOn && !archive.savesDictations)
    _ = await dictate(home)
    precondition(records(archive).isEmpty)
    archive.set(.init())
    archive.queue.sync {}
    precondition(!FileManager.default.fileExists(atPath: archive.recordingFile.path))

    // The answer stays across launches.
    let again = DeveloperArchive(edition: .developer, root: archive.root, defaults: TestDefaults.make().defaults)
    precondition(again.needsNotice)
  }

  /// V2-W21-3: a delivered dictation leaves its audio, as the recognizer got it, and dictation.json.
  @MainActor private static func deliveredDictation(_ home: URL) async throws {
    let archive = fresh(home, "delivered")
    let owner = await dictate(home)
    let found = records(archive)
    precondition(found.count == 1, "Expected one dictation, found \(found.count)")
    let json = found[0]
    precondition(json["format"] as? Int == 1 && json["id"] as? String == owner.history[0].id.uuidString)
    precondition(json["start"] != nil && json["end"] != nil && json["app_version"] != nil && json["mac_model"] != nil)
    let outcome = json["outcome"] as? [String: Any]
    precondition(outcome?["result"] as? String == "delivered" && outcome?["final_text"] as? String == "开发者版测试"
      && outcome?["inserted"] as? Bool == true)
    precondition((json["recognition"] as? [String: Any])?["raw_text"] as? String == "开发者版测试")
    precondition((json["engine"] as? [String: Any])?["provider"] as? String == ASRProviderKind.appleSpeech.rawValue)
    precondition((json["settings"] as? [String: Any])?["triggerMode"] != nil)
    let events = (json["timeline"] as? [[String: Any]] ?? []).compactMap { $0["event"] as? String }
    for step in ["pressed", "first_audio", "stopped", "final", "polish_start", "polish_end", "insert_start", "insert_end"] {
      precondition(events.contains(step), "The timeline lacks \(step): \(events)")
    }
    let folder = archive.folders(for: [owner.history[0].id])
    precondition(folder.count == 1 && mode(folder[0]) == 0o700)
    let wav = try Data(contentsOf: folder[0].appendingPathComponent("audio.wav"))
    precondition(wav.count == 44 + pcm.count && wav.suffix(pcm.count) == pcm)
    precondition(wav.prefix(4) == Data("RIFF".utf8) && wav[24..<28] == Data([0x80, 0x3E, 0, 0]) && wav[22] == 1)
    precondition(wav[40..<44].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == UInt32(pcm.count))
    precondition(mode(folder[0].appendingPathComponent("audio.wav")) == 0o600
      && mode(folder[0].appendingPathComponent("dictation.json")) == 0o600)
    // Later actions are added to it.
    archive.amend(id: owner.history[0].id, action: "copied")
    archive.queue.sync {}
    precondition((records(archive)[0]["afterwards"] as? [[String: Any]])?.first?["action"] as? String == "copied")
    // And the log has its steps.
    let log = files(under: archive.logs).compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
    precondition(log.contains("[dictation] start") && log.contains("[dictation] end"))
  }

  /// V2-W21-4: a failed and a cancelled dictation are kept and marked.
  @MainActor private static func failedAndCancelled(_ home: URL) async throws {
    let archive = fresh(home, "failed")
    _ = await dictate(home, text: { throw NSError(domain: "TestASR", code: 42, userInfo: [NSLocalizedDescriptionKey: "引擎坏了"]) })
    var json = records(archive)
    precondition(json.count == 1 && (json[0]["outcome"] as? [String: Any])?["result"] as? String == "failed")
    let error = json[0]["error"] as? [String: Any]
    precondition(error?["domain"] as? String == "TestASR" && error?["code"] as? Int == 42)
    precondition(FileManager.default.fileExists(atPath: archive.folders(for: [UUID(uuidString: json[0]["id"] as! String)!])[0]
      .appendingPathComponent("audio.wav").path))

    let cancelled = fresh(home, "cancelled")
    let store = home.appendingPathComponent("store-\(UUID().uuidString)")
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: store, request: { preconditionFailure() }),
                                     testBridge: IMKBridgeClient(testExchange: { _ in IMKReply() }),
                                     testStore: SettingsStore(base: store))
    owner.settings.soundFeedbackEnabled = false
    _ = owner.testBeginPreview(nil, inline: false)
    cancelled.current?.appendPCM(pcm)
    owner.testShortcut([.escape])
    cancelled.queue.sync {}
    json = records(cancelled)
    precondition(json.count == 1 && (json[0]["outcome"] as? [String: Any])?["result"] as? String == "cancelled")
    precondition((json[0]["trigger"] as? [String: Any])?["stop_reason"] as? String == "esc")

    // A press that recorded nothing leaves only a log line.
    _ = owner.testBeginPreview(nil, inline: false)
    owner.testShortcut([.escape])
    cancelled.queue.sync {}
    precondition(records(cancelled).count == 1)
  }

  /// V2-W21-5: secure input deletes the dictation's folder; the log says only why it stopped.
  @MainActor private static func secureInputDeletes(_ home: URL) async throws {
    let archive = fresh(home, "secure")
    _ = await dictate(home, text: { "密码不能留下" }, secure: true)
    precondition(files(under: archive.dictations).isEmpty, "Secure input left a recording")
    let log = files(under: archive.logs).compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
    precondition(log.contains("secure input stopped a dictation") && !log.contains("密码不能留下"))
  }

  /// V2-W21-6: stopping in the middle still leaves a playable file and dictation.json.
  private static func crashLeavesPlayableAudio(_ home: URL) throws {
    let archive = fresh(home, "crash")
    let record = archive.begin(id: UUID(), pressUptime: ProcessInfo.processInfo.systemUptime, started: Date())!
    record.appendPCM(pcm)
    record.appendPCM(pcm)
    record.save()
    archive.queue.sync {}
    let wav = try Data(contentsOf: record.folder.appendingPathComponent("audio.wav"))
    precondition(wav.count == 44 + 2 * pcm.count)
    precondition(wav[4..<8].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == UInt32(36 + 2 * pcm.count))
    precondition(wav[40..<44].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == UInt32(2 * pcm.count))
    let json = records(archive)
    precondition(json.count == 1 && json[0]["end"] == nil)
    record.discard()
  }

  /// V2-W21-7: a key never reaches any file, even with a request that carries it.
  @MainActor private static func fakeKeyNeverWritten(_ home: URL) async throws {
    let archive = fresh(home, "keys")
    let savedRead = KeychainStore.testRead
    KeychainStore.testRead = { _ in .value(fakeKey) }
    defer { KeychainStore.testRead = savedRead }
    // A server on this Mac that refuses the key and repeats it, as some relay services do.
    let server = EchoServer()
    defer { server.close() }
    let owner = await dictate(home, polish: .light) {
      $0.settings.llmProvider = .openai
      $0.settings.openAIAuthMode = .apiKey
      $0.settings.llmBaseURL = "http://127.0.0.1:\(server.port)/v1"
    }
    precondition(owner.history.first?.polishError?.contains(fakeKey) == true, "The server did not echo the key")
    let written = files(under: archive.root).compactMap { try? Data(contentsOf: $0) }
    precondition(!written.isEmpty)
    let log = files(under: archive.logs).compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
    precondition(log.contains("[network] POST 127.0.0.1/v1/chat/completions → 401"), "The request was not logged")
    precondition(log.contains("Invalid token: •••"), "The echoed key was not replaced")
    for data in written {
      precondition(data.range(of: Data(fakeKey.utf8)) == nil, "A key reached a developer file")
      precondition(data.range(of: Data("Bearer".utf8)) == nil, "An Authorization header reached a developer file")
    }
    // Doubao also names its model and the connection in headers. They stay readable.
    var doubao = URLRequest(url: URL(string: "wss://example.com/asr")!)
    doubao.setValue(fakeKey + "-doubao", forHTTPHeaderField: "X-Api-Key")
    doubao.setValue("volc.seedasr.sauc.duration", forHTTPHeaderField: "X-Api-Resource-Id")
    doubao.setValue("7b0f6a52-connect", forHTTPHeaderField: "X-Api-Connect-Id")
    archive.noteSecrets(of: doubao)
    precondition(archive.redact("volc.seedasr.sauc.duration 7b0f6a52-connect \(fakeKey)-doubao")
                 == "volc.seedasr.sauc.duration 7b0f6a52-connect •••")
  }

  /// The zip holds the chosen days, 小飞鼠's own crash reports, the typing figures and this Mac's
  /// facts. A cancelled export leaves no file.
  @MainActor private static func exporting(_ home: URL) async throws {
    let archive = fresh(home, "export")
    _ = await dictate(home)
    try FileManager.default.createDirectory(at: archive.typing, withIntermediateDirectories: true)
    let line = #"{"k":"commit","input":"nihao","text":"你好","how":"space","ms":400,"slowest":3,"picks":[{"input":"nihao","text":"你好","rank":0,"seen":["你好"]}]}"#
    for daysAgo in [0, 5, 30] {
      let day = DeveloperArchive.day.string(from: Date().addingTimeInterval(-Double(daysAgo) * 86_400))
      try Data((line + "\n").utf8).write(to: archive.typing.appendingPathComponent(day + ".jsonl"))
    }
    let folder = home.appendingPathComponent("developer-export/out", isDirectory: true)
    let crashes = folder.appendingPathComponent("crashes", isDirectory: true)
    try FileManager.default.createDirectory(at: crashes, withIntermediateDirectories: true)
    for name in ["MomongaIME-2026-12-22-070000.ips", "Safari-2026-12-22-070000.ips"] {
      try Data("crash".utf8).write(to: crashes.appendingPathComponent(name))
    }
    func export(_ range: DeveloperExport.Range, cancelled: Bool = false) async -> (URL, Result<Void, Error>) {
      let job = DeveloperExport(archive: archive, range: range, environment: ["edition": "developer"])
      job.crashReports = crashes
      job.rimeLogs = folder.appendingPathComponent("none")
      if cancelled { job.cancel() }
      let zip = folder.appendingPathComponent("\(range.rawValue)-\(cancelled).zip")
      return (zip, await withCheckedContinuation { done in
        job.run(to: zip, progress: { _ in }) { done.resume(returning: $0) }
      })
    }
    for (range, days) in [(DeveloperExport.Range.day, 1), (.week, 2), (.all, 3)] {
      let (zip, result) = await export(range)
      try result.get()
      let out = folder.appendingPathComponent(range.rawValue, isDirectory: true)
      let unzip = Process()
      unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
      unzip.arguments = ["-x", "-k", zip.path, out.path]
      try unzip.run()
      unzip.waitUntilExit()
      let names = files(under: out).map { $0.path.components(separatedBy: "/Momonga-Developer/").last! }
      precondition(names.filter { $0.hasPrefix("Typing/") }.count == days, "\(range): \(names)")
      precondition(names.filter { $0.hasPrefix("CrashReports/") } == ["CrashReports/MomongaIME-2026-12-22-070000.ips"])
      for suffix in ["environment.json", "/audio.wav", "/dictation.json", ".log"] {
        precondition(names.contains { $0.hasSuffix(suffix) }, "\(range): no \(suffix)")
      }
      let figures = out.appendingPathComponent("Momonga-Developer/typing-stats.json")
      let stats = try JSONDecoder().decode(TypingStats.self, from: Data(contentsOf: figures))
      precondition(stats.commits == days && stats.first == days && stats.characters == 2 * days)
      precondition(DeveloperModel.typingText(stats).contains("100%"))
    }
    let (zip, result) = await export(.all, cancelled: true)
    precondition((try? result.get()) == nil && !FileManager.default.fileExists(atPath: zip.path))
    precondition(DeveloperModel.typingText(TypingStats()) == L("还没有记录", "Nothing yet"))
  }

  /// V2-W21-8: deleting an entry deletes what was kept of it; clearing the history deletes all.
  @MainActor private static func deleting(_ home: URL) async throws {
    let archive = fresh(home, "delete")
    let owner = await dictate(home)
    let first = owner.history[0]
    let second = await dictate(home)
    precondition(records(archive).count == 2)
    owner.deleteRecord(first)
    archive.queue.sync {}
    precondition(records(archive).count == 1 && archive.folders(for: [first.id]).isEmpty)
    second.clearHistory()
    archive.queue.sync {}
    precondition(records(archive).isEmpty)

    _ = await dictate(home)
    archive.log("test", "kept")
    let done = DispatchSemaphore(value: 0)
    archive.deleteAll { done.signal() }
    archive.queue.sync {}
    precondition(records(archive).isEmpty && files(under: archive.logs).isEmpty)
    precondition(archive.summary().dictations == 0)
  }

  /// V2.1-PAL-22: VM, 2.0.27: an empty Developer/Logs came back after the uninstall 3/3. The app's
  /// log is the only writer that recreates the folder; the uninstall stops it first.
  private static func uninstallLeavesNoFolder(_ home: URL) throws {
    let archive = fresh(home, "uninstall")
    archive.log("test", "before")
    archive.stopForUninstall()
    try FileManager.default.removeItem(at: archive.root)
    archive.log("test", "after")
    archive.queue.sync {}
    precondition(!FileManager.default.fileExists(atPath: archive.root.path), "The log recreated the removed folder")
    precondition(archive.edition == .developer)
  }

  /// V2-W21-9: a read-only folder doesn't disturb dictation, and is reported once.
  @MainActor private static func brokenDiskChangesNothing(_ home: URL) async throws {
    let parent = home.appendingPathComponent("developer-readonly", isDirectory: true)
    try? FileManager.default.removeItem(at: parent)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
    let archive = DeveloperArchive(edition: .developer, root: parent.appendingPathComponent("Developer"),
                                   defaults: TestDefaults.make().defaults)
    var reports = 0
    archive.onFailure = { _ in reports += 1 }
    DeveloperArchive.shared = archive
    archive.launch()
    archive.set(.init(dictations: true, typing: false))
    archive.queue.sync {}
    for _ in 0..<2 {
      let owner = await dictate(home)
      precondition(owner.history.first?.delivered == true, "A broken disk disturbed dictation")
    }
    try? await Task.sleep(for: .milliseconds(50))
    precondition(archive.failureMessage != nil && reports == 1, "Expected one report, got \(reports)")
  }

  /// The logger builds no message while saving is off.
  private static func logStaysQuietWhenOff(_ home: URL) throws {
    let archive = fresh(home, "quiet", switches: .init())
    var built = false
    archive.log("test", { built = true; return "x" }())
    precondition(!built)
  }

  /// JSONSerialization raises on NaN and infinity; a bad level must not stop dictation.
  private static func nonFiniteNumbers(_ home: URL) throws {
    let data = DeveloperArchive.encode(["nan": Double.nan, "list": [Float.infinity, 1], "nested": ["x": -Double.infinity]])
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    precondition(json?["nan"] as? String == "nan" && (json?["list"] as? [Any])?.count == 2)
    let archive = fresh(home, "nan")
    let record = archive.begin(id: UUID(), pressUptime: ProcessInfo.processInfo.systemUptime, started: Date())!
    record.merge("audio", ["peak_rms": Double(Float.nan)])
    record.finish(outcome: "delivered")
    archive.queue.sync {}
    precondition((records(archive).first?["audio"] as? [String: Any])?["peak_rms"] as? String == "nan")
  }

  /// Answers every request with 401 and the request's own key in the body.
  final class EchoServer: @unchecked Sendable {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    private(set) var port: UInt16 = 0

    init() {
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let bound = withUnsafeMutablePointer(to: &address) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(fd, $0, length) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &length) == 0
        }
      }
      precondition(fd >= 0 && bound)
      port = UInt16(bigEndian: address.sin_port)
      let listener = fd
      Thread.detachNewThread {
        while true {
          let client = accept(listener, nil, nil)
          guard client >= 0 else { return }
          var request = Data()
          var buffer = [UInt8](repeating: 0, count: 65_536)
          while true {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            request.append(buffer, count: count)
            let text = String(decoding: request, as: UTF8.self)
            guard let end = text.range(of: "\r\n\r\n") else { continue }
            let length = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
              .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            if text[end.upperBound...].utf8.count >= length { break }
          }
          let text = String(decoding: request, as: UTF8.self)
          let key = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("authorization:") }
            .map { $0.replacingOccurrences(of: "Authorization: Bearer ", with: "", options: .caseInsensitive) } ?? ""
          let body = "{\"error\":{\"message\":\"Invalid token: \(key)\"}}"
          let reply = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
          _ = reply.withCString { write(client, $0, strlen($0)) }
          Darwin.close(client)
        }
      }
    }

    func close() { Darwin.close(fd) }
  }

  /// V2-D4-2: a cloud engine that repeats the text before the cursor when nobody spoke, or more
  /// than the recording could hold, never puts it into the field, the history or the developer log,
  /// which keeps only its length. A sentence really said again goes through.
  @MainActor private static func cursorContextNeverReturns(_ home: URL) async throws {
    let context = "下周和青隼科技的林砚开会，"
    let archive = fresh(home, "context")
    func dictate(_ heard: String, consent: Bool = true, peak: Float = 0.3, ms: Int = 200,
                 partial: String = "", reply: String? = nil) async -> DictationCoordinator {
      let text = { () -> String in
        if let reply { DeveloperArchive.shared.current?.reply(reply) }
        return heard
      }
      return await Self.dictate(home, text: text, context: context, engine: .doubao, peak: peak, ms: ms, partial: partial) {
        $0.settings.allowCursorContext = consent
      }
    }
    let echoed = await dictate(context + "地点在三楼。")
    precondition(echoed.history.first?.rawText == "地点在三楼。" && echoed.history.first?.finalText == "地点在三楼。")
    let silent = await dictate(context, peak: 0)
    precondition(silent.history.isEmpty)
    let name = await dictate("林砚说好")
    precondition(name.history.first?.finalText == "林砚说好")
    // V2-REV-1: live results go through the same check. A silent repeat leaves no draft to keep,
    // and once one was removed, the engine's raw messages are not kept either.
    let silentLive = await dictate(context, peak: 0, partial: context)
    precondition(silentLive.history.isEmpty, "A live repeat was kept as the draft")
    let liveOnly = await dictate("地点在三楼。", partial: context, reply: #"{"text":"\#(context)"}"#)
    precondition(liveOnly.history.first?.finalText == "地点在三楼。")
    precondition(CursorContext.trimmingEchoPartial("下周和青隼", context: context, spoke: false, seconds: 1).isEmpty,
                 "The start of a repeat shows")
    precondition(CursorContext.trimmingEchoPartial("林砚说好", context: context, spoke: false, seconds: 1) == "林砚说好")
    archive.queue.sync {}
    let written = files(under: archive.root).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    precondition(!written.isEmpty && !written.contains { $0.contains("青隼科技") }, "The developer log kept the text before the cursor")
    // Said again in a recording long enough for it: it stays.
    let again = await dictate(context, ms: 3000)
    precondition(again.history.first?.finalText == context)
    // Without consent the engine never got it, so nothing is taken out.
    let unshared = await dictate(context + "地点在三楼。", consent: false)
    precondition(unshared.history.first?.finalText == context + "地点在三楼。")
  }
}
