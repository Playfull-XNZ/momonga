import CFNetwork
import CryptoKit
import Foundation

// MARK: - Curated Apple Silicon MLX Model Catalog

enum LocalMLXFamily: String, Codable, CaseIterable, Sendable {
  case qwen3ASR
  case mlxWhisper

  var importCheck: String {
    switch self {
    case .qwen3ASR: return "import qwen3_asr_mlx, mlx.core as mx; from tokenizers.pre_tokenizers import ByteLevel"
    case .mlxWhisper: return "import mlx_whisper, mlx.core as mx"
    }
  }

  /// About what the family's runtime downloads the first time: uv, Python and the packages pinned
  /// in Runtime/<family>.txt. Settings add it to the model size before asking to download.
  /// Qwen's figure is for macOS 26 and later, whose MLX Metal package is larger than macOS 15's.
  var runtimeDownloadBytes: Int64 {
    switch self {
    case .qwen3ASR: return 140_000_000
    case .mlxWhisper: return 230_000_000
    }
  }
}

struct QwenModelOption: Identifiable, Hashable, Sendable {
  let id: String
  let title: String
  let family: LocalMLXFamily
  let badge: String?
  let spec: String
  let estimatedSize: String

  static var catalog: [QwenModelOption] {
    [
      QwenModelOption(
        id: "mlx-community/Qwen3-ASR-1.7B-4bit",
        title: "Qwen3-ASR 1.7B (4-bit)",
        family: .qwen3ASR,
        badge: L("推荐", "Recommended"),
        spec: L("中英混输 · 精度与速度均衡", "Bilingual ZH/EN · Balanced accuracy & speed"),
        estimatedSize: L("约 1.6 GB", "~1.6 GB")
      ),
      QwenModelOption(
        id: "mlx-community/Qwen3-ASR-0.6B-4bit",
        title: "Qwen3-ASR 0.6B (4-bit)",
        family: .qwen3ASR,
        badge: nil,
        spec: L("轻量快速，内存占用低", "Fast & lightweight · Low memory"),
        estimatedSize: L("约 0.7 GB", "~0.7 GB")
      ),
      QwenModelOption(
        id: "mlx-community/Qwen3-ASR-1.7B-8bit",
        title: "Qwen3-ASR 1.7B (8-bit)",
        family: .qwen3ASR,
        badge: nil,
        spec: L("更高识别精度", "Higher recognition accuracy"),
        estimatedSize: L("约 2.5 GB", "~2.5 GB")
      ),
      QwenModelOption(
        id: "mlx-community/whisper-large-v3-turbo",
        title: "Whisper Large v3 Turbo",
        family: .mlxWhisper,
        badge: L("英文强", "Best for EN"),
        spec: L("英文与多语种主力", "Best for English & multilingual"),
        estimatedSize: L("约 1.6 GB", "~1.6 GB")
      ),
    ]
  }

  static func option(for id: String) -> QwenModelOption? {
    catalog.first { $0.id == id }
  }

  static func family(for id: String) -> LocalMLXFamily {
    if let opt = option(for: id) {
      return opt.family
    }
    return id.lowercased().contains("whisper") ? .mlxWhisper : .qwen3ASR
  }
}

// MARK: - Versioned runtime and model assets

enum LocalASRRuntime {
  static var unsupported: NSError {
    UpdateArchive.error(L("MLX 模型需要 Apple 芯片", "MLX models require Apple silicon."))
  }

  static let python = "3.12.16"
  static let uvVersion = "0.14.0"
  static let archiveSize: Int64 = 14_761_448
  static let archiveHash = "sha256:9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1"
  static let binarySize: Int64 = 28_655_088
  static let binaryHash = "sha256:3442c0f9e86bdf9bbbe8f8d4cabf52162716644c322886ef75235bc216882f6a"

  static func resource(_ name: String) throws -> URL {
    guard let url = Bundle.main.resourceURL?.appendingPathComponent("Runtime").appendingPathComponent(name),
          regularFile(url) else { throw invalid }
    return url
  }

  static var invalid: NSError {
    UpdateArchive.error(L("本机模型或运行环境校验失败，请重新安装", "On-device model or runtime verification failed. Reinstall the model."))
  }

  static var unreachable: NSError {
    UpdateArchive.error(L("无法从 Hugging Face 或 ModelScope 下载模型，请检查网络后重试",
                          "Couldn't download the model from Hugging Face or ModelScope. Check your connection and try again."))
  }

