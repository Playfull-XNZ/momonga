
extension QwenLocalModelManager {
  static func checkUpgrade(root: URL) async throws {
    let fixture = LocalASRModel.catalog[QwenModelOption.catalog[0].id]!
    try await checkInstallIsolation(root: root, model: fixture)
    guard ASRProviderKind.supportsMLX else { return }
    let fm = FileManager.default
    let manager = QwenLocalModelManager(testRoot: root.appendingPathComponent("upgrade"))
    try fm.createDirectory(at: manager.modelsDir, withIntermediateDirectories: true)
    let legacy = manager.rootDir.appendingPathComponent("venv")
    try LocalASRRuntime.privateDirectory(legacy)
    try Data("ok".utf8).write(to: manager.rootDir.appendingPathComponent(".runtime-qwen3"))
    let other = manager.rootDir.appendingPathComponent("unrelated")
    try Data("keep".utf8).write(to: other)
    var cases = 0
    for option in QwenModelOption.catalog {
      let id = option.id
      let model = LocalASRModel.catalog[id]!
      let dir = manager.modelDir(for: id)
      try LocalASRRuntime.privateDirectory(dir)
      let weight = dir.appendingPathComponent("model.safetensors")
      let marker = dir.appendingPathComponent(".installed.json")
      try Data("new".utf8).write(to: weight)
      let metadata = try JSONSerialization.data(withJSONObject: ["repoID": id, "sizeBytes": 3, "installedAt": 123])
      try metadata.write(to: marker)
      manager.refresh()
      precondition(manager.installedSizeString(for: id) != nil, "Complete legacy model is invisible in the model list")
      precondition(manager.state(of: id) == .downloaded && manager.installedLocalPath(for: id) == nil)
      let current = try JSONEncoder().encode(["revision": model.revision])
      let stale = try JSONEncoder().encode(["revision": "old"])
      for header in [nil, metadata, stale, current, Data("{".utf8)] {
        if let header { try header.write(to: marker) } else { try fm.removeItem(at: marker) }
        for payload in [nil, "x", "bad", "new"] {
          if let payload { try Data(payload.utf8).write(to: weight) } else { try fm.removeItem(at: weight) }
          for runtime in [false, true] {
            // A fast inventory cannot detect same-size corruption. Loading must.
            let expected: LocalModelState = payload?.count != 3 ? .incomplete :
              (header == current && runtime ? .ready : .downloaded)
            precondition(model.state(in: dir, runtimeReady: runtime) == expected)
            let valid = (try? model.checkFiles(dir, hashing: true)) != nil
            precondition(valid == (payload == "new"))
            cases += 1
          }
        }
      }
      try metadata.write(to: marker)
      try Data("bad".utf8).write(to: weight)
      do { try await model.verifyAndMark(dir); preconditionFailure("Accepted corrupt legacy file") }
      catch { let unchanged = try Data(contentsOf: marker); precondition(unchanged == metadata) }
      try Data("new".utf8).write(to: weight)
    }

    // Inert, non-executed Python fixture. The real installation path must
    // reuse the weights offline and only upgrade the marker after validation.
    let python = manager.pythonDir.appendingPathComponent("cpython-\(LocalASRRuntime.python)-macos-aarch64-none/bin/python3.12")
    try fm.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: python)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
    for family in LocalMLXFamily.allCases {
      let link = manager.pythonURL(for: family)
      try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.createSymbolicLink(at: link, withDestinationURL: python)
      let verified = manager.venvDir(for: family).appendingPathComponent(".verified")
      let oldDigest = try UpdateArchive.sha256(LocalASRRuntime.resource(family.rawValue + ".txt"))
      // A runtime built from another lock (2.0 pinned qwen3-asr-mlx 0.1.0) is not this one, so its
      // models offer 「完成安装」 until the runtime is rebuilt.
      try Data((LocalASRRuntime.python + ":sha256:" + String(repeating: "0", count: 64)).utf8).write(to: verified)
      precondition(!manager.hasRuntimeMarker(for: family))
      try Data((LocalASRRuntime.python + ":" + oldDigest).utf8).write(to: verified)
      precondition(manager.hasRuntimeMarker(for: family))
    }
    for option in QwenModelOption.catalog {
      let id = option.id
      let dir = manager.modelDir(for: id)
      let weight = dir.appendingPathComponent("model.safetensors")
      func inode() throws -> NSNumber { try fm.attributesOfItem(atPath: weight.path)[.systemFileNumber] as! NSNumber }
      let before = try inode()
      manager.install(modelID: id)
      let cancelled = manager.installTask
      manager.cancelInstall()
      await cancelled?.value
      precondition(manager.state(of: id) == .downloaded && manager.activeInstallModelID == nil)
      manager.install(modelID: id)
      await manager.installTask?.value
      let after = try inode()
      precondition(manager.activeInstallModelID == nil && before == after && manager.installedLocalPath(for: id) == dir.path)
      precondition(!fm.fileExists(atPath: legacy.path))
      // A cancelled install can still refresh the inventory in its catch block.
      let cancelledRefresh = Task { @MainActor in
        withUnsafeCurrentTask { $0?.cancel() }
        manager.refresh()
      }
      await cancelledRefresh.value
      precondition(manager.installedLocalPath(for: id) == dir.path, "Cancellation invalidated a working model")
      var settings = AppSettings()
      settings.asrProvider = .qwenMLX
      settings.qwenModelID = id
      precondition(!manager.requiresSelection(settings))
      let keep = dir.appendingPathComponent("unrelated")
      try Data("keep".utf8).write(to: keep)
      // A foreign file appears after the user chose Delete. No switch to a different installed model.
      manager.uninstall(modelID: id)
      precondition(manager.isUninstalling(id) && manager.requiresSelection(settings))
      for _ in 0..<200 where manager.isUninstalling(id) { try await Task.sleep(for: .milliseconds(5)) }
      precondition(manager.lastError?.modelID == id && manager.requiresSelection(settings))
      precondition(manager.state(of: id) == .incomplete && !manager.isInstalled(id))
      do { try manager.removeModel(id); preconditionFailure("Deleted unrelated file") }
      catch { precondition(fm.fileExists(atPath: keep.path)) }
      try fm.removeItem(at: keep)
      // Matching a manifest name must not authorize recursive removal.
      for name in ["README.md", "model.safetensors", ".installed.json"] {
        let entry = dir.appendingPathComponent(name)
        let saved = try? Data(contentsOf: entry)
        if saved != nil { try fm.removeItem(at: entry) }
        try fm.createDirectory(at: entry, withIntermediateDirectories: false)
        let nested = entry.appendingPathComponent("keep")
        try Data("keep".utf8).write(to: nested)
        do { try manager.removeModel(id); preconditionFailure("Deleted a directory with an allowed filename") }
        catch { precondition((try? Data(contentsOf: nested)) == Data("keep".utf8)) }
        try fm.removeItem(at: entry)
        try fm.createSymbolicLink(at: entry, withDestinationURL: other)
        do { try manager.removeModel(id); preconditionFailure("Accepted a linked model entry") }
        catch { precondition(fm.fileExists(atPath: other.path)) }
        try fm.removeItem(at: entry)
        try saved?.write(to: entry)
      }
      manager.refresh()
      precondition(manager.isInstalled(id) && !manager.requiresSelection(settings))
    }
    try Data().write(to: manager.modelsDir.appendingPathComponent(".DS_Store"))
    for (i, option) in QwenModelOption.catalog.enumerated() {
      manager.uninstall(modelID: option.id)
      precondition(manager.installedLocalPath(for: option.id) == nil)
      for _ in 0..<200 where manager.isUninstalling(option.id) { try await Task.sleep(for: .milliseconds(5)) }
      precondition(manager.state(of: option.id) == .missing)
      precondition(LocalASRRuntime.directory(manager.pythonDir) == (i + 1 < QwenModelOption.catalog.count))
    }
    for _ in 0..<200 where manager.totalDiskBytes != 4 { try await Task.sleep(for: .milliseconds(5)) }
    precondition(manager.totalDiskBytes == 4 && fm.fileExists(atPath: other.path))
    print("Local model upgrade: \(cases) inventory states, cancellation, offline reuse, integrity and cleanup passed")
  }

  static func checkInstallIsolation(root: URL, model: LocalASRModel) async throws {
    let manager = QwenLocalModelManager(testRoot: root)
    let fm = FileManager.default
    try LocalASRRuntime.privateDirectory(manager.rootDir)
    try LocalASRRuntime.privateDirectory(manager.modelsDir)
    for option in QwenModelOption.catalog {
      let id = option.id
      let target = manager.modelDir(for: id)
      let old = UUID(), fresh = UUID()
      let oldStage = manager.stagingDir(for: id, runID: old)
      let freshStage = manager.stagingDir(for: id, runID: fresh)
      precondition(oldStage != freshStage)
      for invalidation in 0..<3 {
        manager.activeInstallRunID = old
        manager.installProgress = nil
        let operation = Task { @MainActor in
          try await manager.downloadModel(model, modelID: id, runID: old) { _, destination, size, _, progress in
            precondition(destination.deletingLastPathComponent().path == oldStage.path && size == 3)
            try Data("new".utf8).write(to: destination)
            try LocalASRRuntime.privateDirectory(freshStage)
            if invalidation != 1 { manager.activeInstallRunID = fresh }
            if invalidation != 0 { withUnsafeCurrentTask { $0?.cancel() } }
            manager.installProgress = 0.25
            if invalidation != 1 { progress(2, 3) }
          }
        }
        do { try await operation.value; preconditionFailure("Obsolete download committed") }
        catch is CancellationError {}
        await Task.yield()
        precondition(manager.installProgress == 0.25 && !fm.fileExists(atPath: target.path))
        precondition(!fm.fileExists(atPath: oldStage.path) && fm.fileExists(atPath: freshStage.path))
        try fm.removeItem(at: freshStage)
      }
      manager.activeInstallRunID = fresh
      // Foreign content can arrive while an otherwise valid repair is downloading.
      let protected = target.appendingPathComponent("README.md/keep")
      do {
        try await manager.downloadModel(model, modelID: id, runID: fresh) { _, destination, _, _, _ in
          try Data("new".utf8).write(to: destination)
          try fm.createDirectory(at: protected.deletingLastPathComponent(), withIntermediateDirectories: true)
          try Data("keep".utf8).write(to: protected)
        }
        preconditionFailure("Replaced a directory containing unrelated files")
      } catch {
        precondition((try? Data(contentsOf: protected)) == Data("keep".utf8))
        precondition(!fm.fileExists(atPath: freshStage.path))
      }
      try fm.removeItem(at: protected.deletingLastPathComponent())
      try await manager.downloadModel(model, modelID: id, runID: fresh) { _, destination, _, _, _ in
        try Data("new".utf8).write(to: destination)
      }
      precondition(model.state(in: target, runtimeReady: true) == .ready && manager.installProgress == 1)
      let keep = manager.modelDir(for: "other")
      try LocalASRRuntime.privateDirectory(keep)
      try LocalASRRuntime.privateDirectory(oldStage)
      manager.cancelInstall()
      manager.uninstall(modelID: id)
      precondition(manager.isUninstalling(id))
      manager.install(modelID: id)
      precondition(manager.activeInstallModelID == nil)
      for _ in 0..<200 where manager.isUninstalling(id) { try await Task.sleep(for: .milliseconds(5)) }
      precondition(!manager.isUninstalling(id) && fm.fileExists(atPath: keep.path))
      precondition(!fm.fileExists(atPath: oldStage.path) && !fm.fileExists(atPath: target.path))
    }
    print("Install generation, cancellation, staging cleanup and uninstall isolation passed")
  }

  /// V2-DL-1..3: one file from several sources, ModelScope first (`Download.file`), against the
  /// loopback server. A source that fails in any way hands over; only the pinned bytes are kept.
  static func checkSources(root: URL, port: Int, body: Data) async throws {
    let fm = FileManager.default
    let sample = root.appendingPathComponent("sources-body")
    try body.write(to: sample)
    let digest = try UpdateArchive.sha256(sample)
    let size = Int64(body.count)
    func source(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)/\(path)")! }
    let fetch: Download.Fetch = { url, destination, size, giveUp, progress in
      try await StreamingFileDownloader(expectedSize: size, slowerThan: giveUp?.below, slowWindow: 0.5)
        .download(from: url, to: destination, keep: true, onProgress: progress)
    }
    var count = 0
    func get(_ paths: [String], keep: Bool = false, name: String? = nil) async -> (Result<Int, Error>, TimeInterval) {
      count += 1
      let destination = root.appendingPathComponent(name ?? "sources-\(count)")
      let started = Date()
      do {
        let used = try await Download.file(from: paths.map(source), to: destination, size: size, digest: digest,
                                           keep: keep, comparedFrom: 0, fetch: fetch)
        precondition((try? Data(contentsOf: destination)) == body, "Kept other bytes")
        precondition(!fm.fileExists(atPath: destination.path + ".part"), "Partial file left behind")
        return (.success(used), Date().timeIntervalSince(started))
      } catch {
        precondition(!fm.fileExists(atPath: destination.path), "Kept a file that failed")
        precondition(keep || !fm.fileExists(atPath: destination.path + ".part"), "Partial file left behind")
        return (.failure(error), Date().timeIntervalSince(started))
      }
    }
    guard case .success(0) = await get(["src-ok", "src-error"]).0 else { fatalError("First source not used") }
    // 404, 500, a short answer, other bytes, a trickle, a redirect to an untrusted host: the next
    // source delivers. The short answer and the trickle are continued, not started again.
    for first in ["missing", "src-error", "src-short", "src-wrong", "slow", "src-redirect"] {
      guard case .success(1) = await get([first, "src-ok"]).0 else { fatalError("\(first): the next source wasn't asked") }
    }
    // A connection that is gone for good after half the file: the next source continues it.
    guard case .success(1) = await get(["src-cut", "src-ranged"]).0 else { fatalError("Not continued from the next source") }
    // A wrong half never stays: the joined file fails its check and that source starts from zero.
    guard case .success(1) = await get(["src-wrong-cut", "src-ok"]).0 else { fatalError("Wrong half kept") }
    // No first byte for about 10 s: the next source.
    let (hung, waited) = await get(["src-hang", "src-ok"])
    guard case .success(1) = hung, waited >= 9, waited < 16 else { fatalError("A source without a first byte kept waiting (\(waited) s)") }
    // Both fail; wrong bytes from both are never kept.
    guard case .failure = await get(["src-error", "missing"]).0 else { fatalError("Both failing sources accepted") }
    guard case .failure(let wrong) = await get(["src-wrong", "src-wrong"]).0,
          wrong.localizedDescription == Download.invalid.localizedDescription else { fatalError("Wrong bytes accepted") }
    // With `keep`, a failed download keeps what it has, and the next call continues it elsewhere.
    guard case .failure = await get(["src-cut", "src-error"], keep: true, name: "kept").0,
          (try? fm.attributesOfItem(atPath: root.appendingPathComponent("kept.part").path))?[.size] as? Int64 == size / 2
    else { fatalError("Kept partial file lost") }
    guard case .success(0) = await get(["src-ranged"], keep: true, name: "kept").0 else { fatalError("Kept partial file not continued") }
    // A cut connection continues from the same source, with or without a promised length.
    for cutting in ["src-cutting", "src-cutting-nolength"] {
      guard case .success(0) = await get([cutting, "src-error"]).0 else { fatalError("\(cutting) not continued from the same source") }
    }
    // Slow sources: the next one has to beat the first; if none does, the fastest finishes the
    // file without switching again. What arrived is always continued.
    var tried: [String] = []
    var windows: [TimeInterval?] = []
    let recording: Download.Fetch = { url, destination, size, slow, progress in
      tried.append(url.lastPathComponent)
      windows.append(slow?.after)
      try await fetch(url, destination, size, slow, progress)
    }
    func slow(_ paths: [String]) async throws -> Int {
      tried = []
      windows = []
      count += 1
      let destination = root.appendingPathComponent("slow-\(count)")
      let used = try await Download.file(from: paths.map(source), to: destination, size: size, digest: digest,
                                         comparedFrom: 0, fetch: recording)
      precondition((try? Data(contentsOf: destination)) == body)
      return used
    }
    let used330 = try await slow(["src-crawl", "src-crawl-slower"])
    precondition(used330 == 0 && tried == ["src-crawl", "src-crawl-slower", "src-crawl"], "\(tried)")
    precondition(windows == [10, 5, nil], "\(windows)")
    let used331 = try await slow(["src-crawl-slower", "src-crawl"])
    precondition(used331 == 1 && tried == ["src-crawl-slower", "src-crawl"], "\(tried)")
    let used271 = try await slow(["src-crawl", "src-ranged"])
    precondition(used271 == 1 && tried == ["src-crawl", "src-ranged"], "\(tried)")
    let used260 = try await slow(["src-crawl", "src-error"])
    precondition(used260 == 0 && tried == ["src-crawl", "src-error", "src-crawl"], "\(tried)")
    // A small file never switches for slowness.
    let small = body.prefix(4000)
    try small.write(to: sample)
    let smallDigest = try UpdateArchive.sha256(sample)
    windows = []
    try await Download.file(from: [source("slow-small"), source("src-ok")], to: root.appendingPathComponent("small"),
                            size: 4000, digest: smallDigest, fetch: recording)
    precondition(windows == [nil], "\(windows)")
    // A length that isn't the pinned size is stopped before its body arrives.
    let refused = Date()
    guard case .success(1) = await get(["src-smaller-slow", "src-ok"]).0, Date().timeIntervalSince(refused) < 2 else {
      fatalError("A file of another size was downloaded first")
    }
    // Offline, the first failure is the answer: the next source isn't asked.
    var asked = 0
    do {
      try await Download.file(from: [source("src-ok"), source("src-ok")], to: root.appendingPathComponent("offline"),
                              size: size, digest: digest) { _, _, _, _, _ in
        asked += 1
        throw URLError(.notConnectedToInternet)
      }
      fatalError("Offline download succeeded")
    } catch let error as URLError {
      precondition(error.code == .notConnectedToInternet && asked == 1)
    }
    // A release list is small: a longer answer, said or not, is refused, and so is a redirect.
    for path in ["src-huge", "src-endless", "src-redirect"] {
      do {
        _ = try await Download.data(from: source(path), limit: 64 << 10, trusted: StreamingFileDownloader.https)
        fatalError("\(path) accepted")
      } catch let error as NSError where error.localizedDescription == Download.invalid.localizedDescription {}
    }
    let listed = try await Download.data(from: source("src-ok"), limit: 2 << 20, trusted: StreamingFileDownloader.https)
    precondition(listed == body)
    print("Downloads continue cut connections, go to the next source on 404, 500, short, wrong, slow, silent or redirected answers, keep the fastest of slow sources, continue across sources and keep only pinned bytes")
  }

  static func checkDownloads(root: URL, python: String) async throws {
    let fm = FileManager.default
    let server = Process(), output = Pipe(), input = Pipe()
    server.executableURL = URL(fileURLWithPath: python)
    server.arguments = ["-I", "-u", "Tests/RangeServer.py"]
    server.standardOutput = output
    server.standardInput = input
    try server.run()
    defer { server.terminate() }
    guard let port = String(data: output.fileHandleForReading.availableData, encoding: .utf8)
      .flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { fatalError("Range server did not start") }
    let body = Data((0..<(1 << 20)).map { UInt8($0 % 256) })
    func fetch(_ scenario: String, size: Int = 1 << 20, giveUpWhenSlow: Bool = false) async -> Result<Data, Error> {
      let destination = root.appendingPathComponent("download-\(scenario)")
      try? fm.removeItem(at: destination)
      let downloader = StreamingFileDownloader(expectedSize: Int64(size), giveUpWhenSlow: giveUpWhenSlow, slowWindow: 0.5)
      defer { precondition(!fm.fileExists(atPath: destination.path + ".part"), "Partial file left behind") }
      do {
        try await downloader.download(from: URL(string: "http://127.0.0.1:\(port)/\(scenario)")!, to: destination) { _, _ in }
        return .success(try Data(contentsOf: destination))
      } catch {
        return .failure(error)
      }
    }
    // A lost connection continues from the bytes on disk; the server rejects a restart from zero.
    // A server that ignores the range sends the whole file again, which replaces the partial one.
    for scenario in ["drop", "ignore-range"] {
      guard case .success(let data) = await fetch(scenario), data == body else { fatalError("\(scenario) did not resume") }
    }
    let started = Date()
    guard case .failure(let dead) = await fetch("dead"), dead is URLError,
          Date().timeIntervalSince(started) < 10 else { fatalError("Unreachable source kept retrying") }
    guard case .failure(let missing) = await fetch("missing"), (missing as NSError).code == 404 else { fatalError("404 accepted") }
    guard case .failure(let big) = await fetch("oversize"),
          big.localizedDescription == Download.invalid.localizedDescription else { fatalError("Oversized file accepted") }
    // Only a source with a mirror gives up on a slow connection.
    guard case .failure(let slow) = await fetch("slow", giveUpWhenSlow: true),
          slow is StreamingFileDownloader.TooSlow else { fatalError("Slow source kept") }
    guard case .success(let small) = await fetch("slow-small", size: 4000), small == body.prefix(4000) else {
      fatalError("Slow source without a mirror was dropped")
    }

    try await checkSources(root: root, port: port, body: body)

    // V2-DL-4: ModelScope comes first. When it fails, this file and the rest come from Hugging
    // Face; when both fail, the message names both and nothing is left behind.
    try LocalASRRuntime.privateDirectory(root.appendingPathComponent("mirror"))
    let manager = QwenLocalModelManager(testRoot: root.appendingPathComponent("mirror"))
    try LocalASRRuntime.privateDirectory(manager.rootDir)
    try LocalASRRuntime.privateDirectory(manager.modelsDir)
    let sample = root.appendingPathComponent("sample")
    try Data("new".utf8).write(to: sample)
    let digest = String(try UpdateArchive.sha256(sample).dropFirst(7))
    let model = LocalASRModel(revision: String(repeating: "b", count: 40),
                              files: ["config.json", "model.safetensors"].map { .init(path: $0, size: 3, sha256: digest) })
    let id = QwenModelOption.catalog[0].id
    let ms = "www.modelscope.cn", hf = "huggingface.co"
    // Files this small never switch sources for slowness.
    for (working, expected, giveUp) in [([String](), [ms, hf], [false, false]), ([hf], [ms, hf, hf], [false, false, false]),
                                        ([ms, hf], [ms, ms], [false, false])] {
      var requested: [URL] = []
      var impatient: [Bool] = []
      let run = UUID()
      manager.activeInstallRunID = run
      do {
        try await manager.downloadModel(model, modelID: id, runID: run) { url, destination, _, giveUp, _ in
          requested.append(url)
          impatient.append(giveUp != nil)
          guard working.contains(url.host ?? "") else { throw URLError(.timedOut) }
          try Data("new".utf8).write(to: destination)
        }
        precondition(!working.isEmpty)
      } catch {
        precondition(working.isEmpty && error.localizedDescription == LocalASRRuntime.unreachable.localizedDescription)
      }
      precondition(requested.map { $0.host ?? "" } == expected)
      precondition(impatient == giveUp)
      precondition(requested[0].path == "/models/\(id)/resolve/master/config.json")
      precondition(model.state(in: manager.modelDir(for: id), runtimeReady: true) == (working.isEmpty ? .missing : .ready))
      precondition(!fm.fileExists(atPath: manager.stagingDir(for: id, runID: run).path))
      try? fm.removeItem(at: manager.modelDir(for: id))
    }

    // Staging folders from an install that quitting interrupted are removed at the next launch.
    let leftovers = [manager.stagingDir(for: id, runID: UUID()),
                     manager.rootDir.appendingPathComponent(".venv-qwen3ASR-\(UUID().uuidString).installing")]
    let foreign = manager.modelsDir.appendingPathComponent("notes.downloading")
    for dir in leftovers + [foreign] { try LocalASRRuntime.privateDirectory(dir) }
    _ = QwenLocalModelManager(testRoot: root.appendingPathComponent("mirror"))
    precondition(leftovers.allSatisfy { !fm.fileExists(atPath: $0.path) } && fm.fileExists(atPath: foreign.path))
    print("Model downloads resume, give up on a dead or slow source, fall back to the mirror and leave no partial files")
  }

  static func checkSubprocessCancellation(root: URL) async throws {
    let manager = QwenLocalModelManager(testRoot: root)
    // Exercise simultaneous attach/detach/cancel as well as live Process handles.
    for _ in 0..<20 {
      let state = SubprocessCancelState()
      let proc = Process()
      DispatchQueue.concurrentPerform(iterations: 30) { n in
        switch n % 3 {
        case 0: _ = state.attach(proc)
        case 1: state.detach(proc)
        default: state.cancel()
        }
      }
      precondition(state.isCancelled && !state.attach(proc))
    }
    for delay in [0, 1, 5, 50] {
      let id = UUID()
      manager.activeInstallRunID = id
      let task = Task { @MainActor in
        try await manager.runSubprocess(executable: "/bin/sleep", arguments: ["5"], environment: [:],
                                        errorPrefix: "Test", runID: id)
      }
      if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
      let process = manager.activeProcess
      let started = ProcessInfo.processInfo.systemUptime
      task.cancel()
      do { try await task.value; preconditionFailure("Missing cancellation") }
      catch is CancellationError {}
      precondition(process?.isRunning != true && ProcessInfo.processInfo.systemUptime - started < 3)
    }
    print("Installer prelaunch, concurrent and running process cancellation passed")
  }

  /// V2-DL-15: uv gets Python and packages from the mirrors in China first and the originals once more.
  static func checkUVMirrors(root: URL) async throws {
    let dir = root.appendingPathComponent("uv-mirrors")
    try LocalASRRuntime.privateDirectory(dir)
    let staging = dir.appendingPathComponent("venv"), lock = dir.appendingPathComponent("lock.txt")
    let (venvFirst, venvSecond) = venvAttempts(staging: staging, environment: ["PATH": "/usr/bin:/bin"])
    precondition(venvFirst.arguments == venvSecond.arguments && venvFirst.arguments.contains(staging.path))
    precondition(venvFirst.environment["UV_PYTHON_INSTALL_MIRROR"] == "https://www.modelscope.cn/models/Playfull/momonga-downloads/resolve/master/python")
    precondition(venvFirst.environment["UV_HTTP_TIMEOUT"] == "15" && venvFirst.environment["PATH"] == uvSearchPath)
    precondition(venvSecond.environment == ["PATH": uvSearchPath])
    let (pipFirst, pipSecond) = pipAttempts(python: staging.appendingPathComponent("bin/python"), lock: lock, environment: [:])
    for (attempt, index) in [(pipFirst, "https://mirrors.aliyun.com/pypi/simple"), (pipSecond, "https://pypi.org/simple")] {
      let args = attempt.arguments
      precondition(args.contains("--require-hashes") && args.contains("--no-build") && args.last == lock.path)
      precondition(args[args.firstIndex(of: "--index-url")! + 1] == index && args.filter { $0.hasPrefix("http") }.count == 1)
    }
    precondition(pipFirst.environment == ["UV_HTTP_TIMEOUT": "15", "PATH": uvSearchPath]
                 && pipSecond.environment == ["PATH": uvSearchPath])
    try checkUVFindsNoDeveloperTools(staging: staging, lock: lock)

    // A stand-in uv: logs each call, then fails or hangs as the scenario says.
    let uv = dir.appendingPathComponent("uv"), log = dir.appendingPathComponent("calls")
    try """
    #!/bin/sh
    echo "${UV_PYTHON_INSTALL_MIRROR:-original}" >> "\(log.path)"
    case "$SCENARIO:$UV_PYTHON_INSTALL_MIRROR" in
      works:*|second:) exit 0 ;;
      hang:*) sleep 5 ;;
    esac
    echo "stand-in failed" >&2; exit 3
    """.write(to: uv, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: uv.path)
    let manager = QwenLocalModelManager(testRoot: root)
    for (scenario, calls, fails) in [("works", ["mirror"], false), ("second", ["mirror", "original"], false),
                                     ("both", ["mirror", "original"], true), ("hang", ["mirror"], true)] {
      try? FileManager.default.removeItem(at: log)
      try? FileManager.default.removeItem(at: staging)
      let id = UUID()
      manager.activeInstallRunID = id
      var cleaned = 0
      let attempts = (UVAttempt(arguments: [], environment: ["SCENARIO": scenario, "UV_PYTHON_INSTALL_MIRROR": "mirror"]),
                      UVAttempt(arguments: [], environment: ["SCENARIO": scenario]))
      let task = Task { @MainActor in
        try await manager.runTwice(uv.path, attempts, errorPrefix: "Test", runID: id) { cleaned += 1 }
      }
      if scenario == "hang" {
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
      }
      do {
        try await task.value
        precondition(!fails, "\(scenario) should fail")
      } catch is CancellationError {
        precondition(scenario == "hang", "\(scenario) cancelled")
      } catch {
        precondition(scenario == "both" && error.localizedDescription.contains("stand-in failed"), "\(scenario): \(error)")
      }
      if scenario == "hang" { try await Task.sleep(for: .milliseconds(200)) }
      let logged = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
      precondition(logged == calls, "\(scenario) ran \(logged)")
      precondition(cleaned == calls.count - 1, "\(scenario) cleaned \(cleaned) times")
    }
    manager.activeInstallRunID = nil
    print("uv mirrors first, originals once more, cancelling stops passed")
  }

  /// V2.1-L1-1: on a Mac without Apple's command line tools, uv ran /usr/bin/install_name_tool after
  /// unpacking Python, and macOS asked the person to install developer tools. Every uv command we
  /// build must find none of the xcode-select stand-ins (the files in /usr/bin that share
  /// install_name_tool's inode: git, cc, python3…, and xcrun) on its PATH, and must keep a PATH, since
  /// without one programs search /usr/bin:/bin.
  static func checkUVFindsNoDeveloperTools(staging: URL, lock: URL) throws {
    let fm = FileManager.default
    let stub = "/usr/bin/install_name_tool"
    let inode = try fm.attributesOfItem(atPath: stub)[.systemFileNumber] as! UInt64
    let linked = try fm.contentsOfDirectory(atPath: "/usr/bin").filter {
      (try? fm.attributesOfItem(atPath: "/usr/bin/" + $0)[.systemFileNumber] as? UInt64) == inode
    }
    precondition(linked.contains("install_name_tool") && linked.contains("python3") && linked.contains("git"),
                 "xcode-select stand-ins not found: \(linked)")
    // xcrun is its own binary, and also offers to install the tools.
    let stubs = linked + ["xcrun"]
    let base = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    let (venvFirst, venvSecond) = venvAttempts(staging: staging, environment: base)
    let (pipFirst, pipSecond) = pipAttempts(python: staging.appendingPathComponent("bin/python"), lock: lock, environment: base)
    for attempt in [venvFirst, venvSecond, pipFirst, pipSecond] {
      let dirs = (attempt.environment["PATH"] ?? "").split(separator: ":").map(String.init)
      precondition(!dirs.isEmpty && dirs.allSatisfy { $0.hasPrefix("/") }, "uv PATH \(dirs)")
      for name in stubs {
        let found = dirs.map { $0 + "/" + name }.filter { fm.isExecutableFile(atPath: $0) }
        precondition(found.isEmpty, "uv \(attempt.arguments.first ?? "") can run \(found)")
      }
    }
    print("uv finds none of the \(stubs.count) developer-tool stand-ins passed")
  }
}

