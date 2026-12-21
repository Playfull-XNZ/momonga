import Foundation
import os

@MainActor
enum SetupProperties {
  static func run(home: URL) async throws {
    try await defaultsAndReset(home)
    try await failedSave(home)
    try await independentDownloads(home)
    try await automaticResume(home)
    try await waitsForNewInputMethod(home)
    try resumeGuide()
    try await componentChecks(home)
    await resetSequence()
    print("Setup: defer/resume, per-scheme defaults, save failures, busy/cancel, partial checks and icon reset passed")
    try await systemApproval(home)
    await restartNotice()
    for active: PinyinScheme? in [nil, .wanxiang, .ice] {
      for selection: PinyinScheme? in [nil, .wanxiang, .ice] {
        let plan = PinyinPlan(choice: selection)
        precondition(plan.action(active: active, installed: false) == .download)
        let target = selection ?? active ?? .wanxiang
        precondition(plan.action(active: active, installed: true) == (active == target ? .proceed : .activate))
      }
    }
    let root = home.appendingPathComponent("setup-offline")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let config = RimeConfigManager(home: root, request: { true })
    let ice = config.snapshot(for: .scheme(.ice))
    let base = config.snapshot(for: .scheme(.wanxiang))
    precondition(ice.target == .scheme(.ice) && base.target == .scheme(.wanxiang))
    precondition(ice.emojiEnabled && ice.shiftLAction == .inlineAscii && ice.shiftRAction == .commitText)
    // A 万象 still downloading shows the settings its first install adds.
    precondition(base.emojiEnabled && base.backtickMiddleDot && base.shiftLAction == .commitCode && base.shiftRAction == .commitCode)
    let events = WanxiangUpdateManager.OfflineUpdates()
    events.running = false
    events.enabled = false
    var fetched = 0, deployments = 0, launches = 0
    events.packages = { _ in fetched += 1; return [] }
    events.startup = { launches += 1; events.running = true }
    events.deploy = { deployments += 1 }
    let manager = WanxiangUpdateManager(root: root, offline: events)
    await manager.useScheme(.ice, includeGrammar: false)?.value
    precondition(manager.pendingScheme == .ice && !manager.isBusy && fetched == 1 && launches == 0 && deployments == 0)
    let restored = WanxiangUpdateManager(root: root, offline: events)
    precondition(restored.pendingScheme == .ice)
    events.enabled = true
    await restored.resumeSetup()?.value
    precondition(launches == 1 && deployments == 1 && !restored.isBusy)
    precondition(restored.activeScheme == .ice && restored.pendingScheme == nil)
    events.enabled = false
    await restored.useScheme(.wanxiang, includeGrammar: true)?.value
    var plan = restored.setupPlan
    precondition(plan.choice == .wanxiang && plan.includeGrammar)
    plan.choose(.ice, updater: restored)
    precondition(restored.pendingScheme == nil && restored.activeScheme == .ice)
    precondition(WanxiangUpdateManager(root: root, offline: events).pendingScheme == nil)
    events.enabled = false
    let late = manager.useScheme(.ice, includeGrammar: false)
    manager.cancelSetup(.ice)
    await late?.value
    precondition(manager.pendingScheme == nil && deployments == 1)
    try await defaultScheme(home)
  }

