//
//  SquirrelApplicationDelegate.swift
//  Squirrel
//
//  Created by Leo Liu on 5/6/24.
//

import UserNotifications
#if canImport(Sparkle)
import Sparkle
#endif
import AppKit
import Carbon
import InputMethodKit

final class SquirrelApplicationDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
  static let rimeWikiURL = URL(string: "https://github.com/rime/home/wiki")!
  static let updateNotificationIdentifier = "SquirrelUpdateNotification"
  static let notificationIdentifier = "SquirrelNotification"

  let rimeAPI: RimeApi_stdbool = sharedRimeAPI
  var config: SquirrelConfig?
  var panel: SquirrelPanel?
  var enableNotifications = false
  private var isStartingDeployment = false
  private var deploymentID: String?
  private var deferredDeployment: (id: String?, deadline: TimeInterval)?
  private var deferredRetryWork: DispatchWorkItem?
  private var loadedSchemaID: String?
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
  var statusItem: NSStatusItem?
  var iCloudSync: SquirrelICloudSync?
  var dictationBridge: SquirrelDictationBridge?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var distributedObservers: [NSObjectProtocol] = []
#if canImport(Sparkle)
  let updateController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
  var supportsGentleScheduledUpdateReminders: Bool {
    true
  }

  func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
    NSApp.setActivationPolicy(.regular)
    if !state.userInitiated {
      NSApp.dockTile.badgeLabel = "1"
      let content = UNMutableNotificationContent()
      content.title = NSLocalizedString("A new update is available", comment: "Update")
      content.body = NSLocalizedString("Version [version] is now available", comment: "Update").replacingOccurrences(of: "[version]", with: update.displayVersionString)
      let request = UNNotificationRequest(identifier: Self.updateNotificationIdentifier, content: content, trigger: nil)
      UNUserNotificationCenter.current().add(request)
    }
  }

  func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
    NSApp.dockTile.badgeLabel = ""
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.updateNotificationIdentifier])
  }

  func standardUserDriverWillFinishUpdateSession() {
    NSApp.setActivationPolicy(.accessory)
  }
#endif

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
#if canImport(Sparkle)
    if response.notification.request.identifier == Self.updateNotificationIdentifier && response.actionIdentifier == UNNotificationDefaultActionIdentifier {
      updateController.updater.checkForUpdates()
    }
