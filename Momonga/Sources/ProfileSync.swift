import CryptoKit
import Foundation

/// The caller holds the local Rime write lock for both exchange and acknowledgement.
/// Only the sparse changes travel. The observation journal stays on this Mac.
struct ProfileSync {
  struct Conflict: Equatable, Sendable {
    let key: String
    let values: [String]
    fileprivate var revision: Data

    init(key: String, values: [String], revision: Data = Data()) {
      self.key = key
      self.values = values
      self.revision = revision
    }
  }

  struct Choice: Sendable {
    let conflict: Conflict
    let value: String
  }

  struct Plan: Sendable {
    let snapshot: RimeSettingsSnapshot
    let terms: [String]
    let conflicts: [Conflict]
    fileprivate let journalDigest: Data
  }

  private struct Journal: Codable, Equatable {
    var device = UUID().uuidString
    var previous: [String: String] = [:]
    var termKeys = AppSettings.defaultPersonalTerms.map(termKey).sorted()
    var changes = ProfileMerge()

    mutating func observe(_ settings: [String: String], _ keys: [String]) {
      // Keep observations for inactive schemes. Switching back to one must
      // not turn unchanged local settings into fresh edits.
      previous.merge(settings, uniquingKeysWith: { _, next in next })
      termKeys = keys.sorted()
    }
  }

