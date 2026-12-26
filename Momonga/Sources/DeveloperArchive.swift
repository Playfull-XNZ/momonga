import Foundation
import os

/// What the developer edition keeps on this Mac once its notice was accepted: every dictation with
/// its audio, and a detailed log. The public edition creates none of it: no file, folder or default.
/// Writes go through one utility queue, so dictation never waits for the disk, and a failed write
/// is reported once and changes nothing else.
final class DeveloperArchive: @unchecked Sendable {
  nonisolated(unsafe) static var shared = DeveloperArchive(
    edition: .current, root: SettingsStore.shared.appSupportDir.appendingPathComponent("Developer", isDirectory: true),
    defaults: .standard)

  /// The two switches in 通用. Missing until the notice was answered.
  static let dictationsKey = "DeveloperSaveDictations"
  static let typingKey = "DeveloperSaveTyping"
  static let maxReplyBytes = 1 << 20
  static let logDays = 90

  let edition: Edition
  let root: URL
  private let defaults: UserDefaults
  private let on = OSAllocatedUnfairLock(initialState: Switches())
  private let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
  private let active = OSAllocatedUnfairLock<DictationArchive?>(initialState: nil)
  /// Header and query values of the requests made so far. A reply can repeat one ("Invalid token:
  /// sk-…"), so every line and record is cleaned of them before it is written.
  private let secrets = OSAllocatedUnfairLock(initialState: Set<String>())
  let queue = DispatchQueue(label: "app.momonga.studio.developer", qos: .utility)
  /// Called on the main queue after the first failed write, with what to show.
  var onFailure: ((String) -> Void)?

  init(edition: Edition, root: URL, defaults: UserDefaults) {
    self.edition = edition
    self.root = root
    self.defaults = defaults
  }

  var dictations: URL { root.appendingPathComponent("Dictations", isDirectory: true) }
  var logs: URL { root.appendingPathComponent("Logs", isDirectory: true) }
  /// What the input method records: `{"typing": true, "logs": true}`. No file means nothing.
  var recordingFile: URL { root.appendingPathComponent("recording.json") }

  struct Switches: Equatable {
    var dictations = false
    var typing = false
    /// Both programs log while either switch is on.
    var logs: Bool { dictations || typing }
  }

  /// Saving happens only in the developer edition, after the notice was accepted.
  var switches: Switches { on.withLock { $0 } }
  var isOn: Bool { switches.logs }
  var savesDictations: Bool { switches.dictations }
  var needsNotice: Bool { edition == .developer && defaults.object(forKey: Self.dictationsKey) == nil }
  var failureMessage: String? { failure.withLock { $0 } }

  /// The dictation being recorded or processed, while saving is on.
  var current: DictationArchive? { active.withLock { $0 } }

  /// At launch. The public edition only deletes what a developer build left for the input method.
  func launch() {
    guard edition == .developer else {
      if FileManager.default.fileExists(atPath: recordingFile.path) { try? FileManager.default.removeItem(at: recordingFile) }
      return
    }
    apply(Switches(dictations: defaults.bool(forKey: Self.dictationsKey), typing: defaults.bool(forKey: Self.typingKey)))
    queue.async { self.pruneLogs(now: Date()) }
  }

  /// Before an uninstall removes the folder: stop writing, without changing the saved switches,
  /// and let queued writes finish, so nothing creates the folder again (V2.1-PAL-22).
  func stopForUninstall() {
    on.withLock { $0 = Switches() }
    queue.sync {}
  }

  /// The notice's buttons and the two switches.
  func set(_ next: Switches) {
    guard edition == .developer else { return }
    defaults.set(next.dictations, forKey: Self.dictationsKey)
    defaults.set(next.typing, forKey: Self.typingKey)
    let before = switches
    log("settings", "保存听写 = \(next.dictations), 保存打字 = \(next.typing)")
    apply(next)
    if !before.logs { log("settings", "保存听写 = \(next.dictations), 保存打字 = \(next.typing)") }
  }

  private func apply(_ next: Switches) {
    on.withLock { $0 = next }
    queue.async {
      if next.logs { self.prepare() }
      self.writeRecordingFile(next)
    }
  }

  /// Written only when it differs, and deleted when nothing is to be recorded.
  private func writeRecordingFile(_ next: Switches) {
    let fm = FileManager.default
    guard next.logs else {
      if fm.fileExists(atPath: recordingFile.path) { try? fm.removeItem(at: recordingFile) }
      return
    }
    let data = Self.encode(["typing": next.typing, "logs": true])
    if (try? Data(contentsOf: recordingFile)) != data { write(data, to: recordingFile) }
  }

