import Foundation

enum ProfileMergeTests {
  private static func join(_ lhs: ProfileMerge, _ rhs: ProfileMerge) throws -> ProfileMerge {
    var result = lhs
    try result.merge(rhs)
    return result
  }

  private static func reject(_ operation: () throws -> Void) {
    do { try operation(); preconditionFailure("Invalid profile accepted") } catch {}
  }

  static func run() throws {
    let fresh = ProfileMerge()
    var a = fresh, b = fresh
    try a.edit("shape", value: "capsule", device: "a")
    try b.edit("accent", value: "blue", device: "b")
    try a.edit("term:01", value: "小飞鼠", device: "a")
    try b.edit("term:02", value: "Momonga", device: "b")
    let shared = try join(a, b)
    precondition(shared.keys == ["shape", "accent", "term:01", "term:02"])
    precondition(shared.values("shape") == ["capsule"] && shared.values("accent") == ["blue"])
    precondition(shared.values("term:01") == ["小飞鼠"] && shared.values("term:02") == ["Momonga"])

    var left = shared, right = shared, same = shared
    try left.edit("accent", value: "green", device: "a")
    try right.edit("accent", value: "yellow", device: "b")
    try same.edit("accent", value: "green", device: "c")
    let equal = try join(left, same)
    precondition(equal.values("accent") == ["green"])
    let conflict = try join(equal, right)
    precondition(conflict.values("accent") == ["green", "yellow"])
    var resolved = conflict
    try resolved.edit("accent", value: "green", device: "b")
    try resolved.merge(conflict)
    try resolved.merge(right)
    precondition(resolved.values("accent") == ["green"])
    // Editing another field on one side cannot resolve a conflict by accident.
    try right.edit("shape", value: "rectangle", device: "b")
    let partial = try join(conflict, right)
    precondition(partial.values("accent") == conflict.values("accent"))
    precondition(partial.values("shape") == ["rectangle"])

    var removed = shared, offline = shared
    try removed.edit("term:02", value: nil, device: "a")
    try offline.edit("term:02", value: "Momonga", device: "b")
    let tombstone = try join(removed, offline)
    precondition(tombstone.keys.contains("term:02") && tombstone.values("term:02").isEmpty)
    let encoded = try JSONEncoder().encode(tombstone)
    precondition(!String(decoding: encoded, as: UTF8.self).contains("Momonga"))
    var added = try JSONDecoder().decode(ProfileMerge.self, from: encoded)
    try added.validate()
    precondition(added == tombstone)
    try added.edit("term:02", value: "Momonga", device: "c")
    try added.merge(removed)
    precondition(added.values("term:02") == ["Momonga"])
    var deletedElsewhere = offline
    try deletedElsewhere.edit("term:02", value: nil, device: "b")
    var removedAgain = try join(added, deletedElsewhere)
    try removedAgain.merge(b)
    precondition(removedAgain.values("term:02").isEmpty && removedAgain.values("term:01") == ["小飞鼠"])

    let replicas = [fresh, a, b, shared, left, right, same, equal, conflict, resolved, partial,
                    removed, offline, tombstone, added, deletedElsewhere, removedAgain]
    for x in replicas {
      let alone = try join(x, fresh), twice = try join(x, x)
      precondition(alone == x && twice == x)
      for y in replicas {
        let xy = try join(x, y), yx = try join(y, x)
        precondition(xy == yx)
        for z in replicas {
          let first = try join(xy, z), last = try join(x, join(y, z))
          precondition(first == last)
        }
      }
    }

    var fork = shared
    try fork.edit("accent", value: "purple", device: "a")
    let before = fork
    reject { try fork.merge(left) }
    precondition(fork == before)
    reject { try fork.edit("accent", value: nil, device: "a") }
    reject { try fork.edit("term:", value: "word", device: "a") }
    reject { try fork.edit("shape", value: "test", device: "") }
    let full = #"{"settings":{"shape":{"a":{"count":18446744073709551615,"value":"x"}}},"terms":{"term:01":{"deletions":{"a":18446744073709551615}}}}"#
    var exhausted = try JSONDecoder().decode(ProfileMerge.self, from: Data(full.utf8))
    let unchanged = exhausted
    reject { try exhausted.edit("shape", value: "y", device: "a") }
    reject { try exhausted.edit("term:01", value: nil, device: "a") }
    precondition(exhausted == unchanged)
    for json in [
      #"{"settings":{"shape":{"a":{"count":0,"value":"x"}}},"terms":{}}"#,
      #"{"settings":{"shape":{"a":{"count":1}}},"terms":{}}"#,
      #"{"settings":{"term:01":{"a":{"count":1,"value":"x"}}},"terms":{}}"#,
      #"{"settings":{},"terms":{"term:01":{"deletions":{"a":0}}}}"#,
      #"{"settings":{},"terms":{"term:01":{"deletions":{}}}}"#
    ] {
      reject { try JSONDecoder().decode(ProfileMerge.self, from: Data(json.utf8)).validate() }
    }
    print("Profile merge: concurrent edits, deletions, malformed states and \(replicas.count * replicas.count * replicas.count) ordered triples passed")
  }
}
