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
    var buttonNumber = 0
    let timestamp = ProcessInfo.processInfo.systemUptime
    let subtype = AppKit.NSEvent.EventSubtype(rawValue: 0)!
    let data1 = 0

    static var local: ((NSEvent) -> NSEvent?)?
    static var global: ((NSEvent) -> Void)?
    static var available = true

    static func addLocalMonitorForEvents(matching mask: AppKit.NSEvent.EventTypeMask,
                                         handler: @escaping (NSEvent) -> NSEvent?) -> Any? {
      precondition(local == nil && (mask.contains(.flagsChanged) || mask.contains(.otherMouseDown)))
      local = handler
      return "local"
    }

    static func addGlobalMonitorForEvents(matching mask: AppKit.NSEvent.EventTypeMask,
                                          handler: @escaping (NSEvent) -> Void) -> Any? {
      precondition(global == nil && (mask.contains(.flagsChanged) || mask.contains(.otherMouseDown)))
      // Other apps' keys need Input Monitoring. Shortcuts only watch modifier flags and mouse buttons.
      precondition(!mask.contains(.keyDown) && !mask.contains(.keyUp), "A global monitor must not watch keys")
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

private extension HotKeyRouter.Event {
  var time: TimeInterval {
    switch self {
    case .press(_, let time), .release(_, let time), .cancel(_, let time): return time
    case .escape: return 0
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
    verifySideSpecificModifiers()
    verifyFnKeys()
    verifyFnKeyRegistration()
    verifyMouseButtons()
    verifyEveryTriggerMode()
    verifyCapture()
    verifyRefusals()
    verifyNames()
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
        // Every modifier shortcut can be tapped now, so taps get the faster poll whichever it is.
        let fallback = 35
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
    for key in [HotKeySpec.fnSpec, .controlOptionD, .rightOptionSpec] {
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
    let keys: [HotKeySpec] = [.fnSpec, .controlOptionD, .rightOptionSpec, .rightCommandSpec]
    for owner in keys {
      for mode in TriggerMode.allCases {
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
                } else if cancelled || (mode == .hold && !text && elapsed < 0.12) {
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
    // A modifier shortcut's press carries the time its keys went down, as Fn's always did.
    precondition(router.update(flags: right, now: 1.4, keyIdle: 30, source: .poll) == [.press(.rightCommandSpec, 1)])
  }

  private static func verifyRegistration() {
    var router = HotKeyRouter()
    var ids: [HotKeySpec: UInt32] = [:]
    let first = HotKeySpec.controlOptionD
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
    precondition(sample(1.31, command) == [.press(.rightCommandSpec, 1)])
    precondition(sample(1.32, command, .event).isEmpty)
    precondition(sample(1.4, command.union(option), .event) == [.cancel(.rightCommandSpec, 1.4)])
    precondition(sample(1.8, option).isEmpty)
    precondition(sample(1.9, [], .event).isEmpty)
    precondition(sample(2, option).isEmpty)
    precondition(sample(2.4, option) == [.press(.rightOptionSpec, 2)])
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
    precondition(sample(6.35, option) == [.press(.rightOptionSpec, 6)])
    precondition(router.unregister(now: 6.4) == [.cancel(.rightOptionSpec, 6.4)])
    precondition(!router.holdingModifier && sample(6.5, []).isEmpty)

    // Fast-typing right after releasing an alphanumeric key (10ms before press) must NOT suppress
    // event-driven right-modifier hold, whereas a keystroke AFTER the press MUST suppress it.
    precondition(router.register([.rightOptionSpec]) { _, _ in noErr }.isEmpty)
    precondition(sample(10.0, option, .event, idle: 0.01).isEmpty)
    precondition(sample(10.35, option, .poll, idle: 0.36) == [.press(.rightOptionSpec, 10)])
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

    // 6. Poll-mode Right Option with 55ms slop rejects Option+Backspace (detected 55ms late).
    var optRouter = HotKeyRouter()
    let option = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
    precondition(optRouter.register([.rightOptionSpec]) { _, _ in noErr }.isEmpty)
    // Backspace pressed at t=20.010, poll sees Right Option at t=20.055 with keyIdle=0.045.
    // now - since + 0.055 = 0 + 0.055 >= 0.045 => suppressed at once, as Fn is.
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
    precondition(cmdRouter.update(flags: .maskCommand, now: 31.35, keyIdle: 10.0, source: .poll) == [.press(.rightCommandSpec, 31.0)])
    precondition(cmdRouter.update(flags: [], now: 31.50, keyIdle: 10.0, source: .poll) == [.release(.rightCommandSpec, 31.50)])

    // 8. Carbon hotkey stale-press recovery after missed key-up release.
    var carbonRouter = HotKeyRouter()
    var comboID: UInt32 = 0
    precondition(carbonRouter.register([.controlOptionD]) { id, _ in comboID = id; return noErr }.isEmpty)
    precondition(carbonRouter.carbon(id: comboID, pressed: true, now: 50.0) == [.press(.controlOptionD, 50.0)])
    precondition(carbonRouter.carbon(id: comboID, pressed: true, now: 50.1).isEmpty)
    precondition(carbonRouter.carbon(id: comboID, pressed: true, now: 51.0) == [.press(.controlOptionD, 51.0)])

    // 9. DictationShortcutSession: a hold under 0.12s without text cancels for every shortcut, right ⌥
    // included now that it follows the trigger mode, and event timestamps preserve tap-to-lock across
    // main-thread stalls.
    var holdSession = DictationShortcutSession.idle
    precondition(holdSession.press(.rightOptionSpec, mode: .hold, now: 100.0) == .start)
    precondition(holdSession.release(.rightOptionSpec, now: 100.05, hasText: false, cancelled: false) == .cancel)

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
      precondition(session.press(.controlOptionD, mode: mode, now: 300.0) == .start)
      precondition(session.press(.controlOptionD, mode: mode, now: 300.1) == .ignore)
      precondition(session.press(.fnSpec, mode: mode, now: 301.0) == .ignore)
      precondition(session.press(.controlOptionD, mode: mode, now: 301.0) == .finish)
    }
  }

  // MARK: - Any key

  private static func flags(_ keys: ModifierKey...) -> CGEventFlags {
    CGEventFlags(rawValue: keys.reduce(0) { $0 | $1.flags.shared.rawValue | $1.flags.side })
  }

  private static func key(_ code: Int, _ modifiers: Int = 0, fn: Bool = false) -> HotKeySpec {
    HotKeySpec(.key(UInt32(code)), carbonModifiers: UInt32(modifiers), fn: fn)
  }

  // Each modifier counts by its side, alone or with others. The other side, another modifier,
  // a key or a click while held makes a chord, which never starts dictation.
  private static func verifySideSpecificModifiers() {
    let leftShift = HotKeySpec(.modifiers([.leftShift]))
    let pair = HotKeySpec(.modifiers([.leftCommand, .leftOption]))
    var router = HotKeyRouter()
    precondition(router.register([leftShift, pair]) { _, _ in
      preconditionFailure("Modifier shortcuts must not register with Carbon")
    }.isEmpty)
    func sample(_ time: TimeInterval, _ flags: CGEventFlags, _ source: HotKeyRouter.Source = .event,
                idle: TimeInterval = 60, pointerIdle: TimeInterval = 60) -> [HotKeyRouter.Event] {
      router.update(flags: flags, now: time, keyIdle: idle, pointerIdle: pointerIdle, source: source)
    }
    // A tap presses at the time the key went down.
    precondition(sample(0, flags(.leftShift)).isEmpty)
    precondition(sample(0.1, []) == [.press(leftShift, 0), .release(leftShift, 0.1)])
    // Right ⇧ is a different key, and both ⇧ keys together are a chord.
    precondition(sample(1, flags(.rightShift)).isEmpty && !router.holdingModifier)
    precondition(sample(1.1, []).isEmpty)
    precondition(sample(2, flags(.leftShift)).isEmpty)
    precondition(sample(2.05, flags(.leftShift, .rightShift)).isEmpty)
    precondition(sample(2.1, []).isEmpty)
    // Held past 0.3 s it presses, still at the time it went down.
    precondition(sample(3, flags(.leftShift)).isEmpty)
    precondition(sample(3.29, flags(.leftShift), .poll).isEmpty)
    precondition(sample(3.31, flags(.leftShift), .poll) == [.press(leftShift, 3)])
    precondition(sample(3.8, []) == [.release(leftShift, 3.8)])
    // ⇧A and ⇧-click, however quick, are chords.
    precondition(sample(4, flags(.leftShift)).isEmpty)
    precondition(sample(4.1, [], idle: 0.05).isEmpty)
    precondition(sample(5, flags(.leftShift)).isEmpty)
    precondition(sample(5.1, [], pointerIdle: 0.05).isEmpty)
    // Left ⌘ + left ⌥: left ⌘ alone does nothing, both then a quick release taps.
    precondition(sample(6, flags(.leftCommand)).isEmpty)
    precondition(sample(6.05, flags(.leftCommand, .leftOption)).isEmpty)
    precondition(sample(6.15, flags(.leftCommand)) == [.press(pair, 6.05), .release(pair, 6.15)])
    precondition(sample(6.2, []).isEmpty)
    // Right ⌘ as well makes another chord.
    precondition(sample(7, flags(.leftCommand, .leftOption)).isEmpty)
    precondition(sample(7.05, flags(.leftCommand, .leftOption, .rightCommand)).isEmpty)
    precondition(sample(7.1, []).isEmpty)
    // A poll that keeps both shared flags but drops the side flags keeps the hold.
    precondition(sample(8, flags(.leftCommand, .leftOption)).isEmpty)
    precondition(sample(8.35, [.maskCommand, .maskAlternate], .poll) == [.press(pair, 8)])
    precondition(sample(9, flags(.leftOption)) == [.release(pair, 9)])
    precondition(sample(9.1, []).isEmpty && !router.holdingModifier)
    // Caps Lock is a lock, not a held key. On or toggled while held, it makes no chord.
    let capsOn = CGEventFlags.maskAlphaShift
    precondition(sample(10, flags(.leftShift).union(capsOn)).isEmpty)
    precondition(sample(10.1, capsOn) == [.press(leftShift, 10), .release(leftShift, 10.1)])
    precondition(sample(11, flags(.leftCommand, .leftOption).union(capsOn)).isEmpty)
    precondition(sample(11.35, flags(.leftCommand, .leftOption).union(capsOn), .poll) == [.press(pair, 11)])
    precondition(sample(11.4, flags(.leftCommand, .leftOption)).isEmpty)
    precondition(sample(11.5, []) == [.release(pair, 11.5)])
    // It is never a shortcut itself, so a saved one never takes the key from typing.
    var capsRouter = HotKeyRouter()
    let caps = [key(kVK_CapsLock), key(kVK_CapsLock, cmdKey)]
    precondition(capsRouter.register(caps) { _, _ in preconditionFailure("Caps Lock must never register") }
                 == [caps[0]: OSStatus(paramErr), caps[1]: OSStatus(paramErr)] && !capsRouter.hasModifiers)
  }

  // Fn + key owns its key only while Fn is held, and Fn's own dictation never starts from it.
  private static func verifyFnKeys() {
    let fnJ = key(kVK_ANSI_J, fn: true)
    let fn = CGEventFlags.maskSecondaryFn
    var router = HotKeyRouter()
    var bound: [UInt32: HotKeySpec] = [:]
    precondition(router.register([.fnSpec, fnJ]) { _, _ in
      preconditionFailure("Fn + J must wait for Fn")
    }.isEmpty)
    precondition(router.hasModifiers && !router.wantsFnKeys && !router.holdingModifier)
    func bind() -> UInt32 {
      let before = Set(bound.keys)
      router.bindFnKeys { id, spec in
        bound[id] = spec
        return noErr
      }
      guard let id = Set(bound.keys).subtracting(before).first, bound[id] == fnJ else { preconditionFailure("No binding") }
      return id
    }
    // J 80 ms after Fn, past Fn's own 45 ms press: Fn's dictation is cancelled before Fn + J starts.
    precondition(router.update(flags: fn, now: 0, keyIdle: 60, source: .event).isEmpty)
    precondition(router.wantsFnKeys && !router.fnKeysBound)
    let first = bind()
    precondition(router.fnKeysBound)
    precondition(router.update(flags: fn, now: 0.05, keyIdle: 60, source: .poll) == [.press(.fnSpec, 0)])
    precondition(router.carbon(id: first, pressed: true, now: 0.08) == [.cancel(.fnSpec, 0.08), .press(fnJ, 0.08)])
    precondition(router.carbon(id: first, pressed: false, now: 0.5) == [.release(fnJ, 0.5)])
    // Fn going up gives J back: a binding left over from that hold does nothing.
    precondition(router.update(flags: [], now: 0.6, keyIdle: 0.52, source: .event).isEmpty)
    precondition(!router.wantsFnKeys && router.unbindFnKeys(now: 0.6).isEmpty && !router.fnKeysBound)
    precondition(router.carbon(id: first, pressed: true, now: 0.7).isEmpty)
    // J before Fn's press: Fn never presses.
    precondition(router.update(flags: fn, now: 1, keyIdle: 60, source: .event).isEmpty)
    let second = bind()
    precondition(second != first)
    precondition(router.carbon(id: second, pressed: true, now: 1.02) == [.press(fnJ, 1.02)])
    precondition(router.update(flags: fn, now: 1.1, keyIdle: 0.08, source: .poll).isEmpty)
    // Fn up while J is still down ends Fn + J right then.
    precondition(router.update(flags: [], now: 1.3, keyIdle: 0.28, source: .event).isEmpty)
    precondition(router.unbindFnKeys(now: 1.3) == [.release(fnJ, 1.3)])
    precondition(router.carbon(id: second, pressed: false, now: 1.4).isEmpty)
  }

  // The manager registers Fn + key when Fn goes down, by event or poll, and removes it when Fn goes
  // up. Times the gap from the Fn event to the registration call. Nothing reaches macOS.
  @MainActor private static func verifyFnKeyRegistration() {
    typealias Event = HotKeyManager.NSEvent
    let fnJ = key(kVK_ANSI_J, fn: true)
    let manager = HotKeyManager(testCenter: NotificationCenter())
    var bound: [(UInt32, HotKeySpec)] = []
    var removals = 0
    var gaps: [TimeInterval] = []
    // The Fn event a registration follows. A poll has no event, so its registration isn't timed.
    var eventTime: TimeInterval?
    manager.testBind = { id, spec in
      if let spec {
        bound.append((id, spec))
        if let time = eventTime { gaps.append(ProcessInfo.processInfo.systemUptime - time) }
        eventTime = nil
      } else {
        removals += 1
      }
      return noErr
    }
    var events: [String] = []
    manager.onMainPressed = { key, _ in events.append("press " + key.displayString) }
    manager.onMainReleased = { key, _ in events.append("release " + key.displayString) }
    manager.onMainCancelled = { key, _ in events.append("cancel " + key.displayString) }
    precondition(manager.registerMain([fnJ]).isEmpty && bound.isEmpty)
    precondition(manager.testPollInterval == 35)
    guard let global = Event.global, let local = Event.local else { preconditionFailure("No modifier monitor") }
    for round in 0..<200 {
      let down = Event(type: .flagsChanged, modifierFlags: .function)
      eventTime = down.timestamp
      if round.isMultiple(of: 2) { global(down) } else { _ = local(down) }
      precondition(bound.count == round + 1 && bound.last?.1 == fnJ && removals == round)
      // Other modifiers joining Fn don't register J again.
      global(Event(type: .flagsChanged, modifierFlags: [.function, .shift]))
      precondition(bound.count == round + 1 && manager.testPollInterval == 25)
      manager.testCarbon(id: bound[round].0, pressed: true, now: ProcessInfo.processInfo.systemUptime)
      global(Event(type: .flagsChanged))
      precondition(removals == round + 1 && events.suffix(2) == ["press Fn+J", "release Fn+J"])
    }
    // Without global events, a poll finds Fn and the next one gives J back.
    manager.testPoll(flags: .maskSecondaryFn)
    precondition(bound.count == 201 && removals == 200)
    manager.testPoll(flags: [])
    precondition(removals == 201 && events.count == 400)
    // Removing the shortcuts while Fn is down removes J too.
    let last = Event(type: .flagsChanged, modifierFlags: .function)
    eventTime = last.timestamp
    global(last)
    manager.unregisterMain()
    precondition(bound.count == 202 && removals == 202 && Event.global == nil && Event.local == nil)
    precondition(gaps.count == 201)
    let sorted = gaps.sorted().map { Int($0 * 1_000_000) }
    let slowest = gaps.indices.max { gaps[$0] < gaps[$1] }!
    print("Fn + key: registration call after the Fn event, \(gaps.count) Fn presses: median "
          + "\(sorted[sorted.count / 2]) µs, 95th percentile \(sorted[sorted.count * 95 / 100]) µs, "
          + "worst \(sorted.last!) µs (press \(slowest + 1))")
  }

  // Mouse buttons are watched, never taken. A press needs exactly its modifiers, a release none.
  @MainActor private static func verifyMouseButtons() {
    typealias Event = HotKeyManager.NSEvent
    let back = HotKeySpec(.mouse(3))
    let optionMiddle = HotKeySpec(.mouse(2), carbonModifiers: UInt32(optionKey))
    let leftOption = HotKeySpec(.modifiers([.leftOption]))
    var router = HotKeyRouter()
    precondition(router.register([back, optionMiddle, leftOption]) { _, _ in
      preconditionFailure("Mouse buttons must not register with Carbon")
    }.isEmpty)
    precondition(router.hasButtons)
    let option = flags(.leftOption)
    precondition(router.button(3, pressed: true, flags: [], now: 0) == [.press(back, 0)])
    precondition(router.button(3, pressed: false, flags: option, now: 0.4) == [.release(back, 0.4)])
    precondition(router.button(3, pressed: true, flags: option, now: 1).isEmpty)
    precondition(router.button(3, pressed: true, flags: .maskSecondaryFn, now: 1.05).isEmpty)
    precondition(router.button(2, pressed: true, flags: [], now: 1.1).isEmpty)
    precondition(router.button(4, pressed: true, flags: [], now: 1.2).isEmpty)
    // Left ⌥ held for ⌥ + middle button never becomes left ⌥'s own dictation.
    precondition(router.update(flags: option, now: 2, keyIdle: 60, source: .event).isEmpty)
    precondition(router.button(2, pressed: true, flags: option, now: 2.1) == [.press(optionMiddle, 2.1)])
    precondition(router.update(flags: option, now: 2.5, keyIdle: 60, source: .poll).isEmpty)
    precondition(router.update(flags: [], now: 2.6, keyIdle: 60, source: .event).isEmpty)
    precondition(router.button(2, pressed: false, flags: [], now: 2.7) == [.release(optionMiddle, 2.7)])
    // A press after a missed release recovers once 0.35 s have passed.
    precondition(router.button(3, pressed: true, flags: [], now: 3) == [.press(back, 3)])
    precondition(router.button(3, pressed: true, flags: [], now: 3.2).isEmpty)
    precondition(router.button(3, pressed: true, flags: [], now: 3.4) == [.press(back, 3.4)])
    precondition(router.resetTransientState(now: 3.5) == [.cancel(back, 3.5)])

    // Through the manager: other apps' buttons and this app's, with nothing to poll.
    let manager = HotKeyManager(testCenter: NotificationCenter())
    var events: [HotKeyRouter.Event] = []
    manager.onMainPressed = { events.append(.press($0, $1)) }
    manager.onMainReleased = { events.append(.release($0, $1)) }
    precondition(manager.registerMain([back]).isEmpty && manager.testPollInterval == 0)
    guard let global = Event.global, let local = Event.local else { preconditionFailure("No mouse monitor") }
    global(Event(type: .otherMouseDown, buttonNumber: 3))
    _ = local(Event(type: .otherMouseUp, buttonNumber: 3))
    _ = local(Event(type: .otherMouseDown, buttonNumber: 4))
    precondition(events.count == 2 && events.allSatisfy { [.press(back, $0.time), .release(back, $0.time)].contains($0) })
    precondition(manager.testPollInterval == 0)
    manager.unregisterMain()
    precondition(Event.global == nil && Event.local == nil)
  }

  // Every kind of shortcut in every trigger mode: a tap locks hands-free dictation in 智能 and 切换,
  // a long hold finishes on release in 智能 and 按住, and pressing again ends a lock.
  private static func verifyEveryTriggerMode() {
    let kinds: [HotKeySpec] = [
      .controlOptionD, key(kVK_Home), key(kVK_F13), .fnSpec, .rightOptionSpec, .rightCommandSpec,
      HotKeySpec(.modifiers([.leftShift])), HotKeySpec(.modifiers([.leftCommand, .leftOption])),
      key(kVK_ANSI_J, fn: true), HotKeySpec(.mouse(3)), HotKeySpec(.mouse(2), carbonModifiers: UInt32(cmdKey)),
    ]
    for shortcut in kinds {
      for hold in [0.2, 0.6] {
        var router = HotKeyRouter()
        var ids: [UInt32] = []
        precondition(router.register([shortcut]) { id, _ in ids.append(id); return noErr }.isEmpty)
        let start = 10.0, end = 10.0 + hold
        var events: [HotKeyRouter.Event] = []
        switch shortcut.trigger {
        case .key:
          if shortcut.fn {
            events += router.update(flags: .maskSecondaryFn, now: start - 0.1, keyIdle: 60, source: .event)
            router.bindFnKeys { id, _ in ids.append(id); return noErr }
          }
          events += router.carbon(id: ids[ids.count - 1], pressed: true, now: start)
          events += router.carbon(id: ids[ids.count - 1], pressed: false, now: end)
        case .modifiers(let keys):
          let down = CGEventFlags(rawValue: keys.reduce(0) { $0 | $1.flags.shared.rawValue | $1.flags.side })
          events += router.update(flags: down, now: start, keyIdle: 60, source: .event)
          for poll in stride(from: start + 0.025, to: end, by: 0.025) {
            events += router.update(flags: down, now: poll, keyIdle: 60, source: .poll)
          }
          events += router.update(flags: [], now: end, keyIdle: 60, source: .event)
        case .mouse(let button):
          let down = CGEventFlags(rawValue: UInt64(shortcut.carbonModifiers == 0 ? 0 : CGEventFlags.maskCommand.rawValue))
          events += router.button(button, pressed: true, flags: down, now: start)
          events += router.button(button, pressed: false, flags: [], now: end)
        }
        precondition(events == [.press(shortcut, start), .release(shortcut, end)], "\(shortcut.displayString): \(events)")
        for mode in TriggerMode.allCases {
          var session = DictationShortcutSession.idle
          precondition(session.press(shortcut, mode: mode, now: start) == .start)
          let action = session.release(shortcut, now: end, hasText: true, cancelled: false)
          if mode == .hold || (mode == .smart && hold >= 0.35) {
            precondition(action == .finish)
          } else {
            precondition(action == .lock && session.handsFree)
            precondition(session.press(shortcut, mode: mode, now: end + 1) == .finish)
          }
        }
      }
    }
  }

  // The recorder as a pure function: what was pressed in, a shortcut, a refusal or a cancel out.
  private static func verifyCapture() {
    typealias Input = ShortcutCapture.Input
    func run(_ inputs: [Input]) -> [ShortcutCapture.Result] {
      var capture = ShortcutCapture()
      return inputs.map { capture.handle($0) }
    }
    func code(_ value: Int) -> UInt16 { UInt16(value) }
    let fn = CGEventFlags.maskSecondaryFn
    // ⌃⌥D: modifiers, then the key with them.
    let controlOption = flags(.leftControl, .leftOption)
    precondition(run([.flags(code: 59, flags: flags(.leftControl)), .flags(code: 58, flags: controlOption),
                      .key(code: code(kVK_ANSI_D), flags: controlOption)]) == [.listening, .listening, .record(.controlOptionD)])
    // Modifiers alone: the most held at once, by side, on release.
    let pair = HotKeySpec(.modifiers([.leftCommand, .leftOption]))
    precondition(run([.flags(code: 55, flags: flags(.leftCommand)), .flags(code: 58, flags: flags(.leftCommand, .leftOption)),
                      .flags(code: 58, flags: flags(.leftCommand)), .flags(code: 55, flags: [])]) ==
                 [.listening, .listening, .listening, .record(pair)])
    precondition(run([.flags(code: 60, flags: flags(.rightShift)), .flags(code: 60, flags: [])]).last ==
                 .record(HotKeySpec(.modifiers([.rightShift]))))
    precondition(run([.flags(code: 61, flags: flags(.rightOption)), .flags(code: 61, flags: [])]).last == .record(.rightOptionSpec))
    precondition(run([.flags(code: 63, flags: fn), .flags(code: 63, flags: [])]).last == .record(.fnSpec))
    // Fn + J records with Fn. Fn + ← arrives as Home and records Home, as F-keys record without Fn.
    precondition(run([.flags(code: 63, flags: fn), .key(code: code(kVK_ANSI_J), flags: fn)]).last == .record(key(kVK_ANSI_J, fn: true)))
    precondition(run([.flags(code: 63, flags: fn), .key(code: code(kVK_Home), flags: fn)]).last == .record(key(kVK_Home)))
    precondition(run([.key(code: code(kVK_F13), flags: fn)]) == [.record(key(kVK_F13))])
    precondition(run([.key(code: code(kVK_ForwardDelete), flags: fn)]) == [.record(key(kVK_ForwardDelete))])
    // Modifiers that went with a key don't record again when let go.
    precondition(run([.flags(code: 55, flags: flags(.leftCommand)), .key(code: code(kVK_ANSI_K), flags: flags(.leftCommand)),
                      .flags(code: 55, flags: [])]) == [.listening, .record(key(kVK_ANSI_K, cmdKey)), .listening])
    // Plain Esc cancels. Esc with anything else and Caps Lock are refused.
    precondition(run([.key(code: code(kVK_Escape), flags: [])]) == [.cancel])
    precondition(run([.key(code: code(kVK_Escape), flags: flags(.leftCommand))]) == [.refuse(key(kVK_Escape, cmdKey))])
    precondition(run([.flags(code: code(kVK_CapsLock), flags: .maskAlphaShift)]) == [.refuse(key(kVK_CapsLock))])
    // ⌫, Space and letters alone are refused, and the capture keeps listening for another try.
    precondition(run([.key(code: code(kVK_Delete), flags: []), .key(code: code(kVK_Delete), flags: flags(.leftOption))]) ==
                 [.refuse(key(kVK_Delete)), .record(key(kVK_Delete, optionKey))])
    precondition(run([.key(code: code(kVK_Space), flags: [])]) == [.refuse(key(kVK_Space))])
    precondition(run([.key(code: code(kVK_ANSI_J), flags: [])]) == [.refuse(key(kVK_ANSI_J))])
    // Mouse: the middle and side buttons record with their modifiers, others are ignored.
    precondition(run([.button(3, flags: [])]) == [.record(HotKeySpec(.mouse(3)))])
    precondition(run([.button(2, flags: flags(.leftOption))]) == [.record(HotKeySpec(.mouse(2), carbonModifiers: UInt32(optionKey)))])
    precondition(run([.button(4, flags: fn)]) == [.record(HotKeySpec(.mouse(4), fn: true))])
    precondition(run([.button(5, flags: [])]) == [.listening])
    // Four modifiers are refused when let go, then a new try starts over.
    let results = run([
      .flags(code: 59, flags: flags(.leftControl)), .flags(code: 58, flags: controlOption),
      .flags(code: 56, flags: flags(.leftControl, .leftOption, .leftShift)),
      .flags(code: 55, flags: flags(.leftControl, .leftOption, .leftShift, .leftCommand)),
      .flags(code: 55, flags: []), .flags(code: 54, flags: flags(.rightCommand)), .flags(code: 54, flags: []),
    ])
    precondition(results[4] == .refuse(HotKeySpec(.modifiers([.leftControl, .leftOption, .leftShift, .leftCommand]))))
    precondition(results[6] == .record(.rightCommandSpec))
    // A key code past the keyboard's is ignored, never saved.
    precondition(run([.key(code: 200, flags: [])]) == [.listening])
  }

  // Every rule the recorder refuses by, and its line in both languages. These are capture rules:
  // saved and imported settings keep any well-formed shortcut.
  private static func verifyRefusals() {
    for code in HotKeySpec.needsModifierKeys {
      precondition(key(code).refusal == .needsModifier)
      precondition(key(code, shiftKey).refusal == nil && key(code, fn: true).refusal == nil)
    }
    precondition(key(kVK_ANSI_Keypad1).refusal == nil)
    for code in HotKeySpec.reservedAlone {
      precondition(key(code).refusal == .reserved)
      // ⌥Tab and ⌥F4 are reserved combinations of their own, so take two modifiers.
      precondition(key(code, controlKey | optionKey).refusal == nil && key(code, fn: true).refusal == nil)
    }
    for code in [kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_LeftArrow, kVK_UpArrow, kVK_F13,
                 kVK_F20, kVK_ANSI_Keypad5, kVK_ANSI_KeypadPlus, kVK_ANSI_Minus, kVK_ANSI_Slash, kVK_ANSI_Semicolon] {
      precondition(key(code).refusal == nil && key(code, shiftKey).refusal == nil)
    }
    for anywhere in [key(kVK_Escape, cmdKey), key(kVK_Escape, controlKey | optionKey), key(kVK_Escape, fn: true),
                     key(kVK_CapsLock), key(kVK_CapsLock, cmdKey)] {
      precondition(anywhere.refusal == .reserved)
    }
    for (modifiers, codes) in HotKeySpec.reservedCombinations {
      for code in codes { precondition(key(code, Int(modifiers)).refusal == .reserved) }
    }
    precondition(HotKeySpec.reservedCombinations[UInt32(cmdKey)]!.isSuperset(of: [kVK_ANSI_H, kVK_Tab, kVK_Space, kVK_ANSI_Comma]))
    precondition(HotKeySpec.reservedCombinations[UInt32(optionKey)] == [kVK_Tab, kVK_F4])
    // Exact combinations only.
    for allowed in [key(kVK_ANSI_C, cmdKey | shiftKey), key(kVK_ANSI_K, cmdKey), key(kVK_ANSI_H, controlKey),
                    key(kVK_ANSI_D, controlKey | optionKey), key(kVK_Tab, optionKey | shiftKey), key(kVK_ANSI_C, cmdKey, fn: true)] {
      precondition(allowed.refusal == nil)
    }
    // Up to 3 keys: each modifier, Fn, the key and the button count once.
    precondition(key(kVK_ANSI_D, controlKey | optionKey | shiftKey).refusal == .tooManyKeys)
    precondition(key(kVK_ANSI_D, controlKey | optionKey, fn: true).refusal == .tooManyKeys)
    precondition(HotKeySpec(.mouse(3), carbonModifiers: UInt32(controlKey | optionKey | cmdKey)).refusal == .tooManyKeys)
    precondition(HotKeySpec(.mouse(3), carbonModifiers: UInt32(controlKey | optionKey)).refusal == nil)
    precondition(HotKeySpec(.modifiers([.fn, .leftControl, .leftOption, .rightCommand])).refusal == .tooManyKeys)
    precondition(HotKeySpec(.modifiers([.fn, .leftControl, .rightCommand])).refusal == nil)
    let english = L10n.shared.isEnglish
    defer { L10n.shared.apply(preference: english ? .en : .zhHans) }
    L10n.shared.apply(preference: .zhHans)
    precondition(key(kVK_ANSI_J).refusalLine == "J 要配合修饰键")
    precondition(key(kVK_Delete).refusalLine == "这个快捷键系统要用，请换一个")
    precondition(key(kVK_ANSI_C, cmdKey).refusalLine == "这个快捷键系统要用，请换一个")
    precondition(key(kVK_ANSI_D, controlKey | optionKey | shiftKey).refusalLine == "最多 3 个键")
    precondition(HotKeySpec.controlOptionD.refusalLine == nil)
    L10n.shared.apply(preference: .en)
    precondition(key(kVK_ANSI_J).refusalLine == "J needs a modifier key.")
    precondition(key(kVK_Delete).refusalLine == "This shortcut is reserved. Try another.")
    precondition(key(kVK_ANSI_D, controlKey | optionKey | shiftKey).refusalLine == "Use 3 keys or fewer.")
  }

  // Readable names for every key a keyboard has, and the joins the settings and the input menu use.
  private static func verifyNames() {
    let english = L10n.shared.isEnglish
    defer { L10n.shared.apply(preference: english ? .en : .zhHans) }
    let pair = HotKeySpec(.modifiers([.leftCommand, .leftOption]))
    let named: [(HotKeySpec, String, String)] = [
      (.controlOptionD, "⌃⌥D", "⌃⌥D"), (.fnSpec, "Fn", "Fn"), (.rightOptionSpec, "右⌥", "R⌥"),
      (pair, "左⌥+左⌘", "L⌥+L⌘"), (key(kVK_ANSI_J, fn: true), "Fn+J", "Fn+J"), (key(kVK_ANSI_K, cmdKey), "⌘K", "⌘K"),
      (key(kVK_Home), "Home", "Home"), (key(kVK_Delete, optionKey), "⌥⌫", "⌥⌫"), (key(kVK_Space, shiftKey), "⇧空格", "⇧Space"),
      (key(kVK_ANSI_Keypad1), "小键盘 1", "Keypad 1"), (key(kVK_F13), "F13", "F13"),
      (HotKeySpec(.mouse(3)), "鼠标后退键", "Back Button"),
      (HotKeySpec(.mouse(2), carbonModifiers: UInt32(optionKey)), "⌥+鼠标中键", "⌥+Middle Button"),
      (HotKeySpec(.mouse(4), fn: true), "Fn+鼠标前进键", "Fn+Forward Button"),
    ]
    for (preference, index) in [(AppLanguage.zhHans, 1), (.en, 2)] {
      L10n.shared.apply(preference: preference)
      for entry in named {
        let expected = index == 1 ? entry.1 : entry.2
        precondition(entry.0.displayString == expected, "\(entry.0.displayString) != \(expected)")
      }
    }
    // Every key code a keyboard sends has its own name, never a number.
    let keyboard = (0..<128).filter { ![0x34, 0x42, 0x44, 0x46, 0x4D, 0x6C, 0x70, 0x7F].contains($0) }
    for code in keyboard {
      let name = HotKeySpec.keyName(for: UInt32(code))
      precondition(!name.isEmpty && !name.hasPrefix("Key ") && !name.hasPrefix("按键 "), "Key \(code) has no name")
    }
    precondition(HotKeySpec.keyName(for: 0x42) == "Key 66" && !HotKeySpec.keyName(for: 0x42).contains("("))
  }
}
