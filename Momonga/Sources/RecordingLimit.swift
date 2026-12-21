import Foundation

/// How long one recording may run, and what the bubble says near and at the end. The limit
/// follows what actually runs: engines that stream take long recordings, services that receive
/// the whole recording at once take less, and a few models less still.
enum RecordingLimit {
  /// Hands-free dictation stops after this long without speech, as macOS Dictation does.
  static let silence: TimeInterval = 30
  /// The bubble counts down the last minute.
  static let countdown: TimeInterval = 60

  /// The longest recording with `settings`, whose `asrProvider` is the engine that runs. For a
  /// service that receives the whole recording, what decides is how it is sent and the model,
  /// whichever address the service has.
  static func duration(for settings: AppSettings) -> TimeInterval {
    switch settings.asrProvider {
    case .appleSpeech, .doubao, .dashscopeRealtime:
      return 30 * 60
    case .qwenMLX:
      // Qwen3-ASR 0.6B leaves whole stretches out of longer recordings: it returned all of three
      // minutes of speech and lost a third of five. 1.7B returned all of ten.
      return settings.qwenModelID.contains("0.6B") ? 3 * 60 : 10 * 60
    case .openAICompatible:
      let model = settings.openAIASRModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      // Qwen3-ASR takes about three minutes of audio, and 百炼 receives it inside the request.
      if settings.compatibleASRUsesChatAudio || model.contains("qwen3-asr") { return 3 * 60 }
      // OpenAI's GPT-4o transcription models take less audio than Whisper.
      if model.contains("gpt-4o") && model.contains("transcribe") { return 5 * 60 }
      // Whisper-style services take files up to 25 MB, about 13 minutes of this audio.
      return 10 * 60
    }
  }

  /// What the bubble says when a recording stopped at its limit.
  static func reached(_ duration: TimeInterval) -> String {
    let minutes = Int((duration / 60).rounded())
    return L("已录满 \(minutes) 分钟", "Reached the \(minutes)-minute limit")
  }

  /// What the bubble says when hands-free dictation stopped after `silence` without speech.
  static var silenced: String {
    L("\(Int(silence)) 秒没有声音，已停止", "Stopped after \(Int(silence)) seconds of silence")
  }

  /// The countdown above the pill in the last minute before `end`, or nil before then.
  static func remaining(until end: Date, at now: Date) -> String? {
    let left = Int(end.timeIntervalSince(now).rounded())
    guard left > 0, Double(left) <= countdown else { return nil }
    return L("还能说 \(left) 秒", "\(left) s left")
  }
}
