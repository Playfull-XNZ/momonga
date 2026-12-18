import CFNetwork
import Foundation

// MARK: - Curated Apple Silicon MLX Model Catalog

enum LocalMLXFamily: String, Codable, Hashable, Sendable {
  case qwen3ASR
  case mlxWhisper

  var pipPackages: [String] {
    switch self {
    case .qwen3ASR: return ["qwen3-asr-mlx", "tokenizers<1.0"]
    case .mlxWhisper: return ["mlx-whisper"]
    }
  }

  var importCheck: String {
    switch self {
    case .qwen3ASR: return "import qwen3_asr_mlx, mlx.core as mx; from tokenizers.pre_tokenizers import ByteLevel"
    case .mlxWhisper: return "import mlx_whisper, mlx.core as mx"
    }
  }

  var runtimeMarkerFileName: String {
    switch self {
    case .qwen3ASR: return ".runtime-qwen3"
    case .mlxWhisper: return ".runtime-whisper"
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

// MARK: - Self-Contained Local Model & Runtime Manager

@MainActor
final class QwenLocalModelManager: ObservableObject {
  static let shared = QwenLocalModelManager()

  private struct InstallMarker: Codable {
    let repoID: String
    let installedAt: Date
    let sizeBytes: Int64
  }

  private struct HFTreeEntry: Decodable {
    let type: String
    let path: String
    let size: Int64?
  }

  @Published private(set) var installedSizes: [String: Int64] = [:]
  @Published private(set) var installedRuntimeFamilies: Set<LocalMLXFamily> = []
  @Published private(set) var runtimeInstalled: Bool = false
  @Published private(set) var totalDiskBytes: Int64 = 0
  @Published private(set) var workerLoaded: Bool = false
  @Published private(set) var activeInstallModelID: String? = nil
  @Published private(set) var installPhase: String = ""
  @Published private(set) var installProgress: Double? = nil
  @Published var lastError: (modelID: String, message: String)? = nil

  let rootDir: URL
  let binDir: URL
  let pythonDir: URL
  let venvDir: URL
  let modelsDir: URL
  let uvCacheDir: URL

  var uvBinaryURL: URL { binDir.appendingPathComponent("uv") }
  var venvPythonURL: URL { venvDir.appendingPathComponent("bin/python") }
  private var legacyRuntimeMarkerURL: URL { rootDir.appendingPathComponent(".runtime-ready") }

  func runtimeMarkerURL(for family: LocalMLXFamily) -> URL {
    rootDir.appendingPathComponent(family.runtimeMarkerFileName)
  }

  private func hasRuntimeMarker(for family: LocalMLXFamily) -> Bool {
    let fm = FileManager.default
    if fm.fileExists(atPath: runtimeMarkerURL(for: family).path) {
      return true
    }
    // Seamless backwards compatibility for installations created before per-family markers.
    if family == .qwen3ASR && fm.fileExists(atPath: legacyRuntimeMarkerURL.path) {
      return true
    }
    return false
  }

  private func hasAnyRuntimeMarker() -> Bool {
    hasRuntimeMarker(for: .qwen3ASR) || hasRuntimeMarker(for: .mlxWhisper)
  }

  private var installTask: Task<Void, Never>?
  private var activeProcess: Process?
  private var activeDownloader: StreamingFileDownloader?

  private init() {
    let base = SettingsStore.shared.appSupportDir
    rootDir = base.appendingPathComponent("LocalASR", isDirectory: true)
    binDir = rootDir.appendingPathComponent("bin", isDirectory: true)
    pythonDir = rootDir.appendingPathComponent("python", isDirectory: true)
    venvDir = rootDir.appendingPathComponent("venv", isDirectory: true)
    modelsDir = rootDir.appendingPathComponent("models", isDirectory: true)
    uvCacheDir = rootDir.appendingPathComponent("uv-cache", isDirectory: true)
    refresh()
  }

  func modelDir(for repoID: String) -> URL {
    let slug = repoID.replacingOccurrences(of: "/", with: "--")
    return modelsDir.appendingPathComponent(slug, isDirectory: true)
  }

  private func stagingDir(for repoID: String) -> URL {
    let slug = repoID.replacingOccurrences(of: "/", with: "--")
    return modelsDir.appendingPathComponent("\(slug).downloading", isDirectory: true)
  }

  private func markerURL(for repoID: String) -> URL {
    modelDir(for: repoID).appendingPathComponent(".installed.json")
  }

  func isRuntimeInstalled(for family: LocalMLXFamily) -> Bool {
    installedRuntimeFamilies.contains(family)
  }

  func isInstalled(_ repoID: String) -> Bool {
    let family = QwenModelOption.family(for: repoID)
    return installedRuntimeFamilies.contains(family) && installedSizes[repoID] != nil
  }

  func installedLocalPath(for repoID: String) -> String? {
    guard isInstalled(repoID) else { return nil }
    return modelDir(for: repoID).path
  }

  func installedSizeString(for repoID: String) -> String? {
    guard let bytes = installedSizes[repoID] else { return nil }
    return Self.formatBytes(bytes)
  }

  func setWorkerLoaded(_ loaded: Bool) {
    workerLoaded = loaded
  }

  func refresh() {
    let fm = FileManager.default
    let venvReady = fm.isExecutableFile(atPath: venvPythonURL.path)
    var families = Set<LocalMLXFamily>()
    if venvReady {
      if hasRuntimeMarker(for: .qwen3ASR) {
        families.insert(.qwen3ASR)
      }
      if hasRuntimeMarker(for: .mlxWhisper) {
        families.insert(.mlxWhisper)
      }
    }
    installedRuntimeFamilies = families
    runtimeInstalled = !families.isEmpty

    var sizes: [String: Int64] = [:]
    if let entries = try? fm.contentsOfDirectory(at: modelsDir, includingPropertiesForKeys: nil) {
      for dir in entries where !dir.lastPathComponent.hasSuffix(".downloading") {
        let marker = dir.appendingPathComponent(".installed.json")
        guard let data = try? Data(contentsOf: marker),
              let info = try? JSONDecoder().decode(InstallMarker.self, from: data) else {
          continue
        }
        sizes[info.repoID] = info.sizeBytes
      }
    }
    installedSizes = sizes
    totalDiskBytes = sizes.isEmpty && !runtimeInstalled ? 0 : Self.directorySize(at: rootDir)
  }

  // MARK: - Explicit User-Triggered Install

  func install(modelID: String, onCompleted: (() -> Void)? = nil) {
    guard activeInstallModelID == nil else { return }
    lastError = nil
    activeInstallModelID = modelID
    installPhase = L("准备安装…", "Preparing install…")
    installProgress = nil

    installTask = Task { [weak self] in
      guard let self = self else { return }
      do {
        try await self.performInstall(modelID: modelID)
        self.activeInstallModelID = nil
        self.installPhase = ""
        self.installProgress = nil
        self.installTask = nil
        self.refresh()
        onCompleted?()
      } catch is CancellationError {
        self.cleanupStaging(for: modelID)
        self.activeInstallModelID = nil
        self.installPhase = ""
        self.installProgress = nil
        self.installTask = nil
        self.refresh()
      } catch {
        self.cleanupStaging(for: modelID)
        self.activeInstallModelID = nil
        self.installPhase = ""
        self.installProgress = nil
        self.installTask = nil
        self.lastError = (modelID, error.localizedDescription)
        self.refresh()
      }
    }
  }

  func cancelInstall() {
    activeDownloader?.cancel()
    activeDownloader = nil
    if let proc = activeProcess, proc.isRunning {
      proc.terminate()
    }
    activeProcess = nil
    installTask?.cancel()
    installTask = nil
  }

  // MARK: - Clean Uninstall

  func uninstall(modelID: String) {
    if activeInstallModelID == modelID {
      cancelInstall()
    }
    QwenMLXWorkerManager.shared.unloadNow()
    lastError = nil

    let fm = FileManager.default
    try? fm.removeItem(at: modelDir(for: modelID))
    try? fm.removeItem(at: stagingDir(for: modelID))

    // If no other local models remain installed (and no install is active), reclaim LocalASR.
    let remainingInstalled = (try? fm.contentsOfDirectory(at: modelsDir, includingPropertiesForKeys: nil))?
      .filter { fm.fileExists(atPath: $0.appendingPathComponent(".installed.json").path) } ?? []
    if remainingInstalled.isEmpty && activeInstallModelID == nil {
      try? fm.removeItem(at: rootDir)
    }

    refresh()
  }

  // MARK: - Install Pipeline

  private func performInstall(modelID: String) async throws {
    let fm = FileManager.default
    try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)

    // Stage 1: Ensure isolated Python 3.12 + family-specific MLX runtime in shared venv
    let family = QwenModelOption.family(for: modelID)
    if !(fm.isExecutableFile(atPath: venvPythonURL.path) && hasRuntimeMarker(for: family)) {
      try await installRuntime(for: family)
    }

    try Task.checkCancellation()

    // Stage 2: Query HuggingFace model tree & download weights with real progress
    installPhase = L("获取模型文件列表…", "Fetching model files…")
    installProgress = nil

    let files = try await fetchModelFiles(repoID: modelID)
    let totalBytes = files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
    guard !files.isEmpty else {
      throw NSError(domain: "QwenInstall", code: -1, userInfo: [NSLocalizedDescriptionKey: L("未找到模型文件：\(modelID)", "No model files found: \(modelID)")])
    }

    let staging = stagingDir(for: modelID)
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)

    var completedBytes: Int64 = 0
    for file in files {
      try Task.checkCancellation()
      let encodedPath = file.path
        .split(separator: "/")
        .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
        .joined(separator: "/")
      guard let url = URL(string: "https://huggingface.co/\(modelID)/resolve/main/\(encodedPath)") else {
        continue
      }
      let destURL = staging.appendingPathComponent(file.path)
      try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

      let baseBytes = completedBytes
      let fileExpected = file.size ?? 0
      try await downloadFile(from: url, to: destURL) { [weak self] written, expected in
        guard let self = self else { return }
        let current = baseBytes + written
        let denom = max(totalBytes, baseBytes + max(expected, fileExpected), 1)
        let frac = min(0.99, Double(current) / Double(denom))
        Task { @MainActor in
          guard self.activeInstallModelID == modelID else { return }
          self.installProgress = frac
          self.installPhase = L(
            "下载模型 · \(Self.formatBytes(current)) / \(Self.formatBytes(totalBytes))",
            "Downloading model · \(Self.formatBytes(current)) / \(Self.formatBytes(totalBytes))"
          )
        }
      }

      let actualSize = (try? fm.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? fileExpected
      completedBytes += actualSize
      if totalBytes > 0 {
        installProgress = min(0.99, Double(completedBytes) / Double(totalBytes))
        installPhase = L(
          "下载模型 · \(Self.formatBytes(completedBytes)) / \(Self.formatBytes(totalBytes))",
          "Downloading model · \(Self.formatBytes(completedBytes)) / \(Self.formatBytes(totalBytes))"
        )
      }
    }

    try Task.checkCancellation()
    installPhase = L("校验并完成安装…", "Verifying & finishing…")
    installProgress = 1.0

    let finalDir = modelDir(for: modelID)
    try? fm.removeItem(at: finalDir)
    try fm.moveItem(at: staging, to: finalDir)

    let marker = InstallMarker(repoID: modelID, installedAt: Date(), sizeBytes: completedBytes)
    let markerData = try JSONEncoder().encode(marker)
    try markerData.write(to: markerURL(for: modelID), options: .atomic)
  }

  private func installRuntime(for family: LocalMLXFamily) async throws {
    let fm = FileManager.default
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: pythonDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: uvCacheDir, withIntermediateDirectories: true)
    let markerURL = runtimeMarkerURL(for: family)
    try? fm.removeItem(at: markerURL)

    // 1. Resolve or download Astral `uv` standalone arm64 binary (~15 MB)
    let uvPath = try await resolveOrDownloadUV()
    try Task.checkCancellation()

    var env = Self.baseProcessEnvironment()
    env["UV_PYTHON_INSTALL_DIR"] = pythonDir.path
    env["UV_CACHE_DIR"] = uvCacheDir.path
    env["UV_PYTHON_PREFERENCE"] = "only-managed"

    // 2. Create isolated Python 3.12 virtualenv if none is initialized yet; reuse shared venv across families
    let hasValidSharedVenv = fm.isExecutableFile(atPath: venvPythonURL.path) && hasAnyRuntimeMarker()
    if !hasValidSharedVenv {
      installPhase = L("配置本地运行环境…", "Setting up local runtime…")
      installProgress = nil
      try? fm.removeItem(at: venvDir)
      try await runSubprocess(
        executable: uvPath,
        arguments: ["venv", "--python", "3.12", venvDir.path],
        environment: env,
        errorPrefix: L("配置本地运行环境失败", "Failed to set up local runtime")
      )
      try Task.checkCancellation()
    }

    // 3. Install family-specific MLX package into the shared venv on demand
    installPhase = L("安装推理组件…", "Installing inference packages…")
    installProgress = nil
    try await runSubprocess(
      executable: uvPath,
      arguments: ["pip", "install", "--python", venvPythonURL.path] + family.pipPackages,
      environment: env,
      errorPrefix: L("安装推理组件失败", "Failed to install inference packages")
    )
    try Task.checkCancellation()

    // 4. Verify MLX & family package import cleanly
    installPhase = L("验证运行环境…", "Verifying runtime…")
    try await runSubprocess(
      executable: venvPythonURL.path,
      arguments: ["-c", "\(family.importCheck); print(mx.default_device())"],
      environment: env,
      errorPrefix: L("运行环境验证失败", "Runtime verification failed")
    )

    // Clean temporary wheel cache so no wasted disk space remains
    try? fm.removeItem(at: uvCacheDir)
    try Data("ok".utf8).write(to: markerURL, options: .atomic)
  }

  private func resolveOrDownloadUV() async throws -> String {
    let fm = FileManager.default
    let candidates = [
      uvBinaryURL.path,
      "/opt/homebrew/bin/uv",
      "/usr/local/bin/uv",
      (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/uv"),
      (NSHomeDirectory() as NSString).appendingPathComponent(".cargo/bin/uv"),
    ]
    for path in candidates where fm.isExecutableFile(atPath: path) {
      return path
    }

    installPhase = L("下载独立环境管理工具…", "Downloading runtime manager…")
    installProgress = 0
    let uvURL = URL(string: "https://github.com/astral-sh/uv/releases/latest/download/uv-aarch64-apple-darwin.tar.gz")!
    let tarURL = rootDir.appendingPathComponent("uv-download.tar.gz")
    defer { try? fm.removeItem(at: tarURL) }

    try await downloadFile(from: uvURL, to: tarURL) { [weak self] written, expected in
      guard let self = self, expected > 0 else { return }
      let frac = min(0.99, Double(written) / Double(expected))
      Task { @MainActor in
        self.installProgress = frac
        self.installPhase = L(
          "下载环境工具 · \(Self.formatBytes(written)) / \(Self.formatBytes(expected))",
          "Downloading runtime tool · \(Self.formatBytes(written)) / \(Self.formatBytes(expected))"
        )
      }
    }

    try Task.checkCancellation()
    installPhase = L("解压环境工具…", "Extracting runtime tool…")
    installProgress = nil
    try await runSubprocess(
      executable: "/usr/bin/tar",
      arguments: ["-xzf", tarURL.path, "--strip-components=1", "-C", binDir.path],
      environment: Self.baseProcessEnvironment(),
      errorPrefix: L("解压环境工具失败", "Failed to extract runtime tool")
    )
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: uvBinaryURL.path)
    guard fm.isExecutableFile(atPath: uvBinaryURL.path) else {
      throw NSError(domain: "QwenInstall", code: -2, userInfo: [NSLocalizedDescriptionKey: L("环境工具安装异常", "Failed to install runtime tool")])
    }
    return uvBinaryURL.path
  }

  private func fetchModelFiles(repoID: String) async throws -> [HFTreeEntry] {
    guard let url = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/main?recursive=1") else {
      throw NSError(domain: "QwenInstall", code: -3, userInfo: [NSLocalizedDescriptionKey: L("无效的模型地址", "Invalid model URL")])
    }
    var req = URLRequest(url: url, timeoutInterval: 20)
    req.setValue("Momonga/1.0", forHTTPHeaderField: "User-Agent")
    let (data, resp) = try await URLSession.shared.data(for: req)
    if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
      throw NSError(domain: "QwenInstall", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: L("获取模型信息失败（\(http.statusCode)）", "Failed to fetch model info (\(http.statusCode))")])
    }
    let entries = try JSONDecoder().decode([HFTreeEntry].self, from: data)
    return entries.filter { $0.type == "file" && !$0.path.hasSuffix(".DS_Store") }
  }

  private func downloadFile(
    from url: URL,
    to destination: URL,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    let downloader = StreamingFileDownloader()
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
      }
    }
  }

  private func runSubprocess(
    executable: String,
    arguments: [String],
    environment: [String: String],
    errorPrefix: String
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

          DispatchQueue.main.async {
            self.activeProcess = proc
          }

          do {
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            cancelState.detach(proc)
            DispatchQueue.main.async {
              if self.activeProcess === proc { self.activeProcess = nil }
            }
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
            DispatchQueue.main.async {
              if self.activeProcess === proc { self.activeProcess = nil }
            }
            cont.resume(throwing: cancelState.isCancelled ? CancellationError() : error)
          }
        }
      }
    } onCancel: {
      cancelState.cancel()
    }
  }

  private func cleanupStaging(for modelID: String) {
    let fm = FileManager.default
    try? fm.removeItem(at: stagingDir(for: modelID))
    try? fm.removeItem(at: rootDir.appendingPathComponent("uv-download.tar.gz"))
    try? fm.removeItem(at: uvCacheDir)
    if !hasAnyRuntimeMarker() && installedSizes.isEmpty {
      try? fm.removeItem(at: rootDir)
    }
  }

  // Forward macOS system HTTP/HTTPS/SOCKS proxy settings to child CLI tools (uv / python).
  static func baseProcessEnvironment() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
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

  private static func directorySize(at url: URL) -> Int64 {
    let fm = FileManager.default
    guard let enumerator = fm.enumerator(
      at: url,
      includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
      options: [.skipsPackageDescendants]
    ) else { return 0 }
    var total: Int64 = 0
    for case let fileURL as URL in enumerator {
      guard let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
            vals.isRegularFile == true else { continue }
      total += Int64(vals.fileSize ?? 0)
    }
    return total
  }
}

