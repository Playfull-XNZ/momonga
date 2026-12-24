import AppKit

/// macOS 27 keeps an input method switched on after its files are deleted. Installed again, it is
/// on without anyone allowing it, and macOS leaves it out of the input menu: only a real change
/// from off to on puts it there, and only the user can switch it off, in System Settings.
@MainActor
struct InputMethodLeftover {
  /// Set from the start of a new installation until macOS is asked to enable it, so it also
  /// survives quitting. While it is set, "enabled" doesn't mean 小飞鼠 is in the input menu.
  var noted: () -> Bool
  var note: (Bool) -> Void
  var enabled: () async -> Bool
  var interval: Duration = .milliseconds(500)

  static let key = "inputMethodLeftFromEarlierCopy"
  static let system = InputMethodLeftover(
    noted: { UserDefaults.standard.bool(forKey: key) },
    note: { on in
      // Only macOS 27 keeps its own record. Elsewhere the menu follows what is enabled.
      guard on, KeyboardApproval.usesSettings(on: ProcessInfo.processInfo.operatingSystemVersion) else {
        return UserDefaults.standard.removeObject(forKey: key)
      }
      UserDefaults.standard.set(true, forKey: key)
    },
    // This process may see an old list, so a new one is asked as well.
    enabled: { if InputMethodActivation.isEnabled { return true }; return await InputMethodProbe.ask() })
  static let none = InputMethodLeftover(noted: { false }, note: { _ in }, enabled: { false })
}

/// A single installation may outlive the guide and finish on the settings page.
@MainActor
final class InputMethodSetup: ObservableObject {
  static let shared = InputMethodSetup(leftover: sharedLeftover, launch: sharedLaunch, select: {
    // Test builds drive this flow with fake states and must never touch the real catalog.
    #if !MOMONGA_TESTS
    selection.request()
    #endif
  })
  #if !MOMONGA_TESTS
  private static let selection = InputMethodSelection(companion: Bundle.main.bundleIdentifier ?? "", system: .live {
    let wasCurrent = InputMethodActivation.modeSelected
    let selected = InputMethodActivation.selectAfterEnabling()
    devLog("setup", "select: \(wasCurrent ? "already current" : selected ? "selected" : "not selected")")
  })
  #endif
  private static var sharedLaunch: Launch? {
    #if MOMONGA_TESTS
    nil
    #else
    .live
    #endif
  }
  private static var sharedLeftover: InputMethodLeftover {
    #if MOMONGA_TESTS
    .none
    #else
    .system
    #endif
  }
  typealias State = RimeConfigManager.IMKInstallState
  typealias Prepare = @Sendable () throws -> URL
  typealias Enable = @MainActor (URL, @MainActor () -> Void) async -> InputMethodActivation.Outcome

  enum Phase: Equatable {
    enum Failure { case storage, package, installed }
    case idle, deferred, preparing, leftover, registering, awaiting, delayed, reopening, pending, notRegistered, rejected, failed(Failure), ready

    // Restoring a guide or receiving a system notification can only read back
    // an outstanding request. A preparation failure always needs verification.
    var waitingForApproval: Bool {
      switch self {
      case .deferred, .pending, .notRegistered, .rejected: true
      default: false
      }
    }
    var needsVerification: Bool {
      if case .failed = self { return true }
      return false
    }
    var canRetry: Bool { waitingForApproval || needsVerification || self == .delayed || self == .leftover }

