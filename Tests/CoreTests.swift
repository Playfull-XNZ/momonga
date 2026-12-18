import Foundation

private final class Sink: ASRSession {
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
    HotKeyManagerTests.run()
    try verifyShortcutSettings()
    verifyShortcutSessions()
    print("Multiple shortcut registration, migration, conflicts and overlapping presses passed")
    try await ProviderTests.run()
    print("Provider, credential, final result and shortcut tests passed")
    verifyAudio()
    print("Audio ordering, early release and overflow tests passed")
    let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try await verifyRime(home)
    try await verifyBackup(home)
    verifyOnboardingGuide()
    print("Rime configuration, rollback, backup and onboarding tests passed")
  }

  private static func verifyShortcutSettings() throws {
    let legacy = Data(#"{"hotKey":{"keyCode":63,"carbonModifiers":0},"triggerMode":"toggle"}"#.utf8)
    var settings = try JSONDecoder().decode(AppSettings.self, from: legacy)
    precondition(settings.hotKeys == [.fnSpec] && settings.triggerMode == .toggle)
    settings.hotKeys = [.rightOptionSpec, .fnSpec, .defaultSpec, .rightCommandSpec, .fnSpec]
    let keys = settings.hotKeys
    precondition(keys == [.rightOptionSpec, .fnSpec, .defaultSpec, .rightCommandSpec])
    let data = try JSONEncoder().encode(settings)
    let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
    precondition(decoded.hotKeys == keys && !decoded.onlyHoldShortcuts)
    precondition(decoded.effectiveTrigger(for: .rightOptionSpec) == .hold)
    precondition(decoded.effectiveTrigger(for: .fnSpec) == .toggle)
    precondition(decoded.effectiveTrigger(for: .defaultSpec) == .toggle)
    settings.hotKeys.removeFirst()
    precondition(settings.hotKey == .fnSpec)
    settings.hotKeys = [.rightCommandSpec, .rightOptionSpec]
    precondition(settings.onlyHoldShortcuts)
    let invalid = HotKeySpec(keyCode: 0, carbonModifiers: 0)
    settings.hotKeys = [invalid, .fnSpec, HotKeySpec(keyCode: 12, carbonModifiers: .max)]
    precondition(settings.hotKeys == [.fnSpec])
    settings.hotKeys = []
    precondition(settings.hotKeys == [.defaultSpec])
  }

  private static func verifyShortcutSessions() {
    var session = DictationShortcutSession.idle
    for mode in TriggerMode.allCases {
      session = .idle
      precondition(session.press(.fnSpec, mode: mode, now: 0) == .start)
      precondition(session.press(.defaultSpec, mode: .toggle, now: 0.01) == .ignore)
      precondition(session.release(.defaultSpec, now: 0.03, hasText: false, cancelled: true) == .ignore)
      precondition(session.release(.defaultSpec, now: 0.04, hasText: true, cancelled: false) == .ignore)
      let action = session.release(.fnSpec, now: 0.2, hasText: false, cancelled: false)
      if mode == .hold {
        precondition(action == .finish)
      } else {
        precondition(action == .lock && session.handsFree)
        precondition(session.press(.defaultSpec, mode: .hold, now: 1) == .finish)
      }
    }
    session = .idle
    precondition(session.press(.rightOptionSpec, mode: .hold, now: 0) == .start)
    precondition(session.release(.rightOptionSpec, now: 0.5, hasText: true, cancelled: true) == .cancel)
    session = .idle
    precondition(session.press(.defaultSpec, mode: .smart, now: 0) == .start)
    precondition(session.release(.defaultSpec, now: 0.4, hasText: false, cancelled: false) == .finish)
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
    precondition(settings.capsuleEnabled && settings.capsuleWidth == 397 && settings.capsuleHeight == 28)
    let source = "patch:\n  speller/alphabet: 'abc1234567890'\n  recognizer/patterns/wanxiang_reverse: 'custom'\n"
    try Data(source.utf8).write(to: schema)
    settings.fontPoint = 19
    let failed = await failing.saveAndReload(settings)
    precondition(!failed && !FileManager.default.fileExists(atPath: theme.path))
    precondition((try? Data(contentsOf: schema)) == Data(source.utf8))
    let ok = await manager.saveAndReload(settings)
    precondition(ok && manager.loadSnapshot().fontPoint == 19)
    let updated = try String(contentsOf: schema, encoding: .utf8)
    precondition(updated.contains("'abc1234567890'") && updated.contains("'custom'"))
    let good = try Data(contentsOf: theme)
    try Data("patch: [\n".utf8).write(to: theme)
    let invalid = await manager.saveAndReload(settings)
    precondition(!invalid)
    try good.write(to: theme)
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
    let windows = try RimeConfigManager.integratedDictionary(base.replacingOccurrences(of: "\n", with: "\r\n"))
    precondition(windows == integrated.replacingOccurrences(of: "\n", with: "\r\n"))
    let flow = try RimeConfigManager.integratedDictionary("---\nname: wanxiang\nimport_tables: [dicts/zi]\n...")
    precondition(flow == "---\nname: wanxiang\nimport_tables: [dicts/zi, personal]\n...")
    let flowAgain = try RimeConfigManager.integratedDictionary(flow)
    precondition(flowAgain == flow)
    // Verify Mandarin ü -> v normalization in personal dictionary codes and CRLF asciiModeApps loading.
    let umlautCount = await manager.syncTermsToPersonalDict(["旅游", "绿联", "女士"])
    precondition(umlautCount == 3)
    let umlautDict = try String(contentsOf: dict, encoding: .utf8)
    precondition(umlautDict.contains("旅游\tlv you\t1000\n"))
    precondition(umlautDict.contains("绿联\tlv lian\t1000\n"))
    precondition(umlautDict.contains("女士\tnv shi\t1000\n"))
    let savedThemeBeforeCRLF = try Data(contentsOf: theme)
    try Data("patch:\r\n  app_options/com.apple.Terminal/ascii_mode: true\r\n".utf8).write(to: theme)
    precondition(manager.loadSnapshot().asciiModeApps == ["com.apple.Terminal"])
    try savedThemeBeforeCRLF.write(to: theme)
    let existing = base + "\nMomonga\tmomonga\t400\n"
    let customized = try RimeConfigManager.integratedDictionary(existing)
    precondition(customized.contains("Momonga\tmomonga\t400\n") && !customized.contains("Momonga\tmomonga\t1000"))
    let withoutName = AppSettings.defaultPersonalTerms.filter { $0 != "Momonga" }
    let count = await manager.syncTermsToPersonalDict(withoutName)
    precondition(count == withoutName.count)
    try Data(base.utf8).write(to: main)
    try manager.integratePinyin(at: root, scheme: .wanxiang)
    let afterUpdate = try String(contentsOf: dict, encoding: .utf8)
    precondition(!afterUpdate.contains("Momonga") && afterUpdate.contains("小飞鼠"))
    let result = await manager.syncTermsToPersonalDict(AppSettings.defaultPersonalTerms + ["蓝汀测试", "蓝汀测试"])
    precondition(result == AppSettings.defaultPersonalTerms.count + 1)
    let added = try Data(contentsOf: dict)
    let rollback = await failing.syncTermsToPersonalDict([])
    precondition(rollback == -1 && (try? Data(contentsOf: dict)) == added)
    let removed = await manager.syncTermsToPersonalDict([])
    let empty = Data(RimeConfigManager.emptyPersonal.utf8)
    precondition(removed == 0 && (try? Data(contentsOf: dict)) == empty)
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
    precondition(!manager.supportsWordGuard)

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
    precondition(iceSnap.pageSize == 8 && iceSnap.shiftLAction == .commitCode)
    iceSnap.emojiEnabled = false
    iceSnap.pagingKeyPreset = .commaPeriod
    let savedIce = await manager.saveAndReload(iceSnap)
    precondition(savedIce)
    precondition(FileManager.default.fileExists(atPath: iceCustom.path))
    precondition(!FileManager.default.fileExists(atPath: schema.path))
    let reloadedIce = manager.loadSnapshot()
    precondition(!reloadedIce.emojiEnabled && reloadedIce.pagingKeyPreset == .commaPeriod)

    // Verify 2-space and 4-space schema_list YAML parsing.
    precondition(PinyinScheme.selectedInPatch("patch:\n  schema_list:\n  - schema: momonga_ice\n") == .ice)
    precondition(PinyinScheme.selectedInPatch("patch:\n  schema_list:\n    - schema: wanxiang\n") == .wanxiang)
    precondition(PinyinScheme.selectedInPatch("patch:\n  schema_list:\n    - schema: momonga_ice\n    - schema: wanxiang\n") == nil)

    try manager.integratePinyin(at: root, scheme: .ice)
    let iceAdded = await manager.syncTermsToPersonalDict(["小飞鼠", "Momonga"])
    let text = try String(contentsOf: dict, encoding: .utf8)
    precondition(iceAdded == 2 && text.contains("小飞鼠") && text.contains("Momonga"))
    let iceDeleted = await manager.syncTermsToPersonalDict([])
    precondition(iceDeleted == 0 && (try? Data(contentsOf: dict)) == empty)
    precondition(!FileManager.default.fileExists(atPath: main.path))

    // Verify grammar removal and inactive scheme uninstall preserve personal.dict.yaml and user customizations.
    try Data("schema:\n  schema_id: wanxiang\n".utf8).write(to: root.appendingPathComponent("wanxiang.schema.yaml"))
    try Data("schema_list:\n  - schema: wanxiang\n".utf8).write(to: buildDir.appendingPathComponent("default.yaml"))
    try Data("schema:\n  schema_id: wanxiang\n".utf8).write(to: buildDir.appendingPathComponent("wanxiang.schema.yaml"))
    let gram = root.appendingPathComponent(WanxiangInstall.grammarName)
    try Data("stub".utf8).write(to: gram)
    try WanxiangInstall.removeGrammar(at: root)
    precondition(!FileManager.default.fileExists(atPath: gram.path))
    let afterGrammarRemove = try String(contentsOf: schema, encoding: .utf8)
    precondition(afterGrammarRemove.contains("grammar/language: null"))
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
    try WanxiangInstall.removeInactiveScheme(.ice, at: root)
    precondition(!FileManager.default.fileExists(atPath: iceSchema.path))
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
    try Data("managed data".utf8).write(to: luaDataDir.appendingPathComponent("managed.bin"))
    try Data("user custom".utf8).write(to: openccWxDir.appendingPathComponent("Custom_t2s.txt"))
    try Data("managed ocd2".utf8).write(to: openccWxDir.appendingPathComponent("managed.ocd2"))
    try WanxiangInstall.removeInactiveScheme(.wanxiang, at: root)
    precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("wanxiang.schema.yaml").path))
    precondition(FileManager.default.fileExists(atPath: customPhrase.path))
    precondition(FileManager.default.fileExists(atPath: schema.path))
    precondition(FileManager.default.fileExists(atPath: luaDataDir.appendingPathComponent("predict.userdb.txt").path))
    precondition(!FileManager.default.fileExists(atPath: luaDataDir.appendingPathComponent("managed.bin").path))
    precondition(FileManager.default.fileExists(atPath: openccWxDir.appendingPathComponent("Custom_t2s.txt").path))
    precondition(!FileManager.default.fileExists(atPath: openccWxDir.appendingPathComponent("managed.ocd2").path))
    precondition(!FileManager.default.fileExists(atPath: ice.path))
    precondition(FileManager.default.fileExists(atPath: dict.path))

    try Data(integrated.utf8).write(to: main)
    try? FileManager.default.removeItem(at: iceCustom)
    try? FileManager.default.removeItem(at: root.appendingPathComponent("wanxiang.schema.yaml"))
    try? FileManager.default.removeItem(at: buildDir)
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
    imported.allowCloudPolishForLocalASR = true
    imported.doubaoEndpoint = "wss://example.test/service"
    imported.momongaReleaseRepo = "example/test"
    imported.polishModeProfiles[PolishMode.smart.rawValue] = PolishModeProfile(
      llmProvider: .custom,
      openAIAuthMode: .apiKey,
      llmBaseURL: "https://hidden-profile.example.test/v1",
      llmModel: "test-model",
      llmTemperature: 0.2,
      contextAwarePolish: true
    )
    precondition(store.saveSettings(imported))
    _ = try manager.exportBackup(to: archive).get()
    let check = home.appendingPathComponent("verify")
    try UpdateArchive.extractBackup(archive, to: check, allowedPaths: RimeConfigManager.backupPaths)
    precondition(!FileManager.default.fileExists(atPath: check.appendingPathComponent("rime/installation.yaml").path))
    var current = AppSettings()
    current.persistHistoryToDisk = false
    precondition(store.saveSettings(current))
    let preview = try manager.previewBackup(from: archive, current: current)
    precondition(preview.hasAppSettings)
    precondition(preview.details.contains("example.test") && preview.details.contains("hidden-profile.example.test") && preview.details.contains(current.momongaReleaseRepo))
    let blocked = store.appSupportDir.appendingPathComponent("Backups")
    try Data().write(to: blocked)
    if case .success = await manager.restoreBackup(preview) { preconditionFailure("Missing safety backup") }
    precondition(store.loadSettings().doubaoEndpoint == current.doubaoEndpoint)
    try FileManager.default.removeItem(at: blocked)
    let failed = RimeConfigManager(home: home, request: { false })
    if case .success = await failed.restoreBackup(preview) { preconditionFailure("Unconfirmed deployment") }
    precondition(store.loadSettings().doubaoEndpoint == current.doubaoEndpoint)
    let result = try await manager.restoreBackup(preview).get()
    precondition(result.restoredAppSettings)
    let restored = store.loadSettings()
    precondition(!restored.dictationEnabled && !restored.allowCloudVocabulary && !restored.allowCloudPolishForLocalASR)
    precondition(restored.momongaReleaseRepo == current.momongaReleaseRepo && !restored.persistHistoryToDisk)
    let migrated = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"momongaReleaseRepo":"XNZ-xnz/momonga"}"#.utf8))
    precondition(migrated.momongaReleaseRepo == AppSettings.defaultMomongaReleaseRepo)
    let cleared = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"momongaReleaseRepo":""}"#.utf8))
    precondition(cleared.momongaReleaseRepo.isEmpty)
    precondition(restored.doubaoEndpoint == imported.doubaoEndpoint && (try? Data(contentsOf: identity)) == device)
    let legacy = home.appendingPathComponent("legacy.zip")
    let oldIdentity = check.appendingPathComponent("rime/installation.yaml")
    try Data("installation_id: other-device\nsync_dir: /other/machine\n".utf8).write(to: oldIdentity)
    func makeArchive() throws {
      try ReleaseVerifier.run("/usr/bin/ditto", ["-c", "-k", check.path, legacy.path])
    }
    try makeArchive()
    let oldPreview = try manager.previewBackup(from: legacy, current: current)
    _ = try await manager.restoreBackup(oldPreview).get()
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
    try ReleaseVerifier.run("/usr/bin/ditto", ["-c", "-k", schemeStage.path, schemeZip.path])
    let schemePreview = try manager.previewBackup(from: schemeZip, current: current)
    precondition(!schemePreview.hasAppSettings)
    _ = try await manager.restoreBackup(schemePreview).get()
    let sanitizedDefault = try String(contentsOf: rimeRoot.appendingPathComponent("default.custom.yaml"), encoding: .utf8)
    precondition(PinyinScheme.selectedInPatch(sanitizedDefault) == .wanxiang)
    try? FileManager.default.removeItem(at: rimeBuild)
    _ = try await manager.restoreBackup(schemePreview).get()
    let strippedDefault = try String(contentsOf: rimeRoot.appendingPathComponent("default.custom.yaml"), encoding: .utf8)
    precondition(PinyinScheme.selectedInPatch(strippedDefault) == nil && strippedDefault.contains("patch: {}"))
  }

  private static func verifyOnboardingGuide() {
    precondition(GuideStep.allCases == [.welcome, .inputMethod, .pinyin, .dictation, .microphone, .models, .shortcuts, .practice])

    var skippedAtChoice = GuideRoute(start: GuideStep.dictation.rawValue)
    skippedAtChoice.advance(skipDictation: true)
    precondition(skippedAtChoice.step == .practice)
    skippedAtChoice.back()
    precondition(skippedAtChoice.step == .dictation)

    var skippedAtMic = GuideRoute(start: GuideStep.microphone.rawValue)
    skippedAtMic.advance(skipDictation: true)
    precondition(skippedAtMic.step == .practice)
    skippedAtMic.back()
    precondition(skippedAtMic.step == .microphone)

    var full = GuideRoute(start: 0)
    for expected in GuideStep.allCases.dropFirst() {
      full.advance()
      precondition(full.step == expected)
    }
    full.back()
    precondition(full.step == .shortcuts)

    var fresh = AppSettings()
    fresh.hasCompletedOnboarding = false
    fresh.dictationEnabled = false
    fresh.asrProvider = .doubao
    fresh.polishMode = .light
    fresh.llmProvider = .openai
    fresh.allowCloudPolishForLocalASR = true
    var draft = SpeechGuideDraft(settings: fresh)
    draft.provider = .appleSpeech
    draft.localeID = "zh_CN"
    let applied = draft.applying(to: fresh)
    precondition(applied.asrProvider == .appleSpeech)
    precondition(!applied.allowCloudPolishForLocalASR)
    precondition(applied.polishMode == .raw)
    precondition(fresh.asrProvider == .doubao && fresh.polishMode == .light)

    // Re-entering models during first-run onboarding after enabling dictation still resets cloud polish cleanly.
    var freshEnabled = fresh
    freshEnabled.dictationEnabled = true
    let appliedAgain = draft.applying(to: freshEnabled)
    precondition(appliedAgain.polishMode == .raw)

    // Default settings start with polish off (.raw) so skipped onboarding never arms unconfigured cloud LLM.
    precondition(AppSettings().polishMode == .raw)

    // Re-enabling dictation from off after onboarding still resets unconfigured cloud polish to .raw.
    var completedOff = fresh
    completedOff.hasCompletedOnboarding = true
    completedOff.dictationEnabled = false
    precondition(draft.applying(to: completedOff).polishMode == .raw)

    // Switching polish modes while on Local ASR preserves saved cloud polishModeProfiles.
    var localSwitch = AppSettings()
    localSwitch.asrProvider = .doubao
    localSwitch.polishMode = .smart
    localSwitch.llmProvider = .openai
    localSwitch.llmModel = "gpt-4.1-mini"
    localSwitch.saveCurrentPolishModeProfile()
    localSwitch.asrProvider = .appleSpeech
    localSwitch.allowCloudPolishForLocalASR = false
    localSwitch.polishMode = .raw
    localSwitch.switchPolishMode(to: .smart)
    precondition(localSwitch.isLocalPolish)
    precondition(localSwitch.polishModeProfiles[PolishMode.smart.rawValue]?.llmProvider == .openai)

    // Vocabulary destination accurately reports when cloud ASR does not support hotwords and polish is off.
    var dashRaw = AppSettings()
    dashRaw.asrProvider = .dashscopeRealtime
    dashRaw.allowCloudVocabulary = true
    dashRaw.polishMode = .raw
    precondition(!dashRaw.vocabularyDestination.contains("dashscope.aliyuncs.com"))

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
