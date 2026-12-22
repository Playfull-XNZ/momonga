import Foundation

// V2-L1-1: listing and deleting learned words as the companion's list does, in a real 词库.
//   learned SCHEMA DB [TITLE-KEYS SHIYAN-KEYS]   run in a folder with shared, user and log
// The keys are for a 双拼 layout: deleting doesn't depend on them.
// LearnedWords lists and deletes in a session of its own, a piece per turn of the main thread.
// A title typed in pieces and then as a whole is listed; deleting it removes it from the list
// and from first place, and leaves other words and the session in use alone. A missing word
// deletes nothing. Then 50,000 entries are added and the longest wait between pieces is timed.
@main
enum Learned {
  static let api = sharedRimeAPI
  static var session: RimeSessionId = 0

  static func type(_ keys: String) {
    api.clear_composition(session)
    for key in keys.utf8 { _ = api.process_key(session, Int32(key), 0) }
  }

  static func page(_ keys: String) -> [String] {
    type(keys)
    return menu()
  }

  static func menu() -> [String] {
    var context = RimeContext_stdbool.rimeStructInit()
    guard api.get_context(session, &context) else { return [] }
    defer { _ = api.free_context(&context) }
    return (0..<Int(context.menu.num_candidates)).map { String(cString: context.menu.candidates[$0].text) }
  }

  /// Picks each piece in turn from the whole menu, as a person does, and commits the whole.
  static func pick(_ keys: String, _ pieces: [String]) {
    type(keys)
    for piece in pieces {
      var iterator = RimeCandidateListIterator()
      var found: Int?
      if api.candidate_list_begin(session, &iterator) {
        while found == nil && iterator.index < 300 && api.candidate_list_next(&iterator) {
          if String(cString: iterator.candidate.text) == piece { found = Int(iterator.index) }
        }
        api.candidate_list_end(&iterator)
      }
      guard let found, api.select_candidate(session, found) else { fatalError("\(keys) does not offer \(piece)") }
    }
    var commit = RimeCommit.rimeStructInit()
    precondition(api.get_commit(session, &commit), "\(keys) committed nothing")
    _ = api.free_commit(&commit)
  }

  /// Runs the main queue until `start` calls back, and the longest time between its turns.
  static func wait<T>(_ start: (@escaping (T) -> Void) -> Void) -> (T, longest: Double) {
    var result: T?
    var last = Date(), longest = 0.0
    let probe = DispatchSource.makeTimerSource(queue: .main)
    probe.schedule(deadline: .now(), repeating: .milliseconds(1))
    probe.setEventHandler {
      longest = max(longest, Date().timeIntervalSince(last))
      last = Date()
    }
    probe.resume()
    start { result = $0 }
    while result == nil { _ = RunLoop.main.run(mode: .default, before: .distantFuture) }
    probe.cancel()
    return (result!, longest)
  }

  static func list() -> [LearnedEntry] {
    guard let entries = wait({ LearnedWords.list(busy: { false }, done: $0) }).0 else { fatalError("no list") }
    precondition(LearnedWords.sessions.isEmpty)
    return entries
  }

  static func forget(_ entries: [LearnedEntry]) -> Bool {
    let deleted = wait({ LearnedWords.forget(entries, busy: { false }, done: $0) }).0
    precondition(LearnedWords.sessions.isEmpty)
    return deleted
  }

  /// `count` made-up entries in the snapshot format librime merges when it syncs.
  static func fill(_ db: String, _ count: Int) {
    let syllables = ["zhong", "guo", "ren", "min", "shi", "jie", "da", "xiao", "ming", "tian", "hao", "kai",
                     "hui", "li", "wang", "zhang", "chen", "yang", "huang", "zhao", "wu", "zhou", "xu", "sun",
                     "ma", "zhu", "hu", "he", "gao", "lin", "luo", "zheng", "liang", "xie", "song", "tang",
                     "feng", "deng", "cao", "peng", "yuan", "cai", "jiang", "yu", "du", "ye", "cheng", "wei",
                     "su", "lu", "ding", "shen", "yao", "jin", "fu", "an", "ou", "e", "bai", "qian", "nan"]
    var generator = SystemRandomNumberGenerator()
    var lines = "# Rime user dictionary\n#@/db_name\t\(db)\n#@/db_type\tuserdb\n#@/tick\t100\n"
    for index in 0..<count {
      let length = Int.random(in: 1...6, using: &generator)
      let code = (0..<length).map { _ in syllables.randomElement(using: &generator)! }.joined(separator: " ")
      let text = String((0..<length).map { _ in Character(Unicode.Scalar(UInt32(0x4E00 + Int.random(in: 0..<20000, using: &generator)))!) })
      lines += "\(code) \t\(text)\tc=\(index % 4) d=\(Double(index % 7) / 3) t=\(index % 100)\n"
    }
    let folder = FileManager.default.currentDirectoryPath + "/user/sync/fill"
    try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try! lines.write(toFile: folder + "/\(db).userdb.txt", atomically: true, encoding: .utf8)
    precondition(api.sync_user_data())
    api.join_maintenance_thread()
  }

