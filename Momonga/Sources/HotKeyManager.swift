import AppKit
import Carbon
import Foundation

/// Tracks a right-side modifier without collecting ordinary key identities.
struct RightModifierGesture {
  enum Action { case none, press, release, cancel }
  private enum Phase { case idle, pending(TimeInterval, Bool), recording(TimeInterval), suppressed }
  private var phase: Phase = .idle
  static let delay: TimeInterval = 0.3

  mutating func update(held: Bool, otherFlags: Bool, now: TimeInterval, keyIdle: TimeInterval, eventDriven: Bool = true) -> Action {
    let prior = phase
    if !held { phase = .idle }
    switch prior {
    case .idle:
      if held { phase = otherFlags ? .suppressed : .pending(now, eventDriven) }
    case .pending(let since, let fromEvent):
      let slop: TimeInterval = fromEvent ? 0 : 0.075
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
  private var fnSeenInPoll = false
  private var fnFromEvent = false
  private var fnPollClearedSince: TimeInterval?
  private var rightOwnedByEvent = false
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
      let rightDown = flags.contains(.maskAlternate) && (flags.rawValue & 0x40 != 0)
      let leftDown = flags.contains(.maskAlternate) && (flags.rawValue & 0x20 != 0)
      return (rightDown, leftDown ||
              !flags.intersection(common.union([.maskCommand, .maskSecondaryFn])).isEmpty)
    case .rightCommand:
      let rightDown = flags.contains(.maskCommand) && (flags.rawValue & 0x10 != 0)
      let leftDown = flags.contains(.maskCommand) && (flags.rawValue & 0x08 != 0)
      return (rightDown, leftDown ||
              !flags.intersection(common.union([.maskAlternate, .maskSecondaryFn])).isEmpty)
    case .none: return (false, false)
    }
  }

  private func preservesGenericModifierFlag(_ flags: CGEventFlags) -> Bool {
    switch spec.standaloneModifierKind {
    case .rightOption:
      return flags.contains(.maskAlternate) && (flags.rawValue & 0x20 == 0)
    case .rightCommand:
      return flags.contains(.maskCommand) && (flags.rawValue & 0x08 == 0)
    default:
      return false
    }
  }

  mutating func update(flags: CGEventFlags, now: TimeInterval, keyIdle: TimeInterval,
                       pointerIdle: TimeInterval = .greatestFiniteMagnitude,
                       source: HotKeyRouter.Source, suppress: Bool) -> [HotKeyRouter.Event] {
    let (rawDown, other) = state(flags)
    if spec.isStandaloneFn {
      guard rawDown || held else { return [] }
      let combined = other || suppress || usedInShortcut
      defer {
        if !held {
          usedInShortcut = false
          fnFromEvent = false
          fnSeenInPoll = false
          fnPollClearedSince = nil
        }
      }
      if rawDown && !held {
        fnPressTime = now
        fnFromEvent = (source == .event)
      }
      // Some keyboards omit Fn from polled CGEventSource flags. Only arm the staleness
      // timer after observing Fn in a poll sample during the current hold, and cancel
      // (never emit .release) if polled flags stay clear > 150ms after a swallowed key-up.
      var expiredByPollStale = false
      if source == .resign {
        fnOwnedByEvent = false
        fnSeenInPoll = false
        fnPollClearedSince = nil
      } else if source == .event {
        fnOwnedByEvent = rawDown
        fnSeenInPoll = false
        fnPollClearedSince = nil
      } else if source == .poll {
        if rawDown {
          fnSeenInPoll = true
          fnPollClearedSince = nil
        } else if fnOwnedByEvent && fnSeenInPoll {
          if let clearedSince = fnPollClearedSince {
            if now - clearedSince > 0.15 {
              fnOwnedByEvent = false
              fnSeenInPoll = false
              fnPollClearedSince = nil
              expiredByPollStale = true
            }
          } else {
            fnPollClearedSince = now
          }
        }
      }
      held = rawDown || fnOwnedByEvent
      if expiredByPollStale {
        let wasPressed = fnPressed
        fnPressTime = nil
        fnPressed = false
        return wasPressed ? [.cancel(spec, now)] : []
      }
      let slop: TimeInterval = fnFromEvent ? 0 : 0.055
      if combined || (fnPressTime.map { keyIdle <= now - $0 + slop || !keyIdle.isFinite } ?? false) {
        fnPressTime = nil
        if fnPressed {
          fnPressed = false
          return [.cancel(spec, now)]
        }
      } else if !held {
        let pressTime = fnPressTime
        let wasPressed = fnPressed
        fnPressTime = nil
        fnPressed = false
        if wasPressed { return [.release(spec, now)] }
        if let pressTime, source != .resign { return [.press(spec, pressTime), .release(spec, now)] }
      } else if let since = fnPressTime, !fnPressed, fnPollClearedSince == nil, now - since >= 0.045 {
        fnPressed = true
        return [.press(spec, since)]
      }
      return []
    }

    if source == .resign {
      rightOwnedByEvent = false
    } else if source == .event {
      rightOwnedByEvent = rawDown
    } else if source == .poll && rightOwnedByEvent && !rawDown {
      if !preservesGenericModifierFlag(flags) {
        rightOwnedByEvent = false
      }
    }
    let effectiveDown = rawDown || (source == .poll && rightOwnedByEvent && preservesGenericModifierFlag(flags))
    guard effectiveDown || held else { return [] }
    let combined = other || suppress || usedInShortcut
    defer { if !held { usedInShortcut = false } }

    held = effectiveDown
    let activityIdle = min(keyIdle, pointerIdle)
    switch right.update(held: effectiveDown, otherFlags: combined, now: now, keyIdle: activityIdle, eventDriven: source == .event) {
    case .press: return [.press(spec, now)]
    case .release: return [.release(spec, now)]
    case .cancel: return [.cancel(spec, now)]
    case .none: return []
    }
  }
}

