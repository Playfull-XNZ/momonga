import Foundation

func L(_ zh: String, _ en: String) -> String { en }

/// Turning on the 小飞鼠听写 palette, against a fake catalog. Nothing here reads or changes the
/// input source catalog.
@main enum PaletteAccessTests {
  final class Fake {
    var installed = true
    var listed = false
    var enabled = false
    var registerStatus: Int32 = 0
    var enableStatus: Int32 = 0
    /// Whether the person clicks Allow when macOS asks.
    var allows = true
    var calls: [String] = []
    var catalog: DictationPaletteAccess.Catalog {
      DictationPaletteAccess.Catalog(
        installed: { self.installed },
        enabled: { self.listed ? self.enabled : nil },
        register: {
          self.calls.append("register")
          if self.registerStatus == 0 { self.listed = true }
          return self.registerStatus
        },
        requestEnable: {
          self.calls.append("enable")
          if self.enableStatus == 0 && self.allows { self.enabled = true }
          return self.enableStatus
        })
    }
  }

  @MainActor static func main() async throws {
    let instant: (Duration) async -> Void = { _ in await Task.yield() }
    func enable(_ fake: Fake, limit: Duration = .seconds(5)) async throws -> DictationPaletteAccess.State {
      try await DictationPaletteAccess.enable(fake.catalog, limit: limit, poll: .milliseconds(1), sleep: instant)
    }

    // V2.1-PAL-7: one request, registering first when macOS does not list it yet.
    let fresh = Fake()
    precondition(DictationPaletteAccess.state(fresh.catalog) == .off)
    do { let state = try await enable(fresh); precondition(state == .on && fresh.calls == ["register", "enable"]) }
    precondition(DictationPaletteAccess.state(fresh.catalog) == .on)

    // Already on: macOS is not asked again, so no sheet appears.
    do { let state = try await enable(fresh); precondition(state == .on && fresh.calls == ["register", "enable"]) }

    // Listed but off: only the request.
    let listed = Fake()
    listed.listed = true
    do { let state = try await enable(listed); precondition(state == .on && listed.calls == ["enable"]) }

    // An unanswered sheet leaves it off after the wait, asked once.
    let unanswered = Fake()
    unanswered.listed = true
    unanswered.allows = false
    do { let state = try await enable(unanswered, limit: .milliseconds(30)); precondition(state == .off && unanswered.calls == ["enable"]) }

    // Each failure names its cause.
    let missing = Fake()
    missing.installed = false
    precondition(DictationPaletteAccess.state(missing.catalog) == .notInstalled)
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
    for failure in [DictationPaletteAccess.Failure.notInstalled, .register(-50), .enable(-50)] {
      precondition(failure.message.contains("小飞鼠听写"), "The message must name the component")
    }
    print("Palette access: one request from the settings row, registration first, causes named")
  }
}
