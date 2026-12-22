import Foundation

// V2-E1-3: deleting a learned word with LearnedWords.forget, as ⌃⇧⌫ does, in a real 词库.
//   forget SCHEMA [model] [traditional]   run in a folder with shared, user and log
// The word is learned the way a person types it, in pieces, so librime also learns pieces such
// as 「异轨征」. With `model` (长句增强) a plain deletion leaves the word first, put together
// again from them; after forget it isn't first until it is picked again, and the pieces stay.
// Deleting one word leaves the word that comes first after it. With `traditional` the words
// are deleted while 繁体字 shows them, and stay off first place in both forms. The list of
// deleted words holds hashes, never the words.
@main
enum Forget {
  static let api = sharedRimeAPI
  static var session: RimeSessionId = 0

  static func type(_ keys: String) {
    api.clear_composition(session)
    for key in keys.utf8 { _ = api.process_key(session, Int32(key), 0) }
  }

  /// The candidates for the whole input, in order, from the first page.
  static func page(_ keys: String) -> [String] {
    type(keys)
    var context = RimeContext_stdbool.rimeStructInit()
    guard api.get_context(session, &context) else { return [] }
    defer { _ = api.free_context(&context) }
    return (0..<Int(context.menu.num_candidates)).map { String(cString: context.menu.candidates[$0].text) }
  }

  static func index(of text: String, _ keys: String) -> Int {
    guard let index = page(keys).firstIndex(of: text) else { fatalError("\(keys) does not offer \(text)") }
    return index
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

  static func main() {
    let options = CommandLine.arguments.dropFirst()
    let schema = options.first!, model = options.contains("model"), traditional = options.contains("traditional")
    let folder = FileManager.default.currentDirectoryPath
    var traits = RimeTraits.rimeStructInit()
    traits.setCString(folder + "/shared", to: \.shared_data_dir)
    traits.setCString(folder + "/user", to: \.user_data_dir)
    traits.setCString(folder + "/log", to: \.log_dir)
    traits.setCString("rime.momonga_forget_test", to: \.app_name)
    traits.min_log_level = 2
    api.setup(&traits)
    api.deployer_initialize(&traits)
    api.initialize(&traits)
    precondition(api.deploy(), "deploy")
    session = api.create_session()
    var current = [CChar](repeating: 0, count: 64)
    precondition(api.get_current_schema(session, &current, current.count) && String(cString: current) == schema)
    api.set_option(session, "ascii_mode", false)
    defer { api.destroy_session(session); api.finalize() }
    // 繁体字, as Momonga switches it on in each 词库.
    func traditionalShown(_ on: Bool) {
      if schema == "wanxiang" {
        api.set_option(session, "s2s", !on)
        api.set_option(session, "s2t", on)
      } else {
        api.set_option(session, "traditionalization", on)
      }
    }
    let list = URL(fileURLWithPath: folder + "/user/momonga_forgotten.list")
    func listed() -> String { (try? String(contentsOf: list, encoding: .utf8)) ?? "" }

    let word = "异轨征途", keys = "yiguizhengtu"
    let wanxiang = schema == "wanxiang"
    pick(keys, ["异", "轨", "征", "途"])
    if wanxiang {
      pick(keys, ["异轨", "征途"])
      pick("yiguizheng", ["异", "轨征"])
    }
    pick(keys, [word])
    precondition(page(keys).first == word && (!wanxiang || page("yiguizheng").first == "异轨征"), "learned: \(page(keys))")
    if model {
      // What ⌃⇧⌫ did before: librime deletes the word, and its pieces put it first again.
      _ = page(keys)
      precondition(api.delete_candidate(session, 0))
      precondition(page(keys).first == word, "a plain deletion moved it: \(page(keys))")
    }
    traditionalShown(traditional)
    let shown = page(keys).first!
    precondition(traditional == (shown != word), "shown as \(shown)")
    precondition(LearnedWords.forget(session: session, index: 0))
    let after = page(keys)
    precondition(after.first != shown, "after forget: \(after)")
    traditionalShown(!traditional)
    precondition(page(keys).first.map { $0 != word && $0 != shown } == true, "in the other form: \(page(keys))")
    traditionalShown(false)
    // The pieces and other words stay.
    precondition((!wanxiang || page("yiguizheng").first == "异轨征") && page("zhengtu").first == "征途")
    print("\(keys) after forget: \(after.joined(separator: " "))")
    // One line, a hash: the list doesn't show the word.
    let line = listed()
    precondition(line.count == 17 && line.dropLast().allSatisfy(\.isHexDigit) && line.hasSuffix("\n"), "list: \(line)")
    // Forgetting it again, where it is still offered, adds no second line.
    traditionalShown(traditional)
    if let again = page(keys).firstIndex(of: shown) {
      precondition(LearnedWords.forget(session: session, index: again))
      precondition(listed() == line && page(keys).first != shown)
    }
    traditionalShown(false)
    // Typed again and picked, it is learned again, comes first in both forms and leaves the
    // list. Where it is no candidate of its own any more, it is picked in pieces.
    pick(keys, page(keys).contains(word) ? [word] : wanxiang ? ["异轨征", "途"] : ["异", "轨", "征途"])
    precondition(page(keys).first == word, "picked again: \(page(keys))")
    precondition(!FileManager.default.fileExists(atPath: list.path), "still listed: \(listed())")
    traditionalShown(traditional)
    precondition(page(keys).first == shown)

    // 万象's auto_phrase also heard each deletion and deleted the word that came first next.
    // 誓言 is the same in both forms.
    traditionalShown(false)
    pick("shiyan", ["试验"])
    pick("shiyan", ["试验"])
    for _ in 0..<3 { pick("shiyan", ["誓言"]) }
    traditionalShown(traditional)
    let learned = Array(page("shiyan").prefix(2))
    precondition(learned.first == "誓言" && traditional == (learned[1] != "试验"), "learned: \(page("shiyan"))")
    precondition(LearnedWords.forget(session: session, index: 0))
    precondition(page("shiyan").first == learned[1], "\(learned[1]) was deleted too: \(page("shiyan"))")
    traditionalShown(!traditional)
    precondition(page("shiyan").first != "誓言", "in the other form: \(page("shiyan"))")
  }
}
