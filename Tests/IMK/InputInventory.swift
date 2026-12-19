import Carbon
import Foundation

// Read only our parent and child modes. Keep duplicate entries so a second
// registration cannot pass the before/after check by collapsing into a set.
let parent = "app.momonga.inputmethod.Momonga"
guard let all = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource],
      !all.isEmpty else { fatalError("Cannot inspect keyboard input sources") }
let records = all.compactMap { source -> String? in
  guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
  let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
  guard id == parent || id.hasPrefix(parent + ".") else { return nil }
  guard let bit = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsEnabled) else { return id + " unknown" }
  return id + (CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(bit).takeUnretainedValue()) ? " enabled" : " disabled")
}
for record in records.sorted() { print(record) }
