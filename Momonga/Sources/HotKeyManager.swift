import AppKit
import Carbon
import Foundation

/// Tracks a right-side modifier without collecting ordinary key identities.
struct RightModifierGesture {
  enum Action { case none, press, release, cancel }
  private enum Phase { case idle, pending(TimeInterval, Bool), recording(TimeInterval), suppressed }
  private var phase: Phase = .idle
  static let delay: TimeInterval = 0.3

  mutating func reset() { phase = .idle }

  mutating func update(held: Bool, otherFlags: Bool, now: TimeInterval, keyIdle: TimeInterval, eventDriven: Bool = true) -> Action {
    let prior = phase
    if !held { phase = .idle }
    switch prior {
    case .idle:
      if held { phase = otherFlags ? .suppressed : .pending(now, eventDriven) }
    case .pending(let since, let fromEvent):
      let slop: TimeInterval = fromEvent ? 0 : 0.028
      if otherFlags || keyIdle < now - since + slop || !keyIdle.isFinite {
        if held { phase = .suppressed }
        return .none
      }
      if !held { return .none }
      if now - since >= Self.delay {
        phase = .recording(since)
        return .press
      }
    case .recording(let since):
      if otherFlags || keyIdle < now - since || !keyIdle.isFinite {
        if held { phase = .suppressed }
        return .cancel
      }
      if !held { return .release }
    case .suppressed: break
    }
    return .none
  }
}

/// One state machine per standalone shortcut. All of them consume the same flag sample.
private struct StandaloneShortcut {
  let spec: HotKeySpec
  private(set) var held = false
  private var right = RightModifierGesture()
  private var fnPressTime: TimeInterval?
  private var fnPressed = false
  private var fnOwnedByEvent = false
  private var usedInShortcut = false

  init(_ spec: HotKeySpec) { self.spec = spec }

  mutating func suppressHeldKey() {
    if held { usedInShortcut = true }
  }

  mutating func reset() -> HotKeyRouter.Event? {
    let wasActive = fnPressed || (held && !spec.isStandaloneFn)
    held = false
    right.reset()
    fnPressTime = nil
    fnPressed = false
    fnOwnedByEvent = false
    usedInShortcut = false
    return wasActive ? .cancel(spec) : nil
  }

  // Device-dependent masks from IOKit/hidsystem/IOLLEvent.h. NSEvent and CGEvent
  // report the same bits. The generic Option and Command flags include both sides.
  private func state(_ flags: CGEventFlags) -> (down: Bool, other: Bool) {
    let common: CGEventFlags = [.maskControl, .maskShift, .maskNumericPad]
    switch spec.standaloneModifierKind {
    case .fn:
      return (flags.contains(.maskSecondaryFn),
              !flags.intersection(common.union([.maskCommand, .maskAlternate])).isEmpty)
    case .rightOption:
      return (flags.rawValue & 0x40 != 0, flags.rawValue & 0x20 != 0 ||
              !flags.intersection(common.union([.maskCommand, .maskSecondaryFn])).isEmpty)
    case .rightCommand:
      return (flags.rawValue & 0x10 != 0, flags.rawValue & 0x08 != 0 ||
              !flags.intersection(common.union([.maskAlternate, .maskSecondaryFn])).isEmpty)
    case .none: return (false, false)
    }
  }

