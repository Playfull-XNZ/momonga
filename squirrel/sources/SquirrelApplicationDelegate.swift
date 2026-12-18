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

  let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  var config: SquirrelConfig?
  var panel: SquirrelPanel?
  var enableNotifications = false
  var suppressDeployNotifications = false
  var showStatusIcon: Bool = true
  var statusItem: NSStatusItem?
  var iCloudSync: SquirrelICloudSync?
  var dictationBridge: SquirrelDictationBridge?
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

  func applicationWillFinishLaunching(_ notification: Notification) {
    panel = SquirrelPanel(position: .zero)
    refreshStatusItem()
    addObservers()
    iCloudSync = SquirrelICloudSync(delegate: self)
    iCloudSync?.start()
    dictationBridge = SquirrelDictationBridge()
    dictationBridge?.start()
  }

  func applicationWillTerminate(_ notification: Notification) {
    dictationBridge?.stop()
    dictationBridge = nil
    iCloudSync?.stop()
    iCloudSync = nil
    // swiftlint:disable:next notification_center_detachment
    NotificationCenter.default.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
    panel?.hide()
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
    print("Start maintenance...")
    self.shutdownRime()
    self.startRime(fullCheck: true)
    self.loadSettings()
  }

  func syncUserData() {
    print("Sync user data")
    _ = rimeAPI.sync_user_data()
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
    if let hk = obj["hotKey"] as? [String: Any],
       let keyCode = hk["keyCode"] as? Int,
       let mods = hk["carbonModifiers"] as? Int {
      hotKeyStr = Self.formatHotKey(keyCode: keyCode, carbonModifiers: mods, isEnglish: isEn)
    } else {
      hotKeyStr = "⌃⌥D"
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
    default: keyName = ""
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
  func openSquirrelStudio(page: String? = nil) {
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

  /// Toggles voice dictation from the macOS input source menu.
  /// If 小飞鼠.app is running, notifies it live; otherwise updates settings.json and
  /// launches 小飞鼠.app in background when enabling.
  func toggleCompanionDictation() {
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: "app.momonga.studio")
    if !running.isEmpty {
      DistributedNotificationCenter.default().postNotificationName(
        .init("MomongaControlNotification"),
        object: nil,
        userInfo: ["action": "toggleDictation"],
        deliverImmediately: true
      )
      return
    }

    let url = Self.companionSettingsURL
    let fm = FileManager.default
    let appDir = url.deletingLastPathComponent()
    let legacyDir = appDir.deletingLastPathComponent().appendingPathComponent("SquirrelStudio", isDirectory: true)
    if !fm.fileExists(atPath: appDir.path), fm.fileExists(atPath: legacyDir.path) {
      try? fm.moveItem(at: legacyDir, to: appDir)
    }
    let existed = fm.fileExists(atPath: url.path)
    var obj = (try? Data(contentsOf: url))
      .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    let nextEnabled = !(obj["dictationEnabled"] as? Bool ?? false)
    obj["dictationEnabled"] = nextEnabled
    if !existed && obj["hasCompletedOnboarding"] == nil {
      obj["hasCompletedOnboarding"] = false
    }
    try? fm.createDirectory(at: appDir, withIntermediateDirectories: true)
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
      try? data.write(to: url, options: .atomic)
    }
    if nextEnabled, let appURL = companionAppURL() {
      let config = NSWorkspace.OpenConfiguration()
      config.activates = false
      config.arguments = ["--background"]
      NSWorkspace.shared.openApplication(at: appURL, configuration: config)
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
    center.requestAuthorization(options: [.alert, .provisional]) { _, error in
      if let error = error {
        print("User notification authorization error: \(error.localizedDescription)")
      }
    }
    center.getNotificationSettings { settings in
      if (settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional) && settings.alertSetting == .enabled {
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

    var squirrelTraits = RimeTraits.rimeStructInit()
    squirrelTraits.setCString(Bundle.main.sharedSupportPath!, to: \.shared_data_dir)
    squirrelTraits.setCString(SquirrelApp.userDir.path(), to: \.user_data_dir)
    squirrelTraits.setCString(SquirrelApp.logDir.path(), to: \.log_dir)
    squirrelTraits.setCString("Squirrel", to: \.distribution_code_name)
    squirrelTraits.setCString("鼠鬚管", to: \.distribution_name)
    squirrelTraits.setCString(Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as! String, to: \.distribution_version)
    squirrelTraits.setCString("rime.squirrel", to: \.app_name)
    rimeAPI.setup(&squirrelTraits)
  }

  func startRime(fullCheck: Bool) {
    print("Initializing la rime...")
    rimeAPI.initialize(nil)
    if rimeAPI.start_maintenance(fullCheck) {
      _ = rimeAPI.deploy_config_file("squirrel.yaml", "config_version")
    }
  }

  func loadSettings() {
    config = SquirrelConfig()
    if !config!.openBaseConfig() {
      return
    }

    enableNotifications = config!.getString("show_notifications_when") != "never"
    showStatusIcon = config!.getBool("status_icon/show") ?? true
    refreshStatusItem()
    if let panel = panel, let config = self.config {
      panel.load(config: config, forDarkMode: false)
      panel.load(config: config, forDarkMode: true)
    }
  }

  func loadSettings(for schemaID: String) {
    if schemaID.count == 0 || schemaID.first == "." {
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
    }
    schema.close()
  }

  // Detect repeated launches that may indicate a bad configuration loop.
  func problematicLaunchDetected() -> Bool {
    var detected = false
    let logFile = FileManager.default.temporaryDirectory.appendingPathComponent("squirrel_launch.json", conformingTo: .json)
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
    center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: nil, using: workspaceWillPowerOff)

    let notifCenter = DistributedNotificationCenter.default()
    notifCenter.addObserver(forName: .init("MomongaReloadNotification"), object: nil, queue: nil, using: rimeNeedsReload)
    notifCenter.addObserver(forName: .init("MomongaSyncNotification"), object: nil, queue: nil, using: rimeNeedsSync)
    notifCenter.addObserver(forName: .init("MomongaToggleASCIIModeNotification"), object: nil, queue: nil, using: rimeToggleASCIIMode)
    notifCenter.addObserver(forName: .init("MomongaGetASCIIModeNotification"), object: nil, queue: nil, using: rimeGetASCIIMode)
    // Suspension behavior matters: the default coalescing holds notifications
    // back while the process is inactive, which is exactly the state Squirrel
    // enters when the user switches away — the icon would fail to hide until
    // the next activation. Deliver immediately instead.
    notifCenter.addObserver(self, selector: #selector(inputSourceChanged(_:)),
                            name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String),
                            object: nil, suspensionBehavior: .deliverImmediately)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    print("Squirrel is quitting.")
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
private func notificationHandler(contextObject: UnsafeMutableRawPointer?, sessionId: RimeSessionId, messageTypeC: UnsafePointer<CChar>?, messageValueC: UnsafePointer<CChar>?) {
  let delegate: SquirrelApplicationDelegate = Unmanaged<SquirrelApplicationDelegate>.fromOpaque(contextObject!).takeUnretainedValue()

  let messageType = messageTypeC.map { String(cString: $0) }
  let messageValue = messageValueC.map { String(cString: $0) }

  if messageType == "deploy" {
    let suppressed = delegate.suppressDeployNotifications
    if messageValue == "success" || messageValue == "failure" {
      delegate.suppressDeployNotifications = false
    }
    guard !suppressed else { return }
    switch messageValue {
    case "start":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_start", comment: ""))
    case "success":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_success", comment: ""))
    case "failure":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_failure", comment: ""))
    default:
      break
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
        func shortLabel() -> String? {
          let stateLabelShort = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, true)
          return stateLabelShort.asString
        }
        func longLabel() -> String? {
          let stateLabelLong = delegate.rimeAPI.get_state_label_abbreviated(sessionId, name, state, false)
          return stateLabelLong.asString
        }
        if optionName == "ascii_mode" {
          delegate.updateStatusIcon(asciiMode: state, schemaLabel: shortLabel())
        }
        if delegate.enableNotifications {
          delegate.showStatusMessage(msgTextLong: longLabel(), msgTextShort: shortLabel())
        }
      }
    }
    return
  } else if messageType == "property", let messageValue = messageValue,
            let eqIndex = messageValue.firstIndex(of: "="), messageValue.first == "_" {
    let key = String(messageValue[..<eqIndex])
    let value = String(messageValue[messageValue.index(after: eqIndex)...])
    Task.detached { @MainActor in
      do {
        try delegate.panel?.inputController?.handleReservedProperty(key: key, value: value, for: sessionId)
      } catch {
        print("Error processing handleReservedProperty: \(error)")
      }
    }
    return
  }

  if delegate.enableNotifications {
    if messageType == "schema", let messageValue = messageValue, let schemaName = try? /^[^\/]*\/(.*)$/.firstMatch(in: messageValue)?.output.1 {
      delegate.showStatusMessage(msgTextLong: String(schemaName), msgTextShort: String(schemaName))
      return
    }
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
  func finalizeStrandedComposition() {
    let currentInputSourceID = SquirrelInstaller.currentInputSourceID() ?? ""
    guard !currentInputSourceID.hasPrefix("app.momonga.inputmethod.Momonga") else { return }
    if let inputController = panel?.inputController {
      inputController.deactivateServer(inputController.client())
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
    rimeAPI.finalize()
  }

  func workspaceWillPowerOff(_: Notification) {
    print("Finalizing before logging out.")
    self.shutdownRime()
  }

  func rimeNeedsReload(_: Notification) {
    print("Reloading rime on demand.")
    self.deploy()
  }

  func rimeNeedsSync(_ notification: Notification) {
    print("Sync rime on demand.")
    if (notification.object as? String) == "quiet" {
      suppressDeployNotifications = true
    }
    self.syncUserData()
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
