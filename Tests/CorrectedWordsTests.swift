import Foundation

/// What the companion keeps of a person's corrections after a dictation.
@MainActor
enum CorrectedWordsTests {
  /// A small 词库: the phrase lists' readings, without tones.
  nonisolated static let phrases: [String: String] = [
    "候选": "hou xuan", "候选词": "hou xuan ci", "苹果": "ping guo", "知识": "zhi shi",
    "支持": "zhi chi", "红色": "hong se", "蓝色": "lan se", "开会": "kai hui",
  ]
  nonisolated static let lookup: @Sendable (Set<String>) -> [String: String] = { texts in phrases.filter { texts.contains($0.key) } }

  static func run(home: URL) async throws {
    choosing()
    soundingAlike()
    try await store(home)
    try await coordinator(home)
    print("Corrected words: choosing the word, sounding alike, Latin, limit of 200, broken file, memory-only and clearing passed")
  }

  private static func piece(_ heard: String, _ typed: String, _ before: String = "", _ after: String = "") -> IMKCorrection {
    IMKCorrection(heard: heard, typed: typed, before: before, after: after)
  }

  static func choosing() {
    func meant(_ c: IMKCorrection) -> String? { CorrectedWords.meant(c, lookup: lookup) }
    // One character retyped: the word of the 词库 around it, the longest one.
    precondition(meant(piece("后", "候", "这个", "选")) == "候选")
    precondition(meant(piece("后", "候", "这个", "选词很")) == "候选词")
    precondition(meant(piece("平", "苹", "", "果")) == "苹果")
    // No word around it: what was typed, if it has two characters or more.
    precondition(meant(piece("后", "候", "等", "着")) == nil)
    precondition(meant(piece("小非鼠", "小飞鼠", "用", "说")) == "小飞鼠")
    // Latin on either side, with spaces and punctuation trimmed.
    precondition(meant(piece("克劳德", "Claude", "问", "吧")) == "Claude")
    precondition(meant(piece("momonga", "Momonga", "", " is")) == "Momonga")
    precondition(meant(piece("A I", "AI ", "", "")) == "AI")
    // A different word that sounds different is a change of mind.
    precondition(meant(piece("红", "蓝", "", "色")) == nil)
    precondition(meant(piece("开会", "吃饭")) == nil)
    // 模糊拼音 pairs and tones don't count: 知识 → 支持 (zhi shi / zhi chi) is one letter apart.
    precondition(meant(piece("知识", "支持")) == "支持")
    // Nothing changed, or nothing to keep.
    precondition(meant(piece("候", "候", "", "选")) == nil)
    precondition(meant(piece("，", "。")) == nil)
  }

  static func soundingAlike() {
    precondition(CorrectedWords.soundAlike("hou xuan", "hou xuan"))
    precondition(CorrectedWords.soundAlike("zhi shi", "zi si"))
    precondition(CorrectedWords.soundAlike("nan", "lang"))
    precondition(CorrectedWords.soundAlike("fu", "hu"))
    precondition(CorrectedWords.soundAlike("ta", "da"))
    precondition(CorrectedWords.soundAlike("jing", "jin"))
    precondition(!CorrectedWords.soundAlike("hong", "lan"))
    precondition(!CorrectedWords.soundAlike("ta men", "da ben"))
    precondition(!CorrectedWords.soundAlike("xi an", "xian"))
    precondition(CorrectedWords.fuzzy("zhuang") == "zuan")
    precondition(CorrectedWords.fuzzy("rong") == "long")
    precondition(CorrectedWords.isLatin("Claude") && !CorrectedWords.isLatin("克劳德") && !CorrectedWords.isLatin("12"))
  }