/// Carbon IDs outlive queued events. Never recycle a removed binding's ID on reconfiguration.
struct HotKeyRouter {
  enum Event: Equatable {
    case press(HotKeySpec, TimeInterval)
    case release(HotKeySpec, TimeInterval)
    case cancel(HotKeySpec, TimeInterval)
    case escape
  }
  enum Source { case event, poll, resign }

  private var nextID: UInt32 = 0
  private var combos = [UInt32: HotKeySpec]()
  private var comboPressTimes = [HotKeySpec: TimeInterval]()
  private var modifiers = [StandaloneShortcut]()
  private var down = Set<HotKeySpec>()
  private var escapeID: UInt32?
  private var escapePressTime: TimeInterval?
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

  mutating func unregister(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Event] {
    combos.removeAll()
    comboPressTimes.removeAll()
    modifiers.removeAll()
    defer { down.removeAll() }
    return down.map { .cancel($0, now) }
  }

  mutating func resetTransientState(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Event] {
    escapePressTime = nil
    comboPressTimes.removeAll()
    for index in modifiers.indices {
      modifiers[index] = StandaloneShortcut(modifiers[index].spec)
    }
    let cancelled = Array(down)
    down.removeAll()
    return cancelled.map { .cancel($0, now) }
  }

  mutating func registerEscape() -> UInt32 {
    let id = allocateID()
    escapeID = id
    escapePressTime = nil
    return id
  }

  mutating func unregisterEscape() {
    escapeID = nil
    escapePressTime = nil
  }

  mutating func carbon(id: UInt32, pressed: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Event] {
    if id == escapeID {
      if pressed {
        if escapePressTime.map({ now - $0 >= 0.35 }) ?? true {
          escapePressTime = now
          return [.escape]
        }
        return []
      }
      escapePressTime = nil
      return []
    }
    guard let key = combos[id] else { return [] }
    if pressed {
      // A registered combination can consume its key before a local monitor sees it.
      for index in modifiers.indices { modifiers[index].suppressHeldKey() }
      // A second press after a missed key-up must recover the stale binding.
      if let prior = comboPressTimes[key], now - prior < 0.35 { return [] }
      down.insert(key)
      comboPressTimes[key] = now
      return [.press(key, now)]
    }
    comboPressTimes.removeValue(forKey: key)
    return down.remove(key) != nil ? [.release(key, now)] : []
  }

