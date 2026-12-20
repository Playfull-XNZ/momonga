import Foundation

// No system frameworks, real bundles or TIS writes. The activation code is
// compiled against these functions instead of Carbon.
typealias OSStatus = Int32
let noErr: OSStatus = 0
let kTISPropertyBundleID = "bundle" as CFString
let kTISPropertyInputSourceID = "id" as CFString
let kTISPropertyInputSourceIsEnabled = "enabled" as CFString
let kTISPropertyInputSourceIsEnableCapable = "enableable" as CFString
let kTISPropertyInputSourceIsSelected = "selected" as CFString
let kTISPropertyInputSourceIsSelectCapable = "selectable" as CFString
let parent = "app.momonga.inputmethod.Momonga"
let hans = parent + ".Hans"
let hant = parent + ".Hant"
let path = URL(fileURLWithPath: "/nonexistent/Momonga.app")
final class TISInputSource: NSObject {
  let id: CFString
  let on: Bool?
  let enableable: Bool
  var selected = false
  var selectable = true
  init(_ id: String, _ on: Bool?, enableable: Bool = true) {
    self.id = id as CFString
    self.on = on
    self.enableable = enableable
  }
}
private var catalog: [TISInputSource] = []
private var changes: [String] = []
private var now: TimeInterval = 0
private var status: OSStatus = noErr
private var active = true
private var reads = 0
func TISCreateInputSourceList(_ filter: CFDictionary?, _ all: Bool) -> Unmanaged<CFArray>? {
  reads += 1
  guard let filter = filter as? [String: String], filter["bundle"] == parent else {
    preconditionFailure("Unscoped catalog access")
  }
  return .passRetained(catalog.filter { (all || $0.on == true) && (filter["id"] == nil || $0.id as String == filter["id"]) } as CFArray)
}
func TISGetInputSourceProperty(_ item: TISInputSource, _ key: CFString) -> UnsafeMutableRawPointer? {
  if key == kTISPropertyInputSourceID { return Unmanaged.passUnretained(item.id).toOpaque() }
  let flags: [CFString: Bool?] = [kTISPropertyInputSourceIsEnabled: item.on, kTISPropertyInputSourceIsEnableCapable: item.enableable,
                                   kTISPropertyInputSourceIsSelected: item.selected, kTISPropertyInputSourceIsSelectCapable: item.selectable]
  guard let entry = flags[key] else { preconditionFailure("Unexpected property \(key)") }
  guard let flag = entry else { return nil }
  return Unmanaged.passUnretained(flag ? kCFBooleanTrue! : kCFBooleanFalse!).toOpaque()
}
func TISRegisterInputSource(_ url: CFURL) -> OSStatus {
  precondition(url as URL == path)
  changes.append("register")
  return status
}
func TISEnableInputSource(_ item: TISInputSource) -> OSStatus {
  precondition(catalog.contains { $0 === item }, "A stale source was retained")
  changes.append(item.id as String)
  return status // An accepted request changes nothing until the system answers.
}
func TISSelectInputSource(_ item: TISInputSource) -> OSStatus {
  precondition(catalog.contains { $0 === item }, "A stale source was retained")
  precondition(item.on == true && item.selectable, "Only an enabled, selectable mode may be selected")
  changes.append("select " + (item.id as String))
  guard status == noErr else { return status }
  for source in catalog { source.selected = source === item }
  return noErr
}
// No disable API is provided. Using it fails compilation.

let kTISNotifyEnabledKeyboardInputSourcesChanged = "test.momonga.activation" as CFString
@MainActor enum KeyboardApproval {
  static let center = NotificationCenter()
  static func request(_ source: TISInputSource) -> OSStatus { TISEnableInputSource(source) }
  static func changed() {
    center.post(name: .init(kTISNotifyEnabledKeyboardInputSourcesChanged as String), object: nil)
  }
}

@main enum ActivationTests {
  typealias Activation = InputMethodActivation

