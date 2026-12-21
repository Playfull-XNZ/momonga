import AppKit
import Carbon

// Only HotKeyManager resolves these nested types. The rest of the test
// executable keeps AppKit's event types, including the settings controls.
extension HotKeyManager {
  enum CGEventSource {
    static func flagsState(_ source: CGEventSourceStateID) -> CGEventFlags { [] }
    static func secondsSinceLastEventType(_ source: CGEventSourceStateID, eventType: CGEventType) -> Double { 60 }
  }

  struct NSEvent {
    typealias ModifierFlags = AppKit.NSEvent.ModifierFlags
    let type: AppKit.NSEvent.EventType
    var modifierFlags: ModifierFlags = []
    let timestamp = ProcessInfo.processInfo.systemUptime
    let subtype = AppKit.NSEvent.EventSubtype(rawValue: 0)!
    let data1 = 0

    static var local: ((NSEvent) -> NSEvent?)?
    static var global: ((NSEvent) -> Void)?
    static var available = true

    static func addLocalMonitorForEvents(matching mask: AppKit.NSEvent.EventTypeMask,
                                         handler: @escaping (NSEvent) -> NSEvent?) -> Any? {
      precondition(local == nil && mask.contains(.flagsChanged))
      local = handler
      return "local"
    }

    static func addGlobalMonitorForEvents(matching mask: AppKit.NSEvent.EventTypeMask,
                                          handler: @escaping (NSEvent) -> Void) -> Any? {
      precondition(global == nil && mask.contains(.flagsChanged))
      guard available else { return nil }
      global = handler
      return "global"
    }

    static func removeMonitor(_ token: Any) {
      switch token as? String {
      case "local": local = nil
      case "global": global = nil
      default: preconditionFailure("Unknown monitor")
      }
    }
  }
}

/// Tests the event path with synthetic timestamps and registration results, without
/// taking over any system shortcuts or generating any keyboard events.
enum HotKeyManagerTests {
  @MainActor static func run() {
    verifyRegistration()
    verifyStandaloneKeys()
    verifyModifierOverlap()
    verifyRegressions()
    verifyFnBoundaries()
    verifyGestureTraces()
    verifyOwnership()
    verifyDelayedReleaseAndSleep()
    verifyFirstGlobalEvent()
    verifyEscapeRelease()
    verifySecureInputHold()
  }

  // A held Fn reaches its press while the probe reports no Secure Input, even when the system
  // flag is on, as on a locked Mac. Secure Input reported during a hold still drops it.
  @MainActor private static func verifySecureInputHold() {
    typealias Event = HotKeyManager.NSEvent
    for initiallySecure in [false, true] {
      var secure = initiallySecure
      var events: [String] = []
      let manager = HotKeyManager(testCenter: NotificationCenter())
      manager.secureInput = { secure }
      precondition(manager.registerMain([.fnSpec]).isEmpty)
      manager.onMainPressed = { _, _ in events.append("press") }
      manager.onMainReleased = { _, _ in events.append("release") }
      manager.onMainCancelled = { _, _ in events.append("cancel") }
      guard let global = Event.global else { preconditionFailure("No modifier monitor") }
      global(Event(type: .flagsChanged, modifierFlags: .function))
      usleep(60_000)
      manager.testPoll(flags: .maskSecondaryFn)
      precondition(events == (initiallySecure ? [] : ["press"]), "Secure Input probe ignored: \(events)")
      secure = true
      manager.testPoll(flags: .maskSecondaryFn)
      precondition(events == (initiallySecure ? [] : ["press", "cancel"]), "Fn hold kept under Secure Input: \(events)")
      manager.unregisterMain()
      precondition(Event.global == nil && Event.local == nil)
    }
  }

