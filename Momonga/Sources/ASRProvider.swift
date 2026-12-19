import Foundation
import zlib

struct ASRResult {
  let text: String
  let serverAudioDurationMs: Int?
  let audioInputTokens: Int?
  let textInputTokens: Int?
  let textOutputTokens: Int?
  let providerReportedCostUSD: Double?

  // JSON booleans also bridge to NSNumber. Durations and token counts never do.
  static func number(_ value: Any?) -> Double? {
    if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
      return n.doubleValue.isFinite ? n.doubleValue : nil
    }
    guard let raw = value as? String,
          let n = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), n.isFinite else { return nil }
    return n
  }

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

enum ASRTranscript {
  /// Separate adjacent ASCII words without adding spaces before punctuation or CJK.
  static func joinSegment(_ existing: String, _ piece: String) -> String {
    guard let last = existing.last, let first = piece.first else { return existing.isEmpty ? piece : existing }
    var result = existing
    if last.isASCII, !last.isWhitespace, first.isASCII, first.isLetter || first.isNumber {
      result.append(" ")
    }
    result.append(piece)
    return result
  }
}

enum WAVEncoder {
  static func encode(pcm16Mono pcm: Data, sampleRate: UInt32 = 16_000) -> Data {
    var wav = Data(capacity: 44 + pcm.count)
    func append<T: FixedWidthInteger>(_ value: T) {
      withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
    }

    wav.append(contentsOf: "RIFF".utf8)
    append(UInt32(36 + pcm.count))
    wav.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1)) // PCM
    append(UInt16(1)) // mono
    append(sampleRate)
    append(sampleRate * 2)
    append(UInt16(2)) // bytes per frame
    append(UInt16(16))
    wav.append(contentsOf: "data".utf8)
    append(UInt32(pcm.count))
    wav.append(pcm)
    return wav
  }
}

enum GzipCodec {
  static func decompress(_ data: Data, maxOutputBytes: Int = 16 * 1024 * 1024) -> Data? {
    guard !data.isEmpty else { return Data() }
    guard maxOutputBytes >= 0, data.count <= Int(UInt32.max) else { return nil }
    var stream = z_stream()
    let initRC = inflateInit2_(&stream, MAX_WBITS + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    guard initRC == Z_OK else { return nil }
    defer { inflateEnd(&stream) }

    var output = Data(capacity: min(maxOutputBytes, min(data.count * 3, 256 * 1024)))
    let chunkSize = 16384
    var buffer = [UInt8](repeating: 0, count: chunkSize)

    var status: Int32 = Z_OK
    var exceededLimit = false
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
          if output.count + produced > maxOutputBytes {
            exceededLimit = true
            break
          }
          output.append(buffer, count: produced)
        }
      } while status == Z_OK
    }
    return (!exceededLimit && status == Z_STREAM_END) ? output : nil
  }
}
