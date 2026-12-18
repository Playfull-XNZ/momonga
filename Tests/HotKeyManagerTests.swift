import AppKit
import Carbon

/// Tests the event path with synthetic timestamps and registration results, without
/// taking over any system shortcuts or generating any keyboard events.
enum HotKeyManagerTests {
  @MainActor static func run() {
    verifyRegistration()
    verifyStandaloneKeys()
    verifyModifierOverlap()
  }

  private static func verifyModifierOverlap() {
    var router = HotKeyRouter()
    let combo = HotKeySpec(keyCode: UInt32(kVK_ANSI_D), carbonModifiers: UInt32(cmdKey))
    let right = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
    var binding: UInt32 = 0
    let failures = router.register([.rightCommandSpec, combo]) { id, _ in
      binding = id
      return noErr
    }
    precondition(failures.isEmpty)
    precondition(router.update(flags: right, now: 0, keyIdle: 30, source: .event).isEmpty)
    precondition(router.carbon(id: binding, pressed: true) == [.press(combo)])
    precondition(router.update(flags: right, now: 0.5, keyIdle: 30, source: .poll).isEmpty)
    precondition(router.carbon(id: binding, pressed: false) == [.release(combo)])
    precondition(router.update(flags: [], now: 0.6, keyIdle: 30, source: .event).isEmpty)
    precondition(router.update(flags: right, now: 1, keyIdle: 30, source: .event).isEmpty)
    precondition(router.update(flags: right, now: 1.4, keyIdle: 30, source: .poll) == [.press(.rightCommandSpec)])
  }

  private static func verifyRegistration() {
    var router = HotKeyRouter()
    var ids: [HotKeySpec: UInt32] = [:]
    let first = HotKeySpec.defaultSpec
    let second = HotKeySpec(keyCode: UInt32(kVK_F10), carbonModifiers: 0)
    let conflict = HotKeySpec(keyCode: UInt32(kVK_F11), carbonModifiers: 0)
    let escape = HotKeySpec(keyCode: UInt32(kVK_Escape), carbonModifiers: 0)
    let failures = router.register([first, .fnSpec, conflict, first, .rightCommandSpec, second, escape]) { id, spec in
      precondition(ids.updateValue(id, forKey: spec) == nil)
      return spec == conflict ? OSStatus(eventHotKeyExistsErr) : noErr
    }
    precondition(failures == [conflict: OSStatus(eventHotKeyExistsErr), escape: OSStatus(paramErr)])
    precondition(ids.count == 3 && Set(ids.values).count == 3 && router.hasModifiers)
    let a = ids[first]!, b = ids[second]!
    precondition(router.carbon(id: ids[conflict]!, pressed: true).isEmpty)
    precondition(router.carbon(id: a, pressed: true) == [.press(first)])
    precondition(router.carbon(id: a, pressed: true).isEmpty)
    precondition(router.carbon(id: b, pressed: true) == [.press(second)])
    precondition(router.carbon(id: b, pressed: false) == [.release(second)])
    precondition(router.carbon(id: b, pressed: false).isEmpty)

    let oldEscape = router.registerEscape()
    precondition(router.carbon(id: oldEscape, pressed: true) == [.escape])
    precondition(router.carbon(id: oldEscape, pressed: true).isEmpty)
    router.unregisterEscape()
    let newEscape = router.registerEscape()
    precondition(router.carbon(id: oldEscape, pressed: true).isEmpty)
    precondition(router.unregister() == [.cancel(first)])
    precondition(!router.hasModifiers)
    precondition(router.carbon(id: newEscape, pressed: true) == [.escape])
    router.unregisterEscape()
    var newID: UInt32 = 0
    precondition(router.register([second]) { id, _ in newID = id; return noErr }.isEmpty)
    precondition(router.carbon(id: a, pressed: false).isEmpty)
    precondition(router.carbon(id: b, pressed: true).isEmpty)
    precondition(router.carbon(id: newID, pressed: true) == [.press(second)])
    precondition(router.carbon(id: newID, pressed: false) == [.release(second)])
  }

  private static func verifyStandaloneKeys() {
    var router = HotKeyRouter()
    let command = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
    let option = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
    let fn = CGEventFlags.maskSecondaryFn
    precondition(router.register([.fnSpec, .rightOptionSpec, .rightCommandSpec]) { _, _ in
      preconditionFailure("Standalone modifiers must not register with Carbon")
    }.isEmpty)

    func sample(_ time: TimeInterval, _ flags: CGEventFlags, _ source: HotKeyRouter.Source = .poll,
                idle: TimeInterval = 60, suppress: Bool = false) -> [HotKeyRouter.Event] {
      router.update(flags: flags, now: time, keyIdle: idle, source: source, suppress: suppress)
    }
    precondition(sample(0, command, suppress: true).isEmpty)
    precondition(sample(0.4, command).isEmpty)
    precondition(sample(0.5, []).isEmpty)
    precondition(sample(1, command, .event).isEmpty)
    precondition(sample(1.31, command) == [.press(.rightCommandSpec)])
    precondition(sample(1.32, command, .event).isEmpty)
    precondition(sample(1.4, command.union(option), .event) == [.cancel(.rightCommandSpec)])
    precondition(sample(1.8, option).isEmpty)
    precondition(sample(1.9, [], .event).isEmpty)
    precondition(sample(2, option).isEmpty)
    precondition(sample(2.4, option) == [.press(.rightOptionSpec)])
    precondition(sample(2.6, []) == [.release(.rightOptionSpec)])
    precondition(sample(3, fn, .event).isEmpty)
    precondition(sample(3.02, [], .event) == [.press(.fnSpec), .release(.fnSpec)])
    precondition(sample(4, fn, .event).isEmpty)
    precondition(sample(4.07, []) == [.press(.fnSpec)])
    precondition(sample(4.15, fn, .event).isEmpty)
    precondition(sample(4.2, [], .resign) == [.release(.fnSpec)])
    precondition(sample(5, fn).isEmpty)
    precondition(sample(5.02, fn, idle: 0.01).isEmpty)
    precondition(sample(5.2, []).isEmpty)
    precondition(sample(6, option).isEmpty)
    precondition(sample(6.35, option) == [.press(.rightOptionSpec)])
    precondition(router.unregister() == [.cancel(.rightOptionSpec)])
    precondition(!router.holdingModifier && sample(6.5, []).isEmpty)

    // Fast-typing right after releasing an alphanumeric key (10ms before press) must NOT suppress
    // event-driven right-modifier hold, whereas a keystroke AFTER the press MUST suppress it.
    precondition(router.register([.rightOptionSpec]) { _, _ in noErr }.isEmpty)
    precondition(sample(10.0, option, .event, idle: 0.01).isEmpty)
    precondition(sample(10.35, option, .poll, idle: 0.36) == [.press(.rightOptionSpec)])
    precondition(sample(10.5, [], .event, idle: 0.51) == [.release(.rightOptionSpec)])
    // Keystroke after press (`idle: 0.05` at `t=11.35` => last key at 11.30 > press at 11.0) suppresses.
    precondition(sample(11.0, option, .event, idle: 1.0).isEmpty)
    precondition(sample(11.35, option, .poll, idle: 0.05).isEmpty)
    precondition(sample(11.5, [], .event, idle: 0.2).isEmpty)
    // Sleep/wake transient reset clears held state cleanly.
    precondition(sample(12.0, option, .event, idle: 1.0).isEmpty)
    precondition(router.holdingModifier)
    precondition(router.resetTransientState().isEmpty)
    precondition(!router.holdingModifier)
  }
}