  static func main() {
    let schema = CommandLine.arguments[1], db = CommandLine.arguments[2]
    let folder = FileManager.default.currentDirectoryPath
    var traits = RimeTraits.rimeStructInit()
    traits.setCString(folder + "/shared", to: \.shared_data_dir)
    traits.setCString(folder + "/user", to: \.user_data_dir)
    traits.setCString(folder + "/log", to: \.log_dir)
    traits.setCString("rime.momonga_learned_test", to: \.app_name)
    traits.min_log_level = 2
    api.setup(&traits)
    api.deployer_initialize(&traits)
    api.initialize(&traits)
    precondition(api.deploy(), "deploy")
    session = api.create_session()
    var current = [CChar](repeating: 0, count: 64)
    precondition(api.get_current_schema(session, &current, current.count) && String(cString: current) == schema)
    api.set_option(session, "ascii_mode", false)

    let layout = CommandLine.arguments.count > 4
    let word = "异轨征途", keys = layout ? CommandLine.arguments[3] : "yiguizhengtu"
    let shiyan = layout ? CommandLine.arguments[4] : "shiyan"
    pick(keys, ["异", "轨", "征", "途"])
    for _ in 0..<3 { pick(keys, [word]) }
    for _ in 0..<2 { pick(shiyan, ["试验"]) }
    for _ in 0..<3 { pick(shiyan, ["誓言"]) }
    precondition(page(keys).first == word, "learned: \(page(keys))")
    let before = list()
    let title = before.filter { $0.shown == word }
    precondition(!title.isEmpty && title.allSatisfy { $0.commits >= 1 }, "listed: \(before)")
    precondition(before.allSatisfy { (2...8).contains($0.shown.count) && $0.commits >= 1 }, "listed: \(before)")
    precondition(before.contains { $0.shown == "誓言" } && before.contains { $0.shown == "试验" })

    // Something typed in the session in use stays as it is.
    type("nihao")
    let typing = menu()
    precondition(forget(title))
    precondition(menu() == typing, "the typing changed: \(menu())")
    let after = list()
    precondition(!after.contains { $0.shown == word }, "still listed: \(after)")
    precondition(Set(after) == Set(before.filter { $0.shown != word }), "other entries changed: \(after)")
    precondition(page(keys).first != word, "after deleting: \(page(keys))")
    precondition(Array(page(shiyan).prefix(2)) == ["誓言", "试验"], "others moved: \(page(shiyan))")

    // A word that isn't there deletes nothing.
    precondition(!forget([LearnedEntry(text: word, shown: word, code: "yi gui zheng tu", commits: 3, weight: 0)]))
    precondition(!forget([LearnedEntry(text: "誓言", shown: "誓言", code: "zz", commits: 3, weight: 0)]))
    precondition(Set(list()) == Set(after), "a missing word deleted something")
    print("\(schema): listed \(before.count), \(after.count) after deleting \(word)")

    api.destroy_session(session)
    fill(db, 50_000)
    // V2-REV-6: the two longest steps on the main thread, a session of its own and one letter,
    // while the person's session is open, as it is in the input method. The first session after
    // the fill loads the 词库 again and is timed on its own.
    let cold = Date()
    session = api.create_session()
    let first = Date().timeIntervalSince(cold)
    var created = 0.0, letter = (0.0, "")
    for _ in 0..<3 {
      let start = Date()
      let probe = api.create_session()
      created = max(created, Date().timeIntervalSince(start))
      for key in "abcdefghijklmnopqrstuvwxyz".map(String.init) {
        let start = Date()
        api.set_property(probe, "momonga_learned", key)
        var buffer = [CChar](repeating: 0, count: 1 << 20)
        _ = api.get_property(probe, "momonga_learned_result", &buffer, buffer.count - 1)
        if Date().timeIntervalSince(start) > letter.0 { letter = (Date().timeIntervalSince(start), key) }
      }
      api.destroy_session(probe)
    }
    print(String(format: "%@ with 50,000 more entries: first session %.1f ms, a session of its own %.1f ms, the longest letter (%@) %.1f ms",
                 schema, first * 1000, created * 1000, letter.1, letter.0 * 1000))
    let started = Date()
    let (big, longest) = wait { LearnedWords.list(busy: { false }, done: $0) }
    let entries = big ?? []
    let reply = IMKReply.listing(entries)
    let size = try! JSONEncoder().encode(reply).count
    print(String(format: "%@ with 50,000 more entries: %d listed in %.0f ms, longest wait %.1f ms, reply %d entries, %d bytes",
                 schema, entries.count, Date().timeIntervalSince(started) * 1000, longest * 1000, reply.learned!.count, size))
    precondition(entries.count > 10_000, "listed \(entries.count)")
    precondition(longest < 0.1, "a piece took \(longest) s")
    precondition(size <= IMKSocket.maxFrame && reply.learned!.count > 1000)
    // V2-L1-7: a letter whose entries fill the buffer. librime leaves no NUL at its end, which
    // made reading it trap; now the last byte stays 0 and the line cut off is left out.
    LearnedWords.propertyBuffer = 4096
    let (small, _) = wait { LearnedWords.list(busy: { false }, done: $0) }
    LearnedWords.propertyBuffer = 1 << 20
    let cut = small ?? []
    precondition(!cut.isEmpty && cut.count < entries.count && Set(cut).isSubset(of: Set(entries)), "cut off: \(cut.count)")
    print("\(schema) with a full buffer: \(cut.count) complete entries")
    api.destroy_session(session)
    api.finalize()
  }
}