extension QwenMLXWorkerManager {
  static func checkReplacements(root: URL, python: String, script: URL, model: LocalASRModel) async throws {
    let manager = QwenMLXWorkerManager()
    let paths = (0..<3).map { root.appendingPathComponent("replacement-\($0)") }
    for path in paths {
      try LocalASRRuntime.privateDirectory(path)
      try Data("new".utf8).write(to: path.appendingPathComponent("model.safetensors"))
    }
    try await withThrowingTaskGroup(of: Void.self) { group in
      for i in 0..<12 {
        group.addTask {
          let path = paths[i % paths.count]
          let request = LocalASRRequest()
          manager.lock.withLock { manager.pending[ObjectIdentifier(request)] = request }
          let value = try await manager.transcribeInstalled(
            wavURL: root.appendingPathComponent("fixture.wav"), model: model, path: path.path,
            python: python, family: .qwen3ASR, context: "", request: request, script: { script })
          precondition(value == path.lastPathComponent)
        }
      }
      try await group.waitForAll()
    }
    await manager.unloadAndWait()
    precondition(manager.lock.withLock { manager.pending.isEmpty && manager.liveProcesses.isEmpty })
    for scenario in ["no-handshake", "no-response"] {
      let path = root.appendingPathComponent(scenario)
      let barrier = path.appendingPathComponent("blocked")
      try LocalASRRuntime.privateDirectory(path)
      try Data("new".utf8).write(to: path.appendingPathComponent("model.safetensors"))
      enum Stop: CaseIterable { case cancel, unload, wait, quit }
      for stop in Stop.allCases {
        let manager = QwenMLXWorkerManager()
        @Sendable func submit(_ dir: URL, _ request: LocalASRRequest) async throws -> String {
          manager.lock.withLock { manager.pending[ObjectIdentifier(request)] = request }
          return try await manager.transcribeInstalled(
            wavURL: root.appendingPathComponent("fixture.wav"), model: model, path: dir.path,
            python: python, family: .qwen3ASR, context: "", request: request, script: { script })
        }
        let request = LocalASRRequest()
        let active = Task { try await submit(path, request) }
        for _ in 0..<600 where !FileManager.default.fileExists(atPath: barrier.path) {
          try await Task.sleep(for: .milliseconds(5))
        }
        try FileManager.default.removeItem(at: barrier)
        let old = manager.lock.withLock { manager.liveProcesses.values.first! }
        switch stop {
        case .cancel: request.cancel()
        case .unload: manager.unloadNow()
        case .wait: await manager.unloadAndWait()
        case .quit: manager.unloadSynchronously(timeout: 0.1)
        }
        // Enqueue before observing the original result. The fixture's exclusive
        // file lock rejects overlap, including workers stuck before the handshake.
        do {
          let reply = try await submit(paths[0], LocalASRRequest())
          precondition(stop != .quit && reply == "replacement-0")
        } catch is CancellationError { precondition(stop == .quit) }
        do { _ = try await active.value; preconditionFailure("Stopped worker delivered audio") }
        catch is CancellationError {}
        catch {
          // At quit, process exit may wake poll before its next cancellation check.
          precondition(stop == .quit && !old.isRunning && (error as NSError) == LocalASRWorker.exited)
        }
        await manager.unloadAndWait()
        precondition(!old.isRunning && manager.lock.withLock { manager.liveProcesses.isEmpty && manager.pending.isEmpty })
      }
    }
    print("Overlapping model requests are serialized and replacement waits for process exit")
  }

