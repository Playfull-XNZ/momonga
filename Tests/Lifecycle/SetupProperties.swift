import Foundation
import os

@MainActor
enum SetupProperties {
  static func run(home: URL) async throws {
    try invalidLoginItems(home)
    try await defaultsAndReset(home)
    try await failedSave(home)
    try await independentDownloads(home)
    try await automaticResume(home)
    try resumeGuide()
    try await componentChecks(home)
    await resetSequence()
    print("Setup: defer/resume, login item integrity, per-scheme defaults, save failures, busy/cancel, partial checks and icon reset passed")
    try await systemApproval(home)
    for active: PinyinScheme? in [nil, .wanxiang, .ice] {
      for selection: PinyinScheme? in [nil, .wanxiang, .ice] {
        let plan = PinyinPlan(choice: selection)
        precondition(plan.action(active: active, installed: false) == .download)
        let target = selection ?? active ?? .wanxiang
        precondition(plan.action(active: active, installed: true) == (active == target ? .proceed : .activate))
      }
    }
    for scheme in PinyinScheme.allCases {
      var original = RimeSettingsSnapshot()
      original.target = .scheme(scheme)
      var edit = original
      edit.shiftLAction = .noop
      edit.fuzzyPinyin = [.an, .en]
      let patch = TypingChanges(original, edit)
      var current = original
      current.pageSize = 9
      current.shiftRAction = .clear
      let result = patch.applying(to: current)!
      precondition(result.pageSize == 9 && result.shiftLAction == .noop && result.shiftRAction == .clear)
      precondition(result.fuzzyPinyin == [.an, .en] && patch.applying(to: result) == result)
      current.target = .bundled
      precondition(patch.applying(to: current) == nil)
    }
    let root = home.appendingPathComponent("setup-offline")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let config = RimeConfigManager(home: root, request: { true })
    let ice = config.setupSnapshot(for: .ice)
    let base = config.setupSnapshot(for: .wanxiang)
    precondition(ice.emojiEnabled && ice.shiftLAction == .inlineAscii && ice.shiftRAction == .commitText)
    precondition(!base.emojiEnabled && base.shiftLAction == .commitCode && base.shiftRAction == .commitCode)
    // Editing the right key after navigating back must preserve an earlier
    // pending left-key change and leave the scheme's other defaults alone.
    var edit = ice
    edit.shiftLAction = .noop
    var draft = TypingGuideDraft(ice, pending: TypingChanges(ice, edit))
    precondition(!draft.hasChanges && draft.settings.shiftLAction == .noop)
    draft.settings.shiftRAction = .clear
    precondition(draft.changes.left == .noop && draft.changes.right == .clear && draft.changes.emoji == nil)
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
  }

