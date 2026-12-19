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
      let text = "patch:\n" + options + "  style/capsule_width: 391\n"
      try text.write(to: file, atomically: true, encoding: .utf8)
      try measure("settings.fresh.\(size)") {
        let value = RimeConfigManager(home: home, request: { false }).loadSnapshot()
        precondition(value.asciiModeApps.count == size && value.capsuleWidth == 391)
        return value.asciiModeApps.count
      }
      try measure("settings.snapshot.\(size)") {
        let value = manager.loadSnapshot()
        precondition(value.asciiModeApps.count == size && value.capsuleWidth == 391)
        return value.asciiModeApps.count
      }
    }
  }
}

import AVFoundation

extension Benchmark {
  @MainActor static func speech() async throws {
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