  static func reset(_ registered: Bool = true, parentEnabled: Bool = false,
                    simplified: Bool = true, traditional: Bool = false) {
    catalog = registered ? [TISInputSource(parent, parentEnabled), TISInputSource(hans, simplified), TISInputSource(hant, traditional)] : []
    now = 0
    changes = []
    status = noErr
    active = true
    reads = 0
  }

  static func run(_ tick: () -> Void = {}) -> Activation.Outcome {
    var attempt = Activation.Attempt(at: path, now: now)
    while active {
      if let result = attempt.advance(now: now, requestParent: TISEnableInputSource) { return result }
      now += 0.5
      precondition(now <= 245, "Unbounded wait")
      tick()
    }
    return .cancelled
  }

  @MainActor static func testSession() async {
    func awaitRequest() async {
      for _ in 0..<100 where changes.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
      precondition(changes == [parent])
    }
    reset()
    var notices = 0
    let first = Task { await InputMethodSession.enable(at: path) { notices += 1 } }
    await awaitRequest()
    let overlap = await InputMethodSession.enable(at: path) { notices += 1 }
    precondition(overlap == .cancelled && notices == 1)
    for _ in 0..<50 { KeyboardApproval.changed() }
    try? await Task.sleep(for: .milliseconds(30))
    precondition(changes == [parent] && !Activation.isEnabled)
    catalog[0] = TISInputSource(parent, true)
    KeyboardApproval.changed()
    let result = await first.value
    precondition(result == .enabled && changes == [parent])
    let again = await InputMethodSession.enable(at: path) { notices += 1 }
    precondition(again == .enabled && changes == [parent] && notices == 1)

    reset()
    let cancelled = Task { await InputMethodSession.enable(at: path) }
    await awaitRequest()
    cancelled.cancel()
    let stopped = await cancelled.value
    let previous = reads
    for _ in 0..<5 { KeyboardApproval.changed() }
    try? await Task.sleep(for: .milliseconds(50))
    precondition(stopped == .cancelled && changes == [parent] && reads == previous)

    reset()
    let missed = Task { await InputMethodSession.enable(at: path) }
    await awaitRequest()
    catalog[0] = TISInputSource(parent, true)
    let viaTimer = await missed.value
    precondition(viaTimer == .enabled && changes == [parent])

    reset()
    status = -50
    let failed = await InputMethodSession.enable(at: path)
    precondition(failed == .rejected && changes == [parent])
    print("Async setup: one request, overlapping clicks, notifications, cancellation and missed notification passed")
  }

