import Foundation

/// Recorder callbacks enqueue without blocking the realtime thread. The stop
/// barrier is called after the recorder has drained its own callback queue.
final class AudioStreamGate: @unchecked Sendable {
  private let queue = DispatchQueue(label: "app.momonga.audio-delivery", qos: .userInitiated)
  private var accepting = false
  private var ready = false
  private var session: ASRSession?
  private var buffered: [Data] = []
  private var overflow = false
  private var bytes = 0
  // Cover the entire 180 s session, including a delayed timer tick.
  private let limit: Int

  init(limit: Int = 200 * 32_000) { self.limit = limit }

  @discardableResult
  func beginSession(secureInput: Bool = false) -> Bool {
    queue.sync {
      clear()
      accepting = !secureInput
      return accepting
    }
  }

  func setASR(_ asr: ASRSession) {
    queue.sync { if accepting { session = asr } }
  }

  func markReadyAndFlush() -> Bool {
    let canFlush: Bool = queue.sync {
      guard accepting, !overflow, session != nil else { return false }
      ready = true
      return true
    }
    guard canFlush else { return false }
    queue.async { [self] in
      flushBufferedLocked()
    }
    return true
  }

  func ingestChunk(_ chunk: Data) {
    queue.async { [self] in
      guard accepting, !overflow else { return }
      if ready, let session {
        flushBufferedLocked()
        session.sendAudioChunk(chunk)
      } else if chunk.count <= limit - bytes {
        bytes += chunk.count
        buffered.append(chunk)
      } else {
        overflow = true
      }
    }
  }

  func stopAndDrainPreBuffer() -> (wasReady: Bool, queued: [Data], overflow: Bool) {
    queue.sync {
      if ready && !overflow {
        flushBufferedLocked()
      }
      defer { clear() }
      return (ready, buffered, overflow)
    }
  }

  func reset() { queue.sync { clear() } }

  private func flushBufferedLocked() {
    guard accepting, ready, !overflow, let session, !buffered.isEmpty else { return }
    let pending = buffered
    buffered.removeAll()
    for chunk in pending {
      session.sendAudioChunk(chunk)
    }
  }

  private func clear() {
    accepting = false
    ready = false
    session = nil
    buffered.removeAll()
    overflow = false
    bytes = 0
  }
}
