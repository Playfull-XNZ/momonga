import Carbon
import Foundation

// Read only our parent and child modes. Keep duplicate entries so a second
// registration cannot pass the before/after check by collapsing into a set.
let parent = "app.momonga.inputmethod.Momonga"
func belongsToMomonga(_ id: String) -> Bool { id == parent || id.hasPrefix(parent + ".") }
struct Entry {
  let id: String
  let enabled: Bool?
  let icon: URL?
}

func inventory(_ entries: [Entry]) -> [String] {
  entries.filter { belongsToMomonga($0.id) }.map { entry in
    let state = entry.enabled.map { $0 ? "enabled" : "disabled" } ?? "unknown"
    return "\(entry.id) \(state) \(entry.icon?.absoluteString ?? "-")"
  }.sorted()
}

func checkInventory() {
  let foreign = Entry(id: parent + "Other", enabled: true, icon: nil)
  let states: [Bool?] = [nil, false, true]
  let icons: [URL?] = [nil, URL(string: "file:///a.pdf"), URL(string: "file:///b.pdf")]
  let ids = [parent, parent + ".Hans", parent + ".Hant"]
  for id in ids {
    for state in states {
      for icon in icons {
        let entry = Entry(id: id, enabled: state, icon: icon)
        let others = ids.filter { $0 != id }.map { Entry(id: $0, enabled: true, icon: nil) }
        let baseline = inventory(others + [entry])
        precondition(baseline.count == ids.count)
        precondition(baseline == inventory([entry, foreign] + others.reversed()))
        for copies in [0, 2, 3] {
          precondition(inventory(others + Array(repeating: entry, count: copies)) != baseline)
        }
        for changed in states where changed != state {
          precondition(inventory(others + [Entry(id: id, enabled: changed, icon: icon)]) != baseline)
        }
        for changed in icons where changed != icon {
          precondition(inventory(others + [Entry(id: id, enabled: state, icon: changed)]) != baseline)
        }
        for changed in ids where changed != id {
          precondition(inventory(others + [Entry(id: changed, enabled: state, icon: icon)]) != baseline)
        }
      }
    }
  }
}

checkInventory()
#if INVENTORY_FIXTURES_ONLY
print("Inventory: 27 synthetic states passed")
#else
guard let all = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource],
      !all.isEmpty else { fatalError("Cannot inspect keyboard input sources") }
let records = all.compactMap { source -> Entry? in
  guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
  let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
  guard belongsToMomonga(id) else { return nil }
  let state = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled).map {
    CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque($0).takeUnretainedValue())
  }
  let icon = TISGetInputSourceProperty(source, kTISPropertyIconImageURL).map {
    Unmanaged<CFURL>.fromOpaque($0).takeUnretainedValue() as URL
  }
  return Entry(id: id, enabled: state, icon: icon)
}
for record in inventory(records) { print(record) }
#endif