  @MainActor private static func verifyFirstGlobalEvent() {
    typealias Event = HotKeyManager.NSEvent
    defer { Event.available = true }
    let center = NotificationCenter()
    let manager = HotKeyManager(testCenter: center, held: .fnSpec, verified: true)
    let idle = Event(type: .flagsChanged)
    let media = Event(type: .systemDefined)
    var stale: ((Event) -> Void)?
    for keys: [HotKeySpec] in [[.fnSpec], [.rightOptionSpec], [.fnSpec, .rightCommandSpec]] {
      for available in [true, false] {
        Event.available = available
        precondition(manager.registerMain(keys).isEmpty)
        let fallback = !available || keys.contains(.fnSpec) ? 35 : 55
        precondition(manager.testPollInterval == fallback)
        stale?(idle)
        precondition(Event.local?(idle) != nil && manager.testPollInterval == fallback)
        precondition((Event.global != nil) == available)
        if let global = Event.global {
          stale = global
          for wake in [NSWorkspace.didWakeNotification, Notification.Name("com.apple.screenIsUnlocked")] {
            global(media)
            precondition(manager.testPollInterval == fallback)
            global(idle)
            precondition(manager.testPollInterval == 0)
            center.post(name: wake, object: nil)
            precondition(manager.testPollInterval == fallback)
          }
        }
        manager.unregisterMain()
        precondition(Event.global == nil && Event.local == nil && manager.testPollInterval == 0)
      }
    }
  }

  // Every prefix of each trace must be balanced. Reset closes every open
  // gesture exactly once, including gestures pending when a lock interrupts.
  private static func verifyGestureTraces() {
    let fn = CGEventFlags.maskSecondaryFn
    let cmd = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
    let samples: [(CGEventFlags, HotKeyRouter.Source, TimeInterval)] = [
      (fn, .event, 0.02), (fn, .poll, 0.03), (cmd, .event, 0.35),
      (cmd.union(fn), .event, 0.05), ([], .poll, 0.16), ([], .event, 0.02), ([], .resign, 0.01)
    ]
    var router = HotKeyRouter()
    precondition(router.register([.fnSpec, .rightCommandSpec]) { _, _ in noErr }.isEmpty)
    func visit(_ current: HotKeyRouter, _ active: Set<HotKeySpec>, _ now: TimeInterval, _ depth: Int) {
      var reset = current
      var pending = active
      for event in reset.resetTransientState(now: now) {
        guard case .cancel(let key, _) = event else { preconditionFailure("Unexpected reset event") }
        precondition(pending.remove(key) != nil)
      }
      precondition(pending.isEmpty && !reset.holdingModifier && reset.resetTransientState(now: now).isEmpty)
      guard depth > 0 else { return }
      for (flags, source, delay) in samples {
        var next = current
        var down = active
        let events = next.update(flags: flags, now: now + delay, keyIdle: 10, source: source)
        for event in events {
          switch event {
          case .press(let key, let time):
            precondition(time <= now + delay && down.insert(key).inserted)
          case .release(let key, _), .cancel(let key, _): precondition(down.remove(key) != nil)
          case .escape: preconditionFailure("Unexpected Escape")
          }
        }
        visit(next, down, now + delay, depth - 1)
      }
    }
    visit(router, [], 0, 5)
  }

  @MainActor private static func verifyEscapeRelease() {
    let manager = HotKeyManager(testCenter: NotificationCenter(), held: .fnSpec, verified: true)
    var stale: [(TimeInterval) -> Bool] = []
    for key in [HotKeySpec.fnSpec, .defaultSpec, .rightOptionSpec] {
      for mode in TriggerMode.allCases {
        for locked in [false, true] {
          var session: DictationShortcutSession = locked ? .locked : .pressed(key, mode, 1)
          let escape = manager.testEscapeProbe()
          // Late notifications from earlier recordings cannot consume Escape or
          // start the new registration's repeat suppression interval.
          precondition(stale.allSatisfy { !$0(1) })
          precondition(escape(1))
          precondition(!escape(1.349) && escape(1.351))
          stale.append(escape)
          precondition(DictationCoordinator.beginProcessing(&session, hotKeys: manager))
          precondition(session == .idle && !DictationCoordinator.beginProcessing(&session, hotKeys: manager))
          for elapsed in [0.36, 1, 15, 60, 180, 600] {
            precondition(!escape(1 + elapsed))
          }
        }
      }
    }
  }

