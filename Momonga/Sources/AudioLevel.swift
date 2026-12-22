import Foundation

/// The loudness scale from 0 to 1 that the recorder's meter shows. The recorder and the on-device
/// models both use it to tell whether someone spoke.
enum AudioLevel {
  /// The level above which a stretch of audio counts as someone speaking.
  static let voice: Float = 0.08

  /// Maps natural speech RMS (~0.005..0.15) smoothly to 0..1.
  static func of(rms: Float) -> Float {
    min(1.0, max(0.0, (rms - 0.003) * 10.0))
  }

  /// The level of 16-bit little-endian mono PCM.
  static func of(int16PCM data: Data) -> Float {
    let sampleCount = data.count / MemoryLayout<Int16>.size
    guard sampleCount > 0 else { return 0 }
    let scale: Float = 1.0 / 32768.0
    var sum: Float = 0
    data.withUnsafeBytes { raw in
      guard raw.count >= sampleCount * MemoryLayout<Int16>.size else { return }
      var i = 0
      while i < sampleCount {
        let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
        let s = Float(sample) * scale
        sum += s * s
        i += 1
      }
    }
    return of(rms: sqrt(sum / Float(sampleCount)))
  }
}