  /// A loaded model leaves memory after five minutes without dictation, always. Each dictation
  /// starts the wait again, and releasing memory keeps the model's files.
  static func checkIdleTime(root: URL, python: String, script: URL, model: LocalASRModel) async throws {
    precondition(QwenMLXWorkerManager.idleRelease == 5 * 60)
    let manager = QwenMLXWorkerManager()
    let path = root.appendingPathComponent("replacement-0")
    func dictate() async throws {
      let request = LocalASRRequest()
      manager.lock.withLock { manager.pending[ObjectIdentifier(request)] = request }
      let reply = try await manager.transcribeInstalled(
        wavURL: root.appendingPathComponent("fixture.wav"), model: model, path: path.path,
        python: python, family: .qwen3ASR, context: "", request: request, script: { script })
      precondition(reply == "replacement-0")
    }
    // Reading the timer waits for the queue, so it sees what the dictation armed.
    func timer() -> DispatchWorkItem? { manager.queue.sync { manager.idleTimer } }
    try await dictate()
    let first = timer()!
    precondition(!first.isCancelled, "A loaded model has no idle timer")
    try await dictate()
    let second = timer()!
    precondition(second !== first && first.isCancelled && !second.isCancelled, "A dictation didn't restart the wait")
    manager.queue.sync { second.perform() }
    precondition(manager.queue.sync { manager.worker == nil && manager.idleTimer == nil }, "Timer kept the model")
    precondition(FileManager.default.fileExists(atPath: path.appendingPathComponent("model.safetensors").path))
    await manager.unloadAndWait()
    precondition(manager.lock.withLock { manager.pending.isEmpty && manager.liveProcesses.isEmpty })
    print("A loaded model leaves memory after five idle minutes, and each dictation restarts the wait")
  }