  @MainActor private static func verifyDelayedReleaseAndSleep() {
    for delay in stride(from: 150, through: 600, by: 10) {
      for released in [1.08, 1.25, 1.349, 1.351, 1.55] {
        let event = HotKeyManager.eventTimestamp(released, uptime: released + Double(delay) / 1000)
        var gesture = DictationShortcutSession.idle
        precondition(gesture.press(.fnSpec, mode: .smart, now: 1) == .start)
        precondition(gesture.release(.fnSpec, now: event, hasText: true, cancelled: false) ==
                     (released < 1.35 ? .lock : .finish))
      }
    }
    for invalid in [Double.nan, .infinity, -1, 0, 5, 10.25, 11] {
      precondition(HotKeyManager.eventTimestamp(invalid, uptime: 10) == 10)
    }
    let reset: [Notification.Name] = [NSWorkspace.willSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification,
      Notification.Name("com.apple.screenIsLocked")]
    let wake = [NSWorkspace.didWakeNotification, Notification.Name("com.apple.screenIsUnlocked")]
    for name in reset + wake {
      for verified in [true, false] {
        let center = NotificationCenter()
        let manager = HotKeyManager(testCenter: center, held: .fnSpec, verified: verified)
        var cancels: [HotKeySpec] = []
        manager.onMainCancelled = { key, _ in cancels.append(key) }
        precondition(manager.testPollInterval == 25)
        for _ in 0..<2 {
          center.post(name: name, object: nil)
          precondition(cancels == [.fnSpec])
          precondition(manager.testPollInterval == (verified && !wake.contains(name) ? 0 : 35))
        }
        manager.unregisterMain()
        precondition(manager.testPollInterval == 0)
      }
    }
  }

