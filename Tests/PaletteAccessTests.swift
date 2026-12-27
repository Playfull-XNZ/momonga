import Combine
import Foundation

func L(_ zh: String, _ en: String) -> String { en }

/// Turning on the 小飞鼠听写 palette, against a fake catalog. Nothing here reads or changes the
/// input source catalog.
@main enum PaletteAccessTests {
  final class Fake {
    var supported = true
    var installed = true
    var listed = false
    var enabled = false
    var registerStatus: Int32 = 0
    var enableStatus: Int32 = 0
    /// Whether the person clicks Allow when macOS asks.
    var allows = true
    var calls: [String] = []
    var lines: [String] = []
    var reads = 0
    /// V2.1-PAL-17: the live catalog calls HIToolbox, which traps off the main thread. Each fake
    /// closure traps the same way, so a path that leaves the main actor fails here.
    var catalog: DictationPaletteAccess.Catalog {
      DictationPaletteAccess.Catalog(
        installed: { dispatchPrecondition(condition: .onQueue(.main)); return self.installed },
        enabled: { dispatchPrecondition(condition: .onQueue(.main)); self.reads += 1; return self.listed ? self.enabled : nil },
        register: {
          dispatchPrecondition(condition: .onQueue(.main))
          self.calls.append("register")
          if self.registerStatus == 0 { self.listed = true }
          return self.registerStatus
        },
        requestEnable: {
          dispatchPrecondition(condition: .onQueue(.main))
          self.calls.append("enable")
          if self.enableStatus == 0 && self.allows { self.enabled = true }
          return self.enableStatus
        },
        log: { self.lines.append($0) },
        supported: { dispatchPrecondition(condition: .onQueue(.main)); return self.supported })
    }
  }

