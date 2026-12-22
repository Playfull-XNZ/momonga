import Foundation

/// Deleting a word the user dictionary learned. ⌃⇧⌫ on a candidate uses it. A list of learned
/// words in the companion can reach it through the input method: type the word's keys in a
/// session of its own and forget the candidate with the word's text.
enum LearnedWords {
  /// Deletes the candidate at `index` of the session's menu from the user dictionary.
  /// false: there is no such candidate.
  ///
  /// Momonga's filter (`lua/momonga_filter.lua` in the Rime folder, from the companion's
  /// `MomongaFilter`) also keeps the word off first place until it is picked again: librime learns pieces of a word,
  /// such as 「异轨征」 for 「异轨征途」, and with 长句增强 the sentence maker put the word first
  /// again from them. The pieces stay, since some are words the person uses. The filter notes
  /// the word, as a hash of the 词库's own text, when this property names its index.
  static func forget(session: RimeSessionId, index: Int, api: RimeApi_stdbool = sharedRimeAPI) -> Bool {
    var iterator = RimeCandidateListIterator()
    guard api.candidate_list_from_index(session, &iterator, Int32(index)) else { return false }
    let exists = api.candidate_list_next(&iterator)
    api.candidate_list_end(&iterator)
    guard exists else { return false }
    api.set_property(session, "momonga_forget", String(index))
    defer { api.set_property(session, "momonga_forget", "") }
    return api.delete_candidate(session, index)
  }
}

/// The companion's list of learned words. Both run in a session of their own, never one in use,
/// on the main thread a piece at a time, so a key typed meanwhile waits a few milliseconds at
/// most. Momonga's filter (`MomongaFilter` in the companion) reads the user dictionary for them.
/// Listing writes nothing anywhere; deleting changes only what `forget` changes.
extension LearnedWords {
  /// Sessions of these operations. The input method ignores their notifications, which would
  /// otherwise show their state as the user's.
  private(set) static var sessions = Set<RimeSessionId>()

  /// Codes start with a letter: this reads the user dictionary in 26 pieces.
  private static let letters = "abcdefghijklmnopqrstuvwxyz".map(String.init)

  /// The entries picked as a whole at least once. nil: librime is busy or doesn't answer.
  static func list(api: RimeApi_stdbool = sharedRimeAPI, busy: @escaping () -> Bool,
                   done: @escaping ([LearnedEntry]?) -> Void) {
    guard let session = open(api, busy: busy) else { return done(nil) }
    var found = [LearnedEntry]()
    func step(_ index: Int) {
      guard !busy(), api.find_session(session) else { return close(api, session, done(nil)) }
      guard index < letters.count else { return close(api, session, done(found)) }
      api.set_property(session, "momonga_learned", letters[index])
      found += entries(in: property(api, session, "momonga_learned_result"))
      DispatchQueue.main.async { step(index + 1) }
    }
    step(0)
  }

  /// Deletes each entry with `forget`, one per turn of the main thread. false: one or more
  /// weren't there or weren't deleted.
  static func forget(_ entries: [LearnedEntry], api: RimeApi_stdbool = sharedRimeAPI,
                     busy: @escaping () -> Bool, done: @escaping (Bool) -> Void) {
    guard let session = open(api, busy: busy) else { return done(false) }
    var allDeleted = true
    func step(_ index: Int) {
      guard !busy(), api.find_session(session) else { return close(api, session, done(false)) }
      guard index < entries.count else { return close(api, session, done(allDeleted)) }
      allDeleted = forget(entries[index], session: session, api: api) && allDeleted
      DispatchQueue.main.async { step(index + 1) }
    }
    step(0)
  }

  /// The filter puts the entry first in the session's next menu, from any input.
  private static func forget(_ entry: LearnedEntry, session: RimeSessionId, api: RimeApi_stdbool) -> Bool {
    defer {
      api.set_property(session, "momonga_learned_target", "")
      api.clear_composition(session)
    }
    guard !entry.code.contains("\t"), !entry.text.contains("\t") else { return false }
    api.set_property(session, "momonga_learned_target", entry.code + "\t" + entry.text)
    guard property(api, session, "momonga_learned_found") == "1" else { return false }
    let letter = entry.code.first { $0.isASCII && $0.isLetter }.map { String($0).lowercased() } ?? "a"
    guard api.set_input(session, letter) else { return false }
    var iterator = RimeCandidateListIterator()
    guard api.candidate_list_begin(session, &iterator) else { return false }
    let first = api.candidate_list_next(&iterator) ? iterator.candidate.text.map { String(cString: $0) } : nil
    api.candidate_list_end(&iterator)
    guard first == entry.text || first == entry.shown else { return false }
    return forget(session: session, index: 0, api: api)
  }

  private static func open(_ api: RimeApi_stdbool, busy: () -> Bool) -> RimeSessionId? {
    guard !busy() else { return nil }
    let session = api.create_session()
    guard session != 0 else { return nil }
    sessions.insert(session)
    return session
  }

  private static func close(_ api: RimeApi_stdbool, _ session: RimeSessionId, _ result: @autoclosure () -> Void) {
    _ = api.destroy_session(session)
    sessions.remove(session)
    result()
  }

  /// Room for one letter's entries. A var for tests.
  static var propertyBuffer = 1 << 20

  /// librime copies with strncpy: a value that fills the buffer has no NUL at its end, so the
  /// last byte stays out of reach and stays 0.
  private static func property(_ api: RimeApi_stdbool, _ session: RimeSessionId, _ name: String) -> String {
    var buffer = [CChar](repeating: 0, count: propertyBuffer)
    guard api.get_property(session, name, &buffer, buffer.count - 1) else { return "" }
    return String(cString: buffer)
  }

  /// The filter's lines: text, text as shown, code, times picked whole, weight. A line cut off
  /// at the end of a full buffer is left out.
  static func entries(in result: String) -> [LearnedEntry] {
    // Every line the filter writes ends with a line break; one without was cut off.
    let complete = result.lastIndex(of: "\n").map { result[...$0] } ?? ""
    return complete.split(separator: "\n").compactMap { line in
      let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard fields.count == 5, let commits = Int(fields[3]), let weight = Double(fields[4]) else { return nil }
      return LearnedEntry(text: String(fields[0]), shown: String(fields[1]), code: String(fields[2]),
                          commits: commits, weight: weight)
    }
  }
}