  private static func verifyOwnership() {
    let keys: [HotKeySpec] = [.fnSpec, .defaultSpec, .rightOptionSpec, .rightCommandSpec]
    for owner in keys {
      for mode in TriggerMode.allCases where !owner.requiresHold || mode == .hold {
        var pressed = DictationShortcutSession.idle
        precondition(pressed.press(owner, mode: mode, now: 0) == .start)
        for elapsed in [0.0, 0.12.nextDown, 0.12, 0.12.nextUp, 0.35.nextDown, 0.35, 0.35.nextUp, 3] {
          for key in keys {
            var repeatPress = pressed
            let recover = owner == key && elapsed >= 0.35
            precondition(repeatPress.press(key, mode: mode, now: elapsed) == (recover ? .finish : .ignore))
            for text in [false, true] {
              for cancelled in [false, true] {
                var session = pressed
                let action = session.release(key, now: elapsed, hasText: text, cancelled: cancelled)
                if key != owner {
                  precondition(action == .ignore && session == pressed)
                } else if cancelled || (mode == .hold && !owner.requiresHold && !text && elapsed < 0.12) {
                  precondition(action == .cancel)
                } else if mode == .toggle || (mode == .smart && elapsed < 0.35) {
                  precondition(action == .lock && session.handsFree)
                  for stop in keys { precondition(session.press(stop, mode: mode, now: elapsed + 1) == .finish) }
                } else {
                  precondition(action == .finish)
                }
              }
            }
          }
        }
      }
    }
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
    precondition(router.carbon(id: binding, pressed: true, now: 0.1) == [.press(combo, 0.1)])
    precondition(router.update(flags: right, now: 0.5, keyIdle: 30, source: .poll).isEmpty)
    precondition(router.carbon(id: binding, pressed: false, now: 0.55) == [.release(combo, 0.55)])
    precondition(router.update(flags: [], now: 0.6, keyIdle: 30, source: .event).isEmpty)
    precondition(router.update(flags: right, now: 1, keyIdle: 30, source: .event).isEmpty)
    precondition(router.update(flags: right, now: 1.4, keyIdle: 30, source: .poll) == [.press(.rightCommandSpec, 1.4)])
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
    precondition(router.carbon(id: ids[conflict]!, pressed: true, now: 1.0).isEmpty)
    precondition(router.carbon(id: a, pressed: true, now: 1.0) == [.press(first, 1.0)])
    precondition(router.carbon(id: a, pressed: true, now: 1.1).isEmpty)
    precondition(router.carbon(id: b, pressed: true, now: 1.2) == [.press(second, 1.2)])
    precondition(router.carbon(id: b, pressed: false, now: 1.3) == [.release(second, 1.3)])
    precondition(router.carbon(id: b, pressed: false, now: 1.4).isEmpty)

    let oldEscape = router.registerEscape()
    precondition(router.carbon(id: oldEscape, pressed: true, now: 2.0) == [.escape])
    precondition(router.carbon(id: oldEscape, pressed: true, now: 2.1).isEmpty)
    router.unregisterEscape()
    let newEscape = router.registerEscape()
    precondition(router.carbon(id: oldEscape, pressed: true, now: 2.2).isEmpty)
    precondition(router.unregister(now: 2.5) == [.cancel(first, 2.5)])
    precondition(!router.hasModifiers)
    precondition(router.carbon(id: newEscape, pressed: true, now: 2.6) == [.escape])
    router.unregisterEscape()
    var newID: UInt32 = 0
    precondition(router.register([second]) { id, _ in newID = id; return noErr }.isEmpty)
    precondition(router.carbon(id: a, pressed: false, now: 3.0).isEmpty)
    precondition(router.carbon(id: b, pressed: true, now: 3.1).isEmpty)
    precondition(router.carbon(id: newID, pressed: true, now: 3.2) == [.press(second, 3.2)])
    precondition(router.carbon(id: newID, pressed: false, now: 3.3) == [.release(second, 3.3)])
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
                idle: TimeInterval = 60, pointerIdle: TimeInterval = 60, suppress: Bool = false) -> [HotKeyRouter.Event] {
      router.update(flags: flags, now: time, keyIdle: idle, pointerIdle: pointerIdle, source: source, suppress: suppress)
    }
    precondition(sample(0, command, suppress: true).isEmpty)
    precondition(sample(0.4, command).isEmpty)
    precondition(sample(0.5, []).isEmpty)
    precondition(sample(1, command, .event).isEmpty)
    precondition(sample(1.31, command) == [.press(.rightCommandSpec, 1.31)])
    precondition(sample(1.32, command, .event).isEmpty)
    precondition(sample(1.4, command.union(option), .event) == [.cancel(.rightCommandSpec, 1.4)])
    precondition(sample(1.8, option).isEmpty)
    precondition(sample(1.9, [], .event).isEmpty)
    precondition(sample(2, option).isEmpty)
    precondition(sample(2.4, option) == [.press(.rightOptionSpec, 2.4)])
    precondition(sample(2.6, []) == [.release(.rightOptionSpec, 2.6)])
    precondition(sample(3, fn, .event).isEmpty)
    precondition(sample(3.02, [], .event) == [.press(.fnSpec, 3.0), .release(.fnSpec, 3.02)])
    precondition(sample(4, fn, .event).isEmpty)
    precondition(sample(4.07, []) == [.press(.fnSpec, 4.0)])
    precondition(sample(4.15, fn, .event).isEmpty)
    precondition(sample(4.2, [], .resign) == [.release(.fnSpec, 4.2)])
    precondition(sample(5, fn).isEmpty)
    precondition(sample(5.02, fn, idle: 0.01).isEmpty)
    precondition(sample(5.2, []).isEmpty)
    precondition(sample(6, option).isEmpty)
    precondition(sample(6.35, option) == [.press(.rightOptionSpec, 6.35)])
    precondition(router.unregister(now: 6.4) == [.cancel(.rightOptionSpec, 6.4)])
    precondition(!router.holdingModifier && sample(6.5, []).isEmpty)