  // MARK: Log

  /// One line per event in Logs/<day>.log. Nothing is built or written unless saving is on.
  func log(_ area: String, _ message: @autoclosure () -> String) {
    guard isOn else { return }
    let now = Date()
    let line = "\(Self.time.string(from: now)) [\(area)] \(redact(message()))\n"
    queue.async {
      self.append(Data(line.utf8), to: self.logs.appendingPathComponent(Self.day.string(from: now) + ".log"))
    }
  }

  // MARK: Dictations

  /// Starts keeping a dictation, after secure input was checked.
  func begin(id: UUID, pressUptime: TimeInterval, started: Date) -> DictationArchive? {
    guard savesDictations else { return nil }
    let folder = dictations.appendingPathComponent(Self.day.string(from: started), isDirectory: true)
      .appendingPathComponent(Self.folderTime.string(from: started) + "-" + Self.shortID(id), isDirectory: true)
    let record = DictationArchive(id: id, folder: folder, pressUptime: pressUptime, started: started, owner: self)
    active.withLock { $0 = record }
    return record
  }

  func release(_ record: DictationArchive) {
    active.withLock { if $0 === record { $0 = nil } }
  }

  static func shortID(_ id: UUID) -> String { String(id.uuidString.lowercased().prefix(6)) }

  /// The folders of these dictations. A folder name carries the first characters of its id, and
  /// dictation.json the whole id.
  func folders(for ids: Set<UUID>) -> [URL] {
    let fm = FileManager.default
    let suffixes = Set(ids.map { "-" + Self.shortID($0) })
    let days = (try? fm.contentsOfDirectory(at: dictations, includingPropertiesForKeys: nil)) ?? []
    return days.flatMap { day in
      ((try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? []).filter { folder in
        guard suffixes.contains(where: folder.lastPathComponent.hasSuffix),
              let data = try? Data(contentsOf: folder.appendingPathComponent("dictation.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = (json["id"] as? String).flatMap(UUID.init) else { return false }
        return ids.contains(id)
      }
    }
  }

  /// Deleting an entry of 听写记录 also deletes what was kept of it. Works with saving off too.
  func delete(ids: Set<UUID>) {
    guard edition == .developer, !ids.isEmpty else { return }
    queue.async {
      for folder in self.folders(for: ids) { try? FileManager.default.removeItem(at: folder) }
    }
  }

  /// Clearing the history deletes every kept dictation.
  func deleteDictations() {
    guard edition == .developer else { return }
    queue.async { try? FileManager.default.removeItem(at: self.dictations) }
  }

  var typing: URL { root.appendingPathComponent("Typing", isDirectory: true) }

  /// 删除全部: dictations, typing and logs. The input method opens its files anew for every batch.
  func deleteAll(done: @escaping @Sendable () -> Void = {}) {
    guard edition == .developer else { return }
    queue.async {
      for url in [self.dictations, self.typing, self.logs] { try? FileManager.default.removeItem(at: url) }
      if self.isOn { self.prepare() }
      DispatchQueue.main.async(execute: done)
    }
  }

  /// What the person did later with a dictation's text, added to its dictation.json.
  func amend(id: UUID, action: String, _ extra: [String: Any] = [:]) {
    guard savesDictations else { return }
    let entry = extra.merging(["action": action, "at": Self.iso.string(from: Date())]) { a, _ in a }
    queue.async {
      for folder in self.folders(for: [id]) {
        let file = folder.appendingPathComponent("dictation.json")
        guard let data = try? Data(contentsOf: file),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
        json["afterwards"] = (json["afterwards"] as? [Any] ?? []) + [entry]
        self.write(self.encoded(json), to: file)
      }
    }
  }

  struct Summary: Equatable { var dictations = 0; var bytes: Int64 = 0 }

  /// The number of kept dictations and the size of everything kept.
  func summary() -> Summary {
    var result = Summary()
    let fm = FileManager.default
    guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return result }
    for case let url as URL in walk {
      let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      guard values?.isRegularFile == true else { continue }
      result.bytes += Int64(values?.fileSize ?? 0)
      if url.lastPathComponent == "dictation.json" { result.dictations += 1 }
    }
    return result
  }

  // MARK: Files

  static let readme = """
    这里是小飞鼠开发者版保存的内容，用来找出问题、提高准确率：每次听写的录音、识别和整理结果，打字的拼音、候选词和修改，以及运行日志。
    它们只在这台 Mac 上，不会上传。可以随时删除这个文件夹，或在小飞鼠「通用 › 开发者版」里关闭、导出或删除。

    This folder holds what the Momonga Developer edition keeps to find problems and improve accuracy: \
    the recording, recognized and polished text of each dictation, typed pinyin, candidates and \
    corrections, and logs. They stay on this Mac and are never uploaded. You can delete this folder \
    at any time, or turn saving off, export or delete it in Momonga's General › Developer section.

    """

  /// Folders 0700, files 0600, kept out of Spotlight and Time Machine.
  func prepare() {
    let fm = FileManager.default
    for dir in [root, dictations, logs] {
      do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      } catch { return report(error) }
    }
    var root = root
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? root.setResourceValues(values)
    if !fm.fileExists(atPath: root.appendingPathComponent(".metadata_never_index").path) {
      write(Data(), to: root.appendingPathComponent(".metadata_never_index"))
    }
    if !fm.fileExists(atPath: root.appendingPathComponent("README.txt").path) {
      write(Data(Self.readme.utf8), to: root.appendingPathComponent("README.txt"))
    }
  }

  func makeFolder(_ url: URL) -> Bool {
    do {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
      return true
    } catch {
      report(error)
      return false
    }
  }

  func write(_ data: Data, to url: URL) {
    do {
      try data.write(to: url, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    } catch { report(error) }
  }

  private func append(_ data: Data, to url: URL) {
    let fm = FileManager.default
    if !fm.fileExists(atPath: url.path) {
      guard makeFolder(url.deletingLastPathComponent()) else { return }
      guard fm.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
        return report(CocoaError(.fileWriteUnknown))
      }
      return
    }
    do {
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: data)
    } catch { report(error) }
  }

