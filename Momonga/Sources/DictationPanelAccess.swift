import AppKit
import Carbon

/// Only an explicit setting change installs or enables the auxiliary input source.
/// The relay selects this palette for one dictation. This installer never selects a keyboard.
actor DictationPanelAccess {
  typealias Identity = ReleaseVerifier.Identity
  enum State { case absent, disabled, enabled }
  enum Status {
    case off, ready, updateRequired, incompatible
    var enabled: Bool { self != .off }
    var canRelay: Bool { self == .ready }
  }

  @MainActor protocol Catalog: Sendable {
    func state() throws -> State
    func register(_ url: URL) throws
    func requestEnable() throws
    func stop(_ url: URL) async throws
    func disable() throws
  }

  private static let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/MomongaDictation.app")
  static let isBundled = Bundle.main.object(forInfoDictionaryKey: "MomongaSupportsDictationPanel") as? Bool == true
    && FileManager.default.fileExists(atPath: embedded.path)
  static let shared = DictationPanelAccess(
    payload: embedded,
    destination: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/MomongaDictation.app"),
    host: { try ReleaseVerifier.verify(Bundle.main.bundleURL, ime: false, allowDevelopment: true, assess: false) },
    verify: { try ReleaseVerifier.verifyPalette($0, allowDevelopment: true, assess: false) },
    catalog: SystemCatalog()
  )

  private let payload: URL
  private let destination: URL
  private let host: () throws -> Identity
  private let verify: (URL) throws -> Identity
  private let catalog: any Catalog
  private let fm = FileManager.default
  private var busy = false

  init(payload: URL, destination: URL, host: @escaping () throws -> Identity,
       verify: @escaping (URL) throws -> Identity, catalog: any Catalog) {
    self.payload = payload
    self.destination = destination
    self.host = host
    self.verify = verify
    self.catalog = catalog
  }

  func status() async -> Status {
    guard fm.fileExists(atPath: destination.path), let current = try? host(),
          let old = try? installed(for: current), (try? await catalog.state()) == .enabled else {
      return .off
    }
    if old == current { return .ready }
    if old.build < current.build, (try? verify(payload)) == current { return .updateRequired }
    return .incompatible
  }

  private func installed(for current: Identity) throws -> Identity? {
    guard try fileID(destination) != nil else { return nil }
    let old = try verify(destination)
    guard old.team == current.team, old.development == current.development else { throw POSIXError(.EPERM) }
    return old
  }

  // lstat also rejects dangling symlinks. Recheck the inode after any suspension,
  // especially the potentially long system consent prompt.
  private func fileID(_ url: URL) throws -> ino_t? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw POSIXError(.EACCES)
    }
    guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(),
          url.resolvingSymlinksInPath().path == url.standardizedFileURL.path else { throw POSIXError(.EPERM) }
    return info.st_ino
  }

  func setEnabled(_ enabled: Bool) async throws {
    guard !busy else { throw POSIXError(.EBUSY) }
    busy = true
    defer { busy = false }
    let existing = try fileID(destination)
    if existing == nil && !enabled { return }
    let app = try host()
    let old = try installed(for: app)
    guard enabled else {
      try await catalog.stop(destination)
      guard try fileID(destination) == existing else { throw POSIXError(.ESTALE) }
      try await catalog.disable()
      try await waitUntil { $0 != .enabled }
      guard try fileID(destination) == existing,
            try installed(for: app) == old else { throw POSIXError(.EBUSY) }
      try fm.removeItem(at: destination)
      return
    }
    guard try verify(payload) == app, old == app || (old?.build ?? 0) < app.build else {
      throw POSIXError(.EINVAL)
    }
    if old == app {
      try await activate()
      return
    }
    let parent = destination.deletingLastPathComponent()
    let library = parent.deletingLastPathComponent()
    guard try fileID(library) != nil else { throw POSIXError(.ENOENT) }
    if try fileID(parent) == nil {
      try fm.createDirectory(at: parent, withIntermediateDirectories: false)
    }
    let stage = library.appendingPathComponent(".momonga-panel-" + UUID().uuidString)
    try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let copy = stage.appendingPathComponent(payload.lastPathComponent)
    var cleanStage = true
    defer { if cleanStage { try? fm.removeItem(at: stage) } }
    try fm.copyItem(at: payload, to: copy)
    guard let new = try fileID(copy), try verify(copy) == app else { throw POSIXError(.EPERM) }
    if existing != nil {
      try await catalog.stop(destination)
    } else {
      // An immediately preceding removal may still appear in the catalog.
      // Never adopt another registered source with the same identifier.
      try await waitUntil {
        guard $0 != .enabled else { throw POSIXError(.EEXIST) }
        return $0 == .absent
      }
    }
    guard try fileID(destination) == existing else { throw POSIXError(.ESTALE) }
    let flags = existing == nil ? RENAME_EXCL : RENAME_SWAP
    guard renamex_np(copy.path, destination.path, UInt32(flags)) == 0 else { throw POSIXError(.EIO) }
    cleanStage = existing == nil
    guard try fileID(copy) == existing else { throw POSIXError(.ESTALE) }
    do {
      try await activate()
      guard try fileID(destination) == new else { throw POSIXError(.ESTALE) }
      cleanStage = true
    } catch {
      guard try fileID(destination) == new,
            renamex_np(destination.path, copy.path, UInt32(flags)) == 0 else { throw POSIXError(.ESTALE) }
      cleanStage = true
      throw error
    }
  }

  private func activate() async throws {
    if try await catalog.state() == .absent {
      try await catalog.register(destination)
      try await waitUntil { $0 != .absent }
    }
    if try await catalog.state() == .enabled { return }
    try await catalog.requestEnable()
    try await waitUntil { $0 == .enabled }
  }

  // HIToolbox may publish a catalog change after a successful operation.
  // Re-read the state without registering again or showing a second prompt.
  private func waitUntil(_ ready: (State) throws -> Bool) async throws {
    for attempt in 0...20 {
      if attempt > 0 { try await Task.sleep(for: .milliseconds(100)) }
      if try await ready(catalog.state()) { return }
    }
    throw POSIXError(.ETIMEDOUT)
  }
}

