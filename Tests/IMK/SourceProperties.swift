import Foundation

typealias OSStatus = Int32
let noErr: OSStatus = 0
let kTISPropertyInputSourceID = "id" as CFString
let kTISPropertyInputSourceIsEnabled = "enabled" as CFString
let kTISPropertyInputSourceIsSelectCapable = "selectable" as CFString
let kTISPropertyInputSourceIsSelected = "selected" as CFString
// This module shadows the Carbon catalog. No real source can be registered,
// selected, enabled or disabled by these fixtures.
enum SquirrelApp { static let appDir = URL(fileURLWithPath: "/nonexistent/Momonga.app") }
final class TISInputSource: NSObject {
  let name: CFString
  var enabled: Bool
  var selectable = true
  init(_ name: String, _ enabled: Bool) { self.name = name as CFString; self.enabled = enabled }
}
private var catalog = [TISInputSource]()
private var registrations = 0
private var deferApproval = false
private var selection: String?
private var selected: String?
private var changes = [String]()
func TISCreateInputSourceList(_ filter: CFDictionary?, _ all: Bool) -> Unmanaged<CFArray>? {
  .passRetained(catalog as CFArray)
}
func TISCopyCurrentKeyboardInputSource() -> Unmanaged<TISInputSource>? {
  if let selected { return .passRetained(TISInputSource(selected, true)) }
  return catalog.last.map { .passRetained($0) }
}
func TISGetInputSourceProperty(_ item: TISInputSource, _ key: CFString) -> UnsafeMutableRawPointer? {
  if key == kTISPropertyInputSourceID { return Unmanaged.passUnretained(item.name).toOpaque() }
  let value: Bool
  switch key {
  case kTISPropertyInputSourceIsEnabled: value = item.enabled
  case kTISPropertyInputSourceIsSelected: value = selected == item.name as String
  case kTISPropertyInputSourceIsSelectCapable: value = item.selectable
  default: return nil
  }
  return Unmanaged.passUnretained(value ? kCFBooleanTrue! : kCFBooleanFalse!).toOpaque()
}
@discardableResult func TISRegisterInputSource(_ url: CFURL) -> OSStatus {
  registrations += 1
  catalog.append(TISInputSource(SquirrelInstaller.parentID, false))
  return noErr
}
func TISEnableInputSource(_ s: TISInputSource) -> OSStatus {
  changes.append(s.name as String)
  if deferApproval { return noErr }
  s.enabled = true
  return noErr
}
func TISDisableInputSource(_ s: TISInputSource) -> OSStatus {
  changes.append(s.name as String)
  s.enabled = false
  return noErr
}
func TISSelectInputSource(_ s: TISInputSource) -> OSStatus {
  precondition(s.enabled)
  selection = s.name as String
  selected = selection
  return noErr
}

