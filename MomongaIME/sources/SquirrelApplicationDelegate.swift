//
//  SquirrelApplicationDelegate.swift
//  Squirrel
//
//  Created by Leo Liu on 5/6/24.
//

import UserNotifications
import AppKit
import Carbon
import InputMethodKit

final class SquirrelApplicationDelegate: NSObject, NSApplicationDelegate {
  static let notificationIdentifier = "app.momonga.deployment"

  let rimeAPI: RimeApi_stdbool = sharedRimeAPI
  var config: SquirrelConfig?
  var panel: SquirrelPanel?
  var enableNotifications = false
  private var isStartingDeployment = false
  private var deploymentID: String?
  private var deferredDeployment: (id: String?, deadline: TimeInterval)?
  private var deferredRetryWork: DispatchWorkItem?
  nonisolated fileprivate let deploymentEvents = DeploymentEvents()
  private var baseConfigDeployed = false
  var suppressDeployNotifications = false

  var isDeploying: Bool {
    isStartingDeployment || deploymentID != nil || rimeAPI.is_maintenance_mode()
  }

  private func sendDeploymentResult(_ id: String, _ success: Bool) {
    DistributedNotificationCenter.default().postNotificationName(.init("MomongaDeploymentResult"),
      object: id, userInfo: ["success": success], deliverImmediately: true)
  }

  fileprivate func completeRequest(_ id: String, success: Bool) {
    guard id == deploymentID else { return }
    finishDeployment(success)
  }

  private func finishDeployment(_ success: Bool) {
    guard let id = deploymentID else { return }
    deploymentID = nil
    deploymentEvents.expect(nil)
    loadSettings()
    sendDeploymentResult(id, success && baseConfigDeployed && config?.isOpen == true)
    drainDeferredDeploymentIfReady()
  }

  func prepareForRimeMaintenance() {
    var controllers: [SquirrelInputController] = []
    if let panelCtrl = panel?.inputController {
      controllers.append(panelCtrl)
    }
    if let bridgeCtrl = dictationBridge?.activeController,
       !controllers.contains(where: { $0 === bridgeCtrl }) {
      controllers.append(bridgeCtrl)
    }
    for ctrl in controllers {
      ctrl.commitComposition(nil)
    }
    panel?.hide()
    panel?.inputController = nil
  }

  fileprivate func drainDeferredDeploymentIfReady() {
    guard deferredDeployment != nil else { return }
    scheduleDeferredDeploymentRetry(delay: 0.05)
  }

