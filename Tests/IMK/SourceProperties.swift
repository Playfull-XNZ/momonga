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
  init(_ name: String, _ enabled: Bool) { self.name = name as CFString; self.enabled = enabled }
}
private var catalog = [TISInputSource]()
private var registrations = 0
private var selection: String?
func TISCreateInputSourceList(_ filter: CFDictionary?, _ all: Bool) -> Unmanaged<CFArray>? {
  .passRetained(catalog as CFArray)
}
func TISCopyCurrentKeyboardInputSource() -> Unmanaged<TISInputSource>? {
  catalog.last.map { .passRetained($0) }
}
func TISGetInputSourceProperty(_ item: TISInputSource, _ key: CFString) -> UnsafeMutableRawPointer? {
  if key == kTISPropertyInputSourceID { return Unmanaged.passUnretained(item.name).toOpaque() }
  let value = key == kTISPropertyInputSourceIsEnabled ? item.enabled : key == kTISPropertyInputSourceIsSelectCapable
  return Unmanaged.passUnretained(value ? kCFBooleanTrue! : kCFBooleanFalse!).toOpaque()
}
@discardableResult func TISRegisterInputSource(_ url: CFURL) -> OSStatus {
  registrations += 1
  catalog.append(TISInputSource(SquirrelInstaller.parentID, false))
  return noErr
}
func TISEnableInputSource(_ s: TISInputSource) -> OSStatus { s.enabled = true; return noErr }
func TISDisableInputSource(_ s: TISInputSource) -> OSStatus { s.enabled = false; return noErr }
func TISSelectInputSource(_ s: TISInputSource) -> OSStatus { selection = s.name as String; return noErr }

@main enum SourceProperties {
  static func main() {
    typealias Mode = SquirrelInstaller.InputMode
    let installer = SquirrelInstaller()
    let ids = [SquirrelInstaller.parentID, Mode.hans.rawValue, Mode.hant.rawValue]
    for order in [[true, false], [false, true], [true, true]] {
      catalog = ids.flatMap { id in order.map { TISInputSource(id, $0) } }
      selection = nil
      installer.register()
      installer.select()
      precondition(registrations == 0 && Set(installer.enabledModes()) == Set(Mode.allCases))
      precondition(selection == Mode.hans.rawValue)
    }
    // 0 missing, 1 registered but disabled, 2 enabled.
    for parent in 0...2 {
      for hans in 0...2 {
        for hant in 0...2 {
          let states = [parent, hans, hant]
          catalog = zip(ids, states).compactMap { $1 == 0 ? nil : TISInputSource($0, $1 == 2) }
          let modes = Set(Mode.allCases.filter { parent == 2 && ($0 == .hans ? hans : hant) == 2 })
          for _ in 0..<16 {
            autoreleasepool {
              precondition(Set(installer.enabledModes()) == modes, "Inconsistent parent and mode: \(states)")
              precondition(SquirrelInstaller.currentInputSourceID() == catalog.last.map { $0.name as String })
            }
          }
          selection = nil
          installer.select()
          precondition((selection == Mode.hans.rawValue) == modes.contains(.hans))
          registrations = 0
          for _ in 0...2 { installer.register() }
          precondition(registrations == (parent == 0 ? 1 : 0))
          installer.enable()
          let active = Set(installer.enabledModes())
          if modes.isEmpty && hans > 0 { precondition(active.contains(.hans)) }
          if !modes.isEmpty { precondition(active == modes) }
          installer.disable(modes: [.hant])
          precondition(Set(installer.enabledModes()) == active.subtracting([.hant]))
          installer.disable()
          precondition(catalog.allSatisfy { !$0.enabled })
        }
      }
    }
  }
}
