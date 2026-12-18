import Foundation
import zlib

struct ASRResult {
  let text: String
  let serverAudioDurationMs: Int?
  let audioInputTokens: Int?
  let textInputTokens: Int?
  let textOutputTokens: Int?
  let providerReportedCostUSD: Double?

  init(
    text: String,
    serverAudioDurationMs: Int? = nil,
    audioInputTokens: Int? = nil,
    textInputTokens: Int? = nil,
    textOutputTokens: Int? = nil,
    providerReportedCostUSD: Double? = nil
  ) {
    self.text = text
    self.serverAudioDurationMs = serverAudioDurationMs
    self.audioInputTokens = audioInputTokens
    self.textInputTokens = textInputTokens
    self.textOutputTokens = textOutputTokens
    self.providerReportedCostUSD = providerReportedCostUSD
  }
}

protocol ASRSession: AnyObject {
  var onPartialText: ((String) -> Void)? { get set }
  var onError: ((Error) -> Void)? { get set }
  func start() async throws
  func sendAudioChunk(_ pcm16kMono: Data)
  func finish(finalChunk: Data) async throws -> ASRResult
  func cancel()
}

extension ASRSession {
  var onError: ((Error) -> Void)? {
    get { nil }
    set {}
  }
}

enum WAVEncoder {
  static func encode(pcm16kMono: Data) -> Data {
    let sampleRate: UInt32 = 16000
    let channels: UInt16 = 1
    let bitsPerSample: UInt16 = 16
    let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
    let blockAlign: UInt16 = channels * (bitsPerSample / 8)
    let dataSize = UInt32(pcm16kMono.count)
    let chunkSize = 36 + dataSize

    var header = Data(capacity: 44 + pcm16kMono.count)
    header.append(contentsOf: "RIFF".utf8)
    var cs = chunkSize.littleEndian; withUnsafeBytes(of: &cs) { header.append(contentsOf: $0) }
    header.append(contentsOf: "WAVE".utf8)
    header.append(contentsOf: "fmt ".utf8)
    var sub1: UInt32 = UInt32(16).littleEndian; withUnsafeBytes(of: &sub1) { header.append(contentsOf: $0) }
    var audioFmt: UInt16 = UInt16(1).littleEndian; withUnsafeBytes(of: &audioFmt) { header.append(contentsOf: $0) }
    var ch = channels.littleEndian; withUnsafeBytes(of: &ch) { header.append(contentsOf: $0) }
    var sr = sampleRate.littleEndian; withUnsafeBytes(of: &sr) { header.append(contentsOf: $0) }
    var br = byteRate.littleEndian; withUnsafeBytes(of: &br) { header.append(contentsOf: $0) }
    var ba = blockAlign.littleEndian; withUnsafeBytes(of: &ba) { header.append(contentsOf: $0) }
    var bps = bitsPerSample.littleEndian; withUnsafeBytes(of: &bps) { header.append(contentsOf: $0) }
    header.append(contentsOf: "data".utf8)
    var ds = dataSize.littleEndian; withUnsafeBytes(of: &ds) { header.append(contentsOf: $0) }
    header.append(pcm16kMono)
    return header
  }
}

enum GzipCodec {
  static func decompress(_ data: Data) -> Data? {
    guard !data.isEmpty else { return Data() }
    var stream = z_stream()
    let initRC = inflateInit2_(&stream, MAX_WBITS + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard initRC == Z_OK else { return nil }
    defer { inflateEnd(&stream) }

    var output = Data(capacity: data.count * 3)
    let chunkSize = 16384
    var buffer = [UInt8](repeating: 0, count: chunkSize)

    var status: Int32 = Z_OK
    data.withUnsafeBytes { rawPtr in
      guard let base = rawPtr.bindMemory(to: Bytef.self).baseAddress else { return }
      stream.next_in = UnsafeMutablePointer(mutating: base)
      stream.avail_in = uInt(data.count)

      repeat {
        buffer.withUnsafeMutableBytes { outPtr in
          stream.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
          stream.avail_out = uInt(chunkSize)
          status = inflate(&stream, Z_NO_FLUSH)
        }
        let produced = chunkSize - Int(stream.avail_out)
        if produced > 0 {
          output.append(buffer, count: produced)
        }
      } while status == Z_OK
    }
    return status == Z_STREAM_END ? output : nil
  }
}
