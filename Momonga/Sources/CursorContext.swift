import Foundation

/// The text before the cursor when a dictation starts. It helps the engine and AI 整理 with names
/// and tone. A model can repeat what it was given, most of all when nobody speaks, so what comes
/// back is checked before it goes into the field.
enum CursorContext {
  /// Whisper reads only the last 224 tokens of its prompt. A short context leaves the dictionary
  /// words before it in reach.
  static let whisperLimit = 60

  /// Characters in a row from the context that count as repeating it.
  static let echoRun = 8

  /// Prompt text for AI 整理. The prompts are Chinese, so this is too.
  static func polishNote(_ context: String) -> String {
    "光标前已有的文字，仅供参考，让整理结果能接在后面，不要输出它：\n" + context
  }

  /// Whether AI 整理 put in `echoRun` or more characters in a row from `context` that the
  /// recognized text doesn't have.
  static func echoes(_ polished: String, raw: String, context: String?) -> Bool {
    guard let context else { return false }
    let chars = Array(polished)
    guard chars.count >= echoRun, context.count >= echoRun else { return false }
    return (0...chars.count - echoRun).contains { start in
      let run = String(chars[start..<start + echoRun])
      return context.contains(run) && !raw.contains(run)
    }
  }

  /// The most a person says in a second: Han characters, or runs of Latin letters or digits.
  static let unitsPerSecond = 8.0

  /// Han characters plus runs of Latin letters or digits, about what one says in a beat each.
  static func spokenUnits(_ text: String) -> Int {
    var units = 0, inRun = false
    for scalar in text.unicodeScalars {
      let latin = scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)
      if latin {
        if !inRun { units += 1 }
      } else if scalar.properties.isIdeographic {
        units += 1
      }
      inRun = latin
    }
    return units
  }

  /// A speech engine repeats its context at the start or the end of what it heard. Repeating
  /// costs no speaking time, so the recording decides: when nobody spoke, a start or end of
  /// `echoRun` or more characters that stands in the context goes, and a result made only of it
  /// leaves nothing. When somebody spoke, the result stays unless it holds more than the recording
  /// could; then the repeated start or end goes, as long as something is left. People say the same
  /// sentence again, and losing their words is worse than a line they can delete.
  static func trimmingEcho(_ text: String, context: String?, spoke: Bool, seconds: Double) -> String {
    guard let context, context.count >= echoRun else { return text }
    if spoke && Double(spokenUnits(text)) <= seconds * unitsPerSecond { return text }
    var chars = Array(text)
    func longestRun(_ piece: (Int) -> String) -> Int {
      var n = 0
      while n < chars.count, context.contains(piece(n + 1)) { n += 1 }
      return n
    }
    let head = longestRun { String(chars.prefix($0)) }
    if head >= echoRun { chars.removeFirst(head) }
    let tail = longestRun { String(chars.suffix($0)) }
    if tail >= echoRun { chars.removeLast(tail) }
    guard head >= echoRun || tail >= echoRun else { return text }
    // The comma that joined the repeated part to what was said goes with it.
    if head >= echoRun {
      let joints = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
      chars = Array(chars.drop { $0.unicodeScalars.allSatisfy(joints.contains) })
    }
    let left = String(chars).trimmingCharacters(in: .whitespacesAndNewlines)
    return spoke && left.isEmpty ? text : left
  }

  /// A live result, checked as the final one is with what was recorded so far. A result shorter
  /// than `echoRun` that stands whole in the context may be the start of a repeat, so it waits
  /// for more where the final check would trim.
  static func trimmingEchoPartial(_ text: String, context: String?, spoke: Bool, seconds: Double) -> String {
    let checked = trimmingEcho(text, context: context, spoke: spoke, seconds: seconds)
    guard checked == text, let context, context.count >= echoRun else { return checked }
    let core = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let trims = !spoke || Double(spokenUnits(text)) > seconds * unitsPerSecond
    return trims && !core.isEmpty && core.count < echoRun && context.contains(core) ? "" : checked
  }
}