  private static func hash(_ text: String) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var hex = [UInt8]()
    hex.reserveCapacity(64)
    for byte in SHA256.hash(data: Data(text.utf8)) {
      hex.append(digits[Int(byte >> 4)])
      hex.append(digits[Int(byte & 15)])
    }
    return String(decoding: hex, as: UTF8.self)
  }

  private static func termKey(_ text: String) -> String {
    "term:" + hash(text.precomposedStringWithCanonicalMapping)
  }

  private static func validKey(_ key: String) -> Bool {
    key.hasPrefix("term:") && key.utf8.count == 69 &&
      key.utf8.dropFirst(5).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func validTerm(_ text: String) -> Bool {
    !text.isEmpty && text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
      !text.contains(where: \.isNewline) && !text.utf8.contains(where: { $0 < 32 || $0 == 127 })
  }

  private static func encoded(_ object: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(object)
  }

  private static func validate(_ state: ProfileMerge) throws {
    try state.validate()
    for key in state.keys {
      let values = state.values(key)
      if key.hasPrefix("term:") {
        guard validKey(key), values.allSatisfy({ validTerm($0) && termKey($0) == key }) else {
          throw ProfileFiles.Issue.invalid
        }
      } else {
        for value in values { _ = try ProfilePreferences.applying([key: value], to: RimeSettingsSnapshot()) }
      }
    }
  }

  // The version vectors must contain only anonymous replica IDs. A choice is
  // bound to the exact writes for one key, independent of unrelated changes.
  private static func revisions(_ data: Data) throws -> [String: Data] {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], object.count == 2,
          let settings = object["settings"] as? [String: [String: Any]],
          let terms = object["terms"] as? [String: [String: Any]] else { throw ProfileFiles.Issue.invalid }
    func valid(_ id: String) -> Bool { UUID(uuidString: id)?.uuidString == id }
    var result: [String: Data] = [:]
    for (key, versions) in settings {
      guard versions.keys.allSatisfy(valid) else { throw ProfileFiles.Issue.invalid }
      if versions.count > 1 {
        let bytes = try JSONSerialization.data(withJSONObject: versions, options: [.sortedKeys])
        result[key] = Data(SHA256.hash(data: bytes))
      }
    }
    for term in terms.values {
      guard let deletions = term["deletions"] as? [String: Any], deletions.keys.allSatisfy(valid)
      else { throw ProfileFiles.Issue.invalid }
    }
    return result
  }

  private static func journalURL(_ root: URL, _ folder: URL) -> URL {
    root.appendingPathComponent(".momonga-profile-" + hash(folder.path) + ".json")
  }

  private static func readJournal(_ file: URL) throws -> (Journal, Data?) {
    let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else {
      if errno == ENOENT { return (Journal(), nil) }
      throw CocoaError(.fileReadNoPermission)
    }
    let input = FileHandle(fileDescriptor: fd)
    defer { try? input.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
          info.st_size <= 12 * 1024 * 1024,
          let data = try input.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size
    else { throw ProfileFiles.Issue.invalid }
    let journal = try JSONDecoder().decode(Journal.self, from: data)
    guard UUID(uuidString: journal.device)?.uuidString == journal.device,
          journal.termKeys.allSatisfy(validKey) else { throw ProfileFiles.Issue.invalid }
    _ = try ProfilePreferences.applying(journal.previous, to: RimeSettingsSnapshot())
    try validate(journal.changes)
    return (journal, data)
  }

  static func exchange(root: URL, folder: URL, snapshot: RimeSettingsSnapshot, defaults: RimeSettingsSnapshot,
                       terms: [String], choice: Choice? = nil) throws -> Plan {
    let file = journalURL(root, folder)
    let (prior, existing) = try readJournal(file)
    var journal = prior
    let current = ProfilePreferences.values(snapshot)
    let baseline = ProfilePreferences.values(defaults)
    // Record differences before joining the other replicas. Otherwise edits
    // made while disconnected would appear to supersede unseen changes.
    for (key, value) in current where value != (prior.previous[key] ?? baseline[key]) {
      let known = prior.changes.values(key)
      if known.count <= 1 && known != [value] {
        try journal.changes.edit(key, value: value, device: journal.device)
      }
    }
    // Multiline notes from earlier dictionaries stay local and cannot block other changes.
    let shareable = terms.filter(validTerm)
    let order = shareable.map(termKey)
    let local = Dictionary(zip(order, shareable), uniquingKeysWith: { first, _ in first })
    let previousKeys = Set(prior.termKeys)
    let knownKeys = prior.changes.keys
    for (key, value) in local where !previousKeys.contains(key) && prior.changes.values(key) != [value] {
      try journal.changes.edit(key, value: value, device: journal.device)
    }
    for key in previousKeys where local[key] == nil {
      if knownKeys.contains(key) && prior.changes.values(key).isEmpty { continue }
      try journal.changes.edit(key, value: nil, device: journal.device)
    }
    journal.observe(current, Array(local.keys))

    let files = ProfileFiles(folder: folder)
    let documents = try files.read()
    // Replicas converge on identical documents. Decode each distinct state
    // once rather than paying for every word on every Mac on each idle pass.
    let knownDocument = try encoded(prior.changes)
    for data in Set(documents.values) where data != knownDocument {
      let peer = try JSONDecoder().decode(ProfileMerge.self, from: data)
      try validate(peer)
      _ = try revisions(data)
      try journal.changes.merge(peer)
    }

    var output = journal.changes == prior.changes ? knownDocument : try encoded(journal.changes)
    let stamps = try revisions(output)
    var conflicts = [Conflict]()
    var resolved = [String: String]()
    var vocabulary = local
    for key in journal.changes.keys.sorted() {
      let candidates = journal.changes.values(key)
      if key.hasPrefix("term:") {
        vocabulary[key] = candidates.first
      } else if current[key] != nil {
        if candidates.count == 1 {
          resolved[key] = candidates[0]
        } else {
          guard let revision = stamps[key] else { throw ProfileFiles.Issue.invalid }
          let conflict = Conflict(key: key, values: candidates, revision: revision)
          if let choice, choice.conflict == conflict, candidates.contains(choice.value) {
            try journal.changes.edit(key, value: choice.value, device: journal.device)
            output = try encoded(journal.changes)
            resolved[key] = choice.value
          } else {
            conflicts.append(conflict)
          }
        }
      }
    }
    let result = try ProfilePreferences.applying(resolved, to: snapshot)
    var words = terms.compactMap { text in
      validTerm(text) ? vocabulary.removeValue(forKey: termKey(text)) : text
    }
    words.append(contentsOf: vocabulary.values.sorted())
    guard output.count <= 4 * 1024 * 1024 else { throw ProfileFiles.Issue.limit }
    let bytes = try (journal == prior ? existing : nil) ?? encoded(journal)
    // Preserve the writer's clock before publishing, including failed writes.
    // A retry can then reuse this exact version without inventing another edit.
    if existing != bytes { try bytes.write(to: file, options: .atomic) }
    if documents[journal.device] != output { try files.write(output, device: journal.device) }
    return Plan(snapshot: result, terms: words, conflicts: conflicts,
                journalDigest: Data(SHA256.hash(data: bytes)))
  }

  /// Called only after the caller has successfully applied both parts.
  static func acknowledge(_ plan: Plan, root: URL, folder: URL) throws {
    let file = journalURL(root, folder)
    let (prior, data) = try readJournal(file)
    guard let data, Data(SHA256.hash(data: data)) == plan.journalDigest else { throw ProfileFiles.Issue.conflict }
    var journal = prior
    journal.observe(ProfilePreferences.values(plan.snapshot), plan.terms.filter(validTerm).map(termKey))
    if journal != prior { try encoded(journal).write(to: file, options: .atomic) }
  }
}
