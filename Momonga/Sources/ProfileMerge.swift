import CryptoKit
import Foundation

/// Sparse profile. An untouched default has no entry. An edit must start from
/// the writer's latest state. Fields that a version does not know are ignored,
/// so every field added later must be optional: a document without it is older
/// information, never an error.
struct ProfileMerge: Codable, Equatable, Sendable {
  private enum Invalid: Error { case malformed, exhausted }

  // A per-key version vector. Nil retains knowledge of a superseded write
  // without keeping its old value. Equal values can have several live writers.
  private struct Version: Codable, Equatable, Sendable {
    let count: UInt64
    let value: String?
  }

  // Deletions count per device, as in 1.x. 2.0 also records when each device
  // last deleted the word and when the surviving addition was made, so the
  // later of an addition and a deletion wins even if neither saw the other.
  // An addition or deletion without a time comes from 1.x: an addition then
  // survives only deletions it had seen. Only the hashed key, the counters and
  // the times remain after removal.
  private struct Term: Codable, Equatable, Sendable {
    var deletions: [String: UInt64] = [:]
    var text: String?
    var added: Int64?
    var deleted: [String: Int64]?
  }

  private var settings: [String: [String: Version]] = [:]
  private var terms: [String: Term] = [:]

  init() {}

  /// Includes removed term keys, for reconciling a local dictionary.
  var keys: Set<String> { Set(settings.keys).union(terms.keys) }

  func values(_ key: String) -> [String] {
    if let term = terms[key] { return term.text.map { [$0] } ?? [] }
    guard let versions = settings[key] else { return [] }
    return Set(versions.values.compactMap(\.value)).sorted()
  }

  /// Changes whenever the shared state of the key changes. Empty for an unknown key.
  func revision(_ key: String) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let bytes: Data?
    if let term = terms[key] { bytes = try? encoder.encode(term) }
    else if let versions = settings[key] { bytes = try? encoder.encode(versions) }
    else { bytes = nil }
    return bytes.map { Data(SHA256.hash(data: $0)) } ?? Data()
  }

  static func now() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }

  private static func next(_ count: UInt64?) throws -> UInt64 {
    let count = count ?? 0
    guard count < UInt64.max else { throw Invalid.exhausted }
    return count + 1
  }

  mutating func edit(_ key: String, value: String?, device: String, time: Int64 = now()) throws {
    guard !key.isEmpty, !device.isEmpty else { throw Invalid.malformed }
    if key.hasPrefix("term:") {
      guard key != "term:", value != "" else { throw Invalid.malformed }
      var term = terms[key] ?? Term()
      if let text = term.text, let value, text != value { throw Invalid.malformed }
      // Later than everything this Mac has seen for the word, even with a slow clock.
      let latest = max(term.added ?? 0, term.deleted?.values.max() ?? 0)
      guard latest < Int64.max else { throw Invalid.exhausted }
      let stamp = max(time, latest + 1)
      if let value {
        term.text = value
        term.added = stamp
      } else {
        term.deletions[device] = try Self.next(term.deletions[device])
        term.deleted = (term.deleted ?? [:]).merging([device: stamp]) { _, new in new }
        term.text = nil
        term.added = nil
      }
      terms[key] = term
    } else {
      guard let value else { throw Invalid.malformed }
      var versions = (settings[key] ?? [:]).mapValues { Version(count: $0.count, value: nil) }
      versions[device] = Version(count: try Self.next(versions[device]?.count), value: value)
      settings[key] = versions
    }
  }

  mutating func merge(_ other: Self) throws {
    try validate()
    try other.validate()
    var joined = self
    for (key, incoming) in other.settings {
      joined.settings[key] = (settings[key] ?? [:]).merging(incoming) { a, b in
        if a.count != b.count { return a.count > b.count ? a : b }
        // At the same version either replica can know it has been superseded.
        guard let left = a.value, let right = b.value else { return Version(count: a.count, value: nil) }
        // Two Macs wrote with one copied device ID. Every Mac keeps the same value.
        return left >= right ? a : b
      }
    }
    for (key, b) in other.terms {
      guard let a = terms[key] else { joined.terms[key] = b; continue }
      if let text = a.text, let otherText = b.text, text != otherText { throw Invalid.malformed }
      joined.terms[key] = Self.join(a, b)
    }
    try joined.validate()
    self = joined
  }

  private static func join(_ a: Term, _ b: Term) -> Term {
    let all = a.deletions.merging(b.deletions, uniquingKeysWith: max)
    var times: [String: Int64] = [:]
    for device in all.keys {
      let left = a.deletions[device] ?? 0, right = b.deletions[device] ?? 0
      if left != right { times[device] = (left > right ? a : b).deleted?[device] }
      else { times[device] = [a.deleted?[device], b.deleted?[device]].compactMap { $0 }.max() }
    }
    // A device's earlier deletions happened before its latest one.
    func survives(_ side: Term) -> Bool {
      guard side.text != nil else { return false }
      return all.allSatisfy { device, count in
        guard count > side.deletions[device] ?? 0 else { return true }
        guard let added = side.added, let time = times[device] else { return false }
        return time < added
      }
    }
    let keepA = survives(a), keepB = survives(b)
    let text = keepA ? a.text : keepB ? b.text : nil
    let added = [keepA ? a.added : nil, keepB ? b.added : nil].compactMap { $0 }.max()
    return Term(deletions: all, text: text, added: text == nil ? nil : added, deleted: times.isEmpty ? nil : times)
  }

  /// Removes items that fail the structural checks or `accept`, and returns
  /// their keys. One damaged item never blocks the rest of a document.
  @discardableResult
  mutating func sanitize(devices valid: (String) -> Bool, accept: (String, [String]) -> Bool) -> [String] {
    var dropped = [String]()
    for (key, versions) in settings where !Self.valid(key, versions, valid) || !accept(key, values(key)) {
      settings.removeValue(forKey: key)
      dropped.append(key)
    }
    for (key, term) in terms where !Self.valid(key, term, valid) || !accept(key, values(key)) {
      terms.removeValue(forKey: key)
      dropped.append(key)
    }
    return dropped.sorted()
  }

  private static func valid(_ key: String, _ versions: [String: Version], _ device: (String) -> Bool) -> Bool {
    !key.isEmpty && !key.hasPrefix("term:") && versions.values.contains(where: { $0.value != nil }) &&
      versions.allSatisfy({ device($0.key) && $0.value.count > 0 })
  }

  private static func valid(_ key: String, _ term: Term, _ device: (String) -> Bool) -> Bool {
    guard key.hasPrefix("term:"), key != "term:", term.text != "",
          term.text != nil || !term.deletions.isEmpty,
          term.deletions.allSatisfy({ device($0.key) && $0.value > 0 }) else { return false }
    if let added = term.added, added <= 0 || term.text == nil { return false }
    if let deleted = term.deleted {
      guard !deleted.isEmpty, deleted.allSatisfy({ term.deletions[$0.key] != nil && $0.value > 0 }) else { return false }
    }
    return true
  }

  /// Structural checks only. The caller owns the setting allowlist, value
  /// ranges, and the mapping from a normalized term to its hashed key.
  func validate(devices valid: (String) -> Bool = { !$0.isEmpty }) throws {
    guard settings.allSatisfy({ Self.valid($0.key, $0.value, valid) }),
          terms.allSatisfy({ Self.valid($0.key, $0.value, valid) }) else { throw Invalid.malformed }
  }
}
