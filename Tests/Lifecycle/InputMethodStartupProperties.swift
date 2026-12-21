import AppKit

@MainActor
enum InputMethodStartupProperties {
  private typealias Failure = InputMethodStartup.Failure

  // A cold process left Download & Use unavailable. Test startup without touching
  // Launch Services, TIS, the installed IME, or the user's current keyboard.
  @MainActor private final class Fixture {
    var state = RimeConfigManager.IMKInstallState.ready
    var pid: Int32?
    /// macOS runs the installed bundle from App Translocation.
    var translocated = false
    /// The repair quits that copy and starts the installed one, which may not be visible yet.
    var restartWorks = true
    var afterRestart: Int32? = 55
    var restarts = 0
    var unchanged = true
    var verify: () throws -> Void = {}
    var launch: () throws -> Int32 = { 42 }
    var visibleAfter = 0
    var verifications = 0
    var launches = 0
    var waits = 0

    func start() async throws -> Int32 {
      try await InputMethodStartup.ensureRunning(state: { self.state }, running: {
        if self.translocated { return .translocated }
        return self.waits >= self.visibleAfter ? self.pid.map { .installed($0) } : nil
      }, restart: {
        self.restarts += 1
        guard self.restartWorks else { return }
        self.translocated = false
        self.pid = self.afterRestart
      }, verify: {
        self.verifications += 1
        try self.verify()
        return { self.unchanged }
      }, launch: { configuration in
        self.launches += 1
        precondition(!configuration.activates && !configuration.createsNewApplicationInstance)
        precondition(!configuration.addsToRecentItems && !configuration.promptsUserIfNeeded)
        precondition(!configuration.allowsRunningApplicationSubstitution)
        self.pid = 42
        return try self.launch()
      }, wait: { self.waits += 1 })
    }

    func expect(_ failure: Failure, launches: Int = 0) async throws {
      do {
        _ = try await start()
        preconditionFailure("Unexpected input method startup")
      } catch let actual as Failure {
        precondition(actual == failure && self.launches == launches)
      }
    }
  }

  static func run() async throws {
    let warm = Fixture()
    warm.pid = 99
    let existing = try await warm.start()
    precondition(existing == 99 && warm.verifications == 0 && warm.launches == 0)

    for lag in 0...20 {
      let cold = Fixture()
      cold.visibleAfter = lag
      let pid = try await cold.start()
      precondition(pid == 42 && cold.verifications == 1 && cold.launches == 1 && cold.waits == lag)
    }
    let missing = Fixture()
    missing.visibleAfter = .max
    try await missing.expect(.unavailable, launches: 1)
    precondition(missing.waits == 20)

    for state in [RimeConfigManager.IMKInstallState.notInstalled, .installedDisabled] {
      let expected: Failure = state == .notInstalled ? .notInstalled : .disabled
      let inactive = Fixture()
      inactive.state = state
      try await inactive.expect(expected)
      precondition(inactive.verifications == 0)
      let changed = Fixture()
      changed.verify = { [unowned changed] in changed.state = state }
      try await changed.expect(expected)
    }
    let concurrent = Fixture()
    concurrent.verify = { [unowned concurrent] in concurrent.pid = 77 }
    let borrowed = try await concurrent.start()
    precondition(borrowed == 77 && concurrent.launches == 0)

    let invalid = Fixture()
    invalid.verify = { throw Failure.unverified }
    try await invalid.expect(.unverified)
    let replaced = Fixture()
    replaced.unchanged = false
    try await replaced.expect(.unverified)
    let unrelated = Fixture()
    unrelated.launch = { 99 }
    try await unrelated.expect(.unverified, launches: 1)
    let switched = Fixture()
    switched.launch = { [unowned switched] in switched.unchanged = false; return 42 }
    try await switched.expect(.unverified, launches: 1)
    let invalidPID = Fixture()
    invalidPID.launch = { -1 }
    try await invalidPID.expect(.unavailable, launches: 1)
    let failed = Fixture()
    failed.launch = { throw CocoaError(.executableLoad) }
    try await failed.expect(.unavailable, launches: 1)

    // V2-W6-1: a copy macOS runs from App Translocation is ours, never "unverified". The
    // repair restarts it from Input Methods, then startup carries on.
    let translocated = Fixture()
    translocated.translocated = true
    let restarted = try await translocated.start()
    precondition(restarted == 55 && translocated.restarts == 1 && translocated.verifications == 0 && translocated.launches == 0)
    let quit = Fixture()
    quit.translocated = true
    quit.afterRestart = nil
    let started = try await quit.start()
    precondition(started == 42 && quit.restarts == 1 && quit.verifications == 1 && quit.launches == 1)
    let appeared = Fixture()
    appeared.verify = { [unowned appeared] in appeared.translocated = true }
    let late = try await appeared.start()
    precondition(late == 55 && appeared.restarts == 1 && appeared.launches == 0)
    // No quiet moment yet: say so and keep the choices, as for any copy that can't start.
    let stuck = Fixture()
    stuck.translocated = true
    stuck.restartWorks = false
    try await stuck.expect(.unavailable)
    precondition(stuck.restarts == 1 && stuck.verifications == 0)
    let relaunched = Fixture()
    relaunched.restartWorks = false
    relaunched.launch = { [unowned relaunched] in relaunched.translocated = true; return 42 }
    try await relaunched.expect(.unavailable, launches: 1)

    let cancelled = Fixture()
    cancelled.verify = { withUnsafeCurrentTask { $0?.cancel() } }
    do {
      _ = try await Task { @MainActor in try await cancelled.start() }.value
      preconditionFailure("Cancelled launch should stop before opening the IME")
    } catch is CancellationError { precondition(cancelled.launches == 0) }
  }
}