  static func fileSize(_ file: URL) -> Int64? {
    var info = stat()
    guard lstat(file.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG else { return nil }
    return info.st_size
  }

  static func regularFile(_ file: URL) -> Bool { fileSize(file) != nil }

  static func directory(_ path: URL) -> Bool {
    var info = stat()
    return lstat(path.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
  }

  static func privateDirectory(_ path: URL) throws {
    guard (mkdir(path.path, 0o700) == 0 || errno == EEXIST), directory(path),
          chmod(path.path, 0o700) == 0 else { throw invalid }
  }

  // Staging and destination must share a filesystem. A failed exchange
  // leaves the previous installation in place.
  static func publish(_ staging: URL, to destination: URL) throws {
    try Task.checkCancellation()
    let flags = FileManager.default.fileExists(atPath: destination.path) ? RENAME_SWAP : RENAME_EXCL
    guard renamex_np(staging.path, destination.path, UInt32(flags)) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
  }

  static func verifyUV(_ file: URL) throws {
    guard regularFile(file) else { throw invalid }
    try UpdateArchive.verify(file, size: binarySize, digest: binaryHash)
  }
}

struct LocalASRModel: Decodable, Sendable {
  struct File: Decodable, Sendable {
    let path: String
    let size: Int64
    let sha256: String
  }
  let revision: String
  let files: [File]
  var size: Int64 { files.reduce(0) { $0 + $1.size } }

  static let catalog: [String: Self] = {
    guard let url = try? LocalASRRuntime.resource("models.json"),
          let data = try? Data(contentsOf: url),
          let items = try? JSONDecoder().decode([String: Self].self, from: data) else { return [:] }
    return items.filter { QwenModelOption.option(for: $0.key) != nil && $0.value.valid }
  }()

  // A manifest is immutable. Validate its structure once, but recheck the files
  // and their digests before each new worker loads any weights.
  let valid: Bool

  private enum CodingKeys: CodingKey { case revision, files }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(revision: try values.decode(String.self, forKey: .revision),
              files: try values.decode([File].self, forKey: .files))
  }

  init(revision: String, files: [File]) {
    self.revision = revision
    self.files = files
    func hex(_ text: String, _ count: Int) -> Bool {
      text.utf8.count == count && text.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
    valid = hex(revision, 40) && (1...128).contains(files.count)
      && Set(files.map { $0.path.lowercased() }).count == files.count
      && files.contains { $0.path.hasSuffix(".safetensors") }
      && files.allSatisfy { file in
        file.path.range(of: "^[a-zA-Z0-9_-][a-zA-Z0-9_.-]{0,200}\\z", options: .regularExpression) != nil
          && (1...8_000_000_000).contains(file.size) && hex(file.sha256, 64)
      }
  }

  func checkContents(_ directory: URL) throws {
    guard valid, LocalASRRuntime.directory(directory) else { throw LocalASRRuntime.invalid }
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    let allowed = Set(files.map(\.path)).union([".installed.json", "README.md", "LICENSE", ".gitattributes", ".DS_Store"])
    guard names.allSatisfy({ allowed.contains($0) && LocalASRRuntime.regularFile(directory.appendingPathComponent($0)) }) else {
      throw UpdateArchive.error(L("模型目录中有其他文件。请先移出这些文件，以免丢失。",
                                  "Move unrelated files out of the model folder before continuing."))
    }
  }

  func checkFiles(_ directory: URL, hashing: Bool, isCancelled: (() -> Bool)? = nil) throws {
    try checkContents(directory)
    for file in files {
      // Inventory runs during cancellation cleanup too. Only verification is cancellable.
      if hashing { try Task.checkCancellation() }
      if isCancelled?() == true { throw CancellationError() }
      let url = directory.appendingPathComponent(file.path)
      guard LocalASRRuntime.fileSize(url) == file.size else { throw LocalASRRuntime.invalid }
      if hashing {
        try UpdateArchive.verify(url, size: file.size, digest: "sha256:" + file.sha256, isCancelled: isCancelled)
        if isCancelled?() == true { throw CancellationError() }
      }
    }
  }

  func verifyAndMark(_ directory: URL) async throws {
    try await verify(directory)
    try Task.checkCancellation()
    let marker = try JSONEncoder().encode(["revision": revision])
    try marker.write(to: directory.appendingPathComponent(".installed.json"), options: .atomic)
  }

  func verify(_ directory: URL) async throws {
    let job = Task.detached(priority: .userInitiated) { try self.checkFiles(directory, hashing: true) }
    try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
  }

  func hasRevision(_ directory: URL) -> Bool {
    let marker = directory.appendingPathComponent(".installed.json")
    guard let size = LocalASRRuntime.fileSize(marker), size <= 4096, let data = try? Data(contentsOf: marker),
          let metadata = try? JSONDecoder().decode([String: String].self, from: data) else { return false }
    return metadata["revision"] == revision
  }

  func state(in directory: URL, runtimeReady: Bool) -> LocalModelState {
    guard LocalASRRuntime.directory(directory) else { return .missing }
    guard (try? checkFiles(directory, hashing: false)) != nil else { return .incomplete }
    return runtimeReady && hasRevision(directory) ? .ready : .downloaded
  }
}

// MARK: - Self-Contained Local Model & Runtime Manager

enum LocalModelState: CaseIterable {
  case missing, incomplete, downloaded, ready
}

@MainActor
final class QwenLocalModelManager: ObservableObject {
  static let shared = QwenLocalModelManager()

  @Published private var models: [String: LocalModelState] = [:]
  private var diskScan: Task<Int64, Never>?
  @Published private(set) var totalDiskBytes: Int64 = 0
  @Published private(set) var workerLoaded: Bool = false
  @Published private(set) var activeInstallModelID: String? = nil
  @Published private(set) var installProgress: Double? = nil
  @Published private(set) var uninstallingModelIDs: Set<String> = []
  @Published var lastError: (modelID: String, message: String)? = nil

  let rootDir: URL
  let binDir: URL
  let pythonDir: URL
  let modelsDir: URL
  let uvCacheDir: URL

  var uvBinaryURL: URL { binDir.appendingPathComponent("uv") }
  private func venvDir(for family: LocalMLXFamily) -> URL {
    rootDir.appendingPathComponent("venv-" + family.rawValue)
  }

  func pythonURL(for family: LocalMLXFamily) -> URL {
    venvDir(for: family).appendingPathComponent("bin/python")
  }

  private func managedPython(_ url: URL) -> Bool {
    let install = pythonDir.appendingPathComponent("cpython-\(LocalASRRuntime.python)-macos-aarch64-none")
    let bin = install.appendingPathComponent("bin")
    let expected = bin.appendingPathComponent("python3.12")
    return [rootDir, pythonDir, install, bin, url.deletingLastPathComponent()].allSatisfy(LocalASRRuntime.directory)
      && LocalASRRuntime.regularFile(expected)
      && url.resolvingSymlinksInPath() == expected.resolvingSymlinksInPath()
      && FileManager.default.isExecutableFile(atPath: expected.path)
  }

  private func runtimeVersion(_ family: LocalMLXFamily) throws -> String {
    // The signed dependency list is small and immutable. A cancelled install
    // must still be able to recognize the current runtime when it refreshes.
    let data = try Data(contentsOf: LocalASRRuntime.resource(family.rawValue + ".txt"))
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return LocalASRRuntime.python + ":sha256:" + digest
  }

  private func hasRuntimeMarker(for family: LocalMLXFamily) -> Bool {
    let dir = venvDir(for: family)
    let marker = dir.appendingPathComponent(".verified")
    guard LocalASRRuntime.directory(dir), LocalASRRuntime.regularFile(marker),
          let expected = try? runtimeVersion(family), managedPython(pythonURL(for: family)) else { return false }
    return (try? Data(contentsOf: marker)) == Data(expected.utf8)
  }

  private var installTask: Task<Void, Never>?
  private var activeInstallRunID: UUID?
  private var activeDownloader: StreamingFileDownloader?

  #if MOMONGA_TESTS
  private var activeProcess: Process?
  convenience init(testRoot: URL) { self.init(base: testRoot) }
  func testSetUninstalling(_ ids: Set<String>) { uninstallingModelIDs = ids }
  func testSetModels(_ states: [String: LocalModelState]) { models = states }
  #endif

  private convenience init() { self.init(base: SettingsStore.shared.appSupportDir) }

  private init(base: URL) {
    rootDir = base.appendingPathComponent("LocalASR", isDirectory: true)
    binDir = rootDir.appendingPathComponent("bin", isDirectory: true)
    pythonDir = rootDir.appendingPathComponent("python", isDirectory: true)
    modelsDir = rootDir.appendingPathComponent("models", isDirectory: true)
    uvCacheDir = rootDir.appendingPathComponent("uv-cache", isDirectory: true)
    removeLeftovers()
    refresh()
  }

  /// Nothing installs yet at launch, so any staging folder belongs to a download or setup that
  /// quitting interrupted. Only folders named by a run ID are touched.
  private func removeLeftovers() {
    for (dir, suffix) in [(modelsDir, ".downloading"), (rootDir, ".installing")] where LocalASRRuntime.directory(dir) {
      for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        where name.hasSuffix(suffix) && UUID(uuidString: String(name.dropLast(suffix.count).suffix(36))) != nil {
        let item = dir.appendingPathComponent(name)
        if LocalASRRuntime.directory(item) { try? FileManager.default.removeItem(at: item) }
      }
    }
  }

  func modelDir(for repoID: String) -> URL {
    let slug = repoID.replacingOccurrences(of: "/", with: "--")
    return modelsDir.appendingPathComponent(slug, isDirectory: true)
  }

  private func stagingDir(for repoID: String, runID: UUID) -> URL {
    let slug = repoID.replacingOccurrences(of: "/", with: "--")
    return modelsDir.appendingPathComponent("\(slug).\(runID.uuidString).downloading", isDirectory: true)
  }

  func state(of id: String) -> LocalModelState {
    models[id] ?? .missing
  }

  func isInstalled(_ repoID: String) -> Bool {
    !isUninstalling(repoID) && state(of: repoID) == .ready
  }

  func requiresSelection(_ settings: AppSettings) -> Bool {
    settings.asrProvider == .qwenMLX && !isInstalled(settings.qwenModelID)
  }

  func isUninstalling(_ modelID: String) -> Bool {
    uninstallingModelIDs.contains(modelID)
  }

  func installedLocalPath(for repoID: String) -> String? {
    guard isInstalled(repoID), LocalASRRuntime.directory(rootDir), LocalASRRuntime.directory(modelsDir),
          LocalASRRuntime.directory(modelDir(for: repoID)),
          let family = QwenModelOption.option(for: repoID)?.family,
          hasRuntimeMarker(for: family) else { return nil }
    return modelDir(for: repoID).path
  }

  func installedSizeString(for repoID: String) -> String? {
    switch state(of: repoID) {
    case .downloaded, .ready: return LocalASRModel.catalog[repoID].map { Self.formatBytes($0.size) }
    case .missing, .incomplete: return nil
    }
  }

  func setWorkerLoaded(_ loaded: Bool) {
    workerLoaded = loaded
  }

  func refresh() {
    guard ASRProviderKind.supportsMLX else { return }
    diskScan?.cancel()
    diskScan = nil
    guard LocalASRRuntime.directory(rootDir) else {
      if !models.isEmpty { models = [:] }
      if totalDiskBytes != 0 { totalDiskBytes = 0 }
      return
    }
    var found: [String: LocalModelState] = [:]
    if LocalASRRuntime.directory(modelsDir) {
      let runtimes = Set(LocalMLXFamily.allCases.filter(hasRuntimeMarker))
      for option in QwenModelOption.catalog {
        let id = option.id, dir = modelDir(for: id)
        guard let model = LocalASRModel.catalog[id] else { continue }
        let state = model.state(in: dir, runtimeReady: runtimes.contains(option.family))
        if state != .missing { found[id] = state }
      }
    }
    if models != found { models = found }
    let scan = Task.detached(priority: .utility) { [rootDir] in Self.directorySize(at: rootDir) }
    diskScan = scan
    Task { [weak self] in
      let bytes = await scan.value
      guard let self, self.diskScan == scan, self.totalDiskBytes != bytes else { return }
      self.totalDiskBytes = bytes
    }
  }

  // MARK: - Explicit User-Triggered Install

  func install(modelID: String) {
    guard ASRProviderKind.supportsMLX else {
      lastError = (modelID, LocalASRRuntime.unsupported.localizedDescription)
      return
    }
    guard activeInstallModelID == nil, !uninstallingModelIDs.contains(modelID) else { return }
    guard LocalASRModel.catalog[modelID] != nil else {
      lastError = (modelID, LocalASRRuntime.invalid.localizedDescription)
      return
    }
    lastError = nil
    let runID = UUID()
    activeInstallRunID = runID
    activeInstallModelID = modelID
    installProgress = nil

    installTask = Task { [weak self] in
      guard let self, activeInstallRunID == runID else { return }
      do {
        try await performInstall(modelID: modelID, runID: runID)
        guard activeInstallRunID == runID else { return }
        if hasRuntimeMarker(for: QwenModelOption.family(for: modelID)) { removeLegacyRuntime() }
        finishInstall()
        guard isInstalled(modelID) else {
          lastError = (modelID, LocalASRRuntime.invalid.localizedDescription)
          return
        }
      } catch {
        guard activeInstallRunID == runID else {
          if activeInstallRunID == nil { refresh() }
          return
        }
        finishInstall()
        if !(error is CancellationError) { lastError = (modelID, error.localizedDescription) }
      }
    }
  }

  private func finishInstall() {
    activeInstallRunID = nil
    activeInstallModelID = nil
    installProgress = nil
    installTask = nil
    refresh()
  }

  func cancelInstall() {
    activeDownloader?.cancel()
    activeDownloader = nil
    installTask?.cancel()
    finishInstall()
  }

  // MARK: - Clean Uninstall

  func uninstall(modelID: String) {
    guard QwenModelOption.option(for: modelID) != nil,
          !uninstallingModelIDs.contains(modelID),
          LocalASRRuntime.directory(rootDir), LocalASRRuntime.directory(modelsDir) else { return }
    if activeInstallModelID == modelID {
      cancelInstall()
    }
    uninstallingModelIDs.insert(modelID)
    lastError = nil
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        self.uninstallingModelIDs.remove(modelID)
        self.refresh()
      }
      await QwenMLXWorkerManager.shared.unloadAndWait()
      guard self.uninstallingModelIDs.contains(modelID),
            self.activeInstallModelID != modelID else {
        return
      }
      do { try self.removeModel(modelID) }
      catch { self.lastError = (modelID, error.localizedDescription) }
    }
  }

