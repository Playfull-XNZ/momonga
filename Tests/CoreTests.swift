import Carbon
import Darwin
import Foundation
import os

final class Sink: ASRSession {
  var onPartialText: ((String) -> Void)?
  var chunks = [Data]()
  func start() async throws {}
  func sendAudioChunk(_ pcm16kMono: Data) { chunks.append(pcm16kMono) }
  func finish(finalChunk: Data) async throws -> ASRResult { ASRResult(text: "") }
  func cancel() {}
}

@main
enum CoreTests {
  @MainActor static func main() async throws {
    if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--lock-probe" {
      try DeploymentProperties.increment(URL(fileURLWithPath: CommandLine.arguments[2]))
      return
    }
    setbuf(stdout, nil)
    if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" {
      DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
        let trace = FileManager.default.temporaryDirectory.appendingPathComponent("timeout.sample")
        let sampler = Process()
        sampler.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sampler.arguments = [String(getpid()), "1", "-file", trace.path]
        if (try? sampler.run()) != nil {
          sampler.waitUntilExit()
          if let text = try? String(contentsOf: trace, encoding: .utf8),
             let start = text.range(of: "Call graph:") {
            print(text[start.lowerBound...].split(separator: "\n").prefix(120).joined(separator: "\n"))
          }
        }
        fatalError("Core tests did not finish within two minutes")
      }
    }
    if CommandLine.arguments.last == "--preview" {
      UIProperties.runPreview()
      return
    }
    print("Core: shortcuts and providers")
    HotKeyManagerTests.run()
    try verifyShortcutSettings()
    verifyShortcutSessions()
    verifyRestoreDefault()
    print("Multiple shortcut registration, migration, conflicts and overlapping presses passed")
    try await ProviderTests.run()
    try await LearnedTermsTests.run()
    try await KeptRecordingTests.run()
    print("Provider, credential, final result and shortcut tests passed")
    verifyAudio()
    print("Audio ordering, early release and overflow tests passed")
    let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try ProfileFilesTests.run()
    try ProfileMergeTests.run()
    try ProfilePreferencesTests.run()
    try ProfileSyncTests.run()
    try await verifyProfileService(home)
    print("Cloud Sync: file safety, preference scope, offline merge and conflict resolution passed")
    try await InputIconInstallerTests.run()
    try await DiagnosticsTests.run(home: home)
    try await DeveloperArchiveTests.run(home: home)
    try TypingStatsTests.run(home: home)
    try await CorrectedWordsTests.run(home: home)
    try await DeploymentProperties.run(home: home)
    try await InputMethodStartupProperties.run()
    try await SchemeArchiveCacheProperties.run(home: home)
    try await PinyinPackageDownloadsProperties.run(home: home)
    try await SetupProperties.run(home: home)
    try await Properties.run(home: home)
    await UIProperties.run()
    await verifyDictationPreview(home)
    print("Core: live appearance settings")
    try await verifyAppearanceEdits(home)
    try await verifyRime(home)
    try await verifyDataSafety(home)
    try await verifyBackup(home)
    try await verifyTrustedUpdateSwap(home)
    verifyOnboardingGuide()
    print("Rime configuration, rollback, backup, swap and onboarding tests passed")
  }

  @MainActor private static func verifyDictationPreview(_ home: URL) async {
    let frames = CandidatePreview.frames
    precondition(frames.count == 10 && CandidatePreview.frameInterval * (frames.count - 1) < .milliseconds(1200))
    let paired = DictationDemo()
    let counts = DictationDemo.partials.count
    let timing = CandidatePreview.pairedFrames
    precondition(CandidatePreview.endHold == .seconds(15))
    precondition(timing.first?.offset == .zero && timing.last?.offset == .milliseconds(1035))
    for _ in 0..<2 {
      var keys: [Int] = [], words: [Int] = []
      for frame in timing {
        let text = frames[frame.key]
        if keys.last != frame.key {
          precondition(frame.offset == CandidatePreview.frameInterval * frame.key)
          keys.append(frame.key)
        }
        if words.last != frame.speech {
          precondition(frame.offset == .milliseconds(1035) * frame.speech / counts)
          words.append(frame.speech)
          paired.show(step: frame.speech)
        }
        if frame.offset == .zero { precondition(paired.partial.isEmpty && paired.elapsed == 0) }
        precondition(text.filter { $0 != " " } == String("xiaofeishu".prefix(frame.key + 1)) && text.last != " ")
        precondition(paired.playing == (text != "xiao fei shu"))
        precondition((paired.partial == DictationDemo.text) == !paired.playing)
      }
      precondition(keys == Array(frames.indices) && words == Array(0...counts))
      precondition(paired.elapsed == DictationDemo.seconds)
    }
    let demo = DictationDemo()
    precondition(demo.step == 0 && demo.elapsed == 0 && demo.partial.isEmpty)
    let readme = try! String(contentsOfFile: "README.md", encoding: .utf8)
    precondition(readme.contains(DictationDemo.text))
    for (index, part) in DictationDemo.partials.enumerated() {
      precondition(DictationDemo.text.hasPrefix(part) && part.last != " ")
      if index > 0 { precondition(part.count > DictationDemo.partials[index - 1].count) }
    }
    let root = home.appendingPathComponent("preview")
    let manager = RimeConfigManager(home: root, request: { preconditionFailure("Preview triggered deployment") })
    let ready = IMKPrepareResult.fixture(ok: true, previous: nil, deferred: false)
    let cases: [(Bool, IMKPrepareResult?, IMKReply)] = [
      (false, ready, IMKReply()), (true, nil, IMKReply()),
      (true, .fixture(ok: true, previous: nil), IMKReply()),
      (true, .fixture(ok: false, previous: nil), IMKReply()),
      (true, ready, IMKReply()), (true, ready, IMKReply(reason: "preview_deferred")),
      (true, ready, IMKReply(reason: "preview_skipped")), (true, ready, .failure("bridge_timeout")),
      (true, ready, .failure("focus_changed")), (true, ready, .failure("secure_input"))
    ]
    for (inline, prep, reply) in cases {
      let center = NotificationCenter()
      var sent = [IMKRequest]()
      let bridge = IMKBridgeClient(testExchange: { request in
        if request.operation == .restore { return IMKReply() }
        precondition(request.operation == .preview)
        let copy = try! JSONDecoder().decode(IMKRequest.self, from: JSONEncoder().encode(request))
        precondition(copy.previewID.lossToken == request.previewID.lossToken)
        sent.append(request)
        return sent.count == 1 ? reply : IMKReply()
      })
      let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, testCenter: center)
      let (vm, submit) = coordinator.testBeginPreview(prep, inline: inline)
      guard case .recording(_, true, let start) = vm.state else { preconditionFailure() }
      func expect(_ text: String) {
        precondition(vm.state == .recording(partialText: text, isHandsFreeLocked: true, startedAt: start))
      }
      func lose(_ id: IMKRequest.PreviewID) { center.post(name: IMKRequest.previewLost, object: id.lossToken) }
      let cursor = inline && prep?.ok == true && prep?.deferred == false
      submit("自从", 1)
      expect(cursor ? "" : "自从")
      await bridge.testPreviewTask?.value
      precondition(sent.map(\.text) == (cursor ? ["自从"] : []))
      if reply.reason == "secure_input" {
        guard case .fallback = vm.state else { preconditionFailure("Expected secure input protection") }
        let protected = vm.state
        submit("late", 2)
        precondition(vm.state == protected)
        continue
      }
      if cursor && reply.reason.isEmpty {
        expect("")
        submit("自从", 2)
        precondition(bridge.testPreviewTask == nil)
        lose(IMKRequest(operation: .preview, session: UUID()).previewID)
        expect("")
        lose(sent[0].previewID)  // Click outside the editor without speaking another word.
      }
      expect("自从")
      submit(DictationDemo.text, 4)
      submit("late", 3)
      expect(DictationDemo.text)
      await bridge.testPreviewTask?.value
      if cursor && reply.ok {
        precondition(sent.count == 2)
        lose(sent[0].previewID) // Replaced or already consumed.
        expect("")
        precondition(bridge.updateMarkedText("final", prep: ready, onlyIfVisible: true))
        lose(sent[1].previewID)
        await bridge.testPreviewTask?.value
        precondition(sent.count == 2 && !bridge.updateMarkedText("late", prep: ready, onlyIfVisible: true))
      } else {
        precondition(sent.count == (cursor ? 1 : 0))
      }
      expect(DictationDemo.text)
      _ = coordinator.testBeginPreview(nil, inline: false)
      submit("previous session", 5)
      guard case .recording("", true, _) = vm.state else { preconditionFailure("Replayed a stale transcript") }
    }

    // The overlay keeps the draft until the editor confirms the mark.
    for deferred in [false, true] {
      var writes = [String]()
      let input = IMKBridgeClient(testExchange: { request in
        if request.operation == .restore { return IMKReply() }
        precondition(request.operation == .preview)
        writes.append(request.text)
        return IMKReply(reason: deferred ? "preview_deferred" : "")
      })
      let owner = DictationCoordinator(testRimeConfig: manager, testBridge: input)
      let (hud, update) = owner.testBeginPreview(ready, inline: true)
      update("草稿", 1)
      update("草稿", 2)
      await input.testPreviewTask?.value
      guard case .recording(let shown, _, _) = hud.state else { preconditionFailure() }
      precondition(shown == (deferred ? "草稿" : "") && writes == ["草稿"])
    }

    // A loss notification can beat the success reply for the very same mark.
    let center = NotificationCenter()
    let bridge = IMKBridgeClient(testExchange: { request in
      center.post(name: IMKRequest.previewLost, object: request.previewID.lossToken)
      return IMKReply()
    })
    let coordinator = DictationCoordinator(testRimeConfig: manager, testBridge: bridge, testCenter: center)
    let (vm, submit) = coordinator.testBeginPreview(ready, inline: true)
    submit("draft", 1)
    await bridge.testPreviewTask?.value
    guard case .recording("draft", true, _) = vm.state else { preconditionFailure("Lost the preview") }
    print("Dictation: demo, live overlay, deferred and failed cursor previews, secure input and stale updates passed")
  }

  @MainActor private static func verifyAppearanceEdits(_ home: URL) async throws {
    let root = home.appendingPathComponent("appearance-edits")
    let file = CandidateAppearance.url(in: root)
    let manager = RimeConfigManager(home: root, request: { preconditionFailure("Appearance triggered deployment") })
    let settings = DictationCoordinator(testRimeConfig: manager)
    let initial = settings.rimeSnapshot
    for width in 240...600 { settings.rimeDraft.appearance.capsuleWidth = width }
    precondition(!settings.isRimeDraftDirty && settings.isBusyForRestart)
    precondition(!FileManager.default.fileExists(atPath: file.path))
    for _ in 0..<100 where settings.isBusyForRestart { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!settings.isBusyForRestart && manager.loadSnapshot().appearance.capsuleWidth == 600)
    settings.rimeDraft.appearance.fontPoint = 18
    settings.rimeDraft.appearance.mode = .dark
    settings.rimeDraft.appearance.accent = .yellow
    settings.rimeDraft.appearance.glass = .dense
    settings.rimeDraft.appearance.shape = .rounded
    settings.refreshSystemStatus()
    precondition(!settings.isRimeDraftDirty && manager.loadSnapshot().appearance.fontPoint == 18)
    precondition(settings.testHUDStyle == manager.loadSnapshot().appearance)
    let restarted = DictationCoordinator(testRimeConfig: manager)
    precondition(restarted.testHUDStyle == settings.rimeDraft.appearance)
    settings.rimeDraft.appearance.capsuleWidth = 312
    let reset = await settings.resetAppearanceToDefaults()
    precondition(reset && settings.isAppearanceAtDefault && !settings.isRimeDraftDirty)
    precondition(settings.testHUDStyle == CandidateAppearance())
    settings.rimeDraft.appearance.capsuleWidth = 353
    precondition(settings.flushAppearance() && settings.rimeDraft.appearance.capsuleWidth == 353)
    precondition(manager.loadSnapshot() == settings.rimeDraft && manager.loadSnapshot().target == initial.target)
    precondition(!settings.isBusyForRestart)
    precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Library/Rime").path))

    // A failed atomic write must restore the previously displayed value.
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    settings.rimeDraft.appearance.capsuleWidth = 411
    precondition(!settings.flushAppearance() && settings.storageError != nil)
    precondition(settings.rimeDraft.appearance.capsuleWidth == 353)
    precondition(settings.testHUDStyle == settings.rimeSnapshot.appearance)
    precondition(!settings.isBusyForRestart)
    print("Live appearance edits, reset and failed save recovery passed")
  }

  private static func verifyShortcutSettings() throws {
    let legacy = Data(#"{"hotKey":{"keyCode":63,"carbonModifiers":0},"triggerMode":"toggle"}"#.utf8)
    var settings = try JSONDecoder().decode(AppSettings.self, from: legacy)
    precondition(settings.hotKeys == [.fnSpec] && settings.triggerMode == .toggle)
    // Right ⌥ and right ⌘ from earlier versions load as themselves and follow the trigger mode.
    let right = Data(#"{"hotKey":{"keyCode":61,"carbonModifiers":0},"additionalHotKeys":[{"keyCode":54,"carbonModifiers":0}],"triggerMode":"toggle"}"#.utf8)
    let rightKeys = try JSONDecoder().decode(AppSettings.self, from: right)
    precondition(rightKeys.hotKeys == [.rightOptionSpec, .rightCommandSpec] && rightKeys.triggerMode == .toggle)
    settings.hotKeys = [.rightOptionSpec, .fnSpec, .controlOptionD, .rightCommandSpec, .fnSpec]
    precondition(settings.hotKeys == [.rightOptionSpec, .fnSpec, .controlOptionD, .rightCommandSpec])
    settings.hotKeys.removeFirst()
    precondition(settings.hotKey == .fnSpec)

    // Every kind survives a save, including shapes the recorder refuses now: F5 alone and four keys
    // came from earlier versions, and a saved or imported setting keeps any well-formed shortcut.
    func key(_ code: Int, _ modifiers: Int = 0, fn: Bool = false) -> HotKeySpec {
      HotKeySpec(.key(UInt32(code)), carbonModifiers: UInt32(modifiers), fn: fn)
    }
    let every: [HotKeySpec] = [
      .controlOptionD, .fnSpec, .rightOptionSpec, .rightCommandSpec, HotKeySpec(.modifiers([.leftShift])),
      HotKeySpec(.modifiers([.leftCommand, .leftOption])), HotKeySpec(.modifiers([.fn, .rightControl, .rightShift])),
      key(kVK_ANSI_J, fn: true), key(kVK_Home), key(kVK_F5), key(kVK_ANSI_D, controlKey | optionKey | shiftKey | cmdKey),
      key(kVK_ANSI_A), HotKeySpec(.mouse(3)), HotKeySpec(.mouse(2), carbonModifiers: UInt32(optionKey)),
      HotKeySpec(.mouse(4), fn: true),
    ]
    settings.hotKeys = every
    precondition(settings.hotKeys == every)
    let data = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
    precondition(decoded.hotKeys == every && decoded.triggerMode == settings.triggerMode)
    // Each saved shortcut keeps keyCode and carbonModifiers for earlier versions. The new fields
    // appear only when needed, and a mouse button's key code is none a keyboard sends.
    let saved = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    let entries = [saved["hotKey"] as! [String: Any]] + (saved["additionalHotKeys"] as! [[String: Any]])
    precondition(entries.count == every.count && entries.allSatisfy { $0["keyCode"] is Int && $0["carbonModifiers"] is Int })
    precondition(entries[1].keys.sorted() == ["carbonModifiers", "keyCode"] && entries[1]["keyCode"] as? Int == 63)
    precondition(entries[2]["keyCode"] as? Int == 61 && entries[2]["modifierKeys"] == nil)
    precondition(entries[5]["modifierKeys"] as? [Int] == [58, 55] && entries[5]["keyCode"] as? Int == 58)
    precondition(entries[7]["fn"] as? Bool == true && entries[7]["keyCode"] as? Int == kVK_ANSI_J)
    precondition(entries[12]["mouseButton"] as? Int == 3 && entries[12]["keyCode"] as? Int == 0xFFFF)

    // Shapes no shortcut can have are dropped one by one; the rest stay.
    let broken = Data(#"""
    {"hotKey":{"keyCode":49,"carbonModifiers":4096},"additionalHotKeys":[
      {"keyCode":53,"carbonModifiers":0}, {"keyCode":57,"carbonModifiers":0}, {"keyCode":61,"carbonModifiers":256},
      {"keyCode":200,"carbonModifiers":0}, {"keyCode":12,"carbonModifiers":65535}, {"keyCode":58,"carbonModifiers":0,"modifierKeys":[58,99]},
      {"keyCode":58,"carbonModifiers":0,"modifierKeys":[59,58,56,55]}, {"keyCode":65535,"carbonModifiers":0,"mouseButton":1},
      {"keyCode":65535,"carbonModifiers":0,"mouseButton":3}, {"keyCode":63,"carbonModifiers":0}]}
    """#.utf8)
    let kept = try JSONDecoder().decode(AppSettings.self, from: broken)
    precondition(kept.hotKeys == [key(kVK_Space, controlKey), HotKeySpec(.mouse(3)), .fnSpec], "\(kept.hotKeys)")
    settings.hotKeys = [HotKeySpec(.modifiers([])), key(kVK_Escape), key(kVK_Escape, fn: true), key(kVK_CapsLock, cmdKey)]
    precondition(settings.hotKeys == [.defaultSpec])
    settings.hotKeys = []
    precondition(settings.hotKeys == [.defaultSpec])
    // V2-203-5: a new installation starts with Fn. The old default stays for whoever saved it.
    precondition(HotKeySpec.defaultSpec == .fnSpec && AppSettings().hotKeys == [.fnSpec])
    let before = Data(#"{"hotKey":{"keyCode":2,"carbonModifiers":6144}}"#.utf8)
    let upgraded = try JSONDecoder().decode(AppSettings.self, from: before)
    precondition(upgraded.hotKeys == [.controlOptionD])
  }

  private static func verifyShortcutSessions() {
    var session = DictationShortcutSession.idle
    for mode in TriggerMode.allCases {
      session = .idle
      precondition(session.press(.fnSpec, mode: mode, now: 0) == .start)
      precondition(session.press(.controlOptionD, mode: .toggle, now: 0.01) == .ignore)
      precondition(session.release(.controlOptionD, now: 0.03, hasText: false, cancelled: true) == .ignore)
      precondition(session.release(.controlOptionD, now: 0.04, hasText: true, cancelled: false) == .ignore)
      let action = session.release(.fnSpec, now: 0.2, hasText: false, cancelled: false)
      if mode == .hold {
        precondition(action == .finish)
      } else {
        precondition(action == .lock && session.handsFree)
        precondition(session.press(.controlOptionD, mode: .hold, now: 1) == .finish)
      }
    }
    session = .idle
    precondition(session.press(.rightOptionSpec, mode: .hold, now: 0) == .start)
    precondition(session.release(.rightOptionSpec, now: 0.5, hasText: true, cancelled: true) == .cancel)
    session = .idle
    precondition(session.press(.controlOptionD, mode: .smart, now: 0) == .start)
    precondition(session.release(.controlOptionD, now: 0.4, hasText: false, cancelled: false) == .finish)
  }

  @MainActor private static func verifyRestoreDefault() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = DictationCoordinator(testRimeConfig: RimeConfigManager(home: root, request: { preconditionFailure() }),
                                     testStore: SettingsStore(base: root))
    precondition(owner.setHotKeys([.controlOptionD, .fnSpec, HotKeySpec(.mouse(3))]))
    // 恢复默认 replaces every key with Fn; adding one stays an explicit step.
    precondition(owner.setHotKeys([.defaultSpec]) && owner.settings.hotKeys == [.defaultSpec])
    precondition(owner.setHotKeys(owner.settings.hotKeys + [.rightOptionSpec]))
    precondition(owner.settings.hotKeys == [.defaultSpec, .rightOptionSpec])
    // Duplicates and shapes no shortcut can have change nothing.
    precondition(!owner.setHotKeys([.fnSpec, .fnSpec]) && !owner.setHotKeys([HotKeySpec(.key(UInt32(kVK_Escape)))]))
    precondition(!owner.setHotKeys([]) && owner.settings.hotKeys == [.defaultSpec, .rightOptionSpec])
  }

  private static func verifyAudio() {
    let chunks = (0...100).map { Data(repeating: UInt8($0), count: 6400) }
    for cut in [0, 1, 50, 70, chunks.count] {
      let gate = AudioStreamGate()
      let sink = Sink()
      gate.beginSession()
      chunks.prefix(cut).forEach(gate.ingestChunk)
      gate.setASR(sink)
      precondition(gate.markReadyAndFlush())
      chunks.dropFirst(cut).forEach(gate.ingestChunk)
      let end = gate.stopAndDrainPreBuffer()
      precondition(end.wasReady && !end.overflow && end.queued.isEmpty && sink.chunks == chunks)
    }
    let gate = AudioStreamGate(limit: 6400)
    gate.beginSession()
    gate.ingestChunk(chunks[0])
    gate.ingestChunk(chunks[1])
    precondition(gate.stopAndDrainPreBuffer().overflow)
    gate.beginSession()
    gate.ingestChunk(chunks[2])
    let early = gate.stopAndDrainPreBuffer()
    precondition(!early.wasReady && !early.overflow && early.queued == [chunks[2]])
  }

  private static func verifyRime(_ home: URL) async throws {
    let root = home.appendingPathComponent("Library/Rime")
    let manager = RimeConfigManager(home: home, request: { true })
    let failing = RimeConfigManager(home: home, request: { false })
    let theme = root.appendingPathComponent("squirrel.custom.yaml")
    let schema = root.appendingPathComponent("wanxiang.custom.yaml")
    let main = root.appendingPathComponent("wanxiang.dict.yaml")
    let dict = root.appendingPathComponent("personal.dict.yaml")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var settings = manager.loadSnapshot()
    precondition(settings.appearance == CandidateAppearance())
    let source = "patch:\n  speller/alphabet: 'abc1234567890'\n  recognizer/patterns/wanxiang_reverse: 'custom'\n"
    try Data(source.utf8).write(to: schema)
    settings.appearance.fontPoint = 19
    settings.asciiModeApps = ["org.test.first"]
    precondition(failing.saveAppearance(settings.appearance))
    precondition(!FileManager.default.fileExists(atPath: theme.path))
    let failed = await failing.saveAndReload(settings)
    precondition(!failed && !FileManager.default.fileExists(atPath: theme.path))
    precondition((try? Data(contentsOf: schema)) == Data(source.utf8))
    let ok = await manager.saveAndReload(settings)
    precondition(ok && manager.loadSnapshot().appearance.fontPoint == 19)
    let updated = try String(contentsOf: schema, encoding: .utf8)
    precondition(updated.contains("'abc1234567890'") && updated.contains("'custom'"))
    let good = try Data(contentsOf: theme)
    precondition(!String(decoding: good, as: UTF8.self).contains("style/"))
    settings.asciiModeApps = []
    let removedLast = await manager.saveAndReload(settings)
    precondition(removedLast && (try? String(contentsOf: theme, encoding: .utf8)) == "patch: {}\n")
    settings.asciiModeApps = ["org.test.first"]
    try Data("patch: [\n".utf8).write(to: theme)
    let invalid = await manager.saveAndReload(settings)
    precondition(!invalid)
    try good.write(to: theme)
    // V2-T5-2: installed but not running. Keep the change instead of rolling it
    // back. The input method deploys newer files when it starts.
    let idle = RimeConfigManager(home: home)
    settings.asciiModeApps = ["org.test.idle"]
    let deferred = await idle.save(settings)
    precondition(deferred == .deferred && idle.loadSnapshot().asciiModeApps == ["org.test.idle"])
    // V2-T5-1: an older version could leave a bare "patch:", which is null rather
    // than a map and fails validation. It must not block saving another file, and
    // an edited file keeps a valid map. A replaced key takes its nested value along.
    try Data("patch:\n".utf8).write(to: schema)
    settings.asciiModeApps = ["org.test.bare"]
    let besideBare = await manager.saveAndReload(settings)
    precondition(besideBare && manager.loadSnapshot().asciiModeApps == ["org.test.bare"])
    let emptied = try RimePatchText.applying([("a", nil)], to: "patch:\n  a: 1\n")
    let untouched = try RimePatchText.applying([], to: "patch:\n")
    precondition(emptied == "patch: {}\n" && untouched == "patch: {}\n")
    let nested = try RimePatchText.applying([("'punctuator/half_shape/`'", "'·'")],
                                            to: "patch:\n  'punctuator/half_shape/`':\n    commit: '`'\n\n  other: 1\n")
    precondition(nested == "patch:\n  'punctuator/half_shape/`': '·'\n\n  other: 1\n")
    try Data(updated.utf8).write(to: schema)
    try good.write(to: theme)
    settings.asciiModeApps = ["org.test.first"]
    let base = "---\nname: wanxiang\nimport_tables:\n  - dicts/zi\n..."
    try Data(base.utf8).write(to: main)
    try manager.integratePinyin(at: root, scheme: .wanxiang)
    try manager.integratePinyin(at: root, scheme: .wanxiang)
    let integrated = try String(contentsOf: main, encoding: .utf8)
    precondition(integrated.components(separatedBy: "- personal").count == 2)
    precondition(!integrated.contains("小飞鼠") && !integrated.contains("Momonga"))
    let defaults = try String(contentsOf: dict, encoding: .utf8)
    precondition(defaults.components(separatedBy: "小飞鼠\txiao fei shu\t1000\n").count == 2)
    precondition(defaults.components(separatedBy: "Momonga\tmomonga\t1000\n").count == 2)
    let windows = try PersonalDictionary.integrated(base.replacingOccurrences(of: "\n", with: "\r\n"))
    precondition(windows == integrated.replacingOccurrences(of: "\n", with: "\r\n"))
    let flow = try PersonalDictionary.integrated("---\nname: wanxiang\nimport_tables: [dicts/zi]\n...")
    precondition(flow == "---\nname: wanxiang\nimport_tables: [dicts/zi, personal]\n...")
    let flowAgain = try PersonalDictionary.integrated(flow)
    precondition(flowAgain == flow)
    // Verify Mandarin ü -> v normalization in personal dictionary codes and CRLF asciiModeApps loading.
    let umlautCount = await manager.syncTermsToPersonalDict(["旅游", "绿联", "女士"])
    precondition(umlautCount == .saved(included: 3, skipped: 0, hasScheme: true))
    let umlautDict = try String(contentsOf: dict, encoding: .utf8)
    precondition(umlautDict.contains("旅游\tlv you\t1000\n"))
    precondition(umlautDict.contains("绿联\tlv lian\t1000\n"))
    precondition(umlautDict.contains("女士\tnv shi\t1000\n"))
    let savedThemeBeforeCRLF = try Data(contentsOf: theme)
    try Data("patch:\r\n  app_options/com.apple.Terminal/ascii_mode: true\r\n".utf8).write(to: theme)
    precondition(manager.loadSnapshot().asciiModeApps == ["com.apple.Terminal"])
    try savedThemeBeforeCRLF.write(to: theme)
    let existing = base + "\nMomonga\tmomonga\t400\n"
    let customized = try PersonalDictionary.integrated(existing)
    precondition(customized.contains("Momonga\tmomonga\t400\n") && !customized.contains("Momonga\tmomonga\t1000"))
    let withoutName = AppSettings.defaultPersonalTerms.filter { $0 != "Momonga" }
    let count = await manager.syncTermsToPersonalDict(withoutName)
    precondition(count == .saved(included: withoutName.count, skipped: 0, hasScheme: true))
    try Data(base.utf8).write(to: main)
    try manager.integratePinyin(at: root, scheme: .wanxiang)
    let afterUpdate = try String(contentsOf: dict, encoding: .utf8)
    precondition(!afterUpdate.contains("Momonga") && afterUpdate.contains("小飞鼠"))
    let result = await manager.syncTermsToPersonalDict(AppSettings.defaultPersonalTerms + ["蓝汀测试", "蓝汀测试"])
    precondition(result == .saved(included: AppSettings.defaultPersonalTerms.count + 1, skipped: 1, hasScheme: true))
    let added = try Data(contentsOf: dict)
    let rollback = await failing.syncTermsToPersonalDict([])
    precondition(rollback == .failure && (try? Data(contentsOf: dict)) == added)
    let removed = await manager.syncTermsToPersonalDict([])
    let empty = Data(PersonalDictionary.empty.utf8)
    precondition(removed == .saved(included: 0, skipped: 0, hasScheme: true) && (try? Data(contentsOf: dict)) == empty)
    let none = await manager.syncTermsToPersonalDict(["🙂", "123"])
    let mixed = await manager.syncTermsToPersonalDict(["中文Mac", "test", "🙂", "123", "test", "bad\nrecord"])
    precondition(none == .saved(included: 0, skipped: 2, hasScheme: true))
    precondition(mixed == .saved(included: 2, skipped: 4, hasScheme: true))
    let cleanup = await manager.syncTermsToPersonalDict([])
    precondition(cleanup == removed)
    try manager.integratePinyin(at: root, scheme: .wanxiang)
    precondition((try? Data(contentsOf: dict)) == empty)
    let store = SettingsStore(base: home.appendingPathComponent("Library/Application Support"))
    var saved = AppSettings()
    saved.personalTerms = []
    precondition(store.saveSettings(saved))
    try FileManager.default.removeItem(at: dict)
    try manager.integratePinyin(at: root, scheme: .wanxiang)
    precondition((try? Data(contentsOf: dict)) == empty)
    try added.write(to: home.appendingPathComponent("added.dict.yaml"))
    try Data(contentsOf: dict).write(to: home.appendingPathComponent("removed.dict.yaml"))
    precondition((try? Data(contentsOf: main)) == Data(integrated.utf8))
    try Data(contentsOf: main).write(to: home.appendingPathComponent("integrated.dict.yaml"))

    // An Ice-only installation can add and delete shared terms without seeding Wanxiang.
    let ice = root.appendingPathComponent("momonga_ice.dict.yaml")
    let iceSchema = root.appendingPathComponent("momonga_ice.schema.yaml")
    let iceCustom = root.appendingPathComponent("momonga_ice.custom.yaml")
    let buildDir = root.appendingPathComponent("build")
    try FileManager.default.removeItem(at: main)
    try? FileManager.default.removeItem(at: schema)
    try? FileManager.default.removeItem(at: root.appendingPathComponent("default.custom.yaml"))
    let iceBase = base.replacingOccurrences(of: "name: wanxiang", with: "name: momonga_ice")
    try Data(iceBase.utf8).write(to: ice)
    try Data("schema:\n  schema_id: momonga_ice\n".utf8).write(to: iceSchema)
    try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
    try Data("schema_list:\n  - schema: momonga_ice\nmenu:\n  page_size: 8\nascii_composer:\n  switch_key:\n    Shift_L: commit_code\n".utf8)
      .write(to: buildDir.appendingPathComponent("default.yaml"))
    try Data("schema:\n  schema_id: momonga_ice\n".utf8)
      .write(to: buildDir.appendingPathComponent("momonga_ice.schema.yaml"))
    // Verify Ice-only loadSnapshot reads compiled defaults and writes momonga_ice.custom.yaml without creating wanxiang.custom.yaml.
    var iceSnap = manager.loadSnapshot()
    precondition(iceSnap.shiftLAction == .commitCode)
    iceSnap.emojiEnabled = false
    let savedIce = await manager.saveAndReload(iceSnap)
    precondition(savedIce)
    precondition(FileManager.default.fileExists(atPath: iceCustom.path))
    precondition(!FileManager.default.fileExists(atPath: schema.path))
    let reloadedIce = manager.loadSnapshot()
    precondition(!reloadedIce.emojiEnabled)
    await verifyTypingGuide(home)
    try await verifyInputAutoSave(home)
    try await verifySyncedSaveFailure(home)
    try await verifyNewInstall(home)
    try await verifyCorrection(home)
    try await verifyPinyinLayout(home)
    try await verifyIceLanguageModel(home)
    try await verifyPersonalReadings(home)
    try await verifyImportedWords(home)
    try verifySquirrel(home)

    // Verify 2-space and 4-space schema_list YAML parsing & non-ASCII/multi-byte comments in PinyinScheme.selecting(in:).
    precondition(PinyinScheme.selectedInPatch("patch:\n  schema_list:\n  - schema: momonga_ice\n") == .ice)
    precondition(PinyinScheme.selectedInPatch("patch:\n  schema_list:\n    - schema: wanxiang\n") == .wanxiang)
    precondition(PinyinScheme.selectedInPatch("patch:\n  schema_list:\n    - schema: momonga_ice\n    - schema: wanxiang\n") == nil)
    let nonAsciiComment = "patch:\n    schema_list:\n        - schema: wanxiang  # 万象拼音 🚀\n    menu/page_size: 7\n"
    let switchedNonAscii = try PinyinScheme.ice.selecting(in: nonAsciiComment)
    precondition(switchedNonAscii.contains("        - schema: momonga_ice  # 万象拼音 🚀"))
    let switchedBackNonAscii = try PinyinScheme.wanxiang.selecting(in: switchedNonAscii)
    precondition(switchedBackNonAscii == nonAsciiComment)
    let fourSpaceNoList = "patch:\n    menu/page_size: 7\n"
    let fourSpaceWithList = try PinyinScheme.ice.selecting(in: fourSpaceNoList)
    precondition(fourSpaceWithList.contains("\n    schema_list: [{schema: momonga_ice}]"))

    // Verify 4-space YAML indentation preservation, duplicate key deduplication,
    // double-quoted speller/alphabet backslash unescaping, forward YAML mtime bumping,
    // and reentrant Rime directory locking without self-deadlock.
    let savedThemeBefore4Space = try Data(contentsOf: theme)
    let savedDefaultBefore4Space = try? Data(contentsOf: root.appendingPathComponent("default.custom.yaml"))
    let savedWanxiangBefore4Space = try? Data(contentsOf: schema)
    let fourSpaceTheme = "patch:\n    style/font_point: 15\n    style/font_point: 17\n    app_options/com.apple.Terminal/ascii_mode: true\n"
    let fourSpaceDefault = "patch:\n    menu/page_size: 6\n    ascii_composer/switch_key/Caps_Lock: noop\n"
    let doubleQuotedWx = "patch:\n    speller/alphabet: \"abc123`;/\\\\\"\n"
    try Data(fourSpaceTheme.utf8).write(to: theme)
    try Data(fourSpaceDefault.utf8).write(to: root.appendingPathComponent("default.custom.yaml"))
    try Data(doubleQuotedWx.utf8).write(to: schema)
    try Data("schema_list:\n  - schema: wanxiang\n".utf8).write(to: buildDir.appendingPathComponent("default.yaml"))
    try Data("schema:\n  schema_id: wanxiang\n".utf8).write(to: buildDir.appendingPathComponent("wanxiang.schema.yaml"))
    var fourSpaceSnap = manager.loadSnapshot()
    precondition(fourSpaceSnap.appearance.fontPoint == 19 && fourSpaceSnap.capsLockAction == .noop && fourSpaceSnap.asciiModeApps == ["com.apple.Terminal"])
    fourSpaceSnap.appearance.fontPoint = 20
    fourSpaceSnap.asciiModeApps = ["com.apple.Terminal", "com.apple.Safari"]
    fourSpaceSnap.backtickMiddleDot = true
    let savedFourSpace = await manager.saveAndReload(fourSpaceSnap)
    precondition(savedFourSpace)
    let updatedFourSpaceTheme = try String(contentsOf: theme, encoding: .utf8)
    precondition(updatedFourSpaceTheme.contains("    style/font_point: 15\n    style/font_point: 17"))
    precondition(manager.loadSnapshot().appearance.fontPoint == 19)
    precondition(updatedFourSpaceTheme.contains("    app_options/com.apple.Safari/ascii_mode: true"))
    let updatedDoubleQuotedWx = try String(contentsOf: schema, encoding: .utf8)
    // Backslash must NOT be doubled when converting double-quoted YAML to single-quoted YAML.
    precondition(updatedDoubleQuotedWx.contains("    speller/alphabet: 'abc123;/\\'"))
    precondition(!updatedDoubleQuotedWx.contains("\\\\"))

    // Rapid back-to-back forward YAML writes within the same wall-clock second must strictly increase mtime.
    let mtimeBefore = (try FileManager.default.attributesOfItem(atPath: theme.path)[.modificationDate] as? Date)!
    fourSpaceSnap.asciiModeApps = ["com.apple.Safari"]
    let savedMtimeBump = await manager.saveAndReload(fourSpaceSnap)
    precondition(savedMtimeBump)
    let mtimeAfter = (try FileManager.default.attributesOfItem(atPath: theme.path)[.modificationDate] as? Date)!
    precondition(mtimeAfter.timeIntervalSince1970.rounded(.down) > mtimeBefore.timeIntervalSince1970.rounded(.down))

    // Reentrant Rime directory lock acquires .momonga-rime.lock cleanly without deadlocking.
    let nestedResult = try manager.withRimeDirectoryLock {
      try manager.withRimeDirectoryLock {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(RimeDirectoryLock.lockFilename).path)
      }
    }
    precondition(nestedResult)

    // Restore Ice-only state before continuing existing Ice tests.
    try savedThemeBefore4Space.write(to: theme)
    if let d = savedDefaultBefore4Space {
      try d.write(to: root.appendingPathComponent("default.custom.yaml"))
    } else {
      try? FileManager.default.removeItem(at: root.appendingPathComponent("default.custom.yaml"))
    }
    if let w = savedWanxiangBefore4Space {
      try w.write(to: schema)
    } else {
      try? FileManager.default.removeItem(at: schema)
    }
    try Data("schema_list:\n  - schema: momonga_ice\nmenu:\n  page_size: 8\nascii_composer:\n  switch_key:\n    Shift_L: commit_code\n".utf8)
      .write(to: buildDir.appendingPathComponent("default.yaml"))
    try? FileManager.default.removeItem(at: buildDir.appendingPathComponent("wanxiang.schema.yaml"))

    try manager.integratePinyin(at: root, scheme: .ice)
    let iceAdded = await manager.syncTermsToPersonalDict(["小飞鼠", "Momonga"])
    let text = try String(contentsOf: dict, encoding: .utf8)
    precondition(iceAdded == .saved(included: 2, skipped: 0, hasScheme: true) && text.contains("小飞鼠") && text.contains("Momonga"))
    let iceDeleted = await manager.syncTermsToPersonalDict([])
    precondition(iceDeleted == .saved(included: 0, skipped: 0, hasScheme: true) && (try? Data(contentsOf: dict)) == empty)
    precondition(!FileManager.default.fileExists(atPath: main.path))

    // Verify 长句增强's removal and inactive scheme uninstall preserve personal.dict.yaml and user customizations.
    try Data("schema:\n  schema_id: wanxiang\n".utf8).write(to: root.appendingPathComponent("wanxiang.schema.yaml"))
    try Data("schema_list:\n  - schema: wanxiang\n".utf8).write(to: buildDir.appendingPathComponent("default.yaml"))
    try Data("schema:\n  schema_id: wanxiang\n".utf8).write(to: buildDir.appendingPathComponent("wanxiang.schema.yaml"))
    let fm = FileManager.default
    // 2.0's grammar goes once, off in the patch first; removing 长句增强 takes it only when Momonga installed it.
    let gram = root.appendingPathComponent(WanxiangInstall.grammarName)
    try Data("stub".utf8).write(to: gram)
    try WanxiangInstall.retireGrammar(at: root)
    precondition(!fm.fileExists(atPath: gram.path))
    let afterGrammarRemove = try String(contentsOf: schema, encoding: .utf8)
    precondition(afterGrammarRemove.contains("grammar/language: null"))
    try Data("stub".utf8).write(to: gram)
    try WanxiangInstall.removeBoost(at: root)
    precondition(fm.fileExists(atPath: gram.path))
    try WanxiangInstall.removeBoost(at: root, grammar: true)
    precondition(!fm.fileExists(atPath: gram.path))
    // 长句增强's language model, each form: installing it writes its patch and clears the plugin's
    // status; files of their sizes (sparse here) count as installed. A gguf from 2.1 goes once
    // Core ML's form is in, and the status stays then. Removing 长句增强 takes out the patch, every
    // file of both forms, the status and the folders, and nothing through a linked folder.
    func sparse(_ url: URL, _ size: Int64) throws {
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      precondition(fm.createFile(atPath: url.path, contents: nil))
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(size))
      try handle.close()
    }
    let status = root.appendingPathComponent(LanguageModel.statusPath)
    for form in LanguageModel.Form.allCases {
      let modelStage = home.appendingPathComponent("model-stage-" + form.rawValue)
      try fm.createDirectory(at: modelStage, withIntermediateDirectories: true)
      try sparse(status, 20)
      var withModel = WanxiangInstall(root: root, stage: modelStage)
      for file in LanguageModel.files(form) {
        let source = modelStage.appendingPathComponent(UUID().uuidString)
        try sparse(source, file.size)
        withModel.files[file.path] = source
      }
      withModel.modelForm = form
      var modelUndo = WanxiangInstall.Rollback()
      _ = try withModel.commit(&modelUndo, manager: manager)
      let patched = try String(contentsOf: schema, encoding: .utf8)
      precondition(LanguageModel.installed(at: root) == [form] && !fm.fileExists(atPath: status.path))
      precondition(patched.contains("grammar/language: null"))
      precondition(patched.contains("'engine/filters/@before 00': lm_rerank_filter") == LanguageModel.available)
      precondition(patched.contains("lm_rerank/model: lm_rerank/gpt2.gguf") == LanguageModel.available)
      if form == .neuralEngine {
        try sparse(root.appendingPathComponent(LanguageModel.gguf.path), LanguageModel.gguf.size)
        try sparse(status, 20)
        precondition(LanguageModel.installed(at: root) == [.neuralEngine, .cpu])
        try WanxiangInstall.removeModel(except: .neuralEngine, at: root)
        precondition(LanguageModel.installed(at: root) == [.neuralEngine] && fm.fileExists(atPath: status.path))
      }
      try sparse(status, 20)
      try WanxiangInstall.removeBoost(at: root)
      let unpatched = try String(contentsOf: schema, encoding: .utf8)
      precondition(LanguageModel.installed(at: root).isEmpty && !fm.fileExists(atPath: root.appendingPathComponent("lm_rerank").path))
      precondition(unpatched.contains("grammar/language: null") && !unpatched.contains("lm_rerank"), unpatched)
    }
    let elsewhere = home.appendingPathComponent("model-elsewhere")
    try sparse(elsewhere.appendingPathComponent("gpt2.gguf"), 4)
    try fm.createSymbolicLink(at: root.appendingPathComponent("lm_rerank"), withDestinationURL: elsewhere)
    try WanxiangInstall.removeBoost(at: root)
    precondition(fm.fileExists(atPath: elsewhere.appendingPathComponent("gpt2.gguf").path))
    try fm.removeItem(at: root.appendingPathComponent("lm_rerank"))
    // What the plugin says about the model: these lines and nothing else.
    let statuses: [(String, LanguageModel.Status?)] = [
      ("running neural-engine\n", LanguageModel.Status(form: .neuralEngine, reason: nil, detail: "")),
      ("running cpu", LanguageModel.Status(form: .cpu, reason: nil, detail: "")),
      ("failed neural-engine unsupported\nCore ML: no Neural Engine\n", LanguageModel.Status(form: .neuralEngine, reason: .unsupported, detail: "Core ML: no Neural Engine")),
      ("failed neural-engine damaged\n", LanguageModel.Status(form: .neuralEngine, reason: .damaged, detail: "")),
      ("failed cpu damaged", LanguageModel.Status(form: .cpu, reason: .damaged, detail: "")),
      ("failed none missing", LanguageModel.Status(form: nil, reason: .missing, detail: "")),
      ("failed cpu unsupported", nil), ("failed none damaged", nil), ("failed cpu missing", nil),
      ("running gpu", nil), ("running", nil), ("", nil), ("ok cpu", nil), ("running cpu now", nil),
    ]
    for (text, expected) in statuses { precondition(LanguageModel.Status.parse(text) == expected, text) }
    precondition(LanguageModel.Status.parse("running cpu")!.running && !LanguageModel.Status.parse("failed cpu damaged")!.running)
    // The download plan: Core ML's form where there is a Neural Engine, unless the CPU's was asked for.
    for engine in [false, true] {
      for cpu in [false, true] {
        let form = LanguageModel.wanted(neuralEngine: engine, cpuChosen: cpu)
        precondition(form == (!LanguageModel.available ? nil : engine && !cpu ? .neuralEngine : .cpu))
      }
    }
    precondition(LanguageModel.downloadSize(.neuralEngine) == 132_437_208 && LanguageModel.downloadSize(.cpu) == 116_198_144)
    // Re-enabling grammar semantically strips edited null patches while preserving custom grammar models.
    let editedNull = "patch:\n  grammar/language: null   # user note\n"
    let strippedNull = try PinyinScheme.configuringGrammar(in: editedNull, installed: true)
    precondition(strippedNull == "patch: {}\n")
    let customModel = "patch:\n  grammar/language: custom-lts\n"
    let keptCustom = try PinyinScheme.configuringGrammar(in: customModel, installed: true)
    precondition(keptCustom == customModel)

    // Refuses to remove the currently active scheme; allows removing inactive Ice while keeping momonga_ice.custom.yaml and personal.dict.yaml.
    var rejectedActive = false
    do { try WanxiangInstall.removeInactiveScheme(.wanxiang, at: root) } catch { rejectedActive = true }
    precondition(rejectedActive)
    // Momonga's filter goes with 雾凇's schema unless 万象's file, which stays, lists it too.
    let iceFilter = root.appendingPathComponent(MomongaFilter.path)
    try FileManager.default.createDirectory(at: iceFilter.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(MomongaFilter.source.utf8).write(to: iceFilter)
    let filterListed = MomongaFilter.listed(in: (try? String(contentsOf: schema, encoding: .utf8)) ?? "")
    try WanxiangInstall.removeInactiveScheme(.ice, at: root)
    precondition(!FileManager.default.fileExists(atPath: iceSchema.path))
    precondition(FileManager.default.fileExists(atPath: iceFilter.path) == filterListed, "filter with 雾凇 removed")
    precondition(FileManager.default.fileExists(atPath: iceCustom.path))

    // Removing inactive Wanxiang preserves custom_phrase.dict.yaml, wanxiang.custom.yaml, predict.userdb.txt, and Custom_* files.
    try Data("schema_list:\n  - schema: momonga_ice\n".utf8).write(to: buildDir.appendingPathComponent("default.yaml"))
    try Data("schema:\n  schema_id: momonga_ice\n".utf8).write(to: buildDir.appendingPathComponent("momonga_ice.schema.yaml"))
    let customPhrase = root.appendingPathComponent("custom_phrase.dict.yaml")
    let luaDataDir = root.appendingPathComponent("lua/data", isDirectory: true)
    let openccWxDir = root.appendingPathComponent("opencc/wanxiang", isDirectory: true)
    try FileManager.default.createDirectory(at: luaDataDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: openccWxDir, withIntermediateDirectories: true)
    try Data("user phrase".utf8).write(to: customPhrase)
    try Data("user predict".utf8).write(to: luaDataDir.appendingPathComponent("predict.userdb.txt"))
    try Data("personal data".utf8).write(to: luaDataDir.appendingPathComponent("local.bin"))
    try Data("user custom".utf8).write(to: openccWxDir.appendingPathComponent("Custom_t2s.txt"))
    try Data("personal ocd2".utf8).write(to: openccWxDir.appendingPathComponent("local.ocd2"))
    let stage = home.appendingPathComponent("removal-stage")
    try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
    var batch = WanxiangInstall(root: root, stage: stage)
    batch.hasSchema = true
    for (path, value) in [("wanxiang.dict.yaml", "---\nimport_tables: []\n...\n"),
                          ("lua/data/managed.bin", "managed data"),
                          ("opencc/wanxiang/managed.ocd2", "managed ocd2")] {
      let source = stage.appendingPathComponent(UUID().uuidString)
      try Data(value.utf8).write(to: source)
      batch.files[path] = source
    }
    var undo = WanxiangInstall.Rollback()
    _ = try batch.commit(&undo, manager: manager)
    precondition(FileManager.default.fileExists(atPath: luaDataDir.appendingPathComponent("managed.bin").path))
    precondition(FileManager.default.fileExists(atPath: openccWxDir.appendingPathComponent("managed.ocd2").path))
    // V2-REV-9: the filter goes with 万象 when only 万象's own file, which stays, listed it.
    try Data(MomongaFilter.source.utf8).write(to: iceFilter)
    try WanxiangInstall.removeInactiveScheme(.wanxiang, at: root)
    precondition(!FileManager.default.fileExists(atPath: iceFilter.path), "filter left after 万象 was removed")
    precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("wanxiang.schema.yaml").path))
    precondition(FileManager.default.fileExists(atPath: customPhrase.path))
    precondition(FileManager.default.fileExists(atPath: schema.path))
    precondition(FileManager.default.fileExists(atPath: luaDataDir.appendingPathComponent("predict.userdb.txt").path))
    precondition(!FileManager.default.fileExists(atPath: luaDataDir.appendingPathComponent("managed.bin").path))
    precondition(FileManager.default.fileExists(atPath: luaDataDir.appendingPathComponent("local.bin").path))
    precondition(FileManager.default.fileExists(atPath: openccWxDir.appendingPathComponent("Custom_t2s.txt").path))
    precondition(!FileManager.default.fileExists(atPath: openccWxDir.appendingPathComponent("managed.ocd2").path))
    precondition(FileManager.default.fileExists(atPath: openccWxDir.appendingPathComponent("local.ocd2").path))
    precondition(!FileManager.default.fileExists(atPath: ice.path))
    precondition(FileManager.default.fileExists(atPath: dict.path))

    // Drop trailing duplicate `: false` lines for desired apps
    // while preserving `: false` for non-desired apps.
    let savedThemeBeforeAsciiDup = try Data(contentsOf: theme)
    let dupAsciiYAML = """
patch:
  app_options/com.apple.Terminal/ascii_mode: true
  app_options/com.apple.Terminal/ascii_mode: false
  app_options/com.apple.Notes/ascii_mode: false
  app_options/com.apple.Safari/ascii_mode: false
  app_options/com.apple.Safari/ascii_mode: true
  other:
    app_options/org.example.nested/ascii_mode: true
unrelated:
  app_options/org.example.outside/ascii_mode: true
"""
    try Data(dupAsciiYAML.utf8).write(to: theme)
    var asciiSnap = manager.loadSnapshot()
    precondition(asciiSnap.asciiModeApps == ["com.apple.Safari"])
    asciiSnap.asciiModeApps = ["com.apple.Terminal", "com.apple.Safari"]
    let savedAsciiDup = await manager.saveAndReload(asciiSnap)
    precondition(savedAsciiDup)
    let cleanedAsciiYAML = try String(contentsOf: theme, encoding: .utf8)
    precondition(cleanedAsciiYAML.components(separatedBy: "app_options/com.apple.Terminal/ascii_mode:").count == 2)
    precondition(cleanedAsciiYAML.contains("app_options/com.apple.Terminal/ascii_mode: true"))
    precondition(!cleanedAsciiYAML.contains("app_options/com.apple.Terminal/ascii_mode: false"))
    precondition(cleanedAsciiYAML.components(separatedBy: "app_options/com.apple.Safari/ascii_mode:").count == 2)
    precondition(cleanedAsciiYAML.contains("app_options/com.apple.Safari/ascii_mode: true"))
    precondition(!cleanedAsciiYAML.contains("app_options/com.apple.Safari/ascii_mode: false"))
    precondition(cleanedAsciiYAML.contains("app_options/com.apple.Notes/ascii_mode: false"))
    precondition(cleanedAsciiYAML.hasSuffix("  other:\n    app_options/org.example.nested/ascii_mode: true\nunrelated:\n  app_options/org.example.outside/ascii_mode: true"))
    precondition(manager.loadSnapshot().asciiModeApps == ["com.apple.Safari", "com.apple.Terminal"])
    try savedThemeBeforeAsciiDup.write(to: theme)

    // Verify folder confirmation uses custom `home` and replaces invalid `installation_id:` in place
    // without appending duplicate YAML keys.
    let syncHome = home.appendingPathComponent("icloud-sync-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: syncHome) }
    final class SyncCounter: @unchecked Sendable {
      let lock = NSLock()
      var count = 0
      func increment() { lock.withLock { count += 1 } }
      var value: Int { lock.withLock { count } }
    }
    let syncCounter = SyncCounter()
    let syncManager = RimeConfigManager(
      home: syncHome,
      request: { true },
      imePIDProvider: { 42424 },
      syncNotifier: { syncCounter.increment() }
    )
    let expectedDefaultSyncURL = syncHome.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Momonga", isDirectory: true)
    precondition(syncManager.suggestedSyncFolder.standardizedFileURL.path == expectedDefaultSyncURL.standardizedFileURL.path)
    let syncRimeDir = syncHome.appendingPathComponent("Library/Rime", isDirectory: true)
    let customSyncTarget = syncHome.appendingPathComponent("CustomRimeSync", isDirectory: true)
    try FileManager.default.createDirectory(at: syncRimeDir, withIntermediateDirectories: true)
    let installYAML = syncRimeDir.appendingPathComponent("installation.yaml")
    let brokenInstall = "distribution_code_name: Squirrel\ninstallation_id: \"../bad\"\ninstallation_id: \"\"\nsync_dir: \"\(customSyncTarget.path)\"\n"
    try Data(brokenInstall.utf8).write(to: installYAML)
    precondition((try? syncManager.changeSync(.connect(customSyncTarget), from: syncManager.syncState())) == .requested)
    precondition(syncCounter.value == 1)
    precondition(FileManager.default.fileExists(atPath: customSyncTarget.path))
    let repairedInstall = try String(contentsOf: installYAML, encoding: .utf8)
    let installLines = repairedInstall.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let idLines = installLines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("installation_id:") }
    let syncDirLines = installLines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("sync_dir:") }
    precondition(idLines.count == 1)
    precondition(syncDirLines.count == 1)
    precondition(installLines.count >= 3 && installLines[0] == "distribution_code_name: Squirrel" && installLines[1] == idLines[0])
    precondition(!idLines[0].contains("../bad"))
    precondition((try? syncManager.changeSync(.connect(customSyncTarget), from: syncManager.syncState())) == .requested)
    precondition(syncCounter.value == 2)
    let repairedInstallAgain = try String(contentsOf: installYAML, encoding: .utf8)
    precondition(repairedInstallAgain == repairedInstall)

    try Data(integrated.utf8).write(to: main)
    try? FileManager.default.removeItem(at: iceCustom)
    try? FileManager.default.removeItem(at: root.appendingPathComponent("wanxiang.schema.yaml"))
    try? FileManager.default.removeItem(at: buildDir)
  }

  @MainActor private static func verifyProfileService(_ home: URL) async throws {
    let fm = FileManager.default
    let root = home.appendingPathComponent("profile-service")
    let folder = root.appendingPathComponent("Cloud")
    defer { try? fm.removeItem(at: root) }
    let validator = "Library/Input Methods/Momonga.app"
    func device(_ name: String) throws -> DictationCoordinator {
      let local = root.appendingPathComponent(name)
      let target = local.appendingPathComponent(validator)
      try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.copyItem(at: home.appendingPathComponent(validator), to: target)
      let config = RimeConfigManager(home: local, request: { true }, imePIDProvider: { nil })
      return DictationCoordinator(testRimeConfig: config, testStore: SettingsStore(base: local))
    }
    let a = try device("A"), b = try device("B")
    let first = a.profileSync.manager, second = b.profileSync.manager
    await a.profileSync.run()
    precondition(!fm.fileExists(atPath: folder.path) && !first.syncState().enabled)
    a.rimeDraft.appearance.fontPoint = 19
    precondition(a.flushAppearance())
    a.settings.personalTerms.append("蓝莓奶茶")
    try first.changeSync(.connect(folder), from: first.syncState())
    await a.profileSync.run()
    precondition(a.profileSync.issue == nil)
    try second.changeSync(.connect(folder), from: second.syncState())
    // An input edit still being saved holds the profile back.
    let shift = b.rimeDraft.shiftLAction
    b.rimeDraft.shiftLAction = shift == .noop ? .clear : .noop
    await b.profileSync.run()
    precondition(b.rimeDraft.shiftLAction != shift && !b.settings.personalTerms.contains("蓝莓奶茶"))
    b.rimeDraft.shiftLAction = shift
    let flushed = await b.flushInputSave()
    precondition(flushed)
    await b.profileSync.run()
    await b.syncTermsNow()
    precondition(b.profileSync.issue == nil && b.profileSync.conflicts.isEmpty)
    precondition(b.rimeSnapshot.appearance.fontPoint == 19 && second.loadSnapshot() == b.rimeSnapshot)
    precondition(b.settings.personalTerms.contains("蓝莓奶茶"))
    let text = try String(contentsOf: root.appendingPathComponent("B/Library/Rime/personal.dict.yaml"), encoding: .utf8)
    precondition(text.contains("蓝莓奶茶"))
    let active = second.syncState()
    try second.changeSync(.pause, from: active)
    precondition((try? second.withProfile(at: active) { _, _ in true }) == nil)
    a.rimeDraft.appearance.fontPoint = 21
    precondition(a.flushAppearance())
    await a.profileSync.run()
    await b.profileSync.run()
    precondition(b.rimeSnapshot.appearance.fontPoint == 19)
    try second.changeSync(.connect(folder), from: second.syncState())
    await b.profileSync.run()
    precondition(b.rimeSnapshot.appearance.fontPoint == 21)
    try second.changeSync(.disconnect, from: second.syncState())
    let before = try ProfileFiles(folder: folder).read()
    b.rimeDraft.appearance.fontPoint = 18
    precondition(b.flushAppearance())
    await b.profileSync.run()
    let after = try ProfileFiles(folder: folder).read()
    precondition(before == after)
    let receipt = root.appendingPathComponent("A/Library/Rime/.momonga-sync-confirmation.json")
    try fm.removeItem(at: receipt)
    precondition(first.syncState().enabled && !first.syncState().syncsProfile)
    a.settings.personalTerms.append("未授权")
    await a.profileSync.run()
    let legacy = try ProfileFiles(folder: folder).read()
    precondition(legacy == after, "An existing vocabulary folder cannot opt into new settings sync")
  }

  private static func verifySyncConsent(_ root: URL, rime: URL, manager: RimeConfigManager, target: URL) throws {
    let fm = FileManager.default
    let install = rime.appendingPathComponent("installation.yaml")
    let receipt = rime.appendingPathComponent(".momonga-sync-confirmation.json")
    let original = try Data(contentsOf: install)
    try fm.removeItem(at: receipt)
    let legacy = manager.syncState()
    precondition(legacy.enabled && legacy.confirmed == nil && legacy.path == target.path)
    precondition((try? Data(contentsOf: install)) == original && !fm.fileExists(atPath: receipt.path))
    let alternate = root.appendingPathComponent("私人 #2 'sync'", isDirectory: true)
    let inactive = RimeConfigManager(home: root, request: { true }, imePIDProvider: { nil },
                                     syncNotifier: { preconditionFailure() })
    // Saving a destination is independent of which keyboard is running.
    precondition((try? inactive.changeSync(.connect(alternate), from: legacy)) == .deferred)
    let active = manager.syncState()
    precondition(active.enabled && active.confirmed != nil && active.path == alternate.path && active.device == legacy.device)
    let fd = open(rime.appendingPathComponent(RimeDirectoryLock.lockFilename).path, O_RDWR)
    precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
    do {
      try manager.changeSync(.pause, from: active)
      preconditionFailure("A busy dictionary must not lock up the sheet")
    } catch let error as POSIXError {
      precondition(error.code.rawValue == EWOULDBLOCK)
    }
    close(fd)
    precondition(manager.syncState() == active)
    precondition((try? manager.changeSync(.disconnect, from: legacy)) == nil, "Reject a stale dialog")
    precondition((try? inactive.changeSync(.request, from: active)) == .deferred)
    for invalid in [root, rime, rime.appendingPathComponent("build"), URL(fileURLWithPath: "/")] {
      precondition((try? manager.changeSync(.connect(invalid), from: active)) == nil)
      precondition(manager.syncState() == active)
    }
    let outside = root.appendingPathComponent("outside")
    let link = rime.appendingPathComponent("linked.txt")
    try Data("test".utf8).write(to: outside)
    try fm.createSymbolicLink(at: link, withDestinationURL: outside)
    do {
      try manager.changeSync(.request, from: active)
      preconditionFailure("A linked text file would be copied by Rime")
    } catch RimeSyncSafety.Issue.symbolicLink {}
    try fm.removeItem(at: link)
    try manager.changeSync(.pause, from: active)
    let paused = manager.syncState()
    precondition(paused.paused && paused.confirmed == active.confirmed && !paused.enabled)
    precondition((try? manager.changeSync(.request, from: paused)) == nil)
    try manager.changeSync(.disconnect, from: paused)
    let disconnected = manager.syncState()
    precondition(disconnected.path == nil && !disconnected.enabled && disconnected.confirmed == nil)
    precondition(disconnected.device == legacy.device && !fm.fileExists(atPath: receipt.path))
    precondition(fm.fileExists(atPath: target.appendingPathComponent("local.userdb.txt").path))
    precondition(fm.fileExists(atPath: alternate.path))
    try manager.changeSync(.connect(target), from: disconnected)
    precondition(manager.syncState().enabled)
    try original.write(to: install)
    let other = "installation_id: new-id\nsync_dir: \(target.path)\n"
    try Data(other.utf8).write(to: install)
    precondition(manager.syncState().confirmed == nil, "A different installation cannot inherit the confirmation")
    let edited = "installation_id: local\r\nsync_dir: /old\r\nsync_dir : '/old/2'\r\nother: retained\r\n"
    precondition(RimeSyncConfiguration.disconnecting(edited) == "installation_id: local\r\nother: retained\r\n")
  }

  @MainActor private static func verifyDataSafety(_ home: URL) async throws {
    let fm = FileManager.default
    let root = home.appendingPathComponent("data-safety")
    defer { try? fm.removeItem(at: root) }
    let rime = root.appendingPathComponent("Library/Rime")
    let settings = root.appendingPathComponent("Library/Application Support/Momonga/settings.json")
    try fm.createDirectory(at: rime, withIntermediateDirectories: true)
    try fm.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
    let install = rime.appendingPathComponent("installation.yaml")
    let target = root.appendingPathComponent("sync")
    let config = Data("installation_id: local\r\nsync_dir: '\(target.path)'  # preserve custom configuration\r\n".utf8)
    try config.write(to: install)
    try Data("private".utf8).write(to: target)
    let manager = RimeConfigManager(home: root, request: { true }, imePIDProvider: { 33 }, syncNotifier: {})
    precondition(!manager.syncState().enabled, "A regular file is not a usable sync directory")
    try fm.removeItem(at: target)
    final class DisappearingIME: @unchecked Sendable {
      private let lock = NSLock()
      private var remaining: Int
      init(_ remaining: Int) { self.remaining = remaining }
      func pid() -> Int32? {
        lock.withLock {
          defer { remaining -= 1 }
          return remaining > 0 ? 33 : nil
        }
      }
    }
    for lifetime in 1...2 {
      let process = DisappearingIME(lifetime)
      let disappearing = RimeConfigManager(home: root, request: { true }, imePIDProvider: { process.pid() },
                                            syncNotifier: { preconditionFailure() })
      precondition((try? disappearing.changeSync(.connect(target), from: disappearing.syncState())) == nil && !manager.syncState().enabled)
      precondition((try? Data(contentsOf: install)) == config && !fm.fileExists(atPath: target.path))
    }
    precondition((try? manager.changeSync(.connect(target), from: manager.syncState())) == .requested && manager.syncState().enabled)
    let deviceData = target.appendingPathComponent("local.userdb.txt")
    try Data("local".utf8).write(to: deviceData)
    precondition((try? manager.changeSync(.pause, from: manager.syncState())) == .saved && !manager.syncState().enabled)
    precondition((try? Data(contentsOf: install)) == config && fm.fileExists(atPath: deviceData.path))
    precondition((try? manager.changeSync(.connect(target), from: manager.syncState())) == .requested && manager.syncState().enabled)
    precondition(manager.syncState().path == target.path)
    for space in [" ", "  ", "\t"] {
      let spaced = Data("installation_id\(space): local\r\nsync_dir\(space): '\(target.path)' # retain\r\n".utf8)
      try spaced.write(to: install)
      precondition((try? manager.changeSync(.connect(target), from: manager.syncState())) == .requested && manager.syncState().enabled)
      precondition((try? Data(contentsOf: install)) == spaced)
    }
    try config.write(to: install)
    try verifySyncConsent(root, rime: rime, manager: manager, target: target)
    try config.write(to: install)
    let unavailable = await manager.syncTermsToPersonalDict(["test"])
    precondition(unavailable == .missingValidator)

    var backup = AppSettings()
    backup.personalTerms = ["incoming"]
    try JSONEncoder().encode(backup).write(to: settings)
    let archive = root.appendingPathComponent("backup.zip")
    let dict = rime.appendingPathComponent("personal.dict.yaml")
    let external = root.appendingPathComponent("outside")
    try Data("outside".utf8).write(to: external)
    for link in [dict, rime.appendingPathComponent("default.custom.yaml")] {
      try fm.createSymbolicLink(at: link, withDestinationURL: external)
      if case .success = manager.exportBackup(to: archive) { preconditionFailure("Followed a link in a backup") }
      try fm.removeItem(at: link)
    }

    _ = try manager.exportBackup(to: archive).get()
    var current = backup
    current.hasCompletedOnboarding = true
    current.onboardingStep = 3
    current.maxHistoryCount = 23
    current.personalTerms = ["existing"]
    try JSONEncoder().encode(current).write(to: settings)
    defer { L10n.shared.apply(preference: .system) }
    for language in [AppLanguage.zhHans, .en] {
      L10n.shared.apply(preference: language)
      let preview = try manager.previewBackup(from: archive, current: current)
      precondition(preview.details.contains(language == .en ? "personal" : "个人词"))
      precondition(!preview.details.contains("incoming") && !preview.details.contains("existing"))
    }
    let preview = try manager.previewBackup(from: archive, current: current)
    _ = try await manager.restoreBackup(preview).get()
    let restored = try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: settings))
    precondition(restored.hasCompletedOnboarding && restored.personalTerms == backup.personalTerms)
    precondition(restored.onboardingStep == current.onboardingStep)
    precondition(restored.maxHistoryCount == current.maxHistoryCount)

    // Reset must abort if its private safety archive cannot be created. A
    // successful archive must be usable by the same importer as a manual one.
    try fm.createSymbolicLink(at: root.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
    let backups = settings.deletingLastPathComponent().appendingPathComponent("Backups")
    func archives() throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath: backups.path)) }
    let previous = try archives()
    let custom = rime.appendingPathComponent("default.custom.yaml")
    let patch = Data("patch:\n  menu/page_size: 4\n".utf8)
    try patch.write(to: custom)
    let look = CandidateAppearance(capsuleWidth: 420, fontPoint: 21)
    precondition(manager.saveAppearance(look))
    var fresh = AppSettings()
    fresh.personalTerms = restored.personalTerms
    fresh.hasCompletedOnboarding = restored.hasCompletedOnboarding
    fresh.onboardingStep = restored.onboardingStep
    fresh.maxHistoryCount = restored.maxHistoryCount
    var original = restored
    original.soundFeedbackEnabled = false
    let originalSettings = try JSONEncoder().encode(original)
    try originalSettings.write(to: settings)
    try fm.createSymbolicLink(at: dict, withDestinationURL: external)
    let unsafe = await manager.saveAndReload(RimeSettingsSnapshot(), replacing: fresh, resetting: .all)
    precondition(!unsafe && (try? archives()) == previous && (try? Data(contentsOf: custom)) == patch)
    precondition((try? Data(contentsOf: settings)) == originalSettings && manager.loadSnapshot().appearance == look)
    try fm.removeItem(at: dict)
    let contents = Data((PersonalDictionary.empty + "测试\tce shi\t1000\n").utf8)
    try contents.write(to: dict)
    let reset = await manager.saveAndReload(RimeSettingsSnapshot(), replacing: fresh, resetting: .all)
    let newArchives = try archives().subtracting(previous)
    precondition(reset && newArchives.count == 1 && manager.loadSnapshot().isAppearanceAtDefault)
    let safety = try manager.previewBackup(from: backups.appendingPathComponent(newArchives.first!), current: fresh)
    precondition(safety.details.contains("personal Pinyin dictionary"))
    try Data(PersonalDictionary.empty.utf8).write(to: dict)
    _ = try await manager.restoreBackup(safety).get()
    let recovered = try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: settings))
    precondition(!recovered.soundFeedbackEnabled && recovered.hasCompletedOnboarding && recovered.onboardingStep == 3)
    precondition(manager.loadSnapshot().appearance == look && (try? Data(contentsOf: custom)) == patch)
    precondition((try? Data(contentsOf: dict)) == contents && (try? Data(contentsOf: install)) == config)
    print("Sync, dictionary coverage, backup boundaries and reset recovery passed")
  }

  private static func verifyBackup(_ home: URL) async throws {
    let manager = RimeConfigManager(home: home, request: { true })
    let store = SettingsStore(base: home.appendingPathComponent("Library/Application Support"))
    let identity = home.appendingPathComponent("Library/Rime/installation.yaml")
    let archive = home.appendingPathComponent("settings.zip")
    let device = Data("installation_id: local-device\n".utf8)
    try device.write(to: identity)
    var imported = AppSettings()
    imported.dictationEnabled = true
    imported.allowCloudVocabulary = true
    imported.allowCursorContext = true
    imported.asrProvider = .appleSpeech
    imported.polishMode = .light
    imported.llmProvider = .openai
    imported.doubaoEndpoint = "wss://example.test/service"
    imported.polishModeProfiles[PolishMode.smart.rawValue] = PolishModeProfile(
      llmProvider: .custom,
      openAIAuthMode: .apiKey,
      llmBaseURL: "https://hidden-profile.example.test/v1",
      llmModel: "test-model",
      contextAwarePolish: true
    )
    precondition(store.saveSettings(imported))
    let savedLook = CandidateAppearance(capsulePlacement: "below", capsuleWidth: 340, fontPoint: 17)
    let currentLook = CandidateAppearance(capsuleWidth: 462, fontPoint: 23)
    precondition(manager.saveAppearance(savedLook))
    // V2-REV-7: both 词库 files as a backup from before Momonga's filter holds them.
    let older = "patch:\n  menu/page_size: 7\n"
    let restoredCustoms = ["wanxiang.custom.yaml", "luna_pinyin_simp.custom.yaml"].map { home.appendingPathComponent("Library/Rime/" + $0) }
    for url in restoredCustoms { try Data(older.utf8).write(to: url) }
    _ = try manager.exportBackup(to: archive).get()
    let check = home.appendingPathComponent("verify")
    try UpdateArchive.extractBackup(archive, to: check, allowedPaths: RimeConfigManager.backupPaths)
    precondition(!FileManager.default.fileExists(atPath: check.appendingPathComponent("rime/installation.yaml").path))
    let backedUpLook = check.appendingPathComponent("app/CandidateAppearance.json")
    precondition((try? JSONDecoder().decode(CandidateAppearance.self, from: Data(contentsOf: backedUpLook))) == savedLook)
    precondition(manager.saveAppearance(currentLook))
    var current = AppSettings()
    current.persistHistoryToDisk = false
    current.keepUnconfirmedTranscript = true
    current.switchBackAfterDictation = false
    precondition(store.saveSettings(current))
    let preview = try manager.previewBackup(from: archive, current: current)
    precondition(preview.hasAppSettings)
    precondition(preview.details.contains("example.test") && preview.details.contains("hidden-profile.example.test"))
    let blocked = store.appSupportDir.appendingPathComponent("Backups")
    try Data().write(to: blocked)
    if case .success = await manager.restoreBackup(preview) { preconditionFailure("Missing safety backup") }
    precondition(store.loadSettings().doubaoEndpoint == current.doubaoEndpoint)
    try FileManager.default.removeItem(at: blocked)
    let failed = RimeConfigManager(home: home, request: { false })
    if case .success = await failed.restoreBackup(preview) { preconditionFailure("Unconfirmed deployment") }
    precondition(store.loadSettings().doubaoEndpoint == current.doubaoEndpoint)
    precondition(manager.loadSnapshot().appearance == currentLook)
    let result = try await manager.restoreBackup(preview).get()
    precondition(manager.loadSnapshot().appearance == savedLook)
    for url in restoredCustoms {
      let text = try String(contentsOf: url, encoding: .utf8)
      precondition(MomongaFilter.listed(in: text) && text.contains("menu/page_size: 7"), "restored \(url.lastPathComponent) without the filter")
    }
    precondition((try? String(contentsOf: home.appendingPathComponent("Library/Rime/" + MomongaFilter.path), encoding: .utf8)) == MomongaFilter.source)
    precondition(result.restoredAppSettings)
    let restored = store.loadSettings()
    precondition(!restored.dictationEnabled && !restored.allowCloudVocabulary && restored.polishMode == .light)
    // V2-D4-3: a backup never carries consent to send the text before the cursor.
    precondition(!restored.allowCursorContext)
    precondition(!restored.persistHistoryToDisk)
    // Both stay as set on this Mac, also against the default; a missing value reads as the default.
    precondition(restored.keepUnconfirmedTranscript && !restored.switchBackAfterDictation)
    let migrated = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
    precondition(!migrated.keepUnconfirmedTranscript && !AppSettings().keepUnconfirmedTranscript)
    precondition(migrated.switchBackAfterDictation && AppSettings().switchBackAfterDictation)
    precondition(restored.doubaoEndpoint == imported.doubaoEndpoint && (try? Data(contentsOf: identity)) == device)
    let legacy = home.appendingPathComponent("legacy.zip")
    let oldIdentity = check.appendingPathComponent("rime/installation.yaml")
    try Data("installation_id: other-device\nsync_dir: /other/machine\n".utf8).write(to: oldIdentity)
    func makeArchive() throws {
      try ReleaseVerifier.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", check.path, legacy.path])
    }
    try Data("bad".utf8).write(to: backedUpLook)
    try makeArchive()
    precondition((try? manager.previewBackup(from: legacy, current: current)) == nil)
    try FileManager.default.removeItem(at: legacy)
    try FileManager.default.removeItem(at: backedUpLook)
    let legacyStyle = "patch:\n  style/capsule: false\n  style/font_point: 22\n  style/color_scheme: day\n"
    try Data(legacyStyle.utf8).write(to: check.appendingPathComponent("rime/squirrel.custom.yaml"))
    try makeArchive()
    let oldPreview = try manager.previewBackup(from: legacy, current: current)
    _ = try await manager.restoreBackup(oldPreview).get()
    precondition(manager.loadSnapshot().appearance == CandidateAppearance(fontPoint: 22))
    precondition((try? Data(contentsOf: identity)) == device)
    try FileManager.default.removeItem(at: legacy)
    try Data("patch: [1, 2]\n".utf8).write(to: check.appendingPathComponent("rime/default.custom.yaml"))
    try makeArchive()
    let badPatch = try manager.previewBackup(from: legacy, current: current)
    if case .success = await manager.restoreBackup(badPatch) { preconditionFailure("Non-map patch accepted") }
    try Data("changed".utf8).write(to: archive)
    if case .success = await manager.restoreBackup(preview) { preconditionFailure("Changed archive accepted") }
    try Data("malformed".utf8).write(to: store.settingsURL)
    let safe = store.loadSettings()
    precondition(store.settingsLoadError != nil && !safe.dictationEnabled && !safe.persistHistoryToDisk && safe.hasCompletedOnboarding && safe.polishMode == .raw)

    // Restoring a backup selecting an uninstalled scheme sanitizes default.custom.yaml cleanly:
    // (a) when another scheme is deployed, preserves the deployed scheme;
    // (b) when no managed scheme is installed/deployed, strips schema_list into a valid empty patch map.
    let rimeRoot = home.appendingPathComponent("Library/Rime")
    let rimeBuild = rimeRoot.appendingPathComponent("build")
    try FileManager.default.createDirectory(at: rimeBuild, withIntermediateDirectories: true)
    try Data("schema_list:\n  - schema: wanxiang\n".utf8).write(to: rimeBuild.appendingPathComponent("default.yaml"))
    try Data("schema:\n  schema_id: wanxiang\n".utf8).write(to: rimeBuild.appendingPathComponent("wanxiang.schema.yaml"))
    let schemeZip = home.appendingPathComponent("scheme-mismatch.zip")
    let schemeStage = home.appendingPathComponent("scheme-stage")
    try FileManager.default.createDirectory(at: schemeStage.appendingPathComponent("rime"), withIntermediateDirectories: true)
    try Data("patch:\n  schema_list:\n    - schema: momonga_ice\n".utf8)
      .write(to: schemeStage.appendingPathComponent("rime/default.custom.yaml"))
    try ReleaseVerifier.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", schemeStage.path, schemeZip.path])
    let schemePreview = try manager.previewBackup(from: schemeZip, current: current)
    precondition(!schemePreview.hasAppSettings)
    precondition(manager.saveAppearance(currentLook))
    _ = try await manager.restoreBackup(schemePreview).get()
    precondition(manager.loadSnapshot().appearance == currentLook)
    let sanitizedDefault = try String(contentsOf: rimeRoot.appendingPathComponent("default.custom.yaml"), encoding: .utf8)
    precondition(PinyinScheme.selectedInPatch(sanitizedDefault) == .wanxiang)
    try? FileManager.default.removeItem(at: rimeBuild)
    _ = try await manager.restoreBackup(schemePreview).get()
    let strippedDefault = try String(contentsOf: rimeRoot.appendingPathComponent("default.custom.yaml"), encoding: .utf8)
    precondition(PinyinScheme.selectedInPatch(strippedDefault) == nil && strippedDefault.contains("patch: {}"))
  }

  @MainActor
  private static func verifyTrustedUpdateSwap(_ home: URL) async throws {
    // 1. Direct POSIX spawn return codes must be used instead of stale errno.
    try TrustedUpdate.Swap.checkPOSIXSpawnResult(0)
    errno = EACCES
    do {
      try TrustedUpdate.Swap.checkPOSIXSpawnResult(ENOENT)
      preconditionFailure("Expected POSIXError(.ENOENT)")
    } catch let err as POSIXError {
      precondition(err.code == .ENOENT)
    }

    errno = EPERM
    do {
      _ = try TrustedUpdate.Swap.spawnDetachedShell(
        executable: "/nonexistent/momonga-missing-shell-\(UUID().uuidString)",
        arguments: [],
        environment: [:]
      )
      preconditionFailure("Expected spawnDetachedShell to throw ENOENT")
    } catch let err as POSIXError {
      precondition(err.code == .ENOENT)
    }

    // 2. Swap.start() returns a live detached PID that can be cleanly terminated and discarded
    // when NSApp.terminate(nil) refuses to exit.
    let fm = FileManager.default
    let swapHome = home.appendingPathComponent("swap-pid-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: swapHome) }
    let appURL = swapHome.appendingPathComponent("小飞鼠.app", isDirectory: true)
    let imeURL = swapHome.appendingPathComponent("Library/Input Methods/Momonga.app", isDirectory: true)
    let swap = TrustedUpdate.Swap(app: appURL, ime: imeURL, home: swapHome)
    try fm.createDirectory(at: swap.appStage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createDirectory(at: swap.imeStage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let swapPID = try swap.start()
    precondition(swapPID > 1)
    precondition(fm.fileExists(atPath: swap.appStage.appendingPathComponent("transaction.plist").path))
    for _ in 0..<20 {
      if let state = try? String(contentsOf: swap.appStage.appendingPathComponent("state"), encoding: .utf8),
         state == "prepared\n" {
        break
      }
      try await Task.sleep(for: .milliseconds(25))
    }
    precondition(kill(swapPID, 0) == 0)
    _ = kill(swapPID, SIGTERM)
    var exited = false
    for _ in 0..<60 {
      var status: Int32 = 0
      let reaped = waitpid(swapPID, &status, WNOHANG)
      if reaped == swapPID || kill(swapPID, 0) != 0 {
        exited = true
        break
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    if !exited {
      _ = kill(swapPID, SIGKILL)
      var status: Int32 = 0
      _ = waitpid(swapPID, &status, 0)
    }
    precondition(exited && kill(swapPID, 0) != 0)
    swap.discard()
    precondition(!fm.fileExists(atPath: swap.appStage.path))
    precondition(!fm.fileExists(atPath: swap.imeStage.path))
  }

  @MainActor private static func verifyTypingGuide(_ home: URL) async {
    for target: RimeSettingsSnapshot.Target? in [nil, .bundled, .scheme(.wanxiang), .scheme(.ice)] {
      for left in AsciiSwitchAction.allCases {
        var initial = RimeSettingsSnapshot()
        initial.target = target
        initial.shiftLAction = left
        var guide = TypingGuideDraft(initial)
        guide.settings.asciiPunctuation.toggle()
        guide.settings.asciiPunctuation.toggle()
        precondition(!guide.hasChanges && guide.settings == initial)
        // A 全角字符 change made in the guide is kept; another Mac's isn't undone (V2-W18-7).
        guide.settings.fullShape = true
        var elsewhere = initial
        elsewhere.asciiPunctuation = true
        precondition(guide.applying(to: elsewhere).fullShape && guide.applying(to: elsewhere).asciiPunctuation)
        guide.settings.fullShape = false
        elsewhere.fullShape = true
        precondition(guide.applying(to: elsewhere).fullShape)
        guide.settings.shiftLAction = left == .noop ? .clear : .noop
        precondition(guide.hasChanges)
      }
    }

    // The guide saves its choices in one step. A refused deployment keeps the files as they were.
    let config = RimeConfigManager(home: home, request: { true })
    var start = config.loadSnapshot()
    start.asciiModeApps = ["org.test.guide"]
    let prepared = await config.save(start)
    precondition(prepared == .applied)
    let initial = config.loadSnapshot()
    var guide = TypingGuideDraft(initial)
    guide.settings.shiftLAction = .noop
    guide.settings.fuzzyPinyin = [.n, .an]
    guide.settings.asciiPunctuation.toggle()
    let refused = DictationCoordinator(testRimeConfig: RimeConfigManager(home: home, request: { false }))
    let failed = await refused.saveTyping(guide)
    precondition(!failed && config.loadSnapshot() == initial && refused.rimeDraft == initial)
    let coordinator = DictationCoordinator(testRimeConfig: config)
    let saved = await coordinator.saveTyping(guide)
    precondition(saved && config.loadSnapshot() == guide.settings && coordinator.rimeDraft == guide.settings)

    // A scheme that is still downloading gets the choices in its own file. Settings
    // the guide doesn't show stay, even one another Mac changed while it was open.
    let other: PinyinScheme = initial.target == .scheme(.wanxiang) ? .ice : .wanxiang
    var pending = TypingGuideDraft(coordinator.rimeDraft, target: other)
    precondition(pending.settings.target == .scheme(other) && !pending.hasChanges)
    pending.settings.emojiEnabled.toggle()
    pending.settings.shiftRAction = .clear
    var synced = config.loadSnapshot()
    synced.capsLockAction = .noop
    let elsewhere = await config.save(synced)
    let early = await coordinator.saveTyping(pending)
    let target = config.snapshot(for: .scheme(other))
    precondition(elsewhere == .applied && early && target.emojiEnabled == pending.settings.emojiEnabled)
    let active = config.loadSnapshot()
    precondition(active.target == initial.target && active.asciiModeApps == ["org.test.guide"])
    precondition(active.shiftRAction == .clear && active.capsLockAction == .noop && coordinator.rimeDraft == active)
    let restored = await config.saveAndReload(initial)
    precondition(restored)
  }

  // V2-L1-8: settings from another Mac that this Mac can't save were retried every 15 seconds,
  // and with 拼音方式 or 繁体字 each try rebuilt the 词库. Now the save's failure ends the sync
  // as an error: the sync page says so and backs off from 30 seconds, doubling.
  @MainActor private static func verifySyncedSaveFailure(_ home: URL) async throws {
    let fm = FileManager.default
    let base = home.appendingPathComponent("synced-save-failure")
    let folder = base.appendingPathComponent("shared"), other = base.appendingPathComponent("other")
    let mine = base.appendingPathComponent("mine")
    for url in [folder, other, mine] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    let config = RimeConfigManager(home: home, request: { false })
    let refused = DictationCoordinator(testRimeConfig: config)
    let original = refused.rimeSnapshot
    var changed = original
    changed.traditional.toggle()
    let defaults = config.inputDefaults(for: original.target)
    let terms = refused.settings.personalTerms
    let theirs = try ProfileSync.exchange(root: other, folder: folder, snapshot: changed, defaults: defaults, terms: terms)
    try ProfileSync.acknowledge(theirs, root: other, folder: folder)
    let plan = try ProfileSync.exchange(root: mine, folder: folder, snapshot: original, defaults: defaults, terms: terms)
    precondition(plan.snapshot.traditional == changed.traditional)
    var thrown: Error?
    do { _ = try await refused.applyProfile(plan, original: original, terms: terms, state: config.syncState()) }
    catch { thrown = error }
    guard case DictationCoordinator.ProfileApplyFailure.notSaved? = thrown else { preconditionFailure("not an error: \(String(describing: thrown))") }
    precondition(config.loadSnapshot() == original && refused.inputSaveStatus == .failed)
    let (message, next) = ProfileSyncService.explain(thrown!)
    precondition(message == L("其他 Mac 上改的输入设置没能存到这台 Mac", "Typing settings from another Mac couldn’t be saved on this Mac"))
    precondition(next == L("小飞鼠会自动重试。", "Momonga retries automatically."))
    precondition(ProfileSyncService.delay(after: 1) == 30 && ProfileSyncService.delay(after: 2) == 60 && ProfileSyncService.delay(after: 9) == 1800)
    try? fm.removeItem(at: base)
  }

  // Input settings apply as soon as they change. Quick edits share one deployment,
  // edits made during a save follow it, and a refused change puts the setting in
  // effect back on screen.
  @MainActor private static func verifyInputAutoSave(_ home: URL) async throws {
    let replies = OSAllocatedUnfairLock(initialState: [Bool?]())
    let asked = OSAllocatedUnfairLock(initialState: 0)
    let config = RimeConfigManager(home: home, request: {
      asked.withLock { $0 += 1 }
      try? await Task.sleep(for: .milliseconds(50))
      return replies.withLock { $0.isEmpty ? true : $0.removeFirst() }
    })
    let coordinator = DictationCoordinator(testRimeConfig: config)
    let initial = coordinator.rimeSnapshot
    var expected = initial
    coordinator.rimeDraft.shiftLAction = .noop
    coordinator.rimeDraft.capsLockAction = .noop
    coordinator.rimeDraft.asciiPunctuation.toggle()
    expected.shiftLAction = .noop
    expected.capsLockAction = .noop
    expected.asciiPunctuation.toggle()
    precondition(coordinator.isRimeDraftDirty && coordinator.isBusyForRestart && asked.withLock { $0 } == 0)
    for _ in 0..<300 where coordinator.isBusyForRestart { try await Task.sleep(for: .milliseconds(10)) }
    precondition(asked.withLock { $0 } == 1 && config.loadSnapshot() == expected && coordinator.rimeDraft == expected)
    precondition(!coordinator.isRimeDraftDirty && coordinator.inputSaveStatus == .applied)

    coordinator.rimeDraft.shiftRAction = .noop
    let flush = Task { await coordinator.flushInputSave() }
    for _ in 0..<300 where asked.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(1)) }
    coordinator.rimeDraft.capsLockAction = .clear
    expected.shiftRAction = .noop
    expected.capsLockAction = .clear
    let flushed = await flush.value
    precondition(flushed && asked.withLock { $0 } == 3 && config.loadSnapshot() == expected)

    replies.withLock { $0 = [false] }
    coordinator.rimeDraft.shiftRAction = .clear
    let refused = await coordinator.flushInputSave()
    precondition(!refused && coordinator.inputSaveStatus == .failed && !coordinator.isRimeDraftDirty)
    precondition(config.loadSnapshot() == expected && coordinator.rimeDraft == expected)

    replies.withLock { $0 = [nil] }
    coordinator.rimeDraft.shiftRAction = .clear
    expected.shiftRAction = .clear
    let deferred = await coordinator.flushInputSave()
    precondition(deferred && coordinator.inputSaveStatus == .deferred && config.loadSnapshot() == expected)
    let restored = await config.saveAndReload(initial)
    precondition(restored && !coordinator.isBusyForRestart)
    print("Input settings: immediate saving, merged edits, refused and deferred deployments passed")
  }

  // V2-T5-4, V2-T5-5, V2-T5-6: a new install starts with the same settings in every 词库.
  // A choice already in a file stays, a folder another input method used keeps what it
  // has, and 万象 lets Shift+space reach the app.
  private static func verifyNewInstall(_ home: URL) async throws {
    let fm = FileManager.default
    func folder(_ name: String) throws -> (home: URL, rime: URL) {
      let local = home.appendingPathComponent(name)
      let rime = local.appendingPathComponent("Library/Rime")
      try fm.createDirectory(at: rime, withIntermediateDirectories: true)
      try fm.createSymbolicLink(at: local.appendingPathComponent("Library/Input Methods"),
                                withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
      return (local, rime)
    }
    func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    func values(_ url: URL) -> [String: String] { RimePatchText.values(in: text(url)) }

    let fresh = try folder("new-install")
    let keys = fresh.rime.appendingPathComponent("default.custom.yaml")
    let bundled = fresh.rime.appendingPathComponent("luna_pinyin_simp.custom.yaml")
    let wanxiang = fresh.rime.appendingPathComponent("wanxiang.custom.yaml")
    try Data("patch:\n  ascii_composer/switch_key/Shift_L: inline_ascii  # mine\n".utf8).write(to: keys)
    let manager = RimeConfigManager(home: fresh.home, request: { true })
    manager.seedNewInstall()
    var seeded = values(keys)
    precondition(seeded["ascii_composer/switch_key/Shift_L"] == "inline_ascii" && text(keys).contains("# mine"))
    precondition(seeded["ascii_composer/switch_key/Shift_R"] == "commit_code" && seeded["menu/page_size"] == "9")
    precondition(seeded["ascii_composer/switch_key/Caps_Lock"] == "commit_code")
    seeded = values(bundled)
    precondition(seeded["'punctuator/half_shape/`'"] == "'·'" && seeded["recognizer/patterns/reverse_lookup"] == "\"\"")
    // V2-L1-1: the built-in pinyin lists Momonga's filter, which the list of learned words reads
    // through, and the filter is there next to it.
    precondition(MomongaFilter.listed(in: text(bundled)) && text(fresh.rime.appendingPathComponent(MomongaFilter.path)) == MomongaFilter.source)
    let once = text(keys) + text(bundled)
    manager.seedNewInstall()
    let snapshot = manager.loadSnapshot()
    precondition(text(keys) + text(bundled) == once && snapshot.shiftLAction == .inlineAscii)
    precondition(snapshot.shiftRAction == .commitCode && snapshot.capsLockAction == .commitCode)

    // Before 万象 arrives, its settings show what the first install adds. Saving them
    // unchanged writes nothing, and a choice made now survives the install.
    var pending = manager.snapshot(for: .scheme(.wanxiang))
    precondition(pending.emojiEnabled && pending.backtickMiddleDot)
    let unchanged = await manager.save(pending)
    precondition(unchanged == .applied && !fm.fileExists(atPath: wanxiang.path))
    pending.emojiEnabled = false
    let chosen = await manager.save(pending)
    let installed = RimePatchText.values(in: try RimeDefaults.seeding(RimeDefaults.wanxiang(schema: ""), into: text(wanxiang)))
    precondition(chosen == .applied && installed["switches/@3/reset"] == "0" && installed["'punctuator/half_shape/`'"] == "'·'")
    precondition(!manager.snapshot(for: .scheme(.wanxiang)).emojiEnabled)

    // Squirrel or an earlier version leaves user.yaml. That folder keeps what it has,
    // and 恢复默认 in the built-in pinyin gives 「·」 and nine candidates.
    let used = try folder("used-install")
    try Data("var: {}\n".utf8).write(to: used.rime.appendingPathComponent("user.yaml"))
    let usedManager = RimeConfigManager(home: used.home, request: { true })
    usedManager.seedNewInstall()
    let left = try fm.contentsOfDirectory(atPath: used.rime.path).filter { $0 != RimeDirectoryLock.lockFilename }
    precondition(left == ["user.yaml"])
    let build = used.rime.appendingPathComponent("build")
    try fm.createDirectory(at: build, withIntermediateDirectories: true)
    try Data("schema_list:\n  - schema: luna_pinyin_simp\n".utf8).write(to: build.appendingPathComponent("default.yaml"))
    try Data().write(to: build.appendingPathComponent("luna_pinyin_simp.schema.yaml"))
    precondition(usedManager.loadSnapshot().target == .bundled)
    let reset = await usedManager.save(usedManager.inputDefaults(for: .bundled), resetting: .inputMethod)
    let dot = values(used.rime.appendingPathComponent("luna_pinyin_simp.custom.yaml"))
    let page = values(used.rime.appendingPathComponent("default.custom.yaml"))
    precondition(reset == .applied && dot["'punctuator/full_shape/`'"] == "'·'" && page["menu/page_size"] == "9")
    // V2-L1-1: a folder set up before gets the filter's line in the built-in pinyin's file at
    // launch, together with the filter, once. A folder without that file gets nothing.
    let usedBundled = used.rime.appendingPathComponent("luna_pinyin_simp.custom.yaml")
    precondition(!MomongaFilter.listed(in: text(usedBundled)))
    let listedNow = await usedManager.repairBundledPatch()
    let listedAgain = await usedManager.repairBundledPatch()
    precondition(listedNow == .applied && listedAgain == nil && MomongaFilter.listed(in: text(usedBundled))
      && text(used.rime.appendingPathComponent(MomongaFilter.path)) == MomongaFilter.source)
    let bare = try folder("no-bundled")
    let nothing = await RimeConfigManager(home: bare.home, request: { true }).repairBundledPatch()
    let bareFiles = try fm.contentsOfDirectory(atPath: bare.rime.path).filter { $0 != RimeDirectoryLock.lockFilename }
    precondition(nothing == nil && bareFiles.isEmpty)

    // The binding is found in the schema's own list, whatever its style. The patch
    // follows the schema when an update moves it and leaves the user's own keys alone.
    func schema(_ extra: String = "") -> String {
      "switches: []\nkey_binder:\n  import_preset: default\n  bindings:\n" + extra
        + "    - {when: has_menu, accept: minus, send: Page_Up}\n"
        + "    #- {when: always, accept: Shift+space, select: other}\n"
        + "    - when: composing\n      accept: Tab\n      send: Control+Right\n"
        + "    - {when: always, accept: \"Shift+space\", select: .next}  # next\n"
        + "editor:\n  bindings:\n    - {when: always, accept: Shift+space, select: .next}\n"
    }
    let moved = schema("    - {when: always, accept: Control+Shift+space, select: .next}\n")
    precondition(RimeDefaults.shiftSpaceBindings(in: schema()) == [2] && RimeDefaults.shiftSpaceBindings(in: moved) == [3])
    let freed = try RimeDefaults.freeingShiftSpace(in: "", schema: schema())
    precondition(freed == "patch:\n  key_binder/bindings/@2/when: never  # Momonga\n")
    let again = try RimeDefaults.freeingShiftSpace(in: freed, schema: schema())
    precondition(again == freed)
    let followed = try RimeDefaults.freeingShiftSpace(in: freed, schema: moved)
    precondition(followed == "patch:\n  key_binder/bindings/@3/when: never  # Momonga\n")
    let dropped = try RimeDefaults.freeingShiftSpace(in: followed, schema: "key_binder:\n  bindings: []\n")
    precondition(dropped == "patch: {}\n")
    for own in ["patch:\n  key_binder/bindings/@2/when: always\n", "patch:\n  \"key_binder/bindings\": []\n",
                "patch:\n  key_binder:\n    bindings: []\n"] {
      let kept = try RimeDefaults.freeingShiftSpace(in: own, schema: schema())
      precondition(kept == own)
    }

    // V2-E1-2: 万象's line for the filter that puts capitals first goes in once. Taking the
    // line out again gives back the file as it was. A filter list or engine of the user's own
    // stays as it is.
    let line = "  'engine/filters/@before 0': lua_filter@*momonga_filter  # Momonga\n"
    let plain = "patch:\n  switches/@3/reset: 0\n"
    let capitals = try RimeDefaults.listingFilter(in: plain)
    precondition(capitals == "patch:\n" + line + "  switches/@3/reset: 0\n")
    let twice = try RimeDefaults.listingFilter(in: capitals)
    let empty = try RimeDefaults.listingFilter(in: "")
    precondition(twice == capitals && capitals.replacingOccurrences(of: line, with: "") == plain && empty == "patch:\n" + line)
    for own in ["patch:\n  engine/filters: [uniquifier]\n", "patch:\n  'engine/filters/@before 0': simplifier\n",
                "patch:\n  engine:\n    filters: []\n", "patch:\n  \"engine/filters/@next\": uniquifier\n"] {
      let kept = try RimeDefaults.listingFilter(in: own)
      precondition(kept == own)
    }
    // V2-N3-9: 长句增强's language model line (@before 00) and this one (@before 0) go in side by side,
    // whichever comes first: neither takes, blocks or changes the other's line, and turning the
    // model off gives back the file with this line alone.
    let model = try PinyinScheme.configuringLanguageModel(in: plain, installed: true, report: false)
    for start in [model, capitals] {
      let both = try PinyinScheme.configuringLanguageModel(in: RimeDefaults.listingFilter(in: start), installed: true, report: false)
      let listed = try RimeDefaults.listingFilter(in: both)
      let rewritten = try PinyinScheme.configuringLanguageModel(in: both, installed: true, report: false)
      let off = try PinyinScheme.configuringLanguageModel(in: both, installed: false)
      precondition(both.contains(line) && both.contains("  'engine/filters/@before 00': lm_rerank_filter  # Momonga\n"), both)
      precondition(listed == both && rewritten == both && off == capitals, off)
    }
    // V2-N3-10: the model's patch leaves librime's sentences alone, which Squirrel and older
    // versions read too. The translator lines test builds wrote go with the next write, on or off.
    let leftover = "patch:\n  translator/max_sentences: 15  # Momonga\n"
      + "  translator/sentence_cutoff_threshold: 100  # Momonga\n  switches/@3/reset: 0\n"
    let cleaned = try PinyinScheme.configuringLanguageModel(in: leftover, installed: true, report: false)
    let cleanedOff = try PinyinScheme.configuringLanguageModel(in: leftover, installed: false)
    precondition(!model.contains("translator/") && cleaned == model && cleanedOff == plain, cleaned)

    // A 万象 installed before these fixes gets the patch once, at launch, and deploys it.
    let earlier = try folder("shift-space")
    let custom = earlier.rime.appendingPathComponent("wanxiang.custom.yaml")
    try Data(schema().utf8).write(to: earlier.rime.appendingPathComponent("wanxiang.schema.yaml"))
    try Data("patch:\n  switches/@3/reset: 0\n".utf8).write(to: custom)
    let asked = OSAllocatedUnfairLock(initialState: 0)
    let repair = RimeConfigManager(home: earlier.home, request: { asked.withLock { $0 += 1 }; return true })
    let first = await repair.repairWanxiangPatch()
    let second = await repair.repairWanxiangPatch()
    precondition(first == .applied && second == nil && asked.withLock { $0 } == 1)
    precondition(text(custom) == "patch:\n" + line + "  key_binder/bindings/@2/when: never  # Momonga\n  switches/@3/reset: 0\n")
    // V2-E1-3: the filter that line lists goes into the Rime folder in the same write: a listed
    // filter librime-lua can't find empties every menu, in Squirrel too. Launch brings it up to
    // date without deploying.
    let filter = earlier.rime.appendingPathComponent(MomongaFilter.path)
    precondition(text(filter) == MomongaFilter.source && MomongaFilter.update(at: earlier.rime) == nil)
    let current = await repair.repairFilter()
    try Data("-- an earlier release\n".utf8).write(to: filter)
    let updated = await repair.repairFilter()
    precondition(current == nil && updated == .applied && text(filter) == MomongaFilter.source && asked.withLock { $0 } == 1)
    let unlisted = try folder("no-filter")
    try Data("patch:\n  switches/@3/reset: 0\n".utf8).write(to: unlisted.rime.appendingPathComponent("wanxiang.custom.yaml"))
    let none = await RimeConfigManager(home: unlisted.home, request: { true }).repairFilter()
    precondition(none == nil && !FileManager.default.fileExists(atPath: unlisted.rime.appendingPathComponent(MomongaFilter.path).path))
    print("New installs: same settings in every scheme, kept choices, reset, Shift+space, capitals and launch repair passed")
  }

  // V2-W4-1: 雾凇's typo rules read 「sih 似乎」 as 「shi 是」, so they became 拼音容错, off by
  // default in both 词库. A schema installed earlier still has them in it: the first start
  // rebuilds it as a new install has it and deploys once. While the switch is on, the rules
  // go first in the one list Momonga writes, with 模糊拼音 after them.
  private static func verifyCorrection(_ home: URL) async throws {
    let fm = FileManager.default
    let local = home.appendingPathComponent("correction")
    let rime = local.appendingPathComponent("Library/Rime")
    let build = rime.appendingPathComponent("build")
    try fm.createDirectory(at: build, withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: local.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
    func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    // Upstream's layout: rules before the block stay, notes and commented-out rules sit
    // between the block's rules, and the block ends the list.
    let rules = IcePinyin.correction
    let speller = "\nspeller:\n  alphabet: zyxwvutsrqponmlkjihgfedcba\n  algebra:\n    - abbrev/^([a-z]).+$/$1/\n"
      + "    ### v u 转换\n    - derive/^([nl])ve$/$1ue/\n\n"
    let block = "    ### 自动纠错\n########## START\n    # 全拼简拼混输\n"
      + rules.prefix(2).map { "    - \($0)  # zih → zhi\n" }.joined()
      + "    # - derive/([qjx])ia$/$1ai/  # qai → qia\n########## END\n"
      + rules.dropFirst(2).map { "    # ai\n    - \($0)\n" }.joined()
    let earlier = "# Momonga (2026-12-18): isolated full-pinyin configuration without Lua.\nschema:\n  schema_id: momonga_ice\n"
      + speller + block
    guard let rebuilt = IcePinyin.schema(from: earlier), let again = IcePinyin.schema(from: rebuilt.text) else {
      preconditionFailure("The schema has a speller section")
    }
    precondition(rebuilt.removed == rules && rebuilt.text.hasSuffix(speller) && !rebuilt.text.contains("derive/^([wghk])ai$"))
    precondition(again.text == rebuilt.text && again.removed.isEmpty)
    precondition(IcePinyin.schema(from: "schema:\n  schema_id: momonga_ice\n") == nil)

    let schema = rime.appendingPathComponent("momonga_ice.schema.yaml")
    let asked = OSAllocatedUnfairLock(initialState: 0)
    let manager = RimeConfigManager(home: local, request: { asked.withLock { $0 += 1 }; return true })
    let missing = await manager.regenerateIceSchema()
    try Data(earlier.utf8).write(to: schema)
    let first = await manager.regenerateIceSchema()
    let second = await manager.regenerateIceSchema()
    precondition(missing == nil && first == .applied && second == nil && asked.withLock { $0 } == 1)
    precondition(text(schema) == rebuilt.text)
    // While the input method isn't running, the rebuilt schema waits for its next start.
    try Data(earlier.utf8).write(to: schema)
    let waiting = await RimeConfigManager(home: local, request: { nil }).regenerateIceSchema()
    precondition(waiting == .deferred && text(schema) == rebuilt.text)

    // Off by default. On, the rules come first; 模糊拼音 joins the same list after them.
    try Data("schema_list:\n  - schema: momonga_ice\n".utf8).write(to: build.appendingPathComponent("default.yaml"))
    try Data("schema:\n  schema_id: momonga_ice\n".utf8).write(to: build.appendingPathComponent("momonga_ice.schema.yaml"))
    precondition(!manager.inputDefaults(for: .scheme(.ice)).enableCorrection)
    precondition(!manager.inputDefaults(for: .scheme(.wanxiang)).enableCorrection)
    let custom = rime.appendingPathComponent("momonga_ice.custom.yaml")
    func list() -> String? { RimePatchText.values(in: text(custom))[FuzzyPinyinPair.patchKey] }
    var draft = manager.loadSnapshot()
    precondition(draft.target == .scheme(.ice) && draft.canEditFuzzyPinyin && !draft.enableCorrection)
    draft.enableCorrection = true
    let on = await manager.save(draft)
    precondition(on == .applied && list() == FuzzyPinyinPair.encode([], correction: rules) && manager.loadSnapshot() == draft)
    draft.fuzzyPinyin = [.z, .r]
    let both = await manager.save(draft)
    precondition(both == .applied && list() == FuzzyPinyinPair.encode([.z, .r], correction: rules))
    precondition(manager.loadSnapshot() == draft && !text(custom).contains("enable_correction"))
    draft.enableCorrection = false
    let off = await manager.save(draft)
    precondition(off == .applied && list() == FuzzyPinyinPair.encode([.z, .r]) && manager.loadSnapshot() == draft)
    // 恢复默认 turns it off and leaves no list behind.
    draft.enableCorrection = true
    _ = await manager.save(draft)
    let reset = await manager.save(manager.inputDefaults(for: .scheme(.ice)), resetting: .inputMethod)
    let restored = manager.loadSnapshot()
    precondition(reset == .applied && list() == nil && !restored.enableCorrection && restored.fuzzyPinyin.isEmpty)
    print("拼音容错: off by default, rules first in the one list, earlier schemas rebuilt once passed")
  }

  // V2.1-ICE-1: 长句增强 with 雾凇, one setting for both 词库. Its lines go into the file of each 词库 that
  // is there, only while a form of the model is installed; 雾凇's also name its character table,
  // 万象's never do. Turning it on again changes nothing, off takes out exactly those lines, and a
  // model batch with 雾凇 alone writes no file of 万象's. Switching between the 词库 keeps one copy
  // of the lines in each file. Removing 万象 while 雾凇 is in use leaves the model's files, the
  // plugin's status and 雾凇's lines. 恢复默认 and an imported backup follow the model's files.
  private static func verifyIceLanguageModel(_ home: URL) async throws {
    let fm = FileManager.default
    let local = home.appendingPathComponent("ice-model")
    let rime = local.appendingPathComponent("Library/Rime")
    try fm.createDirectory(at: rime.appendingPathComponent("build"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: local.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
    func url(_ path: String) -> URL { rime.appendingPathComponent(path) }
    func write(_ path: String, _ text: String) throws {
      try fm.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url(path))
    }
    func text(_ path: String) -> String? { try? String(contentsOf: url(path), encoding: .utf8) }
    func count(_ path: String, _ key: String) -> Int { (text(path) ?? "").components(separatedBy: key).count - 1 }
    func sparse(_ target: URL, _ size: Int64) throws {
      try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      precondition(fm.createFile(atPath: target.path, contents: nil))
      let handle = try FileHandle(forWritingTo: target)
      try handle.truncate(atOffset: UInt64(size))
      try handle.close()
    }
    let manager = RimeConfigManager(home: local, request: { true })
    // A batch as the app runs one: the model's files of `form`, the 词库 `selection` chooses.
    func batch(model form: LanguageModel.Form? = nil, selection: PinyinScheme? = nil) throws {
      let stage = local.appendingPathComponent("stage-" + UUID().uuidString)
      try fm.createDirectory(at: stage, withIntermediateDirectories: true)
      var install = WanxiangInstall(root: rime, stage: stage)
      install.selection = selection
      if let form {
        for file in LanguageModel.files(form) {
          let source = stage.appendingPathComponent(UUID().uuidString)
          try sparse(source, file.size)
          install.files[file.path] = source
        }
        install.modelForm = form
      }
      var undo = WanxiangInstall.Rollback()
      _ = try install.commit(&undo, manager: manager)
    }
    // What the input method deploys.
    func activate(_ scheme: PinyinScheme) throws {
      try write("build/default.yaml", "schema_list:\n  - schema: \(scheme.id)\n")
      try write("build/\(scheme.id).schema.yaml", "schema:\n  schema_id: \(scheme.id)\n")
    }
    let ice = PinyinScheme.ice.customFile, wanxiang = PinyinScheme.wanxiang.customFile
    let on = LanguageModel.available
    // The lines, in this order, right after `patch:`. Nothing on Intel.
    func lines(_ scheme: PinyinScheme) -> String {
      guard on else { return "" }
      let keys = ["'engine/filters/@before 00': lm_rerank_filter", "lm_rerank/model: lm_rerank/gpt2.gguf"]
        + (scheme == .ice ? ["lm_rerank/characters: momonga_ice/cn_dicts/8105.dict.yaml"] : [])
        + (Edition.current == .developer ? ["lm_rerank/report: true"] : [])
      return keys.map { "  \($0)  # Momonga\n" }.joined()
    }
    precondition(PinyinScheme.wanxiang.languageModelCharacters == nil)
    precondition(IcePinyin.ownedPaths.contains(IcePinyin.characterTable))
    for (path, contents) in ["momonga_ice.schema.yaml": "schema:\n  schema_id: momonga_ice\n",
                             "momonga_ice.dict.yaml": "---\nname: momonga_ice\n...\n",
                             "personal.dict.yaml": PersonalDictionary.empty,
                             IcePinyin.characterTable: "---\nname: 8105\n...\n"] {
      try write(path, contents)
    }
    try activate(.ice)
    let own = "patch:\n  menu/page_size: 7\n", withLines = "patch:\n" + lines(.ice) + "  menu/page_size: 7\n"
    try write(ice, own)

    // 雾凇 alone, either form.
    for form in LanguageModel.Form.allCases {
      try batch(model: form)
      precondition(text(ice) == withLines, text(ice) ?? "")
      try batch(model: form)
      precondition(text(ice) == withLines && text(wanxiang) == nil, text(ice) ?? "")
      try WanxiangInstall.removeBoost(at: rime)
      precondition(text(ice) == own && LanguageModel.installed(at: rime).isEmpty && !fm.fileExists(atPath: url("lm_rerank").path))
    }
    // Without a file of its own yet, 雾凇 gets one with the lines, and an empty patch when they go.
    try fm.removeItem(at: url(ice))
    try batch(model: .cpu)
    precondition(text(ice) == (on ? "patch:\n" + lines(.ice) : nil), text(ice) ?? "")
    try WanxiangInstall.removeBoost(at: rime)
    precondition(text(ice) == (on ? "patch: {}\n" : nil), text(ice) ?? "")
    try write(ice, own)

    // With 万象 there too: its own lines in its own file, as before, without a table.
    try write("wanxiang.schema.yaml", "schema:\n  schema_id: wanxiang\n")
    try write("wanxiang.dict.yaml", "---\nname: wanxiang\nimport_tables:\n  - personal\n...\n")
    try write(wanxiang, "patch:\n  switches/@3/reset: 1\n")
    try batch(model: .cpu)
    precondition(text(ice) == withLines && (text(wanxiang) ?? "").contains(lines(.wanxiang)), text(wanxiang) ?? "")
    precondition(count(wanxiang, "lm_rerank_filter") == (on ? 1 : 0) && count(wanxiang, "lm_rerank/characters") == 0)
    // Switching back and forth: one copy of the lines in each file, the table only in 雾凇's.
    for target in [PinyinScheme.wanxiang, .ice, .wanxiang, .ice, .wanxiang, .ice] {
      try batch(selection: target)
      try activate(target)
      precondition(PinyinScheme.selectedInPatch(text("default.custom.yaml") ?? "") == target)
      for scheme in PinyinScheme.allCases {
        precondition(count(scheme.customFile, "lm_rerank_filter") == (on ? 1 : 0), text(scheme.customFile) ?? "")
        precondition(count(scheme.customFile, "lm_rerank/model") == (on ? 1 : 0))
        precondition(count(scheme.customFile, "lm_rerank/characters") == (on && scheme == .ice ? 1 : 0))
      }
    }
    precondition(text(ice) == withLines)

    // Removing 万象 while 雾凇 is in use.
    try write(LanguageModel.statusPath, "running cpu\n")
    let iceBefore = text(ice), modelBefore = LanguageModel.installed(at: rime)
    try WanxiangInstall.removeInactiveScheme(.wanxiang, at: rime)
    precondition(!fm.fileExists(atPath: url("wanxiang.schema.yaml").path) && modelBefore == [.cpu])
    precondition(LanguageModel.installed(at: rime) == modelBefore && text(LanguageModel.statusPath) == "running cpu\n")
    precondition(text(ice) == iceBefore)

    // 恢复默认: the lines once while the model is here, none once its files are gone.
    try fm.createDirectory(at: manager.settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(AppSettings()).write(to: manager.settingsFile)
    let defaults = manager.inputDefaults(for: .scheme(.ice))
    let kept = await manager.save(defaults, resetting: .all)
    precondition(kept == .applied && count(ice, "lm_rerank_filter") == (on ? 1 : 0) && count(ice, "lm_rerank/characters") == (on ? 1 : 0), text(ice) ?? "")
    try WanxiangInstall.removeModel(except: nil, at: rime)
    let gone = await manager.save(defaults, resetting: .all)
    precondition(gone == .applied && count(ice, "lm_rerank") == 0, text(ice) ?? "")

    // An imported backup: lines from a Mac with the model go where it isn't, and come where it is.
    try write(ice, own)
    try batch(model: .cpu)
    let withModel = local.appendingPathComponent("with-model.zip"), withoutModel = local.appendingPathComponent("without-model.zip")
    _ = try manager.exportBackup(to: withModel).get()
    try WanxiangInstall.removeBoost(at: rime)
    _ = try manager.exportBackup(to: withoutModel).get()
    _ = try await manager.restoreBackup(manager.previewBackup(from: withModel, current: AppSettings())).get()
    precondition(text(ice) == own, text(ice) ?? "")
    try batch(model: .cpu)
    try write(ice, own)
    _ = try await manager.restoreBackup(manager.previewBackup(from: withoutModel, current: AppSettings())).get()
    precondition(text(ice) == withLines, text(ice) ?? "")
    print("长句增强 with 雾凇: its lines and table in 雾凇's file, off, switching, 万象 removed, 恢复默认 and backups passed")
  }

  // 拼音方式 and 繁体字: one setting each for both 词库, written to 万象's and 雾凇's files, full
  // pinyin and off by default and after 恢复默认. 模糊拼音 goes before a 双拼 layout's own rules, and
  // 雾凇 keeps 拼音容错 for going back to full pinyin. Rules of the user's own show 自定义 and stay
  // until a layout is picked there. A choice made with the built-in pinyin waits in the 词库 files.
  // V2-W5-1: 万象's typo rules go while 拼音容错 is off, from the first start and after updates.
  // Backups carry both choices.
  private static func verifyPinyinLayout(_ home: URL) async throws {
    let fm = FileManager.default
    let local = home.appendingPathComponent("pinyin-layout")
    let rime = local.appendingPathComponent("Library/Rime")
    try fm.createDirectory(at: rime.appendingPathComponent("build"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: local.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
    func url(_ path: String) -> URL { rime.appendingPathComponent(path) }
    func write(_ path: String, _ text: String) throws {
      try fm.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url(path))
    }
    func text(_ path: String) -> String { (try? String(contentsOf: url(path), encoding: .utf8)) ?? "" }
    func values(_ path: String) -> [String: String] { RimePatchText.values(in: text(path)) }
    func activate(_ id: String) throws {
      try write("build/default.yaml", "schema_list:\n  - schema: \(id)\n")
      try write("build/\(id).schema.yaml", "schema:\n  schema_id: \(id)\n")
    }
    let ice = "momonga_ice.custom.yaml", wanxiang = "wanxiang.custom.yaml", bundled = "luna_pinyin_simp.custom.yaml"
    // 万象's full-pinyin rules drop tones at `index`, then come the typo rules.
    func algebra(_ index: Int) -> String {
      let rules = ["xform/Ⅰ//"] + Array(repeating: "derive/^x$/y/", count: index - 1) + [WanxiangAlgebra.toneless]
        + WanxiangAlgebra.correction
      return "base:\n  全拼:\n    __append:\n" + rules.map { "      - \($0)\n" }.joined()
    }
    func fixed(_ index: Int, _ pairs: Set<FuzzyPinyinPair> = []) -> String {
      "{__patch: ['wanxiang_algebra:/base/全拼', {'@\(index)': 'erase/^$/', __append: "
        + PinyinSpelling.list([WanxiangAlgebra.toneless] + FuzzyPinyinPair.rules(pairs)) + "}]}"
    }
    let installed = [
      "wanxiang.schema.yaml": "schema:\n  schema_id: wanxiang\n",
      "wanxiang.dict.yaml": "---\nname: wanxiang\nimport_tables:\n  - personal\n...\n",
      "custom_phrase.dict.yaml": "---\nname: custom_phrase\n...\n",
      "personal.dict.yaml": "---\nname: personal\nversion: \"1\"\nsort: by_weight\n...\n",
      "dicts/zi.dict.yaml": "---\nname: zi\n...\n",
      WanxiangAlgebra.fileName: algebra(3),
    ]
    for (path, contents) in installed { try write(path, contents) }
    let asked = OSAllocatedUnfairLock(initialState: 0)
    let manager = RimeConfigManager(home: local, request: { asked.withLock { $0 += 1 }; return true })
    precondition(manager.isWanxiangInstalled())

    // The first start leaves out 万象's typo rules in a file from an earlier version, once.
    // 1.4.1's translator/enable_correction: true means 拼音容错 is on, and rules of the user's own
    // stay as they are.
    try write(wanxiang, "patch:\n  switches/@3/reset: 1\n")
    let first = await manager.recomposeWanxiangSpelling()
    let second = await manager.recomposeWanxiangSpelling()
    precondition(first == .applied && second == nil && asked.withLock { $0 } == 1)
    let start = "patch:\n  speller/algebra: \(fixed(3))\n  switches/@3/reset: 1\n"
    precondition(text(wanxiang) == start && fixed(3).contains(#"(.+)(\d)"#))
    for kept in ["patch:\n  translator/enable_correction: true\n", "patch:\n  speller/algebra/+: ['derive/^x$/y/']\n",
                 "patch:\n  speller/algebra: {__patch: ['wanxiang_algebra:/base/全拼']}\n"] {
      try write(wanxiang, kept)
      let unchanged = await manager.recomposeWanxiangSpelling()
      precondition(unchanged == nil && text(wanxiang) == kept)
    }
    try write(wanxiang, start)

    // Full pinyin and simplified characters by default, in every 词库.
    for target in [RimeSettingsSnapshot.Target.scheme(.ice), .scheme(.wanxiang), .bundled, nil] {
      let defaults = manager.inputDefaults(for: target)
      precondition(defaults.pinyinLayout == .full && !defaults.traditional)
    }

    // 雾凇: the layout, 模糊拼音 before it, 繁体字, and 拼音容错 kept for full pinyin. 万象's file gets
    // the layout and 繁体字, and keeps its own 模糊拼音 and 拼音容错.
    try activate("momonga_ice")
    var draft = manager.loadSnapshot()
    precondition(draft.target == .scheme(.ice) && draft.pinyinLayout == .full && !draft.traditional && draft.canEditFuzzyPinyin)
    draft.pinyinLayout = .flypy
    draft.fuzzyPinyin = [.z, .r]
    draft.enableCorrection = true
    draft.traditional = true
    let picked = await manager.save(draft)
    precondition(picked == .applied && manager.loadSnapshot() == draft)
    let flypy = IcePinyin.layout(.flypy)!
    var saved = values(ice)
    precondition(saved["speller/algebra"] == PinyinSpelling.list(FuzzyPinyinPair.layoutRules([.z, .r]) + flypy.algebra))
    precondition(saved["translator/preedit_format"] == PinyinSpelling.list(flypy.preedit))
    precondition(saved["momonga/correction"] == "true" && saved["switches/@2/reset"] == "1")
    precondition(saved["speller/algebra/+"] == nil && saved["speller/alphabet"] == nil)
    precondition(text(wanxiang) == "patch:\n  switches/@7/reset: 1\n  speller/algebra: {__patch: ['wanxiang_algebra:/base/小鹤双拼']}\n"
      + "  switches/@3/reset: 1\n")
    draft.pinyinLayout = .mspy
    _ = await manager.save(draft)
    precondition(values(ice)["speller/alphabet"] == "'" + PinyinSpelling.iceSemicolonAlphabet + "'")
    precondition(values(wanxiang)["speller/algebra"] == "{__patch: ['wanxiang_algebra:/base/微软双拼']}")
    draft.pinyinLayout = .full
    draft.traditional = false
    _ = await manager.save(draft)
    saved = values(ice)
    precondition(saved["speller/algebra/+"] == FuzzyPinyinPair.encode([.z, .r], correction: IcePinyin.correction))
    for key in ["speller/algebra", "translator/preedit_format", "momonga/correction", "speller/alphabet", "switches/@2/reset"] {
      precondition(saved[key] == nil, key)
    }
    precondition(text(wanxiang) == start && manager.loadSnapshot() == draft)

    // 万象: 模糊拼音 goes before the layout's rules. Back in full pinyin, upstream's typo rules stay
    // while 拼音容错 is on and go when it is off. 雾凇's file follows the layout only.
    try activate("wanxiang")
    var other = manager.loadSnapshot()
    precondition(other.target == .scheme(.wanxiang) && other.pinyinLayout == .full && other.fuzzyPinyin.isEmpty)
    other.pinyinLayout = .ziguang
    other.fuzzyPinyin = [.an]
    other.enableCorrection = true
    _ = await manager.save(other)
    precondition(manager.loadSnapshot() == other && values(wanxiang)["translator/enable_correction"] == "true")
    precondition(values(wanxiang)["speller/algebra"]
      == "{__patch: [{__append: " + PinyinSpelling.list(FuzzyPinyinPair.layoutRules([.an])) + "}, 'wanxiang_algebra:/base/紫光双拼']}")
    precondition(PinyinSpelling.ice(values(ice)) == PinyinSpelling(layout: .ziguang, pairs: [.z, .r], correction: true))
    other.pinyinLayout = .full
    _ = await manager.save(other)
    precondition(values(wanxiang)["speller/algebra"] == nil && values(wanxiang)["speller/algebra/+"] == FuzzyPinyinPair.encode([.an]))
    other.enableCorrection = false
    _ = await manager.save(other)
    precondition(values(wanxiang)["speller/algebra"] == fixed(3, [.an]) && values(wanxiang)["speller/algebra/+"] == nil)
    precondition(manager.loadSnapshot() == other && PinyinSpelling.ice(values(ice))?.layout == .full)

    // The built-in pinyin stays full pinyin: the choice waits in both 词库 files.
    try activate("luna_pinyin_simp")
    let builtIn = text(bundled)
    var waiting = manager.loadSnapshot()
    precondition(waiting.target == .bundled && waiting.pinyinLayout == .full && !waiting.traditional)
    waiting.pinyinLayout = .abc
    waiting.traditional = true
    _ = await manager.save(waiting)
    precondition(manager.loadSnapshot() == waiting && text(bundled) == builtIn)
    precondition(PinyinSpelling.ice(values(ice))?.layout == .abc && PinyinSpelling.wanxiang(values(wanxiang))?.spelling.layout == .abc)
    precondition(values(ice)["switches/@2/reset"] == "1" && values(wanxiang)["switches/@7/reset"] == "1")
    precondition(manager.snapshot(for: .scheme(.ice)).pinyinLayout == .abc && manager.snapshot(for: .scheme(.wanxiang)).traditional)

    // 恢复默认 sets full pinyin and turns 繁体字 off in both files.
    let reset = await manager.save(manager.inputDefaults(for: .bundled), resetting: .inputMethod)
    precondition(reset == .applied && manager.loadSnapshot().pinyinLayout == .full && !manager.loadSnapshot().traditional)
    precondition(PinyinSpelling.ice(values(ice))?.layout == .full && values(ice)["switches/@2/reset"] == nil)
    precondition(values(wanxiang)["speller/algebra"] == fixed(3, [.an]) && values(wanxiang)["switches/@7/reset"] == nil)
    try activate("momonga_ice")
    draft = manager.loadSnapshot()
    draft.pinyinLayout = .jiajia
    draft.traditional = true
    _ = await manager.save(draft)
    _ = await manager.save(manager.inputDefaults(for: .scheme(.ice)), resetting: .inputMethod)
    precondition(PinyinSpelling.ice(values(ice)) == PinyinSpelling() && values(ice)["switches/@2/reset"] == nil)
    precondition(PinyinSpelling.wanxiang(values(wanxiang))?.spelling.layout == .full && values(wanxiang)["switches/@7/reset"] == nil)

    // Rules of the user's own show 自定义 and stay through other changes and 恢复默认. A layout
    // picked there replaces them; the other file's own rules stay.
    let own = "patch:\n  speller/algebra:\n    - erase/^xx$/\n    - xform/^x/y/  # mine\n"
    let wanxiangOwn = "patch:\n  speller/algebra/+:\n    - derive/^zh/z/  # mine\n"
    try write(ice, own)
    try write(wanxiang, wanxiangOwn)
    var mine = manager.loadSnapshot()
    precondition(mine.pinyinLayout == nil && !mine.canEditFuzzyPinyin)
    mine.asciiPunctuation = true
    mine.traditional = true
    _ = await manager.save(mine)
    precondition(text(ice).contains(String(own.dropFirst("patch:\n".count))) && manager.loadSnapshot() == mine)
    precondition(text(wanxiang).hasSuffix(String(wanxiangOwn.dropFirst("patch:\n".count))))
    _ = await manager.save(manager.inputDefaults(for: .scheme(.ice)), resetting: .inputMethod)
    precondition(text(ice).contains(String(own.dropFirst("patch:\n".count))) && manager.loadSnapshot().pinyinLayout == nil)
    mine = manager.loadSnapshot()
    mine.pinyinLayout = .sogou
    _ = await manager.save(mine)
    precondition(PinyinSpelling.ice(values(ice)) == PinyinSpelling(layout: .sogou) && !text(ice).contains("# mine"))
    precondition(text(wanxiang).hasSuffix(String(wanxiangOwn.dropFirst("patch:\n".count))))
    precondition(manager.loadSnapshot().pinyinLayout == .sogou && manager.loadSnapshot().canEditFuzzyPinyin)
    try write(wanxiang, start)

    // A 万象 update keeps both choices, and the typo rules go where the new release has them.
    func update(_ index: Int) throws {
      let stage = local.appendingPathComponent(UUID().uuidString)
      try fm.createDirectory(at: stage, withIntermediateDirectories: true)
      var batch = WanxiangInstall(root: rime, stage: stage)
      batch.hasSchema = true
      for (path, contents) in [("wanxiang.schema.yaml", installed["wanxiang.schema.yaml"]!),
                               ("wanxiang.dict.yaml", installed["wanxiang.dict.yaml"]!), (WanxiangAlgebra.fileName, algebra(index))] {
        let source = stage.appendingPathComponent(UUID().uuidString)
        try Data(contents.utf8).write(to: source)
        batch.files[path] = source
      }
      var undo = WanxiangInstall.Rollback()
      _ = try batch.commit(&undo, manager: manager)
    }
    try update(5)
    precondition(values(wanxiang)["speller/algebra"] == fixed(5) && values(wanxiang)["switches/@3/reset"] == "1")
    try activate("wanxiang")
    other = manager.loadSnapshot()
    other.pinyinLayout = .flypy
    other.traditional = true
    _ = await manager.save(other)
    let chosen = text(wanxiang)
    try update(4)
    precondition(text(wanxiang) == chosen && manager.loadSnapshot() == other)

    // Backups carry both. A full-pinyin file restored under another release follows its rules.
    let archive = local.appendingPathComponent("layout.zip")
    _ = try manager.exportBackup(to: archive).get()
    _ = await manager.save(manager.inputDefaults(for: .scheme(.wanxiang)), resetting: .inputMethod)
    precondition(manager.loadSnapshot().pinyinLayout == .full && !manager.loadSnapshot().traditional)
    let preview = try manager.previewBackup(from: archive, current: AppSettings())
    _ = try await manager.restoreBackup(preview).get()
    let restored = manager.loadSnapshot()
    precondition(restored.pinyinLayout == .flypy && restored.traditional && text(wanxiang) == chosen)
    precondition(manager.snapshot(for: .scheme(.ice)).pinyinLayout == .flypy && manager.snapshot(for: .scheme(.ice)).traditional)
    _ = await manager.save(manager.inputDefaults(for: .scheme(.wanxiang)), resetting: .inputMethod)
    let fullArchive = local.appendingPathComponent("full.zip")
    _ = try manager.exportBackup(to: fullArchive).get()
    precondition(values(wanxiang)["speller/algebra"] == fixed(4))
    try write(WanxiangAlgebra.fileName, algebra(6))
    _ = try await manager.restoreBackup(manager.previewBackup(from: fullArchive, current: AppSettings())).get()
    precondition(values(wanxiang)["speller/algebra"] == fixed(6))
    print("拼音方式 and 繁体字: both 词库 files, 恢复默认, 自定义, the built-in pinyin, updates and backups passed")
  }

  // V2-T5-7: a personal word takes its reading from the scheme's dictionaries, the whole
  // phrase first, so 银行 is yin hang rather than the yin xing of its characters one by one.
  // Words saved before the dictionaries arrive are looked up again, and the user can set a
  // reading. Only the two examples are preset, and several words can be added at once.
  @MainActor private static func verifyPersonalReadings(_ home: URL) async throws {
    let fm = FileManager.default
    let local = home.appendingPathComponent("personal-readings")
    let rime = local.appendingPathComponent("Library/Rime")
    try fm.createDirectory(at: rime.appendingPathComponent("dicts"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: local.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
    let dict = rime.appendingPathComponent("personal.dict.yaml")
    func text() -> String { (try? String(contentsOf: dict, encoding: .utf8)) ?? "" }
    func reading(_ code: String, user: Bool = false) -> PersonalDictionary.Reading {
      PersonalDictionary.Reading(code: code, setByUser: user)
    }
    let config = RimeConfigManager(home: local, request: { true })
    try Data("---\nname: wanxiang\nimport_tables:\n  - dicts/jichu\n...\n".utf8)
      .write(to: rime.appendingPathComponent("wanxiang.dict.yaml"))
    let early = await config.syncTermsToPersonalDict(["银行", "音乐", "银行行长"])
    precondition(early == .saved(included: 3, skipped: 0, hasScheme: true) && !text().contains("yin hang"))
    try Data("""
      ---
      name: jichu
      ...
      银行\tyín xíng\t1
      银行\tyín háng\t9
      音乐\tyīn yuè\t5
      重庆\tchóng qìng\t5
      银行行长\tyín háng háng zhǎng\t2

      """.utf8).write(to: rime.appendingPathComponent("dicts/jichu.dict.yaml"))
    try config.integratePinyin(at: rime, scheme: .wanxiang)
    precondition(config.personalReading(for: "银行") == reading("yin hang"))
    precondition(config.personalReading(for: "音乐") == reading("yin yue"))
    precondition(config.personalReading(for: "银行行长") == reading("yin hang hang zhang"))

    precondition(AppSettings.defaultPersonalTerms == ["小飞鼠", "Momonga"])
    let older = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"personalTerms":["ChatGPT","SwiftUI"]}"#.utf8))
    precondition(older.personalTerms == ["ChatGPT", "SwiftUI"])
    let coordinator = DictationCoordinator(
      testRimeConfig: config, testStore: SettingsStore(base: local.appendingPathComponent("Library/Application Support")))
    let added = coordinator.addPersonalTerms("银行\n音乐\r\n\n 重庆火锅 \nmomonga\n银行")
    await coordinator.syncTermsNow()
    precondition(added == 3 && coordinator.settings.personalTerms == ["小飞鼠", "Momonga", "银行", "音乐", "重庆火锅"])
    precondition(coordinator.termReading("重庆火锅") == reading("chong qing huo guo"))
    guard case .saved(included: _, skipped: 0, hasScheme: true)? = coordinator.termSync else { preconditionFailure("Terms did not sync") }

    let refused = coordinator.setTermReading("yinhang", for: "银行")
    precondition(!refused && coordinator.termSync == .invalidReading)
    precondition(coordinator.setTermReading("Yín Xíng", for: "银行"))
    await coordinator.syncTermsNow()
    precondition(coordinator.termReading("银行") == reading("yin xing", user: true))
    coordinator.addPersonalTerm("长大")
    await coordinator.syncTermsNow()
    precondition(text().contains("# READINGS SET BY THE USER\n银行\tyin xing\t1000\n# END"))
    precondition(coordinator.termReading("长大")?.setByUser == false)
    precondition(coordinator.setTermReading(" ", for: "银行"))
    await coordinator.syncTermsNow()
    precondition(coordinator.termReading("银行") == reading("yin hang") && !text().contains("SET BY THE USER"))
    precondition(coordinator.setTermReading("yin xing", for: "银行"))
    coordinator.updateSettings { $0.personalTerms.removeAll { $0 == "银行" } }
    await coordinator.syncTermsNow()
    precondition(coordinator.termReading("银行") == nil && !text().contains("银行\t"))
    coordinator.addPersonalTerm("银行")
    await coordinator.syncTermsNow()
    precondition(coordinator.termReading("银行") == reading("yin hang"))
    print("Personal dictionary: readings from the dictionaries, readings set by the user, presets and adding several passed")
  }

  /// A backup's settings bring their personal words, and typing gets those words too, not the old ones.
  @MainActor private static func verifyImportedWords(_ home: URL) async throws {
    let fm = FileManager.default
    let local = home.appendingPathComponent("imported-words")
    try fm.createDirectory(at: local.appendingPathComponent("Library/Rime"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: local.appendingPathComponent("Library/Input Methods"),
                              withDestinationURL: home.appendingPathComponent("Library/Input Methods"))
    let dict = local.appendingPathComponent("Library/Rime/personal.dict.yaml")
    func text() -> String { (try? String(contentsOf: dict, encoding: .utf8)) ?? "" }
    let config = RimeConfigManager(home: local, request: { true })
    let coordinator = DictationCoordinator(
      testRimeConfig: config, testStore: SettingsStore(base: local.appendingPathComponent("Library/Application Support")))
    coordinator.addPersonalTerm("Quokka")
    await coordinator.syncTermsNow()
    precondition(text().contains("Quokka\tquokka"), text())

    var saved = AppSettings()
    saved.personalTerms = ["Okapi"]
    let stage = local.appendingPathComponent("backup")
    try fm.createDirectory(at: stage.appendingPathComponent("app"), withIntermediateDirectories: true)
    try JSONEncoder().encode(saved).write(to: stage.appendingPathComponent("app/settings.json"))
    let archive = local.appendingPathComponent("backup.zip")
    try ReleaseVerifier.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", stage.path, archive.path])
    let preview = try config.previewBackup(from: archive, current: coordinator.settings)
    guard case .success = await coordinator.importConfiguration(preview) else { preconditionFailure("Import failed") }
    await coordinator.termWriter?.value
    precondition(coordinator.settings.personalTerms == ["Okapi"])
    precondition(text().contains("Okapi\tokapi") && !text().contains("Quokka"), "Typing kept the old words: \(text())")
    print("Importing a backup writes its personal words for typing")
  }

  // 鼠须管 shares the Rime folder. It is found by its bundle identifier in the user's or the
  // system's Input Methods folder, whatever the app is called. Other input methods don't count.
  private static func verifySquirrel(_ home: URL) throws {
    let fm = FileManager.default
    let local = home.appendingPathComponent("squirrel")
    let manager = RimeConfigManager(home: local, request: { true })
    func app(_ path: String, _ id: String) throws -> URL {
      let contents = local.appendingPathComponent(path).appendingPathComponent("Contents")
      try fm.createDirectory(at: contents, withIntermediateDirectories: true)
      try (["CFBundleIdentifier": id] as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
      return local.appendingPathComponent(path)
    }
    precondition(manager.installedSquirrel() == nil)
    _ = try app("Library/Input Methods/Momonga.app", InputMethodActivation.bundleID)
    _ = try app("System/Library/Input Methods/Squirrel.app", "org.example.other")
    precondition(manager.installedSquirrel() == nil)
    let user = try app("Library/Input Methods/鼠鬚管.app", RimeConfigManager.squirrelBundleID)
    precondition(manager.installedSquirrel()?.lastPathComponent == user.lastPathComponent)
    try fm.removeItem(at: user)
    let system = try app("System/Library/Input Methods/Squirrel 1.0.app", RimeConfigManager.squirrelBundleID)
    precondition(manager.installedSquirrel()?.lastPathComponent == system.lastPathComponent)
    print("Squirrel detection passed")
  }

  private static func verifyOnboardingGuide() {
    precondition(GuideStep.allCases == [.enable, .scheme, .voice, .engine])

    var full = GuideRoute(start: 0)
    for expected in GuideStep.allCases.dropFirst() {
      full.advance()
      precondition(full.step == expected)
    }
    full.advance()
    precondition(full.step == .engine)
    full.back()
    precondition(full.step == .voice)

    // Default settings start with polish off (.raw) so skipped onboarding never arms unconfigured cloud LLM.
    precondition(AppSettings().polishMode == .raw)

    // First-time enabling a polish mode while on Local ASR defaults to a local provider.
    var localFirst = AppSettings()
    localFirst.asrProvider = .appleSpeech
    localFirst.polishMode = .raw
    localFirst.switchPolishMode(to: .smart)
    precondition(localFirst.isLocalPolish)

    // Vocabulary destination accurately reports when cloud ASR does not support hotwords and polish is off.
    var dashRaw = AppSettings()
    dashRaw.asrProvider = .dashscopeRealtime
    dashRaw.allowCloudVocabulary = true
    dashRaw.polishMode = .raw
    precondition(!dashRaw.vocabularyDestination.contains("dashscope.aliyuncs.com"))
    precondition(!dashRaw.hasCloudVocabularyConsumer)

    // Doubao built-in polish runs on Doubao's server, not on-device.
    var doubaoBuiltIn = AppSettings()
    doubaoBuiltIn.asrProvider = .doubao
    doubaoBuiltIn.polishMode = .light
    doubaoBuiltIn.llmProvider = .asrBuiltIn
    precondition(doubaoBuiltIn.transcriptDestination == doubaoBuiltIn.audioDestination)
    doubaoBuiltIn.polishMode = .raw
    precondition(doubaoBuiltIn.transcriptDestination != doubaoBuiltIn.audioDestination)
  }
}
