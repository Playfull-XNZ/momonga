import Foundation

// Words learned from typing and corrections have their own suites; this one needs none.
enum CorrectedWords { static var hints: [String] { [] } }
enum LearnedTerms { static var hints: [String] { [] } }

@main
struct LocalASRTests {
  static func rejected(_ operation: () throws -> Void) {
    do {
      try operation()
      fatalError("Expected operation to be rejected")
    } catch {}
  }

  /// A long recording is cut inside its pauses, loses nothing, and its text is joined in order.
  static func checkPieces() async throws {
    let second = SpeechPieces.second
    // Loud speech with half-second pauses at these times, and silence nowhere else.
    func recording(seconds: Int, pauses: [Double]) -> Data {
      var pcm = Data(count: seconds * second)
      pcm.withUnsafeMutableBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for i in samples.indices {
          let time = Double(i) / 16_000
          let quiet = pauses.contains { time >= $0 && time < $0 + 0.5 }
          samples[i] = Int16(quiet ? (i % 7) * 3 : (i * 7919) % 16_000 - 8_000).littleEndian
        }
      }
      return pcm
    }
    let short = recording(seconds: SpeechPieces.longest, pauses: [28])
    precondition(SpeechPieces.cut(short) == [short], "A recording under the limit was cut")
    precondition(SpeechPieces.cut(Data([1, 2])) == [Data([1, 2])])

    // The pause within reach of each half minute wins over the half minute itself.
    let pauses = [10.0, 26.0, 58.4, 85.0, 118.0]
    let long = recording(seconds: 150, pauses: pauses)
    let pieces = SpeechPieces.cut(long)
    precondition(pieces.reduce(Data(), +) == long, "Cutting lost or repeated audio")
    var end = 0.0
    for piece in pieces.dropLast() {
      end += Double(piece.count) / Double(second)
      precondition(pauses.contains { end > $0 && end < $0 + 0.5 }, "Cut at \(end) s, inside speech")
    }
    precondition(pieces.count == 5, "\(pieces.count) pieces")

    // Without a pause it is still cut, and no piece gets too long or only a few words.
    for seconds in [46, 70, 600] {
      let parts = SpeechPieces.cut(recording(seconds: seconds, pauses: []))
      precondition(parts.reduce(0) { $0 + $1.count } == seconds * second)
      precondition(parts.allSatisfy { $0.count >= 9 * second && $0.count <= SpeechPieces.longest * second && $0.count % 2 == 0 })
    }

    let texts = ["第一段说完了。", "Then we ship", "version two", "，就这样。", ""]
    var reported: [String] = [], heard = 0
    let text = try await SpeechPieces.recognize(long, report: { reported.append($0) }) { _ in
      heard += 1
      return texts[heard - 1]
    }
    precondition(text == "第一段说完了。Then we ship version two，就这样。", text)
    precondition(reported == ["第一段说完了。", "第一段说完了。Then we ship", "第一段说完了。Then we ship version two", text])

    // When a later piece fails, what came before it has already been reported.
    reported = []
    heard = 0
    do {
      _ = try await SpeechPieces.recognize(long, report: { reported.append($0) }) { _ in
        heard += 1
        if heard == 3 { throw LocalASRWorker.exited }
        return texts[heard - 1]
      }
      fatalError("A failed piece returned text")
    } catch { precondition(reported.last == "第一段说完了。Then we ship" && heard == 3) }
    print("Local ASR long recordings: cuts in pauses, nothing lost, joined in order and kept after a failure passed")
  }

  /// Up to three words from a piece where no tenth of a second reached `AudioLevel.voice` are
  /// dropped. Speech, and anything longer, stays.
  static func checkQuietPieces() {
    let second = SpeechPieces.second
    // A second of alternating ±quiet samples, with ±loud for `loudTenths` tenths of a second from 0.3 s on.
    func piece(quiet: Int16, loud: Int16 = 0, loudTenths: Int = 0, start: Int = 3 * second / 10) -> Data {
      var pcm = Data(count: second)
      pcm.withUnsafeMutableBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for i in samples.indices {
          let inLoud = i * 2 >= start && i * 2 < start + loudTenths * second / 10
          let level = inLoud ? loud : quiet
          samples[i] = (i % 2 == 0 ? level : -level).littleEndian
        }
      }
      return pcm
    }
    // A level is (RMS - 0.003) * 10, so `AudioLevel.voice`, 0.08, is an RMS of 0.011: about ±360.
    precondition(!SpeechPieces.heardVoice(piece(quiet: 0)) && !SpeechPieces.heardVoice(piece(quiet: 30)))
    precondition(!SpeechPieces.heardVoice(piece(quiet: 355)), "Below the voice level counted as voice")
    precondition(SpeechPieces.heardVoice(piece(quiet: 366)), "Above the voice level wasn't voice")
    precondition(SpeechPieces.heardVoice(piece(quiet: 30, loud: 4_000, loudTenths: 1)), "A loud tenth of a second wasn't voice")
    precondition(!SpeechPieces.heardVoice(Data(count: second / 10 - 2)) && !SpeechPieces.heardVoice(Data()))
    // A slice of a longer recording is read from its own start.
    let two = piece(quiet: 0) + piece(quiet: 30, loud: 4_000, loudTenths: 1)
    precondition(SpeechPieces.heardVoice(two[second...]) && !SpeechPieces.heardVoice(two[..<second]))

    for (text, words) in [("I.", 1), ("The.", 1), ("Oh.", 1), ("嗯。", 1), ("好的。", 2), ("Thank you.", 2),
                          ("OK 好的", 3), ("2026年", 2), ("I'm sorry, but I don't", 7), ("", 0), ("，。", 0),
                          ("Nuvolink 接到小飞鼠", 6)] {
      precondition(SpeechPieces.words(in: text) == words, "\(text): \(SpeechPieces.words(in: text))")
    }
    let silent = piece(quiet: 0), hiss = piece(quiet: 30), spoken = piece(quiet: 30, loud: 4_000, loudTenths: 3)
    for text in ["I.", "The.", "Oh.", "porque.", "Momonga.", "And.", "嗯。", "好的。", "Thank you."] {
      precondition(!SpeechPieces.keeps(text, heardIn: silent) && !SpeechPieces.keeps(text, heardIn: hiss), text)
      precondition(SpeechPieces.keeps(text, heardIn: spoken), "Speech lost: \(text)")
    }
    // Four words or more stay even from a quiet piece: speech too soft for the meter is kept.
    for text in ["下午开会。", "I'm sorry, but I don't", "Please send the report"] {
      precondition(SpeechPieces.keeps(text, heardIn: silent), text)
    }
    print("Local ASR quiet pieces: up to three words dropped only where nobody reached the voice level passed")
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
    try await QwenLocalModelManager.checkUVMirrors(root: root)
    try await QwenLocalModelManager.checkDownloads(root: root, python: python)
    try await QwenMLXWorkerManager.checkReplacements(root: root, python: python, script: script, model: pinned)
    try await QwenMLXWorkerManager.checkIdleTime(root: root, python: python, script: script, model: pinned)
    try QwenMLXWorkerManager.checkShutdown(python: python, script: script)
    QwenVocabulary.check()
    try await QwenMLXWorkerManager.checkVocabularyEcho(root: root, python: python, script: script, model: pinned)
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
    try await checkPieces()
    checkQuietPieces()
  }
}