  private func removeModel(_ id: String) throws {
    let fm = FileManager.default
    guard LocalASRRuntime.directory(rootDir), LocalASRRuntime.directory(modelsDir) else { throw LocalASRRuntime.invalid }
    let target = modelDir(for: id)
    if LocalASRRuntime.directory(target) {
      guard let model = LocalASRModel.catalog[id] else { throw LocalASRRuntime.invalid }
      try model.checkContents(target)
      try fm.removeItem(at: target)
    }
    let prefix = target.lastPathComponent + ".", suffix = ".downloading"
    for name in try fm.contentsOfDirectory(atPath: modelsDir.path)
      where name.hasPrefix(prefix) && name.hasSuffix(suffix)
        && UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))) != nil {
      let stage = modelsDir.appendingPathComponent(name)
      if LocalASRRuntime.directory(stage) { try fm.removeItem(at: stage) }
    }
    // Never recurse through the entire support directory. rmdir only removes
    // an empty directory, including when a separate install has just started.
    guard activeInstallModelID == nil, uninstallingModelIDs.count == 1,
          !QwenModelOption.catalog.contains(where: { LocalASRRuntime.directory(modelDir(for: $0.id)) }) else { return }
    _ = rmdir(modelsDir.path)
    removeLegacyRuntime()
    for dir in [binDir, pythonDir, uvCacheDir] + LocalMLXFamily.allCases.map(venvDir)
      where LocalASRRuntime.directory(dir) { try fm.removeItem(at: dir) }
    _ = rmdir(rootDir.path)
  }

  private func removeLegacyRuntime() {
    guard LocalASRRuntime.directory(rootDir) else { return }
    let markers = [".runtime-qwen3", ".runtime-whisper", ".runtime-ready"].map { rootDir.appendingPathComponent($0) }
      .filter(LocalASRRuntime.regularFile)
    guard !markers.isEmpty else { return }
    let old = rootDir.appendingPathComponent("venv")
    if LocalASRRuntime.directory(old) {
      do { try FileManager.default.removeItem(at: old) }
      catch { return }
    }
    for marker in markers { try? FileManager.default.removeItem(at: marker) }
  }

  // MARK: - Install Pipeline

  private func performInstall(modelID: String, runID: UUID) async throws {
    guard let model = LocalASRModel.catalog[modelID], let family = QwenModelOption.option(for: modelID)?.family
    else { throw LocalASRRuntime.invalid }
    try LocalASRRuntime.privateDirectory(rootDir)
    try LocalASRRuntime.privateDirectory(modelsDir)
    let final = modelDir(for: modelID)
    if FileManager.default.fileExists(atPath: final.path) { try model.checkContents(final) }
    if !hasRuntimeMarker(for: family) { try await installRuntime(for: family, runID: runID) }
    try Task.checkCancellation()
    guard activeInstallRunID == runID else { throw CancellationError() }

    installProgress = nil
    if LocalASRRuntime.directory(final) {
      do {
        // Existing pre-manifest installations can be reused after full verification.
        try await model.verifyAndMark(final)
        return
      } catch is CancellationError { throw CancellationError() }
      catch { try Task.checkCancellation() }
    }

    try await downloadModel(model, modelID: modelID, runID: runID, download: downloadFile)
  }

  private func downloadModel(
    _ model: LocalASRModel, modelID: String, runID: UUID,
    download: (URL, URL, Int64, @escaping @Sendable (Int64, Int64) -> Void) async throws -> Void
  ) async throws {
    let fm = FileManager.default
    let final = modelDir(for: modelID)
    let staging = stagingDir(for: modelID, runID: runID)
    if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
    try LocalASRRuntime.privateDirectory(staging)
    defer { try? fm.removeItem(at: staging) }
    let totalBytes = model.size
    var completed: Int64 = 0
    var fromMirror = false
    for file in model.files {
      try Task.checkCancellation()
      // ModelScope mirrors Hugging Face for mainland China. The pinned hashes decide what is
      // installed, so the mirror's main branch is safe to use.
      guard let primary = URL(string: "https://huggingface.co/\(modelID)/resolve/\(model.revision)/\(file.path)"),
            let mirror = URL(string: "https://www.modelscope.cn/models/\(modelID)/resolve/master/\(file.path)")
      else { throw LocalASRRuntime.invalid }
      let base = completed
      while true {
        do {
          try await download(fromMirror ? mirror : primary, staging.appendingPathComponent(file.path), file.size) {
            [weak self] written, _ in
            Task { @MainActor in
              guard let self, self.activeInstallRunID == runID else { return }
              let current = base + written
              self.installProgress = min(0.99, Double(current) / Double(totalBytes))
            }
          }
          break
        } catch is CancellationError {
          throw CancellationError()
        } catch where !fromMirror {
          fromMirror = true // The remaining files come from the mirror too.
        } catch {
          throw LocalASRRuntime.unreachable
        }
      }
      completed += file.size
    }
    try Task.checkCancellation()
    guard activeInstallRunID == runID else { throw CancellationError() }
    try await model.verifyAndMark(staging)
    try Task.checkCancellation()
    guard activeInstallRunID == runID else { throw CancellationError() }
    if FileManager.default.fileExists(atPath: final.path) { try model.checkContents(final) }
    try LocalASRRuntime.publish(staging, to: final)
    installProgress = 1
  }

  private func installRuntime(for family: LocalMLXFamily, runID: UUID) async throws {
    for dir in [binDir, pythonDir, uvCacheDir] { try LocalASRRuntime.privateDirectory(dir) }
    let fm = FileManager.default
    let staging = rootDir.appendingPathComponent(".venv-\(family.rawValue)-\(runID.uuidString).installing")
    if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
    defer {
      try? fm.removeItem(at: staging)
      if self.activeInstallRunID == runID || self.activeInstallRunID == nil {
        try? fm.removeItem(at: uvCacheDir)
      }
    }
    let lock = try LocalASRRuntime.resource(family.rawValue + ".txt")
    let uv = try await resolveOrDownloadUV(runID: runID)
    try Task.checkCancellation()
    var env = Self.baseProcessEnvironment()
    env["UV_PYTHON_INSTALL_DIR"] = pythonDir.path
    env["UV_CACHE_DIR"] = uvCacheDir.path
    env["UV_NO_CONFIG"] = "1"
    env["UV_NO_PROGRESS"] = "1"
    let python = staging.appendingPathComponent("bin/python")
    installProgress = nil
    try await runSubprocess(
      executable: uv,
      arguments: ["venv", "--no-config", "--managed-python", "--relocatable", "--python", LocalASRRuntime.python, staging.path],
      environment: env,
      errorPrefix: L("配置本机运行环境失败", "Failed to set up on-device runtime"),
      runID: runID
    )
    try Task.checkCancellation()
    guard managedPython(python) else { throw LocalASRRuntime.invalid }
    try await runSubprocess(
      executable: uv,
      arguments: ["pip", "install", "--no-config", "--python", python.path, "--require-hashes",
                  "--no-build", "--index-url", "https://pypi.org/simple", "-r", lock.path],
      environment: env, errorPrefix: L("安装推理组件失败", "Failed to install inference packages"),
      runID: runID
    )
    try Task.checkCancellation()
    try await runSubprocess(
      executable: python.path, arguments: ["-I", "-c", "\(family.importCheck); print(mx.default_device())"],
      environment: env, errorPrefix: L("运行环境验证失败", "Runtime verification failed"),
      runID: runID
    )
    try Task.checkCancellation()
    let version = try runtimeVersion(family)
    try Data(version.utf8).write(to: staging.appendingPathComponent(".verified"), options: .atomic)
    try LocalASRRuntime.publish(staging, to: venvDir(for: family))
  }

  private func resolveOrDownloadUV(runID: UUID) async throws -> String {
    let fm = FileManager.default
    if fm.isExecutableFile(atPath: uvBinaryURL.path), (try? LocalASRRuntime.verifyUV(uvBinaryURL)) != nil {
      return uvBinaryURL.path
    }
    installProgress = 0
    let base = "https://github.com/astral-sh/uv/releases/download/\(LocalASRRuntime.uvVersion)"
    let package = "uv-aarch64-apple-darwin"
    guard let url = URL(string: "\(base)/\(package).tar.gz") else { throw LocalASRRuntime.invalid }
    let stage = rootDir.appendingPathComponent(".uv-\(runID.uuidString).installing")
    if fm.fileExists(atPath: stage.path) { try fm.removeItem(at: stage) }
    try LocalASRRuntime.privateDirectory(stage)
    defer { try? fm.removeItem(at: stage) }
    let archive = stage.appendingPathComponent("uv.tar.gz")
    try await downloadFile(from: url, to: archive, size: LocalASRRuntime.archiveSize) { [weak self] written, _ in
      Task { @MainActor in
        guard let self, self.activeInstallRunID == runID else { return }
        self.installProgress = Double(written) / Double(LocalASRRuntime.archiveSize)
      }
    }
    try UpdateArchive.verify(archive, size: LocalASRRuntime.archiveSize, digest: LocalASRRuntime.archiveHash)
    try await runSubprocess(
      executable: "/usr/bin/tar", arguments: ["-xzf", archive.path, "-C", stage.path, package + "/uv"],
      environment: Self.baseProcessEnvironment(), errorPrefix: L("解压环境工具失败", "Failed to extract runtime tool"),
      runID: runID
    )
    let executable = stage.appendingPathComponent(package + "/uv")
    try LocalASRRuntime.verifyUV(executable)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    try LocalASRRuntime.publish(executable, to: uvBinaryURL)
    return uvBinaryURL.path
  }

  private func downloadFile(
    from url: URL,
    to destination: URL,
    size: Int64,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    // Only Hugging Face has a mirror to switch to, so only it gives up on a slow connection.
    let downloader = StreamingFileDownloader(expectedSize: size, giveUpWhenSlow: url.host == "huggingface.co")
    activeDownloader = downloader
    defer {
      if activeDownloader === downloader { activeDownloader = nil }
    }
    try await downloader.download(from: url, to: destination, onProgress: onProgress)
  }

  private final class SubprocessCancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func attach(_ proc: Process) -> Bool {
      lock.withLock {
        if cancelled { return false }
        process = proc
        return true
      }
    }

    func detach(_ proc: Process) {
      lock.withLock {
        if process === proc { process = nil }
      }
    }

    func cancel() {
      let proc = lock.withLock { () -> Process? in
        cancelled = true
        return process
      }
      if let proc, proc.isRunning {
        proc.terminate()
        let pid = proc.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
          if proc.isRunning { _ = kill(pid, SIGKILL) }
        }
      }
    }
  }

  private func runSubprocess(
    executable: String,
    arguments: [String],
    environment: [String: String],
    errorPrefix: String,
    runID: UUID
  ) async throws {
    let cancelState = SubprocessCancelState()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
          let proc = Process()
          proc.executableURL = URL(fileURLWithPath: executable)
          proc.arguments = arguments
          proc.environment = environment
          let errPipe = Pipe()
          // Discard stdout directly to /dev/null so verbose installers never deadlock a 64KB pipe.
          proc.standardOutput = FileHandle.nullDevice
          proc.standardError = errPipe

          guard cancelState.attach(proc) else {
            cont.resume(throwing: CancellationError())
            return
          }

          #if MOMONGA_TESTS
          DispatchQueue.main.async {
            guard self.activeInstallRunID == runID else { return }
            self.activeProcess = proc
          }
          #endif

          do {
            if cancelState.isCancelled {
              throw CancellationError()
            }
            try proc.run()
            if cancelState.isCancelled {
              cancelState.cancel()
            }
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            cancelState.detach(proc)
            if cancelState.isCancelled {
              cont.resume(throwing: CancellationError())
            } else if proc.terminationStatus == 0 && proc.terminationReason == .exit {
              cont.resume(returning: ())
            } else {
              let stderrText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "\n")
                .suffix(3)
                .joined(separator: " ") ?? ""
              let detail = stderrText.isEmpty ? L("退出码 \(proc.terminationStatus)", "Exit code \(proc.terminationStatus)") : stderrText
              cont.resume(throwing: NSError(
                domain: "QwenInstall",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: L("\(errorPrefix)：\(detail)", "\(errorPrefix): \(detail)")]
              ))
            }
          } catch {
            cancelState.detach(proc)
            cont.resume(throwing: cancelState.isCancelled ? CancellationError() : error)
          }
        }
      }
    } onCancel: {
      cancelState.cancel()
    }
  }

  // Forward macOS system HTTP/HTTPS/SOCKS proxy settings to child CLI tools (uv / python).
  static func baseProcessEnvironment() -> [String: String] {
    var env = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
               "TMPDIR": FileManager.default.temporaryDirectory.path, "LANG": "en_US.UTF-8",
               "HF_HUB_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1"]
    if let proxies = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
      if (proxies[kCFNetworkProxiesHTTPEnable as String] as? Int) == 1,
         let host = proxies[kCFNetworkProxiesHTTPProxy as String] as? String,
         let port = proxies[kCFNetworkProxiesHTTPPort as String] as? Int, !host.isEmpty {
        env["HTTP_PROXY"] = "http://\(host):\(port)"
        env["http_proxy"] = "http://\(host):\(port)"
      }
      if (proxies[kCFNetworkProxiesHTTPSEnable as String] as? Int) == 1,
         let host = proxies[kCFNetworkProxiesHTTPSProxy as String] as? String,
         let port = proxies[kCFNetworkProxiesHTTPSPort as String] as? Int, !host.isEmpty {
        env["HTTPS_PROXY"] = "http://\(host):\(port)"
        env["https_proxy"] = "http://\(host):\(port)"
      }
      if (proxies[kCFNetworkProxiesSOCKSEnable as String] as? Int) == 1,
         let host = proxies[kCFNetworkProxiesSOCKSProxy as String] as? String,
         let port = proxies[kCFNetworkProxiesSOCKSPort as String] as? Int, !host.isEmpty {
        let socks = "socks5://\(host):\(port)"
        env["ALL_PROXY"] = env["ALL_PROXY"] ?? socks
        env["all_proxy"] = env["all_proxy"] ?? socks
      }
    }
    return env
  }

  static func formatBytes(_ bytes: Int64) -> String {
    let f = ByteCountFormatter()
    f.allowedUnits = [.useMB, .useGB]
    f.countStyle = .file
    return f.string(fromByteCount: bytes)
  }

  nonisolated private static func directorySize(at url: URL) -> Int64 {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
      at: url,
      includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
      options: [.skipsPackageDescendants]
    ) else { return 0 }
    var total: Int64 = 0
    for case let fileURL as URL in enumerator {
      if Task.isCancelled { return 0 }
      guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
            vals.isRegularFile == true else { continue }
      total += Int64(vals.fileSize ?? 0)
    }
    return total
  }
}