// MARK: - Native Streaming Downloader with Byte Progress & Cancellation

private final class StreamingFileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private var session: URLSession?
  private var task: URLSessionDownloadTask?
  private var destination: URL?
  private var onProgress: (@Sendable (Int64, Int64) -> Void)?
  private var continuation: CheckedContinuation<Void, Error>?
  private let lock = NSLock()
  private var finished = false
  private var cancelled = false

  func download(
    from url: URL,
    to destination: URL,
    onProgress: @escaping @Sendable (Int64, Int64) -> Void
  ) async throws {
    self.destination = destination
    self.onProgress = onProgress

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        lock.lock()
        if cancelled {
          finished = true
          lock.unlock()
          cont.resume(throwing: CancellationError())
          return
        }
        self.continuation = cont
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 3600
        let sess = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        self.session = sess
        var req = URLRequest(url: url)
        req.setValue("Momonga/1.2", forHTTPHeaderField: "User-Agent")
        let t = sess.downloadTask(with: req)
        self.task = t
        lock.unlock()
        t.resume()
      }
    } onCancel: {
      self.cancel()
    }
  }

  func cancel() {
    lock.lock()
    cancelled = true
    let t = task
    lock.unlock()
    t?.cancel()
  }

  private func finish(_ result: Result<Void, Error>) {
    lock.lock()
    guard !finished else {
      lock.unlock()
      return
    }
    finished = true
    let cont = continuation
    continuation = nil
    let sess = session
    session = nil
    task = nil
    lock.unlock()
    sess?.finishTasksAndInvalidate()
    switch result {
    case .success: cont?.resume(returning: ())
    case .failure(let err): cont?.resume(throwing: err)
    }
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    onProgress?(totalBytesWritten, totalBytesExpectedToWrite)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
      finish(.failure(NSError(
        domain: "QwenInstall",
        code: http.statusCode,
        userInfo: [NSLocalizedDescriptionKey: L("下载失败 (HTTP \(http.statusCode))", "Download failed (HTTP \(http.statusCode))")]
      )))
      return
    }
    guard let dest = destination else {
      finish(.failure(NSError(domain: "QwenInstall", code: -10, userInfo: [NSLocalizedDescriptionKey: L("缺少目标路径", "Missing destination path")])))
      return
    }
    do {
      let fm = FileManager.default
      try? fm.removeItem(at: dest)
      try fm.moveItem(at: location, to: dest)
      finish(.success(()))
    } catch {
      finish(.failure(error))
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error = error {
      let ns = error as NSError
      if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
        finish(.failure(CancellationError()))
      } else {
        finish(.failure(error))
      }
    }
  }
}