  private func scheduleDeferredDeploymentRetry(delay: TimeInterval = 0.25) {
    deferredRetryWork?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, let pending = self.deferredDeployment else { return }
      if !self.isStartingDeployment && self.deploymentID == nil && !self.rimeAPI.is_maintenance_mode() && self.iCloudSync?.isLibrimeSyncActive != true {
        self.deferredDeployment = nil
        self.deferredRetryWork = nil
        self.beginDeployment(id: pending.id)
        return
      }
      if ProcessInfo.processInfo.systemUptime >= pending.deadline {
        self.deferredDeployment = nil
        self.deferredRetryWork = nil
        if let id = pending.id {
          self.sendDeploymentResult(id, false)
        }
        return
      }
      self.scheduleDeferredDeploymentRetry(delay: 0.25)
    }
    deferredRetryWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }
  var showStatusIcon: Bool = false
  /// Whether Shift or Caps Lock switches 中/英 in the deployed config. Read after every deploy.
  private(set) var switchKeysWork = true
  var statusItem: NSStatusItem?
  private(set) var statusTitle = "中"
  // IMK may allocate a separate Rime session for every text field. Keep the
  // user's choice for this process, with an override only while in a listed app.
  var preferredASCII: Bool?
  var appASCII: (bundle: String, value: Bool)?
  var iCloudSync: SquirrelICloudSync?
  var dictationBridge: SquirrelDictationBridge?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var distributedObservers: [NSObjectProtocol] = []

  func startDictationBridgeIfNeeded() {
    if dictationBridge == nil {
      let bridge = SquirrelDictationBridge()
      bridge.maintenanceBlocked = { [weak self] in
        guard let self else { return true }
        return self.isDeploying || self.iCloudSync?.isLibrimeSyncActive == true
          || self.panel?.inputController?.hasActiveComposition == true
      }
      bridge.learnedWords = { [weak self] request, reply in
        let busy = { self.map { $0.isDeploying || $0.iCloudSync?.isLibrimeSyncActive == true } ?? true }
        if request.operation == .learnedWords {
          LearnedWords.list(busy: busy) { reply($0.map(IMKReply.listing) ?? .failure("input_busy")) }
        } else {
          LearnedWords.forget(request.learned ?? [], busy: busy) { reply($0 ? IMKReply() : .failure("not_deleted")) }
        }
      }
      dictationBridge = bridge
      // V2.1-PAL-44: no synchronous read of another app's field while a dictation looks for its own.
      TextBeforeCursor.shared?.mayRead = { [weak bridge] in bridge?.allowsContextRead($0) ?? true }
    }
    dictationBridge?.start()
  }

  private func createCandidatePanel() {
    if NSApp.isHidden {
      NSApp.unhideWithoutActivation()
    }
    panel = SquirrelPanel(position: .zero)
    reloadAppearance()
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    addObservers()
    createCandidatePanel()
    iCloudSync = SquirrelICloudSync(
      delegate: self,
      isDeploying: { [weak self] in self?.isDeploying == true },
      isDictationActive: { [weak self] in self?.dictationBridge?.hasPendingInput == true
        || self?.panel?.inputController?.hasActiveComposition == true },
      prepareForSync: { [weak self] in self?.prepareForRimeMaintenance() },
      onLibrimeSyncEnded: { [weak self] in self?.drainDeferredDeploymentIfReady() }
    )
    iCloudSync?.start()
    startDictationBridgeIfNeeded()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    DeveloperLog.log("app", "launched")
  }

  func applicationWillTerminate(_ notification: Notification) {
    DeveloperLog.log("app", "stop")
    DeveloperFiles.shared?.flush(wait: true)
    deferredRetryWork?.cancel()
    deferredRetryWork = nil
    deferredDeployment = nil
    dictationBridge?.stop()
    dictationBridge = nil
    iCloudSync?.stop()
    iCloudSync = nil
    for token in workspaceObservers {
      NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
    workspaceObservers.removeAll()
    for token in distributedObservers {
      DistributedNotificationCenter.default().removeObserver(token)
    }
    distributedObservers.removeAll()
    // swiftlint:disable:next notification_center_detachment
    NotificationCenter.default.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
    panel?.hide()
    config?.close()
    config = nil
    if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
  }

  /// The 中/英 hint and the menu bar's 中/英. Each 词库 labels this switch its own way (万象 英文,
  /// 雾凇 and the built-in pinyin Ａ), so the input method names the modes itself.
  static func modeLabel(asciiMode: Bool) -> String { asciiMode ? "英" : "中" }

  func updateStatusIcon(asciiMode: Bool) {
    DispatchQueue.main.async { [weak self] in
      DeveloperLog.step("status icon") { self?.applyStatusIcon(asciiMode: asciiMode) }
    }
  }

  private func beginDeployment(id: String?) {
    if isStartingDeployment || deploymentID != nil || rimeAPI.is_maintenance_mode() || iCloudSync?.isLibrimeSyncActive == true {
      if let existing = deferredDeployment, let existingID = existing.id, existingID != id {
        sendDeploymentResult(existingID, false)
      }
      deferredDeployment = (id: id, deadline: ProcessInfo.processInfo.systemUptime + 60)
      scheduleDeferredDeploymentRetry()
      return
    }
    isStartingDeployment = true
    defer { isStartingDeployment = false }
    deferredRetryWork?.cancel()
    deferredRetryWork = nil
    if let id {
      deploymentID = id
      DispatchQueue.main.asyncAfter(deadline: .now() + 85) { [weak self] in
        guard let self, self.deploymentID == id else { return }
        self.finishDeployment(false)
      }
    }
    print("Start maintenance...")
    prepareForRimeMaintenance()
    self.shutdownRime()
    deploymentEvents.expect(id)
    if !self.startRime(fullCheck: true) {
      if id != nil {
        finishDeployment(false)
      } else {
        loadSettings()
        drainDeferredDeploymentIfReady()
      }
    }
  }

  func syncUserData(quiet: Bool = false) {
    iCloudSync?.requestManualSync(quiet: quiet)
  }

  struct CompanionState {
    let dictationEnabled: Bool
    let hotKeyDisplay: String
    let appLanguage: String
    var syncEnabled = false
  }

  // Sync is on while installation.yaml names this Mac and an existing folder.
  // Pausing stops only automatic sync, so the menu still offers a manual one.
  static func isSyncEnabled(in userDir: URL) -> Bool {
    let config = RimeSyncConfiguration(at: userDir.appendingPathComponent("installation.yaml"))
    return config.installationID != nil && config.directory != nil
  }

  private static var companionSettingsURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appendingPathComponent("Momonga", isDirectory: true)
      .appendingPathComponent("settings.json")
  }

  func readCompanionState() -> CompanionState {
    let sync = Self.isSyncEnabled(in: SquirrelApp.userDir)
    guard let data = try? Data(contentsOf: Self.companionSettingsURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return CompanionState(dictationEnabled: false, hotKeyDisplay: "Fn", appLanguage: "system", syncEnabled: sync)
    }
    let enabled = obj["dictationEnabled"] as? Bool ?? false
    let lang = obj["appLanguage"] as? String ?? "system"
    let isEn = resolveMenuIsEnglish(appLanguage: lang)
    let hotKeyStr: String
    var formattedKeys: [String] = []
    var saved = [[String: Any]]()
    if let hk = obj["hotKey"] as? [String: Any] { saved.append(hk) }
    saved += obj["additionalHotKeys"] as? [[String: Any]] ?? []
    for hk in saved {
      if let s = Self.formatHotKey(hk, isEnglish: isEn), !formattedKeys.contains(s) { formattedKeys.append(s) }
    }
    if formattedKeys.isEmpty {
      hotKeyStr = "Fn"
    } else {
      hotKeyStr = formattedKeys.prefix(2).joined(separator: " / ") + (formattedKeys.count > 2 ? "…" : "")
    }
    return CompanionState(dictationEnabled: enabled, hotKeyDisplay: hotKeyStr, appLanguage: lang, syncEnabled: sync)
  }

  func resolveMenuIsEnglish(appLanguage: String) -> Bool {
    if appLanguage == "en" { return true }
    if appLanguage == "zh-Hans" { return false }
    if let pref = Bundle.main.preferredLocalizations.first?.lowercased() {
      return !pref.hasPrefix("zh")
    }
    return false
  }

  func menuLocalized(_ key: String, en: String, zhHans: String, appLanguage: String) -> String {
    if appLanguage == "en" { return en }
    if appLanguage == "zh-Hans" { return zhHans }
    return NSLocalizedString(key, comment: "Menu item")
  }

  /// A shortcut as 小飞鼠 saves it: a key code and Carbon modifiers, with Fn, several modifier keys
  /// or a mouse button when it has them. Named the way 小飞鼠's settings name it: ⌃⌥D, Fn+J, 左⌘+左⌥.
  private static func formatHotKey(_ hk: [String: Any], isEnglish: Bool) -> String? {
    guard let keyCode = hk["keyCode"] as? Int, let mods = hk["carbonModifiers"] as? Int else { return nil }
    let fn = hk["fn"] as? Bool ?? false
    var parts = fn ? ["Fn"] : []
    for (mask, glyph) in [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")] where mods & mask != 0 {
      parts.append(glyph)
    }
    if let button = hk["mouseButton"] as? Int {
      let names = [2: ("鼠标中键", "Middle Button"), 3: ("鼠标后退键", "Back Button"), 4: ("鼠标前进键", "Forward Button")]
      let name = names[button] ?? ("鼠标键 \(button + 1)", "Mouse Button \(button + 1)")
      return (parts + [isEnglish ? name.1 : name.0]).joined(separator: "+")
    }
    let modifierNames = [63: ("Fn", "Fn"), 59: ("左⌃", "L⌃"), 62: ("右⌃", "R⌃"), 58: ("左⌥", "L⌥"), 61: ("右⌥", "R⌥"),
                         56: ("左⇧", "L⇧"), 60: ("右⇧", "R⇧"), 55: ("左⌘", "L⌘"), 54: ("右⌘", "R⌘")]
    if let codes = hk["modifierKeys"] as? [Int] ?? (mods == 0 && !fn && modifierNames[keyCode] != nil ? [keyCode] : nil) {
      let names = codes.compactMap { modifierNames[$0].map { isEnglish ? $0.1 : $0.0 } }
      return names.count == codes.count && !names.isEmpty ? names.joined(separator: "+") : nil
    }
    parts.append(keyName(keyCode, isEnglish: isEnglish))
    return parts.joined(separator: fn ? "+" : "")
  }

  private static func keyName(_ keyCode: Int, isEnglish: Bool) -> String {
    let printed: [Int: String] = [
      kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E", kVK_ANSI_F: "F",
      kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
      kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R",
      kVK_ANSI_S: "S", kVK_ANSI_T: "T", kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
      kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z", kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
      kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
      kVK_ANSI_Grave: "`", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_LeftBracket: "[",
      kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\", kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'",
      kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ISO_Section: "§", kVK_JIS_Yen: "¥",
      kVK_JIS_Underscore: "_", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
      kVK_Escape: "Esc", kVK_Home: "Home", kVK_End: "End", kVK_PageUp: "PgUp", kVK_PageDown: "PgDn",
      kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Help: "Help",
      kVK_JIS_Eisu: "英数", kVK_JIS_Kana: "かな",
    ]
    let keypad: [Int: String] = [
      kVK_ANSI_Keypad0: "0", kVK_ANSI_Keypad1: "1", kVK_ANSI_Keypad2: "2", kVK_ANSI_Keypad3: "3",
      kVK_ANSI_Keypad4: "4", kVK_ANSI_Keypad5: "5", kVK_ANSI_Keypad6: "6", kVK_ANSI_Keypad7: "7",
      kVK_ANSI_Keypad8: "8", kVK_ANSI_Keypad9: "9", kVK_ANSI_KeypadDecimal: ".", kVK_ANSI_KeypadMultiply: "*",
      kVK_ANSI_KeypadPlus: "+", kVK_ANSI_KeypadMinus: "-", kVK_ANSI_KeypadDivide: "/", kVK_ANSI_KeypadEquals: "=",
      kVK_ANSI_KeypadClear: "Clear", kVK_ANSI_KeypadEnter: "Enter", kVK_JIS_KeypadComma: ",",
    ]
    let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
    if let name = printed[keyCode] { return name }
    if let index = functionKeys.firstIndex(of: keyCode) { return "F\(index + 1)" }
    if let key = keypad[keyCode] { return isEnglish ? "Keypad \(key)" : "小键盘 \(key)" }
    switch keyCode {
    case kVK_Space: return isEnglish ? "Space" : "空格"
    case kVK_VolumeUp: return isEnglish ? "Volume Up" : "音量加"
    case kVK_VolumeDown: return isEnglish ? "Volume Down" : "音量减"
    case kVK_Mute: return isEnglish ? "Mute" : "静音"
    case kVK_ContextualMenu: return isEnglish ? "Menu" : "菜单键"
    default: return isEnglish ? "Key \(keyCode)" : "按键 \(keyCode)"
    }
  }

  private func companionAppURL() -> URL? {
    let appURL = URL(fileURLWithPath: "/Applications/小飞鼠.app")
    if FileManager.default.fileExists(atPath: appURL.path) {
      return appURL
    }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "app.momonga.studio")
  }

  /// Opens the companion app /Applications/小飞鼠.app (bundle id app.momonga.studio,
  /// executable Momonga — deliberately distinct from this IMK's "MomongaIME").
  func openCompanion(page: String? = nil) {
    let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "app.momonga.studio").isEmpty
    if isRunning {
      var userInfo: [AnyHashable: Any]? = nil
      if let page { userInfo = ["page": page] }
      DistributedNotificationCenter.default().postNotificationName(
        .init("MomongaOpenWindowNotification"),
        object: nil,
        userInfo: userInfo,
        deliverImmediately: true
      )
      if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "app.momonga.studio").first {
        app.activate()
      }
      return
    }
    if let url = companionAppURL() {
      let config = NSWorkspace.OpenConfiguration()
      config.activates = true
      if let page {
        config.arguments = ["--tab", page]
      }
      NSWorkspace.shared.openApplication(at: url, configuration: config)
    }
  }

  func toggleCompanionDictation() {
    guard let id = dictationBridge?.issueMenuToggle() else {
      openCompanion(page: "dictation")
      return
    }
    if NSRunningApplication.runningApplications(withBundleIdentifier: "app.momonga.studio").isEmpty {
      guard let app = companionAppURL() else { return }
      let config = NSWorkspace.OpenConfiguration()
      config.activates = false
      config.arguments = ["--background", "--menu-toggle", id.uuidString]
      NSWorkspace.shared.openApplication(at: app, configuration: config)
    } else {
      DistributedNotificationCenter.default().postNotificationName(
        .init("MomongaControlNotification"), object: id.uuidString, userInfo: nil, deliverImmediately: true
      )
    }
  }

  static func showMessage(msgText: String?) {
    let center = UNUserNotificationCenter.current()
    func deliver() {
      let content = UNMutableNotificationContent()
      content.title = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "小飞鼠"
      if let msgText = msgText {
        content.subtitle = msgText
      }
      content.interruptionLevel = .active
      let request = UNNotificationRequest(identifier: Self.notificationIdentifier, content: content, trigger: nil)
      center.add(request) { error in
        if let error = error {
          print("User notification request error: \(error.localizedDescription)")
        }
      }
    }
    center.getNotificationSettings { settings in
      switch settings.authorizationStatus {
      case .notDetermined:
        center.requestAuthorization(options: [.alert, .provisional]) { granted, error in
          if let error = error {
            print("User notification authorization error: \(error.localizedDescription)")
          } else if granted {
            deliver()
          }
        }
      case .authorized, .provisional:
        if settings.alertSetting == .enabled { deliver() }
      default:
        break
      }
    }
  }

  func setupRime() {
    createDirIfNotExist(path: SquirrelApp.userDir)
    createDirIfNotExist(path: SquirrelApp.logDir)
    // Expose the log directory to librime plugins.
    setenv("RIME_LOG_DIR", SquirrelApp.logDir.path(), 1)
    // swiftlint:disable identifier_name
    let notification_handler: @convention(c) (UnsafeMutableRawPointer?, RimeSessionId, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void = notificationHandler
    let context_object = Unmanaged.passUnretained(self).toOpaque()
    // swiftlint:enable identifier_name
    rimeAPI.set_notification_handler(notification_handler, context_object)

    guard let sharedSupportPath = Bundle.main.sharedSupportPath else { return }
    let bundleVersion = Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? "0.0.0"
    var traits = RimeTraits.rimeStructInit()
    traits.setCString(sharedSupportPath, to: \.shared_data_dir)
    traits.setCString(SquirrelApp.userDir.path(), to: \.user_data_dir)
    traits.setCString(SquirrelApp.logDir.path(), to: \.log_dir)
    traits.setCString("Momonga", to: \.distribution_code_name)
    traits.setCString("小飞鼠", to: \.distribution_name)
    traits.setCString(bundleVersion, to: \.distribution_version)
    traits.setCString("rime.momonga", to: \.app_name)
    rimeAPI.setup(&traits)
  }

  @discardableResult
  func startRime(fullCheck: Bool, skipMaintenance: Bool = false) -> Bool {
    print("Initializing la rime...")
    rimeAPI.initialize(nil)
    baseConfigDeployed = false
    if skipMaintenance {
      baseConfigDeployed = true
      return true
    }
    let maintenance = rimeAPI.start_maintenance(fullCheck)
    // A frontend-only update can leave the dictionaries up to date. Validate
    // the small frontend cache even when Rime skips dictionary maintenance.
    baseConfigDeployed = rimeAPI.deploy_config_file("squirrel.yaml", "config_version")
    return maintenance
  }

  func loadSettings() {
    config?.close()
    let next = SquirrelConfig()
    _ = next.openBaseConfig()
    config = next
    switchKeysWork = readSwitchKeysWork()
    reloadAppearance()
    // After every deployment and sync, which close all sessions (V2.1-PAL-55).
    keepRimeWarm()
  }

  /// V2.1-PAL-55: one session that nobody types into, so that librime keeps what every session of the
  /// schema shares loaded: 万象's Lua components, the user dictionary, the dictionaries. macOS releases
  /// an input controller, and so its session, when the person switches to another input source, and
  /// gives 小飞鼠 a new one on the way back. With no session left, librime had built all of that again
  /// for the new one: about 118 ms inside activateServer on every switch (test MacBook, RM44), before
  /// the first key and inside a dictation's wait for its field. With this session open, about 1 ms.
  /// Every controller keeps its own session: nothing of one app's (中/英, options, composition, text
  /// before the cursor) reaches another. With 长句增强 on, its model then stays loaded while the input
  /// method runs. No keys, options or properties ever go to this session, and its notifications are
  /// ignored.
  private(set) var warmSession: RimeSessionId = 0
  private(set) var openingWarmSession = false

  /// Opens the session when there is none, also after a deployment or sync closed every session, or
  /// opens it again in `schema` when a controller's new session started in another one (a schema
  /// chosen last opens first). Not while librime is maintaining its files.
  func keepRimeWarm(schema: String? = nil) {
    if warmSession != 0, rimeAPI.find_session(warmSession) {
      guard let schema, !schema.isEmpty, schema != Self.schemaID(of: warmSession, rimeAPI) else { return }
      _ = rimeAPI.destroy_session(warmSession)
    }
    warmSession = 0
    guard !rimeAPI.is_maintenance_mode() else { return }
    openingWarmSession = true
    defer { openingWarmSession = false }
    warmSession = rimeAPI.create_session()
  }

  static func schemaID(of session: RimeSessionId, _ api: RimeApi_stdbool) -> String {
    var buffer = [CChar](repeating: 0, count: 128)
    return api.get_current_schema(session, &buffer, buffer.count) ? String(cString: buffer) : ""
  }

  /// Whether left Shift, right Shift or Caps Lock switches 中/英 for the schema new sessions start
  /// in, read the way librime's ascii_composer does: the schema's own switch_key map if it has
  /// one, otherwise default.yaml's. Without a deployed config, assume they do.
  private func readSwitchKeysWork() -> Bool {
    var defaults = RimeConfig()
    guard rimeAPI.config_open("default", &defaults) else { return true }
    defer { _ = rimeAPI.config_close(&defaults) }
    func styles(_ config: inout RimeConfig) -> [String?]? {
      var iterator = RimeConfigIterator()
      guard rimeAPI.config_begin_map(&iterator, &config, "ascii_composer/switch_key") else { return nil }
      rimeAPI.config_end(&iterator)
      return CandidateAppearance.languageSwitchKeys.map { key in
        rimeAPI.config_get_cstring(&config, "ascii_composer/switch_key/" + key).map { String(cString: $0) }
      }
    }
    var schemaStyles: [String?]?
    if let id = rimeAPI.config_get_cstring(&defaults, "schema_list/@0/schema").map({ String(cString: $0) }), !id.isEmpty {
      var schema = RimeConfig()
      if rimeAPI.schema_open(id, &schema) {
        schemaStyles = styles(&schema)
        _ = rimeAPI.config_close(&schema)
      }
    }
    return CandidateAppearance.switchesLanguage(schemaStyles ?? styles(&defaults) ?? [])
  }

  func reloadAppearance() {
    let appearance = CandidateAppearance.load()
    enableNotifications = !appearance.hideStatusPopup
    showStatusIcon = appearance.showsModeItem(switchKeys: switchKeysWork)
    refreshStatusItem()
    guard let panel, panel.activeTheme.appearance != appearance else { return }
    panel.applyAppearance(appearance)
    if panel.isVisible && !panel.isShowingStatusToast {
      panel.inputController?.reflowCandidates(in: panel)
    }
  }

  // Detect repeated launches that may indicate a bad configuration loop.
  func problematicLaunchDetected() -> Bool {
    var detected = false
    let logFile = FileManager.default.temporaryDirectory.appendingPathComponent("momonga_ime_launch.json", conformingTo: .json)
    do {
      let archive = try Data(contentsOf: logFile, options: [.uncached])
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .millisecondsSince1970
      let previousLaunch = try decoder.decode(Date.self, from: archive)
      if previousLaunch.timeIntervalSinceNow >= -2 {
        detected = true
      }
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {

    } catch {
      print("Error occurred during processing launch time archive: \(error.localizedDescription)")
      return detected
    }
    do {
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .millisecondsSince1970
      let record = try encoder.encode(Date.now)
      try record.write(to: logFile)
    } catch {
      print("Error occurred during saving launch time to archive: \(error.localizedDescription)")
    }
    return detected
  }

  func addObservers() {
    let center = NSWorkspace.shared.notificationCenter
    workspaceObservers.append(
      center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main, using: workspaceWillPowerOff)
    )

    let notifCenter = DistributedNotificationCenter.default()
    distributedObservers.append(
      notifCenter.addObserver(forName: .init("MomongaHealthCheck"), object: nil, queue: .main) { [weak self] note in
        guard let self,
              let nonce = note.object as? String, UUID(uuidString: nonce) != nil,
              let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return }
        if self.isDeploying {
          DistributedNotificationCenter.default().postNotificationName(
            .init("MomongaHealthReply"),
            object: nonce,
            userInfo: ["version": version, "ok": false, "deploying": true],
            deliverImmediately: true
          )
          return
        }
        guard self.config?.isOpen == true else { return }
        DistributedNotificationCenter.default().postNotificationName(
          .init("MomongaHealthReply"),
          object: nonce,
          userInfo: ["version": version, "ok": true, "deploying": false],
          deliverImmediately: true
        )
      }
    )
    notifCenter.addObserver(self, selector: #selector(appearanceDidChange(_:)),
                            name: CandidateAppearance.didChange, object: nil, suspensionBehavior: .deliverImmediately)
    distributedObservers.append(notifCenter.addObserver(forName: .init("MomongaReloadNotification"), object: nil, queue: .main, using: rimeNeedsReload))
    distributedObservers.append(notifCenter.addObserver(forName: .init("MomongaSyncNotification"), object: nil, queue: .main, using: rimeNeedsSync))
    distributedObservers.append(notifCenter.addObserver(forName: .init("MomongaToggleASCIIModeNotification"), object: nil, queue: .main, using: rimeToggleASCIIMode))
    distributedObservers.append(notifCenter.addObserver(forName: .init("MomongaGetASCIIModeNotification"), object: nil, queue: .main, using: rimeGetASCIIMode))
    // Hide the status icon immediately when the input method becomes inactive.
    notifCenter.addObserver(self, selector: #selector(inputSourceChanged(_:)),
                            name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String),
                            object: nil, suspensionBehavior: .deliverImmediately)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    print("Momonga input method is quitting.")
    rimeAPI.cleanup_all_sessions()
    warmSession = 0
    return .terminateNow
  }

}