// MARK: - Resumable Streaming Downloader

/// Streams one file to `<destination>.part` and moves it into place once it has the expected size.
/// A connection that drops after delivering bytes continues from what is on disk with a range
/// request, while it keeps making progress within `patience`, so sleep or a Wi-Fi change costs only
/// what was in flight. A request fails after `idleTimeout` seconds without data; there is no
/// overall time limit. With `giveUpWhenSlow`, a source that stays very slow fails early so the
/// caller can switch to its mirror. The partial file never outlives the call.
private final class StreamingFileDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  static let idleTimeout: TimeInterval = 30
  static let slowBytesPerSecond: Double = 100_000
  static var tooSlow: NSError { UpdateArchive.error(L("下载速度过慢", "Download too slow")) }

  private let expectedSize: Int64
  private let giveUpWhenSlow: Bool
  private let slowWindow: TimeInterval
  private let patience: TimeInterval

  init(expectedSize: Int64, giveUpWhenSlow: Bool, slowWindow: TimeInterval = 20, patience: TimeInterval = 120) {
    self.expectedSize = expectedSize
    self.giveUpWhenSlow = giveUpWhenSlow
    self.slowWindow = slowWindow
    self.patience = patience
  }

  private let lock = NSLock()
  private var cancelled = false
  private var task: URLSessionDataTask?
  private var continuation: CheckedContinuation<Void, Error>?
  private var failure: Error?
  private var handle: FileHandle?
  private var written: Int64 = 0
  private var attemptStart = Date()
  private var attemptBytes: Int64 = 0
  private var onProgress: (@Sendable (Int64, Int64) -> Void)?

  func download(
    from url: URL,
    to destination: URL,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    let fm = FileManager.default
    let partial = destination.appendingPathExtension("part")
    try? fm.removeItem(at: partial)
    defer { try? fm.removeItem(at: partial) }
    guard fm.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
      throw LocalASRRuntime.invalid
    }
    self.onProgress = onProgress
    var lastProgress = Date()
    while true {
      let before = lock.withLock { written }
      do {
        try await attempt(url, partial: partial)
        break
      } catch let error as URLError {
        let now = lock.withLock { written }
        if now > before { lastProgress = Date() }
        // A source that never delivered is unreachable: say so at once instead of waiting.
        guard now > 0, Date().timeIntervalSince(lastProgress) < patience else { throw error }
        try await Task.sleep(for: .seconds(2))
      }
    }
    guard lock.withLock({ written }) == expectedSize else { throw LocalASRRuntime.invalid }
    try fm.moveItem(at: partial, to: destination)
  }

  private func attempt(_ url: URL, partial: URL) async throws {
    let file = try FileHandle(forWritingTo: partial)
    defer { try? file.close() }
    let offset = Int64(try file.seekToEnd())
    var request = URLRequest(url: url)
    request.setValue("Momonga/1.2", forHTTPHeaderField: "User-Agent")
    if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = Self.idleTimeout
    let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        lock.lock()
        if cancelled {
          lock.unlock()
          cont.resume(throwing: CancellationError())
          return
        }
        continuation = cont
        failure = nil
        handle = file
        written = offset
        attemptStart = Date()
        attemptBytes = 0
        let task = session.dataTask(with: request)
        self.task = task
        lock.unlock()
        task.resume()
      }
    } onCancel: {
      self.cancel()
    }
  }

  func cancel() {
    let task = lock.withLock { () -> URLSessionDataTask? in
      cancelled = true
      return self.task
    }
    task?.cancel()
  }

  private func stop(_ task: URLSessionTask, _ error: Error) {
    lock.withLock { if failure == nil { failure = error } }
    task.cancel()
  }

  /// Downloads stay on HTTPS; the tests use a plain server on this Mac.
  private static func allowed(_ url: URL?) -> Bool {
    #if MOMONGA_TESTS
    if url?.scheme == "http" && url?.host == "127.0.0.1" { return true }
    #endif
    return url?.scheme == "https"
  }

  private static func rangeStart(_ response: HTTPURLResponse) -> Int64? {
    guard let range = response.value(forHTTPHeaderField: "Content-Range"), range.hasPrefix("bytes ") else { return nil }
    return Int64(range.dropFirst(6).prefix { $0 != "-" })
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse, Self.allowed(http.url) else {
      stop(dataTask, LocalASRRuntime.invalid)
      return completionHandler(.cancel)
    }
    let offset = lock.withLock { written }
    if http.statusCode == 200 {
      // The whole file is coming again: start it over.
      do { try lock.withLock { try handle?.truncate(atOffset: 0); written = 0 } }
      catch {
        stop(dataTask, error)
        return completionHandler(.cancel)
      }
    } else if http.statusCode != 206 || Self.rangeStart(http) != offset {
      stop(dataTask, UpdateArchive.downloadError(
        status: http.statusCode, received: 0, total: 0, limit: expectedSize, domain: "QwenInstall",
        oversized: LocalASRRuntime.invalid) ?? LocalASRRuntime.invalid)
      return completionHandler(.cancel)
    }
    guard lock.withLock({ written }) + max(http.expectedContentLength, 0) <= expectedSize else {
      stop(dataTask, LocalASRRuntime.invalid)
      return completionHandler(.cancel)
    }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let file = lock.withLock { handle }
    do { try file?.write(contentsOf: data) }
    catch { return stop(dataTask, error) }
    let (total, slow) = lock.withLock { () -> (Int64, Bool) in
      written += Int64(data.count)
      attemptBytes += Int64(data.count)
      let elapsed = Date().timeIntervalSince(attemptStart)
      return (written, giveUpWhenSlow && elapsed >= slowWindow && Double(attemptBytes) / elapsed < Self.slowBytesPerSecond)
    }
    if total > expectedSize { return stop(dataTask, LocalASRRuntime.invalid) }
    if slow { return stop(dataTask, Self.tooSlow) }
    onProgress?(total, expectedSize)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let (cont, failure, cancelled) = lock.withLock { () -> (CheckedContinuation<Void, Error>?, Error?, Bool) in
      defer {
        continuation = nil
        self.task = nil
        handle = nil
      }
      return (continuation, self.failure, self.cancelled)
    }
    if cancelled { cont?.resume(throwing: CancellationError()) }
    else if let failure { cont?.resume(throwing: failure) }
    else if let error { cont?.resume(throwing: error) }
    else { cont?.resume() }
  }
}