  private static func systemApproval(_ home: URL) async throws {
    let incomplete = RimeConfigManager(home: home.appendingPathComponent("incomplete"))
    let binary = incomplete.imeAppURL.appendingPathComponent("Contents/MacOS/MomongaIME")
    try FileManager.default.createDirectory(at: binary, withIntermediateDirectories: true)
    precondition(incomplete.imkInstallState() == .notInstalled)
    try FileManager.default.removeItem(at: binary)
    try Data().write(to: binary)
    precondition(incomplete.imkInstallState() == .notInstalled)

    let restored = InputMethodSetup()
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
    precondition(restored.phase == .ready && recovered == 1 && reads == 4)

    let setup = InputMethodSetup()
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
      precondition(setup.phase == .delayed && setup.phase.offersHelp && setup.phase.canRetry)
      return .pending
    }, hintDelay: .zero, resume: resume)
    precondition(setup.busy && setup.phase == .preparing && setup.message != nil && resumed == 0)
    precondition(setup.start(retry: true, state: state, prepare: { fatalError() }) == nil)
    await first?.value
    precondition(!setup.busy && setup.phase == .pending && requests == 1 && resumed == 0)
    for _ in 0..<10 {
      setup.refresh(state: state)
      precondition(setup.start(state: state, prepare: { fatalError() }) == nil)
      precondition(setup.phase == .pending && requests == 1)
    }
    // A system notification delivered after the guide closed is read-only.
    enabled = true
    setup.refresh(state: state)
    precondition(setup.phase == .ready && requests == 1)
    let ready = setup.start(state: state, prepare: { fatalError() }, resume: resume)
    precondition(ready == nil && resumed == 1 && files.withLock { $0 } == 1)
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
    precondition(files.withLock { $0 } == 3 && resumed == 2 && requests == 2 && setup.phase == .ready)
    enabled = false
    for outcome in [InputMethodActivation.Outcome.notRegistered, .cancelled, .rejected, .enabled, .pending] {
      let failed = setup.start(retry: true, state: state, prepare: prepare, enable: { _, _ in outcome }, resume: resume)
      await failed?.value
      precondition(setup.phase == (outcome == .notRegistered ? .notRegistered : outcome == .rejected ? .rejected : .pending))
      precondition(setup.phase.canRetry && !setup.busy && resumed == 2 && setup.message != nil)
    }
    for (failure, reason) in [(ReleaseVerifier.rejected("test"), InputMethodSetup.Phase.Failure.package), (POSIXError(.EACCES) as NSError, .storage)] {
      await setup.start(retry: true, state: state, prepare: { throw failure },
                        enable: { _, _ in fatalError() }, resume: resume)?.value
      precondition(setup.phase == .failed(reason) && setup.phase.canRetry && !setup.phase.offersHelp && resumed == 2)
    }
    await setup.start(retry: true, state: { .ready }, prepare: { throw InputMethodInstaller.PreparationError.unverifiedComponent },
                      enable: { _, _ in fatalError() }, resume: resume)?.value
    precondition(setup.reconcile(state: { .ready }) == nil && setup.phase == .failed(.installed) && resumed == 2)
    let priorLanguage: AppLanguage = L10n.shared.isEnglish ? .en : .zhHans
    L10n.shared.apply(preference: .zhHans)
    let chineseFailure = setup.message
    L10n.shared.apply(preference: .en)
    precondition(chineseFailure?.contains("验证") == true && setup.message?.contains("signature") == true)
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
    precondition(setup.phase == .ready && resumed == 3)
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

  private static func invalidLoginItems(_ home: URL) throws {
    let local = home.appendingPathComponent("login")
    let url = LaunchAgentHelper.plistURL(in: local)
    precondition(LaunchAgentHelper.setEnabled(true, in: local))
    let valid = try String(contentsOf: url, encoding: .utf8)
    for bad in ["broken", "<plist/>", valid.replacingOccurrences(of: LaunchAgentHelper.label, with: "other"),
                valid.replacingOccurrences(of: "--background", with: "--other"),
                valid.replacingOccurrences(of: "<true/>", with: "<false/>"),
                valid.replacingOccurrences(of: "<key>Label", with: "<key>Disabled</key><true/><key>Label")] {
      try Data(bad.utf8).write(to: url)
      precondition(!LaunchAgentHelper.isEnabled(in: local))
      LaunchAgentHelper.refreshExecutablePathIfNeeded(in: local)
      precondition((try? Data(contentsOf: url)) == Data(bad.utf8))
    }
    try FileManager.default.removeItem(at: url)
    let outside = local.appendingPathComponent("outside")
    try Data(valid.utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
    LaunchAgentHelper.refreshExecutablePathIfNeeded(in: local)
    precondition(!LaunchAgentHelper.isEnabled(in: local))
    precondition((try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil)
  }

  private static func defaultsAndReset(_ home: URL) async throws {
    let fm = FileManager.default
    for scheme in PinyinScheme.allCases {
      let local = home.appendingPathComponent("defaults-" + scheme.id)
      let rime = local.appendingPathComponent("Library/Rime")
      let build = rime.appendingPathComponent("build")
      try fm.createDirectory(at: build, withIntermediateDirectories: true)
      try fm.createSymbolicLink(at: local.appendingPathComponent("Library/Input Methods"),
                                withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
      let page = scheme == .ice ? 5 : 6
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
        page_size: \(page)
      """
      try Data(yaml.utf8).write(to: build.appendingPathComponent("default.yaml"))
      try Data().write(to: build.appendingPathComponent(scheme.id + ".schema.yaml"))
      let config = RimeConfigManager(home: local, request: { true })
      let offline = WanxiangUpdateManager.OfflineUpdates()
      offline.enabled = false
      offline.typingConfig = config
      let manager = WanxiangUpdateManager(root: local, offline: offline)
      let c = DictationCoordinator(testRimeConfig: config, testUpdates: manager)
      let clean = c.rimeDraft
      precondition(clean.pageSize == page && clean.capsLockAction == .clear && c.isInputMethodAtDefault)
      precondition(config.setupSnapshot(for: scheme) == clean)
      let custom = rime.appendingPathComponent("default.custom.yaml")
      try Data("patch:\n  menu/page_size: 9\n  ascii_composer/switch_key/Shift_L: noop\n  ascii_composer/switch_key/Caps_Lock: commit_code\n  unrelated: keep\n".utf8).write(to: custom)
      c.refreshSystemStatus()
      precondition(!c.isInputMethodAtDefault)
      var queued = clean
      queued.shiftLAction = .clear
      queued.asciiPunctuation.toggle()
      await manager.saveTyping(TypingChanges(clean, queued))?.value
      let ok = await c.resetInputMethodToDefaults()
      precondition(ok && c.rimeDraft == clean && c.isInputMethodAtDefault)
      precondition(manager.pendingTyping == nil && WanxiangUpdateManager(root: local, offline: offline).pendingTyping == nil)
      let after = try String(contentsOf: custom, encoding: .utf8)
      precondition(after.contains("unrelated: keep"))

      // A later manual Shift choice wins. Still apply the unrelated held punctuation edit.
      await manager.saveTyping(TypingChanges(clean, queued))?.value
      c.rimeDraft.shiftLAction = .noop
      let deployed = await c.deployRimeDraft()
      precondition(deployed && manager.pendingTyping?.left == nil && manager.pendingTyping?.punctuation == true)
      offline.enabled = true
      let reopened = WanxiangUpdateManager(root: local, offline: offline)
      var readyChecks = 0
      // The IME becomes busy between the initial check and acquiring the writer.
      reopened.inputMethodReady = {
        readyChecks += 1
        return readyChecks != 3
      }
      await reopened.resumeSetup()?.value
      for _ in 0..<300 where reopened.pendingTyping != nil { try await Task.sleep(for: .milliseconds(10)) }
      let applied = config.loadSnapshot()
      precondition(readyChecks > 3 && applied.shiftLAction == .noop && applied.asciiPunctuation && reopened.pendingTyping == nil)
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
    var edit = RimeSettingsSnapshot()
    edit.shiftLAction = .noop
    await manager.saveTyping(TypingChanges(RimeSettingsSnapshot(), edit))?.value
    precondition(manager.pendingTyping == nil && manager.lastSchemeFeedback?.ok == false)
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
      let base = RimeSettingsSnapshot()
      var edit = base
      edit.shiftLAction = .noop
      offline.typingConfig = RimeConfigManager(home: root, request: { false })
      await manager.saveTyping(TypingChanges(base, edit))?.value
      var downloads = 0
      offline.download = { _ in downloads += 1; throw URLError(.notConnectedToInternet) }
      offline.enabled = true
      await manager.resumeSetup()?.value
      precondition(manager.pendingScheme == nil && manager.pendingGrammar && manager.pendingTyping != nil && downloads == 1)
      let failure = manager.lastSchemeFeedback?.text ?? ""
      precondition(failure.contains(cancel ? "offline" : "网络已断开") && failure.contains(CloudUpdateKind.wanxiangGrammar.title))
      precondition(!failure.contains("NSURLErrorDomain"))
      if cancel { manager.cancelPendingGrammar() }
      let restored = WanxiangUpdateManager(root: root, offline: offline)
      precondition(restored.pendingGrammar == !cancel)
      offline.download = { _ in downloads += 1 }
      await restored.resumeSetup()?.value
      precondition(downloads == (cancel ? 1 : 2) && !restored.pendingGrammar && restored.pendingTyping != nil)
      precondition(!WanxiangUpdateManager(root: root, offline: offline).pendingGrammar)
    }
    print("Setup: newer keys win, cancellation failures visible, grammar retry independent of typing")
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
