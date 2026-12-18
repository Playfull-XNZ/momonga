import AppKit
import Carbon
import Foundation

/// Tracks a right-side modifier without collecting ordinary key identities.
struct RightModifierGesture {
  enum Action { case none, press, release, cancel }
  private enum Phase { case idle, pending(TimeInterval), recording(TimeInterval), suppressed }
  private var phase: Phase = .idle
  static let delay: TimeInterval = 0.3

  mutating func update(held: Bool, otherFlags: Bool, now: TimeInterval, keyIdle: TimeInterval) -> Action {
    let prior = phase
    if !held { phase = .idle }
    switch prior {
    case .idle:
      if held { phase = otherFlags ? .suppressed : .pending(now) }
    case .pending(let since), .recording(let since):
      let wasRecording: Bool
      if case .recording = prior { wasRecording = true } else { wasRecording = false }
      // The 25 ms poll can observe a modifier just after its companion key.
      if otherFlags || keyIdle <= now - since + 0.035 || !keyIdle.isFinite {
        if held { phase = .suppressed }
        return wasRecording ? .cancel : .none
      }
      if !held { return wasRecording ? .release : .none }
      if !wasRecording && now - since >= Self.delay {
        phase = .recording(since)
        return .press
      }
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
    switch right.update(held: down, otherFlags: combined, now: now, keyIdle: keyIdle) {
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
  private var unverifiedModifiers = Set<UInt32>()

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
    // Ignore shortcuts that were already held when the recorder handed control back.
    sampleModifiers(source: .poll, suppress: true)
    localModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
      guard let self, generation == current else { return event }
      if event.type == .flagsChanged {
        sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), source: .event)
      } else if router.holdingModifier {
        sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), source: .poll, suppress: true)
      }
      return event
    }

    globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
      guard let self, generation == current else { return }
      unverifiedModifiers.remove(UInt32(event.keyCode))
      sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), source: .event)
    }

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
    if let localModifierMonitor { NSEvent.removeMonitor(localModifierMonitor) }
    localModifierMonitor = nil
    if let globalModifierMonitor { NSEvent.removeMonitor(globalModifierMonitor) }
    globalModifierMonitor = nil
    if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
    resignActiveObserver = nil
    unverifiedModifiers.removeAll()
  }

  private func sampleModifiers(flags: CGEventFlags = CGEventSource.flagsState(.combinedSessionState),
                               source: HotKeyRouter.Source, suppress: Bool = false) {
    // Detect combinations in other apps using only idle durations, never key identities.
    let idle = router.holdingModifier
      ? min(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyUp))
      : TimeInterval.greatestFiniteMagnitude
    let events = router.update(flags: flags, now: ProcessInfo.processInfo.systemUptime,
                               keyIdle: idle, source: source, suppress: suppress)
    if unverifiedModifiers.isEmpty && !router.holdingModifier {
      modifierPollTimer?.cancel()
      modifierPollTimer = nil
    } else if modifierPollTimer == nil {
      let current = generation
      let timer = DispatchSource.makeTimerSource(queue: .main)
      timer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25), leeway: .milliseconds(10))
      timer.setEventHandler { [weak self] in
        guard let self, generation == current else { return }
        sampleModifiers(source: .poll)
      }
      modifierPollTimer = timer
      timer.resume()
    }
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