  @MainActor static func main() async throws {
    let instant: (Duration) async -> Void = { _ in await Task.yield() }
    func enable(_ fake: Fake) async throws -> DictationPaletteAccess.Outcome {
      try await DictationPaletteAccess.enable(fake.catalog, poll: .milliseconds(1), sleep: instant)
    }

    // V2.1-PAL-7: one request, registering first when macOS does not list it yet. It returns as
    // soon as macOS has the request: nothing waits for the sheet (V2.1-PAL-10).
    let fresh = Fake()
    fresh.allows = false
    do { let state = await DictationPaletteAccess.state(fresh.catalog); precondition(state == .off) }
    do { let outcome = try await enable(fresh); precondition(outcome == .asked && fresh.calls == ["register", "enable"]) }
    do { let state = await DictationPaletteAccess.state(fresh.catalog); precondition(state == .off) }
    fresh.enabled = true
    do { let state = await DictationPaletteAccess.state(fresh.catalog); precondition(state == .on) }

    // Already on: macOS is not asked again, so no sheet appears.
    do { let outcome = try await enable(fresh); precondition(outcome == .on && fresh.calls == ["register", "enable"]) }

    // Listed but off: only the request.
    let listed = Fake()
    listed.listed = true
    do { let outcome = try await enable(listed); precondition(outcome == .asked && listed.calls == ["enable"]) }

    // A registration that turns out to be on already (an approval left from an earlier copy) asks nothing.
    let leftover = Fake()
    leftover.registerStatus = 0
    leftover.enabled = true
    do { let outcome = try await enable(leftover); precondition(outcome == .on && leftover.calls == ["register"]) }

    // A registration macOS never lists still asks once, after a bounded wait.
    let unlisted = Fake()
    var never = unlisted.catalog
    never.register = { unlisted.calls.append("register"); return 0 }
    never.requestEnable = { unlisted.calls.append("enable"); return 0 }
    do {
      let start = ContinuousClock.now
      let outcome = try await DictationPaletteAccess.enable(never, listing: .milliseconds(50), poll: .milliseconds(5))
      precondition(outcome == .asked && unlisted.calls == ["register", "enable"] && ContinuousClock.now - start < .seconds(2))
    }

    // V2.1-PAL-17: called from outside the main actor, as from a detached task, the catalog is
    // still read on the main thread.
    let detached = Fake()
    detached.listed = true
    do {
      let catalog = detached.catalog
      let state = await Task.detached { await DictationPaletteAccess.state(catalog) }.value
      let outcome = try await Task.detached { try await DictationPaletteAccess.enable(catalog) }.value
      precondition(state == .off && outcome == .asked && detached.calls == ["enable"])
    }

    // Each failure names its cause.
    let missing = Fake()
    missing.installed = false
    do { let state = await DictationPaletteAccess.state(missing.catalog); precondition(state == .notInstalled) }
    do { _ = try await enable(missing); fatalError("Enabled a palette that is not installed") }
    catch let failure as DictationPaletteAccess.Failure { precondition(failure == .notInstalled && missing.calls.isEmpty) }
    let refused = Fake()
    refused.registerStatus = -50
    do { _ = try await enable(refused); fatalError("Ignored a failed registration") }
    catch let failure as DictationPaletteAccess.Failure {
      precondition(failure == .register(-50) && failure.message.contains("-50") && refused.calls == ["register"])
    }
    let denied = Fake()
    denied.listed = true
    denied.enableStatus = -50
    do { _ = try await enable(denied); fatalError("Ignored a refused request") }
    catch let failure as DictationPaletteAccess.Failure {
      precondition(failure == .enable(-50) && failure.message.contains("-50") && denied.calls == ["enable"])
    }
    // V2.1-PAL-37: each step of a click is one line of the developer edition's log, codes only.
    let logged = Fake()
    do { _ = try await enable(logged) }
    precondition(logged.lines == ["enable: installed true", "enable: state unlisted", "enable: register status 0",
                                  "enable: after registering off", "enable: TISEnableInputSource status 0"], "\(logged.lines)")
    precondition(missing.lines == ["enable: installed false"], "\(missing.lines)")
    precondition(refused.lines.last == "enable: register status -50", "\(refused.lines)")
    precondition(denied.lines == ["enable: installed true", "enable: state off", "enable: TISEnableInputSource status -50"], "\(denied.lines)")
    precondition(fresh.lines.suffix(2) == ["enable: installed true", "enable: state on"], "\(fresh.lines)")
    for failure in [DictationPaletteAccess.Failure.notInstalled, .register(-50), .enable(-50)] {
      precondition(failure.message.contains("小飞鼠听写"), "The message must name the component")
    }
    // V2.1-PAL-39: below macOS 27.2 the row is off with a note and a click asks nothing of macOS.
    func version(_ major: Int, _ minor: Int, _ patch: Int = 0) -> OperatingSystemVersion {
      OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
    }
    for (v, expected) in [(version(27, 2), true), (version(27, 2, 1), true), (version(27, 3), true), (version(28, 0), true),
                          (version(27, 1, 9), false), (version(27, 0, 1), false), (version(26, 9), false), (version(15, 5), false)] {
      precondition(PaletteSupport.supported(v) == expected, "\(v)")
    }
    let old = Fake()
    old.supported = false
    old.listed = true
    let oldState = await DictationPaletteAccess.state(old.catalog)
    precondition(oldState == .unsupported && old.reads == 0)
    do { _ = try await enable(old); preconditionFailure("Turned on below macOS 27.2") }
    catch let failure as DictationPaletteAccess.Failure {
      precondition(failure == .unsupported && old.calls.isEmpty && old.reads == 0 && !old.enabled)
      precondition(failure.message == "Requires macOS 27.2 or later." && failure.message == DictationPaletteAccess.unsupportedNote)
    }
    precondition(old.lines == ["enable: unsupported on this macOS"], "\(old.lines)")
    // V2.1-PAL-19: another request while System Settings is still open shows no prompt; the note
    // names quitting it first.
    precondition(DictationPaletteAccess.notAllowed.contains("quit System Settings first, then click Turn On"))
    // V2.1-PAL-42: the row observes the enabled-sources notice with .deliverImmediately, so macOS
    // does not hold it while 小飞鼠 is in the background. (A test process cannot be suspended, so
    // the center records what the subscription asks for and forwards to the real one.) One log
    // line per receipt, and nothing after the row stops listening.
    do {
      final class Recording: DistributedNotificationCenter, @unchecked Sendable {
        var behaviors: [DistributedNotificationCenter.SuspensionBehavior] = []
        var names: [String] = []
        var removed = 0
        override func addObserver(_ observer: Any, selector: Selector, name: NSNotification.Name?, object: String?,
                                  suspensionBehavior: DistributedNotificationCenter.SuspensionBehavior) {
          behaviors.append(suspensionBehavior)
          names.append(name?.rawValue ?? "")
          DistributedNotificationCenter.default().addObserver(observer, selector: selector, name: name, object: object,
                                                              suspensionBehavior: suspensionBehavior)
        }
        override func removeObserver(_ observer: Any) {
          removed += 1
          DistributedNotificationCenter.default().removeObserver(observer)
        }
      }
      let center = Recording(), real = DistributedNotificationCenter.default()
      let name = Notification.Name("test.momonga.palette-notice.\(UUID().uuidString)")
      var lines: [String] = [], received = 0, ordinary = 0
      let notices = DictationPaletteAccess.notices(named: name, center: center) { lines.append($0) }
      precondition(center.behaviors.isEmpty, "Observing before anyone subscribed")
      let subscription = notices.sink { _ in received += 1 }
      precondition(center.behaviors == [.deliverImmediately], "\(center.behaviors.map(\.rawValue))")
      let control = real.publisher(for: name).sink { _ in ordinary += 1 }
      func spin(until done: () -> Bool) async {
        let end = Date().addingTimeInterval(3)
        while !done() && Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
      }
      for count in 1...2 {
        real.postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: false)
        await spin { received == count && ordinary == count }
        precondition(received == count && ordinary == count, "received \(received) ordinary \(ordinary) of \(count)")
      }
      precondition(lines == Array(repeating: "notice received: \(name.rawValue)", count: 2), "\(lines)")
      subscription.cancel()
      precondition(center.removed >= 1, "Still observing after the row stopped")
      real.postNotificationName(name, object: nil, userInfo: nil, deliverImmediately: false)
      await spin { ordinary == 3 }
      precondition(ordinary == 3 && received == 2 && lines.count == 2, "Still listening after the row stopped")
      control.cancel()
      // The row listens to the notice macOS posts on 允许 (seen on 27.3.1): the non-keyboard one,
      // not the keyboard one. Checked by name only: posting it here would reach every app.
      let palette = Recording()
      let row = DictationPaletteAccess.sourcesChanged(center: palette) { _ in }.sink { _ in }
      precondition(palette.names == ["com.apple.Carbon.TISNotifyEnabledNonKeyboardInputSourcesChanged"]
                   && palette.behaviors == [.deliverImmediately], "\(palette.names)")
      row.cancel()
      precondition(palette.removed >= 1)
    }
    print("Palette access: one request from the settings row, registration first, no wait for the sheet, causes named")
  }
}