    var message: String? {
      switch self {
      case .idle: nil
      case .deferred: L("小飞鼠尚未启用。可继续设置。", "Momonga isn’t enabled yet. You can continue setup.")
      case .preparing: L("正在安装小飞鼠输入法…", "Installing Momonga Input Method…")
      case .leftover: L("这台 Mac 还留着上次安装的记录。在系统设置的列表里选中小飞鼠，点左下角的“−”移除，它才会出现在输入法菜单里。",
                         "This Mac still has a record of an earlier copy. Select Momonga in the System Settings list and click − at the bottom left, so it can appear in the input menu.")
      case .registering: L("正在向 macOS 注册输入法…", "Registering Momonga with macOS…")
      case .awaiting: L("请在输入法提示中点“允许”或“添加”。可继续设置。", "Choose Allow or Add in the input method prompt. You can continue setup.")
      // The prompt may still be on screen, so this repeats what to do in it.
      case .delayed: L("请在系统提示中点“允许”或“添加”。没看到提示，就点“重试”。", "Choose Allow or Add in the system prompt. No prompt? Click Retry.")
      case .reopening: L("正在重新打开小飞鼠…", "Reopening Momonga…")
      case .pending: L("可重试，或稍后在“设置 › 输入”中启用。", "Retry now, or enable it later in Settings › Input.")
      case .notRegistered: L("macOS 尚未识别小飞鼠。请重试，仍未识别时可注销后重新登录。", "macOS hasn’t registered Momonga. Retry, or log out and back in if needed.")
      case .rejected: L("macOS 未接受启用请求，请重试。", "macOS didn’t accept the request. Try again.")
      case .failed(.installed): L("无法验证已安装的输入法，已保留原件。请联系开发者核对签名。",
                                  "The installed input method couldn’t be verified. Contact support to check its signature.")
      case .failed(.package): L("无法验证输入法组件。请重新下载官方安装包后重试。",
                                "Couldn’t verify the input method. Download a fresh copy of Momonga and retry.")
      case .failed(.storage): L("无法安装输入法。请检查磁盘空间和写入权限后重试。", "Installation failed. Check storage and folder permissions, then retry.")
      case .ready: L("小飞鼠输入法已启用。", "Momonga Input Method is enabled.")
      }
    }
  }

  @Published private(set) var phase: Phase = .idle
  private var attempt: Task<Void, Never>?
  private var followup: Task<Void, Never>?
  private let leftover: InputMethodLeftover
  private let launch: Launch?
  private let select: @MainActor () -> Void

  /// Starts the installed input method in the background before it is selected. Selected
  /// while someone types elsewhere, macOS may otherwise fail to start it and keys come out
  /// as plain letters until another app is brought forward.
  struct Launch {
    var running: @MainActor () -> Bool
    /// Starts it without activating it and waits a bounded time. True once it runs.
    var start: @MainActor () async -> Bool
  }

  /// `select` runs once each time the user's own request makes 小飞鼠 ready. Its result
  /// is ignored: a failed selection, one that waits for the guide to be in front again
  /// (`InputMethodSelection`), or a system prompt about it never blocks setup.
  /// With `launch`, 小飞鼠 is started first; if it doesn't come up in time it is selected anyway.
  init(leftover: InputMethodLeftover? = nil, launch: Launch? = nil, select: @escaping @MainActor () -> Void = {}) {
    self.leftover = leftover ?? .none
    self.launch = launch
    self.select = select
  }

  /// Ready after the user asked for it or approved it: select 小飞鼠 so they can type at once,
  /// also when macOS already had it on. Found ready by a mere refresh, it is left as it is.
  private func becomeReady(asked: Bool = false) {
    let requested = asked || busy || phase.waitingForApproval
    // 小飞鼠 is started and selected only once its dictionary is built.
    let building = firstDictionary?.task
    let starting = requested && launch.map { !$0.running() } == true
    guard building != nil || starting else {
      phase = .ready
      if requested { select() }
      return
    }
    phase = .preparing
    let wait = UUID()
    readyAfterDictionary = wait
    Task {
      await building?.value
      guard readyAfterDictionary == wait, phase == .preparing else { return }
      if requested, let launch { await startInBackground(launch) }
      guard readyAfterDictionary == wait, phase == .preparing else { return }
      readyAfterDictionary = nil
      phase = .ready
      if requested { select() }
    }
  }

