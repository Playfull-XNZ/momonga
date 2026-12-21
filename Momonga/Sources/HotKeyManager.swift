import AppKit
import Carbon
import Foundation

/// One modifier-only shortcut: its keys held together and nothing else. Fn on its own keeps the
/// gesture it always had, a press confirmed 45 ms after Fn goes down. Other modifiers belong to
/// everyday chords like ⌘C and ⇧A, so they confirm a press only after 0.3 s, as right ⌥ and right ⌘
/// always did. Letting go sooner without anything else is a tap. A key, a shortcut that fires,
/// another modifier or, except for Fn, a click while held makes a chord, which never presses and
/// cancels a press. Only modifier flags and idle times are read, never which keys were typed.
private struct ModifierShortcut {
  let spec: HotKeySpec
  let keys: Set<ModifierKey>
  private(set) var held = false
  /// When the keys went down, until a press is made or a chord rules it out.
  private var since: TimeInterval?
  private var pressed = false
  private var fromEvent = false
  private var ownedByEvent = false
  private var fnSeenInPoll = false
  private var fnPollClearedSince: TimeInterval?
  private var usedInShortcut = false

  init(_ spec: HotKeySpec, keys: Set<ModifierKey>) {
    self.spec = spec
    self.keys = keys
  }

  private var onlyFn: Bool { keys == [.fn] }

  /// A key or mouse shortcut fired while these keys were held, so they were part of it.
  mutating func suppressHeldKey(now: TimeInterval) -> [HotKeyRouter.Event] {
    guard held else { return [] }
    usedInShortcut = true
    since = nil
    guard pressed else { return [] }
    pressed = false
    return [.cancel(spec, now)]
  }

  /// Down when every key is held. Other is any modifier outside the shortcut, or a shared flag of a
  /// modifier the shortcut doesn't use. Caps Lock is a lock, not a held key, so it never counts.
  private func split(_ flags: CGEventFlags) -> (down: Bool, other: Bool) {
    let sample = ModifierKey.held(in: flags)
    let foreign = [CGEventFlags.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskNumericPad]
      .filter { shared in !keys.contains { $0.flags.shared == shared } }
    return (sample.isSuperset(of: keys),
            !sample.subtracting(keys).isEmpty || !flags.intersection(CGEventFlags(foreign)).isEmpty)
  }

  /// A poll can drop a side's own flag while the shared one stays, unless the other side explains it.
  private static func mayBeDown(_ key: ModifierKey, _ flags: CGEventFlags) -> Bool {
    let otherSide = key.otherSide.map { flags.rawValue & $0.flags.side != 0 } ?? false
    return flags.contains(key.flags.shared) && (flags.rawValue & key.flags.side != 0 || !otherSide)
  }