// MARK: - On-Demand Offline MLX Inference Worker

// Local offline Apple Silicon MLX ASR worker supporting Qwen3-ASR (`qwen3-asr-mlx`)
// and Whisper (`mlx-whisper`). Strictly uses explicitly user-installed local models
// & isolated venv — NEVER auto-downloads.
final class QwenMLXWorkerManager: @unchecked Sendable {
  static let shared = QwenMLXWorkerManager()

  private var process: Process?
  private var stdinPipe: Pipe?
  private var stdoutHandle: FileHandle?
  private var loadedModelPath: String = ""
  private var loadedFamily: LocalMLXFamily? = nil
  private var idleTimer: Timer?
  private let queue = DispatchQueue(label: "app.momonga.studio.qwenmlx")

  private init() {}

  func unloadNow() {
    queue.async { [weak self] in
      self?.terminateLocked()
    }
  }

  func transcribe(wavURL: URL, settings: AppSettings) async throws -> String {
    let family = QwenModelOption.family(for: settings.qwenModelID)
    let displayTitle = QwenModelOption.option(for: settings.qwenModelID)?.title ?? L("本地模型", "Local Model")

    let (pythonPath, localModelPath): (String, String) = try await MainActor.run {
      let mgr = QwenLocalModelManager.shared
      mgr.refresh()
      guard let modelPath = mgr.installedLocalPath(for: settings.qwenModelID) else {
        throw NSError(
          domain: "QwenMLX",
          code: -10,
          userInfo: [NSLocalizedDescriptionKey: L("请先在「识别」中安装 \(displayTitle)", "Install \(displayTitle) in Recognition first.")]
        )
      }
      return (mgr.venvPythonURL.path, modelPath)
    }

    let contextTerms = settings.personalTerms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: ", ")