extension RimeStringSlice {
  /// Bridge the slice's pointer + length to a Swift String, honoring `.length`.
  /// librime clips `.length` to the first Unicode character for abbreviated labels
  /// when no explicit `abbrev:` field is defined, so reading past `.length` (e.g. with
  /// `String(cString:)`) would incorrectly return the full `states:` value.
  var asString: String? {
    guard let ptr = str else { return nil }
    let data = Data(bytes: UnsafeRawPointer(ptr), count: Int(length))
    return String(data: data, encoding: .utf8)
  }
}

// swiftlint:disable:next cyclomatic_complexity
/// Match callbacks on the librime worker before handing them to the main queue.
/// A queued result from an earlier maintenance pass cannot complete a new request.
fileprivate final class DeploymentEvents: @unchecked Sendable {
  private let lock = NSLock()
  private var pending: String?
  private var started: String?

  func expect(_ request: String?) {
    lock.withLock { pending = request; started = nil }
  }

  func observe(_ event: String) -> String? {
    lock.withLock {
      if event == "start" {
        started = pending
        pending = nil
      }
      guard event == "failure" || event == "success" else { return nil }
      defer { started = nil }
      return started
    }
  }
}

private func notificationHandler(contextObject: UnsafeMutableRawPointer?, sessionId: RimeSessionId, messageTypeC: UnsafePointer<CChar>?, messageValueC: UnsafePointer<CChar>?) {
  guard let contextObject else { return }
  let delegate: SquirrelApplicationDelegate = Unmanaged<SquirrelApplicationDelegate>.fromOpaque(contextObject).takeUnretainedValue()

  let messageType = messageTypeC.map { String(cString: $0) }
  let messageValue = messageValueC.map { String(cString: $0) }

  if messageType == "deploy", let messageValue {
    DispatchQueue.main.async { DeveloperLog.log("rime", "deployment \(messageValue)") }
    let request = delegate.deploymentEvents.observe(messageValue)
    DispatchQueue.main.async {
      let suppressed = delegate.suppressDeployNotifications
      delegate.iCloudSync?.observeDeployment(messageValue)
      if messageValue == "success" || messageValue == "failure" {
        delegate.suppressDeployNotifications = false
        if let request {
          delegate.completeRequest(request, success: messageValue == "success")
        } else {
          delegate.loadSettings()
          delegate.drainDeferredDeploymentIfReady()
        }
      }
      guard !suppressed, ["start", "success", "failure"].contains(messageValue) else { return }
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_" + messageValue, comment: ""))
    }
    return
  }
  // The session that lists or deletes learned words is no one's input. Other messages than
  // deployment's come on the main thread.
  if LearnedWords.sessions.contains(sessionId) { return }
  // Nor is the session that keeps librime's shared resources loaded (V2.1-PAL-55).
  if delegate.openingWarmSession || (sessionId != 0 && sessionId == delegate.warmSession) { return }
  if messageType == "option" {
    let state = messageValue?.first != "!"
    let optionName: String?
    if state {
      optionName = messageValue
    } else if let value = messageValue {
      optionName = String(value[value.index(after: value.startIndex)...])
    } else {
      optionName = nil
    }
    if let optionName = optionName {
      optionName.withCString { name in
        var short = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, true).asString
        var long = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, false).asString
        if optionName == "ascii_mode" {
          delegate.updateStatusIcon(asciiMode: state)
          short = SquirrelApplicationDelegate.modeLabel(asciiMode: state)
          long = short
        }
        let show = {
          if delegate.enableNotifications {
            delegate.showStatusMessage(msgTextLong: long, msgTextShort: short)
          }
        }
        if Thread.isMainThread {
          show()
        } else {
          DispatchQueue.main.async(execute: show)
        }
      }
    }
    return
  } else if messageType == "property", messageValue?.hasPrefix("_refresh_ui=") == true {
    DispatchQueue.main.async {
      delegate.panel?.inputController?.refreshCandidates(for: sessionId)
    }
    return
  }

  if messageType == "schema", let messageValue = messageValue, let schemaName = try? /^[^\/]*\/(.*)$/.firstMatch(in: messageValue)?.output.1 {
    let name = String(schemaName)
    let show = {
      if delegate.enableNotifications {
        delegate.showStatusMessage(msgTextLong: name, msgTextShort: name)
      }
    }
    if Thread.isMainThread {
      show()
    } else {
      DispatchQueue.main.async(execute: show)
    }
    return
  }
}

