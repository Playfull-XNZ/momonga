import Foundation

/// Sparse profile. An untouched default has no entry. Device IDs must identify
/// independent writers and an edit must start from the writer's latest state.
struct ProfileMerge: Codable, Equatable, Sendable {
  private enum Invalid: Error { case malformed, reusedVersion, exhausted }

  // A per-key version vector. Nil retains knowledge of a superseded write
  // without keeping its old value. Equal values can have several live writers.
  private struct Version: Codable, Equatable, Sendable {
    let count: UInt64
    let value: String?
  }

  // An addition observes every deletion in this vector. A new deletion on
  // either side hides all additions that did not observe it, including those
  // from an offline replica. Only the hashed key and counters survive removal.
  private struct Term: Codable, Equatable, Sendable {
    var deletions: [String: UInt64] = [:]
    var text: String?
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

  private static func next(_ count: UInt64?) throws -> UInt64 {
    let count = count ?? 0
    guard count < UInt64.max else { throw Invalid.exhausted }
    return count + 1
  }

  mutating func edit(_ key: String, value: String?, device: String) throws {
    guard !key.isEmpty, !device.isEmpty else { throw Invalid.malformed }
    if key.hasPrefix("term:") {
      guard key != "term:", value != "" else { throw Invalid.malformed }
      var term = terms[key] ?? Term()
      if let text = term.text, let value, text != value { throw Invalid.malformed }
      if value == nil { term.deletions[device] = try Self.next(term.deletions[device]) }
      term.text = value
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
      joined.settings[key] = try (settings[key] ?? [:]).merging(incoming) { a, b in
        if a.count != b.count { return a.count > b.count ? a : b }
        // At the same version either replica can know it has been superseded.
        if a.value == nil || b.value == nil { return Version(count: a.count, value: nil) }
        guard a.value == b.value else { throw Invalid.reusedVersion }
        return a
      }
    }
    for (key, b) in other.terms {
      guard let a = terms[key] else { joined.terms[key] = b; continue }
      if let text = a.text, let otherText = b.text, text != otherText { throw Invalid.malformed }
      let all = a.deletions.merging(b.deletions, uniquingKeysWith: max)
      let left = all == a.deletions ? a.text : nil
      let right = all == b.deletions ? b.text : nil
      joined.terms[key] = Term(deletions: all, text: left ?? right)
    }
    try joined.validate()
    self = joined
  }

  /// Structural checks only. The caller owns the setting allowlist, value
  /// ranges, and the mapping from a normalized term to its hashed key.
  func validate() throws {
    for (key, versions) in settings {
      guard !key.isEmpty, !key.hasPrefix("term:"),
            versions.values.contains(where: { $0.value != nil }),
            versions.allSatisfy({ !$0.key.isEmpty && $0.value.count > 0 }) else { throw Invalid.malformed }
    }
    for (key, term) in terms {
      guard key.hasPrefix("term:"), key != "term:", term.text != "",
            term.text != nil || !term.deletions.isEmpty,
            term.deletions.allSatisfy({ !$0.key.isEmpty && $0.value > 0 }) else { throw Invalid.malformed }
    }
  }
}
