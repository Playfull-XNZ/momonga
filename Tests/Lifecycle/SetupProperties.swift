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
    await dictionaryWhileAsking()
    await startsBeforeSelecting()
    selectsOnlyInFront()
    await leftoverRecord()
    await switchLine()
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
    var dictionaries = 0
    let first = setup.start(state: state, prepare: prepare, dictionary: { path in
      precondition(path == url, "The dictionary is built for the prepared input method")
      dictionaries += 1
    }, enable: { path, sent in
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
    precondition(selections == 3, "Asked for while macOS already has it on, it becomes the current source")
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
    precondition(files.withLock { $0 } == 3 && resumed == 2 && requests == 2 && setup.phase == .ready && selections == 4)
    enabled = false
    for outcome in [InputMethodActivation.Outcome.notRegistered, .cancelled, .rejected, .enabled, .pending] {
      let failed = setup.start(retry: true, state: state, prepare: prepare, enable: { _, _ in outcome }, resume: resume)
      await failed?.value
      precondition(setup.phase == (outcome == .notRegistered ? .notRegistered : outcome == .rejected ? .rejected : .pending))
      precondition(setup.phase.canRetry && !setup.busy && resumed == 2 && setup.phase.message != nil)
    }
    // V2-RM8-1: macOS has it on and only a new process sees that. The app opens again instead of
    // sending the user to a prompt that never comes. If it cannot quit, the user can retry.
    var reopened = 0
    await setup.start(retry: true, state: state, prepare: prepare, enable: { _, _ in .outdated }, reopen: {
      reopened += 1
      precondition(setup.phase == .reopening && setup.busy && !setup.phase.canRetry && setup.phase.message != nil)
      precondition(setup.start(retry: true, state: state, prepare: { fatalError() }) == nil)
      setup.refresh(state: { .ready })
      precondition(setup.reconcile(state: { .ready }) == nil && setup.phase == .reopening)
    }, resume: resume)?.value
    precondition(reopened == 1 && setup.phase == .pending && setup.phase.canRetry && resumed == 2 && selections == 4)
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
    precondition(setup.phase == .ready && resumed == 3 && selections == 5)
    let saved: AppLanguage = L10n.shared.isEnglish ? .en : .zhHans
    defer { L10n.shared.apply(preference: saved) }
    for language: AppLanguage in [.zhHans, .en] {
      L10n.shared.apply(preference: language)
      let phases: [InputMethodSetup.Phase] = [.preparing, .registering, .awaiting, .delayed, .pending, .notRegistered, .rejected, .failed(.package), .failed(.storage), .failed(.installed), .deferred, .leftover, .ready, .reopening]
      let messages = phases.compactMap(\.message)
      precondition(Set(messages).count == phases.count)
      for (i, message) in messages.enumerated() {
        precondition(!message.isEmpty && message.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) == (language == .zhHans))
        precondition(phases[i].canRetry == (3...11).contains(i))
      }
    }
    print("Setup approval: incomplete install, restored guide, progress, absent prompt, retry, late Allow, delayed catalog, registration failure and bilingual recovery passed")
  }

  // V2-W9-1: once a request from the guide or the 输入 page makes 小飞鼠 ready, both teach this
  // Mac's switching shortcut right away. 2.0.0 said instead that a restart adds 小飞鼠 to the input
  // menu and ⌃Space on macOS 27, which was never shown to be true on a new install.
  /// FI-1: the first dictionary is built while macOS asks, not before, so the prompt comes about
  /// 10 s sooner. 小飞鼠 becomes the current source, and so starts, only once it is built.
  /// After 允许 and the dictionary: 小飞鼠 is started in the background, then selected, so macOS
  /// never has to start it in the middle of someone's typing elsewhere.
  private static func startsBeforeSelecting() async {
    let url = URL(fileURLWithPath: "/nonexistent/Momonga.app")
    func settle(_ until: @MainActor () -> Bool) async {
      for _ in 0..<3000 where !until() { try? await Task.sleep(for: .milliseconds(1)) }
    }
    /// The input method as the setup sees it; `hold` keeps a start waiting until the test lets go.
    final class IME {
      var running = false, hold = false, comesUp = true
      var events: [String] = []
      var launch: InputMethodSetup.Launch {
        .init(running: { self.running }, start: {
          self.events.append("start")
          while self.hold { try? await Task.sleep(for: .milliseconds(1)) }
          if self.comesUp { self.running = true }
          return self.running
        })
      }
    }
    var enabled = false
    let state: @MainActor () -> InputMethodSetup.State = { enabled ? .ready : .installedDisabled }

    // Order: dictionary built, started, selected. Still "enabling" while it starts.
    let ime = IME()
    ime.hold = true
    var building = true
    let setup = InputMethodSetup(launch: ime.launch, select: { ime.events.append("select") })
    let allowed = setup.start(state: state, prepare: { url }, dictionary: { _ in
      while building { try? await Task.sleep(for: .milliseconds(1)) }
      ime.events.append("built")
    }, enable: { _, sent in sent(); enabled = true; return .enabled }, resume: {})
    await settle { setup.phase == .preparing && enabled }
    precondition(ime.events.isEmpty, "Nothing starts before the dictionary is built")
    building = false
    await allowed?.value
    await settle { ime.events == ["built", "start"] }
    precondition(ime.events == ["built", "start"] && setup.phase == .preparing && setup.busy)
    precondition(GuideEnableState.current(setup.phase, enabled: false) == .working, "继续 waits for the start")
    // Meanwhile the settings page, a system notification or a closed guide changes nothing, and
    // there is nothing to retry.
    setup.refresh(state: state)
    precondition(setup.reconcile(state: state) == nil && setup.phase == .preparing)
    precondition(setup.start(retry: true, state: state, prepare: { url }, enable: { _, _ in .enabled }) == nil)
    precondition(setup.startOver() == nil && ime.events == ["built", "start"])
    ime.hold = false
    await settle { setup.phase == .ready }
    precondition(ime.events == ["built", "start", "select"] && ime.running, "\(ime.events)")

    // Asked again later while it runs: selected at once, nothing started.
    precondition(setup.start(state: state, prepare: { url }) == nil)
    precondition(setup.phase == .ready && ime.events == ["built", "start", "select", "select"])

    // A start that fails, or doesn't come up in time, still ends in a selection as before.
    let failing = IME()
    failing.comesUp = false
    enabled = false
    let failed = InputMethodSetup(launch: failing.launch, select: { failing.events.append("select") })
    await failed.start(state: state, prepare: { url }, dictionary: { _ in }, enable: { _, sent in
      sent(); enabled = true; return .enabled
    }, resume: {})?.value
    await settle { failed.phase == .ready }
    precondition(failed.phase == .ready && failing.events == ["start", "select"] && !failing.running)

    // Already running when allowed: no start, selected as before.
    let up = IME()
    up.running = true
    enabled = false
    let running = InputMethodSetup(launch: up.launch, select: { up.events.append("select") })
    await running.start(state: state, prepare: { url }, dictionary: { _ in }, enable: { _, sent in
      sent(); enabled = true; return .enabled
    }, resume: {})?.value
    precondition(running.phase == .ready && up.events == ["select"])

    // Allowed late, after a refusal: started, then selected.
    let late = IME()
    enabled = false
    let refused = InputMethodSetup(launch: late.launch, select: { late.events.append("select") })
    await refused.start(state: state, prepare: { url }, dictionary: { _ in }, enable: { _, sent in
      sent(); return .rejected
    }, resume: {})?.value
    await settle { refused.phase == .rejected }
    enabled = true
    refused.refresh(state: state)
    await settle { refused.phase == .ready }
    precondition(late.events == ["start", "select"], "\(late.events)")

    // The person picks another source while it starts: today's selection still follows, as it
    // did right after the dictionary (selectAfterEnabling keeps only a mode of 小飞鼠 already chosen).
    let chosen = IME()
    chosen.hold = true
    var current = "ABC"
    enabled = false
    let switched = InputMethodSetup(launch: chosen.launch, select: { chosen.events.append("select"); current = "小飞鼠" })
    let task = switched.start(state: state, prepare: { url }, dictionary: { _ in }, enable: { _, sent in
      sent(); enabled = true; return .enabled
    }, resume: {})
    await task?.value
    await settle { chosen.events == ["start"] }
    current = "Pinyin"
    chosen.hold = false
    await settle { switched.phase == .ready }
    precondition(chosen.events == ["start", "select"] && current == "小飞鼠")

    // The bounded wait: a request that never brings it up gives up after the limit.
    let clock = ContinuousClock()
    var opened = 0
    var begun = clock.now
    let never = await InputMethodInstaller.startInBackground(running: { false }, open: { opened += 1 }, limit: .milliseconds(200))
    let waited = clock.now - begun
    precondition(!never && opened == 1 && waited >= .milliseconds(200) && waited < .seconds(2), "\(waited)")
    var polls = 0
    let came = await InputMethodInstaller.startInBackground(running: { polls += 1; return polls > 3 }, open: { opened += 1 })
    precondition(came && opened == 2)
    begun = clock.now
    let already = await InputMethodInstaller.startInBackground(running: { true }, open: { opened += 1 })
    precondition(already && opened == 2 && clock.now - begun < .milliseconds(50), "Already running: nothing is asked")
  }

  /// V2.1-SEL-1: 小飞鼠 is never selected while another app is in front.
  private static func selectsOnlyInFront() {
    let guide = "app.momonga.test", settings = "com.apple.systempreferences", editor = "com.apple.TextEdit"
    @MainActor final class Mac {
      var front: String?, current = "ABC", selects = 0
      var watchers: [Int: @MainActor (String?) -> Void] = [:], next = 0
      func bring(_ app: String?) { front = app; for watcher in watchers.values { watcher(app) } }
    }
    func make(_ front: String?) -> (Mac, InputMethodSelection) {
      let mac = Mac()
      mac.front = front
      return (mac, InputMethodSelection(companion: guide, system: .init(
        front: { mac.front }, current: { mac.current },
        watch: { activated in
          mac.next += 1
          let id = mac.next
          mac.watchers[id] = activated
          return { mac.watchers[id] = nil }
        }, select: { mac.selects += 1; mac.current = "小飞鼠" })))
    }
    for app in [guide, settings] {
      let (mac, selection) = make(app)
      selection.request()
      precondition(mac.selects == 1 && mac.watchers.isEmpty, "In front: selected at once")
    }
    for back in [guide, settings] {
      for front in [editor, nil] {
        let (mac, selection) = make(front)
        selection.request()
        mac.bring("com.apple.Safari"); mac.bring(nil); mac.bring(editor)
        precondition(mac.selects == 0 && mac.current == "ABC", "Never selected while another app is in front")
        // Asked again meanwhile: still one selection.
        selection.request()
        precondition(mac.watchers.count == 1)
        mac.bring(back)
        precondition(mac.selects == 1 && mac.watchers.isEmpty)
        mac.current = "ABC"
        mac.bring(editor); mac.bring(back)
        precondition(mac.selects == 1, "Only once for each request")
      }
    }
    // A source chosen while waiting stays, also after coming back.
    let (mac, selection) = make(editor)
    selection.request()
    mac.current = "Pinyin"
    mac.bring(guide)
    mac.current = "ABC"
    mac.bring(editor); mac.bring(guide)
    precondition(mac.selects == 0 && mac.watchers.isEmpty)
  }

  private static func dictionaryWhileAsking() async {
    let url = URL(fileURLWithPath: "/nonexistent/Momonga.app")
    /// A dictionary that finishes when the test says so.
    final class Gate {
      var started = 0, finished = 0
      var open = false
      func build() async {
        started += 1
        while !open { try? await Task.sleep(for: .milliseconds(1)) }
        finished += 1
      }
    }
    func settle(_ until: @MainActor () -> Bool) async {
      for _ in 0..<2000 where !until() { try? await Task.sleep(for: .milliseconds(1)) }
    }

    // Allowed before the dictionary is done: still "enabling", nothing selected, 继续 not offered.
    var selections = 0, resumed = 0, enabled = false
    let gate = Gate()
    let setup = InputMethodSetup(select: { selections += 1 })
    let state: @MainActor () -> InputMethodSetup.State = { enabled ? .ready : .installedDisabled }
    let allowed = setup.start(state: state, prepare: { url }, dictionary: { _ in await gate.build() }, enable: { _, sent in
      sent()
      precondition(gate.finished == 0, "The request doesn't wait for the dictionary")
      enabled = true
      return .enabled
    }, resume: { resumed += 1 })
    await settle { setup.phase == .preparing && enabled }
    precondition(setup.phase == .preparing && setup.busy && selections == 0 && resumed == 0)
    precondition(GuideEnableState.current(setup.phase, enabled: false) == .working, "继续 waits for the dictionary")
    setup.refresh(state: state)
    precondition(setup.reconcile(state: state) == nil && setup.phase == .preparing && selections == 0,
                 "A system notification doesn't select 小飞鼠 early")
    gate.open = true
    await allowed?.value
    precondition(setup.phase == .ready && selections == 1 && resumed == 1 && gate.started == 1 && gate.finished == 1)

    // Refused or not answered in time: the dictionary goes on; a late 允许 selects only after it.
    for outcome in [InputMethodActivation.Outcome.rejected, .pending] {
      var picked = 0
      enabled = false
      let slow = Gate()
      let later = InputMethodSetup(select: { picked += 1 })
      await later.start(state: state, prepare: { url }, dictionary: { _ in await slow.build() },
                        enable: { _, sent in sent(); return outcome }, resume: {})?.value
      // This stand-in answers at once, so the dictionary's task may only be about to begin.
      await settle { slow.started == 1 }
      precondition(later.phase == (outcome == .rejected ? .rejected : .pending) && slow.started == 1 && slow.finished == 0)
      enabled = true
      later.refresh(state: state)
      precondition(later.phase == .preparing && picked == 0, "\(outcome): allowed late, still building")
      slow.open = true
      await settle { later.phase == .ready }
      precondition(later.phase == .ready && picked == 1 && slow.started == 1 && slow.finished == 1, "\(outcome)")
    }

    // A failed dictionary doesn't hold up 小飞鼠: it starts with what is there, the 词库 step goes on.
    var failedPicks = 0
    enabled = false
    let failed = InputMethodSetup(select: { failedPicks += 1 })
    await failed.start(state: state, prepare: { url }, dictionary: { _ in }, enable: { _, sent in
      sent(); enabled = true; return .enabled
    }, resume: {})?.value
    precondition(failed.phase == .ready && failedPicks == 1)

    // A retry (or a closed guide) doesn't cut the dictionary off or start a second one.
    var retryPicks = 0
    enabled = false
    let kept = Gate()
    let retried = InputMethodSetup(select: { retryPicks += 1 })
    await retried.start(state: state, prepare: { url }, dictionary: { _ in await kept.build() },
                        enable: { _, sent in sent(); return .pending }, resume: {})?.value
    let again = retried.start(retry: true, state: state, prepare: { url }, dictionary: { _ in await kept.build() },
                              enable: { _, sent in sent(); enabled = true; return .enabled }, resume: {})
    await settle { retried.phase == .preparing && enabled && kept.started == 1 }
    precondition(retried.phase == .preparing && retryPicks == 0 && kept.started == 1)
    kept.open = true
    await again?.value
    precondition(retried.phase == .ready && retryPicks == 1 && kept.started == 1 && kept.finished == 1)

    // Reopening quits the app: it waits for the dictionary first.
    enabled = false
    let cut = Gate()
    let reopening = InputMethodSetup()
    var reopenedAfter: Int?
    let reopen = reopening.start(state: state, prepare: { url }, dictionary: { _ in await cut.build() },
                                 enable: { _, _ in .outdated }, reopen: { reopenedAfter = cut.finished }, resume: {})
    await settle { reopening.phase == .reopening }
    precondition(reopenedAfter == nil)
    cut.open = true
    await reopen?.value
    precondition(reopenedAfter == 1)
    // If macOS starts 小飞鼠 meanwhile, it reads whole files only: each one is replaced in one step.
    let fm = FileManager.default
    let work = fm.temporaryDirectory.appendingPathComponent("move-build-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: work) }
    let built = work.appendingPathComponent("deployed/build"), live = work.appendingPathComponent("Rime/build")
    try! fm.createDirectory(at: built.appendingPathComponent("opencc"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: live, withIntermediateDirectories: true)
    try! Data("new table".utf8).write(to: built.appendingPathComponent("wanxiang.table.bin"))
    try! Data("new map".utf8).write(to: built.appendingPathComponent("opencc/map.ocd2"))
    try! Data("old table".utf8).write(to: live.appendingPathComponent("wanxiang.table.bin"))
    let reader = try! FileHandle(forReadingFrom: live.appendingPathComponent("wanxiang.table.bin"))
    try! WanxiangUpdateManager.moveBuild(built, into: live)
    precondition(reader.readDataToEndOfFile() == Data("old table".utf8), "A reader keeps the whole old file")
    try? reader.close()
    precondition((try? Data(contentsOf: live.appendingPathComponent("wanxiang.table.bin"))) == Data("new table".utf8))
    precondition((try? Data(contentsOf: live.appendingPathComponent("opencc/map.ocd2"))) == Data("new map".utf8))
    precondition(!fm.fileExists(atPath: built.appendingPathComponent("wanxiang.table.bin").path))
    print("Setup: the first dictionary builds while macOS asks; 小飞鼠 is selected only once it is built passed")
  }

  private static func switchLine() async {
    let lifecycle = AppLifecycle.shared
    let setup = InputMethodSetup.shared
    let savedShortcut = lifecycle.switchShortcut
    let savedLanguage: AppLanguage = L10n.shared.isEnglish ? .en : .zhHans
    defer {
      lifecycle.refreshSwitchShortcut { savedShortcut }
      L10n.shared.apply(preference: savedLanguage)
    }
    precondition(setup.phase == .idle)
    var on = false
    await setup.start(state: { on ? .ready : .installedDisabled }, prepare: { URL(fileURLWithPath: "/nonexistent/Momonga.app") },
                      enable: { _, sent in
                        sent()
                        on = true
                        return .enabled
                      }, resume: {})?.value
    precondition(setup.phase == .ready && GuideEnableState.current(setup.phase, enabled: true) == .ready)
    // The 输入 page's status card shows the line in place of a detail, with nothing to do.
    let status = InputMethodPage.Status(install: .ready, phase: setup.phase)
    precondition(status.showsShortcut && status.detail == nil && status.actionTitle == nil)
    L10n.shared.apply(preference: .zhHans)
    lifecycle.refreshSwitchShortcut { SwitchShortcut(keys: ["⌃空格"], globe: true) }
    precondition(lifecycle.switchShortcut.description == "按 ⌃空格 或 🌐 切换输入法。")
    precondition(SwitchShortcut(keys: ["⌃空格"], globe: false).description == "按 ⌃空格 切换输入法。")
    precondition(SwitchShortcut(keys: [], globe: false).description == "点菜单栏里的输入法图标即可切换输入法。")
    for language: AppLanguage in [.zhHans, .en] {
      L10n.shared.apply(preference: language)
      for shortcut in [SwitchShortcut(keys: [L("⌃空格", "⌃Space")], globe: false), SwitchShortcut(keys: [L("⌃空格", "⌃Space")], globe: true),
                       SwitchShortcut(keys: [], globe: true), SwitchShortcut(keys: [], globe: false)] {
        let line = shortcut.description
        precondition(!line.contains("重启") && !line.localizedCaseInsensitiveContains("restart") && !line.contains("\n"))
      }
    }
    // Back to idle for the checks that follow.
    setup.refresh(state: { .installedDisabled })
    precondition(setup.phase == .idle)
    print("Switch line: this Mac's shortcut as soon as 小飞鼠 is enabled, never a restart")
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
      // 拼音方式, 繁体字 and 全角字符 count too.
      var chosen = c.rimeDraft
      chosen.pinyinLayout = .flypy
      chosen.traditional = true
      chosen.fullShape = true
      let picked = await config.save(chosen)
      c.refreshSystemStatus()
      precondition(picked == .applied && c.rimeDraft.pinyinLayout == .flypy && c.rimeDraft.traditional && !c.isInputMethodAtDefault)
      precondition(c.rimeDraft.fullShape)
      // An edit still waiting to be saved gives way to the reset.
      c.rimeDraft.asciiPunctuation.toggle()
      let ok = await c.resetInputMethodToDefaults()
      let reset = c.rimeDraft
      precondition(ok && c.isInputMethodAtDefault && !c.isBusyForRestart && config.loadSnapshot() == reset)
      precondition([reset.shiftLAction, reset.shiftRAction, reset.capsLockAction] == [.commitCode, .commitCode, .commitCode])
      precondition(reset.emojiEnabled && !reset.asciiPunctuation && (scheme == .ice || reset.backtickMiddleDot))
      precondition(reset.pinyinLayout == .full && !reset.traditional && !reset.fullShape)
      let schemeFile = rime.appendingPathComponent(scheme.id + ".custom.yaml")
      let shape = RimePatchText.values(in: try String(contentsOf: schemeFile, encoding: .utf8))
      precondition(shape[RimeConfigManager.fullShapeKey(.scheme(scheme))] == "0")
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
      // One form of the model: Core ML's archive with a Neural Engine, the gguf without one.
      offline.neuralEngine = !cancel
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
      // 长句增强 is one file, on Apple silicon only.
      let files = LanguageModel.available ? 1 : 0
      precondition(downloads == (cancel ? 1 : 1 + files) && !restored.pendingGrammar)
      precondition(!WanxiangUpdateManager(root: root, offline: offline).pendingGrammar)
      precondition(Set(offline.kept) == (LanguageModel.available ? [cancel ? "gpt2.gguf" : "gpt2-ane-v1.zip"] : []), "\(offline.kept)")
    }
    try await boostAfterUpdate(home)
    try await iceBoost(home)
    print("Setup: cancellation failures visible, grammar retry independent of the scheme")
  }

  /// V2.1-ICE-3: 长句增强 is one setting for both 词库. Turned on with 雾凇 chosen, its model downloads
  /// after 雾凇 is in, and 雾凇 stays in use; the CPU's form, asked for on 雾凇, doesn't switch to
  /// 万象; the model's update (damaged files) is in the update list with 雾凇 in use.
  private static func iceBoost(_ home: URL) async throws {
    let fm = FileManager.default
    let root = home.appendingPathComponent("ice-boost")
    let offline = WanxiangUpdateManager.OfflineUpdates()
    offline.startsWithWanxiang = false
    offline.neuralEngine = true
    let manager = WanxiangUpdateManager(root: root, offline: offline)
    await manager.useScheme(.ice, includeGrammar: true)?.value
    precondition(manager.activeScheme == .ice && manager.boostScheme == .ice && manager.pendingScheme == nil)
    precondition(!manager.pendingGrammar && !manager.wanxiangInstalled)
    precondition(offline.kept == (LanguageModel.available ? ["gpt2-ane-v1.zip"] : []), "\(offline.kept)")
    // Damaged files: the update is listed, and the row's download stays with 雾凇.
    guard LanguageModel.available else { return }
    for file in LanguageModel.neuralEngineFiles {
      let url = root.appendingPathComponent(file.path)
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      precondition(fm.createFile(atPath: url.path, contents: nil))
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(file.size))
      try handle.close()
    }
    try Data("failed neural-engine damaged\n".utf8).write(to: root.appendingPathComponent(LanguageModel.statusPath))
    manager.refreshLanguageModel()
    precondition(manager.modelUpdate == .neuralEngine && manager.availableUpdateKinds.contains(.wanxiangGrammar))
    precondition(!manager.availableUpdateKinds.contains(.wanxiangSchema) && !manager.availableUpdateKinds.contains(.wanxiangDicts))
    try Data("failed neural-engine unsupported\nno Neural Engine in Core ML's devices\n".utf8)
      .write(to: root.appendingPathComponent(LanguageModel.statusPath))
    manager.refreshLanguageModel()
    precondition(manager.neuralEngineUnsupported)
    offline.kept = []
    await manager.useCPUModel()?.value
    precondition(manager.activeScheme == .ice && !manager.wanxiangInstalled && offline.kept == ["gpt2.gguf"], "\(offline.kept)")
    manager.forgetBoost()
    // V2.1-ICE-2: removing 万象 leaves 长句增强 as it was: waiting for its model,
    // what was downloaded of it, and the choice of the CPU's form, also for the app's next start.
    let removed = home.appendingPathComponent("ice-boost-removed")
    let part = removed.appendingPathComponent("GrammarDownloads/gpt2.gguf")
    try fm.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("part".utf8).write(to: part)
    try Data(#"{"boostWanted": true, "cpuModel": true}"#.utf8).write(to: removed.appendingPathComponent("meta.json"))
    let remover = WanxiangUpdateManager(root: removed, offline: WanxiangUpdateManager.OfflineUpdates())
    precondition(remover.boostWanted && remover.cpuChosen)
    remover.forgetRemoved(.wanxiang)
    let reopened = WanxiangUpdateManager(root: removed, offline: WanxiangUpdateManager.OfflineUpdates())
    precondition(remover.boostWanted && remover.cpuChosen)
    precondition(reopened.boostWanted && reopened.cpuChosen && fm.fileExists(atPath: part.path))
    print("长句增强 with 雾凇: turned on after 雾凇, its update listed, the CPU's form without switching, kept when 万象 goes")
  }
  /// From 2.0: the grammar Momonga installed goes at the first start, off in 万象's patch first, and
  /// 长句增强 stays on asking for the model this Mac wants, in its row and the update list, without
  /// downloading by itself. A grammar Momonga didn't install stays. Then the plugin's word decides
  /// what the row offers, and the CPU's form downloads only when asked for.
  private static func boostAfterUpdate(_ home: URL) async throws {
    let fm = FileManager.default
    func sparse(_ url: URL, _ size: Int64) throws {
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      precondition(fm.createFile(atPath: url.path, contents: nil))
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(size))
      try handle.close()
    }
    for engine in [true, false] {
      let root = home.appendingPathComponent("boost-after-update-\(engine)")
      try fm.createDirectory(at: root, withIntermediateDirectories: true)
      let gram = root.appendingPathComponent(WanxiangInstall.grammarName)
      let custom = root.appendingPathComponent("wanxiang.custom.yaml")
      try Data("grammar".utf8).write(to: gram)
      try Data("patch:\n  switches/@3/reset: 0\n".utf8).write(to: custom)
      // As 2.0 left it: Momonga installed the grammar.
      try Data(#"{"grammarAssetUpdatedAt": 0}"#.utf8).write(to: root.appendingPathComponent("meta.json"))
      let offline = WanxiangUpdateManager.OfflineUpdates()
      offline.neuralEngine = engine
      var downloads = 0
      offline.download = { _ in downloads += 1 }
      let manager = WanxiangUpdateManager(root: root, offline: offline)
      precondition(!manager.boostOn && !manager.availableUpdateKinds.contains(.wanxiangGrammar))
      await manager.retireOldGrammar()
      let patch = try String(contentsOf: custom, encoding: .utf8)
      precondition(!fm.fileExists(atPath: gram.path) && patch.contains("grammar/language: null") && patch.contains("switches/@3/reset: 0"))
      let wanted: LanguageModel.Form? = LanguageModel.available ? engine ? .neuralEngine : .cpu : nil
      for state in [manager, WanxiangUpdateManager(root: root, offline: offline)] {
        precondition(state.boostOn == LanguageModel.available && state.boostWanted == LanguageModel.available)
        precondition(state.wantedForm == wanted && state.modelUpdate == wanted)
        precondition(state.availableUpdateKinds.contains(.wanxiangGrammar) == LanguageModel.available)
        precondition(state.modelUpdateBytes == wanted.map(LanguageModel.downloadSize) ?? 0)
      }
      // Once only: a grammar there now isn't one Momonga knows it installed.
      try Data("grammar".utf8).write(to: gram)
      await WanxiangUpdateManager(root: root, offline: offline).retireOldGrammar()
      precondition(fm.fileExists(atPath: gram.path) && downloads == 0 && offline.kept.isEmpty)
      manager.forgetBoost()
      precondition(!manager.boostOn && manager.modelUpdate == nil && !manager.availableUpdateKinds.contains(.wanxiangGrammar))
      precondition(!WanxiangUpdateManager(root: root, offline: offline).boostWanted)
    }
    guard LanguageModel.available else { return }
    let root = home.appendingPathComponent("boost-status")
    for file in LanguageModel.neuralEngineFiles { try sparse(root.appendingPathComponent(file.path), file.size) }
    let offline = WanxiangUpdateManager.OfflineUpdates()
    let manager = WanxiangUpdateManager(root: root, offline: offline)
    manager.refreshLanguageModel()
    precondition(manager.modelForms == [.neuralEngine] && manager.boostOn && manager.modelUpdate == nil && !manager.neuralEngineUnsupported)
    let status = root.appendingPathComponent(LanguageModel.statusPath)
    try Data("running neural-engine\n".utf8).write(to: status)
    manager.refreshLanguageModel()
    precondition(manager.modelStatus?.running == true && manager.modelUpdate == nil)
    // Damaged: the same form again, in the row and the update list.
    try Data("failed neural-engine damaged\n".utf8).write(to: status)
    manager.refreshLanguageModel()
    precondition(manager.modelUpdate == .neuralEngine && manager.availableUpdateKinds.contains(.wanxiangGrammar))
    // Can't run on the Neural Engine: the CPU's form is offered, never fetched by itself.
    try Data("failed neural-engine unsupported\nno Neural Engine in Core ML's devices\n".utf8).write(to: status)
    manager.refreshLanguageModel()
    precondition(manager.neuralEngineUnsupported && manager.modelUpdate == nil && offline.kept.isEmpty)
    await manager.useCPUModel()?.value
    precondition(offline.kept == ["gpt2.gguf"] && manager.wantedForm == .cpu && !manager.neuralEngineUnsupported)
    precondition(WanxiangUpdateManager(root: root, offline: offline).cpuChosen)
    manager.forgetBoost()
    precondition(manager.wantedForm == .neuralEngine && !WanxiangUpdateManager(root: root, offline: offline).cpuChosen)
    print("长句增强: 2.0's grammar retired once, one form of the model, the plugin's status")
  }

  /// V2-203-2: deleted and installed again, 小飞鼠 was "enabled" by macOS's old record and missing
  /// from the input menu. Setup now waits until the user removed that record, then asks macOS.
  private static func leftoverRecord() async {
    let url = URL(fileURLWithPath: "/nonexistent/Momonga.app")
    for scenario in ["clean", "leftover", "late", "already installed", "not in the menu"] {
      var noted = false, installed = scenario == "already installed" || scenario == "not in the menu"
      var on = scenario != "clean", visible = scenario != "late"
      var requests = 0, selections = 0, checks = 0, opened = 0
      weak var watched: InputMethodSetup?
      let record = InputMethodLeftover(noted: { noted }, note: { noted = $0 }, enabled: {
        checks += 1
        if watched?.phase == .leftover, checks > 5 { on = false }
        return on && visible
      }, interval: .zero)
      let setup = InputMethodSetup(leftover: record, select: { selections += 1 })
      watched = setup
      let state: @MainActor () -> InputMethodSetup.State = { !installed ? .notInstalled : on ? .ready : .installedDisabled }
      let begin: @MainActor (InputMethodSetup) -> Task<Void, Never>? = { setup in
        setup.start(retry: true, state: state, prepare: { installed = true; return url }, dictionary: { _ in }, enable: { _, sent in
          visible = true
          if on { return .enabled }
          sent()
          precondition(!noted && setup.phase == .awaiting)
          requests += 1
          on = true
          return .enabled
        }, resume: {})
      }
      if scenario == "not in the menu" {
        setup.refresh(state: state)
        await begin(setup)?.value
        precondition(setup.phase == .ready && requests == 0 && selections == 1)
        await setup.startOver(begin)?.value
      } else {
        await begin(setup)?.value
      }
      precondition(setup.phase == .ready && !noted, scenario)
      precondition(requests == (scenario == "already installed" ? 0 : 1), scenario)
      precondition(selections == (scenario == "not in the menu" ? 2 : 1), scenario)
      // Quit while the old record is there: the next launch says so and never calls it ready.
      noted = true
      let relaunched = InputMethodSetup(leftover: record)
      relaunched.refresh(state: state)
      precondition(relaunched.phase == .leftover && relaunched.phase.canRetry && !relaunched.busy)
      var starts = 0
      relaunched.removeInSettings(open: { opened += 1 }, start: { _ in starts += 1 })
      precondition(opened == 1 && starts == 1)
    }
    print("Setup leftover: clean, old record, late record, update, missing from the menu and relaunch passed")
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
    // 长句增强's files are pinned, so there's nothing to check for them.
    let sources: [CloudUpdateKind] = [.momongaApp, .wanxiangSchema, .wanxiangDicts]
    let events = WanxiangUpdateManager.OfflineUpdates()
    let manager = WanxiangUpdateManager(root: root, offline: events)
    await manager.checkAll()
    precondition(manager.lastCheckedAt != nil && manager.checkError == nil && manager.remoteMomongaRelease != nil)
    precondition(manager.lastSuccess(for: .wanxiangGrammar) == nil)
    for mask in 1..<8 {
      let previous = manager.lastCheckedAt
      let dates = sources.map(manager.lastSuccess)
      events.failedChecks = Set(sources.enumerated().compactMap { (mask & (1 << $0.offset)) != 0 ? $0.element : nil })
      let silent = mask.isMultiple(of: 2)
      await manager.checkAll(silent: silent)
      // V2-DL-10: the daily check doesn't report 万象's dictionaries (on GitHub) while they don't
      // update by themselves. Checking by hand does.
      let shown = silent ? events.failedChecks.subtracting([.wanxiangDicts]) : events.failedChecks
      let fresh = WanxiangUpdateManager(root: root, offline: events)
      for state in [manager, fresh] {
        precondition(!state.isChecking && Set(state.failedChecks) == shown)
        precondition(shown.isEmpty ? state.checkError == nil && state.lastCheckedAt != previous
                                   : state.checkError != nil && state.lastCheckedAt == previous)
        for (index, source) in sources.enumerated() where events.failedChecks.contains(source) {
          precondition(state.lastSuccess(for: source) == dates[index] && !state.availableUpdateKinds.contains(source))
          precondition(!shown.contains(source) || state.checkError!.contains(source.title))
        }
        precondition(shown.contains(.wanxiangDicts) || state.checkError?.contains(CloudUpdateKind.wanxiangDicts.title) != true)
      }
    }
    events.failedChecks = [.wanxiangDicts]
    events.settings.autoUpdateWanxiangDicts = true
    await manager.checkAll(silent: true)
    precondition(manager.failedChecks == [.wanxiangDicts] && manager.checkError != nil)
    events.settings.autoUpdateWanxiangDicts = false
    await manager.checkAll(silent: true)
    precondition(manager.failedChecks.isEmpty && manager.checkError == nil)
    events.failedChecks.removeAll()
    await manager.checkAll(silent: true)
    precondition(manager.failedChecks.isEmpty && manager.checkError == nil)
    precondition(sources.allSatisfy { manager.lastSuccess(for: $0) == manager.lastCheckedAt })
  }
}