private extension SquirrelApplicationDelegate {
  func showStatusMessage(msgTextLong: String?, msgTextShort: String?) {
    if !(msgTextLong ?? "").isEmpty || !(msgTextShort ?? "").isEmpty {
      panel?.updateStatus(long: msgTextLong ?? "", short: msgTextShort ?? "")
    }
  }

  func refreshStatusItem() {
    if showStatusIcon {
      if statusItem == nil {
        setupStatusItem()
      }
    } else if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
  }

  func setupStatusItem() {
    // Tests check `showStatusIcon` and never put an item in this Mac's menu bar.
    #if !IMK_BRIDGE_TESTS
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = item.button {
      button.font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
      button.toolTip = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "小飞鼠"
      (button.cell as? NSButtonCell)?.highlightsBy = []
      button.sendAction(on: [])
    }
    statusItem = item
    item.button?.title = statusTitle
    updateStatusItemVisibility()
    #endif
  }

  @objc func inputSourceChanged(_: Notification) {
    DispatchQueue.main.async { [weak self] in
      // Developer log: how long this holds the main queue, which a dictation's settle wait shares (V2.1-PAL-50).
      let started = ProcessInfo.processInfo.systemUptime
      self?.updateStatusItemVisibility()
      let icon = ProcessInfo.processInfo.systemUptime
      self?.dictationBridge?.inputSourceDidChange()
      self?.finalizeStrandedComposition()
      if DeveloperLog.enabled {
        let end = ProcessInfo.processInfo.systemUptime
        DeveloperLog.log("bridge", String(format: "input source change handled in %.1f ms (menu bar icon %.1f ms)",
                                          (end - started) * 1000, (icon - started) * 1000))
      }
    }
  }

