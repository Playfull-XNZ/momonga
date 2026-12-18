//
//  SquirrelDictationBridge.swift
//  Squirrel
//
//  Lightweight IMK bridge inside Momonga.app that lets 小飞鼠.app (app.momonga.studio)
//  commit dictated text directly into any macOS text field without Accessibility,
//  Input Monitoring, CGEventPost, or clipboard modification.
//

import AppKit
import Carbon
import InputMethodKit

final class SquirrelDictationBridge {
  static let prepareRequestNotification = Notification.Name("MomongaIMKPrepareRequest")
  static let updateMarkedRequestNotification = Notification.Name("MomongaIMKUpdateMarkedRequest")
  static let commitRequestNotification = Notification.Name("MomongaIMKCommitRequest")
  static let restoreRequestNotification = Notification.Name("MomongaIMKRestoreRequest")
  static let responseNotification = Notification.Name("MomongaIMKBridgeResponse")

  private static let momongaPrefix = "app.momonga.inputmethod.Momonga."
  private static let squirrelHansID = "app.momonga.inputmethod.Momonga.Hans"
  private static let abcID = "com.apple.keylayout.ABC"
  static let ipcDir = "/tmp/momonga-imk-bridge-\(getuid())"

  weak var activeController: SquirrelInputController?
  private(set) var lastActivationTime: Date = .distantPast

  private weak var preparedController: SquirrelInputController?
  private var preparedFrontBundleID: String = ""
  private var preparedPrevSourceID: String = ""
  private var preparedSwitchedSource: Bool = false
  private var lastMarkedSeq: Int = 0

  private var pendingActivationCallback: ((SquirrelInputController?) -> Void)?
  private var pendingTimeoutWorkItem: DispatchWorkItem?
  private var pendingBounceWorkItem: DispatchWorkItem?

