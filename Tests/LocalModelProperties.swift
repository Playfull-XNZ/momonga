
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
          try await manager.downloadModel(model, modelID: id, runID: old) { _, destination, size, progress in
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
        try await manager.downloadModel(model, modelID: id, runID: fresh) { _, destination, _, _ in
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
      try await manager.downloadModel(model, modelID: id, runID: fresh) { _, destination, _, _ in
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
    // With `keep`, a failed call leaves its partial file, and the next call continues it.
    let kept = root.appendingPathComponent("download-kept")
    let keptURL = { (scenario: String) in URL(string: "http://127.0.0.1:\(port)/\(scenario)")! }
    let keeper = { StreamingFileDownloader(expectedSize: Int64(body.count), giveUpWhenSlow: false) }
    guard (try? await keeper().download(from: keptURL("dead"), to: kept, keep: true) { _, _ in }) == nil,
          fm.fileExists(atPath: kept.path + ".part") else { fatalError("Failed download lost its partial file") }
    try body.prefix(body.count / 2).write(to: kept.appendingPathExtension("part"))
    try await keeper().download(from: keptURL("ranged"), to: kept, keep: true) { _, _ in }
    guard try Data(contentsOf: kept) == body, !fm.fileExists(atPath: kept.path + ".part") else {
      fatalError("Kept partial file not continued")
    }
    let started = Date()
    guard case .failure(let dead) = await fetch("dead"), dead is URLError,
          Date().timeIntervalSince(started) < 10 else { fatalError("Unreachable source kept retrying") }
    guard case .failure(let missing) = await fetch("missing"), (missing as NSError).code == 404 else { fatalError("404 accepted") }
    guard case .failure(let big) = await fetch("oversize"),
          big.localizedDescription == LocalASRRuntime.invalid.localizedDescription else { fatalError("Oversized file accepted") }
    // Only a source with a mirror gives up on a slow connection.
    guard case .failure(let slow) = await fetch("slow", giveUpWhenSlow: true),
          slow.localizedDescription == StreamingFileDownloader.tooSlow.localizedDescription else { fatalError("Slow source kept") }
    guard case .success(let small) = await fetch("slow-small", size: 4000), small == body.prefix(4000) else {
      fatalError("Slow source without a mirror was dropped")
    }

    // Hugging Face fails: this file and the rest come from ModelScope. If the mirror fails too, the
    // message names both and nothing is left behind.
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
    for mirrorWorks in [false, true] {
      var requested: [URL] = []
      let run = UUID()
      manager.activeInstallRunID = run
      do {
        try await manager.downloadModel(model, modelID: id, runID: run) { url, destination, _, _ in
          requested.append(url)
          if url.host == "huggingface.co" { throw URLError(.cannotConnectToHost) }
          if !mirrorWorks { throw URLError(.timedOut) }
          try Data("new".utf8).write(to: destination)
        }
        precondition(mirrorWorks)
      } catch {
        precondition(!mirrorWorks && error.localizedDescription == LocalASRRuntime.unreachable.localizedDescription)
      }
      let hosts = requested.map { $0.host ?? "" }
      precondition(hosts == (mirrorWorks ? ["huggingface.co", "www.modelscope.cn", "www.modelscope.cn"]
                                         : ["huggingface.co", "www.modelscope.cn"]))
      precondition(requested[1].path == "/models/\(id)/resolve/master/config.json")
      precondition(model.state(in: manager.modelDir(for: id), runtimeReady: true) == (mirrorWorks ? .ready : .missing))
      precondition(!fm.fileExists(atPath: manager.stagingDir(for: id, runID: run).path))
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