  static func testDelayedModes() {
    // Just after Allow, the catalog can temporarily omit the user's active
    // mode. A disabled Hans alone is not a request to turn it on.
    for late in [hant, hans] {
      for enabled in [true, false] {
        reset(simplified: false)
        let result = run {
          if now == 0.5 {
            catalog = [TISInputSource(parent, true), TISInputSource(late == hans ? hant : hans, false)]
          } else if now == 1 {
            guard changes == [parent] else {
              print("Before \(late) appeared, activation also requested \(changes)")
              exit(1)
            }
            catalog.append(TISInputSource(late, enabled))
          } else if !enabled && now == 1.5 {
            catalog = [TISInputSource(parent, true), TISInputSource(hans, true)]
          }
        }
        precondition(result == .enabled && changes == (enabled ? [parent] : [parent, hans]))
      }
    }
    reset(parentEnabled: true, simplified: false)
    catalog[2] = TISInputSource(hant, nil)
    precondition(run { catalog[2] = TISInputSource(hant, true) } == .enabled && changes.isEmpty)
    reset()
    catalog[0] = TISInputSource(parent, nil)
    precondition(run {
      if now == 0.5 { catalog = [] }
      if now == 1 { catalog = [TISInputSource(parent, true), TISInputSource(hant, true)] }
    } == .enabled && changes.isEmpty)
    print("Partial catalog: no mode requested until both Hans and Hant are known to be disabled")
    for lag in 0...100 {
      for preferred in [hans, hant] {
        reset(false)
        var attempt = Activation.Attempt(at: path, now: 0)
        var notices = 0
        func step(_ time: TimeInterval) -> Activation.Outcome? {
          attempt.advance(now: time, onRequest: { notices += 1 }, requestParent: TISEnableInputSource)
        }
        precondition(step(0) == nil && notices == 0)
        let mode = TISInputSource(preferred, true)
        catalog = [TISInputSource(parent, false), mode]
        precondition(step(1) == nil)
        for i in 0..<lag {
          precondition(step(Double(i) + 2) == nil)
        }
        catalog = [TISInputSource(parent, true)]
        precondition(step(103) == nil)
        catalog.append(mode)
        precondition(step(104) == .enabled && changes == ["register", parent] && notices == 1)
      }
    }
    reset(simplified: false)
    var attempt = Activation.Attempt(at: path, now: 0)
    var notices = 0
    func step(_ time: TimeInterval) -> Activation.Outcome? {
      attempt.advance(now: time, onRequest: { notices += 1 }, requestParent: TISEnableInputSource)
    }
    precondition(step(0) == nil)
    catalog[0] = TISInputSource(parent, true)
    precondition(step(119) == nil)
    precondition(step(120) == .pending && changes == [parent, hans] && notices == 1)
    reset(parentEnabled: true, simplified: false)
    attempt = Activation.Attempt(at: path, now: 0)
    notices = 0
    precondition(step(0) == nil && step(1) == nil)
    catalog[1] = TISInputSource(hans, true)
    precondition(step(2) == .enabled && notices == 1 && changes == [hans])
    print("202 delayed Hans/Hant sequences and one shared 120s confirmation window passed")
  }

  /// Enabling never selects. The separate step after the user enabled 小飞鼠 does, once.
  static func testSelection() {
    reset(parentEnabled: true)
    precondition(Activation.selectAfterEnabling() && changes == ["select " + hans] && catalog[1].selected)
    precondition(Activation.selectAfterEnabling() && changes.count == 1, "An already selected mode stays")
    reset(parentEnabled: true, traditional: true)
    catalog[2].selected = true
    precondition(Activation.selectAfterEnabling() && changes.isEmpty, "The user's Traditional choice stays")
    // macOS 27: Hans reports enabled under a disabled parent. That is not ready.
    reset(parentEnabled: false)
    precondition(!Activation.selectAfterEnabling() && changes.isEmpty)
    reset(parentEnabled: true, simplified: false, traditional: true)
    precondition(Activation.selectAfterEnabling() && changes == ["select " + hant])
    reset(parentEnabled: true, traditional: true)
    catalog[1].selectable = false
    precondition(Activation.selectAfterEnabling() && changes == ["select " + hant])
    reset(parentEnabled: true)
    status = -50
    precondition(!Activation.selectAfterEnabling() && changes == ["select " + hans] && !catalog[1].selected)
    reset(false)
    precondition(!Activation.selectAfterEnabling() && changes.isEmpty)
    print("Selection after enabling: once, keeps a selected mode, never under a disabled parent")
  }

