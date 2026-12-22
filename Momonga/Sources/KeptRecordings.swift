import Darwin
import Foundation
import os

/// The whole recording of the dictation in progress, 16 kHz 16-bit mono, kept beside what the
/// engine receives so that a dictation that couldn't be recognized can be tried again. Recorder
/// callbacks append from the audio thread; chunks before `begin` or after `take` are dropped.
final class RecordingTape: Sendable {
  private let state = OSAllocatedUnfairLock(initialState: (accepting: false, pcm: Data()))

  func begin() { state.withLock { $0 = (true, Data()) } }

  func append(_ pcm: Data) {
    state.withLock { if $0.accepting { $0.pcm.append(pcm) } }
  }

  /// Ends the recording and hands over what it holds.
  func take() -> Data {
    state.withLock {
      defer { $0 = (false, Data()) }
      return $0.pcm
    }
  }

  func discard() { state.withLock { $0 = (false, Data()) } }
}

/// Recordings of dictations that couldn't be recognized, until their text is there or their entry
/// of 听写记录 goes. A recording is a file only while its entry is in the history file, otherwise
/// it stays in memory until quit. Files are owner-only, never in backups, sync, reports or logs.
@MainActor
final class KeptRecordings {
  let folder: URL
  private var memory: [UUID: Data] = [:]
  private var files: Set<UUID> = []

  init(folder: URL) {
    self.folder = folder
  }

  var ids: Set<UUID> { files.union(memory.keys) }

  func contains(_ id: UUID) -> Bool { files.contains(id) || memory[id] != nil }

  private func file(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).pcm") }

  /// Keeps `pcm` for the entry `id`. The file is written before the entry is saved, so a crash in
  /// between leaves a file without an entry, which the next start removes.
  func keep(_ pcm: Data, for id: UUID, onDisk: Bool) {
    guard onDisk else {
      memory[id] = pcm
      return
    }
    let fm = FileManager.default
    try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let temp = folder.appendingPathComponent(".\(id.uuidString).tmp")
    if fm.createFile(atPath: temp.path, contents: pcm, attributes: [.posixPermissions: 0o600]),
       rename(temp.path, file(id).path) == 0 {
      files.insert(id)
    } else {
      // A full disk keeps it in memory: the entry stays out of the file too (`isOnDisk`).
      unlink(temp.path)
      memory[id] = pcm
    }
  }

  func isOnDisk(_ id: UUID) -> Bool { files.contains(id) }

  func pcm(for id: UUID) -> Data? {
    if let data = memory[id] { return data }
    guard files.contains(id) else { return nil }
    return try? Data(contentsOf: file(id))
  }

  func remove(_ id: UUID) {
    memory[id] = nil
    if files.remove(id) != nil { unlink(file(id).path) }
  }

  func remove(_ ids: some Sequence<UUID>) { for id in ids { remove(id) } }

  func removeAll() {
    memory.removeAll()
    files.removeAll()
    try? FileManager.default.removeItem(at: folder)
  }

  /// The history is no longer saved on this Mac: the recordings leave the disk and stay until quit.
  func moveToMemory() {
    for id in files { memory[id] = pcm(for: id) }
    files.removeAll()
    try? FileManager.default.removeItem(at: folder)
  }

  /// At start: keeps the files of `entries` and removes every other file, including one written
  /// just before a crash.
  func reconcile(entries: Set<UUID>) {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    for name in names {
      let id = name.hasSuffix(".pcm") ? UUID(uuidString: String(name.dropLast(4))) : nil
      if let id, entries.contains(id) {
        files.insert(id)
      } else {
        let url = folder.appendingPathComponent(name)
        unlink(url.path)
      }
    }
  }

  /// Entries that can have a recording: no text yet, or a draft that stopped early.
  static func canKeep(_ record: DictationRecord) -> Bool {
    record.failReason == DictationRecord.unrecognized || record.failReason == "incomplete"
  }
}