  func updateStatusItemVisibility() {
    guard let statusItem = statusItem else { return }
    let currentInputSourceID = SquirrelInstaller.currentInputSourceID() ?? ""
    statusItem.isVisible = currentInputSourceID.hasPrefix("app.momonga.inputmethod.Momonga")
  }

  // macOS 26 does not call deactivateServer when the input source is switched
  // away by another process via TISSelectInputSource() (e.g. macism, Input
  // Source Pro): the pending composition is stranded and the candidate panel
  // is left orphaned on screen (#1140). The input-source-changed notification
  // is still delivered, so finalize the composition here as a fallback.
  // Switching via the menu bar calls deactivateServer first, making this a
  // no-op.
  func finalizeStrandedComposition(currentSource: () -> String? = SquirrelInstaller.currentInputSourceID) {
    if dictationBridge?.isTransitioningInputSource == true
        || dictationBridge?.hasActiveSession == true {
      return
    }
    let currentInputSourceID = currentSource() ?? ""
    guard !currentInputSourceID.hasPrefix("app.momonga.inputmethod.Momonga") else { return }
    var controllers: [SquirrelInputController] = []
    if let panelCtrl = panel?.inputController {
      controllers.append(panelCtrl)
    }
    if let bridgeCtrl = dictationBridge?.activeController,
       !controllers.contains(where: { $0 === bridgeCtrl }) {
      controllers.append(bridgeCtrl)
    }
    for controller in controllers {
      let ownsVisiblePanel = (panel?.inputController === controller && panel?.showsBar == true)
      if ownsVisiblePanel || controller.hasActiveComposition {
        controller.deactivateServer(nil)
      }
    }
  }