@main enum SourceProperties {
  static func main() {
    typealias Mode = SquirrelInstaller.InputMode
    let installer = SquirrelInstaller()
    let modes = ["Hans", "Hant"].map { SquirrelInstaller.parentID + "." + $0 }
    let ids = [SquirrelInstaller.parentID] + modes
    precondition(Mode.allCases.map(\.rawValue) == modes && Mode.primary == .hans,
                 "Only the two script modes may be selected. The default must be Simplified.")
    // On a fresh Mac the default child may already be marked as enabled.
    // The parent's noErr precedes the user responding to a system dialog.
    for childEnabled in [true, false] {
      catalog = [TISInputSource(ids[0], false), TISInputSource(ids[1], childEnabled)]
      deferApproval = true
      changes.removeAll()
      precondition(installer.enable(parentOnly: true))
      precondition(changes == [ids[0]] && installer.enabledModes().isEmpty && selection == nil)
      catalog[0].enabled = true
      precondition(installer.enable(parentOnly: true))
      precondition(changes == [ids[0]] && catalog[1].enabled == childEnabled)
    }
    changes.removeAll()
    deferApproval = false
    for order in [[true, false], [false, true], [true, true]] {
      selected = nil
      catalog = ids.flatMap { id in order.map { TISInputSource(id, $0) } }
      selection = nil
      installer.register()
      installer.select()
      precondition(registrations == 0 && Set(installer.enabledModes()) == Set(Mode.allCases))
      precondition(selection == Mode.hans.rawValue)
    }
    // Two records per ID can disagree independently while macOS refreshes
    // its catalog. Reordering the snapshots must not change the active script.
    for mask in 0..<64 {
      let flags = (0..<6).map { mask & (1 << $0) != 0 }
      let active = (0..<3).map { flags[$0] || flags[$0 + 3] }
      let scripts = modes.enumerated().compactMap { active[$0.offset + 1] ? $0.element : nil }
      let expected = scripts.isEmpty ? [modes[0]] : scripts
      for initial in ["com.apple.keylayout.ABC"] + modes {
        selected = initial
        catalog = zip(ids + ids, flags).map(TISInputSource.init)
        changes.removeAll()
        precondition(installer.enabledModes().map(\.rawValue) == (active[0] ? scripts : []))
        installer.register()
        installer.enable()
        precondition(changes == (active[0] ? [] : [ids[0]]) + (scripts.isEmpty ? [modes[0]] : []))
        installer.select()
        let chosen = expected.contains(initial) ? initial : expected[0]
        precondition(selected == chosen)
        catalog.reverse()
        changes.removeAll()
        selection = nil
        installer.register()
        installer.enable()
        installer.select()
        precondition(registrations == 0 && selection == nil && selected == chosen && changes.isEmpty)
        precondition(installer.enabledModes().map(\.rawValue) == expected)
      }
    }
    selected = nil
    // All 3³ combinations of absent, registered but disabled, and enabled.
    for code in 0..<27 {
      var digits = code
      let states = ids.map { _ in defer { digits /= 3 }; return digits % 3 }
      catalog = zip(ids, states).compactMap { $1 == 0 ? nil : TISInputSource($0, $1 == 2) }
      let children = zip(modes, states.dropFirst()).compactMap { $1 == 2 ? $0 : nil }
      let enabled = states[0] == 2 ? children : []
      for _ in 0..<16 {
        autoreleasepool {
          precondition(Set(installer.enabledModes().map(\.rawValue)) == Set(enabled), "Inconsistent parent and mode: \(states)")
          precondition(SquirrelInstaller.currentInputSourceID() == catalog.last.map { $0.name as String })
        }
      }
      changes.removeAll()
      for current in [nil] + enabled.map(Optional.some) {
        selected = current
        selection = nil
        installer.select()
        precondition(selection == (current == nil ? enabled.first : nil))
      }
      selected = nil
      selection = nil
      precondition(changes.isEmpty)
      registrations = 0
      for _ in 0...2 { installer.register() }
      precondition(registrations == (states[0] == 0 ? 1 : 0))
      installer.enable()
      let active = Set(installer.enabledModes().map(\.rawValue))
      let expected = children.isEmpty && states[1] > 0 ? [modes[0]] : children
      precondition(active == Set(expected), "Enabling changed prior script: \(states)")
      precondition(selection == nil)
      changes.removeAll()
      installer.enable()
      precondition(changes.isEmpty)
      installer.disable(modes: [.hant])
      precondition(Set(installer.enabledModes().map(\.rawValue)) == active.subtracting([Mode.hant.rawValue]))
      installer.disable()
      precondition(catalog.allSatisfy { !$0.enabled })
    }
    for mode in Mode.allCases {
      selected = nil
      catalog = ids.map { TISInputSource($0, $0 == SquirrelInstaller.parentID) }
      changes.removeAll()
      selection = nil
      installer.select(mode: mode)
      precondition(selection == mode.rawValue && changes == [mode.rawValue])
      precondition(installer.enabledModes() == [mode])
    }
    // Unknown catalog entries, including third-party keyboards, are never
    // selected or disabled by the installer. Re-enabling must be idempotent.
    selected = "com.apple.keylayout.ABC"
    let keyboard = TISInputSource(selected!, true)
    let unrelated = TISInputSource(SquirrelInstaller.parentID + ".Other", true)
    catalog = [keyboard, unrelated] + ids.map { TISInputSource($0, false) }
    changes.removeAll()
    selection = nil
    installer.enable()
    installer.enable()
    precondition(changes == [SquirrelInstaller.parentID, Mode.hans.rawValue])
    precondition(installer.enabledModes() == [.hans] && selected == keyboard.name as String)
    installer.select()
    precondition(selection == Mode.hans.rawValue)
    selection = nil
    installer.select()
    precondition(selection == nil)
    installer.disable()
    precondition(keyboard.enabled && unrelated.enabled)
    precondition(changes.allSatisfy(ids.contains))

    // Keep a previously selected Traditional mode. If no mode is selected
    // and Simplified is unavailable, skip it without changing the catalog.
    catalog = ids.map { TISInputSource($0, true) }
    selected = Mode.hant.rawValue
    changes.removeAll()
    installer.enable()
    installer.select()
    precondition(selection == nil && changes.isEmpty)
    selected = nil
    catalog[1].selectable = false
    installer.select()
    precondition(selection == Mode.hant.rawValue && changes.isEmpty)
  }
}
