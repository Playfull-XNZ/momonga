import Foundation

@main enum Benchmark {
  // Use adaptive batches to limit timer overhead on the faster paths.
  @inline(never) private static func measure(_ label: String, _ body: () throws -> Int) throws {
    var checksum = 0
    func batch(_ count: Int) throws -> Double {
      let start = DispatchTime.now().uptimeNanoseconds
      for _ in 0..<count { checksum &+= try body() }
      return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(count) / 1000
    }
    let warm = try batch(3)
    let count = min(10000, max(1, Int(30000 / max(1, warm))))
    let samples = try (0..<11).map { _ in try batch(count) }.sorted()
    print("\(label) median_us=\(String(format: "%.3f", samples[5])) p90_us=\(String(format: "%.3f", samples[9])) batch=\(count) checksum=\(checksum)")
  }

  static func main() async throws {
    try await speech()
    let home = URL(fileURLWithPath: CommandLine.arguments[1])
    let root = home.appendingPathComponent("Library/Rime")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let manager = RimeConfigManager(home: home, request: { false })
    for size in [0, 10000, 100000] {
      let text = "---\nname: fixture\nimport_tables:\n  - personal\n  - base\n...\n"
        + String(repeating: "示例词\tshi li ci\t10\n", count: size)
      try measure("dictionary.import.\(size)") {
        let updated = try RimeConfigManager.integratedDictionary(text)
        precondition(updated == text)
        return updated.utf8.count
      }
    }
    let file = root.appendingPathComponent("squirrel.custom.yaml")
    let build = root.appendingPathComponent("build")
    try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
    let compiled = "schema_list:\n  - schema: wanxiang\nmenu:\n  page_size: 7\nother:\n" +
      (0..<128).map { "  example_\($0): true\n" }.joined()
    try Data(compiled.utf8).write(to: build.appendingPathComponent("default.yaml"))
    try Data().write(to: build.appendingPathComponent("wanxiang.schema.yaml"))
    for size in [8, 512] {
      let options = (0..<size).map { "  app_options/org.example.app\($0)/ascii_mode: true\n" }.joined()
      let text = "patch:\n" + options
      try text.write(to: file, atomically: true, encoding: .utf8)
      try measure("settings.fresh.\(size)") {
        let value = RimeConfigManager(home: home, request: { false }).loadSnapshot()
        precondition(value.asciiModeApps.count == size && value.pageSize == 7)
        return value.asciiModeApps.count
      }
      try measure("settings.snapshot.\(size)") {
        let value = manager.loadSnapshot()
        precondition(value.asciiModeApps.count == size && value.pageSize == 7)
        return value.asciiModeApps.count
      }
      #if !BENCHMARK_LEGACY
      // A live preference change should not reparse the app list. Time reads alone.
      let preferences = CandidateAppearance.url(in: home)
      try CandidateAppearance(capsuleWidth: 390).save(in: home)
      try measure("settings.appearance.same.\(size)") {
        let value = manager.loadSnapshot()
        precondition(value.appearance.capsuleWidth == 390 && value.asciiModeApps.count == size)
        return value.pageSize
      }
      var samples = [Double]()
      for step in 1...101 {
        let width = 390 + step % 2
        try CandidateAppearance(capsuleWidth: width).save(in: home)
        let start = DispatchTime.now().uptimeNanoseconds
        let value = manager.loadSnapshot()
        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1000)
        precondition(value.appearance.capsuleWidth == width && value.asciiModeApps.count == size && value.pageSize == 7)
      }
      samples.sort()
      print("settings.appearance.changed.\(size) median_us=\(samples[50]) p90_us=\(samples[90])")
      try FileManager.default.removeItem(at: preferences)
      #endif
    }
    #if !BENCHMARK_LEGACY
    try await compareDiagnostics(home: home)
    #endif
  }
}

import AVFoundation