  func applyStatusIcon(asciiMode: Bool) {
    statusTitle = Self.modeLabel(asciiMode: asciiMode)
    statusItem?.button?.title = statusTitle
  }

  func shutdownRime() {
    config?.close()
    config = nil
    rimeAPI.finalize()
    warmSession = 0
  }

  func workspaceWillPowerOff(_: Notification) {
    print("Finalizing before logging out.")
    self.shutdownRime()
  }

  @objc private func appearanceDidChange(_ notification: Notification) {
    reloadAppearance()
  }

  func rimeNeedsReload(_ notification: Notification) {
    let id = notification.object as? String
    beginDeployment(id: id.flatMap { UUID(uuidString: $0) == nil ? nil : $0 })
  }

  func rimeNeedsSync(_ notification: Notification) {
    syncUserData(quiet: (notification.object as? String) == "quiet")
  }

  func rimeToggleASCIIMode(_ notification: Notification) {
    guard let mode = notification.object as? String else { return }
    let enableASCII = mode == "ascii"

    if enableASCII {
      NotificationCenter.default.post(name: .init("SquirrelSetASCIIModeNotification"), object: true)
    } else {
      NotificationCenter.default.post(name: .init("SquirrelSetASCIIModeNotification"), object: false)
    }
  }

  func rimeGetASCIIMode(_: Notification) {
    NotificationCenter.default.post(name: .init("SquirrelReportASCIIModeNotification"), object: nil)
  }

  func createDirIfNotExist(path: URL) {
    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: path.path()) {
      do {
        try fileManager.createDirectory(at: path, withIntermediateDirectories: true)
      } catch {
        print("Error creating user data directory: \(path.path())")
      }
    }
  }
}

extension NSApplication {
  var squirrelAppDelegate: SquirrelApplicationDelegate {
    self.delegate as! SquirrelApplicationDelegate
  }
}

extension SquirrelDictationBridge {
  /// `afterCommitReply` through the running bridge; without one, on the next turn of the main queue.
  static func afterCommitReply(_ work: @escaping () -> Void) {
    if let bridge = NSApp.squirrelAppDelegate.dictationBridge {
      bridge.afterCommitReply(work)
    } else {
      DispatchQueue.main.async(execute: work)
    }
  }
}