  static func checkShutdown(python: String, script: URL) throws {
    let manager = QwenMLXWorkerManager()
    let request = LocalASRRequest()
    let worker = try LocalASRWorker(python: python, script: script, path: "no-response",
                                    family: .qwen3ASR, request: request, timeout: 3)
    let proc = worker.processHandle
    manager.lock.withLock {
      manager.pending[ObjectIdentifier(request)] = request
      manager.liveProcesses[ObjectIdentifier(proc)] = proc
    }
    manager.unloadSynchronously(timeout: 0.1)
    precondition(!worker.running && !proc.isRunning)
    do { try request.check(); preconditionFailure("Pending request survived shutdown") }
    catch is CancellationError {}
    manager.unloadSynchronously()
  }
}

extension QwenMLXWorkerManager {
  /// Qwen gets the personal words once. Text that may be them read back (Qwen does that on a
  /// recording without speech) is checked by a second reading without them: the second wins
  /// unless both sound alike. A sentence that uses a word is never read twice, and a recording
  /// too long for the words goes without them.
  static func checkVocabularyEcho(root: URL, python: String, script: URL, model: LocalASRModel) async throws {
    let terms = QwenVocabulary.terms(["小飞鼠", "Momonga", "邝翊珩", "Nuvolink"])
    let prompt = QwenVocabulary.prompt(terms)
    precondition(prompt == "以下是可能出现的词：小飞鼠、Momonga、邝翊珩、Nuvolink。", prompt)
    let manager = QwenMLXWorkerManager()
    let cases: [(scenario: String, text: String, sent: [String])] = [
      ("vocabulary-echo", "", [prompt, ""]),
      ("vocabulary-homophone", "请邝翊珩来会议室。", [prompt, ""]),
      ("vocabulary-short", "Nuvolink.", [prompt, ""]),
      ("vocabulary-sentence", "下午三点请邝翊珩来会议室，一起过一下预算。", [prompt]),
    ]
    for item in cases {
      let path = root.appendingPathComponent(item.scenario)
      try LocalASRRuntime.privateDirectory(path)
      try Data("new".utf8).write(to: path.appendingPathComponent("model.safetensors"))
      let request = LocalASRRequest()
      manager.lock.withLock { manager.pending[ObjectIdentifier(request)] = request }
      let text = try await manager.transcribeInstalled(
        wavURL: root.appendingPathComponent("fixture.wav"), model: model,
        path: path.path, python: python, family: .qwen3ASR, context: prompt, terms: terms, request: request,
        script: { script })
      precondition(text == item.text, "\(item.scenario) returned \(text)")
      // The fixture logs the context of every request it answered.
      let log = try String(contentsOf: root.appendingPathComponent(item.scenario + ".requests"), encoding: .utf8)
      let sent = log.split(separator: "\n").map { line in
        (try? JSONSerialization.jsonObject(with: Data(line.utf8), options: .fragmentsAllowed)) as? String
      }
      precondition(sent == item.sent, "\(item.scenario) was asked \(sent)")
    }
    await manager.unloadAndWait()
    precondition(manager.lock.withLock { manager.pending.isEmpty && manager.liveProcesses.isEmpty })
    print("Qwen personal words go out once, and a possible read-back is checked without them")
  }
}