    let contextValue: String
    if contextTerms.isEmpty {
      contextValue = ""
    } else if family == .qwen3ASR {
      contextValue = "Vocabulary: \(contextTerms)"
    } else {
      contextValue = contextTerms
    }

    return try await withCheckedThrowingContinuation { cont in
      queue.async { [weak self] in
        guard let self = self else {
          cont.resume(throwing: CancellationError())
          return
        }
        do {
          try self.ensureWorkerLocked(pythonPath: pythonPath, localModelPath: localModelPath, family: family)
          guard let stdinHandle = self.stdinPipe?.fileHandleForWriting,
                let stdoutHandle = self.stdoutHandle else {
            throw NSError(domain: "QwenMLX", code: -1, userInfo: [NSLocalizedDescriptionKey: L("本地模型尚未就绪", "Local model is not ready")])
          }

          let reqObj: [String: Any] = [
            "audio": wavURL.path,
            "context": contextValue
          ]
          var reqData = try JSONSerialization.data(withJSONObject: reqObj)
          reqData.append(0x0A) // '\n'
          try stdinHandle.write(contentsOf: reqData)

          let lineData = try Self.readJSONLine(from: stdoutHandle)
          guard let obj = try JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            throw NSError(domain: "QwenMLX", code: -3, userInfo: [NSLocalizedDescriptionKey: L("本地模型返回格式异常", "Unexpected response from local model")])
          }
          if let err = obj["error"] as? String {
            throw NSError(domain: "QwenMLX", code: -4, userInfo: [NSLocalizedDescriptionKey: err])
          }
          let text = (obj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          self.scheduleIdleUnload(minutes: settings.qwenIdleUnloadMinutes)
          cont.resume(returning: text)
        } catch {
          self.terminateLocked()
          cont.resume(throwing: error)
        }
      }
    }
  }

  private func ensureWorkerLocked(pythonPath: String, localModelPath: String, family: LocalMLXFamily) throws {
    if let p = process, p.isRunning, loadedModelPath == localModelPath, loadedFamily == family {
      return
    }
    terminateLocked()

    let script = """
import sys, json, os, contextlib
proto_out = sys.stdout

def emit(obj):
    print(json.dumps(obj, ensure_ascii=False), file=proto_out, flush=True)

model_path = sys.argv[1]
family = sys.argv[2] if len(sys.argv) > 2 else "qwen3ASR"

if not os.path.isdir(model_path):
    emit({"error": f"\(L("本地模型目录不存在", "Local model folder not found")): {model_path}"})
    sys.exit(1)

model = None
mlx_whisper_mod = None

if family == "qwen3ASR":
    try:
        with contextlib.redirect_stdout(sys.stderr):
            from pathlib import Path
            import mlx.core as mx
            import mlx.nn as nn
            from qwen3_asr_mlx import Qwen3ASR
            from qwen3_asr_mlx.config import ModelConfig
            from qwen3_asr_mlx.encoder import AudioEncoder
            from qwen3_asr_mlx.decoder import TextDecoder
            from qwen3_asr_mlx.tokenizer import Tokenizer
    except Exception as e:
        emit({"error": f"\(L("本地运行环境缺失", "Local runtime missing")): {e}"})
        sys.exit(1)
    try:
        with contextlib.redirect_stdout(sys.stderr):
            p = Path(model_path)
            cfg_json = json.loads((p / "config.json").read_text(encoding="utf-8"))
            q = cfg_json.get("quantization") or cfg_json.get("quantization_config")
            if q:
                class _QuantizedTextDecoder(TextDecoder):
                    def __call__(self, inputs, cache=None, *, is_embeds=False):
                        h = inputs if is_embeds else self.embed_tokens(inputs)
                        for i, layer in enumerate(self.layers):
                            h = layer(h, cache, layer_idx=i)
                        h = self.norm(h)
                        if isinstance(self.embed_tokens, nn.QuantizedEmbedding):
                            return self.embed_tokens.as_linear(h)
                        return h @ self.embed_tokens.weight.T

                config = ModelConfig.from_pretrained(p)
                raw = {}
                for sf in sorted(p.glob("*.safetensors")):
                    raw.update(mx.load(str(sf)))

                def _load_q(mod, prefix):
                    mapped = [(k[len(prefix):], v) for k, v in raw.items() if k.startswith(prefix)]
                    key_set = {k for k, _ in mapped}
                    nn.quantize(
                        mod,
                        group_size=int(q.get("group_size", 64)),
                        bits=int(q.get("bits", 4)),
                        class_predicate=lambda path_key, m: f"{path_key}.scales" in key_set,
                    )
                    mod.load_weights(mapped)
                    mx.eval(mod.parameters())

                encoder = AudioEncoder(config.audio_encoder)
                _load_q(encoder, "audio_tower.")
                decoder = _QuantizedTextDecoder(config.text_decoder)
                _load_q(decoder, "model.")
                tokenizer = Tokenizer(p)
                model = Qwen3ASR(config, encoder, decoder, tokenizer)
            else:
                model = Qwen3ASR.from_pretrained(model_path)
    except Exception as e:
        emit({"error": f"\(L("加载本地模型失败", "Failed to load local model")): {e}"})
        sys.exit(1)
elif family == "mlxWhisper":
    try:
        with contextlib.redirect_stdout(sys.stderr):
            import mlx_whisper
            mlx_whisper_mod = mlx_whisper
    except Exception as e:
        emit({"error": f"\(L("本地运行环境缺失", "Local runtime missing")): {e}"})
        sys.exit(1)
else:
    emit({"error": f"\(L("不支持的本地模型类型", "Unsupported local model type")): {family}"})
    sys.exit(1)

emit({"ready": True})

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    try:
        req = json.loads(raw)
        if family == "qwen3ASR":
            kwargs = {}
            if req.get("context"):
                kwargs["context"] = req["context"]
            with contextlib.redirect_stdout(sys.stderr):
                res = model.transcribe(req["audio"], **kwargs)
            txt = getattr(res, "text", str(res))
        else:
            audio_input = req["audio"]
            try:
                import wave, numpy as np
                with wave.open(req["audio"], "rb") as wf:
                    if wf.getnchannels() == 1 and wf.getsampwidth() == 2 and wf.getframerate() == 16000:
                        pcm = wf.readframes(wf.getnframes())
                        audio_input = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0
            except Exception:
                audio_input = req["audio"]
            with contextlib.redirect_stdout(sys.stderr):
                res = mlx_whisper_mod.transcribe(
                    audio_input,
                    path_or_hf_repo=model_path,
                    initial_prompt=req.get("context") or None,
                )
            txt = res.get("text", "") if isinstance(res, dict) else str(res)
        emit({"text": txt})
    except Exception as e:
        emit({"error": str(e)})
"""
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: pythonPath)
    proc.arguments = ["-u", "-c", script, localModelPath, family.rawValue]
    var env = ProcessInfo.processInfo.environment
    let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    if !existingPath.contains("/opt/homebrew/bin") {
      env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
    }
    env["HF_HUB_OFFLINE"] = "1"
    env["TOKENIZERS_PARALLELISM"] = "false"
    proc.environment = env

    let inPipe = Pipe()
    let outPipe = Pipe()
    proc.standardInput = inPipe
    proc.standardOutput = outPipe
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    self.process = proc
    self.stdinPipe = inPipe
    self.stdoutHandle = outPipe.fileHandleForReading
    self.loadedModelPath = localModelPath
    self.loadedFamily = family

    // Wait for worker startup handshake so load errors surface cleanly before writing audio requests.
    let handshakeData = try Self.readJSONLine(from: outPipe.fileHandleForReading)
    if let obj = try? JSONSerialization.jsonObject(with: handshakeData) as? [String: Any],
       let err = obj["error"] as? String {
      throw NSError(domain: "QwenMLX", code: -5, userInfo: [NSLocalizedDescriptionKey: err])
    }

    Task { @MainActor in
      QwenLocalModelManager.shared.setWorkerLoaded(true)
    }
  }

  private static func readJSONLine(from handle: FileHandle) throws -> Data {
    var lineData = Data()
    while true {
      let chunk = handle.readData(ofLength: 1)
      if chunk.isEmpty {
        throw NSError(domain: "QwenMLX", code: -2, userInfo: [NSLocalizedDescriptionKey: L("本地模型进程意外退出，请尝试重新安装模型", "Local model exited unexpectedly. Try reinstalling the model.")])
      }
      if chunk[0] == 0x0A { break }
      lineData.append(chunk)
    }
    return lineData
  }

  private func scheduleIdleUnload(minutes: Int) {
    DispatchQueue.main.async { [weak self] in
      guard let manager = self else { return }
      manager.idleTimer?.invalidate()
      guard minutes > 0 else { return }
      manager.idleTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: false) { [weak manager] _ in
        manager?.unloadNow()
      }
    }
  }

  private func terminateLocked() {
    DispatchQueue.main.async { [weak self] in
      self?.idleTimer?.invalidate()
      self?.idleTimer = nil
      QwenLocalModelManager.shared.setWorkerLoaded(false)
    }
    if let p = process, p.isRunning {
      p.terminate()
    }
    process = nil
    stdinPipe = nil
    stdoutHandle = nil
    loadedModelPath = ""
    loadedFamily = nil
  }
}