  /// A full disk or a read-only folder: say so once, in the log if it can still be written and in 通用.
  func report(_ error: Error) {
    let first = failure.withLock { state -> Bool in
      guard state == nil else { return false }
      state = L("无法保存录音和日志：\(error.localizedDescription)", "Couldn't save recordings and logs: \(error.localizedDescription)")
      return true
    }
    guard first else { return }
    let message = failureMessage ?? ""
    Logger(subsystem: "app.momonga.studio", category: "developer").error("\(message, privacy: .public)")
    DispatchQueue.main.async { self.onFailure?(message) }
  }

  func pruneLogs(now: Date) {
    let fm = FileManager.default
    let oldest = Self.day.string(from: now.addingTimeInterval(-Double(Self.logDays) * 86_400))
    for file in (try? fm.contentsOfDirectory(atPath: logs.path)) ?? [] where String(file.prefix(10)) < oldest {
      try? fm.removeItem(at: logs.appendingPathComponent(file))
    }
  }

  /// Headers that never carry a secret; every other header value is treated as one.
  static let plainHeaders: Set<String> = ["accept", "content-type", "content-length", "user-agent", "x-title",
                                          "accept-language", "accept-encoding", "connection",
                                          "x-api-resource-id", "x-api-connect-id"]

  /// Remembers the secret values a request carries, before anything about it is written.
  func noteSecrets(of request: URLRequest) {
    guard isOn else { return }
    var found = Set<String>()
    for (name, value) in request.allHTTPHeaderFields ?? [:] where !Self.plainHeaders.contains(name.lowercased()) {
      for part in [value, value.replacingOccurrences(of: "Bearer ", with: "")] where part.count >= 6 { found.insert(part) }
    }
    for item in request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) })?.queryItems ?? [] {
      if let value = item.value, value.count >= 16 { found.insert(value) }
    }
    let noted = found
    secrets.withLock { $0.formUnion(noted) }
  }

  /// Replaces every remembered secret with •••, longest first.
  func redact(_ text: String) -> String {
    let known = secrets.withLock { $0 }
    guard !known.isEmpty else { return text }
    return known.sorted { $0.count > $1.count }.reduce(text) { $0.replacingOccurrences(of: $1, with: "•••") }
  }

  /// JSON that can always be written. JSONSerialization raises, past any `try`, on NaN or infinity.
  static func encode(_ json: [String: Any]) -> Data {
    let safe = finite(json)
    guard JSONSerialization.isValidJSONObject(safe) else { return Data("{}".utf8) }
    return (try? JSONSerialization.data(withJSONObject: safe, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
  }

  /// JSON for a dictation, cleaned of every secret seen.
  func encoded(_ json: [String: Any]) -> Data {
    Data(redact(String(decoding: Self.encode(json), as: UTF8.self)).utf8)
  }

  private static func finite(_ value: Any) -> Any {
    switch value {
    case let dict as [String: Any]: return dict.mapValues(finite)
    case let list as [Any]: return list.map(finite)
    case let number as Double where !number.isFinite: return "\(number)"
    case let number as Float where !number.isFinite: return "\(number)"
    case is String, is Bool, is Int, is Double, is Float, is NSNull: return value
    case let number as NSNumber: return number.doubleValue.isFinite ? number : "\(number)"
    default: return "\(value)"
    }
  }

  private static func formatter(_ format: String) -> DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = format
    return f
  }
  static let day = formatter("yyyy-MM-dd")
  static let folderTime = formatter("HHmmss")
  static let time = formatter("yyyy-MM-dd HH:mm:ss.SSS")
  static let iso: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = .current
    return f
  }()

  /// This Mac, for each dictation and the export.
  static var machine: [String: Any] {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var model = [CChar](repeating: 0, count: max(size, 1))
    sysctlbyname("hw.model", &model, &size, nil, 0)
    let info = Bundle.main.infoDictionary ?? [:]
    return [
      "app_version": info["CFBundleShortVersionString"] as? String ?? "",
      "build": info["CFBundleVersion"] as? String ?? "",
      "macos": ProcessInfo.processInfo.operatingSystemVersionString,
      "mac_model": String(cString: model),
      "memory_gb": Int(ProcessInfo.processInfo.physicalMemory >> 30),
    ]
  }
}

