import Foundation

@main
struct LocalASRTests {
  static func rejected(_ operation: () throws -> Void) {
    do {
      try operation()
      fatalError("Expected operation to be rejected")
    } catch {}
  }

  static func main() async throws {
    if CommandLine.arguments.last == "--upgrade" {
      try await QwenLocalModelManager.checkUpgrade(root: URL(fileURLWithPath: CommandLine.arguments[1]))
      return
    }
    if #available(macOS 26, *) { try await SpeechProbe.checkStartup() }
    let fm = FileManager.default
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let python = CommandLine.arguments[2]
    let script = root.appendingPathComponent("fixture.py")
    precondition(LocalASRModel.catalog.count == 4)
    for option in QwenModelOption.catalog {
      guard let model = LocalASRModel.catalog[option.id], model.valid else { fatalError("Invalid model catalog") }
    }
    let final = root.appendingPathComponent("model")
    let stage = root.appendingPathComponent("stage")
    try LocalASRRuntime.privateDirectory(final)
    try LocalASRRuntime.privateDirectory(stage)
    let name = "model.safetensors"
    let weight = stage.appendingPathComponent(name)
    try Data("old".utf8).write(to: final.appendingPathComponent(name))
    try Data("new".utf8).write(to: weight)
    let digest = String(try UpdateArchive.sha256(weight).dropFirst(7))
    let revision = String(repeating: "a", count: 40)
    let pinned = LocalASRModel(revision: revision, files: [.init(path: name, size: 3, sha256: digest)])
    let traversal = LocalASRModel(revision: revision, files: [.init(path: "../" + name, size: 3, sha256: digest)])
    precondition(!traversal.valid)
    rejected { try pinned.checkFiles(final, hashing: true) }
    try await pinned.verifyAndMark(stage)
    precondition(pinned.state(in: stage, runtimeReady: true) == .ready)
    try LocalASRRuntime.publish(stage, to: final)
    precondition(pinned.state(in: final, runtimeReady: true) == .ready)
    let old = try String(contentsOf: weight, encoding: .utf8)
    precondition(old == "old")
    rejected { try LocalASRRuntime.publish(root.appendingPathComponent("missing"), to: final) }
    try pinned.checkFiles(final, hashing: true)
    let w = final.appendingPathComponent(name)
    try Data("bad".utf8).write(to: w)
    rejected { try pinned.checkFiles(final, hashing: true) }
    rejected { try LocalASRRuntime.verifyUV(w) }
    try fm.removeItem(at: w)
    try fm.createSymbolicLink(at: w, withDestinationURL: weight)
    rejected { try pinned.checkFiles(final, hashing: false) }
    print("Local ASR catalog, model hash, unsafe path, symlink and atomic swap passed")

    let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    precondition(support.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"))
    try await QwenLocalModelManager.checkSubprocessCancellation(root: root)
    try await QwenLocalModelManager.checkDownloads(root: root, python: python)
    try await QwenMLXWorkerManager.checkReplacements(root: root, python: python, script: script, model: pinned)
    try await QwenMLXWorkerManager.checkIdleTime(root: root, python: python, script: script, model: pinned)
    try QwenMLXWorkerManager.checkShutdown(python: python, script: script)
    let large = root.appendingPathComponent("hash-test")
    try Data(repeating: 0, count: 3 << 20).write(to: large)
    for cancelChunk in 1...3 {
      var count = 0
      do {
        _ = try UpdateArchive.sha256(large) { count += 1; return count == cancelChunk }
        preconditionFailure("File checksum ignored cancellation")
      } catch is CancellationError { precondition(count == cancelChunk) }
    }

    let scratch = root.appendingPathComponent("tmp/scratch")
    let wave = try LocalASRAudio.write(Data("audio".utf8), in: scratch)
    let attrs = try fm.attributesOfItem(atPath: wave.path)
    let dirAttrs = try fm.attributesOfItem(atPath: scratch.path)
    precondition(attrs[.posixPermissions] as? Int == 0o600 && dirAttrs[.posixPermissions] as? Int == 0o700)
    let keep = scratch.appendingPathComponent("keep.wav")
    try Data().write(to: keep)
    LocalASRAudio.cleanAbandonedFiles(in: scratch)
    precondition(!fm.fileExists(atPath: wave.path) && fm.fileExists(atPath: keep.path))
    print("Local ASR scratch permissions and stale cleanup passed")

    func worker(_ scenario: String, request: LocalASRRequest = LocalASRRequest(), timeout: TimeInterval = 3.0) throws -> LocalASRWorker {
      try LocalASRWorker(python: python, script: script, path: scenario, family: .qwen3ASR, request: request, timeout: timeout)
    }
    let start = ProcessInfo.processInfo.systemUptime
    // The wait for a recording's text grows with it: two minutes were too few for ten of speech.
    precondition(LocalASRWorker.patience(audioBytes: 0) == 120)
    precondition(LocalASRWorker.patience(audioBytes: 10 * 60 * 32_000) == 120 + 600)
    rejected { _ = try worker("no-handshake", timeout: 0.6) }
    rejected { _ = try worker("invalid-handshake") }
    let stuck = try worker("no-response")
    rejected { _ = try stuck.transcribe(wave, context: "", request: LocalASRRequest(), timeout: 0.2) }
    stuck.stop()
    let blockedWriter = try worker("no-read")
    rejected {
      _ = try blockedWriter.transcribe(wave, context: String(repeating: "x", count: 512 * 1024),
                                       request: LocalASRRequest(), timeout: 0.2)
    }
    blockedWriter.stop()
    let waiting = try worker("no-response")
    let cancelled = LocalASRRequest()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { cancelled.cancel() }
    do {
      _ = try waiting.transcribe(wave, context: "", request: cancelled)
      fatalError("Cancelled invocation returned a transcript")
    } catch is CancellationError {}
    waiting.stop()
    let normal = try worker("normal")
    for _ in 0..<2 {
      let result = try normal.transcribe(wave, context: "test", request: LocalASRRequest())
      precondition(result == "ready")
    }
    normal.stop()
    // The request names the audio and the personal words, never a language: Whisper detects it.
    let keys = try LocalASRWorker(python: python, script: script, path: "keys", family: .mlxWhisper,
                                  request: LocalASRRequest(), timeout: 3)
    let sent = try keys.transcribe(wave, context: "test", request: LocalASRRequest())
    precondition(sent == "audio context", sent)
    keys.stop()
    let syncStop = try worker("no-response")
    syncStop.stopSynchronously(timeout: 0.2)
    precondition(!syncStop.running)
    let workers = [stuck, blockedWriter, waiting, normal, keys]
    let stopDeadline = ProcessInfo.processInfo.systemUptime + 3.0
    while workers.contains(where: \.running) && ProcessInfo.processInfo.systemUptime < stopDeadline {
      try await Task.sleep(for: .milliseconds(25))
    }
    precondition(workers.allSatisfy { !$0.running })
    precondition(ProcessInfo.processInfo.systemUptime - start < 15)
    print("Local ASR worker timeouts, cancellation, synchronous stop, restart and reuse passed")
  }
}
