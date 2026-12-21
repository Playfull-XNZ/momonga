import Foundation

/// Figures from the developer edition's typing record (`Developer/Typing/<day>.jsonl`), for the
/// settings row and the export. Lines that can't be read are skipped.
///
/// Definitions, so the numbers can be quoted:
/// - A *pick* is one word taken from the candidates for typed pinyin: each entry of a commit's
///   `picks` whose `input` is not empty. Next-word suggestions (empty `input`) are counted apart
///   in `suggestions` and are left out of every accuracy figure.
/// - A pick is *first* when its `rank` is 0, the first candidate shown. A pick without a rank
///   (not among the fetched candidates) is a pick that is not first.
/// - Length is the picked word's length in characters: 1, 2, 3–4, 5 and more.
/// - `characters` counts the characters of commits made from candidates, without the letters
///   put in as letters (`letters`, which also covers a field losing focus).
struct TypingStats: Codable, Equatable {
  struct Length: Codable, Equatable {
    /// "1", "2", "3-4" or "5+".
    var label: String
    var picks = 0
    var first = 0
  }

  struct Miss: Codable, Equatable {
    var input: String
    /// The first candidate shown.
    var first: String
    /// The word taken instead.
    var picked: String
    var count: Int
  }

  /// Characters put in from candidates.
  var characters = 0
  /// Every finished composition, letters included.
  var commits = 0
  var picks = 0
  /// Picks of the first candidate.
  var first = 0
  var byLength = TypingStats.lengths.map { Length(label: $0) }
  /// Next-word suggestions taken.
  var suggestions = 0
  /// Edits of typed text right after it went in: Backspace, then another commit, a key, a new
  /// field or 30 seconds. ⌘Z and ⌥⌫/⌘⌫ count too.
  var edited = 0
  /// Compositions that put nothing in.
  var cancelled = 0
  /// Compositions put in as letters, by Return or by leaving the field.
  var letters = 0
  var dictations = 0
  /// Changes to dictated text: each correction right after it went in, and each read-back that
  /// found it different. One dictation can count twice.
  var dictationsChanged = 0
  /// Composition time per character put in from candidates, from the first key to the commit.
  var msPerCharacter: Double?
  /// The ten slowest keys, in ms from the event to the input method's return, slowest first.
  var slowestKeys: [Int] = []
  /// The 100 most frequent picks that were not first, most frequent first.
  var misses: [Miss] = []

  static let lengths = ["1", "2", "3-4", "5+"]

  /// Read the last `days` day files in `folder` (the `Typing` folder), today included.
  static func load(from folder: URL, days: Int, now: Date = Date()) -> TypingStats {
    var stats = TypingStats()
    let calendar = Calendar.current
    guard days > 0, let oldest = calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: now)) else {
      return stats
    }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    let parser = DateFormatter()
    parser.calendar = calendar
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.dateFormat = "yyyy-MM-dd"
    var compositionMs = 0
    var slowest: [Int] = []
    var misses: [String: Miss] = [:]
    for name in names.sorted() where name.hasSuffix(".jsonl") {
      guard let day = parser.date(from: String(name.dropLast(6))), day >= oldest, day <= now,
            let text = try? String(contentsOf: folder.appending(component: name), encoding: .utf8) else { continue }
      text.enumerateLines { line, _ in
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let kind = object["k"] as? String else { return }
        switch kind {
        case "commit":
          stats.commits += 1
          if let ms = object["slowest"] as? Int { slowest.append(ms) }
          let how = object["how"] as? String
          if how == "letters" || how == "blur" {
            stats.letters += 1
            return
          }
          let picks = object["picks"] as? [[String: Any]] ?? []
          let typed = picks.filter { ($0["input"] as? String)?.isEmpty == false }
          stats.suggestions += picks.count - typed.count
          if !typed.isEmpty, let chars = (object["text"] as? String)?.count {
            stats.characters += chars
            compositionMs += object["ms"] as? Int ?? 0
          }
          for pick in typed {
            guard let word = pick["text"] as? String else { continue }
            let rank = pick["rank"] as? Int
            let bucket = word.count <= 2 ? max(0, word.count - 1) : word.count <= 4 ? 2 : 3
            stats.picks += 1
            stats.byLength[bucket].picks += 1
            if rank == 0 {
              stats.first += 1
              stats.byLength[bucket].first += 1
            } else if let input = pick["input"] as? String, let shown = (pick["seen"] as? [String])?.first {
              let key = "\(input)\u{0}\(shown)\u{0}\(word)"
              misses[key, default: Miss(input: input, first: shown, picked: word, count: 0)].count += 1
            }
          }
        case "edit":
          if object["source"] as? String == "dictation" { stats.dictationsChanged += 1 } else { stats.edited += 1 }
        case "cancel": stats.cancelled += 1
        case "dictation": stats.dictations += 1
        case "dictation-edit": stats.dictationsChanged += 1
        default: break
        }
      }
    }
    if stats.characters > 0 { stats.msPerCharacter = Double(compositionMs) / Double(stats.characters) }
    stats.slowestKeys = Array(slowest.sorted(by: >).prefix(10))
    stats.misses = Array(misses.values.sorted {
      $0.count != $1.count ? $0.count > $1.count : ($0.input, $0.picked) < ($1.input, $1.picked)
    }.prefix(100))
    return stats
  }
}
