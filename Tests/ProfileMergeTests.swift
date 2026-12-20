import Foundation

enum ProfileMergeTests {
  private static func join(_ lhs: ProfileMerge, _ rhs: ProfileMerge) throws -> ProfileMerge {
    var result = lhs
    try result.merge(rhs)
    return result
  }

  private static func check(_ condition: @autoclosure () throws -> Bool, _ line: UInt = #line) throws {
    let result = try condition()
    precondition(result, "Check failed on line \(line)")
  }

  private static func reject(_ operation: () throws -> Void) {
    do { try operation(); preconditionFailure("Invalid profile accepted") } catch {}
  }

  private static func decode(_ json: String) throws -> ProfileMerge {
    try JSONDecoder().decode(ProfileMerge.self, from: Data(json.utf8))
  }

  /// What a Mac on 1.x writes back after reading a document: the same state without times.
  private static func relayedByOlderVersion(_ state: ProfileMerge) throws -> ProfileMerge {
    var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as! [String: Any]
    var terms = object["terms"] as! [String: [String: Any]]
    for key in terms.keys {
      terms[key]!.removeValue(forKey: "added")
      terms[key]!.removeValue(forKey: "deleted")
    }
    object["terms"] = terms
    return try JSONDecoder().decode(ProfileMerge.self, from: JSONSerialization.data(withJSONObject: object))
  }

