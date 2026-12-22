import Foundation

/// The 词典 page's list of learned words, and what dictation gets from it.
enum LearnedTermsTests {
  @MainActor static func run() async throws {
    choosing()
    merging()
    try await model()
    try dictation()
    try engines()
  }

  /// Corrected words as `CorrectedWords` keeps them, most recent first. A file is how it is set.
  @MainActor static func corrected(_ words: [String]) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("corrected-words.json")
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(words.enumerated().map { CorrectedWord(word: $1, count: 1, lastUsed: start - Double($0)) }).write(to: file)
    _ = CorrectedWords(file: file, keepsFile: { false }, lookup: { _ in [:] })
    precondition(CorrectedWords.hints == words)
  }

  /// One list on the page: corrected words first, most recent first, then the ones learned from
  /// typing; a word in both shows once and deletes both; none the dictionary has.
  static func merging() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let corrected = [CorrectedWord(word: "星河长歌", count: 1, lastUsed: start - 60), CorrectedWord(word: "Claude", count: 2, lastUsed: start),
                     CorrectedWord(word: "小飞鼠", count: 1, lastUsed: start - 30)]
    let typed = ["异轨征途", "星河长歌", "momonga"].map { LearnedTerm(word: $0, entries: [entry($0, 3)], commits: 3, weight: -1) }
    let list = LearnedWord.merged(corrected: corrected, typed: typed, handMade: ["小飞鼠", "Momonga"])
    precondition(list.map(\.word) == ["Claude", "星河长歌", "异轨征途"], "\(list.map(\.word))")
    precondition(list.map(\.corrected) == [true, true, false])
    precondition(list[0].typed == nil && list[1].typed?.word == "星河长歌" && list[2].typed?.word == "异轨征途")
    precondition(LearnedWord.merged(corrected: [], typed: [], handMade: []).isEmpty)
  }

  static func entry(_ shown: String, _ commits: Int, _ weight: Double = -5, text: String? = nil) -> LearnedEntry {
    LearnedEntry(text: text ?? shown, shown: shown, code: "x", commits: commits, weight: weight)
  }

  /// V2-L1-3: a made-up dump with every kind of entry the user dictionary holds.
  static func choosing() {
    // What the 词库 has, as its dictionaries list it.
    let dictionary: Set<String> = ["天气", "谢谢", "征途", "火花", "科技", "今天", "下午", "开会", "这个", "问题", "重要",
                                   "我们", "明天", "再说", "飞鼠", "输入法", "星河", "长歌", "云栖", "智能", "林晓", "謝謝"]
    var asked = Set<String>()
    let dump = [
      entry("异轨征途", 4, -3.9),        // a title, typed in pieces once and then whole
      entry("异轨征", 2, -4.6),          // pieces 万象 learned on the way, picked as often or less
      entry("轨征", 2, -4.6),
      entry("轨征途", 1, -5.3),
      entry("林晓棠", 2, -4.7),          // a name: a dictionary word and a single character
      entry("苏沐", 1, -5.4),            // a piece picked whole once
      entry("火花科技", 5, -3.6),        // two dictionary words, picked often
      entry("飞鼠输入法", 2, -4.4),      // two dictionary words, picked twice: not yet
      entry("今天下午开会", 2, -4.3),    // a sentence of dictionary words
      entry("这个问题很重要", 3, -4.0),  // a sentence with a single character in it
      entry("金泰你", 1, -5.0),          // a typing mistake picked once
      entry("天气", 3, -3.9),            // in the 词库
      entry("謝謝", 3, -3.9, text: "謝謝"), // in the built-in pinyin's traditional list
      entry("小飞鼠", 6, -3.0),          // a hand-made word
      entry("你好。", 2, -4.0),          // punctuation
      entry("iPhone", 3, -4.0),          // not Chinese
      entry("蓝鲸灵", 2, -4.1, text: "藍鯨靈"), // stored twice, as the built-in pinyin can
      entry("蓝鲸灵", 1, -4.0, text: "藍鯨灵"),
      entry("一二三四五六七八九", 3, -4.0), // longer than 8 characters
      entry("从未选过", 0, -7.0),        // only ever a piece
    ]
    let chosen = LearnedTerms.choose(dump, handMade: ["小飞鼠", "Momonga"]) { texts in
      asked = texts
      return dictionary.intersection(texts)
    }
    precondition(chosen.map(\.word) == ["火花科技", "异轨征途", "蓝鲸灵", "林晓棠"], "chose \(chosen.map(\.word))")
    let whale = chosen.first { $0.word == "蓝鲸灵" }!
    precondition(whale.commits == 3 && Set(whale.entries.map(\.text)) == ["藍鯨靈", "藍鯨灵"] && whale.weight == -4.0)
    precondition(asked.contains("藍鯨靈") && asked.contains("火花") && !asked.contains("一二三四五六七八九"))
    precondition(LearnedTerms.choose([], handMade: [], listed: { _ in fatalError("nothing to ask") }).isEmpty)
    // A word picked often enough that is made only of dictionary words counts.
    let often = LearnedTerms.choose([entry("飞鼠输入法", 3)], handMade: []) { dictionary.intersection($0) }
    precondition(often.map(\.word) == ["飞鼠输入法"])
    // A piece picked more often than the longer word stays.
    let pieces = LearnedTerms.choose([entry("苏沐晴", 2), entry("苏沐", 3)], handMade: []) { dictionary.intersection($0) }
    precondition(Set(pieces.map(\.word)) == ["苏沐晴", "苏沐"])
    // V2-L1-10: everyday pieces of sentences the dictionary splits badly are not names, picked
    // however often; names with 小, 老, 会 or 能 in them still are.
    let talk = ["我去了", "你好啊", "那行吧", "不太行", "给我看", "上午试验", "与海豚", "一组创意"]
    let names = ["小满读书会", "云栖智能", "老猫同学", "傅砚之"]
    let everyday = LearnedTerms.choose((talk + names).map { entry($0, 5) }, handMade: []) { dictionary.intersection($0) }
    precondition(Set(everyday.map(\.word)) == Set(names), "chose \(everyday.map(\.word))")

    // The built-in pinyin's word list: one word per line, a tab and a weight.
    let list = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try! "謝謝\t48389\n火花\t12\n火\t3\n".write(to: list, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: list) }
    precondition(LearnedTerms.words(["謝謝", "火花", "火花科技"], inWordList: list) == ["謝謝", "火花"])
  }

  /// The list as the page uses it: shown at once, gone at once, hidden when no one answers.
  @MainActor static func model() async throws {
    let saved = LearnedTerms.hints
    defer { LearnedTerms.hints = saved }
    let model = LearnedTermsModel()
    var answer: [LearnedEntry]? = [entry("异轨征途", 3, -3), entry("林晓棠", 2, -4), entry("星河长歌", 2, -5)]
    var deleted = [[LearnedEntry]]()
    var deletes = true
    model.fetch = { answer }
    model.delete = { deleted.append($0); return deletes }
    model.listed = { _ in [] }
    await model.refresh(handMade: [])
    precondition(model.terms.map(\.word) == ["异轨征途", "林晓棠", "星河长歌"] && LearnedTerms.hints == model.terms.map(\.word))

    // Added to the dictionary, a word leaves the list.
    model.handMadeChanged(["林晓棠"])
    precondition(model.terms.map(\.word) == ["异轨征途", "星河长歌"] && LearnedTerms.hints == ["异轨征途", "星河长歌"])

    // Deleted, it is gone at once, and the input method is asked to delete each stored entry.
    answer = [entry("星河长歌", 2, -5)]
    await model.forget([model.terms[0]], handMade: ["林晓棠"])
    precondition(model.terms.map(\.word) == ["星河长歌"] && deleted == [[entry("异轨征途", 3, -3)]])
    precondition(LearnedTerms.hints == ["星河长歌"])

    // When the input method couldn't, the list asks again.
    deletes = false
    answer = [entry("星河长歌", 2, -5)]
    await model.forget(model.terms, handMade: [])
    precondition(model.terms.map(\.word) == ["星河长歌"])

    // Many go in batches the bridge can carry.
    deletes = true
    deleted = []
    let many = (0..<450).map { LearnedTerm(word: "词\($0)", entries: [entry("词\($0)", 2)], commits: 2, weight: 0) }
    await model.forget(many, handMade: [])
    precondition(deleted.map(\.count) == [200, 200, 50])

    // V2-L1-9: deleted while a refresh runs that read the dictionary before the deletion, a
    // word stays out of its result and out of dictation's words. The next refresh reads anew.
    model.delete = { _ in true }
    let before = [entry("异轨征途", 3, -3), entry("星河长歌", 2, -5)]
    model.fetch = { try? await Task.sleep(for: .milliseconds(300)); return before }
    await model.refresh(handMade: [])
    let slow = Task { await model.refresh(handMade: []) }
    try await Task.sleep(for: .milliseconds(50))
    await model.forget(model.terms.filter { $0.word == "异轨征途" }, handMade: [])
    await slow.value
    precondition(model.terms.map(\.word) == ["星河长歌"] && LearnedTerms.hints == ["星河长歌"], "\(model.terms.map(\.word))")
    model.fetch = { answer }
    answer = before
    await model.refresh(handMade: [])
    precondition(model.terms.map(\.word) == ["异轨征途", "星河长歌"], "a later refresh shows what the dictionary has")

    // The 词库's dictionaries are read again only when the entries or the hand-made words change.
    let asks = Counter()
    model.listed = { _ in asks.add(); return [] }
    await model.refresh(handMade: [])
    precondition(asks.value == 0 && model.terms.map(\.word) == ["异轨征途", "星河长歌"])
    await model.refresh(handMade: ["星河长歌"])
    precondition(asks.value == 1 && model.terms.map(\.word) == ["异轨征途"])
    answer = [entry("异轨征途", 4, -3)]
    await model.refresh(handMade: ["星河长歌"])
    precondition(asks.value == 2 && model.terms.first?.commits == 4)

    // No answer: the section hides, dictation keeps the words it had.
    answer = [entry("星河长歌", 2, -5)]
    await model.refresh(handMade: [])
    answer = nil
    await model.refresh(handMade: [])
    precondition(model.terms.isEmpty && LearnedTerms.hints == ["星河长歌"])
  }

  /// V2-L1-4: dictation on this Mac uses the learned words after the hand-made ones; a cloud
  /// service gets them only with both consents.
  @MainActor static func dictation() throws {
    let saved = LearnedTerms.hints
    defer { LearnedTerms.hints = saved }
    defer { try? corrected([]) }
    LearnedTerms.hints = ["异轨征途", "小飞鼠", "星河长歌"]
    try corrected([])
    var s = AppSettings()
    s.personalTerms = ["小飞鼠", "Momonga"]
    precondition(s.hintTerms() == ["小飞鼠", "Momonga", "异轨征途", "星河长歌"])
    precondition(s.hintTerms(limit: 3) == ["小飞鼠", "Momonga", "异轨征途"])
    // Corrected words go between the dictionary and the words learned from typing, each word once.
    try corrected(["Claude", "异轨征途", "MOMONGA"])
    precondition(s.hintTerms() == ["小飞鼠", "Momonga", "Claude", "异轨征途", "星河长歌"])
    try corrected([])
    precondition(s.dictationTerms() == ["小飞鼠", "Momonga"], "the dictionary itself stays hand-made")
    precondition(s.cloudTerms.isEmpty)
    s.allowCloudLearnedWords = true
    precondition(s.cloudTerms.isEmpty, "learned words alone never go")
    s.allowCloudVocabulary = true
    s.allowCloudLearnedWords = false
    precondition(s.cloudTerms == ["小飞鼠", "Momonga"])
    s.allowCloudLearnedWords = true
    precondition(s.cloudTerms == ["小飞鼠", "Momonga", "异轨征途", "星河长歌"])
    precondition(s.connectionProbe.cloudTerms.isEmpty)
    // A consent revoked during a recording covers them too.
    var consent = DictationConsent()
    let atStart = consent
    consent.revoke(vocabulary: true, polish: false)
    precondition(atStart.applying(to: s).cloudTerms.isEmpty)
    // The local model's and the cloud polish's instructions.
    s.llmProvider = .appleIntelligence
    s.polishMode = .light
    precondition(s.effectiveSystemPrompt().contains("异轨征途"))
    // Saved, the consent stays; it starts off.
    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
    precondition(decoded.allowCloudLearnedWords && !AppSettings().allowCloudLearnedWords)
  }

  /// V2-L1-6: what each engine gets from the three sources, with and without consent, in order,
  /// without duplicates and within its own limit.
  @MainActor static func engines() throws {
    let saved = LearnedTerms.hints
    defer { LearnedTerms.hints = saved }
    defer { try? corrected([]) }
    let own = (1...30).map { "手写\($0)词" }, fixed = (1...30).map { "改正\($0)词" }, typed = (1...30).map { "打字\($0)词" }
    // Duplicates across sources count once, where they first come.
    try corrected(fixed + [own[0]])
    LearnedTerms.hints = [fixed[0]] + typed
    var s = AppSettings()
    s.personalTerms = own
    s.dictationEnabled = true
    let all = own + fixed + typed
    // Local engines: Qwen and Apple take 100, the local cleanup 100, Apple Intelligence's prompt 30.
    precondition(s.hintTerms(limit: 100) == all && s.hintTerms(limit: 30) == own)
    precondition(Set(all).count == all.count)
    // Cloud: nothing without the first consent, the dictionary alone without the second.
    precondition(s.cloudTerms.isEmpty)
    s.allowCloudVocabulary = true
    precondition(s.cloudTerms == own)
    s.allowCloudLearnedWords = true
    precondition(s.cloudTerms == all)

    func has(_ data: Data, _ word: String) -> Bool { data.range(of: Data(word.utf8)) != nil }
    for consent in [false, true] {
      s.allowCloudLearnedWords = consent
      // 豆包 takes 50 hotwords: the 30 hand-made, then 20 corrected with consent.
      s.asrProvider = .doubao
      s.normalizeProviders()
      let frame = try DoubaoASRSession(settings: s, credential: { _ in "mock" }).buildFullClientRequestFrame()
      precondition(has(frame, own[29]) && has(frame, fixed[19]) == consent && !has(frame, fixed[20]) && !has(frame, typed[0]))
      // OpenAI-compatible services and 百炼 take 40: then 10 corrected with consent.
      s.asrProvider = .openAICompatible
      for preset in [OpenAIASRPreset.groq, .dashscope] {
        s.openAIASRPreset = preset
        s.openAIASRBaseURL = "https://asr.example.test/v1"
        let asr = OpenAICompatibleASRSession(settings: s, credential: { _ in "mock" })
        let body = preset == .dashscope ? try asr.buildDashScopeChatAudioBody(wavData: Data([0]), model: "mock")
          : asr.buildMultipartBody(wavData: Data([0]), model: "mock", boundary: "mock")
        precondition(has(body, own[29]) && has(body, fixed[9]) == consent && !has(body, fixed[10]) && !has(body, typed[0]))
      }
    }
    // A cloud cleanup prompt takes 100: all of them with consent, the dictionary alone without.
    s.llmProvider = .deepseek
    s.polishMode = .light
    s.allowCloudLearnedWords = true
    precondition(s.effectiveSystemPrompt().contains(typed[29]))
    s.allowCloudLearnedWords = false
    precondition(!s.effectiveSystemPrompt().contains(fixed[0]) && s.effectiveSystemPrompt().contains(own[29]))

    // 豆包 takes words or earlier text, never both: learned words alone, with no hand-made ones,
    // still count as words, so the earlier text stays home.
    s.personalTerms = []
    s.allowCloudLearnedWords = true
    s.allowCursorContext = true
    s.asrProvider = .doubao
    s.normalizeProviders()
    precondition(s.cloudTerms.first == fixed[0] && !s.speechTakesContext && s.speechContext("前文") == nil)
    let words = try DoubaoASRSession(settings: s, credential: { _ in "mock" }).buildFullClientRequestFrame()
    precondition(has(words, fixed[0]))
  }
}

/// Counts calls from any thread.
private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  var value: Int { lock.withLock { count } }
  func add() { lock.withLock { count += 1 } }
}