#endif

    completionHandler()
  }

  func startDictationBridgeIfNeeded() {
    if dictationBridge == nil {
      let bridge = SquirrelDictationBridge()
      bridge.maintenanceBlocked = { [weak self] in
        guard let self else { return true }
        return self.isDeploying || self.iCloudSync?.isLibrimeSyncActive == true
          || self.panel?.inputController?.hasActiveComposition == true
      }
      dictationBridge = bridge
    }
    dictationBridge?.start()
  }

  private func createCandidatePanel() {
    if NSApp.isHidden {
      NSApp.unhideWithoutActivation()
    }
    let createdPanel = SquirrelPanel(position: .zero)
    panel = createdPanel
    if let config = self.config, config.isOpen {
      createdPanel.load(config: config, forDarkMode: false)
      createdPanel.load(config: config, forDarkMode: true)
    }
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    createCandidatePanel()
    refreshStatusItem()
    addObservers()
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

  func applicationWillTerminate(_ notification: Notification) {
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
    loadedSchemaID = nil
    if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
  }

  func updateStatusIcon(asciiMode: Bool, schemaLabel: String?) {
    DispatchQueue.main.async { [weak self] in
      self?.applyStatusIcon(asciiMode: asciiMode, schemaLabel: schemaLabel)
    }
  }

  func deploy() {
    beginDeployment(id: nil)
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

  func openLogFolder() {
    NSWorkspace.shared.open(SquirrelApp.logDir)
  }

  func openRimeFolder() {
    NSWorkspace.shared.open(SquirrelApp.userDir)
  }

  struct CompanionState {
    let dictationEnabled: Bool
    let hotKeyDisplay: String
    let appLanguage: String
  }

  private static var companionSettingsURL: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appendingPathComponent("Momonga", isDirectory: true)
      .appendingPathComponent("settings.json")
  }

  func readCompanionState() -> CompanionState {
    guard let data = try? Data(contentsOf: Self.companionSettingsURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return CompanionState(dictationEnabled: false, hotKeyDisplay: "⌃⌥D", appLanguage: "system")
    }
    let enabled = obj["dictationEnabled"] as? Bool ?? false
    let lang = obj["appLanguage"] as? String ?? "system"
    let isEn = resolveMenuIsEnglish(appLanguage: lang)
    let hotKeyStr: String
    var formattedKeys: [String] = []
    if let hk = obj["hotKey"] as? [String: Any],
       let keyCode = hk["keyCode"] as? Int,
       let mods = hk["carbonModifiers"] as? Int {
      let s = Self.formatHotKey(keyCode: keyCode, carbonModifiers: mods, isEnglish: isEn)
      if !s.isEmpty { formattedKeys.append(s) }
    }
    if let extra = obj["additionalHotKeys"] as? [[String: Any]] {
      for hk in extra {
        if let keyCode = hk["keyCode"] as? Int,
           let mods = hk["carbonModifiers"] as? Int {
          let s = Self.formatHotKey(keyCode: keyCode, carbonModifiers: mods, isEnglish: isEn)
          if !s.isEmpty && !formattedKeys.contains(s) { formattedKeys.append(s) }
        }
      }
    }
    if formattedKeys.isEmpty {
      hotKeyStr = "⌃⌥D"
    } else {
      hotKeyStr = formattedKeys.prefix(2).joined(separator: " / ") + (formattedKeys.count > 2 ? "…" : "")
    }
    return CompanionState(dictationEnabled: enabled, hotKeyDisplay: hotKeyStr, appLanguage: lang)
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

  private static func formatHotKey(keyCode: Int, carbonModifiers: Int, isEnglish: Bool) -> String {
    var parts: [String] = []
    if (carbonModifiers & controlKey) != 0 { parts.append("⌃") }
    if (carbonModifiers & optionKey) != 0 { parts.append("⌥") }
    if (carbonModifiers & shiftKey) != 0 { parts.append("⇧") }
    if (carbonModifiers & cmdKey) != 0 { parts.append("⌘") }
    let keyName: String
    switch keyCode {
    case kVK_Space: keyName = "Space"
    case kVK_Return: keyName = "↩"
    case kVK_Tab: keyName = "⇥"
    case kVK_Delete: keyName = "⌫"
    case kVK_Escape: keyName = "⎋"
    case kVK_Function: keyName = "Fn"
    case kVK_RightOption: keyName = isEnglish ? "R⌥" : "右⌥"
    case kVK_RightCommand: keyName = isEnglish ? "R⌘" : "右⌘"
    case kVK_F1: keyName = "F1"
    case kVK_F2: keyName = "F2"
    case kVK_F3: keyName = "F3"
    case kVK_F4: keyName = "F4"
    case kVK_F5: keyName = "F5"
    case kVK_F6: keyName = "F6"
    case kVK_F7: keyName = "F7"
    case kVK_F8: keyName = "F8"
    case kVK_F9: keyName = "F9"
    case kVK_F10: keyName = "F10"
    case kVK_F11: keyName = "F11"
    case kVK_F12: keyName = "F12"
    case kVK_ANSI_A: keyName = "A"
    case kVK_ANSI_B: keyName = "B"
    case kVK_ANSI_C: keyName = "C"
    case kVK_ANSI_D: keyName = "D"
    case kVK_ANSI_E: keyName = "E"
    case kVK_ANSI_F: keyName = "F"
    case kVK_ANSI_G: keyName = "G"
    case kVK_ANSI_H: keyName = "H"
    case kVK_ANSI_I: keyName = "I"
    case kVK_ANSI_J: keyName = "J"
    case kVK_ANSI_K: keyName = "K"
    case kVK_ANSI_L: keyName = "L"
    case kVK_ANSI_M: keyName = "M"
    case kVK_ANSI_N: keyName = "N"
    case kVK_ANSI_O: keyName = "O"
    case kVK_ANSI_P: keyName = "P"
    case kVK_ANSI_Q: keyName = "Q"
    case kVK_ANSI_R: keyName = "R"
    case kVK_ANSI_S: keyName = "S"
    case kVK_ANSI_T: keyName = "T"
    case kVK_ANSI_U: keyName = "U"
    case kVK_ANSI_V: keyName = "V"
    case kVK_ANSI_W: keyName = "W"
    case kVK_ANSI_X: keyName = "X"
    case kVK_ANSI_Y: keyName = "Y"
    case kVK_ANSI_Z: keyName = "Z"
    case kVK_ANSI_0: keyName = "0"
    case kVK_ANSI_1: keyName = "1"
    case kVK_ANSI_2: keyName = "2"
    case kVK_ANSI_3: keyName = "3"
    case kVK_ANSI_4: keyName = "4"
    case kVK_ANSI_5: keyName = "5"
    case kVK_ANSI_6: keyName = "6"
    case kVK_ANSI_7: keyName = "7"
    case kVK_ANSI_8: keyName = "8"
    case kVK_ANSI_9: keyName = "9"
    case kVK_ANSI_Grave: keyName = "`"
    case kVK_ANSI_Minus: keyName = "-"
    case kVK_ANSI_Equal: keyName = "="
    case kVK_ANSI_LeftBracket: keyName = "["
    case kVK_ANSI_RightBracket: keyName = "]"
    case kVK_ANSI_Backslash: keyName = "\\"
    case kVK_ANSI_Semicolon: keyName = ";"
    case kVK_ANSI_Quote: keyName = "'"
    case kVK_ANSI_Comma: keyName = ","
    case kVK_ANSI_Period: keyName = "."
    case kVK_ANSI_Slash: keyName = "/"
    case kVK_ForwardDelete: keyName = "⌦"
    case kVK_Home: keyName = "↖"
    case kVK_End: keyName = "↘"
    case kVK_PageUp: keyName = "⇞"
    case kVK_PageDown: keyName = "⇟"
    case kVK_LeftArrow: keyName = "←"
    case kVK_RightArrow: keyName = "→"
    case kVK_DownArrow: keyName = "↓"
    case kVK_UpArrow: keyName = "↑"
    default: keyName = "Key(\(keyCode))"
    }
    if !keyName.isEmpty { parts.append(keyName) }
    return parts.joined()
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
      openCompanion(page: "recognition")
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

  func checkForUpdates() {
#if canImport(Sparkle)
    if updateController.updater.canCheckForUpdates {
      print("Checking for updates")
      updateController.updater.checkForUpdates()
    } else {
      print("Cannot check for updates")
    }
#endif
  }

  func openWiki() {
    NSWorkspace.shared.open(Self.rimeWikiURL)
  }

  static func showMessage(msgText: String?) {
    let center = UNUserNotificationCenter.current()
    func deliver() {
      let content = UNMutableNotificationContent()
      content.title = NSLocalizedString("Squirrel", comment: "")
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
    if rimeAPI.start_maintenance(fullCheck) {
      baseConfigDeployed = rimeAPI.deploy_config_file("squirrel.yaml", "config_version")
      return true
    }
    return false
  }

  func loadSettings() {
    loadedSchemaID = nil
    config?.close()
    let next = SquirrelConfig()
    // A failed reload must also replace the previous preset. A closed config
    // returns nil for all keys, leaving the built-in appearance intact.
    _ = next.openBaseConfig()
    config = next
    enableNotifications = (next.getString("show_notifications_when") ?? "never") != "never"
    showStatusIcon = next.getBool("status_icon/show") ?? false
    refreshStatusItem()
    panel?.load(config: next, forDarkMode: false)
    panel?.load(config: next, forDarkMode: true)
  }

  func loadSettings(for schemaID: String) {
    if schemaID.count == 0 || schemaID.first == "." {
      return
    }
    if loadedSchemaID == schemaID {
      return
    }
    let schema = SquirrelConfig()
    if let panel = panel, let config = self.config {
      if schema.open(schemaID: schemaID, baseConfig: config) && schema.has(section: "style") {
        panel.load(config: schema, forDarkMode: false)
        panel.load(config: schema, forDarkMode: true)
      } else {
        panel.load(config: config, forDarkMode: false)
        panel.load(config: config, forDarkMode: true)
      }
      loadedSchemaID = schemaID
    }
    schema.close()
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
    distributedObservers.append(notifCenter.addObserver(forName: .init("MomongaReloadNotification"), object: nil, queue: .main, using: rimeNeedsReload))
    distributedObservers.append(notifCenter.addObserver(forName: .init("MomongaSyncNotification"), object: nil, queue: .main, using: rimeNeedsSync))
    distributedObservers.append(notifCenter.addObserver(forName: .init("MomongaToggleASCIIModeNotification"), object: nil, queue: .main, using: rimeToggleASCIIMode))
    distributedObservers.append(notifCenter.addObserver(forName: .init("MomongaGetASCIIModeNotification"), object: nil, queue: .main, using: rimeGetASCIIMode))
    // Suspension behavior matters: the default coalescing holds notifications
    // back while the process is inactive, which is exactly the state Squirrel
    // enters when the user switches away — the icon would fail to hide until
    // the next activation. Deliver immediately instead.
    notifCenter.addObserver(self, selector: #selector(inputSourceChanged(_:)),
                            name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String),
                            object: nil, suspensionBehavior: .deliverImmediately)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    print("Momonga input method is quitting.")
    rimeAPI.cleanup_all_sessions()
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
  } else if messageType == "option" {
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
        let short = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, true).asString
        let long = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, false).asString
        if optionName == "ascii_mode" {
          delegate.updateStatusIcon(asciiMode: state, schemaLabel: short)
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
  } else if messageType == "property", let messageValue = messageValue,
            let eqIndex = messageValue.firstIndex(of: "="), messageValue.first == "_" {
    let key = String(messageValue[..<eqIndex])
    let value = String(messageValue[messageValue.index(after: eqIndex)...])
    DispatchQueue.main.async {
      do {
        try delegate.panel?.inputController?.handleReservedProperty(key: key, value: value, for: sessionId)
      } catch {
        print("Error processing handleReservedProperty: \(error)")
      }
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
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = item.button {
      button.font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
      button.toolTip = NSLocalizedString("Squirrel", comment: "")
      (button.cell as? NSButtonCell)?.highlightsBy = []
      button.sendAction(on: [])
    }
    statusItem = item
    applyStatusIcon(asciiMode: false, schemaLabel: nil)
    updateStatusItemVisibility()
  }

  @objc func inputSourceChanged(_: Notification) {
    DispatchQueue.main.async { [weak self] in
      self?.updateStatusItemVisibility()
      self?.finalizeStrandedComposition()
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
    if dictationBridge?.isBouncing == true
        || dictationBridge?.isTransitioningInputSource == true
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
      let ownsVisiblePanel = (panel?.inputController === controller && panel?.isVisible == true)
      if ownsVisiblePanel || controller.hasActiveComposition {
        controller.deactivateServer(nil)
      }
    }
  }

  func applyStatusIcon(asciiMode: Bool, schemaLabel: String?) {
    guard let button = statusItem?.button else { return }
    if let schemaLabel = schemaLabel, !schemaLabel.isEmpty {
      button.title = schemaLabel
    } else {
      button.title = asciiMode ? "Ａ" : "中"
    }
  }

  func shutdownRime() {
    config?.close()
    config = nil
    loadedSchemaID = nil
    rimeAPI.finalize()
  }

  func workspaceWillPowerOff(_: Notification) {
    print("Finalizing before logging out.")
    self.shutdownRime()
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