  mutating func update(flags: CGEventFlags, now: TimeInterval, keyIdle: TimeInterval,
                       source: HotKeyRouter.Source, suppress: Bool) -> [HotKeyRouter.Event] {
    let (down, other) = state(flags)
    guard down || held else { return [] }
    let combined = other || suppress || usedInShortcut
    defer { if !held { usedInShortcut = false } }
    if spec.isStandaloneFn {
      if down && !held { fnPressTime = now }
      // Some devices omit Fn from polled flags. Trust an actual key-up until focus changes.
      if source == .resign { fnOwnedByEvent = false }
      if source == .event { fnOwnedByEvent = down }
      held = down || fnOwnedByEvent
      if combined || (fnPressTime.map { keyIdle <= now - $0 || !keyIdle.isFinite } ?? false) {
        fnPressTime = nil
        if fnPressed {
          fnPressed = false
          return [.cancel(spec)]
        }
      } else if !held {
        defer { fnPressTime = nil; fnPressed = false }
        if fnPressed { return [.release(spec)] }
        if fnPressTime != nil { return [.press(spec), .release(spec)] }
      } else if let since = fnPressTime, !fnPressed, now - since >= 0.045 {
        fnPressed = true
        return [.press(spec)]
      }
      return []
    }

    held = down
    switch right.update(held: down, otherFlags: combined, now: now, keyIdle: keyIdle, eventDriven: source == .event) {
    case .press: return [.press(spec)]
    case .release: return [.release(spec)]
    case .cancel: return [.cancel(spec)]
    case .none: return []
    }
  }
}

/// Carbon IDs outlive queued events. Never recycle a removed binding's ID on reconfiguration.
struct HotKeyRouter {
  enum Event: Equatable { case press(HotKeySpec), release(HotKeySpec), cancel(HotKeySpec), escape }
  enum Source { case event, poll, resign }

  private var nextID: UInt32 = 0
  private var combos = [UInt32: HotKeySpec]()
  private var modifiers = [StandaloneShortcut]()
  private var down = Set<HotKeySpec>()
  private var escapeID: UInt32?
  private var escapeHeld = false
  var hasModifiers: Bool { !modifiers.isEmpty }
  var holdingModifier: Bool { modifiers.contains { $0.held } }

  private mutating func allocateID() -> UInt32 {
    nextID &+= 1
    return nextID
  }

  mutating func register(_ specs: [HotKeySpec], bind: (UInt32, HotKeySpec) -> OSStatus)
    -> [HotKeySpec: OSStatus] {
    var seen = Set<HotKeySpec>()
    var failures = [HotKeySpec: OSStatus]()
    for spec in specs where seen.insert(spec).inserted {
      if spec.isStandaloneModifier {
        modifiers.append(StandaloneShortcut(spec))
      } else if !spec.isRecordable {
        failures[spec] = OSStatus(paramErr)
      } else {
        let id = allocateID()
        let status = bind(id, spec)
        if status == noErr { combos[id] = spec } else { failures[spec] = status }
      }
    }
    return failures
  }

  mutating func unregister() -> [Event] {
    combos.removeAll()
    modifiers.removeAll()
    defer { down.removeAll() }
    return down.map(Event.cancel)
  }

  mutating func resetTransientState() -> [Event] {
    escapeHeld = false
    for index in modifiers.indices {
      _ = modifiers[index].reset()
    }
    let cancelled = Array(down)
    down.removeAll()
    return cancelled.map(Event.cancel)
  }

  mutating func registerEscape() -> UInt32 {
    let id = allocateID()
    escapeID = id
    escapeHeld = false
    return id
  }

  mutating func unregisterEscape() { escapeID = nil }

  mutating func carbon(id: UInt32, pressed: Bool) -> [Event] {
    if id == escapeID {
      defer { escapeHeld = pressed }
      return pressed && !escapeHeld ? [.escape] : []
    }
    guard let key = combos[id] else { return [] }
    if pressed {
      // A registered combination can consume its key before a local monitor sees it.
      for index in modifiers.indices { modifiers[index].suppressHeldKey() }
      return down.insert(key).inserted ? [.press(key)] : []
    }
    return down.remove(key) != nil ? [.release(key)] : []
  }

  mutating func update(flags: CGEventFlags, now: TimeInterval, keyIdle: TimeInterval,
                       source: Source, suppress: Bool = false) -> [Event] {
    var result = [Event]()
    for index in modifiers.indices {
      let events = modifiers[index].update(flags: flags, now: now, keyIdle: keyIdle,
                                           source: source, suppress: suppress)
      for event in events {
        switch event {
        case .press(let key): down.insert(key)
        case .release(let key), .cancel(let key): down.remove(key)
        case .escape: break
        }
        result.append(event)
      }
    }
    return result
  }
}

