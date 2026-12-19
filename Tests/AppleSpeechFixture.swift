import AVFoundation
import Foundation

// Park one framework call at a time, ignoring cancellation just like a hung XPC
// service. The production startup must finish before the probe releases the call.
enum SpeechProbe {
  static let lock = NSLock()
  static var blockAt = ""
  static var waiting: CheckedContinuation<Void, Never>?
  static var cancellations = 0
  static var calls: [String] = []
  static var received = Data()

  static func enter(_ name: String) async {
    await withCheckedContinuation { reply in
      lock.withLock {
        calls.append(name)
        if name == blockAt { waiting = reply } else { reply.resume() }
      }
    }
  }

  static func checkStartup() async throws {
    let stages = ["locale", "installed", "assets", "formats", "best", "context", "prepare", "start"]
    for (index, stage) in stages.enumerated() {
      for explicitCancel in [false, true] {
        lock.withLock { blockAt = stage; calls = []; cancellations = 0 }
        var s = AppSettings()
        s.personalTerms = ["Test"]
        var client: AppleLocalASRSession? = AppleLocalASRSession(settings: s)
        let gone = { [weak client] in client == nil }
        if explicitCancel {
          let startup = Task { [client] in try await client!.start(timeout: 5) }
          for _ in 0..<500 where lock.withLock({ waiting == nil }) { try await Task.sleep(for: .milliseconds(2)) }
          precondition(lock.withLock { waiting != nil })
          startup.cancel()
          do { try await startup.value; preconditionFailure("Cancelled startup succeeded") }
          catch is CancellationError {}
        } else {
          do {
            try await client!.start(timeout: 0.15)
            preconditionFailure("Startup succeeded while parked at \(stage)")
          } catch let e as URLError { precondition(e.code == .timedOut) }
        }
        do { _ = try await client!.finish(finalChunk: Data()); preconditionFailure("Session survived cancellation") }
        catch is CancellationError {}
        if index >= 5 {
          for _ in 0..<100 where lock.withLock({ cancellations == 0 }) { try await Task.sleep(for: .milliseconds(2)) }
          precondition(lock.withLock { cancellations > 0 })
        }
        lock.withLock {
          precondition(calls == Array(stages.prefix(index + 1)) && waiting != nil, "Missing checkpoint \(stage): \(calls)")
          waiting!.resume()
          waiting = nil
        }
        client = nil
        for _ in 0..<100 where !gone() { try await Task.sleep(for: .milliseconds(2)) }
        precondition(gone() && lock.withLock { calls == Array(stages.prefix(index + 1)) })
        // A replacement must only receive its own queued, live and final audio, in order.
        lock.withLock { blockAt = ""; received = Data() }
        let fresh = AppleLocalASRSession(settings: s)
        let tail = Data(repeating: 5, count: 6402)
        fresh.sendAudioChunk(Data([1, 2]))
        try await fresh.start(timeout: 2)
        fresh.sendAudioChunk(Data([3, 4]))
        _ = try await fresh.finish(finalChunk: tail)
        precondition(lock.withLock { received == Data([1, 2, 3, 4]) + tail })
      }
    }
    // Cancel after the audio queue drains while the framework is finalizing.
    lock.withLock { blockAt = "finalize"; received = Data() }
    let session = AppleLocalASRSession(settings: AppSettings())
    try await session.start(timeout: 2)
    let finish = Task { try await session.finish(finalChunk: Data([42, 0])) }
    for _ in 0..<500 where lock.withLock({ waiting == nil }) { try await Task.sleep(for: .milliseconds(2)) }
    precondition(lock.withLock { waiting != nil && received == Data([42, 0]) })
    finish.cancel()
    do { _ = try await finish.value; preconditionFailure("Cancelled finalization returned a result") }
    catch is CancellationError {}
    lock.withLock {
      waiting!.resume()
      waiting = nil
      blockAt = ""
    }
    print("Apple dictation startup deadlines, cancellation, audio order and finalization passed")
  }
}

struct DictationTranscriber {
  enum Flag { case punctuation, volatileResults, frequentFinalization }
  struct Result { let text: AttributedString; let isFinal: Bool }
  let results = AsyncThrowingStream<Result, Error> { $0.finish() }
  init(locale: Locale, contentHints: [Flag], transcriptionOptions: [Flag],
       reportingOptions: [Flag], attributeOptions: [Flag]) {}
  static var supportedLocales: [Locale] { get async { [] } }
  static var installedLocales: [Locale] { get async { await SpeechProbe.enter("installed"); return [] } }
  static func supportedLocale(equivalentTo locale: Locale) async -> Locale? {
    await SpeechProbe.enter("locale")
    return locale
  }
  var availableCompatibleAudioFormats: [AVAudioFormat] { get async { await SpeechProbe.enter("formats"); return [] } }
}

enum AssetInventory {
  enum Status { case installed }
  struct Request {
    let progress: Progress
    func downloadAndInstall() async throws { preconditionFailure() }
  }
  static func status(forModules: [DictationTranscriber]) async -> Status { .installed }
  static func assetInstallationRequest(supporting: [DictationTranscriber]) async throws -> Request? {
    await SpeechProbe.enter("assets")
    return nil
  }
}

final class AnalysisContext {
  enum Key { case general }
  var contextualStrings: [Key: [String]] = [:]
}
struct AnalyzerInput { let buffer: AVAudioPCMBuffer }

final class SpeechAnalyzer {
  struct Options {
    enum Retention { case lingering }
    let priority: TaskPriority
    let modelRetention: Retention
  }
  let modules: [DictationTranscriber]
  let options: Options
  private var inputs: AsyncStream<AnalyzerInput>?
  init(modules: [DictationTranscriber], options: Options) {
    self.modules = modules
    self.options = options
  }
  static func bestAvailableAudioFormat(compatibleWith: [DictationTranscriber], considering: AVAudioFormat) async -> AVAudioFormat? {
    await SpeechProbe.enter("best")
    return considering
  }
  func cancelAndFinishNow() async { SpeechProbe.lock.withLock { SpeechProbe.cancellations += 1 } }
  func setContext(_ context: AnalysisContext) async throws { await SpeechProbe.enter("context") }
  func prepareToAnalyze(in format: AVAudioFormat) async throws { await SpeechProbe.enter("prepare") }
  func start(inputSequence: AsyncStream<AnalyzerInput>) async throws {
    await SpeechProbe.enter("start")
    inputs = inputSequence
  }
  func finalizeAndFinishThroughEndOfInput() async throws {
    for await input in inputs! {
      let bytes = Data(bytes: input.buffer.int16ChannelData![0], count: Int(input.buffer.frameLength) * 2)
      SpeechProbe.lock.withLock { SpeechProbe.received.append(bytes) }
    }
    await SpeechProbe.enter("finalize")
  }
}
