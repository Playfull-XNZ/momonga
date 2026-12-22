import AppKit
import Carbon

/// macOS 27.0.1's TIS request includes a legacy Keyboard.prefPane document.
/// Settings handles the document as navigation and drops the accompanying
/// approval request. Launch Settings with the parameters alone instead. The
/// launch API is public; the Keyboard extension's parameter format isn't a
/// documented API. Keep this adapter isolated, scoped to macOS 27 and tested.
enum KeyboardApproval {
  static let extensionID = "com.apple.Keyboard-Settings.extension"
  static let pref: DescType = 0x70726566 // 'pref'
  static let ptru: DescType = 0x70747275 // 'ptru'

  static func usesSettings(on system: OperatingSystemVersion) -> Bool {
    system.majorVersion == 27
  }

  static func parameters(caller: String) throws -> NSAppleEventDescriptor {
    guard !caller.isEmpty else { throw CocoaError(.fileReadInvalidFileName) }
    let request: [String: Any] = [
      "inputSourceToBeEnabled": [
        "Bundle ID": InputMethodActivation.bundleID,
        "InputSourceKind": "Keyboard Input Method",
      ],
      "localizedSenderName": caller,
      "tabID": "inputSourcesTabIdentifier",
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: request, format: .xml, options: 0)
    guard let pane = NSAppleEventDescriptor(descriptorType: pref, data: Data(extensionID.utf8) + [0]),
          let details = NSAppleEventDescriptor(descriptorType: ptru, data: data)
    else { throw CocoaError(.propertyListWriteInvalid) }
    let parameters = NSAppleEventDescriptor.list()
    parameters.insert(pane, at: 1)
    parameters.insert(details, at: 2)
    return parameters
  }

  /// Pass the application and descriptors through with their lifetimes intact.
  /// In particular, itemURLs must stay nil, even if the legacy pane exists.
  static func withLaunchSpec<T>(settings: URL, caller: String,
                                _ launch: (inout LSLaunchURLSpec) -> T) throws -> T {
    let params = try parameters(caller: caller)
    let app = settings as CFURL
    return withExtendedLifetime((params, app)) {
      var spec = LSLaunchURLSpec(appURL: Unmanaged.passUnretained(app), itemURLs: nil,
                                 passThruParams: params.aeDesc, launchFlags: .defaults, asyncRefCon: nil)
      return launch(&spec)
    }
  }

  @MainActor static func request(_ parent: TISInputSource) -> OSStatus {
    guard usesSettings(on: ProcessInfo.processInfo.operatingSystemVersion) else {
      return TISEnableInputSource(parent)
    }
    guard let settings = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences"),
          settings.standardizedFileURL.path == "/System/Applications/System Settings.app",
          let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
    else { return OSStatus(paramErr) }
    // The sender is this signed application. Only the system presents the
    // prompt and records the user's choice. A successful launch is not consent.
    return (try? withLaunchSpec(settings: settings, caller: name) { LSOpenFromURLSpec(&$0, nil) }) ?? OSStatus(paramErr)
  }

  /// The list behind 键盘 › 输入法 › 编辑…, with − below it (macOS 27).
  @MainActor static func openInputSources() {
    guard let url = URL(string: "x-apple.systempreferences:\(extensionID)?InputSources") else { return }
    NSWorkspace.shared.open(url)
  }

  /// System Settings shows the prompt only when the request starts it. One that is already running
  /// just goes to the Keyboard page (macOS 27), so it has to quit first.
  @MainActor static func closeSettings() async {
    guard usesSettings(on: ProcessInfo.processInfo.operatingSystemVersion) else { return }
    await close(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences"))
  }

  /// An app may refuse to quit while it shows a sheet, such as the prompt of the last request.
  /// It is then ended: System Settings has nothing to save.
  @MainActor static func close(_ apps: [any QuittableApp], patience: Duration = .seconds(1)) async {
    func wait() async {
      let end = ContinuousClock.now + patience
      while apps.contains(where: { !$0.isTerminated }), ContinuousClock.now < end, !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(50))
      }
    }
    guard !apps.isEmpty else { return }
    for app in apps { _ = app.terminate() }
    await wait()
    guard !Task.isCancelled else { return }
    for app in apps where !app.isTerminated { _ = app.forceTerminate() }
    await wait()
    // Launch Services needs a moment to forget it. Asked too early, it wakes the one that is going.
    try? await Task.sleep(for: .milliseconds(200))
  }
}

protocol QuittableApp {
  var isTerminated: Bool { get }
  func terminate() -> Bool
  func forceTerminate() -> Bool
}
extension NSRunningApplication: QuittableApp {}

@MainActor enum InputMethodSession {
  private static var active = false

  /// The caller verifies that the installed bundle is signed by the same team
  /// as the application, before passing its final path here.
  ///
  /// `ask` is the answer of a new process, whose list of input sources is always current. It comes
  /// before anything is asked of the user, and again every `interval` seconds of the wait. If it
  /// is yes and this process still sees 小飞鼠 off after `settle`, waiting longer won't help.
  static func enable(at verifiedIME: URL, ask: () async -> Bool, interval: TimeInterval = 10,
                     settle: Duration = .seconds(1),
                     clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                     onRequest: @MainActor () -> Void = {}) async -> InputMethodActivation.Outcome {
    guard !active, !Task.isCancelled else { return .cancelled }
    active = true
    defer { active = false }
    if InputMethodActivation.isEnabled { return .enabled }
    let (events, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let center = DistributedNotificationCenter.default()
    let observer = center.addObserver(forName: .init(kTISNotifyEnabledKeyboardInputSourcesChanged as String),
                                      object: nil, queue: .main) { _ in sink.yield(()) }
    // A notification is a wake-up only. It can refer to an unrelated source
    // or arrive before the new value is visible in this process's catalog.
    let ticker = Task {
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        sink.yield(())
      }
    }
    defer {
      center.removeObserver(observer)
      ticker.cancel()
      sink.finish()
    }

    var attempt = InputMethodActivation.Attempt(at: verifiedIME, now: clock())
    var nextAsk: TimeInterval = 0
    var settingsClosed = false
    // Waiting for other processes doesn't count against the limits of the attempt.
    var elsewhere: TimeInterval = 0
    sink.yield(())
    for await _ in events {
      guard !Task.isCancelled else { return .cancelled }
      let start = clock()
      if start >= nextAsk, InputMethodActivation.isRegistered {
        if await ask() {
          try? await Task.sleep(for: settle)
          if !Task.isCancelled, !InputMethodActivation.isEnabled { return .outdated }
        }
        // The request to the user comes next.
        if !settingsClosed, !Task.isCancelled, !InputMethodActivation.isEnabled {
          settingsClosed = true
          await KeyboardApproval.closeSettings()
        }
        guard !Task.isCancelled else { return .cancelled }
        elsewhere += clock() - start
        nextAsk = clock() + interval
      }
      if let outcome = attempt.advance(now: clock() - elsewhere,
                                       onRequest: onRequest, requestParent: KeyboardApproval.request) {
        return outcome
      }
    }
    return .cancelled
  }
}