// MARK: - Private audio scratch space

enum LocalASRAudio {
  static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("app.momonga.asr")
  static let prefix = "momonga_mlx_"

  static func cleanAbandonedFiles(in directory: URL = LocalASRAudio.directory) {
    for dir in [directory, directory.deletingLastPathComponent()] where LocalASRRuntime.directory(dir) {
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
      for name in names where name.hasPrefix(prefix) && name.hasSuffix(".wav") {
        guard UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(4))) != nil else { continue }
        let url = dir.appendingPathComponent(name)
        if LocalASRRuntime.regularFile(url) { _ = unlink(url.path) }
      }
    }
  }

  static func write(_ wav: Data, in directory: URL = LocalASRAudio.directory) throws -> URL {
    try LocalASRRuntime.privateDirectory(directory)
    let file = directory.appendingPathComponent(prefix + UUID().uuidString + ".wav")
    let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      try output.write(contentsOf: wav)
      try output.close()
      return file
    } catch {
      _ = unlink(file.path)
      throw error
    }
  }
}

// MARK: - Offline MLX inference worker

/// A cancellation token for one recording. Checking it inside poll also
/// interrupts a worker that never emits its ready message or final newline.
final class LocalASRRequest: @unchecked Sendable {
  private let lock = NSLock()
  private var cancelled = false

  func cancel() { lock.withLock { cancelled = true } }
  func check() throws {
    if lock.withLock({ cancelled }) { throw CancellationError() }
  }

  func wait(_ fd: Int32, for event: Int32, until deadline: TimeInterval) throws {
    var descriptor = pollfd(fd: fd, events: Int16(event), revents: 0)
    while true {
      try check()
      let remaining = deadline - ProcessInfo.processInfo.systemUptime
      if remaining <= 0 {
        throw UpdateArchive.error(L("本机模型响应超时，请重试", "The on-device model timed out. Please try again."))
      }
      let status = poll(&descriptor, 1, max(1, Int32(min(50, remaining * 1000))))
      if status == 0 || (status < 0 && errno == EINTR) { continue }
      guard status > 0, descriptor.revents & Int16(event) != 0 else { throw LocalASRWorker.exited }
      return
    }
  }
}

/// Owned by the worker queue. Both ends of the protocol are bounded so
/// a stalled child cannot block future recordings or unload requests.
final class LocalASRWorker {
  private let process = Process()
  private let stopLock = NSLock()
  private var sigtermSent = false
  private let input = Pipe()
  private let output = Pipe()
  private var pendingOutput = Data()
  private var readFD: Int32 { output.fileHandleForReading.fileDescriptor }
  private var writeFD: Int32 { input.fileHandleForWriting.fileDescriptor }
  var running: Bool { process.isRunning }
  var processHandle: Process { process }

  static var exited: NSError {
    UpdateArchive.error(L("本机模型进程意外退出，请重试", "The on-device model stopped unexpectedly. Please try again."))
  }