  func start() {
    try? FileManager.default.createDirectory(atPath: Self.ipcDir, withIntermediateDirectories: true)
    let center = DistributedNotificationCenter.default()
    center.addObserver(self, selector: #selector(handlePrepare(_:)), name: Self.prepareRequestNotification, object: nil, suspensionBehavior: .deliverImmediately)
    center.addObserver(self, selector: #selector(handleUpdateMarked(_:)), name: Self.updateMarkedRequestNotification, object: nil, suspensionBehavior: .deliverImmediately)
    center.addObserver(self, selector: #selector(handleCommit(_:)), name: Self.commitRequestNotification, object: nil, suspensionBehavior: .deliverImmediately)
    center.addObserver(self, selector: #selector(handleRestore(_:)), name: Self.restoreRequestNotification, object: nil, suspensionBehavior: .deliverImmediately)
  }

  func stop() {
    cancelPendingActivation()
    DistributedNotificationCenter.default().removeObserver(self)
  }

  private func cancelPendingActivation() {
    pendingBounceWorkItem?.cancel()
    pendingBounceWorkItem = nil
    pendingTimeoutWorkItem?.cancel()
    pendingTimeoutWorkItem = nil
    if let cb = pendingActivationCallback {
      pendingActivationCallback = nil
      cb(nil)
    }
  }

  func controllerDidActivate(_ controller: SquirrelInputController, client: IMKTextInput?) {
    activeController = controller
    lastActivationTime = Date()
    if !preparedFrontBundleID.isEmpty && controller.hasActiveClient {
      let currentFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
      let clientID = controller.activeClientBundleID
      if currentFront == preparedFrontBundleID && (clientID.isEmpty || clientID == preparedFrontBundleID) {
        preparedController = controller
      }
    }
    if let cb = pendingActivationCallback, controller.hasActiveClient {
      pendingActivationCallback = nil
      pendingTimeoutWorkItem?.cancel()
      pendingTimeoutWorkItem = nil
      cb(controller)
    }
  }

  func controllerDidDeactivate(_ controller: SquirrelInputController) {
    if activeController === controller {
      activeController = nil
    }
  }

  // MARK: - IPC Handlers

  @objc private func handlePrepare(_ notification: Notification) {
    guard let reqID = notification.object as? String, !reqID.isEmpty else { return }
    let req = readJSON(reqID: reqID)
    let switchNow = (req["switchNow"] as? Bool) ?? true

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.cancelPendingActivation()
      let frontApp = NSWorkspace.shared.frontmostApplication
      let frontBundle = frontApp?.bundleIdentifier ?? ""
      let frontName = frontApp?.localizedName ?? ""
      let prevSource = self.currentInputSourceID() ?? ""
      let secure = IsSecureEventInputEnabled()

      self.preparedFrontBundleID = frontBundle
      self.preparedPrevSourceID = prevSource
      self.preparedSwitchedSource = false
      self.preparedController = nil
      self.lastMarkedSeq = 0

      if secure {
        self.sendResponse(reqID: reqID, payload: [
          "ok": false,
          "reason": "secure_input",
          "frontApp": frontBundle,
          "frontAppName": frontName,
          "previousInputSource": prevSource
        ])
        return
      }

      if !switchNow {
        // Delayed-switch mode: only snapshot frontApp & previous source now; switch at commit time.
        if prevSource.hasPrefix("app.momonga.inputmethod.Momonga"),
           let ctrl = self.activeController,
           ctrl.hasActiveClient {
          _ = ctrl.prepareForDictation()
        }
        self.sendResponse(reqID: reqID, payload: [
          "ok": true,
          "deferred": true,
          "frontApp": frontBundle,
          "frontAppName": frontName,
          "previousInputSource": prevSource
        ])
        return
      }

      let alreadySquirrel = prevSource.hasPrefix("app.momonga.inputmethod.Momonga")
      let needSwitch = !alreadySquirrel
      let switchStart = Date()

      self.acquireSquirrelController(expectedFrontApp: frontBundle, switchStart: switchStart) { controller, activationMs in
        guard let controller = controller, controller.hasActiveClient else {
          if needSwitch && !prevSource.isEmpty {
            _ = self.selectInputSource(id: prevSource)
          }
          self.sendResponse(reqID: reqID, payload: [
            "ok": false,
            "reason": "no_client",
            "frontApp": frontBundle,
            "frontAppName": frontName,
            "previousInputSource": prevSource,
            "activationMs": activationMs
          ])
          return
        }

        let (hadPreedit, _) = controller.prepareForDictation()
        self.preparedController = controller
        self.preparedSwitchedSource = needSwitch
        self.sendResponse(reqID: reqID, payload: [
          "ok": true,
          "deferred": false,
          "frontApp": frontBundle,
          "frontAppName": frontName,
          "clientBundleID": controller.activeClientBundleID,
          "previousInputSource": prevSource,
          "hadPreedit": hadPreedit,
          "activationMs": activationMs
        ])
      }
    }
  }

  @objc private func handleUpdateMarked(_ notification: Notification) {
    let path = "\(Self.ipcDir)/marked.json"
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return
    }
    let text = (obj["text"] as? String) ?? ""
    let seq = (obj["seq"] as? Int) ?? 0
    let expectedFront = (obj["expectedFrontApp"] as? String) ?? ""

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if seq > 0 && seq < self.lastMarkedSeq {
        return
      }
      if seq > 0 {
        self.lastMarkedSeq = seq
      }
      let currentFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
      let targetFront = expectedFront.isEmpty ? self.preparedFrontBundleID : expectedFront
      if !targetFront.isEmpty && currentFront != targetFront {
        self.preparedController?.clearDictationMarkedText()
        return
      }
      guard let controller = self.activeController,
            controller.hasActiveClient,
            !IsSecureEventInputEnabled() else {
        return
      }
      let clientID = controller.activeClientBundleID
      if !targetFront.isEmpty && !clientID.isEmpty && clientID != targetFront {
        return
      }
      self.preparedController = controller
      _ = controller.updateDictationMarkedText(text)
    }
  }

  @objc private func handleCommit(_ notification: Notification) {
    guard let reqID = notification.object as? String, !reqID.isEmpty else { return }
    let req = readJSON(reqID: reqID)
    let text = (req["text"] as? String) ?? ""
    let expectedFront = (req["expectedFrontApp"] as? String) ?? preparedFrontBundleID
    let prevSource = (req["previousInputSource"] as? String) ?? preparedPrevSourceID
    let deferred = (req["deferred"] as? Bool) ?? false
    let useMarkedText = (req["useMarkedText"] as? Bool) ?? false

    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      let currentFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""

      if IsSecureEventInputEnabled() {
        self.preparedController?.clearDictationMarkedText()
        self.restoreIfNeeded(prevSource: prevSource)
        self.sendResponse(reqID: reqID, payload: ["ok": false, "reason": "secure_input"])
        return
      }

      if !expectedFront.isEmpty && currentFront != expectedFront {
        self.preparedController?.clearDictationMarkedText()
        self.restoreIfNeeded(prevSource: prevSource)
        self.sendResponse(reqID: reqID, payload: [
          "ok": false,
          "reason": "focus_changed",
          "expectedFrontApp": expectedFront,
          "currentFrontApp": currentFront
        ])
        return
      }

      if deferred {
        let alreadySquirrel = prevSource.hasPrefix("app.momonga.inputmethod.Momonga")
        let needSwitch = !alreadySquirrel
        self.preparedSwitchedSource = needSwitch
        self.acquireSquirrelController(expectedFrontApp: currentFront, switchStart: Date()) { controller, activationMs in
          guard let controller = controller, controller.hasActiveClient else {
            self.restoreIfNeeded(prevSource: prevSource)
            self.sendResponse(reqID: reqID, payload: ["ok": false, "reason": "no_client", "activationMs": activationMs])
            return
          }
          _ = controller.prepareForDictation()
          self.performInsertAndRestore(reqID: reqID, controller: controller, text: text, useMarkedText: useMarkedText, prevSource: prevSource, activationMs: activationMs)
        }
        return
      }

      if let controller = self.activeController,
         controller.hasActiveClient,
         (expectedFront.isEmpty || controller.activeClientBundleID.isEmpty || controller.activeClientBundleID == expectedFront) {
        self.performInsertAndRestore(reqID: reqID, controller: controller, text: text, useMarkedText: useMarkedText, prevSource: prevSource, activationMs: 0)
        return
      }

      // Frontmost app is still unchanged, but Electron/Chromium may have cycled or detached its IMK
      // controller during speech. Re-acquire Squirrel cleanly instead of returning a false focus_changed.
      self.acquireSquirrelController(expectedFrontApp: currentFront, switchStart: Date()) { controller, activationMs in
        guard let controller = controller, controller.hasActiveClient else {
          self.restoreIfNeeded(prevSource: prevSource)
          self.sendResponse(reqID: reqID, payload: ["ok": false, "reason": "no_client", "activationMs": activationMs])
          return
        }
        self.performInsertAndRestore(reqID: reqID, controller: controller, text: text, useMarkedText: useMarkedText, prevSource: prevSource, activationMs: activationMs)
      }
    }
  }