  // The guide starts 万象 on a Mac without a scheme and without 鼠须管. Choosing it isn't
  // installing it: the download, the installation and switching to it report separately, and
  // nothing is deployed before the input method is ready, so the built-in pinyin keeps working.
  private static func defaultScheme(_ home: URL) async throws {
    typealias Progress = WanxiangUpdateManager.SchemeProgress
    let root = home.appendingPathComponent("setup-default")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let events = WanxiangUpdateManager.OfflineUpdates()
    events.startsWithWanxiang = false
    events.enabled = false
    var deployments = 0
    events.packages = { _ in [] }
    // 鼠须管 would pick up a scheme installed into the folder it shares.
    events.squirrelApp = root.appendingPathComponent("Squirrel.app")
    let shared = WanxiangUpdateManager(root: root, offline: events)
    precondition(shared.squirrelApp != nil && shared.startDefaultScheme() == nil && shared.pendingScheme == nil)
    events.squirrelApp = nil
    let manager = WanxiangUpdateManager(root: root, offline: events)
    precondition(manager.progress(of: .wanxiang) == Progress())
    await manager.startDefaultScheme()?.value
    precondition(manager.pendingScheme == .wanxiang && manager.activeScheme == nil && deployments == 0)
    precondition(manager.progress(of: .wanxiang) == Progress(download: .done, install: .waiting))
    precondition(manager.progress(of: .ice) == Progress() && manager.startDefaultScheme() == nil)

    var during: Progress?
    events.deploy = { during = manager.progress(of: .wanxiang); throw CocoaError(.fileWriteUnknown) }
    events.enabled = true
    await manager.resumeSetup()?.value
    guard case .running = during?.install, case .failed = manager.progress(of: .wanxiang).install else {
      preconditionFailure("A failed installation must say so")
    }
    precondition(manager.pendingScheme == .wanxiang && !manager.progress(of: .wanxiang).inUse)

    events.deploy = { deployments += 1 }
    await manager.resumeSetup()?.value
    precondition(deployments == 1 && manager.pendingScheme == nil && manager.activeScheme == .wanxiang)
    precondition(manager.progress(of: .wanxiang) == Progress(download: .done, install: .done, inUse: true))
    precondition(manager.startDefaultScheme() == nil)
    let chosen = WanxiangUpdateManager(root: root, offline: WanxiangUpdateManager.OfflineUpdates())
    precondition(chosen.startDefaultScheme() == nil && chosen.pendingScheme == nil)
  }