/// The log of the developer edition. Does nothing, including building the message, unless saving is on.
func devLog(_ area: String, _ message: @autoclosure () -> String) {
  DeveloperArchive.shared.log(area, message())
}

/// One dictation: audio.wav written while recording, so a crash still leaves a playable file, and
/// dictation.json written when recording stops and again at the end. Every change goes through the
/// archive's queue; after `finish` or `discard` nothing more is written.
final class DictationArchive: @unchecked Sendable {
  let id: UUID
  let folder: URL
  let pressUptime: TimeInterval
  private unowned let owner: DeveloperArchive
  // Only touched on owner.queue.
  private var json: [String: Any]
  private var wav: FileHandle?
  private var pcmBytes: UInt32 = 0
  private var closed = false
  private var failed = false
  private let firstAudio = OSAllocatedUnfairLock(initialState: false)

  init(id: UUID, folder: URL, pressUptime: TimeInterval, started: Date, owner: DeveloperArchive) {
    self.id = id
    self.folder = folder
    self.pressUptime = pressUptime
    self.owner = owner
    json = DeveloperArchive.machine.merging([
      "format": 1, "id": id.uuidString, "start": DeveloperArchive.iso.string(from: started), "timeline": [Any](),
    ]) { a, _ in a }
  }

  var hasAudio: Bool { firstAudio.withLock { $0 } }

  private var ms: Int { Int(((ProcessInfo.processInfo.systemUptime - pressUptime) * 1000).rounded()) }

  /// Sets a top-level field; nil leaves it out.
  func set(_ key: String, _ value: Any?) {
    guard let value else { return }
    owner.queue.async { if !self.closed { self.json[key] = value } }
  }

  /// Merges fields into a section, such as "engine" or "polish".
  func merge(_ section: String, _ fields: [String: Any]) {
    owner.queue.async {
      guard !self.closed else { return }
      var current = self.json[section] as? [String: Any] ?? [:]
      current.merge(fields) { _, new in new }
      self.json[section] = current
    }
  }

  /// Appends to a list in a section, such as the on-device model's pieces.
  func append(_ section: String, _ key: String, _ item: Any) {
    owner.queue.async {
      guard !self.closed else { return }
      var current = self.json[section] as? [String: Any] ?? [:]
      current[key] = (current[key] as? [Any] ?? []) + [item]
      self.json[section] = current
    }
  }

  /// A reply or message stream from a cloud engine, kept up to 1 MB with a note when cut.
  func reply(_ text: String) {
    owner.queue.async {
      guard !self.closed else { return }
      var rec = self.json["recognition"] as? [String: Any] ?? [:]
      let kept = rec["reply"] as? String ?? ""
      // A reply that repeated the text before the cursor is not kept, nor what follows it.
      guard rec["reply_cut"] == nil, rec["echo_removed"] == nil else { return }
      if kept.utf8.count + text.utf8.count > DeveloperArchive.maxReplyBytes {
        rec["reply"] = kept + String(decoding: text.utf8.prefix(DeveloperArchive.maxReplyBytes - kept.utf8.count), as: UTF8.self)
        rec["reply_cut"] = "cut at 1 MB"
      } else {
        rec["reply"] = kept.isEmpty ? text : kept + "\n" + text
      }
      self.json["recognition"] = rec
    }
  }

