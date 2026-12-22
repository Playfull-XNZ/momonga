import Foundation

/// TypingStats on a small hand-made Typing folder with known answers.
enum TypingStatsTests {
  static func run(home: URL) throws {
    let folder = home.appending(components: "typing-stats", "Typing")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    func pick(_ input: String, _ text: String, _ rank: Int?, _ seen: [String]) -> String {
      "{\"input\":\"\(input)\",\"text\":\"\(text)\"\(rank.map { ",\"rank\":\($0)" } ?? ""),\"seen\":[\(seen.map { "\"\($0)\"" }.joined(separator: ","))]}"
    }
    let today = [
      // 机体涂成红色: 机体 second, 涂成红色 first. 6 characters in 2400 ms.
      "{\"k\":\"commit\",\"input\":\"jitituchenghongse\",\"text\":\"机体涂成红色\",\"how\":\"space\",\"ms\":2400,\"slowest\":18,\"picks\":["
        + pick("jiti", "机体", 2, ["集体", "几体", "机体"]) + "," + pick("tuchenghongse", "涂成红色", 0, ["涂成红色"]) + "]}",
      "{\"k\":\"commit\",\"input\":\"jiti\",\"text\":\"机体\",\"how\":\"digit\",\"ms\":600,\"slowest\":70,\"picks\":["
        + pick("jiti", "机体", 2, ["集体", "几体", "机体"]) + "]}",
      // One character, first; then a suggestion that doesn't count toward accuracy.
      "{\"k\":\"commit\",\"input\":\"de\",\"text\":\"的\",\"how\":\"space\",\"ms\":200,\"slowest\":5,\"picks\":["
        + pick("de", "的", 0, ["的"]) + "]}",
      "{\"k\":\"commit\",\"input\":\"\",\"text\":\"了\",\"how\":\"click\",\"ms\":0,\"slowest\":0,\"picks\":["
        + pick("", "了", 1, ["的", "了"]) + "]}",
      // Five characters, picked from beyond the fetched candidates.
      "{\"k\":\"commit\",\"input\":\"zhonghuarenmin\",\"text\":\"中华人民们\",\"how\":\"space\",\"ms\":800,\"slowest\":9,\"picks\":["
        + pick("zhonghuarenmin", "中华人民们", nil, ["中华人民"]) + "]}",
      "{\"k\":\"commit\",\"input\":\"xu\",\"text\":\"xu\",\"how\":\"letters\",\"slowest\":3}",
      "{\"k\":\"commit\",\"length\":5,\"how\":\"blur\"}",
      "{\"k\":\"cancel\",\"input\":\"xu\",\"by\":\"escape\"}",
      "{\"k\":\"edit\",\"deleted\":\"体\",\"input\":\"jiti\",\"source\":\"typing\"}",
      "{\"k\":\"dictation\",\"text\":\"你好\"}",
      "{\"k\":\"dictation\",\"text\":\"再见\"}",
      "{\"k\":\"dictation-edit\",\"before\":\"你好\",\"now\":\"你们好\"}",
      "not json",
      "{\"k\":\"mystery\"}",
    ].joined(separator: "\n") + "\n{\"k\":\"commit\",\"broken\""
    let now = Date()
    let day = DateFormatter()
    day.locale = Locale(identifier: "en_US_POSIX")
    day.dateFormat = "yyyy-MM-dd"
    try Data(today.utf8).write(to: folder.appending(component: day.string(from: now) + ".jsonl"))
    let old = Calendar.current.date(byAdding: .day, value: -3, to: now)!
    try Data("{\"k\":\"cancel\",\"input\":\"a\"}\n".utf8).write(to: folder.appending(component: day.string(from: old) + ".jsonl"))
    try Data("{\"k\":\"cancel\"}\n".utf8).write(to: folder.appending(component: "notes.txt"))

    let s = TypingStats.load(from: folder, days: 1, now: now)
    precondition(s.commits == 7 && s.letters == 2 && s.cancelled == 1 && s.edited == 1, "\(s)")
    precondition(s.picks == 5 && s.first == 2 && s.suggestions == 1)
    precondition(s.characters == 6 + 2 + 1 + 5)
    precondition(s.byLength.map(\.label) == ["1", "2", "3-4", "5+"])
    precondition(s.byLength.map(\.picks) == [1, 2, 1, 1] && s.byLength.map(\.first) == [1, 0, 1, 0])
    precondition(s.dictations == 2 && s.dictationsChanged == 1)
    precondition(s.msPerCharacter == Double(2400 + 600 + 200 + 800) / 14)
    precondition(s.slowestKeys == [70, 18, 9, 5, 3, 0])
    precondition(s.misses == [
      TypingStats.Miss(input: "jiti", first: "集体", picked: "机体", count: 2),
      TypingStats.Miss(input: "zhonghuarenmin", first: "中华人民", picked: "中华人民们", count: 1),
    ])
    precondition(TypingStats.load(from: folder, days: 4, now: now).cancelled == 2)
    precondition(TypingStats.load(from: folder, days: 0, now: now) == TypingStats())
    precondition(TypingStats.load(from: folder.appending(component: "missing"), days: 7, now: now) == TypingStats())
    let decoded = try JSONDecoder().decode(TypingStats.self, from: JSONEncoder().encode(s))
    precondition(decoded == s)
    print("Typing stats: accuracy by length, misses, edits, dictation, speed and unreadable lines passed")
  }
}