extension QwenVocabulary {
  static func check() {
    // The defaults fit, the empty dictionary sends nothing.
    precondition(prompt(terms(AppSettings.defaultPersonalTerms)) == "以下是可能出现的词：小飞鼠、Momonga。")
    precondition(terms([]).isEmpty && prompt([]).isEmpty)
    // A word longer than the room left is passed over, and older words still fit.
    let long = String(repeating: "长", count: maxCharacters)
    precondition(terms(["旧词", "Momonga", long]) == ["旧词", "Momonga"])
    precondition(terms(["旧词", String(repeating: "x", count: maxCharacters - lead.count - 1)]).count == 1)

    // Random dictionaries: the newest words that fit, in order, within the limit, and nothing
    // left out that would have fit when its turn came.
    var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    func next(_ bound: Int) -> Int {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int(seed >> 33) % bound
    }
    let pieces = ["小", "飞", "鼠", "邝", "翊", "珩", "科", "技", "a", "B", "c", "7", "-"]
    let room = maxCharacters - lead.count - 1
    for _ in 0..<500 {
      // Unique, as `AppSettings.dictationTerms` hands them over.
      var seen = Set<String>()
      let all = (0..<next(80)).map { _ in (0...next(next(4) == 0 ? 60 : 6)).map { _ in pieces[next(pieces.count)] }.joined() }
        .filter { seen.insert($0).inserted }
      let kept = terms(all)
      precondition(prompt(kept).count <= maxCharacters)
      var newer: [String] = []
      var rest = kept[...]
      for word in all.reversed() {
        if rest.last == word {
          rest = rest.dropLast()
          newer.append(word)
          continue
        }
        let used = newer.reduce(0) { $0 + $1.count } + max(0, newer.count - 1)
        precondition(used + word.count + (newer.isEmpty ? 0 : 1) > room, "\(word) would have fit")
      }
      precondition(rest.isEmpty, "Kept words out of order")
      if prompt(all).count <= maxCharacters { precondition(kept == all) }
    }

    // Which words go out. On 1.7B: no line with only the two defaults (in any case) and words
    // learned from typing; a hand-made word of the person's own or a corrected word brings the line
    // back, never with learned words. 0.6B gets every word, each once.
    let defaults = AppSettings.defaultPersonalTerms, learned = ["异轨征途", "星河长歌"]
    for id in ["mlx-community/Qwen3-ASR-1.7B-4bit", "mlx-community/Qwen3-ASR-1.7B-8bit"] {
      precondition(terms(for: id, handMade: defaults, corrected: [], learned: learned).isEmpty)
      precondition(terms(for: id, handMade: ["momonga", "小飞鼠"], corrected: [], learned: learned).isEmpty)
      precondition(terms(for: id, handMade: [], corrected: [], learned: learned).isEmpty)
      precondition(terms(for: id, handMade: defaults + ["邝翊珩"], corrected: [], learned: learned)
                   == ["小飞鼠", "Momonga", "邝翊珩"])
      precondition(terms(for: id, handMade: ["邝翊珩"], corrected: [], learned: learned) == ["邝翊珩"])
      precondition(terms(for: id, handMade: defaults, corrected: ["栖梧笔记"], learned: learned)
                   == ["小飞鼠", "Momonga", "栖梧笔记"])
      precondition(terms(for: id, handMade: [], corrected: ["栖梧笔记"], learned: learned) == ["栖梧笔记"])
    }
    precondition(terms(for: everyWordModel, handMade: defaults, corrected: [], learned: []) == defaults)
    precondition(terms(for: everyWordModel, handMade: [], corrected: [], learned: learned) == learned)
    precondition(terms(for: everyWordModel, handMade: defaults, corrected: ["栖梧笔记", "MOMONGA"],
                       learned: learned + ["栖梧笔记"]) == ["小飞鼠", "Momonga", "栖梧笔记", "异轨征途", "星河长歌"])
    // When the room runs out: hand-made words first, newest first, then corrected, then learned.
    let many = (10..<37).map { "手写\($0)" }  // 27 words of 4 characters: 134 of the 139 left
    precondition(terms(for: everyWordModel, handMade: many, corrected: ["改正", "很长的改正"], learned: ["学到的", "学"])
                 == many + ["改正", "学"])
    precondition(terms(for: "mlx-community/Qwen3-ASR-1.7B-4bit", handMade: many, corrected: ["改正"], learned: ["学"])
                 == many + ["改正"])
    let more = (10..<40).map { "手写\($0)" }  // 30 words: the 28 newest fill the room
    precondition(terms(for: everyWordModel, handMade: more, corrected: ["改正"], learned: ["学"]) == Array(more.suffix(28)))

    // What the real models said on test recordings. Read-backs of the words:
    let words = terms(["小飞鼠", "Momonga", "栖梧笔记", "邝翊珩", "璟昱科技", "曜衡数据", "Nuvolink"])
    for echo in ["以下是可能出现的词：小飞鼠、Momonga。", "Momonga, Momonga.", "Momonga is a little flying squirrel.",
                 "栖梧笔记，邝翊珩。璟昱科技、曜衡数据、Nuvolink。", "可能出现的词",
                 "Nuvolink, Hangzhou Futu Science City, Suzhou Industrial Park.", "N.", "An.",
                 "今天天气不错。以下是可能出现的词：小飞鼠。"] {
      precondition(mayEcho(echo, terms: words), echo)
    }
    // Speech, read once:
    for speech in ["下午三点，请邝翊珩来会议室，一起过一下预算。", "这周我们要把 Nuvolink 的接口接到小飞鼠里面。",
                   "好的。", "嗯。", "", "Let's meet tomorrow at the office and review the budget.",
                   "Please send the report to Kuang Yiheng before Friday."] {
      precondition(!mayEcho(speech, terms: words), speech)
    }
    precondition(!mayEcho("Momonga.", terms: []))
    // A short Latin word is no read-back inside other words, but is on its own.
    precondition(!mayEcho("I said it's raining today.", terms: ["AI"]) && mayEcho("AI.", terms: ["AI"]))

    for (a, b) in [("邝翊珩", "况一恒"), ("我昨天把栖梧笔记更新到了最新版", "我昨天把七五笔记更新到了最新版"),
                   ("璟昱科技", "景钰科技"), ("Nuvolink.", "Newvelink."), ("", "")] {
      precondition(soundAlike(a, b), "\(a) / \(b)")
    }
    for (a, b) in [("以下是可能出现的词：小飞鼠、Momonga。", ""), ("Momonga.", "I'm going to go."), ("N.", "嗯。"),
                   ("好的。", "Okay."), ("Momonga, Momonga.", "")] {
      precondition(!soundAlike(a, b), "\(a) / \(b)")
    }
    print("Qwen 1.7B gets personal words only with a word of the person's own and never learned ones, 0.6B every word, "
          + "hand-made words newest first within \(maxCharacters) characters, and read-backs are told from speech")
  }
}