    // Fast-typing right after releasing an alphanumeric key (10ms before press) must NOT suppress
    // event-driven right-modifier hold, whereas a keystroke AFTER the press MUST suppress it.
    precondition(router.register([.rightOptionSpec]) { _, _ in noErr }.isEmpty)
    precondition(sample(10.0, option, .event, idle: 0.01).isEmpty)
    precondition(sample(10.35, option, .poll, idle: 0.36) == [.press(.rightOptionSpec, 10.35)])
    precondition(sample(10.5, [], .event, idle: 0.51) == [.release(.rightOptionSpec, 10.5)])
    // Keystroke after press (`idle: 0.05` at `t=11.35` => last key at 11.30 > press at 11.0) suppresses.
    precondition(sample(11.0, option, .event, idle: 1.0).isEmpty)
    precondition(sample(11.35, option, .poll, idle: 0.05).isEmpty)
    precondition(sample(11.5, [], .event, idle: 0.2).isEmpty)
    // Sleep/wake transient reset clears held state cleanly.
    precondition(sample(12.0, option, .event, idle: 1.0).isEmpty)
    precondition(router.holdingModifier)
    precondition(router.resetTransientState(now: 12.1).isEmpty)
    precondition(!router.holdingModifier)
  }

  // A poll that loses Fn before activation must never synthesize a press.
  // Resigning the app may release an existing press but cannot create a new one.
  private static func verifyFnBoundaries() {
    var start = HotKeyRouter()
    precondition(start.register([.fnSpec]) { _, _ in noErr }.isEmpty)
    precondition(start.update(flags: .maskSecondaryFn, now: 0, keyIdle: 10, source: .event).isEmpty)
    for ms in 1...80 {
      let lastDown = Double(ms) / 1000
      for idle in [0.0, 10.0] {
        var held = start
        let active = ms >= 45 && idle > 0
        let pressed = held.update(flags: .maskSecondaryFn, now: lastDown, keyIdle: idle, source: .poll)
        precondition(pressed == (active ? [.press(.fnSpec, 0)] : []))
        for delay in [0.001, 0.01, 0.02, 0.05, 0.1] {
          let up = lastDown + delay
          var lost = held
          for gap in [0, 0.025, 0.05, 0.10, 0.149] {
            precondition(lost.update(flags: [], now: up + gap, keyIdle: 10, source: .poll).isEmpty)
            precondition(lost.holdingModifier)
          }
          let expired = up + 0.151
          let cancelled = lost.update(flags: [], now: expired, keyIdle: 10, source: .poll)
          precondition(cancelled == (active ? [.cancel(.fnSpec, expired)] : []))
          precondition(!lost.holdingModifier && lost.resetTransientState(now: expired).isEmpty)
          var resigned = held
          let released = resigned.update(flags: [], now: up, keyIdle: 10, source: .resign)
          precondition(released == (active ? [.release(.fnSpec, up)] : []))
          precondition(!resigned.holdingModifier && resigned.resetTransientState(now: up).isEmpty)
        }
      }
    }
  }

  private static func verifyRegressions() {
    // 1. Inertial .scrollWheel and .keyUp rollover must NEVER be sampled for suppression.
    precondition(!HotKeyManager.activityKeyEventTypes.contains(.keyUp))
    precondition(HotKeyManager.activityKeyEventTypes.contains(.keyDown))
    precondition(!HotKeyManager.activityPointerEventTypes.contains(.scrollWheel))

    // 2. Only the media subtype and down state count, independent of key ID and flags.
    for subtype: Int16 in [0, 7, 8, 9, .max] {
      for state in 0...255 {
        for other in [0, 0x1234_0001, 0xFFFF_00FF] {
          let media = HotKeyManager.isSystemMediaKeyDown(subtypeRawValue: subtype, data1: state << 8 | other)
          precondition(media == (subtype == 8 && state == 10))
        }
      }
    }

    // 3. Later events cannot suppress the gesture that was already released.
    for lag in [0.0, 0.02, 0.15, 0.60] {
      for raw in [lag.nextDown, lag, lag.nextUp, lag + 1, .infinity, .nan] where !(raw < 0) {
        let expected = raw.isFinite && raw >= lag ? raw - lag : .greatestFiniteMagnitude
        precondition(HotKeyManager.adjustIdle(raw, lag: lag) == expected)
      }
    }

    // 4. Active Fn hold is NOT cancelled by mouse clicks (pointerIdle small) when no keyDown occurred.
    var fnRouter = HotKeyRouter()
    precondition(fnRouter.register([.fnSpec]) { _, _ in noErr }.isEmpty)
    precondition(fnRouter.update(flags: .maskSecondaryFn, now: 1.0, keyIdle: 10.0, pointerIdle: 0.001, source: .event).isEmpty)
    precondition(fnRouter.update(flags: .maskSecondaryFn, now: 1.05, keyIdle: 10.0, pointerIdle: 0.001, source: .poll) == [.press(.fnSpec, 1.0)])
    precondition(fnRouter.update(flags: [], now: 1.5, keyIdle: 10.0, pointerIdle: 0.001, source: .event) == [.release(.fnSpec, 1.5)])

    // 5a. Fn poll-omission keyboard (flagsState omits Fn) must NOT cut off dictation at 200ms.
    precondition(fnRouter.update(flags: .maskSecondaryFn, now: 10.0, keyIdle: 10.0, source: .event).isEmpty)
    precondition(fnRouter.update(flags: [], now: 10.05, keyIdle: 10.0, source: .poll) == [.press(.fnSpec, 10.0)])
    precondition(fnRouter.update(flags: [], now: 10.15, keyIdle: 10.0, source: .poll).isEmpty)
    precondition(fnRouter.update(flags: [], now: 10.25, keyIdle: 10.0, source: .poll).isEmpty)
    precondition(fnRouter.update(flags: [], now: 11.00, keyIdle: 10.0, source: .poll).isEmpty)
    precondition(fnRouter.holdingModifier)
    precondition(fnRouter.update(flags: [], now: 11.20, keyIdle: 10.0, source: .event) == [.release(.fnSpec, 11.20)])
    precondition(!fnRouter.holdingModifier)

    // 5b. Zero-permission poll-mode Fn+Backspace lag slop suppresses false tap without blocking event-driven taps.
    precondition(fnRouter.update(flags: .maskSecondaryFn, now: 14.00, keyIdle: 60.0, source: .poll).isEmpty)
    precondition(fnRouter.update(flags: [], now: 14.025, keyIdle: 0.045, source: .poll).isEmpty)
    precondition(!fnRouter.holdingModifier)
    // Event-driven Fn tap right after typing (20ms earlier) still succeeds (slop == 0).
    precondition(fnRouter.update(flags: .maskSecondaryFn, now: 15.00, keyIdle: 60.0, source: .event).isEmpty)
    precondition(fnRouter.update(flags: [], now: 15.02, keyIdle: 0.04, source: .event) == [.press(.fnSpec, 15.00), .release(.fnSpec, 15.02)])

    // 6. Poll-mode Right Option with 60ms slop rejects Option+Backspace (detected 55ms late).
    var optRouter = HotKeyRouter()
    let option = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
    precondition(optRouter.register([.rightOptionSpec]) { _, _ in noErr }.isEmpty)
    // Backspace pressed at t=20.010, poll sees Right Option at t=20.055; next poll at t=20.080 has keyIdle=0.070.
    // now - since + 0.075 = 0.025 + 0.075 = 0.100 > 0.070 => suppressed!
    precondition(optRouter.update(flags: option, now: 20.055, keyIdle: 0.045, source: .poll).isEmpty)
    precondition(optRouter.update(flags: option, now: 20.080, keyIdle: 0.070, source: .poll).isEmpty)
    precondition(optRouter.update(flags: option, now: 20.400, keyIdle: 0.390, source: .poll).isEmpty)
    precondition(optRouter.update(flags: [], now: 20.500, keyIdle: 0.490, source: .poll).isEmpty)

    // 7. Right modifier guards against missing generic flag, and preserves event-owned hold when poll omits device bit.
    var cmdRouter = HotKeyRouter()
    let rightCmd = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
    precondition(cmdRouter.register([.rightCommandSpec]) { _, _ in noErr }.isEmpty)
    // Stray device bit 0x10 without .maskCommand is ignored.
    precondition(cmdRouter.update(flags: CGEventFlags(rawValue: 0x10), now: 30.0, keyIdle: 10.0, source: .event).isEmpty)
    precondition(!cmdRouter.holdingModifier)
    // Event-owned Right Command survives poll frames that have .maskCommand without 0x10.
    precondition(cmdRouter.update(flags: rightCmd, now: 31.0, keyIdle: 10.0, source: .event).isEmpty)
    precondition(cmdRouter.update(flags: .maskCommand, now: 31.35, keyIdle: 10.0, source: .poll) == [.press(.rightCommandSpec, 31.35)])
    precondition(cmdRouter.update(flags: [], now: 31.50, keyIdle: 10.0, source: .poll) == [.release(.rightCommandSpec, 31.50)])

    // 8. Carbon hotkey stale-press recovery after missed key-up release.
    var carbonRouter = HotKeyRouter()
    var comboID: UInt32 = 0
    precondition(carbonRouter.register([.defaultSpec]) { id, _ in comboID = id; return noErr }.isEmpty)
    precondition(carbonRouter.carbon(id: comboID, pressed: true, now: 50.0) == [.press(.defaultSpec, 50.0)])
    precondition(carbonRouter.carbon(id: comboID, pressed: true, now: 50.1).isEmpty)
    precondition(carbonRouter.carbon(id: comboID, pressed: true, now: 51.0) == [.press(.defaultSpec, 51.0)])

    // 9. DictationShortcutSession: requiresHold skips <0.12s cancel, and event timestamps preserve tap-to-lock across main-thread stalls.
    var holdSession = DictationShortcutSession.idle
    precondition(holdSession.press(.rightOptionSpec, mode: .hold, now: 100.0) == .start)
    precondition(holdSession.release(.rightOptionSpec, now: 100.05, hasText: false, cancelled: false) == .finish)

    var fnHoldSession = DictationShortcutSession.idle
    precondition(fnHoldSession.press(.fnSpec, mode: .hold, now: 100.0) == .start)
    precondition(fnHoldSession.release(.fnSpec, now: 100.05, hasText: false, cancelled: false) == .cancel)

    // Simulate a 30ms Fn tap whose events carry real hardware timestamps (200.00 -> 200.03),
    // even if @MainActor delivery is delayed by 500ms due to CoreAudio startup.
    var smartRouter = HotKeyRouter()
    precondition(smartRouter.register([.fnSpec]) { _, _ in noErr }.isEmpty)
    precondition(smartRouter.update(flags: .maskSecondaryFn, now: 200.00, keyIdle: 10.0, source: .event).isEmpty)
    let tapEvents = smartRouter.update(flags: [], now: 200.03, keyIdle: 10.0, source: .event)
    precondition(tapEvents == [.press(.fnSpec, 200.00), .release(.fnSpec, 200.03)])
    var smartSession = DictationShortcutSession.idle
    if case let .press(k1, t1) = tapEvents[0], case let .release(k2, t2) = tapEvents[1] {
      precondition(smartSession.press(k1, mode: .smart, now: t1) == .start)
      precondition(smartSession.release(k2, now: t2, hasText: false, cancelled: false) == .lock)
      precondition(smartSession.handsFree)
    } else {
      preconditionFailure("Expected press and release events with timestamps")
    }

    // Stale-press recovery after missed key-up works in ALL trigger modes (.toggle, .smart, .hold).
    for mode in [TriggerMode.toggle, .smart, .hold] {
      var session = DictationShortcutSession.idle
      precondition(session.press(.defaultSpec, mode: mode, now: 300.0) == .start)
      precondition(session.press(.defaultSpec, mode: mode, now: 300.1) == .ignore)
      precondition(session.press(.fnSpec, mode: mode, now: 301.0) == .ignore)
      precondition(session.press(.defaultSpec, mode: mode, now: 301.0) == .finish)
    }
  }
}