private struct SystemCatalog: DictationPanelAccess.Catalog {
  nonisolated init() {}
  private func palette() throws -> TISInputSource? {
    let query = [kTISPropertyBundleID as String: ReleaseVerifier.paletteID]
    guard let list = TISCreateInputSourceList(query as CFDictionary, true)?.takeRetainedValue() as? [TISInputSource]
    else { throw POSIXError(.EIO) }
    guard let source = list.first else { return nil }
    func value(_ key: CFString) -> String? {
      guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
      return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }
    guard list.count == 1, value(kTISPropertyBundleID) == ReleaseVerifier.paletteID,
          value(kTISPropertyInputSourceID) == ReleaseVerifier.paletteID,
          value(kTISPropertyInputSourceCategory) == kTISCategoryPaletteInputSource as String,
          value(kTISPropertyInputSourceType) == kTISTypeCharacterPalette as String
    else { throw POSIXError(.EINVAL) }
    return source
  }

  private func flag(_ source: TISInputSource, _ key: CFString) throws -> Bool {
    guard let raw = TISGetInputSourceProperty(source, key) else { throw POSIXError(.EIO) }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
  }

  func state() throws -> DictationPanelAccess.State {
    guard let source = try palette() else { return .absent }
    return try flag(source, kTISPropertyInputSourceIsEnabled) ? .enabled : .disabled
  }

  func register(_ url: URL) throws {
    guard TISRegisterInputSource(url as CFURL) == noErr else { throw POSIXError(.EIO) }
  }

  func requestEnable() throws {
    guard let source = try palette(), TISEnableInputSource(source) == noErr else { throw POSIXError(.EACCES) }
  }

  func stop(_ url: URL) async throws {
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: ReleaseVerifier.paletteID)
    guard running.allSatisfy({ $0.bundleURL?.standardizedFileURL.path == url.path }) else {
      throw POSIXError(.EEXIST)
    }
    if let source = try palette(), try flag(source, kTISPropertyInputSourceIsSelected),
       TISDeselectInputSource(source) != noErr { throw POSIXError(.EBUSY) }
    for app in running where !app.isTerminated { _ = app.terminate() }
    for _ in 0..<20 {
      if running.allSatisfy(\.isTerminated) { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw POSIXError(.EBUSY)
  }

  func disable() throws {
    if let source = try palette(), try flag(source, kTISPropertyInputSourceIsEnabled),
       TISDisableInputSource(source) != noErr { throw POSIXError(.EBUSY) }
  }
}