  private func startInBackground(_ launch: Launch) async {
    guard !launch.running() else { return devLog("setup", "start: already running") }
    let clock = ContinuousClock(), begun = clock.now
    let started = await launch.start()
    let ms = Int((clock.now - begun) / .milliseconds(1))
    devLog("setup", started ? "start: running after \(ms) ms" : "start: not running after \(ms) ms, selecting anyway")
  }

  /// The dictionary being built for the first time, while macOS asks the user. Nothing selects
  /// 小飞鼠 before it is done.
  private var firstDictionary: (id: UUID, task: Task<Void, Never>)?
  private var readyAfterDictionary: UUID?

  private func buildDictionary(_ build: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
    if let firstDictionary { return firstDictionary.task }
    let id = UUID()
    let task = Task { @MainActor in
      await build()
      devLog("setup", "dictionary step finished")
      if firstDictionary?.id == id { firstDictionary = nil }
    }
    firstDictionary = (id, task)
    return task
  }
  var busy: Bool {
    phase == .preparing || phase == .registering || phase == .awaiting || phase == .delayed || phase == .reopening
  }

  // A restored guide may start past Welcome without a live installation.
  func resumeGuide(state: () -> State = { RimeConfigManager.shared.imkInstallState() }) {
    guard phase == .idle, state() != .ready else { return }
    phase = .deferred
  }

  /// 小飞鼠 is on but the user doesn't see it in the input menu: switch it off and on once more.
  @discardableResult
  func startOver(_ start: @MainActor (InputMethodSetup) -> Task<Void, Never>? = { $0.start(retry: true) }) -> Task<Void, Never>? {
    guard phase == .idle || phase == .ready else { return nil }
    leftover.note(true)
    return start(self)
  }

  /// The user is about to remove 小飞鼠 in System Settings. After a relaunch nobody watches for it yet.
  func removeInSettings(open: @MainActor () -> Void = { KeyboardApproval.openInputSources() },
                        start: @MainActor (InputMethodSetup) -> Void = { $0.start(retry: true) }) {
    guard phase == .leftover else { return }
    if attempt == nil { start(self) }
    open()
  }

  func refresh(state: () -> State = { RimeConfigManager.shared.imkInstallState() }) {
    if phase == .idle || phase == .deferred, leftover.noted(), state() == .ready {
      phase = .leftover
      return
    }
    guard phase.waitingForApproval || phase == .ready else { return }
    if state() == .ready {
      if phase != .ready { becomeReady() }
    } else if phase == .ready {
      phase = .idle
    }
  }

  // An approval notification may precede the catalog change, even after the
  // original wait expired. Coalesce bursts and only re-read, never re-request.
  @discardableResult
  func reconcile(state: @escaping @MainActor () -> State = { RimeConfigManager.shared.imkInstallState() },
                 interval: Duration = .milliseconds(500),
                 resume: @escaping @MainActor () -> Void = { WanxiangUpdateManager.shared.resumeSetup() }) -> Task<Void, Never>? {
    refresh(state: state)
    guard phase.waitingForApproval else { return nil }
    if let followup { return followup }
    let task = Task {
      defer { followup = nil }
      for _ in 0..<7 {
        do { try await Task.sleep(for: interval) } catch { return }
        guard phase.waitingForApproval else { return }
        refresh(state: state)
        if phase == .ready { resume(); return }
      }
    }
    followup = task
    return task
  }

