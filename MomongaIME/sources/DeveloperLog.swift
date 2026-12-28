import Foundation

/// The developer edition's files on this Mac: the typing record and the input method's log.
///
/// Recording needs both the developer edition (`MomongaEdition` in the input method's own
/// signed Info.plist) and `Developer/recording.json`, which the companion writes. The public
/// build never creates this object, so it keeps no file, folder or buffer.
///
/// Events are kept in memory on the main thread and written in batches on a background queue,
/// so the key path never touches a file. Every batch checks the switch again and opens its
/// file by path, so turning recording off or deleting the folder takes effect at once.
final class DeveloperFiles {
  nonisolated(unsafe) static var shared: DeveloperFiles?

  static var isDeveloperEdition: Bool {
    Bundle.main.object(forInfoDictionaryKey: "MomongaEdition") as? String == "developer"
  }

  /// `~/Library/Application Support/Momonga/Developer`. Nothing is created if it is gone.
  let root: URL
  private(set) var typing = false
  private(set) var logs = false
  private var switchStamp: Date?
  private var typingBatch: [TypingEvent] = []
  private var logBatch: [(Date, String, String)] = []
  private var flushScheduled = false
  private var reportedFailure = false
  var memoryTimer: Timer?
  private let queue = DispatchQueue(label: "app.momonga.developer-files", qos: .utility)
  static let batchDelay: TimeInterval = 5

  init(root: URL) {
    self.root = root
    refresh()
  }

  /// Read recording.json again if its modification date changed. A missing or unreadable file means no.
  func refresh() {
    let url = root.appending(component: "recording.json")
    let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    guard stamp != switchStamp || stamp == nil else { return }
    switchStamp = stamp
    struct Switch: Decodable { var typing: Bool?; var logs: Bool? }
    let value = stamp == nil ? nil : (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Switch.self, from: $0) }
    typing = value?.typing == true
    logs = value?.logs == true
    if !typing { typingBatch.removeAll() }
    if !logs { logBatch.removeAll() }
  }

  func record(_ event: TypingEvent) {
    #if IMK_BRIDGE_TESTS
    dispatchPrecondition(condition: .onQueue(.main))
    #endif
    guard typing else { return }
    typingBatch.append(event)
    scheduleFlush()
  }

  func log(_ area: String, _ message: String) {
    #if IMK_BRIDGE_TESTS
    dispatchPrecondition(condition: .onQueue(.main))
    #endif
    guard logs else { return }
    logBatch.append((Date(), area, message))
    scheduleFlush()
  }

  private func scheduleFlush() {
    guard !flushScheduled else { return }
    flushScheduled = true
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.batchDelay) { [weak self] in self?.flush() }
  }

  /// Hand the batch to the background queue. `wait` is for quitting and for tests.
  func flush(wait: Bool = false) {
    flushScheduled = false
    refresh()
    let events = typingBatch, lines = logBatch
    typingBatch.removeAll()
    logBatch.removeAll()
    guard !events.isEmpty || !lines.isEmpty else {
      if wait { queue.sync {} }
      return
    }
    let root = root
    let work = { [weak self] in
      let failed = !Self.write(events: events, lines: lines, root: root)
      guard failed else { return }
      DispatchQueue.main.async {
        guard let self, !self.reportedFailure else { return }
        self.reportedFailure = true
        self.log("files", "a batch could not be written and was dropped")
      }
    }
    if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
  }

  // MARK: Background queue

  private static func write(events: [TypingEvent], lines: [(Date, String, String)], root: URL) -> Bool {
    var ok = true
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    var byDay: [String: Data] = [:]
    var days: [String] = []
    for var event in events {
      let day = dayName(event.date)
      event.at = timestamp(event.date)
      guard let line = try? encoder.encode(event) else { continue }
      if byDay[day] == nil { days.append(day) }
      byDay[day, default: Data()].append(line + [0x0a])
    }
    for day in days {
      ok = append(byDay[day]!, to: "Typing/\(day).jsonl", root: root) && ok
    }
    byDay.removeAll()
    days.removeAll()
    for (date, area, message) in lines {
      let day = dayName(date)
      if byDay[day] == nil { days.append(day) }
      byDay[day, default: Data()].append(Data("\(timestamp(date)) \(area) \(message)\n".utf8))
    }
    for day in days {
      ok = append(byDay[day]!, to: "Logs/\(day)-ime.log", root: root) && ok
    }
    return ok
  }

  /// Folders 0700, files 0600. Nothing is created when `root` itself is gone.
  private static func append(_ data: Data, to path: String, root: URL) -> Bool {
    var info = stat()
    guard stat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
    let file = root.appending(path: path)
    let folder = file.deletingLastPathComponent().path
    if mkdir(folder, 0o700) != 0 && errno != EEXIST { return false }
    let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
        if n < 0 { if errno == EINTR { continue }; return false }
        offset += n
      }
      return true
    }
  }

  private static let formatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = .current
    return f
  }()

  private static func timestamp(_ date: Date) -> String {
    formatter.string(from: date)
  }

  private static func dayName(_ date: Date) -> String {
    let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
  }

  func logMemory() {
    guard logs else { return }
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    guard result == KERN_SUCCESS else { return }
    log("memory", "\(info.phys_footprint / 1_048_576) MB")
  }
}