  /// A step on the timeline, in milliseconds from the key press.
  func event(_ name: String, _ extra: [String: Any] = [:]) {
    let entry = extra.merging(["ms": ms, "event": name]) { a, _ in a }
    owner.queue.async {
      guard !self.closed else { return }
      self.json["timeline"] = (self.json["timeline"] as? [Any] ?? []) + [entry]
    }
  }

  /// The complete error: domain, code, message, and what lies under it.
  func error(_ error: Error, step: String) {
    let ns = error as NSError
    var fields: [String: Any] = ["step": step, "domain": ns.domain, "code": ns.code, "message": ns.localizedDescription]
    if let debug = ns.userInfo[NSDebugDescriptionErrorKey] as? String { fields["detail"] = debug }
    if let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
      fields["underlying"] = "\(under.domain) \(under.code): \(under.localizedDescription)"
    }
    merge("error", fields)
    event("error", ["step": step, "message": ns.localizedDescription])
  }

  /// Audio exactly as the recognizer got it, written off the audio thread.
  func appendPCM(_ pcm: Data) {
    guard !pcm.isEmpty else { return }
    if firstAudio.withLock({ seen in defer { seen = true }; return !seen }) { event("first_audio") }
    owner.queue.async { self.writePCM(pcm) }
  }

  private func writePCM(_ pcm: Data) {
    guard !closed, !failed else { return }
    do {
      if wav == nil {
        guard owner.makeFolder(folder) else { failed = true; return }
        let url = folder.appendingPathComponent("audio.wav")
        guard FileManager.default.createFile(atPath: url.path, contents: WAVEncoder.encode(pcm16Mono: Data()),
                                             attributes: [.posixPermissions: 0o600]) else {
          throw CocoaError(.fileWriteUnknown)
        }
        wav = try FileHandle(forWritingTo: url)
      }
      guard let wav else { return }
      try wav.seekToEnd()
      try wav.write(contentsOf: pcm)
      pcmBytes &+= UInt32(pcm.count)
      // Keep the header right after every piece, so the file plays even if 小飞鼠 stops here.
      for (offset, value) in [(UInt64(4), 36 + pcmBytes), (UInt64(40), pcmBytes)] {
        try wav.seek(toOffset: offset)
        try withUnsafeBytes(of: value.littleEndian) { try wav.write(contentsOf: Data($0)) }
      }
    } catch {
      failed = true
      owner.report(error)
    }
  }

  /// Writes dictation.json as it stands, when recording stops.
  func save() {
    owner.queue.async { self.flush() }
  }

  private func flush() {
    guard !closed, owner.makeFolder(folder) else { return }
    var json = self.json
    if pcmBytes > 0 { json["audio_file_bytes"] = Int(pcmBytes) + 44 }
    owner.write(owner.encoded(json), to: folder.appendingPathComponent("dictation.json"))
  }

  /// The last write. Fields that don't apply stay out.
  func finish(outcome: String, _ fields: [String: Any] = [:]) {
    merge("outcome", fields.merging(["result": outcome]) { a, _ in a })
    set("end", DeveloperArchive.iso.string(from: Date()))
    owner.release(self)
    owner.queue.async {
      guard !self.closed else { return }
      self.flush()
      self.closed = true
      try? self.wav?.close()
      self.wav = nil
    }
  }

  /// Secure input came on: nothing of this dictation stays.
  func discard() {
    owner.release(self)
    owner.queue.async {
      self.closed = true
      try? self.wav?.close()
      self.wav = nil
      try? FileManager.default.removeItem(at: self.folder)
    }
  }
}

extension DeveloperArchive {
  /// A network request in the log: method, host, path, status, time and size, and on failure the
  /// first 4 KB of the body. Never a header, so never a key or token.
  static func logRequest(_ request: URLRequest, started: Date, status: Int?, body: Data?, error: Error? = nil) {
    shared.noteSecrets(of: request)
    shared.log("network", {
      let url = request.url
      let ms = Int(Date().timeIntervalSince(started) * 1000)
      var line = "\(request.httpMethod ?? "GET") \(url?.host ?? "?")\(url?.path ?? "") → "
        + (status.map(String.init) ?? "no reply") + " \(ms)ms sent=\(request.httpBody?.count ?? 0) got=\(body?.count ?? 0)"
      if let error { line += " error=\((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)" }
      if let body, status.map({ !(200...299).contains($0) }) ?? (error != nil) {
        line += " body=" + String(decoding: body.prefix(4096), as: UTF8.self)
      }
      return line
    }())
  }
}
