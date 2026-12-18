import Foundation

struct IMKPrepareResult {
  let ok: Bool
  let reason: String
  let deferred: Bool
  let frontApp: String
  let frontAppName: String
  let previousInputSource: String
}

struct IMKCommitResult {
  let ok: Bool
  let reason: String
  let clientBundleID: String
  let activationMs: Int
}

final class IMKBridgeClient {
  private static let prepareNotif = Notification.Name("MomongaIMKPrepareRequest")
  private static let updateMarkedNotif = Notification.Name("MomongaIMKUpdateMarkedRequest")
  private static let commitNotif = Notification.Name("MomongaIMKCommitRequest")
  private static let restoreNotif = Notification.Name("MomongaIMKRestoreRequest")
  private static let responseNotif = Notification.Name("MomongaIMKBridgeResponse")
  private static let ipcDir = "/tmp/momonga-imk-bridge-\(getuid())"

  private var pending: [String: ([String: Any]) -> Void] = [:]
  private var markedSeq: Int = 0
  private let lock = NSLock()

  init() {
    try? FileManager.default.createDirectory(atPath: Self.ipcDir, withIntermediateDirectories: true)
    DistributedNotificationCenter.default().addObserver(
      self,
      selector: #selector(handleResponse(_:)),
      name: Self.responseNotif,
      object: nil,
      suspensionBehavior: .deliverImmediately
    )
  }

  deinit {
    DistributedNotificationCenter.default().removeObserver(self)
  }

  func prepare(switchNow: Bool) async -> IMKPrepareResult {
    let resp = await sendRequest(
      name: Self.prepareNotif,
      payload: ["switchNow": switchNow],
      timeout: 2.0
    )
    return IMKPrepareResult(
      ok: (resp["ok"] as? Bool) ?? false,
      reason: (resp["reason"] as? String) ?? "timeout",
      deferred: (resp["deferred"] as? Bool) ?? !switchNow,
      frontApp: (resp["frontApp"] as? String) ?? "",
      frontAppName: (resp["frontAppName"] as? String) ?? "",
      previousInputSource: (resp["previousInputSource"] as? String) ?? ""
    )
  }

  func commit(text: String, expectedFrontApp: String, previousInputSource: String, deferred: Bool) async -> IMKCommitResult {
    let resp = await sendRequest(
      name: Self.commitNotif,
      payload: [
        "text": text,
        "expectedFrontApp": expectedFrontApp,
        "previousInputSource": previousInputSource,
        "deferred": deferred,
        "useMarkedText": false
      ],
      timeout: 2.4
    )
    return IMKCommitResult(
      ok: (resp["ok"] as? Bool) ?? false,
      reason: (resp["reason"] as? String) ?? "timeout",
      clientBundleID: (resp["clientBundleID"] as? String) ?? "",
      activationMs: (resp["activationMs"] as? Int) ?? 0
    )
  }

  func updateMarkedText(_ text: String, expectedFrontApp: String) {
    let seq: Int = lock.withLock {
      markedSeq &+= 1
      if markedSeq <= 0 { markedSeq = 1 }
      return markedSeq
    }
    let payload: [String: Any] = [
      "text": text,
      "seq": seq,
      "expectedFrontApp": expectedFrontApp
    ]
    let path = "\(Self.ipcDir)/marked.json"
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
      try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    DistributedNotificationCenter.default().postNotificationName(
      Self.updateMarkedNotif,
      object: "\(seq)",
      userInfo: nil,
      deliverImmediately: true
    )
  }

  func restore(previousInputSource: String) {
    let reqID = UUID().uuidString
    writeRequest(reqID: reqID, payload: ["previousInputSource": previousInputSource])
    DistributedNotificationCenter.default().postNotificationName(
      Self.restoreNotif,
      object: reqID,
      userInfo: nil,
      deliverImmediately: true
    )
  }

  private func sendRequest(name: Notification.Name, payload: [String: Any], timeout: TimeInterval) async -> [String: Any] {
    let reqID = UUID().uuidString
    writeRequest(reqID: reqID, payload: payload)

    return await withCheckedContinuation { continuation in
      var completed = false
      let finish: ([String: Any]) -> Void = { dict in
        self.lock.lock()
        let already = completed
        completed = true
        self.pending.removeValue(forKey: reqID)
        self.lock.unlock()
        if !already {
          continuation.resume(returning: dict)
        }
      }

      lock.lock()
      pending[reqID] = finish
      lock.unlock()

      DistributedNotificationCenter.default().postNotificationName(
        name,
        object: reqID,
        userInfo: nil,
        deliverImmediately: true
      )

      DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
        finish(["ok": false, "reason": "bridge_timeout"])
      }
    }
  }

  @objc private func handleResponse(_ notification: Notification) {
    guard let reqID = notification.object as? String else { return }
    let path = "\(Self.ipcDir)/res-\(reqID).json"
    defer { try? FileManager.default.removeItem(atPath: path) }
    var dict: [String: Any] = [:]
    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      dict = obj
    }
    lock.lock()
    let cb = pending[reqID]
    lock.unlock()
    cb?(dict)
  }

  private func writeRequest(reqID: String, payload: [String: Any]) {
    let path = "\(Self.ipcDir)/req-\(reqID).json"
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: []) {
      try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
  }
}