  static func store(_ home: URL) async throws {
    let folder = home.appending(component: "corrected-words")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(component: "corrected-words.json")
    var keeps = true
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    func open() -> CorrectedWords {
      let words = CorrectedWords(file: file, keepsFile: { keeps }, lookup: lookup)
      words.now = { clock }
      return words
    }

    // Learned, counted, most recent first, saved 0600 and read back.
    var words = open()
    precondition(words.words.isEmpty && CorrectedWords.hints.isEmpty)
    await words.learn([piece("后", "候", "这个", "选"), piece("红", "蓝", "", "色")])
    precondition(words.words.map(\.word) == ["候选"] && CorrectedWords.hints == ["候选"])
    clock += 60
    await words.learn([piece("克劳德", "Claude"), piece("后", "候", "", "选")])
    precondition(words.words.map(\.word) == ["候选", "Claude"])
    precondition(words.words[0].count == 2 && words.words[0].lastUsed == clock && words.words[1].count == 1)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    precondition(mode == 0o600)
    precondition(open().words == words.words)
    // The latest spelling of a Latin word wins.
    clock += 60
    await words.learn([piece("CLAUDE", "claude")])
    precondition(words.words.map(\.word) == ["claude", "候选"] && words.words[0].count == 2)

    // At most 200: the oldest leave first.
    for index in 0..<210 {
      clock += 1
      await words.learn([piece("x", "Word\(index)")])
    }
    precondition(words.words.count == CorrectedWords.limit && words.words.first?.word == "Word209")
    precondition(words.words.last?.word == "Word10" && !words.words.contains { $0.word == "claude" })
    precondition(open().words.count == CorrectedWords.limit)

    // Forget one; clear all.
    words.forget("WORD209")
    precondition(words.words.first?.word == "Word208" && open().words.first?.word == "Word208")
    words.clear()
    precondition(words.words.isEmpty && CorrectedWords.hints.isEmpty && !FileManager.default.fileExists(atPath: file.path))

    // A broken file starts empty; bad entries and old extra ones are dropped on reading.
    try Data("{not json".utf8).write(to: file)
    precondition(open().words.isEmpty)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    var saved = (0..<205).map { CorrectedWord(word: "W\($0)", count: 1, lastUsed: Date(timeIntervalSince1970: Double($0))) }
    saved += [CorrectedWord(word: "", count: 1, lastUsed: .now), CorrectedWord(word: "零次", count: 0, lastUsed: .now),
              CorrectedWord(word: "w204", count: 3, lastUsed: .now), CorrectedWord(word: String(repeating: "长", count: 40), count: 1, lastUsed: .now)]
    try encoder.encode(saved).write(to: file)
    let read = open().words
    precondition(read.count == 200 && read.first?.word == "W204" && read.last?.word == "W5")

    // Memory only: nothing written until history may be saved again.
    try FileManager.default.removeItem(at: file)
    keeps = false
    words = open()
    await words.learn([piece("后", "候", "", "选")])
    precondition(words.words.map(\.word) == ["候选"] && !FileManager.default.fileExists(atPath: file.path))
    keeps = true
    words.save()
    precondition(open().words.map(\.word) == ["候选"])
    words.clear()
  }

  /// The coordinator learns from prepare replies, even a dropped one, and clears with the history.
  static func coordinator(_ home: URL) async throws {
    let base = home.appending(component: "corrected-coordinator")
    defer { try? FileManager.default.removeItem(at: base) }
    let store = SettingsStore(base: base)
    let file = store.appSupportDir.appending(component: "corrected-words.json")
    var reply = IMKReply()
    let bridge = IMKBridgeClient(testExchange: { _ in reply })
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: base), testBridge: bridge, testStore: store)
    owner.correctedWords.clear()
    reply.corrections = [piece("克劳德", "Claude", "问", "吧")]
    _ = await bridge.prepare(switchNow: false, switchBack: false)
    for _ in 0..<200 where owner.correctedWords.words.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    precondition(owner.correctedWords.words.map(\.word) == ["Claude"] && FileManager.default.fileExists(atPath: file.path))
    // Too many pieces, or a failed reply: nothing.
    reply.corrections = Array(repeating: piece("克劳德", "Kimi"), count: IMKCorrection.limit + 1)
    _ = await bridge.prepare(switchNow: false, switchBack: false)
    reply = .failure("no_client")
    reply.corrections = [piece("克劳德", "Kimi")]
    _ = await bridge.prepare(switchNow: false, switchBack: false)
    try await Task.sleep(for: .milliseconds(100))
    precondition(owner.correctedWords.words.map(\.word) == ["Claude"])

    // Deleting the saved history deletes the file and keeps the words until quit; clearing it clears both.
    owner.deleteSavedHistory()
    precondition(!FileManager.default.fileExists(atPath: file.path) && owner.correctedWords.words.count == 1)
    owner.correctedWords.save()
    owner.clearHistory()
    precondition(owner.correctedWords.words.isEmpty && !FileManager.default.fileExists(atPath: file.path))

    // Memory-only history keeps the words in memory only.
    owner.updateSettings { $0.persistHistoryToDisk = false }
    reply = IMKReply()
    reply.corrections = [piece("后", "候", "", "选")]
    _ = await bridge.prepare(switchNow: false, switchBack: false)
    try await Task.sleep(for: .milliseconds(100))
    precondition(!FileManager.default.fileExists(atPath: file.path))
    owner.updateSettings { $0.persistHistoryToDisk = true }
    owner.correctedWords.clear()
  }
}