final class HotKeyManager {
  private static let signature: OSType = 0x4D4D4741 // 'MMGA'

  var onMainPressed: ((HotKeySpec) -> Void)?
  var onMainReleased: ((HotKeySpec) -> Void)?
  var onMainCancelled: ((HotKeySpec) -> Void)?
  var onEscapePressed: (() -> Void)?

  private var handlerRef: EventHandlerRef?
  private var mainRefs = [EventHotKeyRef]()
  private var escapeRef: EventHotKeyRef?
  private var router = HotKeyRouter()
  private var generation: UInt64 = 0
  private var localModifierMonitor: Any?
  private var globalModifierMonitor: Any?
  private var resignActiveObserver: NSObjectProtocol?
  private var modifierPollTimer: DispatchSourceTimer?
  private var activePollIntervalMs: Int = 0
  private var unverifiedModifiers = Set<UInt32>()
  private var globalMonitorInstalled = false

  init() { installHandler() }

  deinit {
    unregisterMain()
    unregisterEscape()
    if let handlerRef { RemoveEventHandler(handlerRef) }
  }

  @discardableResult
  func registerMain(_ specs: [HotKeySpec]) -> [HotKeySpec: OSStatus] {
    unregisterMain()
    let failures = router.register(specs) { id, key in
      guard handlerRef != nil else { return OSStatus(eventNotHandledErr) }
      var ref: EventHotKeyRef?
      let status = RegisterEventHotKey(key.keyCode, key.carbonModifiers,
                                       EventHotKeyID(signature: Self.signature, id: id),
                                       GetApplicationEventTarget(), 0, &ref)
      if status == noErr, let ref { mainRefs.append(ref) }
      return status
    }
    if router.hasModifiers {
      unverifiedModifiers = Set(specs.filter(\.isStandaloneModifier).map(\.keyCode))
      startStandaloneModifierMonitors()
    }
    return failures
  }

  func resetTransientState() {
    deliver(router.resetTransientState())
    syncModifierPollTimer()
  }

  /// Checks enabled macOS system shortcuts (Spotlight, Input Sources, Screenshots, etc.) that may
  /// conflict with a user-selected key combination even if Carbon registration succeeds.
  static func systemConflictName(for spec: HotKeySpec) -> String? {
    guard !spec.isStandaloneModifier else { return nil }
    guard let defaults = UserDefaults(suiteName: "com.apple.symbolichotkeys"),
          let table = defaults.dictionary(forKey: "AppleSymbolicHotKeys") else {
      return nil
    }
    var targetCocoaMods: Int = 0
    if spec.carbonModifiers & UInt32(shiftKey) != 0 { targetCocoaMods |= Int(NSEvent.ModifierFlags.shift.rawValue) }
    if spec.carbonModifiers & UInt32(controlKey) != 0 { targetCocoaMods |= Int(NSEvent.ModifierFlags.control.rawValue) }
    if spec.carbonModifiers & UInt32(optionKey) != 0 { targetCocoaMods |= Int(NSEvent.ModifierFlags.option.rawValue) }
    if spec.carbonModifiers & UInt32(cmdKey) != 0 { targetCocoaMods |= Int(NSEvent.ModifierFlags.command.rawValue) }
    let relevantMask = Int(NSEvent.ModifierFlags([.shift, .control, .option, .command]).rawValue)

    for (rawID, rawEntry) in table {
      guard let entry = rawEntry as? [String: Any],
            (entry["enabled"] as? Bool) == true,
            let value = entry["value"] as? [String: Any],
            (value["type"] as? String) == "standard",
            let params = value["parameters"] as? [Any],
            params.count >= 3,
            let keyCode = (params[1] as? NSNumber)?.intValue,
            let cocoaMods = (params[2] as? NSNumber)?.intValue else {
        continue
      }
      if keyCode == Int(spec.keyCode) && (cocoaMods & relevantMask) == targetCocoaMods {
        switch rawID {
        case "60", "61": return L("系统切换输入法", "macOS Input Source Switching")
        case "64", "65": return L("聚焦搜索 (Spotlight)", "Spotlight")
        case "28", "29", "30", "31", "184": return L("系统截屏", "macOS Screenshot")
        case "32", "33", "34", "35", "36", "37": return L("调度中心", "Mission Control")
        case "79", "80", "81", "82": return L("切换桌面空间", "Switch Desktop Space")
        case "164", "190": return L("系统听写 / Siri", "macOS Dictation / Siri")
        default: return L("系统快捷键", "a macOS system shortcut")
        }
      }
    }
    return nil
  }