  init(python: String, script: URL, path: String, family: LocalMLXFamily,
       request: LocalASRRequest, timeout: TimeInterval = 45,
       onStart: ((Process) -> Void)? = nil, onExit: ((Process) -> Void)? = nil) throws {
    try request.check()
    process.executableURL = URL(fileURLWithPath: python)
    process.arguments = ["-I", "-u", script.path, path, family.rawValue]
    process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                           "TMPDIR": FileManager.default.temporaryDirectory.path, "LANG": "en_US.UTF-8",
                           "HF_HUB_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1", "TOKENIZERS_PARALLELISM": "false"]
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    // The developer edition keeps what the worker says on stderr.
    if DeveloperArchive.shared.isOn {
      let errors = Pipe()
      errors.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        guard !data.isEmpty else { handle.readabilityHandler = nil; return }
        let text = String(decoding: data.prefix(16 * 1024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        devLog("worker", "stderr: \(text)")
        DeveloperArchive.shared.current?.append("recognition", "worker_stderr", text)
      }
      process.standardError = errors
    }
    if let onExit {
      process.terminationHandler = { proc in onExit(proc) }
    }
    guard fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0, fcntl(writeFD, F_SETFL, O_NONBLOCK) == 0,
          fcntl(readFD, F_SETFL, O_NONBLOCK) == 0 else { throw Self.exited }
    try process.run()
    onStart?(process)
    do {
      let response = try read(request, deadline: ProcessInfo.processInfo.systemUptime + timeout)
      guard response["ready"] as? Bool == true else { throw LocalASRRuntime.invalid }
    } catch {
      stopSynchronously(timeout: 0.5)
      throw error
    }
  }

  private func read(_ request: LocalASRRequest, deadline: TimeInterval) throws -> [String: Any] {
    var buffer = [UInt8](repeating: 0, count: 8192)
    while true {
      if let nlIdx = pendingOutput.firstIndex(of: 10) {
        let line = Data(pendingOutput[..<nlIdx])
        pendingOutput.removeSubrange(...nlIdx)
        guard let response = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { throw LocalASRRuntime.invalid }
        if let message = response["error"] as? String { throw UpdateArchive.error(String(message.prefix(512))) }
        return response
      }
      guard pendingOutput.count < 1024 * 1024 else { throw LocalASRRuntime.invalid }
      try request.wait(readFD, for: POLLIN, until: deadline)
      let count = Darwin.read(readFD, &buffer, buffer.count)
      if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
      guard count > 0 else { throw Self.exited }
      pendingOutput.append(buffer, count: count)
    }
  }

  /// The longest to wait for the text of some audio: two minutes plus its own length (16 kHz, 16-bit
  /// mono). An M4 needs about a tenth of that length; giving up on a slower or busier Mac would
  /// lose what was said.
  static func patience(audioBytes: Int) -> TimeInterval { 120 + Double(audioBytes) / 32_000 }

  func transcribe(_ file: URL, context: String, request: LocalASRRequest,
                  timeout: TimeInterval? = nil) throws -> String {
    let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    let deadline = ProcessInfo.processInfo.systemUptime + (timeout ?? Self.patience(audioBytes: bytes))
    var message = try JSONSerialization.data(withJSONObject: ["audio": file.path, "context": context])
    message.append(10)
    try message.withUnsafeBytes { raw in
      var offset = 0
      while offset < raw.count {
        try request.wait(writeFD, for: POLLOUT, until: deadline)
        let written = Darwin.write(writeFD, raw.baseAddress!.advanced(by: offset), raw.count - offset)
        if written < 0 && (errno == EINTR || errno == EAGAIN) { continue }
        guard written > 0 else { throw Self.exited }
        offset += written
      }
    }
    let result = try read(request, deadline: deadline)
    try request.check()
    guard let text = result["text"] as? String else { throw LocalASRRuntime.invalid }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func stop() {
    let shouldSendTerm = stopLock.withLock { () -> Bool in
      guard !sigtermSent, process.isRunning else { return false }
      sigtermSent = true
      return true
    }
    guard shouldSendTerm else { return }
    process.terminate()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [process] in
      if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
    }
  }

  /// Synchronously terminates the worker (SIGTERM -> bounded wait -> SIGKILL -> wait until reaped)
  /// so a replacement worker or app exit never races with or orphans a 2.5 GB Python/MLX process.
  func stopSynchronously(timeout: TimeInterval = 0.5) {
    guard process.isRunning else { return }
    let shouldSendTerm = stopLock.withLock { () -> Bool in
      guard !sigtermSent else { return false }
      sigtermSent = true
      return true
    }
    if shouldSendTerm {
      process.terminate()
    }
    let deadline = ProcessInfo.processInfo.systemUptime + max(0.05, timeout)
    while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
      usleep(10_000)
    }
    if process.isRunning {
      _ = kill(process.processIdentifier, SIGKILL)
      let killDeadline = ProcessInfo.processInfo.systemUptime + 0.5
      while process.isRunning && ProcessInfo.processInfo.systemUptime < killDeadline {
        usleep(10_000)
      }
    }
  }
  deinit { stop() }
}

/// What local Qwen is told about the personal dictionary, and a check on what it says back.
///
/// Qwen3-ASR reads the words as a line of text before the audio. With 13 rare names and products
/// in real-model tests, a short Chinese sentence fixed the most: lines past about 150 characters
/// fixed fewer, and every word added a little time. Without speech (a tap, a breath, room noise)
/// Qwen may read the line back instead of returning nothing, whatever its length.
enum QwenVocabulary {
  /// The whole line, lead and final 。 included.
  static let maxCharacters = 150
  static let lead = "以下是可能出现的词："
  /// The model that is told every word, learned ones included. On 1.7B (4-bit and 8-bit) any line
  /// cost punctuation in tests; only words the person entered or put right are worth that.
  static let everyWordModel = "mlx-community/Qwen3-ASR-0.6B-4bit"

  /// The words for `modelID`'s line: the hand-made ones, then the corrected ones (most recent
  /// first), then, on 0.6B only, the ones learned from typing (most used first). On 1.7B the line
  /// goes out only when there is a hand-made word besides the two defaults or a corrected word.
  static func terms(for modelID: String, handMade: [String], corrected: [String], learned: [String]) -> [String] {
    let every = modelID == everyWordModel
    let defaults = Set(AppSettings.defaultPersonalTerms.map { $0.lowercased() })
    guard every || !corrected.isEmpty || handMade.contains(where: { !defaults.contains($0.lowercased()) })
    else { return [] }
    return terms(handMade, then: corrected + (every ? learned : []))
  }

  /// The words that fit. Hand-made words go first, newest first: they are appended as they are
  /// added, so the end of the list is what was taught most recently. The room left goes to `others`
  /// in their order. A word too long for the room left is skipped, and later, shorter words can
  /// still fit. Each word goes once; the line lists the hand-made words in dictionary order, then
  /// the others.
  static func terms(_ handMade: [String], then others: [String] = []) -> [String] {
    var room = maxCharacters - lead.count - 1
    var seen = Set<String>()
    func fits(_ term: String) -> Bool {
      let cost = term.count + (seen.isEmpty ? 0 : 1)
      guard cost <= room, seen.insert(term.lowercased()).inserted else { return false }
      room -= cost
      return true
    }
    var own: [String] = []
    for term in handMade.reversed() where fits(term) { own.append(term) }
    var rest: [String] = []
    for term in others where fits(term) { rest.append(term) }
    return own.reversed() + rest
  }

  static func prompt(_ terms: [String]) -> String {
    terms.isEmpty ? "" : lead + terms.joined(separator: "、") + "。"
  }

  /// Whether `text` may be the line read back rather than speech: it has the lead, a dictionary
  /// word, or nothing but the line's own character pairs, or it is a few Latin words (Qwen's
  /// "N." for 嗯) while the words are Chinese. Eight Chinese characters that the line doesn't
  /// pair up are speech, so dictation that uses a word in a sentence is taken as it is.
  static func mayEcho(_ text: String, terms: [String]) -> Bool {
    let said = letters(text)
    guard !said.isEmpty, !terms.isEmpty else { return false }
    let flat = String(said)
    if flat.contains(String(letters(lead))) { return true }
    let line = letters(prompt(terms))
    var pairs = Set<String>()
    for i in line.indices.dropLast() { pairs.insert(String(line[i...i + 1])) }
    func paired(_ i: Int) -> Bool {
      (i > 0 && pairs.contains(String(said[i - 1...i])))
        || (i + 1 < said.count && pairs.contains(String(said[i...i + 1])))
    }
    if said.indices.filter({ isHan(said[$0]) && !paired($0) }).count >= 8 { return false }
    // Short Latin words like "AI" also occur inside other words; the pair check covers them.
    if terms.contains(where: { term in
      let word = letters(term)
      return (word.contains(where: isHan) || word.count >= 4) && flat.contains(String(word))
    }) { return true }
    if said.count >= 2 && said.indices.allSatisfy(paired) { return true }
    let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).count
    return terms.contains { $0.contains(where: isHan) } && !said.contains(where: isHan) && words <= 3
  }

  /// Whether two readings of one recording sound alike: compared as unaccented pinyin and Latin
  /// letters, at most 40% apart. 邝翊珩 and 况一恒 are alike; a word list and "" are not.
  static func soundAlike(_ a: String, _ b: String) -> Bool {
    let x = sound(a), y = sound(b)
    guard !x.isEmpty || !y.isEmpty else { return true }
    guard !x.isEmpty, !y.isEmpty else { return false }
    var row = Array(0...y.count)
    for i in 1...x.count {
      var diagonal = row[0]
      row[0] = i
      for j in 1...y.count {
        let above = row[j]
        row[j] = min(row[j] + 1, row[j - 1] + 1, diagonal + (x[i - 1] == y[j - 1] ? 0 : 1))
        diagonal = above
      }
    }
    return Double(row[y.count]) <= 0.4 * Double(max(x.count, y.count))
  }

  private static func isHan(_ c: Character) -> Bool { c.unicodeScalars.contains { $0.properties.isIdeographic } }

  private static func letters(_ text: String) -> [Character] {
    text.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 }
  }

  private static func sound(_ text: String) -> [Character] {
    let latin = text.applyingTransform(.toLatin, reverse: false) ?? text
    let plain = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
    return plain.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.map { $0 }
  }
}

