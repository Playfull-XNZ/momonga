import Foundation
import os

/// One zip of the developer edition's records for the person to hand over: dictations, typing and
/// logs of the chosen days, crash reports of the last 30 days, the input method's warnings,
/// environment.json and the typing figures. Copies off the main thread, reports progress and
/// stops when cancelled.
final class DeveloperExport: @unchecked Sendable {
  enum Range: String, CaseIterable, Identifiable {
    case day, week, all
    var id: String { rawValue }
    var title: String {
      switch self {
      case .day: L("最近一天", "Last day")
      case .week: L("最近 7 天", "Last 7 days")
      case .all: L("全部", "All")
      }
    }
    /// The days included, counting today and the day the period began.
    var days: Int {
      switch self {
      case .day: 2
      case .week: 8
      case .all: 36_500
      }
    }
    /// The first day included, as folder and file names start with it.
    func oldestDay(now: Date) -> String {
      self == .all ? "" : DeveloperArchive.day.string(from: now.addingTimeInterval(-Double(days - 1) * 86_400))
    }
  }

  static let crashDays = 30
  /// Crash reports are named after the process: the companion, the input method and its palette.
  static let crashPrefixes = ["Momonga", "小飞鼠", "MomongaIME", "MomongaDictation"]

  let archive: DeveloperArchive
  let range: Range
  let environment: [String: Any]
  var crashReports = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
  /// librime's own log. Only its warnings and errors go in: they name files and deployment steps.
  var rimeLogs = FileManager.default.temporaryDirectory.appendingPathComponent("rime.momonga")
  private let state = OSAllocatedUnfairLock<(cancelled: Bool, zip: Process?)>(initialState: (false, nil))

  init(archive: DeveloperArchive, range: Range, environment: [String: Any]) {
    self.archive = archive
    self.range = range
    self.environment = environment
  }

  func cancel() {
    let zip = state.withLock { state -> Process? in
      state.cancelled = true
      return state.zip
    }
    zip?.terminate()
  }

  private var cancelled: Bool { state.withLock { $0.cancelled } }

  /// What goes in, as (source, path inside the zip).
  func files(now: Date = Date()) -> [(URL, String)] {
    let fm = FileManager.default
    let oldest = range.oldestDay(now: now)
    var result: [(URL, String)] = []
    func walk(_ dir: URL, as name: String, keep: (String) -> Bool) {
      guard let items = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
      for case let url as URL in items {
        let relative = String(url.path.dropFirst(dir.path.count + 1))
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              keep(String(relative.prefix(10))) else { continue }
        result.append((url, name + "/" + relative))
      }
    }
    for (dir, name) in [(archive.dictations, "Dictations"), (archive.typing, "Typing"), (archive.logs, "Logs")] {
      walk(dir, as: name) { $0 >= oldest }
    }
    let crashSince = now.addingTimeInterval(-Double(Self.crashDays) * 86_400)
    for file in (try? fm.contentsOfDirectory(at: crashReports, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
      let name = file.lastPathComponent
      guard Self.crashPrefixes.contains(where: { name.hasPrefix($0 + "-") || name.hasPrefix($0 + "_") }),
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
            modified >= crashSince else { continue }
      result.append((file, "CrashReports/" + name))
    }
    for file in (try? fm.contentsOfDirectory(at: rimeLogs, includingPropertiesForKeys: nil)) ?? []
    where file.lastPathComponent.contains(".WARNING.") || file.lastPathComponent.contains(".ERROR.") {
      result.append((file, "InputMethod/" + file.lastPathComponent))
    }
    return result
  }

  func run(to destination: URL, progress: @escaping @MainActor (Double) -> Void,
           done: @escaping @MainActor (Result<Void, Error>) -> Void) {
    DispatchQueue.global(qos: .utility).async {
      let fm = FileManager.default
      let staging = fm.temporaryDirectory.appendingPathComponent("Momonga-Export-\(UUID().uuidString)", isDirectory: true)
      let top = staging.appendingPathComponent("Momonga-Developer", isDirectory: true)
      defer { try? fm.removeItem(at: staging) }
      let result = Result<Void, Error> {
        try fm.createDirectory(at: top, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try DeveloperArchive.encode(self.environment).write(to: top.appendingPathComponent("environment.json"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(TypingStats.load(from: self.archive.typing, days: self.range.days))
          .write(to: top.appendingPathComponent("typing-stats.json"))
        let files = self.files()
        for (index, (source, path)) in files.enumerated() {
          guard !self.cancelled else { throw CocoaError(.userCancelled) }
          let target = top.appendingPathComponent(path)
          try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
          // A file can vanish meanwhile, such as a log being pruned; the rest still goes in.
          try? fm.copyItem(at: source, to: target)
          let share = Double(index + 1) / Double(max(files.count, 1)) * 0.8
          DispatchQueue.main.async { progress(share) }
        }
        let zip = staging.appendingPathComponent("export.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", top.path, zip.path]
        guard self.state.withLock({ state -> Bool in
          guard !state.cancelled else { return false }
          state.zip = process
          return true
        }) else { throw CocoaError(.userCancelled) }
        try process.run()
        process.waitUntilExit()
        guard !self.cancelled else { throw CocoaError(.userCancelled) }
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: zip, to: destination)
        devLog("export", "\(self.range.rawValue): \(files.count) files to \(destination.lastPathComponent)")
      }
      DispatchQueue.main.async {
        progress(1)
        done(result)
      }
    }
  }
}
