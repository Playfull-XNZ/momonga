import AppKit

/// A single installation may outlive the guide and finish on the settings page.
@MainActor
final class InputMethodSetup: ObservableObject {
  static let shared = InputMethodSetup(select: {
    // Test builds drive this flow with fake states and must never touch the real catalog.
    #if !MOMONGA_TESTS
    InputMethodActivation.selectAfterEnabling()
    #endif
  })
  typealias State = RimeConfigManager.IMKInstallState
  typealias Prepare = @Sendable () throws -> URL
  typealias Enable = @MainActor (URL, @MainActor () -> Void) async -> InputMethodActivation.Outcome

  enum Phase: Equatable {
    enum Failure { case storage, package, installed }
    case idle, deferred, preparing, registering, awaiting, delayed, reopening, pending, notRegistered, rejected, failed(Failure), ready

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
    var canRetry: Bool { waitingForApproval || needsVerification || self == .delayed }

    var message: String? {
      switch self {
      case .idle: nil
      case .deferred: L("小飞鼠尚未启用。可继续设置。", "Momonga isn’t enabled yet. You can continue setup.")
      case .preparing: L("正在安装小飞鼠输入法…", "Installing Momonga Input Method…")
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
  private let select: @MainActor () -> Void

  /// `select` runs once each time the user's own request makes 小飞鼠 ready. Its result
  /// is ignored: a failed selection, or a system prompt about it, never blocks setup.
  init(select: @escaping @MainActor () -> Void = {}) {
    self.select = select
  }

  /// Ready after the user asked for it or approved it: select 小飞鼠 so they can type at once,
  /// also when macOS already had it on. Found ready by a mere refresh, it is left as it is.
  private func becomeReady(asked: Bool = false) {
    let requested = asked || busy || phase.waitingForApproval
    phase = .ready
    if requested { select() }
  }
  var busy: Bool {
    phase == .preparing || phase == .registering || phase == .awaiting || phase == .delayed || phase == .reopening
  }

  // A restored guide may start past Welcome without a live installation.
  func resumeGuide(state: () -> State = { RimeConfigManager.shared.imkInstallState() }) {
    guard phase == .idle, state() != .ready else { return }
    phase = .deferred
  }

  func refresh(state: () -> State = { RimeConfigManager.shared.imkInstallState() }) {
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
    if !phase.needsVerification, state() == .ready {
      becomeReady(asked: true)
      resume()
      return nil
    }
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
        // Before macOS can start the input method, so it never starts with the small built-in one.
        await dictionary(ime)
        try Task.checkCancellation()
        phase = .registering
        var reminder: Task<Void, Never>?
        defer { reminder?.cancel() }
        let outcome = await enable(ime) {
          phase = .awaiting
          reminder = Task {
            do { try await Task.sleep(for: hintDelay) } catch { return }
            if !Task.isCancelled && phase == .awaiting { phase = .delayed }
          }
        }
        try Task.checkCancellation()
        if state() == .ready {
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