final class QwenMLXWorkerManager: @unchecked Sendable {
  static let shared = QwenMLXWorkerManager()

  private let queue = DispatchQueue(label: "app.momonga.studio.qwenmlx")
  private let lock = NSLock()
  private var pending: [ObjectIdentifier: LocalASRRequest] = [:]
  private var liveProcesses: [ObjectIdentifier: Process] = [:]
  private var isTerminating = false
  private var worker: LocalASRWorker?
  private var loadedModelPath = ""
  private var idleTimer: DispatchWorkItem?
  private init() {}

  func unloadNow() {
    lock.withLock {
      for request in pending.values { request.cancel() }
      queue.async { [weak self] in self?.terminateLocked() }
    }
  }

  /// Synchronously terminates any live MLX worker process during `applicationWillTerminate`
  /// so quitting Momonga never orphans a 2.5 GB Python/MLX process.
  func unloadSynchronously(timeout: TimeInterval = 1.5) {
    let procs: [Process] = lock.withLock {
      isTerminating = true
      for request in pending.values { request.cancel() }
      let active = Array(liveProcesses.values)
      liveProcesses.removeAll()
      return active
    }
    let running = procs.filter(\.isRunning)
    guard !running.isEmpty else { return }
    for proc in running {
      proc.terminate()
    }
    let deadline = ProcessInfo.processInfo.systemUptime + max(0.05, timeout)
    while running.contains(where: \.isRunning) && ProcessInfo.processInfo.systemUptime < deadline {
      usleep(10_000)
    }
    let survivors = running.filter(\.isRunning)
    if !survivors.isEmpty {
      for proc in survivors {
        _ = kill(proc.processIdentifier, SIGKILL)
      }
      let killDeadline = ProcessInfo.processInfo.systemUptime + 0.5
      while survivors.contains(where: \.isRunning) && ProcessInfo.processInfo.systemUptime < killDeadline {
        usleep(10_000)
      }
    }
  }

  func unloadAndWait() async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      lock.withLock {
        for request in pending.values { request.cancel() }
        queue.async { [weak self] in
          self?.terminateLocked()
          cont.resume()
        }
      }
    }
  }

  func transcribe(wavURL: URL, settings: AppSettings, request: LocalASRRequest) async throws -> String {
    guard ASRProviderKind.supportsMLX else { throw LocalASRRuntime.unsupported }
    let id = settings.qwenModelID
    guard let family = QwenModelOption.option(for: id)?.family,
          let model = LocalASRModel.catalog[id] else { throw LocalASRRuntime.invalid }

    let requestID = ObjectIdentifier(request)
    let terminated = lock.withLock { () -> Bool in
      if isTerminating { return true }
      pending[requestID] = request
      return false
    }
    if terminated { throw CancellationError() }

    let python: String
    let path: String
    do {
      (python, path) = try await MainActor.run {
        let manager = QwenLocalModelManager.shared
        guard let path = manager.installedLocalPath(for: id) else { throw LocalASRRuntime.invalid }
        return (manager.pythonURL(for: family).path, path)
      }
      try request.check()
    } catch {
      lock.withLock { pending[requestID] = nil }
      throw error
    }

    let qwenTerms = family == .qwen3ASR
      ? QwenVocabulary.terms(for: id, handMade: settings.dictationTerms(),
                             corrected: CorrectedWords.hints, learned: LearnedTerms.hints)
      : []
    if family == .qwen3ASR { devLog("worker", "personal words \(qwenTerms.count)") }
    let context = family == .qwen3ASR
      ? QwenVocabulary.prompt(qwenTerms)
      : settings.hintTerms(limit: 100).map { String($0.prefix(128)) }.joined(separator: ", ")

    return try await transcribeInstalled(wavURL: wavURL, model: model, path: path, python: python, family: family,
                                         context: context, terms: qwenTerms, request: request)
  }

  /// One recording through `worker`. `terms` are the Qwen words that `context` names. When Qwen's
  /// text may be the words read back, the recording is read once more without them, and the second
  /// reading wins unless both sound alike (then the first keeps the dictionary's spelling).
  static func read(_ wavURL: URL, with worker: LocalASRWorker, context: String, terms: [String],
                   request: LocalASRRequest) throws -> String {
    guard !terms.isEmpty else { return try worker.transcribe(wavURL, context: context, request: request) }
    let text = try worker.transcribe(wavURL, context: context, request: request)
    guard QwenVocabulary.mayEcho(text, terms: terms) else { return text }
    let plain = try worker.transcribe(wavURL, context: "", request: request)
    return QwenVocabulary.soundAlike(text, plain) ? text : plain
  }

  /// `terms` are the Qwen words `context` names; see `read`.
  private func transcribeInstalled(
    wavURL: URL, model: LocalASRModel, path: String, python: String, family: LocalMLXFamily,
    context: String, terms: [String] = [], request: LocalASRRequest,
    script: @escaping @Sendable () throws -> URL = { try LocalASRRuntime.resource("worker.py") }
  ) async throws -> String {
    let requestID = ObjectIdentifier(request)
    return try await withCheckedThrowingContinuation { cont in
      queue.async { [self] in
        defer { self.lock.withLock { self.pending[requestID] = nil } }
        do {
          if self.lock.withLock({ self.isTerminating }) { throw CancellationError() }
          try request.check()
          self.idleTimer?.cancel()
          if self.worker?.running != true || self.loadedModelPath != path {
            // Wait synchronously for any prior worker to exit before starting a replacement
            // so two 1.6-2.5 GB models never load concurrently onto Metal GPU.
            self.terminateLocked()
            try model.checkFiles(URL(fileURLWithPath: path), hashing: true) {
              (try? request.check()) == nil || self.lock.withLock { self.isTerminating }
            }
            try request.check()
            if self.lock.withLock({ self.isTerminating }) { throw CancellationError() }
            let loadedPath = path
            let loadStarted = Date()
            devLog("worker", "starting \(URL(fileURLWithPath: path).lastPathComponent) (\(family.rawValue))")
            self.worker = try LocalASRWorker(
              python: python, script: script(), path: path,
              family: family, request: request,
              onStart: { [weak self] proc in
                guard let self else { return }
                let shouldKill = self.lock.withLock { () -> Bool in
                  if self.isTerminating { return true }
                  if proc.isRunning {
                    self.liveProcesses[ObjectIdentifier(proc)] = proc
                  }
                  return false
                }
                if shouldKill && proc.isRunning {
                  _ = kill(proc.processIdentifier, SIGKILL)
                }
              },
              onExit: { [weak self] proc in
                devLog("worker", "stopped: status \(proc.terminationStatus) \(proc.terminationReason == .uncaughtSignal ? "signal" : "exit")")
                guard let self else { return }
                self.lock.withLock { self.liveProcesses[ObjectIdentifier(proc)] = nil }
                self.queue.async { [weak self] in
                  guard let self, self.loadedModelPath == loadedPath, self.worker?.running != true else { return }
                  self.terminateLocked()
                }
              }
            )
            self.loadedModelPath = path
            devLog("worker", "loaded in \(Int(Date().timeIntervalSince(loadStarted) * 1000))ms")
            DeveloperArchive.shared.current?.merge("recognition", ["load_ms": Int(Date().timeIntervalSince(loadStarted) * 1000)])
            DispatchQueue.main.async { QwenLocalModelManager.shared.setWorkerLoaded(true) }
          }
          guard let worker = self.worker else { throw LocalASRWorker.exited }
          let requestStarted = Date()
          let text = try Self.read(wavURL, with: worker, context: context,
                                   terms: family == .qwen3ASR ? terms : [], request: request)
          devLog("worker", "request \(Int(Date().timeIntervalSince(requestStarted) * 1000))ms memory=\(Self.footprintMB(worker.processHandle.processIdentifier))MB")
          self.armIdleTimer()
          cont.resume(returning: text)
        } catch {
          self.terminateLocked()
          cont.resume(throwing: error)
        }
      }
    }
  }

  /// The worker's memory, for the developer edition's log.
  static func footprintMB(_ pid: pid_t) -> Int {
    var usage = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &usage) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return ok == 0 ? Int(usage.ri_phys_footprint >> 20) : -1
  }

  /// How long a loaded model stays in memory without dictation. Its files stay on disk.
  static let idleRelease: TimeInterval = 5 * 60

  /// Releases the model after `idleRelease` without dictation, replacing any earlier timer.
  private func armIdleTimer() {
    idleTimer?.cancel()
    let idle = DispatchWorkItem { [weak self] in self?.terminateLocked() }
    idleTimer = idle
    queue.asyncAfter(deadline: .now() + Self.idleRelease, execute: idle)
  }

  private func terminateLocked() {
    idleTimer?.cancel()
    idleTimer = nil
    let oldWorker = worker
    worker = nil
    loadedModelPath = ""
    oldWorker?.stopSynchronously(timeout: 0.5)
    if let proc = oldWorker?.processHandle {
      lock.withLock { liveProcesses[ObjectIdentifier(proc)] = nil }
    }
    DispatchQueue.main.async { QwenLocalModelManager.shared.setWorkerLoaded(false) }
  }
}