  mutating func update(flags: CGEventFlags, now: TimeInterval, keyIdle: TimeInterval,
                       pointerIdle: TimeInterval = .greatestFiniteMagnitude,
                       source: HotKeyRouter.Source, suppress: Bool) -> [HotKeyRouter.Event] {
    let (rawDown, other) = split(flags)
    guard rawDown || held else { return [] }
    let combined = other || suppress || usedInShortcut
    defer {
      if !held {
        usedInShortcut = false
        fromEvent = false
        fnSeenInPoll = false
        fnPollClearedSince = nil
      }
    }
    if rawDown && !held {
      since = now
      fromEvent = (source == .event)
    }
    // While the last event showed the keys down, a poll that leaves some out keeps the hold: some
    // keyboards omit Fn from polled flags, and some polls omit a side's own flag. Once a poll has
    // shown Fn during this hold, Fn staying clear for over 150 ms cancels it (never a release).
    var expiredByPollStale = false
    let fnInPoll = flags.contains(.maskSecondaryFn)
    switch source {
    case .resign:
      ownedByEvent = false
      fnSeenInPoll = false
      fnPollClearedSince = nil
    case .event:
      ownedByEvent = rawDown
      fnSeenInPoll = false
      fnPollClearedSince = nil
    case .poll:
      if keys.contains(.fn) && fnInPoll {
        fnSeenInPoll = true
        fnPollClearedSince = nil
      }
      if ownedByEvent && !rawDown {
        if keys.contains(where: { $0 != .fn && !Self.mayBeDown($0, flags) }) {
          ownedByEvent = false
        } else if keys.contains(.fn) && !fnInPoll && fnSeenInPoll {
          if let clearedSince = fnPollClearedSince {
            if now - clearedSince > 0.15 {
              ownedByEvent = false
              fnSeenInPoll = false
              fnPollClearedSince = nil
              expiredByPollStale = true
            }
          } else {
            fnPollClearedSince = now
          }
        }
      }
    }
    held = rawDown || ownedByEvent
    if expiredByPollStale {
      let wasPressed = pressed
      since = nil
      pressed = false
      return wasPressed ? [.cancel(spec, now)] : []
    }
    let slop: TimeInterval = fromEvent ? 0 : 0.055
    let idle = onlyFn ? keyIdle : min(keyIdle, pointerIdle)
    if combined || (since.map { idle <= now - $0 + slop || !idle.isFinite } ?? false) {
      since = nil
      if pressed {
        pressed = false
        return [.cancel(spec, now)]
      }
    } else if !held {
      let pressTime = since
      let wasPressed = pressed
      since = nil
      pressed = false
      if wasPressed { return [.release(spec, now)] }
      if let pressTime, source != .resign { return [.press(spec, pressTime), .release(spec, now)] }
    } else if let start = since, !pressed, fnPollClearedSince == nil, now - start >= (onlyFn ? 0.045 : 0.3) {
      pressed = true
      return [.press(spec, start)]
    }
    return []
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
  private var pressTimes = [HotKeySpec: TimeInterval]()
  private var modifiers = [ModifierShortcut]()
  /// Fn + key shortcuts. Carbon can't see Fn, so their keys are registered only while Fn is held
  /// and the plain key is never taken while Fn is up.
  private var fnKeys = [HotKeySpec]()
  /// Follows Fn for `fnKeys` by the Fn shortcut's own rules. Its presses are ignored.
  private var fnTracker: ModifierShortcut?
  private(set) var fnKeysBound = false
  private var buttons = [HotKeySpec]()
  private var down = Set<HotKeySpec>()
  private var escapeID: UInt32?
  private var escapePressTime: TimeInterval?
  /// Modifier flags matter: a modifier-only or Fn + key shortcut is registered.
  var hasModifiers: Bool { !modifiers.isEmpty || fnTracker != nil }
  var hasButtons: Bool { !buttons.isEmpty }
  var holdingModifier: Bool { modifiers.contains { $0.held } || wantsFnKeys }
  /// Fn is held, so the Fn + key shortcuts should own their keys now.
  var wantsFnKeys: Bool { fnTracker?.held == true }

  private mutating func allocateID() -> UInt32 {
    nextID &+= 1
    return nextID
  }

  mutating func register(_ specs: [HotKeySpec], bind: (UInt32, HotKeySpec) -> OSStatus)
    -> [HotKeySpec: OSStatus] {
    var seen = Set<HotKeySpec>()
    var failures = [HotKeySpec: OSStatus]()
    for spec in specs where seen.insert(spec).inserted {
      guard spec.isWellFormed else {
        failures[spec] = OSStatus(paramErr)
        continue
      }
      switch spec.trigger {
      case .modifiers(let keys): modifiers.append(ModifierShortcut(spec, keys: keys))
      case .mouse: buttons.append(spec)
      case .key where spec.fn: fnKeys.append(spec)
      case .key:
        let id = allocateID()
        let status = bind(id, spec)
        if status == noErr { combos[id] = spec } else { failures[spec] = status }
      }
    }
    if !fnKeys.isEmpty { fnTracker = ModifierShortcut(.fnSpec, keys: [.fn]) }
    return failures
  }

  mutating func unregister(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Event] {
    combos.removeAll()
    pressTimes.removeAll()
    modifiers.removeAll()
    fnKeys.removeAll()
    fnTracker = nil
    fnKeysBound = false
    buttons.removeAll()
    defer { down.removeAll() }
    return down.map { .cancel($0, now) }
  }

  mutating func resetTransientState(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Event] {
    escapePressTime = nil
    pressTimes.removeAll()
    modifiers = modifiers.map { ModifierShortcut($0.spec, keys: $0.keys) }
    if fnTracker != nil { fnTracker = ModifierShortcut(.fnSpec, keys: [.fn]) }
    let cancelled = Array(down)
    down.removeAll()
    return cancelled.map { .cancel($0, now) }
  }

  /// Fn went down: register the keys of the Fn + key shortcuts.
  mutating func bindFnKeys(_ bind: (UInt32, HotKeySpec) -> OSStatus) {
    fnKeysBound = true
    for spec in fnKeys {
      let id = allocateID()
      if bind(id, spec) == noErr { combos[id] = spec }
    }
  }

  /// Fn went up: forget those keys. One still held ends now, as if its key went up.
  mutating func unbindFnKeys(now: TimeInterval) -> [Event] {
    fnKeysBound = false
    combos = combos.filter { !$0.value.fn }
    return fnKeys.compactMap { release($0, now: now) }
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
    return pressed ? press(key, now: now) : release(key, now: now).map { [$0] } ?? []
  }

  /// A mouse button other than the primary and secondary ones went down or up. Its modifiers must
  /// match when it goes down. It goes up whatever is held by then.
  mutating func button(_ number: Int, pressed: Bool, flags: CGEventFlags,
                       now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Event] {
    guard pressed else { return buttons.filter { $0.trigger == .mouse(number) }.compactMap { release($0, now: now) } }
    guard let key = buttons.first(where: { $0.matches(button: number, flags: flags) }) else { return [] }
    return press(key, now: now)
  }

  private mutating func press(_ key: HotKeySpec, now: TimeInterval) -> [Event] {
    // A shortcut can consume its key before a local monitor sees it, so held modifiers learn here.
    var events = [Event]()
    for index in modifiers.indices { events += modifiers[index].suppressHeldKey(now: now) }
    for case .cancel(let cancelled, _) in events { down.remove(cancelled) }
    // A second press after a missed release must recover the stale one.
    if let prior = pressTimes[key], now - prior < 0.35 { return events }
    down.insert(key)
    pressTimes[key] = now
    return events + [.press(key, now)]
  }

  private mutating func release(_ key: HotKeySpec, now: TimeInterval) -> Event? {
    pressTimes.removeValue(forKey: key)
    return down.remove(key) != nil ? .release(key, now) : nil
  }

  mutating func update(flags: CGEventFlags, now: TimeInterval, keyIdle: TimeInterval,
                       pointerIdle: TimeInterval = .greatestFiniteMagnitude,
                       source: Source, suppress: Bool = false) -> [Event] {
    _ = fnTracker?.update(flags: flags, now: now, keyIdle: keyIdle, pointerIdle: pointerIdle,
                          source: source, suppress: suppress)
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
  /// Fn + key shortcuts, registered only while Fn is held.
  private var fnRefs = [EventHotKeyRef]()
  private var escapeRef: EventHotKeyRef?
  private var router = HotKeyRouter()
  private var generation: UInt64 = 0
  private var localMonitor: Any?
  private var globalMonitor: Any?
  private var resignActiveObserver: NSObjectProtocol?
  private var workspaceObservers = [NSObjectProtocol]()
  private var distributedObservers = [NSObjectProtocol]()
  private var modifierPollTimer: DispatchSourceTimer?
  private var activePollIntervalMs: Int = 0
  /// No global flagsChanged event has arrived since the modifier shortcuts were set up or the Mac
  /// woke, so polling covers taps until one shows that macOS delivers them.
  private var modifiersUnverified = false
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
    globalMonitorInstalled = true
    modifiersUnverified = !verified
    _ = router.update(flags: .maskSecondaryFn, now: 1, keyIdle: 10, source: .event)
    _ = router.update(flags: .maskSecondaryFn, now: 1.1, keyIdle: 10, source: .poll)
    syncModifierPollTimer()
  }

  var testPollInterval: Int { activePollIntervalMs }

  /// Stands in for Carbon, which tests never call: gets each registration, and nil for each removal.
  var testBind: ((UInt32, HotKeySpec?) -> OSStatus)?

  func testPoll(flags: CGEventFlags) { sampleModifiers(flags: flags, source: .poll) }

  func testCarbon(id: UInt32, pressed: Bool, now: TimeInterval) {
    deliver(router.carbon(id: id, pressed: pressed, now: now))
  }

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

  /// Key shortcuts go to Carbon, which takes the key from every app. Modifier-only shortcuts and
  /// mouse buttons are watched without taking anything, and Fn + key shortcuts wait for Fn.
  @discardableResult
  func registerMain(_ specs: [HotKeySpec]) -> [HotKeySpec: OSStatus] {
    unregisterMain()
    let failures = router.register(specs) { bind($0, $1, whileFn: false) }
    if router.hasModifiers || router.hasButtons {
      modifiersUnverified = router.hasModifiers
      startMonitors()
    }
    return failures
  }

  private func bind(_ id: UInt32, _ key: HotKeySpec, whileFn: Bool) -> OSStatus {
    #if MOMONGA_TESTS
    if let testBind { return testBind(id, key) }
    #endif
    guard handlerRef != nil, let keyCode = key.keyCode else { return OSStatus(eventNotHandledErr) }
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(keyCode, key.carbonModifiers,
                                     EventHotKeyID(signature: Self.signature, id: id),
                                     GetApplicationEventTarget(), 0, &ref)
    if status == noErr, let ref {
      if whileFn { fnRefs.append(ref) } else { mainRefs.append(ref) }
    }
    return status
  }

  /// Fn + key shortcuts own their keys only while Fn is held, so the plain key keeps typing.
  private func syncFnKeys(now: TimeInterval) {
    if router.wantsFnKeys, !router.fnKeysBound {
      router.bindFnKeys { bind($0, $1, whileFn: true) }
    } else if !router.wantsFnKeys, router.fnKeysBound {
      releaseFnKeys()
      deliver(router.unbindFnKeys(now: now))
    }
  }

  private func releaseFnKeys() {
    guard router.fnKeysBound else { return }
    #if MOMONGA_TESTS
    if let testBind { _ = testBind(0, nil) }
    #endif
    for ref in fnRefs { UnregisterEventHotKey(ref) }
    fnRefs.removeAll()
  }

  func resetTransientState() {
    deliver(router.resetTransientState())
    syncFnKeys(now: ProcessInfo.processInfo.systemUptime)
    syncModifierPollTimer()
  }

  /// Checks enabled macOS system shortcuts (Spotlight, Input Sources, Screenshots, etc.) that may
  /// conflict with a user-selected key combination even if Carbon registration succeeds.
  static func systemConflictName(for spec: HotKeySpec) -> String? {
    guard let specKeyCode = spec.keyCode else { return nil }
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
      if keyCode == Int(specKeyCode) && (cocoaMods & relevantMask) == targetCocoaMods {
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
    stopMonitors()
    for ref in mainRefs { UnregisterEventHotKey(ref) }
    mainRefs.removeAll()
    releaseFnKeys()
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
        if self.router.hasModifiers { self.modifiersUnverified = true }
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
        if self.router.hasModifiers { self.modifiersUnverified = true }
        self.resetTransientState()
      }
    }
    distributedObservers.append(unlockObs)
  }