  private static func systemApproval(_ home: URL) async throws {
    let incomplete = RimeConfigManager(home: home.appendingPathComponent("incomplete"))
    let binary = incomplete.imeAppURL.appendingPathComponent("Contents/MacOS/MomongaIME")
    try FileManager.default.createDirectory(at: binary, withIntermediateDirectories: true)
    precondition(incomplete.imkInstallState() == .notInstalled)
    try FileManager.default.removeItem(at: binary)
    try Data().write(to: binary)
    precondition(incomplete.imkInstallState() == .notInstalled)

    // V2-T6-8: after the user enabled 小飞鼠, another keyboard stayed current, so typing
    // went elsewhere. Each request that makes it ready now selects it once.
    var selections = 0
    let restored = InputMethodSetup(select: { selections += 1 })
    restored.resumeGuide(state: { .ready })
    precondition(restored.phase == .idle)
    restored.resumeGuide(state: { .notInstalled })
    precondition(restored.phase == .deferred && !restored.busy && restored.phase.canRetry)
    restored.resumeGuide(state: { fatalError("A restored guide must not restart activation") })
    var reads = 0, recovered = 0
    let late: @MainActor () -> InputMethodSetup.State = {
      reads += 1
      return reads >= 4 ? .ready : .installedDisabled
    }
    let followup = restored.reconcile(state: late, interval: .zero, resume: { recovered += 1 })
    precondition(followup != nil && restored.reconcile(state: late) == followup)
    await followup?.value
    precondition(restored.phase == .ready && recovered == 1 && reads == 4 && selections == 1)
    restored.refresh(state: { .ready })
    precondition(selections == 1, "Staying ready selects nothing")

    let setup = InputMethodSetup(select: { selections += 1 })
    let url = URL(fileURLWithPath: "/nonexistent/Momonga.app")
    let files = OSAllocatedUnfairLock(initialState: 0)
    var requests = 0, resumed = 0
    var enabled = false
    let state: @MainActor () -> InputMethodSetup.State = { enabled ? .ready : .installedDisabled }
    let resume: @MainActor () -> Void = { resumed += 1 }
    let prepare: InputMethodSetup.Prepare = { files.withLock { $0 += 1 }; return url }
    let first = setup.start(state: state, prepare: prepare, enable: { path, sent in
      precondition(path == url && setup.phase == .registering)
      sent()
      requests += 1
      precondition(setup.phase == .awaiting && !setup.phase.canRetry)
      for _ in 0..<100 where setup.phase != .delayed { try? await Task.sleep(for: .milliseconds(2)) }
      precondition(setup.phase == .delayed && setup.phase.canRetry)
      return .pending
    }, hintDelay: .zero, resume: resume)
    precondition(setup.busy && setup.phase == .preparing && setup.phase.message != nil && resumed == 0)
    precondition(setup.start(retry: true, state: state, prepare: { fatalError() }) == nil)
    await first?.value
    precondition(!setup.busy && setup.phase == .pending && requests == 1 && resumed == 0 && selections == 1)
    for _ in 0..<10 {
      setup.refresh(state: state)
      precondition(setup.start(state: state, prepare: { fatalError() }) == nil)
      precondition(setup.phase == .pending && requests == 1)
    }
    // A system notification delivered after the guide closed is read-only.
    enabled = true
    setup.refresh(state: state)
    precondition(setup.phase == .ready && requests == 1 && selections == 2)
    let ready = setup.start(state: state, prepare: { fatalError() }, resume: resume)
    precondition(ready == nil && resumed == 1 && files.withLock { $0 } == 1)
    precondition(selections == 2, "A source that was already on is left as it is")
    enabled = false
    setup.refresh(state: state)
    precondition(setup.phase == .idle)
    let retry = setup.start(retry: true, state: state, prepare: {
      let count = files.withLock { $0 += 1; return $0 }
      if count == 2 { throw POSIXError(.EINTR) }
      return url
    }, enable: { _, sent in
      sent()
      requests += 1
      enabled = true
      return .enabled
    }, resume: resume)
    await retry?.value
    precondition(files.withLock { $0 } == 3 && resumed == 2 && requests == 2 && setup.phase == .ready && selections == 3)
    enabled = false
    for outcome in [InputMethodActivation.Outcome.notRegistered, .cancelled, .rejected, .enabled, .pending] {
      let failed = setup.start(retry: true, state: state, prepare: prepare, enable: { _, _ in outcome }, resume: resume)
      await failed?.value
      precondition(setup.phase == (outcome == .notRegistered ? .notRegistered : outcome == .rejected ? .rejected : .pending))
      precondition(setup.phase.canRetry && !setup.busy && resumed == 2 && setup.phase.message != nil)
    }
    for (failure, reason) in [(ReleaseVerifier.rejected("test"), InputMethodSetup.Phase.Failure.package), (POSIXError(.EACCES) as NSError, .storage)] {
      await setup.start(retry: true, state: state, prepare: { throw failure },
                        enable: { _, _ in fatalError() }, resume: resume)?.value
      precondition(setup.phase == .failed(reason) && setup.phase.canRetry && resumed == 2)
    }
    await setup.start(retry: true, state: { .ready }, prepare: { throw InputMethodInstaller.PreparationError.unverifiedComponent },
                      enable: { _, _ in fatalError() }, resume: resume)?.value
    precondition(setup.reconcile(state: { .ready }) == nil && setup.phase == .failed(.installed) && resumed == 2)
    let priorLanguage: AppLanguage = L10n.shared.isEnglish ? .en : .zhHans
    L10n.shared.apply(preference: .zhHans)
    let chineseFailure = setup.phase.message
    L10n.shared.apply(preference: .en)
    precondition(chineseFailure?.contains("验证") == true && setup.phase.message?.contains("signature") == true)
    L10n.shared.apply(preference: priorLanguage)
    await setup.start(retry: true, state: state, prepare: { throw InputMethodInstaller.PreparationError.registration },
                      enable: { _, _ in fatalError() }, resume: resume)?.value
    precondition(setup.phase == .notRegistered && !setup.busy && setup.phase.canRetry)
    var missed = 0
    await setup.reconcile(state: { missed += 1; return .installedDisabled },
                          interval: .zero, resume: { fatalError() })?.value
    precondition(missed == 8 && setup.phase == .notRegistered)
    // Even a change only visible on the last 500 ms tick must be observed.
    let lastTick = InputMethodSetup()
    lastTick.resumeGuide(state: state)
    var ticks = 0
    await lastTick.reconcile(state: { ticks += 1; return ticks == 8 ? .ready : .installedDisabled },
                             interval: .zero, resume: {})?.value
    precondition(lastTick.phase == .ready && ticks == 8)
    // Retry replaces an existing wait, even if its last reply arrives much later.
    var closed = false
    let waiting = setup.start(retry: true, state: state, prepare: prepare, enable: { _, sent in
      sent()
      try? await Task.sleep(for: .seconds(5))
      closed = true
      return .rejected
    }, hintDelay: .zero, resume: resume)
    for _ in 0..<100 where setup.phase != .delayed { try? await Task.sleep(for: .milliseconds(2)) }
    precondition(setup.phase == .delayed)
    let next = setup.start(retry: true, state: state, prepare: prepare, enable: { _, sent in
      precondition(closed)
      sent()
      enabled = true
      return .enabled
    }, resume: resume)
    await next?.value
    await waiting?.value
    precondition(setup.phase == .ready && resumed == 3 && selections == 4)
    let saved: AppLanguage = L10n.shared.isEnglish ? .en : .zhHans
    defer { L10n.shared.apply(preference: saved) }
    for language: AppLanguage in [.zhHans, .en] {
      L10n.shared.apply(preference: language)
      let phases: [InputMethodSetup.Phase] = [.preparing, .registering, .awaiting, .delayed, .pending, .notRegistered, .rejected, .failed(.package), .failed(.storage), .failed(.installed), .deferred, .ready]
      let messages = phases.compactMap(\.message)
      precondition(Set(messages).count == phases.count)
      for (i, message) in messages.enumerated() {
        precondition(!message.isEmpty && message.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) == (language == .zhHans))
        precondition(phases[i].canRetry == (3...10).contains(i))
      }
    }
    print("Setup approval: incomplete install, restored guide, progress, absent prompt, retry, late Allow, delayed catalog, registration failure and bilingual recovery passed")
  }

  // V2-W9-1: on macOS 27 the hint says 小飞鼠 appears in the input menu after a restart only
  // when the app's own request enabled it during this login. The shared setup records exactly
  // that moment; a source that was already on, as after an update, records nothing.
  private static func restartNotice() async {
    let lifecycle = AppLifecycle.shared
    let setup = InputMethodSetup.shared
    let saved = (lifecycle.defaults, lifecycle.loginSession)
    defer { (lifecycle.defaults, lifecycle.loginSession) = saved }
    // Start from an empty store.
    lifecycle.defaults = TestDefaults.make().defaults
    let login = Date()
    lifecycle.loginSession = LoginSession(start: login, system: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 1))
    precondition(setup.phase == .idle && lifecycle.inputMethodEnabledAt == nil)
    precondition(setup.start(state: { .ready }, prepare: { fatalError() }, resume: {}) == nil)
    precondition(setup.phase == .ready && lifecycle.inputMethodEnabledAt == nil, "Already on")
    precondition(lifecycle.switchShortcutDescription == lifecycle.switchShortcut.description)
    var on = false
    await setup.start(state: { on ? .ready : .installedDisabled }, prepare: { URL(fileURLWithPath: "/nonexistent/Momonga.app") },
                      enable: { _, sent in
                        sent()
                        on = true
                        return .enabled
                      }, resume: {})?.value
    let enabled = lifecycle.inputMethodEnabledAt
    precondition(setup.phase == .ready && enabled.map { $0 >= login } == true)
    precondition(lifecycle.switchShortcutDescription == lifecycle.switchShortcut.restartDescription)
    setup.refresh(state: { .ready })
    precondition(lifecycle.inputMethodEnabledAt == enabled, "Staying on records nothing")
    let language: AppLanguage = L10n.shared.isEnglish ? .en : .zhHans
    L10n.shared.apply(preference: .zhHans)
    precondition(SwitchShortcut(keys: ["⌃空格"], globe: false).restartDescription == "重启 Mac 后会出现在菜单栏和 ⌃空格 切换里。")
    precondition(SwitchShortcut(keys: [], globe: false).restartDescription == "重启 Mac 后会出现在菜单栏的输入法菜单里。")
    L10n.shared.apply(preference: language)
    // Back to idle for the checks that follow. The next login drops the line by itself.
    setup.refresh(state: { .installedDisabled })
    lifecycle.loginSession.start = Date()
    precondition(setup.phase == .idle && lifecycle.switchShortcutDescription == lifecycle.switchShortcut.description)
    print("Restart notice: recorded only when a request makes 小飞鼠 ready, gone after the next login")
  }

  // Settings an earlier version left implicit come from the scheme's own file. 恢复默认
  // gives what a new install starts with, in every scheme, and keeps keys it doesn't manage.
  private static func defaultsAndReset(_ home: URL) async throws {
    let fm = FileManager.default
    for scheme in PinyinScheme.allCases {
      let local = home.appendingPathComponent("defaults-" + scheme.id)
      let rime = local.appendingPathComponent("Library/Rime")
      let build = rime.appendingPathComponent("build")
      try fm.createDirectory(at: build, withIntermediateDirectories: true)
      try fm.createSymbolicLink(at: local.appendingPathComponent("Library/Input Methods"),
                                withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
      let left = scheme == .ice ? "inline_ascii" : "commit_code"
      let right = scheme == .ice ? "commit_text" : "commit_code"
      let yaml = """
      schema_list:
        - schema: \(scheme.id)
      ascii_composer:
        switch_key:
          Shift_L: \(left)
          Shift_R: \(right)
          Caps_Lock: clear
      menu:
        page_size: 6
      """
      try Data(yaml.utf8).write(to: build.appendingPathComponent("default.yaml"))
      try Data().write(to: build.appendingPathComponent(scheme.id + ".schema.yaml"))
      let config = RimeConfigManager(home: local, request: { true })
      let offline = WanxiangUpdateManager.OfflineUpdates()
      offline.enabled = false
      let manager = WanxiangUpdateManager(root: local, offline: offline)
      let c = DictationCoordinator(testRimeConfig: config, testUpdates: manager)
      let before = c.rimeDraft
      precondition(before.capsLockAction == .clear && !c.isInputMethodAtDefault)
      precondition(config.snapshot(for: .scheme(scheme)) == before)
      let custom = rime.appendingPathComponent("default.custom.yaml")
      try Data("patch:\n  menu/page_size: 6\n  ascii_composer/switch_key/Shift_L: noop\n  ascii_composer/switch_key/Caps_Lock: commit_code\n  unrelated: keep\n".utf8).write(to: custom)
      c.refreshSystemStatus()
      precondition(c.rimeDraft.shiftLAction == .noop && !c.isInputMethodAtDefault)
      // 拼音方式 and 繁体字 count too.
      var chosen = c.rimeDraft
      chosen.pinyinLayout = .flypy
      chosen.traditional = true
      let picked = await config.save(chosen)
      c.refreshSystemStatus()
      precondition(picked == .applied && c.rimeDraft.pinyinLayout == .flypy && c.rimeDraft.traditional && !c.isInputMethodAtDefault)
      // An edit still waiting to be saved gives way to the reset.
      c.rimeDraft.asciiPunctuation.toggle()
      let ok = await c.resetInputMethodToDefaults()
      let reset = c.rimeDraft
      precondition(ok && c.isInputMethodAtDefault && !c.isBusyForRestart && config.loadSnapshot() == reset)
      precondition([reset.shiftLAction, reset.shiftRAction, reset.capsLockAction] == [.commitCode, .commitCode, .commitCode])
      precondition(reset.emojiEnabled && !reset.asciiPunctuation && (scheme == .ice || reset.backtickMiddleDot))
      precondition(reset.pinyinLayout == .full && !reset.traditional)
      let after = RimePatchText.values(in: try String(contentsOf: custom, encoding: .utf8))
      precondition(after["unrelated"] == "keep" && after["menu/page_size"] == "9")
    }
  }

  private static func failedSave(_ home: URL) async throws {
    let root = home.appendingPathComponent("save-failure")
    let blocked = root.appendingPathComponent("pending-setup.json")
    try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
    let offline = WanxiangUpdateManager.OfflineUpdates()
    offline.enabled = false
    offline.packages = { _ in [] }
    let manager = WanxiangUpdateManager(root: root, offline: offline)
    await manager.useScheme(.ice, includeGrammar: false)?.value
    precondition(manager.pendingScheme == nil && manager.lastSchemeFeedback?.ok == false)
    try FileManager.default.removeItem(at: blocked)
    await manager.useScheme(.ice, includeGrammar: false)?.value
    precondition(manager.pendingScheme == .ice && manager.lastSchemeFeedback == nil)
    precondition(WanxiangUpdateManager(root: root, offline: offline).pendingScheme == .ice)
    // A read-only directory can't remove the pending intent. Don't say it was canceled.
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
    if !FileManager.default.isWritableFile(atPath: root.path) {
      precondition(!manager.cancelSetup(.ice) && manager.setupStorageError != nil)
      precondition(manager.pendingScheme == .ice && manager.resumeSetup() == nil)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    precondition(manager.cancelSetup(.ice) && manager.setupStorageError == nil)
    precondition(WanxiangUpdateManager(root: root, offline: offline).pendingScheme == nil)
  }

  private static func independentDownloads(_ home: URL) async throws {
    let saved = L10n.shared.isEnglish ? AppLanguage.en : .zhHans
    defer { L10n.shared.apply(preference: saved) }
    for cancel in [false, true] {
      L10n.shared.apply(preference: cancel ? .en : .zhHans)
      let root = home.appendingPathComponent("grammar-after-typing-\(cancel)")
      let offline = WanxiangUpdateManager.OfflineUpdates()
      offline.enabled = false
      let manager = WanxiangUpdateManager(root: root, offline: offline)
      await manager.useScheme(.wanxiang, includeGrammar: true)?.value
      var downloads = 0
      offline.download = { _ in downloads += 1; throw URLError(.notConnectedToInternet) }
      offline.enabled = true
      await manager.resumeSetup()?.value
      precondition(manager.pendingScheme == nil && manager.pendingGrammar && downloads == 1)
      let failure = manager.lastSchemeFeedback?.text ?? ""
      precondition(failure.contains(cancel ? "offline" : "网络已断开") && failure.contains(CloudUpdateKind.wanxiangGrammar.title))
      precondition(!failure.contains("NSURLErrorDomain"))
      if cancel { manager.cancelPendingGrammar() }
      let restored = WanxiangUpdateManager(root: root, offline: offline)
      precondition(restored.pendingGrammar == !cancel)
      offline.download = { _ in downloads += 1 }
      await restored.resumeSetup()?.value
      precondition(downloads == (cancel ? 1 : 2) && !restored.pendingGrammar)
      precondition(!WanxiangUpdateManager(root: root, offline: offline).pendingGrammar)
    }
    print("Setup: cancellation failures visible, grammar retry independent of the scheme")
  }
  private static func resumeGuide() throws {
    for step in GuideStep.allCases {
      let nav = NavigationModel()
      let route = GuideRoute(start: step.rawValue)
      var settings = AppSettings()
      route.recordExit(in: &settings, completed: false)
      let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
      nav.openGuide(resuming: restored)
      precondition(!restored.hasCompletedOnboarding && nav.onboardingStep == step.rawValue)
      route.recordExit(in: &settings, completed: true)
      route.recordExit(in: &settings, completed: false)
      nav.openGuide(resuming: settings)
      precondition(settings.hasCompletedOnboarding && settings.onboardingStep == nil && nav.onboardingStep == 0)
    }
  }

  private static func automaticResume(_ home: URL) async throws {
    for cancel in [false, true] {
      let root = home.appendingPathComponent("automatic-\(cancel)")
      let events = WanxiangUpdateManager.OfflineUpdates()
      let manager = WanxiangUpdateManager(root: root, offline: events)
      var ticks = 0, installs = 0, downloads = 0
      events.packages = { _ in downloads += 1; return [] }
      events.deploy = { installs += 1 }
      manager.changesBlocked = { ticks < 15 }
      manager.setupDelay = { [unowned manager] interval in
        precondition(manager.waitingForIdle && !manager.isBusy && interval <= .seconds(3))
        ticks += 1
        if cancel && ticks == 12 { manager.cancelSetup(.ice) }
        precondition(ticks <= 15)
      }
      await manager.useScheme(.ice, includeGrammar: false)?.value
      precondition(ticks == (cancel ? 12 : 15) && !manager.waitingForIdle && downloads == 1)
      precondition(installs == (cancel ? 0 : 1) && manager.activeScheme == (cancel ? .wanxiang : .ice))
      precondition(manager.pendingScheme == nil && manager.resumeSetup() == nil)
      precondition(WanxiangUpdateManager(root: root, offline: events).pendingScheme == nil)
    }
  }

  // V2-W12-1: a 词库 chosen while a 1.x input method runs waits, because that copy never
  // answers the bridge. The launch repair quits it at a quiet moment and starts 2.0. The same
  // setup run then installs the 词库, without reopening the app, also when it checks in between.
  private static func waitsForNewInputMethod(_ home: URL) async throws {
    let root = home.appendingPathComponent("new-input-method")
    let events = WanxiangUpdateManager.OfflineUpdates()
    let manager = WanxiangUpdateManager(root: root, offline: events)
    var ticks = 0, starts = 0, installs = 0
    events.packages = { _ in [] }
    events.startup = { starts += 1 }
    events.deploy = { installs += 1 }
    // The old copy runs for ticks 0 to 4, nothing runs at tick 5, and 2.0 answers from tick 6.
    manager.inputMethodReady = { ticks >= 6 }
    manager.setupDelay = { [unowned manager] _ in
      precondition(manager.waitingForIdle && !manager.isBusy && installs == 0)
      ticks += 1
      events.running = ticks != 5
      precondition(ticks <= 6)
    }
    await manager.useScheme(.ice, includeGrammar: false)?.value
    precondition(ticks == 6 && starts == 1 && installs == 1 && manager.activeScheme == .ice)
    precondition(manager.pendingScheme == nil && !manager.waitingForIdle && manager.lastSchemeFeedback?.ok == true)
  }

  private static func resetSequence() async {
    for success in [false, true] {
      for icon in [false, true] {
        var calls: [String] = []
        let outcome = await DictationCoordinator.resetSettings(restore: {
          calls.append("settings")
          return success
        }, resetIcon: {
          calls.append("icon")
          return icon
        })
        precondition(calls == (success ? ["settings", "icon"] : ["settings"]))
        precondition(outcome == (success ? (icon ? .complete : .iconUnchanged) : .failed))
      }
    }
  }

  private static func componentChecks(_ home: URL) async throws {
    let root = home.appendingPathComponent("partial-checks")
    // V2-T6-2: the app release is always checked. A cleared custom source used to skip it.
    let sources: [CloudUpdateKind] = [.momongaApp, .wanxiangSchema, .wanxiangDicts, .wanxiangGrammar]
    let events = WanxiangUpdateManager.OfflineUpdates()
    let manager = WanxiangUpdateManager(root: root, offline: events)
    await manager.checkAll()
    precondition(manager.lastCheckedAt != nil && manager.checkError == nil && manager.remoteMomongaRelease != nil)
    for mask in 1..<16 {
      let previous = manager.lastCheckedAt
      let dates = sources.map(manager.lastSuccess)
      events.failedChecks = Set(sources.enumerated().compactMap { (mask & (1 << $0.offset)) != 0 ? $0.element : nil })
      await manager.checkAll(silent: mask.isMultiple(of: 2))
      let fresh = WanxiangUpdateManager(root: root, offline: events)
      for state in [manager, fresh] {
        precondition(state.checkError != nil && state.lastCheckedAt == previous && !state.isChecking)
        precondition(Set(state.failedChecks) == events.failedChecks)
        for (index, source) in sources.enumerated() where events.failedChecks.contains(source) {
          precondition(state.lastSuccess(for: source) == dates[index])
          precondition(!state.availableUpdateKinds.contains(source) && state.checkError!.contains(source.title))
        }
      }
    }
    events.failedChecks.removeAll()
    await manager.checkAll(silent: true)
    precondition(manager.failedChecks.isEmpty && manager.checkError == nil)
    precondition(sources.allSatisfy { manager.lastSuccess(for: $0) == manager.lastCheckedAt })
  }
}