  mutating func update(flags: CGEventFlags, now: TimeInterval, keyIdle: TimeInterval,
                       pointerIdle: TimeInterval = .greatestFiniteMagnitude,
                       source: Source, suppress: Bool = false) -> [Event] {
    var result = [Event]()
    for index in modifiers.indices {
      let events = modifiers[index].update(flags: flags, now: now, keyIdle: keyIdle,
                                           pointerIdle: pointerIdle, source: source, suppress: suppress)
      for event in events {
        switch event {
        case .press(let key, _): down.insert(key)
        case .release(let key, _), .cancel(let key, _): down.remove(key)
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

  static let activityKeyEventTypes: [CGEventType] = [.keyDown]
  static let activityPointerEventTypes: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

  static func isSystemMediaKeyDown(subtypeRawValue: Int16, data1: Int) -> Bool {
    guard subtypeRawValue == 8 else { return false } // NX_SUBTYPE_AUX_CONTROL_BUTTONS
    let keyState = (data1 & 0x0000_FF00) >> 8
    return keyState == 0x0A // NX_KEYDOWN
  }

  static func adjustIdle(_ rawIdle: TimeInterval, lag: TimeInterval) -> TimeInterval {
    guard rawIdle.isFinite else { return .greatestFiniteMagnitude }
    if lag <= 0 { return rawIdle }
    // If rawIdle < lag, the event occurred AFTER eventTime (not before/during the shortcut).
    if rawIdle < lag { return .greatestFiniteMagnitude }
    return rawIdle - lag
  }

  var onMainPressed: ((HotKeySpec, TimeInterval) -> Void)?
  var onMainReleased: ((HotKeySpec, TimeInterval) -> Void)?
  var onMainCancelled: ((HotKeySpec, TimeInterval) -> Void)?
  var onEscapePressed: (() -> Void)?
  /// Secure Input can withhold a held modifier's release, so while this reports it a poll drops the hold.
  /// Defaults to the system flag, which another app may hold while the focused field is an ordinary one.
  var secureInput: () -> Bool = { IsSecureEventInputEnabled() }

  private var handlerRef: EventHandlerRef?
  private var mainRefs = [EventHotKeyRef]()
  private var escapeRef: EventHotKeyRef?
  private var router = HotKeyRouter()
  private var generation: UInt64 = 0
  private var localModifierMonitor: Any?
  private var globalModifierMonitor: Any?
  private var resignActiveObserver: NSObjectProtocol?
  private var workspaceObservers = [NSObjectProtocol]()
  private var distributedObservers = [NSObjectProtocol]()
  private var modifierPollTimer: DispatchSourceTimer?
  private var activePollIntervalMs: Int = 0
  private var configuredModifierKeyCodes = Set<UInt32>()
  private var unverifiedModifiers = Set<UInt32>()
  private var globalMonitorInstalled = false

  private let wsCenter: NotificationCenter
  private let distCenter: NotificationCenter

  #if MOMONGA_TESTS
  init(testCenter: NotificationCenter) {
    wsCenter = testCenter
    distCenter = testCenter
  }

  convenience init(testCenter: NotificationCenter, held: HotKeySpec, verified: Bool) {
    self.init(testCenter: testCenter)
    installSystemStateObservers()
    _ = router.register([held]) { _, _ in noErr }
    configuredModifierKeyCodes = [held.keyCode]
    globalMonitorInstalled = true
    if !verified { unverifiedModifiers = configuredModifierKeyCodes }
    _ = router.update(flags: .maskSecondaryFn, now: 1, keyIdle: 10, source: .event)
    _ = router.update(flags: .maskSecondaryFn, now: 1.1, keyIdle: 10, source: .poll)
    syncModifierPollTimer()
  }

  var testPollInterval: Int { activePollIntervalMs }

  func testPoll(flags: CGEventFlags) { sampleModifiers(flags: flags, source: .poll) }

  func testEscapeProbe() -> (TimeInterval) -> Bool {
    let id = router.registerEscape()
    return { self.router.carbon(id: id, pressed: true, now: $0) == [.escape] }
  }
  #endif

  init() {
    wsCenter = NSWorkspace.shared.notificationCenter
    distCenter = DistributedNotificationCenter.default()
    installHandler()
    installSystemStateObservers()
  }

  deinit {
    unregisterMain()
    unregisterEscape()
    for obs in workspaceObservers { wsCenter.removeObserver(obs) }
    workspaceObservers.removeAll()
    for obs in distributedObservers { distCenter.removeObserver(obs) }
    distributedObservers.removeAll()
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
      let modCodes = Set(specs.filter(\.isStandaloneModifier).map(\.keyCode))
      configuredModifierKeyCodes = modCodes
      unverifiedModifiers = modCodes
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

  /// Whether a caller holds Escape. Tests read it, since only the app's handler can register it.
  private(set) var wantsEscape = false

  func registerTemporaryEscape() {
    wantsEscape = true
    guard escapeRef == nil, handlerRef != nil else { return }
    let id = EventHotKeyID(signature: Self.signature, id: router.registerEscape())
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(UInt32(kVK_Escape), 0, id, GetApplicationEventTarget(), 0, &ref)
    if status == noErr, let ref {
      escapeRef = ref
    } else {
      escapeRef = nil
      router.unregisterEscape()
    }
  }

  func unregisterEscape() {
    wantsEscape = false
    router.unregisterEscape()
    let ref = escapeRef
    escapeRef = nil
    if let ref {
      _ = UnregisterEventHotKey(ref)
    }
  }

  private func deliver(_ events: [HotKeyRouter.Event]) {
    let current = generation
    for event in events {
      guard generation == current else { break }
      switch event {
      case .press(let key, let time): onMainPressed?(key, time)
      case .release(let key, let time): onMainReleased?(key, time)
      case .cancel(let key, let time): onMainCancelled?(key, time)
      case .escape: onEscapePressed?()
      }
    }
  }

  // MARK: - Sleep / Lock / Wake Observers

  private func runOnMainSynchronouslyIfPossible(_ block: @escaping () -> Void) {
    if Thread.isMainThread {
      block()
    } else {
      DispatchQueue.main.async(execute: block)
    }
  }

  private func installSystemStateObservers() {
    let resetNames: [NSNotification.Name] = [
      NSWorkspace.willSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.screensDidSleepNotification,
    ]
    for name in resetNames {
      let obs = wsCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
        self?.runOnMainSynchronouslyIfPossible { [weak self] in
          self?.resetTransientState()
        }
      }
      workspaceObservers.append(obs)
    }

    let wakeObs = wsCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
      self?.runOnMainSynchronouslyIfPossible { [weak self] in
        guard let self else { return }
        if self.router.hasModifiers {
          self.unverifiedModifiers = self.configuredModifierKeyCodes
        }
        self.resetTransientState()
      }
    }
    workspaceObservers.append(wakeObs)

    let activateObs = wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] _ in
      self?.runOnMainSynchronouslyIfPossible { [weak self] in
        guard let self, self.router.holdingModifier else { return }
        self.sampleModifiers(source: .resign)
      }
    }
    workspaceObservers.append(activateObs)

    let lockObs = distCenter.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: nil) { [weak self] _ in
      self?.runOnMainSynchronouslyIfPossible { [weak self] in
        self?.resetTransientState()
      }
    }
    distributedObservers.append(lockObs)

    let unlockObs = distCenter.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil) { [weak self] _ in
      self?.runOnMainSynchronouslyIfPossible { [weak self] in
        guard let self else { return }
        if self.router.hasModifiers {
          self.unverifiedModifiers = self.configuredModifierKeyCodes
        }
        self.resetTransientState()
      }
    }
    distributedObservers.append(unlockObs)
  }

  // MARK: - Shared modifier monitoring

  private func startStandaloneModifierMonitors() {
    let current = generation
    localModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .systemDefined]) { [weak self] event in
      guard let self, generation == current else { return event }
      if event.type == .flagsChanged {
        sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)),
                        eventTime: event.timestamp, source: .event)
      } else if event.type == .keyDown {
        if router.holdingModifier {
          sampleModifiers(eventTime: event.timestamp, source: .poll, suppress: true)
        }
      } else if event.type == .systemDefined,
                Self.isSystemMediaKeyDown(subtypeRawValue: event.subtype.rawValue, data1: event.data1),
                router.holdingModifier {
        sampleModifiers(eventTime: event.timestamp, source: .poll, suppress: true)
      }
      return event
    }

    globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .systemDefined]) { [weak self] event in
      guard let self, generation == current else { return }
      if event.type == .flagsChanged {
        unverifiedModifiers.removeAll()
        sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)),
                        eventTime: event.timestamp, source: .event)
      } else if event.type == .systemDefined,
                Self.isSystemMediaKeyDown(subtypeRawValue: event.subtype.rawValue, data1: event.data1),
                router.holdingModifier {
        sampleModifiers(eventTime: event.timestamp, source: .poll, suppress: true)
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
    configuredModifierKeyCodes.removeAll()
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
      // fall back to coalesced polling until any global flagsChanged event confirms monitoring is active.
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

  static func eventTimestamp(_ timestamp: TimeInterval?, uptime: TimeInterval) -> TimeInterval {
    guard let ts = timestamp, ts.isFinite, ts > 0, ts <= uptime + 0.5, uptime - ts < 5 else { return uptime }
    return min(ts, uptime)
  }

  private func sampleModifiers(flags: CGEventFlags = CGEventSource.flagsState(.combinedSessionState),
                               eventTime: TimeInterval? = nil,
                               source: HotKeyRouter.Source, suppress: Bool = false) {
    // If macOS enters Secure Event Input (e.g. password field), drop held modifier ownership so Fn cannot stick.
    let effectiveSource: HotKeyRouter.Source = (source == .poll && router.holdingModifier && secureInput()) ? .resign : source
    let effectiveSuppress = suppress || (effectiveSource == .resign && source == .poll)

    let uptime = ProcessInfo.processInfo.systemUptime
    let effectiveNow = Self.eventTimestamp(eventTime, uptime: uptime)
    let lag = max(0, uptime - effectiveNow)

    // Detect keyboard & mouse-button combinations in other apps using only idle durations, never key identities.
    // Deliberately excludes .keyUp (typing rollover) and .scrollWheel (inertial trackpad momentum).
    let keyIdle: TimeInterval
    let pointerIdle: TimeInterval
    if router.holdingModifier {
      let src = CGEventSourceStateID.combinedSessionState
      let rawKeyIdle = Self.activityKeyEventTypes
        .map { CGEventSource.secondsSinceLastEventType(src, eventType: $0) }
        .min() ?? .greatestFiniteMagnitude
      let rawPointerIdle = Self.activityPointerEventTypes
        .map { CGEventSource.secondsSinceLastEventType(src, eventType: $0) }
        .min() ?? .greatestFiniteMagnitude
      keyIdle = Self.adjustIdle(rawKeyIdle, lag: lag)
      pointerIdle = Self.adjustIdle(rawPointerIdle, lag: lag)
    } else {
      keyIdle = .greatestFiniteMagnitude
      pointerIdle = .greatestFiniteMagnitude
    }

    let events = router.update(flags: flags, now: effectiveNow, keyIdle: keyIdle,
                               pointerIdle: pointerIdle, source: effectiveSource, suppress: effectiveSuppress)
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
        let rawTime = TimeInterval(GetEventTime(eventRef))
        let fallbackTime = ProcessInfo.processInfo.systemUptime
        let eventTime = (rawTime.isFinite && rawTime > 0 && rawTime <= fallbackTime + 1.0) ? rawTime : fallbackTime
        DispatchQueue.main.async { [weak mgr] in
          guard let mgr else { return }
          let pressed = kind == UInt32(kEventHotKeyPressed)
          mgr.deliver(mgr.router.carbon(id: hotKeyID, pressed: pressed, now: eventTime))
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