  // MARK: - Watching modifiers and mouse buttons

  private func startMonitors() {
    let current = generation
    var localMask: AppKit.NSEvent.EventTypeMask = []
    var globalMask: AppKit.NSEvent.EventTypeMask = []
    if router.hasModifiers {
      localMask.formUnion([.flagsChanged, .keyDown, .systemDefined])
      globalMask.formUnion([.flagsChanged, .systemDefined])
    }
    if router.hasButtons {
      localMask.formUnion([.otherMouseDown, .otherMouseUp])
      globalMask.formUnion([.otherMouseDown, .otherMouseUp])
    }
    // Other apps' events reach the global monitor, this app's own the local one.
    localMonitor = NSEvent.addLocalMonitorForEvents(matching: localMask) { [weak self] event in
      guard let self, generation == current else { return event }
      handle(event, global: false)
      return event
    }
    globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: globalMask) { [weak self] event in
      guard let self, generation == current else { return }
      handle(event, global: true)
    }
    globalMonitorInstalled = (globalMonitor != nil)

    guard router.hasModifiers else { return }
    // Ignore shortcuts that were already held when the recorder handed control back.
    sampleModifiers(source: .poll, suppress: true)

    resignActiveObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, generation == current else { return }
      sampleModifiers(source: .resign)
    }
  }

  private func handle(_ event: NSEvent, global: Bool) {
    switch event.type {
    case .flagsChanged:
      // Mouse events need no permission, so only a flags event shows that these arrive.
      if global { modifiersUnverified = false }
      sampleModifiers(flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)),
                      eventTime: event.timestamp, source: .event)
    case .keyDown:
      if router.holdingModifier {
        sampleModifiers(eventTime: event.timestamp, source: .poll, suppress: true)
      }
    case .systemDefined:
      if Self.isSystemMediaKeyDown(subtypeRawValue: event.subtype.rawValue, data1: event.data1),
         router.holdingModifier {
        sampleModifiers(eventTime: event.timestamp, source: .poll, suppress: true)
      }
    case .otherMouseDown, .otherMouseUp:
      let now = Self.eventTimestamp(event.timestamp, uptime: ProcessInfo.processInfo.systemUptime)
      deliver(router.button(event.buttonNumber, pressed: event.type == .otherMouseDown,
                            flags: CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)), now: now))
      syncModifierPollTimer()
    default:
      break
    }
  }

  private func stopMonitors() {
    modifierPollTimer?.cancel()
    modifierPollTimer = nil
    activePollIntervalMs = 0
    modifiersUnverified = false
    if let localMonitor { NSEvent.removeMonitor(localMonitor) }
    localMonitor = nil
    if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
    globalMonitor = nil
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
    } else if !globalMonitorInstalled || modifiersUnverified {
      // Without Accessibility/Input Monitoring permissions, global flagsChanged events are not delivered;
      // fall back to coalesced polling until any global flagsChanged event confirms monitoring is active.
      // Every modifier shortcut can be tapped, and a tap is short.
      desiredMs = 35
    } else {
      desiredMs = 0
    }

    guard desiredMs != activePollIntervalMs || (desiredMs > 0 && modifierPollTimer == nil) else { return }
    modifierPollTimer?.cancel()
    modifierPollTimer = nil
    activePollIntervalMs = desiredMs
    guard desiredMs > 0 else { return }

    let current = generation
    let leewayMs = desiredMs <= 25 ? 5 : 10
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
    deliver(events)
    syncFnKeys(now: effectiveNow)
    syncModifierPollTimer()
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