extension Benchmark {
  @MainActor static func speech() async throws {
    #if !BENCHMARK_LEGACY
    let id = UUID()
    for count in [1, 10] {
      let text = String(repeating: DictationDemo.text, count: count)
      try measure("speech.preview.codec.\(text.utf8.count)") {
        let request = IMKRequest(operation: .preview, session: id, text: text)
        let data = try JSONEncoder().encode(request)
        let received = try JSONDecoder().decode(IMKRequest.self, from: data)
        precondition(received.previewID == request.previewID && received.text == text)
        return data.count
      }
    }
    let mark = IMKRequest(operation: .preview, session: id).previewID
    try measure("speech.preview.lossToken") { mark.lossToken.utf8.count }
    #endif

    for sentences in [50, 200, 1000] {
      // Five partial results and one confirmation per sentence. The 1000-sentence
      // stress trace is synthetic and does not represent a typical recording.
      let packets = (0..<sentences).flatMap { id in
        (0..<6).map { index in
          Data(#"{"header":{"event":"result-generated"},"payload":{"output":{"sentence":{"sentence_id":\#(id),"text":"一二三四五六七八九\#(id)","sentence_end":\#(index == 5)}}}}"#.utf8)
        }
      }
      let expected = (0..<sentences).map { "一二三四五六七八九\($0)" }.joined()
      var samples = [Double]()
      for _ in 0..<5 {
        let session = DashScopeRealtimeASRSession(settings: AppSettings(), credential: { _ in "" })
        let start = DispatchTime.now().uptimeNanoseconds
        for packet in packets { session.handleServerJSON(packet) }
        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1000)
        session.handleServerJSON(Data(#"{"header":{"event":"task-finished"}}"#.utf8))
        let result = try await session.waitForFinal()
        precondition(result.text == expected)
      }
      print("speech.dashscope.\(packets.count) median_us=\(samples.sorted()[2]) bytes=\(expected.utf8.count)")
    }
    for channels: UInt32 in [1, 2, 8] {
      let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)!
      let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, interleaved: false, channelLayout: layout)
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048)!
      buffer.frameLength = buffer.frameCapacity
      for channel in 0..<Int(channels) {
        let samples = buffer.floatChannelData![channel]
        for i in 0..<2048 { samples[i] = Float(i % 11) * 0.01 }
      }
      try measure("speech.rms.\(channels)") {
        let rms = AudioRecorder.computeRMS(buffer: buffer)!
        precondition((0.55...0.57).contains(rms))
        return Int(rms * 1000)
      }
    }
  }
}

#if !BENCHMARK_LEGACY
import AppKit

extension Benchmark {
  @MainActor private static func compareDiagnostics(home: URL) async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let modes = SpeechProbe.Mode.allCases
    let probes = modes.map { SpeechProbe($0, home: home) }
    defer { for probe in probes { probe.close() } }
    // Rotate first position, discard warm-up, and measure individual operations.
    for round in 0..<39 {
      for offset in probes.indices {
        try await probes[(round + offset) % probes.count].run(warmup: round < 3)
      }
    }
    for probe in probes { probe.report() }
  }
}

/// Real offscreen HUD and preview queue. Only the editor, audio and receiver are synthetic.
@MainActor private final class SpeechProbe {
  enum Mode: String, CaseIterable { case offline, declined, enabled }
  private final class Receiver {
    var preview: IMKRequest?
    var exchanges = 0
    var payload: Data?
    var traces = 0
  }
  private let mode: Mode
  private let domain = "app.momonga.bench." + UUID().uuidString
  private let center = NotificationCenter()
  private let receiver = Receiver()
  private let bridge: IMKBridgeClient
  private let diagnostics: ProductDiagnostics
  private let coordinator: DictationCoordinator
  private var timings = [String: [Double]]()
  private let packets = (1...128).map { "bench-transcript-" + String(repeating: "字", count: $0) }
  private let levels: [Float] = (0..<250).map { i in
    ((50..<75).contains(i) || (130..<165).contains(i) || i >= 240) ? 0.01 : 0.4
  }

  init(_ mode: Mode, home: URL) {
    self.mode = mode
    let endpoint = "https://reports.example.test/v1/reports"
    diagnostics = ProductDiagnostics(
      defaults: UserDefaults(suiteName: domain)!, domain: domain, destination: mode == .offline ? nil : endpoint,
      trace: { [receiver] _ in
        receiver.traces += 1
        return [.init(time: IMETraceEvent.now, kind: .imeEnter, host: "other", app: "org.example.Editor")]
      }, upload: { [receiver] data, url, requestID in
        precondition(url.absoluteString == endpoint && receiver.payload == nil)
        receiver.payload = data
        return requestID
      }, notify: {}, secure: { false }, delay: { _ in })
    if mode == .enabled { diagnostics.setEnabled(true) }
    precondition(diagnostics.enabled == (mode == .enabled) && (diagnostics.endpoint == nil) == (mode == .offline))
    bridge = IMKBridgeClient(testExchange: { [receiver] request in
      precondition(request.operation == .preview)
      receiver.preview = request
      receiver.exchanges += 1
      return IMKReply()
    })
    let config = RimeConfigManager(home: home.appendingPathComponent(mode.rawValue), request: { preconditionFailure() })
    coordinator = DictationCoordinator(testRimeConfig: config, testBridge: bridge, testCenter: center,
                                       diagnostics: diagnostics)
  }