// MARK: - ASR Session Adapter

/// Cuts a long recording at pauses into pieces of about half a minute (16 kHz, 16-bit mono). Given
/// minutes of speech at once, every on-device model left sentences out, and Qwen3-ASR sometimes
/// repeated itself without end. In 36 minutes of speech, pieces of 45, 60 and 120 seconds got hardly
/// more words right than 30, and 1.7B left out more punctuation.
enum SpeechPieces {
  /// Bytes in a second of audio.
  static let second = 32_000
  /// A piece ends within `search` seconds of `length`, at the quietest moment there. What is left
  /// is cut again only when it is longer than `longest`, so no piece is just a few words.
  static let length = 30, search = 6, longest = 45

  static func cut(_ pcm: Data) -> [Data] {
    var pieces: [Data] = []
    var rest = pcm
    while rest.count > longest * second {
      let end = quietest(rest, from: (length - search) * second, to: (length + search) * second)
      pieces.append(Data(rest.prefix(end)))
      rest = Data(rest.dropFirst(end))
    }
    return pieces + [rest]
  }

  /// The middle of the quietest 0.3 s between two offsets, on a sample boundary.
  private static func quietest(_ pcm: Data, from start: Int, to end: Int) -> Int {
    let frame = 960 // 30 ms
    let energy = pcm.withUnsafeBytes { raw in
      stride(from: start, to: end, by: frame).map { offset in
        stride(from: offset, to: offset + frame, by: 2).reduce(0.0) { sum, at in
          let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: at, as: Int16.self)))
          return sum + sample * sample
        }
      }
    }
    let quiet = (0...(energy.count - 10)).min { energy[$0..<$0 + 10].reduce(0, +) < energy[$1..<$1 + 10].reduce(0, +) }!
    return start + (quiet + 5) * frame
  }

  /// Whether to keep the text heard in a piece. In a quiet room (silence, hiss, a fan, breathing)
  /// Qwen3-ASR now and then writes a word such as "I." or "The.". In the test no tenth of a second
  /// of those pieces reached `AudioLevel.voice`, while the softest speech, a short 「嗯」, rose above
  /// it for three tenths of a second. So up to three words from such a piece are dropped.
  static func keeps(_ text: String, heardIn pcm: Data) -> Bool {
    words(in: text) > 3 || heardVoice(pcm)
  }

  /// Whether some tenth of a second of `pcm` is louder than `AudioLevel.voice`.
  static func heardVoice(_ pcm: Data) -> Bool {
    let tenth = second / 10
    return stride(from: pcm.startIndex, to: pcm.endIndex - tenth + 1, by: tenth).contains { offset in
      AudioLevel.of(int16PCM: pcm[offset..<offset + tenth]) > AudioLevel.voice
    }
  }

  /// Latin words and numbers count one each, and so does every Chinese character.
  static func words(in text: String) -> Int {
    var count = 0
    var inWord = false
    for c in text {
      if c.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
        count += 1
        inWord = false
      } else if c.isLetter || c.isNumber {
        if !inWord { count += 1 }
        inWord = true
      } else {
        inWord = false
      }
    }
    return count
  }

  /// Recognizes the pieces in order and joins their text. After each piece but the last, `report`
  /// gets the text so far.
  static func recognize(_ pcm: Data, report: (String) -> Void,
                        piece: (Data) async throws -> String) async throws -> String {
    let pieces = cut(pcm)
    var text = ""
    for (index, audio) in pieces.enumerated() {
      text = ASRTranscript.joinSegment(text, try await piece(audio))
      if index + 1 < pieces.count { report(text) }
    }
    return text
  }
}

final class QwenLocalASRSession: ASRSession, @unchecked Sendable {
  var onPartialText: ((String) -> Void)?
  private let settings: AppSettings
  private let lock = NSLock()
  private let request = LocalASRRequest()
  private var collectedPCM = Data()
  private var cancelled = false

  init(settings: AppSettings) {
    self.settings = settings
  }

  func start() async throws {
    guard ASRProviderKind.supportsMLX else { throw LocalASRRuntime.unsupported }
    // Fail fast before recording if user has not explicitly installed the local model.
    let modelID = settings.qwenModelID
    let displayTitle = QwenModelOption.option(for: modelID)?.title ?? L("本机模型", "On-Device Model")
    let installed = await MainActor.run {
      let mgr = QwenLocalModelManager.shared
      return mgr.isInstalled(modelID)
    }
    guard installed else {
      throw NSError(
        domain: "QwenMLX",
        code: -10,
        userInfo: [NSLocalizedDescriptionKey: L("请先在“设置 › 听写 › 识别”中安装 \(displayTitle)。", "Install \(displayTitle) in Settings › Dictation › Recognition first.")]
      )
    }
    try request.check()
    lock.withLock {
      collectedPCM.removeAll(keepingCapacity: true)
    }
  }

  func sendAudioChunk(_ pcm16kMono: Data) {
    guard !pcm16kMono.isEmpty else { return }
    lock.withLock {
      if !cancelled {
        collectedPCM.append(pcm16kMono)
      }
    }
  }

  func finish(finalChunk: Data) async throws -> ASRResult {
    let (isCancelled, pcm) = lock.withLock { () -> (Bool, Data) in
      if cancelled {
        collectedPCM.removeAll(keepingCapacity: false)
        return (true, Data())
      }
      if !finalChunk.isEmpty {
        collectedPCM.append(finalChunk)
      }
      let snap = collectedPCM
      collectedPCM.removeAll(keepingCapacity: false)
      return (false, snap)
    }
    if isCancelled || Task.isCancelled {
      throw CancellationError()
    }
    guard !pcm.isEmpty else { return ASRResult(text: "") }

    // The text so far is reported as a draft, so a failure later on doesn't lose it.
    let record = DeveloperArchive.shared.current
    var offset = 0
    return ASRResult(text: try await SpeechPieces.recognize(pcm, report: { onPartialText?($0) }) { audio in
      let started = Date()
      let text = try await transcribe(audio)
      record?.append("recognition", "pieces", ["start_ms": offset / 32, "end_ms": (offset + audio.count) / 32, "text": text,
                                               "ms": Int(Date().timeIntervalSince(started) * 1000)])
      offset += audio.count
      return text
    })
  }

  private func transcribe(_ pcm: Data) async throws -> String {
    try request.check()
    let tmpURL = try LocalASRAudio.write(WAVEncoder.encode(pcm16Mono: pcm))
    defer { _ = unlink(tmpURL.path) }
    let text = try await withTaskCancellationHandler {
      try await QwenMLXWorkerManager.shared.transcribe(wavURL: tmpURL, settings: settings, request: request)
    } onCancel: { [weak self] in
      self?.cancel()
    }
    if lock.withLock({ cancelled }) || Task.isCancelled {
      throw CancellationError()
    }
    return SpeechPieces.keeps(text, heardIn: pcm) ? text : ""
  }

  func cancel() {
    request.cancel()
    lock.withLock {
      cancelled = true
      collectedPCM.removeAll(keepingCapacity: false)
    }
  }
}
