import Carbon
import AppKit
import Combine
import Darwin
import SwiftUI

#if !MOMONGA_TESTS
@main
#endif
@MainActor
final class MomongaAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
  private static let windowAutosaveName = "MomongaWindow.v1"

  private var coordinator: DictationCoordinator!
  private let nav = NavigationModel()
  private var window: NSWindow?
  private var menuBarController: OptionalMenuBarController?
  private var cancellables: Set<AnyCancellable> = []
  private var previousFrontmostApp: NSRunningApplication?
  private var pendingAccessoryWork: DispatchWorkItem?
  private var transition = AccessoryTransition()
  private var windowCloseObserver: NSObjectProtocol?
  private var quitCheck: Task<Void, Never>?
  /// Launch tasks that must finish before a background launch may quit.
  private var startupWork = 0
  private var pendingTransaction: UUID?
  private var launchedAtLogin = false
  private var uninstalling = false
  private static let loginQueue = DispatchQueue(label: "app.momonga.studio.login-item")

  private static var instanceLock: IMKEndpoint.InstanceLock = .unavailable

  static func main() {
    // Ignore SIGPIPE so closed loopback sockets or exited worker pipes return EPIPE cleanly.
    signal(SIGPIPE, SIG_IGN)
    let args = CommandLine.arguments

    // Single instance: serialize startup with an atomic non-blocking POSIX flock
    // so concurrent launches never mutually exit or register duplicate hotkeys.
    let me = ProcessInfo.processInfo.processIdentifier
    let bundleID = Bundle.main.bundleIdentifier ?? "app.momonga.studio"

    func handOffAndExit(to other: NSRunningApplication?) -> Never {
      LaunchHandoff.forward(args) {
        if let other, !other.isTerminated {
          NSApplication.shared.yieldActivation(to: other)
          other.activate()
        }
      }
      exit(0)
    }

    let lockDirName = (bundleID.isEmpty || bundleID.contains("/")) ? "app.momonga.studio" : bundleID
    let cache = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Caches", isDirectory: true)
      .appendingPathComponent(lockDirName, isDirectory: true)
    instanceLock = IMKEndpoint.studio.acquireInstanceLock(in: cache)
    switch instanceLock {
    case .acquired: break
    case .alreadyLocked:
      let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .first(where: { $0.processIdentifier != me && !$0.isTerminated })
      handOffAndExit(to: other)
    case .unavailable:
      if let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .first(where: { $0.processIdentifier != me && !$0.isTerminated }) {
        handOffAndExit(to: other)
      }
    }

    let app = NSApplication.shared
    let delegate = MomongaAppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    launchedAtLogin = Self.isLoginItemLaunch()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let args = CommandLine.arguments
    startupWork += 1
    launchedAtLogin = launchedAtLogin || Self.isLoginItemLaunch()

    LocalASRAudio.cleanAbandonedFiles()
    LoginItem().removeLegacyAgent()

    coordinator = DictationCoordinator()
    ProductDiagnostics.shared.record(.appStarted)
    WanxiangUpdateManager.shared.onUpdateStage = { stage in
      let diagnostics = ProductDiagnostics.shared
      switch stage {
      case .started: diagnostics.record(.updateStart)
      case .completed: diagnostics.record(.updateDone)
      case .schemeChanged: diagnostics.record(.schemeChanged)
      case .failed: diagnostics.capture(.updateFailed)
      }
    }
    WanxiangUpdateManager.shared.inputMethodReady = { await IMKBridgeClient.canInterrupt() }
    let updater = WanxiangUpdateManager.shared
    updater.changesBlocked = { [weak coordinator] in
      coordinator?.isBusyForRestart == true || coordinator?.isRimeDraftDirty == true
    }
    updater.didApplySetup = { [weak coordinator] in coordinator?.refreshSystemStatus() }
    // The system confirmation may arrive after the setup window is gone.
    DistributedNotificationCenter.default()
      .publisher(for: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String))
      .map { _ in () }
      .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).map { _ in () })
      .receive(on: DispatchQueue.main)
      .sink { _ in
        InputMethodSetup.shared.reconcile()
        updater.resumeSetup()
        if InputMethodInstaller.lastRepair == .busy { Self.repairInputMethod() }
        AppLifecycle.shared.refreshSwitchShortcut()
        // The login item may have been changed in System Settings meanwhile.
        Self.loginQueue.async {
          let status = LoginItem.System.live.status()
          Task { @MainActor in AppLifecycle.shared.loginItemChanged(status) }
        }
      }
      .store(in: &cancellables)
    updater.resumeSetup()
    // The update swapper installs both bundles itself and may still roll back.
    let transaction = TrustedUpdate.transactionID(args)
    if transaction == nil { Self.repairInputMethod() }
    reviewUpdates(launchedBy: transaction)
    WanxiangUpdateManager.shared.restartBlocked = { [weak coordinator] in
      coordinator?.isBusyForRestart == true
        || NSApp.modalWindow != nil
        || QwenLocalModelManager.shared.activeInstallModelID != nil
        || AppleSpeechModelManager.shared.activeInstallLocaleID != nil
    }
    coordinator.onRequestOpen = { [weak self] link in
      self?.openMainWindow(link: link)
    }
    let lifecycle = AppLifecycle.shared
    lifecycle.uninstaller = Uninstaller()
    lifecycle.prepareUninstall = { [weak self] in self?.prepareUninstall() }
    lifecycle.finishUninstall = { [weak self] report in self?.finishUninstall(report) }

    setupMainMenu()
    L10n.shared.$revision
      .dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        self?.setupMainMenu()
        self?.window?.title = L("小飞鼠", "Momonga")
        AppLifecycle.shared.refreshSwitchShortcut()
      }
      .store(in: &cancellables)

    menuBarController = OptionalMenuBarController(coordinator: coordinator) { [weak self] page in
      self?.openMainWindow(page: page)
    }
    coordinator.$settings
      .map(\.dictationEnabled)
      .removeDuplicates()
      .sink { [weak self] enabled in
        self?.dictationChanged(enabled)
      }
      .store(in: &cancellables)

    DistributedNotificationCenter.default().addObserver(
      self,
      selector: #selector(handleOpenWindowNotification(_:)),
      name: LaunchHandoff.openWindowNotification,
      object: nil,
      suspensionBehavior: .deliverImmediately
    )
    DistributedNotificationCenter.default().addObserver(
      self,
      selector: #selector(handleControlNotification(_:)),
      name: LaunchHandoff.controlNotification,
      object: nil,
      suspensionBehavior: .deliverImmediately
    )
    windowCloseObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      MainActor.assumeIsolated {
        guard let self,
              let closingWindow = note.object as? NSWindow,
              closingWindow !== self.window,
              !closingWindow.isSheet,
              closingWindow.level == .normal,
              NSApp.activationPolicy() == .regular else { return }
        self.scheduleAccessoryTransitionIfNoVisibleWindows()
      }
    }

    // Run throttled (24h) silent update check shortly after startup and periodically thereafter,
    // deferring while onboarding is open and gating silent dictionary deploys on user idle.
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(4))
      guard let self, !self.nav.showOnboarding else { return }
      WanxiangUpdateManager.shared.startAutoCheckSchedule { [weak self] in
        self?.coordinator.settings ?? AppSettings()
      }
    }
    nav.$showOnboarding
      .dropFirst()
      .removeDuplicates()
      .filter { !$0 }
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        guard let self else { return }
        WanxiangUpdateManager.shared.startAutoCheckSchedule { [weak self] in
          self?.coordinator.settings ?? AppSettings()
        }
      }
      .store(in: &cancellables)

    if transaction != nil {
      // Continue where the update was started. The result appears once it commits.
      openMainWindow(page: .general)
    } else if !TrustedUpdate.launchesInBackground(args) && !launchedAtLogin {
      var link = StudioLink.page(Self.firstPage)
      if let i = args.firstIndex(of: "--tab"), i + 1 < args.count, let requested = StudioLink(args[i + 1]) {
        link = requested
      }
      openMainWindow(link: link)

      if !coordinator.settings.hasCompletedOnboarding { nav.openGuide(resuming: coordinator.settings) }
    }
    if let index = args.firstIndex(of: "--menu-toggle"), index + 1 < args.count {
      claimMenuToggle(args[index + 1])
    }
    TrustedUpdate.acknowledgeLaunch()
    startupWork -= 1
    // A background launch with dictation off has nothing left to do once its work is done.
    quitWhenIdle()
  }

  /// Dictation is the only reason to keep running in the background. It brings the menu bar
  /// icon and the login item with it. Turning it off with no window open quits the app.
  private func dictationChanged(_ enabled: Bool) {
    menuBarController?.setVisible(Residency.showsMenuBarIcon(dictation: enabled))
    AppLifecycle.shared.dictationChanged(enabled)
    Self.loginQueue.async {
      let status = LoginItem().follow(dictation: enabled)
      Task { @MainActor in AppLifecycle.shared.loginItemChanged(status) }
    }
    if !enabled { quitWhenIdle() }
  }

  private var residency: Residency {
    Residency(dictation: coordinator?.settings.dictationEnabled == true,
              windowOpen: hasOpenWindow, unfinishedWork: hasUnfinishedWork)
  }

  private var hasOpenWindow: Bool {
    NSApp.modalWindow != nil || window?.isVisible == true || window?.isMiniaturized == true
      || NSApp.windows.contains { $0 !== window && $0.isVisible && !$0.isMiniaturized && !$0.isSheet && $0.level == .normal }
  }

  /// Work that quitting would lose or leave half done.
  private var hasUnfinishedWork: Bool {
    let updater = WanxiangUpdateManager.shared
    let downloading = updater.packageStates.values.contains { if case .fetching = $0 { true } else { false } }
    return uninstalling || startupWork > 0 || pendingTransaction != nil || InputMethodInstaller.repairing != nil
      || updater.isBusy || updater.waitingForIdle || downloading
      || QwenLocalModelManager.shared.activeInstallModelID != nil
      || AppleSpeechModelManager.shared.activeInstallLocaleID != nil
      || coordinator?.isBusyForRestart == true
  }

  /// With dictation off, quit once no window is open and nothing is left to finish.
  private func quitWhenIdle() {
    guard quitCheck == nil else { return }
    quitCheck = Task { @MainActor [weak self] in
      while let self, !Task.isCancelled {
        switch self.residency.next {
        case .stay:
          self.quitCheck = nil
          return
        case .wait:
          try? await Task.sleep(for: .seconds(1))
        case .quit:
          self.quitCheck = nil
          NSApp.terminate(nil)
          return
        }
      }
    }
  }

  /// Stop everything that could write files while they are being removed.
  private func prepareUninstall() -> String? {
    if WanxiangUpdateManager.shared.isBusy {
      return L("正在更新，更新完成后再卸载。", "An update is in progress. Uninstall once it finishes.")
    }
    uninstalling = true
    quitCheck?.cancel()
    quitCheck = nil
    coordinator.prepareForTermination()
    QwenLocalModelManager.shared.cancelInstall()
    QwenMLXWorkerManager.shared.unloadSynchronously()
    menuBarController?.setVisible(false)
    return nil
  }

  private func finishUninstall(_ report: Uninstaller.Report) {
    if !report.failures.isEmpty {
      let alert = NSAlert()
      alert.messageText = L("小飞鼠已卸载，还有几项没能删除", "Momonga is uninstalled, but a few items are left")
      alert.informativeText = report.failures.joined(separator: "\n")
      alert.addButton(withTitle: L("退出", "Quit"))
      alert.runModal()
    }
    NSApp.terminate(nil)
  }

  /// macOS marks the launch event of an app it opens as a login item.
  private static func isLoginItemLaunch() -> Bool {
    let event = NSAppleEventManager.shared().currentAppleEvent
    return event?.eventID == kAEOpenApplication
      && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
  }

  /// Clear what earlier updates left behind and show how the last one went, once.
  /// After the swapper launched this version, wait until it commits before saying so.
  private func reviewUpdates(launchedBy transaction: UUID?) {
    startupWork += 1
    pendingTransaction = transaction
    Task { @MainActor [weak self] in
      let restored = await Task.detached(priority: .utility) { AppUpdate.sweep(except: transaction) }.value
      if let restored { self?.showUpdateOutcome(restored) }
      self?.startupWork -= 1
      guard let transaction else { return }
      // Quitting before the swapper commits would roll the update back.
      if let updated = await AppUpdate.awaitTransaction(transaction) { self?.showUpdateOutcome(updated) }
      Self.repairInputMethod()
      self?.pendingTransaction = nil
    }
  }

  private func showUpdateOutcome(_ outcome: AppUpdate.Outcome) {
    AppLifecycle.shared.show(outcome)
    openMainWindow(page: .general)
  }

  /// Replace an installed input method that does not match this app, for example after
  /// the new app was dragged over an older one. A running copy is quit at a quiet moment.
  private static func repairInputMethod() {
    InputMethodInstaller.repairInBackground { await WanxiangUpdateManager.shared.mayRestartNow() }
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    openMainWindow(page: nil)
    return true
  }

  func applicationWillTerminate(_ notification: Notification) {
    if let observer = windowCloseObserver {
      NotificationCenter.default.removeObserver(observer)
      windowCloseObserver = nil
    }
    DistributedNotificationCenter.default().removeObserver(self)
    coordinator?.prepareForTermination()
    QwenLocalModelManager.shared.cancelInstall()
    QwenMLXWorkerManager.shared.unloadSynchronously()
    Self.instanceLock.release()
    Self.instanceLock = .unavailable
  }

  func applicationDidResignActive(_ notification: Notification) {
    previousFrontmostApp = nil
    if transition.waiting {
      completeDeferredAccessoryTransition()
    }
  }

  @objc private func handleOpenWindowNotification(_ note: Notification) {
    let link = (note.userInfo?["page"] as? String).flatMap(StudioLink.init)
    DispatchQueue.main.async { [weak self] in
      self?.openMainWindow(link: link)
    }
  }

  @objc private func handleControlNotification(_ note: Notification) {
    if let id = note.object as? String { claimMenuToggle(id) }
  }

  private func claimMenuToggle(_ raw: String) {
    guard let id = UUID(uuidString: raw) else { return }
    startupWork += 1
    Task { @MainActor [weak self] in
      defer {
        self?.startupWork -= 1
        self?.quitWhenIdle()
      }
      guard let self, let coordinator = self.coordinator, !coordinator.applyingConfiguration,
            await IMKBridgeClient.claimMenuToggle(id), !coordinator.applyingConfiguration else { return }
      if !coordinator.settings.dictationEnabled && AudioRecorder.authorizationStatus() != .authorized {
        self.openMainWindow(page: .dictation)
        return
      }
      coordinator.updateSettings { $0.dictationEnabled.toggle() }
    }
  }

  // MARK: - Window

  func openMainWindow(page: StudioPage?) {
    openMainWindow(link: page.map(StudioLink.page))
  }

  func openMainWindow(link: StudioLink?) {
    guard coordinator != nil else { return }
    ProductDiagnostics.shared.record(.settingsOpen)
    quitCheck?.cancel()
    quitCheck = nil
    if let link { nav.open(link) } else if window == nil { nav.selection = Self.firstPage }
    transition = AccessoryTransition()
    pendingAccessoryWork?.cancel()
    pendingAccessoryWork = nil
    if !NSApp.isActive,
       let front = NSWorkspace.shared.frontmostApplication,
       front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
      previousFrontmostApp = front
    }
    NSApp.setActivationPolicy(.regular)
    if NSApp.isHidden {
      NSApp.unhideWithoutActivation()
    }
    coordinator.refreshSystemStatus()

    let isNew = window == nil
    let win = window ?? makeWindow()
    window = win
    win.orderFrontRegardless()
    win.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    if isNew {
      DispatchQueue.main.async { win.makeFirstResponder(nil) }
    }
  }

  /// The window opens on the input page, which leads with the input method's status.
  private static let firstPage = StudioPage.input
  private static let defaultWindowSize = NSSize(width: 980, height: 680)
  private static let minWindowSize = NSSize(width: 780, height: 540)

  private func makeWindow() -> NSWindow {
    let initialSize = Self.defaultWindowSize

    let win = NSWindow(
      contentRect: NSRect(origin: .zero, size: initialSize),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered,
      defer: false
    )
    win.title = L("小飞鼠", "Momonga")
    win.titleVisibility = .hidden
    win.titlebarAppearsTransparent = true
    win.toolbarStyle = .unified
    win.isReleasedWhenClosed = false
    win.delegate = self
    win.collectionBehavior.insert(.fullScreenPrimary)

    let host = StudioHostingController(rootView: StudioRootView(coordinator: coordinator, nav: nav))
    host.sizingOptions = []
    host.sceneBridgingOptions = [.toolbars]
    win.contentViewController = host

    // Set minSize / contentMinSize after attaching contentViewController so AppKit preserves them.
    win.contentMinSize = Self.minWindowSize
    win.minSize = Self.minWindowSize
    win.setContentSize(initialSize)

    if win.setFrameUsingName(Self.windowAutosaveName) {
      var frame = win.frame
      let clampedW = max(frame.width, Self.minWindowSize.width)
      let clampedH = max(frame.height, Self.minWindowSize.height)
      if clampedW != frame.width || clampedH != frame.height {
        frame.origin.y -= (clampedH - frame.height)
        frame.size = NSSize(width: clampedW, height: clampedH)
        win.setFrame(frame, display: false)
      }
    } else {
      win.center()
    }
    win.setFrameAutosaveName(Self.windowAutosaveName)
    return win
  }

  func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
    NSSize(
      width: max(frameSize.width, Self.minWindowSize.width),
      height: max(frameSize.height, Self.minWindowSize.height)
    )
  }

  private var windowsAllowAccessory: Bool {
    AccessoryTransition.canClose(regular: NSApp.activationPolicy() == .regular, modal: NSApp.modalWindow != nil,
                                 mainVisible: window?.isVisible == true, minimized: window?.isMiniaturized == true,
                                 otherVisible: NSApp.windows.contains {
      $0 !== window && $0.isVisible && !$0.isMiniaturized && !$0.isSheet && $0.level == .normal
    })
  }

  private func completeDeferredAccessoryTransition() {
    pendingAccessoryWork?.cancel()
    pendingAccessoryWork = nil
    let ready = windowsAllowAccessory
    if transition.finish(ready: ready) { NSApp.setActivationPolicy(.accessory) }
  }

  private func scheduleAccessoryTransitionIfNoVisibleWindows() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let ready = self.windowsAllowAccessory
      if ready {
        switch self.residency.next {
        case .quit:
          NSApp.terminate(nil)
          return
        case .wait: self.quitWhenIdle()
        case .stay: break
        }
      }
      let target = self.previousFrontmostApp
      let action = self.transition.close(ready: ready, active: NSApp.isActive, canReturn: target?.isTerminated == false)
      switch action {
      case .ignore: return
      case .accessory:
        self.previousFrontmostApp = nil
        NSApp.setActivationPolicy(.accessory)
      case .returnFocus, .hide:
        self.previousFrontmostApp = nil
        let fallback = DispatchWorkItem { [weak self] in
          MainActor.assumeIsolated { self?.completeDeferredAccessoryTransition() }
        }
        self.pendingAccessoryWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: fallback)
        if action == .returnFocus, let target, !target.isTerminated {
          NSApp.yieldActivation(to: target)
          target.activate()
        } else {
          NSApp.hide(nil)
        }
      }
    }
  }

  func windowWillClose(_ notification: Notification) {
    guard (notification.object as? NSWindow) === window else { return }
    nav.logoCinema.finish()
    AppLifecycle.shared.dismissUpdateOutcome()
    scheduleAccessoryTransitionIfNoVisibleWindows()
  }

  // MARK: - Menu

  private func setupMainMenu() {
    let main = NSMenu()
    let appName = L("小飞鼠", "Momonga")

    let appItem = NSMenuItem()
    let appMenu = NSMenu(title: appName)
    appMenu.addItem(withTitle: L("关于小飞鼠", "About Momonga"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    appMenu.addItem(.separator())
    let settingsItem = NSMenuItem(title: L("设置…", "Settings…"), action: #selector(openSettingsFromMenu), keyEquivalent: ",")
    settingsItem.target = self
    appMenu.addItem(settingsItem)
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: L("隐藏小飞鼠", "Hide Momonga"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    let hideOthers = NSMenuItem(title: L("隐藏其他", "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
    hideOthers.keyEquivalentModifierMask = [.command, .option]
    appMenu.addItem(hideOthers)
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: L("退出小飞鼠", "Quit Momonga"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    main.addItem(appItem)

    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: L("编辑", "Edit"))
    editMenu.addItem(withTitle: L("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
    editMenu.addItem(withTitle: L("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
    editMenu.addItem(.separator())
    editMenu.addItem(withTitle: L("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: L("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: L("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: L("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editItem.submenu = editMenu
    main.addItem(editItem)

    let goItem = NSMenuItem()
    let goMenu = NSMenu(title: L("前往", "Go"))
    for (index, page) in StudioPage.allCases.enumerated() {
      let item = NSMenuItem(title: page.label, action: #selector(goToPage(_:)), keyEquivalent: "\(index + 1)")
      item.tag = index
      item.target = self
      goMenu.addItem(item)
    }
    goItem.submenu = goMenu
    main.addItem(goItem)

    let windowItem = NSMenuItem()
    let windowMenu = NSMenu(title: L("窗口", "Window"))
    windowMenu.addItem(withTitle: L("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    windowMenu.addItem(withTitle: L("关闭窗口", "Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    windowItem.submenu = windowMenu
    main.addItem(windowItem)
    NSApp.windowsMenu = windowMenu

    NSApp.mainMenu = main
  }

  @objc private func openSettingsFromMenu() {
    openMainWindow(page: .general)
  }

  @objc private func goToPage(_ sender: NSMenuItem) {
    let pages = StudioPage.allCases
    guard pages.indices.contains(sender.tag) else { return }
    openMainWindow(page: pages[sender.tag])
  }
}

// MARK: - Menu Bar Controller (shown while dictation is on)

@MainActor
private final class OptionalMenuBarController: NSObject, NSMenuDelegate {
  private let coordinator: DictationCoordinator
  private let onOpenWindow: (StudioPage?) -> Void
  private var statusItem: NSStatusItem?

  init(coordinator: DictationCoordinator, onOpenWindow: @escaping (StudioPage?) -> Void) {
    self.coordinator = coordinator
    self.onOpenWindow = onOpenWindow
    super.init()
  }

  func setVisible(_ visible: Bool) {
    if visible {
      guard statusItem == nil else { return }
      let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
      if let button = item.button {
        let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: L("小飞鼠听写", "Momonga Dictation"))
        img?.isTemplate = true
        button.image = img
      }
      let menu = NSMenu()
      menu.delegate = self
      item.menu = menu
      statusItem = item
    } else {
      if let item = statusItem {
        NSStatusBar.system.removeStatusItem(item)
        statusItem = nil
      }
    }
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.autoenablesItems = false
    menu.removeAllItems()

    let isBusy = coordinator.applyingConfiguration

    // 1. Copy latest dictation
    if let last = coordinator.history.first {
      let singleLine = last.finalText
        .components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
      let preview = String(singleLine.prefix(18)) + (singleLine.count > 18 ? "…" : "")
      let copyItem = NSMenuItem(title: L("拷贝上一条：\(preview)", "Copy Last: \(preview)"), action: #selector(copyLatest), keyEquivalent: "")
      copyItem.target = self
      menu.addItem(copyItem)
    } else {
      let empty = NSMenuItem(title: L("暂无听写记录", "No Dictation History"), action: nil, keyEquivalent: "")
      empty.isEnabled = false
      menu.addItem(empty)
    }
    menu.addItem(.separator())

    // 2. Toggle dictation
    let shortcuts = coordinator.settings.hotKeys.filter { !coordinator.hotKeyConflicts.contains($0) }
    let names = shortcuts.prefix(2).map(\.displayString).joined(separator: " / ") + (shortcuts.count > 2 ? "…" : "")
    let toggleTitle = names.isEmpty ? L("听写", "Dictation") : L("听写（\(names)）", "Dictation (\(names))")
    let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleDictation), keyEquivalent: "")
    toggleItem.target = self
    toggleItem.isEnabled = !isBusy
    toggleItem.state = coordinator.settings.dictationEnabled ? .on : .off
    menu.addItem(toggleItem)

    // 3. Polish mode submenu
    let polishParent = NSMenuItem(title: L("AI 整理：\(coordinator.settings.polishMode.shortTitle)", "AI Polish: \(coordinator.settings.polishMode.shortTitle)"), action: nil, keyEquivalent: "")
    let polishMenu = NSMenu()
    for mode in PolishMode.allCases {
      let choice = PolishChoice(mode: mode, settings: coordinator.settings)
      let item = NSMenuItem(title: choice.title, action: #selector(selectPolishMode(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = choice
      item.state = coordinator.settings.polishMode == mode ? .on : .off
      polishMenu.addItem(item)
    }
    polishParent.isEnabled = coordinator.settings.dictationEnabled && !isBusy
    polishParent.submenu = polishMenu
    menu.addItem(polishParent)

    // 4. Microphone submenu
    let micParent = NSMenuItem(title: L("麦克风", "Microphone"), action: nil, keyEquivalent: "")
    let micMenu = NSMenu()
    let preferBuiltIn = NSMenuItem(title: L("优先内建麦克风", "Prefer Built-in Mic"), action: #selector(selectMicBuiltIn), keyEquivalent: "")
    preferBuiltIn.target = self
    preferBuiltIn.state = coordinator.settings.audioInputPreference == .preferBuiltIn ? .on : .off
    micMenu.addItem(preferBuiltIn)

    let sysDefault = NSMenuItem(title: L("系统默认", "System Default"), action: #selector(selectMicSystem), keyEquivalent: "")
    sysDefault.target = self
    sysDefault.state = coordinator.settings.audioInputPreference == .systemDefault ? .on : .off
    micMenu.addItem(sysDefault)

    let micAuthorized = AudioRecorder.authorizationStatus() == .authorized
    let devices = (coordinator.settings.dictationEnabled && micAuthorized) ? AudioRecorder.availableInputDevices() : []
    let selectedDisconnected = micAuthorized
      && coordinator.settings.audioInputPreference == .specific
      && !devices.contains(where: { $0.id == coordinator.settings.preferredMicUID })
    if !devices.isEmpty || selectedDisconnected {
      micMenu.addItem(.separator())
      for dev in devices {
        let item = NSMenuItem(title: dev.name, action: #selector(selectSpecificMic(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = dev.id
        item.state = (coordinator.settings.audioInputPreference == .specific && coordinator.settings.preferredMicUID == dev.id) ? .on : .off
        micMenu.addItem(item)
      }
      if selectedDisconnected {
        let missing = NSMenuItem(title: L("所选设备未连接", "Disconnected Device"), action: nil, keyEquivalent: "")
        missing.isEnabled = false
        missing.state = .on
        micMenu.addItem(missing)
      }
    }
    micParent.isEnabled = coordinator.settings.dictationEnabled && !isBusy
    micParent.submenu = micMenu
    menu.addItem(micParent)

    menu.addItem(.separator())

    // 5. Open window / Quit
    let openItem = NSMenuItem(title: L("打开小飞鼠", "Open Momonga"), action: #selector(openApp), keyEquivalent: "")
    openItem.target = self
    menu.addItem(openItem)

    let quitItem = NSMenuItem(title: L("退出小飞鼠", "Quit Momonga"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    menu.addItem(quitItem)
  }

  @objc private func copyLatest() {
    if let text = coordinator.history.first?.finalText {
      coordinator.copyText(text)
    }
  }

  @objc private func toggleDictation() {
    guard !coordinator.applyingConfiguration else { return }
    if !coordinator.settings.dictationEnabled && AudioRecorder.authorizationStatus() != .authorized {
      onOpenWindow(.dictation)
      return
    }
    coordinator.updateSettings { $0.dictationEnabled.toggle() }
  }

  @objc private func selectPolishMode(_ sender: NSMenuItem) {
    guard !coordinator.applyingConfiguration, coordinator.settings.dictationEnabled else { return }
    guard let choice = sender.representedObject as? PolishChoice,
          choice == PolishChoice(mode: choice.mode, settings: coordinator.settings) else { return }
    coordinator.updateSettings { $0.switchPolishMode(to: choice.mode) }
  }

  @objc private func selectMicBuiltIn() {
    guard !coordinator.applyingConfiguration, coordinator.settings.dictationEnabled else { return }
    coordinator.updateSettings {
      $0.audioInputPreference = .preferBuiltIn
      $0.preferredMicUID = ""
    }
  }

  @objc private func selectMicSystem() {
    guard !coordinator.applyingConfiguration, coordinator.settings.dictationEnabled else { return }
    coordinator.updateSettings {
      $0.audioInputPreference = .systemDefault
      $0.preferredMicUID = ""
    }
  }

  @objc private func selectSpecificMic(_ sender: NSMenuItem) {
    guard !coordinator.applyingConfiguration, coordinator.settings.dictationEnabled else { return }
    guard let uid = sender.representedObject as? String else { return }
    coordinator.updateSettings {
      $0.audioInputPreference = .specific
      $0.preferredMicUID = uid
    }
  }

  @objc private func openApp() {
    onOpenWindow(nil)
  }
}

// AppKit can queue both the main and an auxiliary window's close callbacks in
// the same run loop. Yield focus only once, even if both see an empty desktop.
struct AccessoryTransition {
  enum Action { case ignore, accessory, returnFocus, hide }
  private(set) var waiting = false

  static func canClose(regular: Bool, modal: Bool, mainVisible: Bool, minimized: Bool, otherVisible: Bool) -> Bool {
    regular && !modal && !mainVisible && !minimized && !otherVisible
  }

  mutating func close(ready: Bool, active: Bool, canReturn: Bool) -> Action {
    guard ready && !waiting else { return .ignore }
    guard active else { return .accessory }
    waiting = true
    return canReturn ? .returnFocus : .hide
  }

  mutating func finish(ready: Bool) -> Bool {
    defer { waiting = false }
    return waiting && ready
  }
}