  func unregisterMain() {
    generation &+= 1
    stopStandaloneModifierMonitors()
    for ref in mainRefs { UnregisterEventHotKey(ref) }
    mainRefs.removeAll()
    deliver(router.unregister())
  }

  func registerTemporaryEscape() {
    guard escapeRef == nil, handlerRef != nil else { return }
    let id = EventHotKeyID(signature: Self.signature, id: router.registerEscape())
    let status = RegisterEventHotKey(UInt32(kVK_Escape), 0, id, GetApplicationEventTarget(), 0, &escapeRef)
    if status != noErr { router.unregisterEscape() }
  }

  func unregisterEscape() {
    router.unregisterEscape()
    if let ref = escapeRef {
      UnregisterEventHotKey(ref)
      escapeRef = nil
    }
  }

  private func deliver(_ events: [HotKeyRouter.Event]) {
    let current = generation
    for event in events {
      guard generation == current else { break }
      switch event {
      case .press(let key): onMainPressed?(key)
      case .release(let key): onMainReleased?(key)
      case .cancel(let key): onMainCancelled?(key)
      case .escape: onEscapePressed?()
      }
    }
  }

  // MARK: - Shared modifier monitoring

  private func startStandaloneModifierMonitors() {
    let current = generation
    localModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .systemDefined]) { [weak self] event in
      guard let self, generation == current else { return event }
      if event.type == .flagsChanged {
        sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), source: .event)
      } else if router.holdingModifier {
        sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), source: .poll, suppress: true)
      }
      return event
    }

    globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .systemDefined]) { [weak self] event in
      guard let self, generation == current else { return }
      if event.type == .flagsChanged {
        unverifiedModifiers.remove(UInt32(event.keyCode))
        sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), source: .event)
      } else if router.holdingModifier {
        sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), source: .poll, suppress: true)
      }
    }
    globalMonitorInstalled = (globalModifierMonitor != nil)

    // Ignore shortcuts that were already held when the recorder handed control back.
    sampleModifiers(source: .poll, suppress: true)

    resignActiveObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, generation == current else { return }
      sampleModifiers(source: .resign)
    }
  }

  private func stopStandaloneModifierMonitors() {
    modifierPollTimer?.cancel()
    modifierPollTimer = nil
    activePollIntervalMs = 0
    unverifiedModifiers.removeAll()
    if let localModifierMonitor { NSEvent.removeMonitor(localModifierMonitor) }
    localModifierMonitor = nil
    if let globalModifierMonitor { NSEvent.removeMonitor(globalModifierMonitor) }
    globalModifierMonitor = nil
    globalMonitorInstalled = false
    if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
    resignActiveObserver = nil
  }

  private func syncModifierPollTimer() {
    let desiredMs: Int
    if !router.hasModifiers {
      desiredMs = 0
    } else if router.holdingModifier {
      desiredMs = 25
    } else if !globalMonitorInstalled || !unverifiedModifiers.isEmpty {
      // Without Accessibility/Input Monitoring permissions, global flagsChanged events are not delivered;
      // fall back to coalesced polling until a global event is observed for each modifier key.
      let needsFastTapPoll = !globalMonitorInstalled || unverifiedModifiers.contains(HotKeySpec.fnSpec.keyCode)
      desiredMs = needsFastTapPoll ? 35 : 55
    } else {
      desiredMs = 0
    }

    guard desiredMs != activePollIntervalMs || (desiredMs > 0 && modifierPollTimer == nil) else { return }
    modifierPollTimer?.cancel()
    modifierPollTimer = nil
    activePollIntervalMs = desiredMs
    guard desiredMs > 0 else { return }

    let current = generation
    let leewayMs = desiredMs <= 25 ? 5 : (desiredMs <= 35 ? 10 : 15)
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + .milliseconds(desiredMs), repeating: .milliseconds(desiredMs), leeway: .milliseconds(leewayMs))
    timer.setEventHandler { [weak self] in
      guard let self, generation == current else { return }
      sampleModifiers(source: .poll)
    }
    modifierPollTimer = timer
    timer.resume()
  }

  private func sampleModifiers(flags: CGEventFlags = CGEventSource.flagsState(.combinedSessionState),
                               source: HotKeyRouter.Source, suppress: Bool = false) {
    // If macOS enters Secure Event Input (e.g. password field), drop held modifier ownership so Fn cannot stick.
    let effectiveSource: HotKeyRouter.Source = (source == .poll && router.holdingModifier && IsSecureEventInputEnabled()) ? .resign : source
    let effectiveSuppress = suppress || (effectiveSource == .resign && source == .poll)

    // Detect keyboard & mouse/scroll combinations in other apps using only idle durations, never key identities.
    let idle: TimeInterval
    if router.holdingModifier {
      let src = CGEventSourceStateID.combinedSessionState
      let keyIdle = min(
        CGEventSource.secondsSinceLastEventType(src, eventType: .keyDown),
        CGEventSource.secondsSinceLastEventType(src, eventType: .keyUp)
      )
      let pointerIdle = min(
        min(
          CGEventSource.secondsSinceLastEventType(src, eventType: .leftMouseDown),
          CGEventSource.secondsSinceLastEventType(src, eventType: .rightMouseDown)
        ),
        min(
          CGEventSource.secondsSinceLastEventType(src, eventType: .otherMouseDown),
          CGEventSource.secondsSinceLastEventType(src, eventType: .scrollWheel)
        )
      )
      idle = min(keyIdle, pointerIdle)
    } else {
      idle = .greatestFiniteMagnitude
    }

    let events = router.update(flags: flags, now: ProcessInfo.processInfo.systemUptime,
                               keyIdle: idle, source: effectiveSource, suppress: effectiveSuppress)
    syncModifierPollTimer()
    deliver(events)
  }

  // MARK: - Carbon HotKey Handler

  private func installHandler() {
    var specs = [
      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
    ]
    let selfPtr = Unmanaged.passUnretained(self).toOpaque()
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, eventRef, userData -> OSStatus in
        guard let userData = userData, let eventRef = eventRef else {
          return OSStatus(eventNotHandledErr)
        }
        let mgr = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
        var hkID = EventHotKeyID()
        let err = GetEventParameter(
          eventRef,
          EventParamName(kEventParamDirectObject),
          EventParamType(typeEventHotKeyID),
          nil,
          MemoryLayout<EventHotKeyID>.size,
          nil,
          &hkID
        )
        guard err == noErr, hkID.signature == HotKeyManager.signature else {
          return OSStatus(eventNotHandledErr)
        }
        let kind = GetEventKind(eventRef)
        let hotKeyID = hkID.id
        DispatchQueue.main.async { [weak mgr] in
          guard let mgr else { return }
          let pressed = kind == UInt32(kEventHotKeyPressed)
          mgr.deliver(mgr.router.carbon(id: hotKeyID, pressed: pressed))
        }
        return noErr
      },
      specs.count,
      &specs,
      selfPtr,
      &handlerRef
    )
  }
}