  func close() {
    diagnostics.setEnabled(false)
    UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
  }

  func run(warmup: Bool) async throws {
    func elapsed(_ label: String, since start: UInt64) {
      let ns = DispatchTime.now().uptimeNanoseconds - start
      if !warmup { timings[label, default: []].append(Double(ns) / 1000) }
    }
    let target = "org.example.Editor"
    let prep = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
    let (hud, submit) = coordinator.testBeginPreview(prep, inline: true)
    receiver.exchanges = 0
    var start = DispatchTime.now().uptimeNanoseconds
    diagnostics.record(.voiceStart, target: target)
    diagnostics.record(.localSpeech)
    elapsed("startEvents", since: start)
    start = DispatchTime.now().uptimeNanoseconds
    submit(packets[0], 1)
    elapsed("firstPartial", since: start)
    // Exclude the editor queue's deliberate 60 ms rate limit from foreground timings.
    await bridge.testPreviewTask?.value
    precondition(receiver.exchanges == 1 && receiver.preview?.text == packets[0])
    start = DispatchTime.now().uptimeNanoseconds
    center.post(name: IMKRequest.previewLost, object: receiver.preview!.previewID.lossToken)
    elapsed("focusLoss", since: start)
    guard case .recording(let first, _, _) = hud.state, first == packets[0] else { preconditionFailure() }
    start = DispatchTime.now().uptimeNanoseconds
    for i in packets.indices { submit(packets[i], UInt64(i + 2)) }
    elapsed("burst128", since: start)
    guard case .recording(let last, _, _) = hud.state, last == packets.last else { preconditionFailure() }
    await bridge.testPreviewTask?.value
    precondition(receiver.exchanges == 2 && receiver.preview?.text == packets.last)
    guard case .recording("", _, _) = hud.state else { preconditionFailure("Editor did not recover") }

    start = DispatchTime.now().uptimeNanoseconds
    var activity = AudioRecorder.VoiceActivity()
    for rms in levels { activity.record(rms: rms, pcmBytes: 640) }
    let audio = activity.result(remainingPCM: Data())
    diagnostics.record(.voiceStop)
    diagnostics.finishVoice(duration: audio.audioDurationMs, pauses: audio.pauseCount, pauseMs: audio.pauseDurationMs)
    elapsed("activity250", since: start)
    precondition(audio.audioDurationMs == 5000 && audio.pauseCount == 2 && audio.pauseDurationMs == 1200)

    receiver.payload = nil
    receiver.traces = 0
    start = DispatchTime.now().uptimeNanoseconds
    diagnostics.capture(.insertFailed, target: target)
    elapsed("faultEnqueue", since: start)
    if mode == .enabled {
      await diagnostics.testTask?.value
      elapsed("faultToMockReceiver", since: start)
      let bytes = receiver.payload!
      precondition(receiver.traces == 1 && bytes.count <= 16_384)
      let report = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
      precondition(report["reason"] as? String == "insertFailed" && report["app"] as? String == target)
      precondition(report["audio"] as? [String: Int] == ["durationMs": 5000, "pauses": 2, "pauseMs": 1200])
      precondition(!String(decoding: bytes, as: UTF8.self).contains("bench-transcript"))
    } else {
      precondition(diagnostics.testTask == nil && receiver.payload == nil && receiver.traces == 0)
    }
  }

  func report() {
    for key in timings.keys.sorted() {
      let samples = timings[key]!.sorted()
      precondition(samples.count == 36)
      let median = (samples[17] + samples[18]) / 2
      let p95 = samples[Int(ceil(0.95 * Double(samples.count))) - 1]
      print("speech.diagnostics.\(mode.rawValue).\(key) median_us=\(String(format: "%.3f", median)) p95_us=\(String(format: "%.3f", p95)) n=\(samples.count)")
    }
  }
}
#endif
