import CryptoKit
import Foundation

/// The caller holds the local Rime write lock for exchange, acknowledgement and
/// keepLocal. Only the sparse changes travel. The observation journal stays on this Mac.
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

  /// A Mac that agreed to sync with this folder, from the note it keeps there.
  struct Mac: Equatable, Sendable {
    let device: String
    let name: String
    let agreed: Date?
    let seen: Date?
    let isThisMac: Bool
  }

  /// Written next to this Mac's document so other Macs can name it.
  struct Identity: Equatable, Sendable {
    let name: String
    let agreed: Date
  }

  /// What one exchange did. Counts only, never words or values.
  struct Report: Equatable, Sendable {
    var device = ""
    /// Other Macs' files that could not be read this time. The rest was merged.
    var unreadable = 0
    /// Other Macs' files that are still downloading.
    var downloading = 0
    /// Damaged entries left out of other Macs' files.
    var damaged = 0
    /// Settings from other versions that this Mac keeps in the folder but cannot use.
    var unsupported = 0
    /// This Mac shared an ID with another Mac and now uses a new one.
    var renewedIdentity = false
    /// The local record was unreadable and was started again.
    var rebuiltRecord = false
    /// False while this Mac's own file is still downloading. It is written next time.
    var published = true
    var macs: [Mac] = []
    /// Documents without a note: Macs on 1.x, or IDs a Mac no longer uses.
    var unnamed = 0
    var lastSuccess: Date?
  }

  struct Plan: Sendable {
    let snapshot: RimeSettingsSnapshot
    let terms: [String]
    let conflicts: [Conflict]
    let report: Report
    fileprivate let journalDigest: Data
    fileprivate let offered: [String: Data]
    fileprivate let wanted: [String: String]
  }

  private static let dictionary = "terms"

  private struct Journal: Codable, Equatable {
    var device = UUID().uuidString
    var previous: [String: String] = [:]
    var termKeys = AppSettings.defaultPersonalTerms.map(termKey).sorted()
    var changes = ProfileMerge()
    // Added in 2.0. Optional so that either version reads the other's journal.
    /// Ties the record to this Mac, to notice a copy on another Mac.
    var machine: String?
    /// Keys where this Mac keeps its own value until the shared state changes, with that state's revision.
    var held: [String: String]?
    /// Keys whose next local value is taken as this Mac's own without being shared.
    var keepLocal: [String]?
    var synced: Date?

    mutating func observe(_ settings: [String: String], _ keys: [String]) {
      // Keep observations for inactive schemes. Switching back to one must
      // not turn unchanged local settings into fresh edits.
      previous.merge(settings, uniquingKeysWith: { _, next in next })
      termKeys = keys.sorted()
    }

    mutating func renew() {
      device = UUID().uuidString
      machine = nil
    }
  }

  private static func hex(_ data: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var hex = [UInt8]()
    for byte in data {
      hex.append(digits[Int(byte >> 4)])
      hex.append(digits[Int(byte & 15)])
    }
    return String(decoding: hex, as: UTF8.self)
  }

  private static func hash(_ text: String) -> String { hex(SHA256.hash(data: Data(text.utf8))) }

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

  private static func validDevice(_ id: String) -> Bool { UUID(uuidString: id)?.uuidString == id }

  private static func encoded(_ object: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(object)
  }

  /// Keeps settings this version does not know, so newer Macs still see them.
  /// Drops only entries that are damaged.
  @discardableResult
  private static func sanitize(_ state: inout ProfileMerge) -> Int {
    state.sanitize(devices: validDevice) { key, values in
      guard key.hasPrefix("term:") else { return !key.contains("\n") && values.allSatisfy { !$0.isEmpty } }
      return validKey(key) && values.allSatisfy { validTerm($0) && termKey($0) == key }
    }.count
  }

  /// The hardware ID never leaves this Mac. Only a hash tied to the record is stored.
  static func hostIdentity() -> String? {
    var id = [UInt8](repeating: 0, count: 16)
    var wait = timespec(tv_sec: 1, tv_nsec: 0)
    guard gethostuuid(&id, &wait) == 0, id.contains(where: { $0 != 0 }) else { return nil }
    return hex(id)
  }

  private static func fingerprint(_ device: String, _ host: String) -> String { hash(device + "\n" + host) }

  private static func journalURL(_ root: URL, _ folder: URL) -> URL {
    root.appendingPathComponent(".momonga-profile-" + hash(folder.path) + ".json")
  }

  private static func readBytes(_ file: URL) throws -> Data? {
    let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else {
      if errno == ENOENT { return nil }
      throw CocoaError(.fileReadNoPermission)
    }
    let input = FileHandle(fileDescriptor: fd)
    defer { try? input.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
          info.st_size <= 12 * 1024 * 1024,
          let data = try input.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size
    else { throw ProfileFiles.Issue.invalid }
    return data
  }

  private static func decodeJournal(_ data: Data) -> Journal? {
    guard var journal = try? JSONDecoder().decode(Journal.self, from: data), validDevice(journal.device),
          journal.termKeys.allSatisfy(validKey) else { return nil }
    sanitize(&journal.changes)
    return journal
  }

  private static func readJournal(_ file: URL) throws -> (Journal, Data?) {
    guard let data = try readBytes(file) else { return (Journal(), nil) }
    guard let journal = decodeJournal(data) else { throw ProfileFiles.Issue.damaged }
    return (journal, data)
  }

  /// An unreadable record is set aside and started again. Local values are then
  /// compared with the defaults, so nothing on this Mac is lost or overwritten.
  private static func loadJournal(_ file: URL) throws -> (Journal, Data?, rebuilt: Bool) {
    guard let data = try readBytes(file) else { return (Journal(), nil, false) }
    if let journal = decodeJournal(data) { return (journal, data, false) }
    let aside = file.appendingPathExtension("damaged")
    try? FileManager.default.removeItem(at: aside)
    try FileManager.default.moveItem(at: file, to: aside)
    return (Journal(), nil, true)
  }

  private static func write(_ journal: Journal, to file: URL) throws -> Data {
    let bytes = try encoded(journal)
    try bytes.write(to: file, options: .atomic)
    return bytes
  }

  private struct Note: Codable, Equatable {
    let name: String
    let agreed: Date
    let seen: Date
  }

  private static func noteCoders() -> (JSONEncoder, JSONDecoder) {
    let encoder = JSONEncoder(), decoder = JSONDecoder()
    encoder.outputFormatting = [.sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    decoder.dateDecodingStrategy = .iso8601
    return (encoder, decoder)
  }

  static func exchange(root: URL, folder: URL, snapshot: RimeSettingsSnapshot, defaults: RimeSettingsSnapshot,
                       terms: [String], choice: Choice? = nil, identity: Identity? = nil,
                       host: String? = hostIdentity(), now: Date = Date()) throws -> Plan {
    let file = journalURL(root, folder)
    let (prior, existing, rebuilt) = try loadJournal(file)
    var journal = prior
    var report = Report()
    report.rebuiltRecord = rebuilt
    // Migration Assistant or a cloned disk copies the record to another Mac.
    if let host, let machine = journal.machine, machine != fingerprint(journal.device, host) {
      journal.renew()
      report.renewedIdentity = true
    }

    let files = ProfileFiles(folder: folder)
    let contents = try files.read()
    // Only this Mac writes its document, so it can never hold anything this Mac
    // has not seen. If it does, or the provider kept two versions of it, another
    // Mac is writing with the same ID.
    if !report.renewedIdentity {
      var own: ProfileMerge?
      if let data = contents.documents[journal.device], var state = try? JSONDecoder().decode(ProfileMerge.self, from: data) {
        sanitize(&state)
        own = state
      }
      var known = prior.changes
      if contents.problems[journal.device] == .conflict || (own.map { (try? known.merge($0)) != nil && known != prior.changes } ?? false) {
        journal.renew()
        report.renewedIdentity = true
      }
    }
    if let host { journal.machine = fingerprint(journal.device, host) }
    report.device = journal.device

    let stamp = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
    let current = ProfilePreferences.values(snapshot)
    let baseline = ProfilePreferences.values(defaults)
    var keep = Set(journal.keepLocal ?? [])
    var adopted = [String]()
    // Record differences before joining the other replicas. Otherwise edits
    // made while disconnected would appear to supersede unseen changes.
    for (key, value) in current.sorted(by: { $0.key < $1.key }) where value != (prior.previous[key] ?? baseline[key]) {
      if keep.contains(key) { adopted.append(key); continue }
      // A change made here while a conflict is open is this Mac's choice.
      if prior.changes.values(key) != [value] {
        try journal.changes.edit(key, value: value, device: journal.device, time: stamp)
      }
    }
    adopted.append(contentsOf: current.keys.filter { keep.contains($0) && !adopted.contains($0) })
    // Multiline notes from earlier dictionaries stay local and cannot block other changes.
    let shareable = terms.filter(validTerm)
    let order = shareable.map(termKey)
    let local = Dictionary(zip(order, shareable), uniquingKeysWith: { first, _ in first })
    let keepWords = keep.contains(dictionary)
    if !keepWords {
      let previousKeys = Set(prior.termKeys)
      let knownKeys = prior.changes.keys
      for (key, value) in local.sorted(by: { $0.key < $1.key })
      where !previousKeys.contains(key) && prior.changes.values(key) != [value] {
        try journal.changes.edit(key, value: value, device: journal.device, time: stamp)
      }
      for key in previousKeys.sorted() where local[key] == nil {
        if knownKeys.contains(key) && prior.changes.values(key).isEmpty { continue }
        try journal.changes.edit(key, value: nil, device: journal.device, time: stamp)
      }
    }
    journal.observe(current, Array(local.keys))

    // Replicas converge on identical documents. Decode each distinct state
    // once rather than paying for every word on every Mac on each idle pass.
    let knownDocument = try encoded(prior.changes)
    var merged = Set<Data>()
    for (device, data) in contents.documents.sorted(by: { $0.key < $1.key }) where device != journal.device {
      guard data != knownDocument, merged.insert(data).inserted else { continue }
      guard var peer = try? JSONDecoder().decode(ProfileMerge.self, from: data) else { report.unreadable += 1; continue }
      report.damaged += sanitize(&peer)
      do { try journal.changes.merge(peer) } catch { report.unreadable += 1 }
    }
    for (device, issue) in contents.problems where device != journal.device {
      if issue == .waiting { report.downloading += 1 } else { report.unreadable += 1 }
    }

    var held = (journal.held ?? [:]).filter { hex(journal.changes.revision($0.key)) == $0.value }
    func hold(_ key: String) { held[key] = hex(journal.changes.revision(key)) }
    // A reset or import kept on this Mac: its values stay here, and other Macs'
    // values return only after they change again.
    for key in adopted {
      let shared = journal.changes.values(key)
      if shared.count == 1, shared != [current[key]!] { hold(key) } else { held.removeValue(forKey: key) }
      keep.remove(key)
    }
    if keepWords {
      for key in journal.changes.keys where key.hasPrefix("term:") {
        if journal.changes.values(key).isEmpty != (local[key] == nil) { hold(key) } else { held.removeValue(forKey: key) }
      }
      keep.remove(dictionary)
    }

    var output = journal.changes == prior.changes ? knownDocument : try encoded(journal.changes)
    var conflicts = [Conflict]()
    var resolved = [String: String]()
    var offered = [String: Data]()
    var vocabulary = local
    for key in journal.changes.keys.sorted() where held[key] == nil {
      let candidates = journal.changes.values(key)
      if key.hasPrefix("term:") {
        if vocabulary[key] != candidates.first { offered[key] = journal.changes.revision(key) }
        vocabulary[key] = candidates.first
      } else if let mine = current[key] {
        guard candidates.allSatisfy({ ProfilePreferences.supports(key, $0) }) else {
          report.unsupported += 1
          continue
        }
        if candidates.count == 1 {
          resolved[key] = candidates[0]
          if candidates[0] != mine { offered[key] = journal.changes.revision(key) }
        } else {
          let conflict = Conflict(key: key, values: candidates, revision: journal.changes.revision(key))
          if let choice, choice.conflict == conflict, candidates.contains(choice.value) {
            try journal.changes.edit(key, value: choice.value, device: journal.device, time: stamp)
            output = try encoded(journal.changes)
            resolved[key] = choice.value
            if choice.value != mine { offered[key] = journal.changes.revision(key) }
          } else {
            conflicts.append(conflict)
          }
        }
      } else if !ProfilePreferences.retired.contains(key), !ProfilePreferences.supports(key, candidates.first ?? "") {
        report.unsupported += 1
      }
    }
    journal.held = held.isEmpty ? nil : held
    journal.keepLocal = keep.isEmpty ? nil : keep.sorted()
    let result = ProfilePreferences.applying(resolved, to: snapshot)
    var words = terms.compactMap { text in
      validTerm(text) ? vocabulary.removeValue(forKey: termKey(text)) : text
    }
    words.append(contentsOf: vocabulary.values.sorted())
    guard output.count <= 4 * 1024 * 1024 else { throw ProfileFiles.Issue.limit }
    let bytes = try (journal == prior ? existing : nil) ?? encoded(journal)
    // Preserve the writer's clock before publishing, including failed writes.
    // A retry can then reuse this exact version without inventing another edit.
    if existing != bytes { try bytes.write(to: file, options: .atomic) }
    if contents.problems[journal.device] == .waiting {
      report.published = false
    } else if contents.documents[journal.device] != output {
      try files.write(output, device: journal.device)
    }

    let (encoder, decoder) = noteCoders()
    var notes = contents.notes.compactMapValues { try? decoder.decode(Note.self, from: $0) }
    if let identity {
      let old = notes[journal.device]
      if old?.name != identity.name || abs((old?.agreed ?? .distantPast).timeIntervalSince(identity.agreed)) >= 1
        || now.timeIntervalSince(old?.seen ?? .distantPast) > 86_400 {
        let note = Note(name: identity.name, agreed: identity.agreed, seen: now)
        // A note is a courtesy for the status page. It never blocks syncing.
        if (try? files.writeNote(encoder.encode(note), device: journal.device)) != nil { notes[journal.device] = note }
      }
    }
    report.macs = notes.map { device, note in
      Mac(device: device, name: note.name, agreed: note.agreed, seen: note.seen, isThisMac: device == journal.device)
    }.sorted { ($0.isThisMac ? 0 : 1, $0.name, $0.device) < ($1.isThisMac ? 0 : 1, $1.name, $1.device) }
    report.unnamed = Set(contents.documents.keys).union(contents.problems.keys)
      .subtracting(notes.keys).subtracting([journal.device]).count
    report.lastSuccess = journal.synced
    return Plan(snapshot: result, terms: words, conflicts: conflicts, report: report,
                journalDigest: Data(SHA256.hash(data: bytes)), offered: offered, wanted: resolved)
  }

  /// Called only after the caller has applied the plan. Pass what this Mac
  /// actually holds afterwards: a value it could not keep is not offered again
  /// until the shared state changes, and is never shared back as an edit.
  static func acknowledge(_ plan: Plan, root: URL, folder: URL, applied: RimeSettingsSnapshot? = nil,
                          terms appliedTerms: [String]? = nil, now: Date = Date()) throws {
    let file = journalURL(root, folder)
    let (prior, data) = try readJournal(file)
    guard let data, Data(SHA256.hash(data: data)) == plan.journalDigest else { throw ProfileFiles.Issue.conflict }
    var journal = prior
    let values = ProfilePreferences.values(applied ?? plan.snapshot)
    let keys = Set((appliedTerms ?? plan.terms).filter(validTerm).map(termKey))
    let wanted = Set(plan.terms.filter(validTerm).map(termKey))
    journal.observe(values, Array(keys))
    var held = journal.held ?? [:]
    for (key, revision) in plan.offered {
      let missed = key.hasPrefix("term:") ? wanted.contains(key) != keys.contains(key)
        : values[key].map { $0 != plan.wanted[key] } ?? false
      if missed { held[key] = hex(revision) }
    }
    journal.held = held.isEmpty ? nil : held
    if now.timeIntervalSince(journal.synced ?? .distantPast) >= 600 { journal.synced = now }
    if journal != prior { _ = try write(journal, to: file) }
  }

  /// After a reset or import meant only for this Mac: its next values are kept
  /// here instead of being shared, and other Macs' values do not replace them
  /// until those values change again. `false` shares them normally again.
  static func keepLocal(root: URL, _ enabled: Bool = true) throws {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    for name in names where name.hasPrefix(".momonga-profile-") && name.hasSuffix(".json") {
      let file = root.appendingPathComponent(name)
      guard let prior = try? readJournal(file).0 else { continue }
      var journal = prior
      journal.keepLocal = enabled ? (ProfilePreferences.keys + [dictionary]).sorted() : nil
      if journal != prior { _ = try write(journal, to: file) }
    }
  }

  /// Disconnecting withdraws this Mac's note. Its document and merged results stay.
  static func leave(root: URL, folder: URL) throws {
    guard let journal = try? readJournal(journalURL(root, folder)).0 else { return }
    try ProfileFiles(folder: folder).removeNote(device: journal.device)
  }
}