  @MainActor static func main() async {
    await testSession()
    testDelayedModes()
    testSelection()
    // The user can remove Momonga while macOS is enabling its first mode.
    // That must never trigger another request to add it.
    reset(parentEnabled: true, simplified: false)
    let removed = run { catalog[0] = TISInputSource(parent, false) }
    guard removed == .pending, changes == [hans], now == 0.5 else {
      print("Activation after withdrawal: \(changes), \(removed), \(now)s")
      exit(1)
    }
    for mask in 0..<8 {
      reset(parentEnabled: mask & 1 != 0, simplified: mask & 2 != 0, traditional: mask & 4 != 0)
      precondition(Activation.isEnabled == [3, 5, 7].contains(mask))
    }
    for delay in 0...17 {
      for firstSucceeds in [false, true] {
        reset(false)
        status = firstSucceeds ? noErr : -50
        var attempt = Activation.Attempt(at: path, now: 0)
        var result: Activation.Outcome?
        for count in 0...17 {
          if delay == count { catalog = [TISInputSource(parent, true), TISInputSource(hans, true)] }
          result = attempt.advance(now: Double(count) / 5, requestParent: TISEnableInputSource)
          if result != nil { break }
        }
        precondition(changes == (delay == 0 ? [] : ["register"]))
        precondition(result == (firstSucceeds || delay == 0 ? .enabled : .notRegistered))
      }
    }
    print("Eight readiness masks and 36 delayed or failed registration cases passed")

    // macOS 27.0.1: Hans defaults to true even with a disabled parent. TIS
    // returns noErr and only Settings opens. Never claim we have installed.
    reset()
    let stalled = run()
    precondition(stalled == .pending && now >= 120 && reads < 1100)
    precondition(changes == [parent] && !Activation.isEnabled)
    print("No confirmation: one request, pending after \(now)s, zero selections")

    for delay in [0.5, 4, 17, 119.5, 120] {
      reset()
      let result = run {
        if now >= delay { catalog[0] = TISInputSource(parent, true) }
      }
      precondition(result == .enabled && changes == [parent])
      print("Allow after \(delay)s: one request, confirmed, no keyboard change")
    }

    reset(false)
    precondition(run {
      if now >= 1 && catalog.isEmpty { catalog = [TISInputSource(parent, false), TISInputSource(hans, true)] }
      if now >= 5 { catalog[0] = TISInputSource(parent, true) }
    } == .enabled)
    precondition(changes == ["register", parent])
    reset(false)
    precondition(run() == .notRegistered && changes == ["register"] && now <= 6)

    // Partial catalog and interleaved notifications do not re-register or re-request.
    reset(false)
    catalog = [TISInputSource(parent, false)]
    var session = Activation.Attempt(at: path, now: 0)
    var confirmations = 0
    for count in 0...40 {
      if count == 1 || count == 10 { catalog = [] }
      if count == 3 || count == 12 { catalog = [TISInputSource(hans, true), TISInputSource(parent, false)] }
      let result = session.advance(now: Double(count) / 10) { item in
        precondition(item.id as String == parent)
        confirmations += 1
        return noErr
      }
      precondition(result == nil)
    }
    precondition(changes.isEmpty && confirmations == 1)
    catalog[1] = TISInputSource(parent, true)
    precondition(session.advance(now: 4.1) { _ in fatalError("Repeated request") } == .enabled)

    reset(simplified: false)
    precondition(run {
      if now >= 3 { catalog[0] = TISInputSource(parent, true) }
      if now >= 6 { catalog[1] = TISInputSource(hans, true) }
    } == .enabled)
    precondition(changes == [parent, hans])
    reset(parentEnabled: true, simplified: false)
    precondition(run() == .pending && changes == [hans])
    reset(parentEnabled: true, simplified: false, traditional: true)
    precondition(run() == .enabled && changes.isEmpty)
    reset(parentEnabled: true, traditional: true)
    precondition(run() == .enabled && changes.isEmpty)
    reset()
    status = -50
    precondition(run() == .rejected && changes == [parent] && now == 0)
    reset()
    precondition(run { active = false } == .cancelled && changes == [parent])
    reset()
    active = false
    precondition(run() == .cancelled && changes.isEmpty)
    reset()
    catalog.append(TISInputSource(parent, true))
    precondition(run() == .enabled && changes.isEmpty)
    reset()
    catalog[0] = TISInputSource(parent, false, enableable: false)
    precondition(run() == .rejected && changes.isEmpty)
    reset(parentEnabled: true, simplified: false)
    catalog[1] = TISInputSource(hans, false, enableable: false)
    precondition(run() == .rejected && changes.isEmpty)
    print("Registration, disabled modes, active Hant, rejection, cancellation and duplicate snapshots passed")
  }
}
