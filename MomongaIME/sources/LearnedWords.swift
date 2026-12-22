import Foundation

/// Deleting a word the user dictionary learned. ⌃⇧⌫ on a candidate uses it. A list of learned
/// words in the companion can reach it through the input method: type the word's keys in a
/// session of its own and forget the candidate with the word's text.
enum LearnedWords {
  /// Deletes the candidate at `index` of the session's menu from the user dictionary.
  /// false: there is no such candidate.
  ///
  /// In 万象 and 雾凇, Momonga's filter (`lua/momonga_filter.lua`) also
  /// keeps the word off first place until it is picked again: librime learns pieces of a word,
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