  @objc private func handleRestore(_ notification: Notification) {
    let reqID = (notification.object as? String) ?? ""
    let req = reqID.isEmpty ? [:] : readJSON(reqID: reqID)
    let prevSource = (req["previousInputSource"] as? String) ?? preparedPrevSourceID
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.preparedController?.clearDictationMarkedText()
      self.restoreIfNeeded(prevSource: prevSource)
      if !reqID.isEmpty {
        self.sendResponse(reqID: reqID, payload: ["ok": true])
      }
    }
  }

  private func performInsertAndRestore(
    reqID: String,
    controller: SquirrelInputController,
    text: String,
    useMarkedText: Bool,
    prevSource: String,
    activationMs: Int
  ) {
    let result = controller.insertDictationText(text, useMarkedText: useMarkedText)
    let nonEditable = (result.rangeBefore.location == NSNotFound && result.rangeAfter.location == NSNotFound)
      || result.clientBundleID == "com.apple.UserNotificationCenter"
    let ok = result.inserted && !nonEditable

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
      guard let self = self else { return }
      self.restoreIfNeeded(prevSource: prevSource)
      self.sendResponse(reqID: reqID, payload: [
        "ok": ok,
        "reason": ok ? "inserted" : "non_editable",
        "clientBundleID": result.clientBundleID,
        "activationMs": activationMs
      ])
    }
  }

  private func restoreIfNeeded(prevSource: String) {
    cancelPendingActivation()
    let shouldRestore = preparedSwitchedSource && !prevSource.isEmpty && !prevSource.hasPrefix("app.momonga.inputmethod.Momonga")
    preparedController = nil
    preparedSwitchedSource = false
    if shouldRestore {
      _ = selectInputSource(id: prevSource)
    }
  }

  private func acquireSquirrelController(
    expectedFrontApp: String,
    switchStart: Date,
    completion: @escaping (SquirrelInputController?, Int) -> Void
  ) {
    // 1. Fast path: if Squirrel already holds an active client for the frontmost app, use it immediately.
    if let ctrl = activeController, ctrl.hasActiveClient {
      let clientID = ctrl.activeClientBundleID
      if expectedFrontApp.isEmpty || clientID.isEmpty || clientID == expectedFrontApp {
        completion(ctrl, 0)
        return
      }
    }

    // 2. Inspect LIVE current input source at commit time (not stale prevSource from start of recording).
    let liveSource = currentInputSourceID() ?? ""
    let liveIsSquirrel = liveSource.hasPrefix("app.momonga.inputmethod.Momonga")

    if liveIsSquirrel {
      // Squirrel is already selected in TIS while activeController is nil (common in Electron/Chromium
      // after idle or IMK restart). Bounce through ABC with 140ms settle time so HIToolbox fires activateServer.
      bounceThroughABCAndWait(switchStart: switchStart, waitDuration: 0.90, completion: completion)
    } else {
      // Direct switch to Squirrel (fast path: 10-35ms). If Electron/HIToolbox doesn't deliver activateServer
      // within 380ms, automatically recover with a clean ABC -> 140ms -> Squirrel bounce.
      selectSquirrelAndWait(switchStart: switchStart, waitDuration: 0.38) { [weak self] ctrl, ms in
        guard let self = self else {
          completion(nil, ms)
          return
        }
        if let ctrl = ctrl, ctrl.hasActiveClient {
          completion(ctrl, ms)
          return
        }
        self.bounceThroughABCAndWait(switchStart: switchStart, waitDuration: 0.85, completion: completion)
      }
    }
  }

  private func bounceThroughABCAndWait(
    switchStart: Date,
    waitDuration: TimeInterval,
    completion: @escaping (SquirrelInputController?, Int) -> Void
  ) {
    cancelPendingActivation()
    _ = selectInputSource(id: Self.abcID)
    let work = DispatchWorkItem { [weak self] in
      guard let self = self else {
        completion(nil, Int(Date().timeIntervalSince(switchStart) * 1000))
        return
      }
      self.pendingBounceWorkItem = nil
      self.selectSquirrelAndWait(switchStart: switchStart, waitDuration: waitDuration, completion: completion)
    }
    pendingBounceWorkItem = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
  }

  private func selectSquirrelAndWait(
    switchStart: Date,
    waitDuration: TimeInterval,
    completion: @escaping (SquirrelInputController?, Int) -> Void
  ) {
    cancelPendingActivation()
    pendingActivationCallback = { ctrl in
      completion(ctrl, Int(Date().timeIntervalSince(switchStart) * 1000))
    }

    let rc = selectBestMomongaInputSource()
    if rc != noErr {
      pendingActivationCallback = nil
      completion(nil, Int(Date().timeIntervalSince(switchStart) * 1000))
      return
    }
    if pendingActivationCallback == nil { return }
    if let ctrl = activeController, ctrl.hasActiveClient, lastActivationTime >= switchStart {
      pendingActivationCallback = nil
      completion(ctrl, Int(Date().timeIntervalSince(switchStart) * 1000))
      return
    }

    let timeout = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      self.pendingTimeoutWorkItem = nil
      self.pendingActivationCallback = nil
      let ms = Int(Date().timeIntervalSince(switchStart) * 1000)
      if let ctrl = self.activeController, ctrl.hasActiveClient {
        completion(ctrl, ms)
      } else {
        completion(nil, ms)
      }
    }
    pendingTimeoutWorkItem = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + waitDuration, execute: timeout)
  }

  private func selectBestMomongaInputSource() -> OSStatus {
    // Prefer enabled Hans mode, but fall back cleanly to any enabled Momonga mode (e.g. Hant-only users).
    if selectInputSource(id: Self.squirrelHansID) == noErr {
      return noErr
    }
    guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else {
      return OSStatus(paramErr)
    }
    for src in list {
      guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
      let id = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
      if id.hasPrefix(Self.momongaPrefix) {
        let rc = TISSelectInputSource(src)
        if rc == noErr { return noErr }
      }
    }
    return OSStatus(paramErr)
  }

  // MARK: - Helpers

  private func currentInputSourceID() -> String? {
    guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) else { return nil }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
  }

  private func selectInputSource(id: String) -> OSStatus {
    let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
          let source = list.first else { return OSStatus(paramErr) }
    return TISSelectInputSource(source)
  }

  private func readJSON(reqID: String) -> [String: Any] {
    let path = "\(Self.ipcDir)/req-\(reqID).json"
    defer { try? FileManager.default.removeItem(atPath: path) }
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return [:]
    }
    return obj
  }

  private func sendResponse(reqID: String, payload: [String: Any]) {
    let path = "\(Self.ipcDir)/res-\(reqID).json"
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
      try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    DistributedNotificationCenter.default().postNotificationName(
      Self.responseNotification,
      object: reqID,
      userInfo: nil,
      deliverImmediately: true
    )
  }
}