/// One line of the input method's log: area and message, never typed or dictated text.
enum DeveloperLog {
  /// Whether lines are written, so a caller can skip the work of making one.
  static var enabled: Bool { DeveloperFiles.shared?.logs == true }

  static func log(_ area: String, _ message: @autoclosure () -> String) {
    guard let files = DeveloperFiles.shared, files.logs else { return }
    files.log(area, message())
  }

  /// V2.1-PAL-52, developer log only: when a step began, nil while no lines are written.
  static func stepStart() -> TimeInterval? {
    enabled ? ProcessInfo.processInfo.systemUptime : nil
  }

  /// V2.1-PAL-52, developer log only: one line "<name> took <ms> ms" when a step that began at
  /// `start` took longer than `limit` milliseconds.
  static func stepEnd(_ name: @autoclosure () -> String, _ start: TimeInterval?, over limit: Double = 5) {
    guard let start else { return }
    let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
    if ms > limit { log("timing", String(format: "%@ took %.1f ms", name(), ms)) }
  }

  /// V2.1-PAL-52, developer log only: `body`, timed as one step.
  static func step<T>(_ name: @autoclosure () -> String, over limit: Double = 5, _ body: () throws -> T) rethrows -> T {
    let start = stepStart()
    defer { stepEnd(name(), start, over: limit) }
    return try body()
  }

  /// V2.1-PAL-52, developer log only: the IMK entry points macOS calls on us, so a stall of the main
  /// thread can name the one that returned last before it and the one entered first after it.
  private static var lastEntry: (name: String, entered: TimeInterval, returned: TimeInterval)?
  private static var stallEnded: TimeInterval?

  /// An IMK entry point begins; nil while no lines are written.
  static func entryStart(_ name: StaticString) -> TimeInterval? {
    guard let start = stepStart() else { return nil }
    if let ended = stallEnded {
      stallEnded = nil
      log("timing", String(format: "first IMK entry after the stall: %@, %.1f ms after it ended", "\(name)",
                           (start - ended) * 1000))
    }
    return start
  }

  /// An IMK entry point returns: remembered for the stall lines, and "<name> took <ms> ms" over 5 ms
  /// unless `logged` is false.
  static func entryEnd(_ name: StaticString, _ start: TimeInterval?, logged: Bool = true) {
    guard let start else { return }
    lastEntry = ("\(name)", start, ProcessInfo.processInfo.systemUptime)
    if logged { stepEnd("\(name)", start) }
  }

  /// For a stall from `began` to `ended` (uptime): which IMK entry returned last before it ended, and
  /// remember to name the first one entered after it.
  static func stallEntries(began: TimeInterval, ended: TimeInterval) -> String {
    stallEnded = ended
    guard let last = lastEntry else { return "no IMK entry returned before it" }
    let entered = (last.entered - began) * 1000
    return String(format: "last IMK entry returned: %@, entered %.1f ms %@ the stall began, returned %.1f ms before it ended",
                  last.name, abs(entered), entered < 0 ? "before" : "after", (ended - last.returned) * 1000)
  }

  /// "HH:mm:ss.SSS" of a moment `secondsAgo` before now, for a line that reports a span after it ended.
  static func wallTime(secondsAgo: TimeInterval) -> String {
    wallFormatter.string(from: Date().addingTimeInterval(-secondsAgo))
  }

  private static let wallFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm:ss.SSS"
    return f
  }()
}

/// One line of Typing/<day>.jsonl. Fields that don't apply stay nil and are left out.
struct TypingEvent: Encodable {
  struct Pick: Encodable, Equatable {
    var input: String?
    var text: String
    var rank: Int?
    var seen: [String]
    var wait: Int?
    /// 长句增强's language model for the menu it came from: "ms=… items=… done=… moved=…", or why
    /// it didn't choose. Only where the schema turns the report on.
    var lm: String?
  }

  var k: String
  var at: String?
  var app: String?
  var schema: String?
  var input: String?
  var text: String?
  var length: Int?
  var how: String?
  var picks: [Pick]?
  var keys, back, moves, pages, ms, slowest: Int?
  var seen: [String]?
  var by: String?
  var deleted: String?
  var then: String?
  var after: Int?
  var source: String?
  var key: String?
  var before: String?
  var now: String?
  var to: String?
  var version, build, macos: String?
  var date = Date()

  init(_ k: String) { self.k = k }

  private enum CodingKeys: String, CodingKey {
    case k, at, app, schema, input, text, length, how, picks, keys, back, moves, pages, ms, slowest, seen, by,
         deleted, then, after, source, key, before, now, to, version, build, macos
  }
}