// MARK: - ASR Session Adapter

final class QwenLocalASRSession: ASRSession, @unchecked Sendable {
  var onPartialText: ((String) -> Void)?
  private let settings: AppSettings
  private let lock = NSLock()
  private var collectedPCM = Data()
  private var cancelled = false

  init(settings: AppSettings) {
    self.settings = settings
  }

  func start() async throws {
    // Fail fast before recording if user has not explicitly installed the local model.
    let modelID = settings.qwenModelID
    let displayTitle = QwenModelOption.option(for: modelID)?.title ?? L("本地模型", "Local Model")
    let installed = await MainActor.run {
      let mgr = QwenLocalModelManager.shared
      mgr.refresh()
      return mgr.isInstalled(modelID)
    }
    guard installed else {
      throw NSError(
        domain: "QwenMLX",
        code: -10,
        userInfo: [NSLocalizedDescriptionKey: L("请先在「识别」中安装 \(displayTitle)", "Install \(displayTitle) in Recognition first.")]
      )
    }
    lock.withLock {
      collectedPCM.removeAll(keepingCapacity: true)
      cancelled = false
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
    guard !isCancelled, !pcm.isEmpty else { return ASRResult(text: "") }

    // Write temporary 16kHz mono WAV and delete immediately after inference (never retain raw audio)
    let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("momonga_mlx_\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: tmpURL) }
    let wavData = WAVEncoder.encode(pcm16kMono: pcm)
    try wavData.write(to: tmpURL, options: .atomic)
    let text = try await withTaskCancellationHandler {
      try await QwenMLXWorkerManager.shared.transcribe(wavURL: tmpURL, settings: settings)
    } onCancel: { [weak self] in
      self?.cancel()
    }
    if lock.withLock({ cancelled }) {
      return ASRResult(text: "")
    }
    return ASRResult(text: text)
  }

  func cancel() {
    lock.withLock {
      cancelled = true
      collectedPCM.removeAll(keepingCapacity: false)
    }
  }
}