  static func run() throws {
    let fresh = ProfileMerge()
    var a = fresh, b = fresh
    try a.edit("shape", value: "capsule", device: "a", time: 10)
    try b.edit("accent", value: "blue", device: "b", time: 10)
    try a.edit("term:01", value: "小飞鼠", device: "a", time: 10)
    try b.edit("term:02", value: "Momonga", device: "b", time: 10)
    let shared = try join(a, b)
    precondition(shared.keys == ["shape", "accent", "term:01", "term:02"])
    precondition(shared.values("shape") == ["capsule"] && shared.values("accent") == ["blue"])
    precondition(shared.values("term:01") == ["小飞鼠"] && shared.values("term:02") == ["Momonga"])

    var left = shared, right = shared, same = shared
    try left.edit("accent", value: "green", device: "a", time: 20)
    try right.edit("accent", value: "yellow", device: "b", time: 20)
    try same.edit("accent", value: "green", device: "c", time: 20)
    let equal = try join(left, same)
    precondition(equal.values("accent") == ["green"])
    let conflict = try join(equal, right)
    precondition(conflict.values("accent") == ["green", "yellow"])
    precondition(conflict.revision("accent") != equal.revision("accent") && conflict.revision("missing").isEmpty)
    var resolved = conflict
    try resolved.edit("accent", value: "green", device: "b", time: 30)
    try resolved.merge(conflict)
    try resolved.merge(right)
    precondition(resolved.values("accent") == ["green"])
    // Editing another field on one side cannot resolve a conflict by accident.
    try right.edit("shape", value: "rectangle", device: "b", time: 30)
    let partial = try join(conflict, right)
    precondition(partial.values("accent") == conflict.values("accent"))
    precondition(partial.values("shape") == ["rectangle"])
    precondition(partial.revision("accent") == conflict.revision("accent"))

    // A deletion that a Mac had not seen when it re-added the word: the later one wins.
    var removed = shared, offline = shared
    try removed.edit("term:02", value: nil, device: "a", time: 40)
    try offline.edit("term:02", value: "Momonga", device: "b", time: 35)
    let tombstone = try join(removed, offline)
    precondition(tombstone.keys.contains("term:02") && tombstone.values("term:02").isEmpty)
    var laterAdd = shared
    try laterAdd.edit("term:02", value: "Momonga", device: "b", time: 45)
    try check(join(removed, laterAdd).values("term:02") == ["Momonga"])
    try check(join(laterAdd, removed).values("term:02") == ["Momonga"])
    let encoded = try JSONEncoder().encode(tombstone)
    precondition(!String(decoding: encoded, as: UTF8.self).contains("Momonga"))
    var added = try JSONDecoder().decode(ProfileMerge.self, from: encoded)
    try added.validate()
    precondition(added == tombstone)
    // Seeing the deletion first: the re-add wins with any clock.
    try added.edit("term:02", value: "Momonga", device: "c", time: 1)
    try added.merge(removed)
    precondition(added.values("term:02") == ["Momonga"])
    // A deletion that saw the addition wins even if its clock is behind.
    var deletedElsewhere = added
    try deletedElsewhere.edit("term:02", value: nil, device: "b", time: 2)
    var removedAgain = try join(added, deletedElsewhere)
    try removedAgain.merge(b)
    precondition(removedAgain.values("term:02").isEmpty && removedAgain.values("term:01") == ["小飞鼠"])

    // Documents from 1.x carry no times. Their additions survive only deletions
    // they had seen, and a 1.x copy of a timed state keeps the times.
    let olderAdd = try relayedByOlderVersion(offline)
    try check(join(removed, olderAdd).values("term:02").isEmpty)
    let olderRemove = try relayedByOlderVersion(removed)
    try check(join(laterAdd, olderRemove).values("term:02").isEmpty)
    try check(join(removed, olderRemove) == removed && join(laterAdd, relayedByOlderVersion(laterAdd)) == laterAdd)
    try check(join(tombstone, relayedByOlderVersion(added)).values("term:02") == ["Momonga"])

    // Two Macs with one copied ID wrote different values at the same version.
    var cloneA = shared, cloneB = shared
    try cloneA.edit("accent", value: "red", device: "a", time: 50)
    try cloneB.edit("accent", value: "pink", device: "a", time: 50)
    let clones = try join(cloneA, cloneB)
    try check(clones == join(cloneB, cloneA) && clones.values("accent") == ["red"])

    // While some Macs still run 1.x, a 1.x copy of a deletion carries no time.
    // A re-add that meets that copy before the original loses, as it did in
    // 1.x, and every Mac still ends up with the same result.
    try check(join(join(laterAdd, olderRemove), removed).values("term:02").isEmpty)
    try check(join(join(laterAdd, removed), olderRemove).values("term:02") == ["Momonga"])
    let early = try join(join(laterAdd, olderRemove), removed), late = try join(join(laterAdd, removed), olderRemove)
    try check(join(early, late) == join(late, early) && join(early, late).values("term:02") == ["Momonga"])

    // Copies of additions from 1.x, and every state 2.0 Macs produce, merge in any order.
    let replicas = [fresh, a, b, shared, left, right, same, equal, conflict, resolved, partial,
                    removed, offline, tombstone, laterAdd, added, deletedElsewhere, removedAgain, cloneA, cloneB,
                    olderAdd, try relayedByOlderVersion(laterAdd)]
    try laws(replicas)
    let random = try randomHistories(olderRelay: false)
    try laws(random)
    _ = try randomHistories(olderRelay: true)

    var fork = shared
    try fork.edit("accent", value: "purple", device: "a")
    reject { try fork.edit("accent", value: nil, device: "a") }
    reject { try fork.edit("term:", value: "word", device: "a") }
    reject { try fork.edit("shape", value: "test", device: "") }
    reject { try fork.edit("term:01", value: "other", device: "a") }
    let full = #"{"settings":{"shape":{"a":{"count":18446744073709551615,"value":"x"}}},"terms":{"term:01":{"deletions":{"a":18446744073709551615}}}}"#
    var exhausted = try decode(full)
    let unchanged = exhausted
    reject { try exhausted.edit("shape", value: "y", device: "a") }
    reject { try exhausted.edit("term:01", value: nil, device: "a") }
    precondition(exhausted == unchanged)
    let invalid = [
      #"{"settings":{"shape":{"a":{"count":0,"value":"x"}}},"terms":{}}"#,
      #"{"settings":{"shape":{"a":{"count":1}}},"terms":{}}"#,
      #"{"settings":{"term:01":{"a":{"count":1,"value":"x"}}},"terms":{}}"#,
      #"{"settings":{},"terms":{"term:01":{"deletions":{"a":0}}}}"#,
      #"{"settings":{},"terms":{"term:01":{"deletions":{}}}}"#,
      #"{"settings":{},"terms":{"term:01":{"deletions":{"a":1},"deleted":{"b":5}}}}"#,
      #"{"settings":{},"terms":{"term:01":{"deletions":{"a":1},"added":5}}}"#,
    ]
    for json in invalid {
      reject { try decode(json).validate() }
    }
    // One damaged entry is dropped; the rest of the document stays usable.
    var mixed = try decode(#"{"settings":{"shape":{"a":{"count":0,"value":"x"}},"accent":{"a":{"count":1,"value":"blue"}}},"terms":{"term:01":{"deletions":{}},"term:02":{"deletions":{},"text":"Momonga"}}}"#)
    precondition(mixed.sanitize(devices: { !$0.isEmpty }, accept: { _, _ in true }) == ["shape", "term:01"])
    try mixed.validate()
    precondition(mixed.values("accent") == ["blue"] && mixed.values("term:02") == ["Momonga"])
    // Fields and keys from newer versions are ignored, never an error.
    let newer = try decode(#"{"settings":{"future.key":{"a":{"count":1,"value":"x","origin":"z"}}},"terms":{"term:01":{"deletions":{},"text":"小飞鼠","added":3,"weight":9}},"format":3}"#)
    try newer.validate()
    precondition(newer.values("future.key") == ["x"] && newer.values("term:01") == ["小飞鼠"])
    print("Profile merge: conflicts, timed deletions, 1.x documents, copied IDs and \(replicas.count + random.count) states passed")
  }

  private static func laws(_ replicas: [ProfileMerge]) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    for x in replicas {
      let alone = try join(x, ProfileMerge()), twice = try join(x, x)
      precondition(alone == x && twice == x)
      for y in replicas {
        let xy = try join(x, y), yx = try join(y, x)
        precondition(xy == yx)
        for z in replicas {
          let first = try join(xy, z), last = try join(x, join(y, z))
          precondition(first == last, "Not associative:\n" + [x, y, z, first, last].map { String(decoding: try! encoder.encode($0), as: UTF8.self) }.joined(separator: "\n"))
        }
      }
    }
  }

  /// Four Macs with skewed clocks add, delete and exchange words in a fixed
  /// pseudo-random order, optionally with one relaying like 1.x. All end up identical.
  private static func randomHistories(olderRelay: Bool) throws -> [ProfileMerge] {
    var seed: UInt64 = 0x5eed
    func next(_ bound: Int) -> Int {
      seed = seed &* 6364136223846793005 &+ 1442695040888963407
      return Int((seed >> 33) % UInt64(bound))
    }
    let devices = ["A", "B", "C", "D"], skew: [Int64] = [0, 7, -5, 3]
    var macs = Array(repeating: ProfileMerge(), count: 4)
    var samples = [ProfileMerge]()
    let words = ["term:x", "term:y"], text = ["term:x": "甲", "term:y": "乙"]
    for step in 0..<160 {
      let mac = next(4), time = Int64(step * 10) + skew[mac]
      switch next(4) {
      case 0:
        let key = words[next(2)]
        try macs[mac].edit(key, value: macs[mac].values(key).isEmpty ? text[key] : nil, device: devices[mac], time: time)
      case 1:
        let key = words[next(2)]
        if !macs[mac].values(key).isEmpty { try macs[mac].edit(key, value: nil, device: devices[mac], time: time) }
        else { try macs[mac].edit(key, value: text[key], device: devices[mac], time: time) }
      case 2:
        let other = next(4)
        let incoming = olderRelay && other == 3 ? try relayedByOlderVersion(macs[other]) : macs[other]
        try macs[mac].merge(incoming)
      default:
        try macs[mac].edit("accent", value: ["blue", "green"][next(2)], device: devices[mac], time: time)
      }
      if step % 20 == 19 { samples.append(macs[next(4)]) }
    }
    for _ in 0..<2 {
      for i in macs.indices { for j in macs.indices where i != j { try macs[i].merge(macs[j]) } }
    }
    let sorted = JSONEncoder()
    sorted.outputFormatting = [.sortedKeys]
    precondition(Set(macs.map { try! sorted.encode($0) }).count == 1,
                 "Replicas did not converge (1.x relay: \(olderRelay))\n" + macs.map { String(decoding: try! sorted.encode($0), as: UTF8.self) }.joined(separator: "\n"))
    return samples + [macs[0]]
  }
}