  @discardableResult
  func start(retry: Bool = false, state: @escaping @MainActor () -> State = { RimeConfigManager.shared.imkInstallState() },
             prepare: @escaping Prepare = { try InputMethodInstaller().prepare() },
             dictionary: @escaping @MainActor (URL) async -> Void = { await WanxiangUpdateManager.shared.installBundledScheme(ime: $0) },
             enable: @escaping Enable = {
               await InputMethodSession.enable(at: $0, ask: { await InputMethodProbe.ask() }, onRequest: $1)
             },
             reopen: @escaping @MainActor () async -> Void = { await AppLifecycle.shared.reopen() },
             hintDelay: Duration = .seconds(15),
             resume: @escaping @MainActor () -> Void = { WanxiangUpdateManager.shared.resumeSetup() }) -> Task<Void, Never>? {
    guard phase == .idle || phase == .ready || (retry && phase.canRetry) else { return nil }
    let previous = attempt
    attempt = nil
    previous?.cancel()
    if !phase.needsVerification, state() == .ready, !leftover.noted() {
      becomeReady(asked: true)
      resume()
      return nil
    }
    // Nothing installed yet: whatever macOS has on is from an earlier copy.
    if state() == .notInstalled { leftover.note(true) }
    devLog("setup", "enable clicked")
    phase = .preparing
    let task = Task {
      // An explicit retry must not overlap an observer from the previous attempt.
      await previous?.value
      guard !Task.isCancelled else { return }
      defer { if !Task.isCancelled { attempt = nil } }
      do {
        let ime = try await Task.detached(priority: .userInitiated) {
          do { return try prepare() }
          catch let error as POSIXError where [.EINTR, .EBUSY, .EAGAIN].contains(error.code) {
            // Retry only transient file work. No consent request has been made.
            try await Task.sleep(for: .seconds(1))
            return try prepare()
          }
        }.value
        try Task.checkCancellation()
        // Built while macOS asks, which takes the user a few seconds anyway. It survives a retry
        // or a closed guide, and 小飞鼠 is selected only once it is done.
        let built = buildDictionary { await dictionary(ime) }
        var reminder: Task<Void, Never>?
        defer { reminder?.cancel() }
        var outcome: InputMethodActivation.Outcome
        repeat {
          while leftover.noted(), await leftover.enabled() {
            try Task.checkCancellation()
            phase = .leftover
            try await Task.sleep(for: leftover.interval)
          }
          try Task.checkCancellation()
          phase = .registering
          outcome = await enable(ime) {
            // The user's answer to this is a real change, so the input menu follows it.
            leftover.note(false)
            devLog("setup", "request sent")
            phase = .awaiting
            reminder = Task {
              do { try await Task.sleep(for: hintDelay) } catch { return }
              if !Task.isCancelled && phase == .awaiting { phase = .delayed }
            }
          }
          devLog("setup", "answer: \(outcome)")
          try Task.checkCancellation()
          // Enabled without a request: the earlier copy's record only showed up now.
        } while leftover.noted() && (outcome == .enabled || outcome == .outdated)
        if state() == .ready {
          // Allowed: still "enabling" until the dictionary is there, then ready and selected.
          phase = .preparing
          await built.value
          try Task.checkCancellation()
          becomeReady()
          resume()
        } else {
          switch outcome {
          case .notRegistered: phase = .notRegistered
          case .rejected: phase = .rejected
          case .pending, .cancelled, .enabled: phase = .pending
          case .outdated:
            // The new launch finds 小飞鼠 ready and goes on from there.
            phase = .reopening
            // Reopening quits this process: the dictionary must not be cut off.
            await built.value
            await reopen()
            if !Task.isCancelled { phase = .pending }
          }
        }
      } catch {
        if !Task.isCancelled { phase = Self.failure(for: error) }
      }
    }
    attempt = task
    return task
  }

  private static func failure(for error: Error) -> Phase {
    switch error {
    case InputMethodInstaller.PreparationError.registration: return .notRegistered
    case InputMethodInstaller.PreparationError.unverifiedComponent: return .failed(.installed)
    case let error as CocoaError where [.executableLoad, .executableNotLoadable, .fileReadInvalidFileName].contains(error.code):
      return .failed(.package)
    default: return .failed((error as NSError).domain == ReleaseVerifier.errorDomain ? .package : .storage)
    }
  }
}
