
extension QwenLocalModelManager {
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
        manager.installPhase = "old"
        let operation = Task { @MainActor in
          try await manager.downloadModel(model, modelID: id, runID: old) { _, destination, size, progress in
            precondition(destination.deletingLastPathComponent().path == oldStage.path && size == 3)
            try Data("new".utf8).write(to: destination)
            try LocalASRRuntime.privateDirectory(freshStage)
            if invalidation != 1 { manager.activeInstallRunID = fresh }
            if invalidation != 0 { withUnsafeCurrentTask { $0?.cancel() } }
            manager.installPhase = "replacement"
            if invalidation != 1 { progress(2, 3) }
          }
        }
        do { try await operation.value; preconditionFailure("Obsolete download committed") }
        catch is CancellationError {}
        await Task.yield()
        precondition(manager.installPhase == "replacement" && !fm.fileExists(atPath: target.path))
        precondition(!fm.fileExists(atPath: oldStage.path) && fm.fileExists(atPath: freshStage.path))
        try fm.removeItem(at: freshStage)
      }
      manager.activeInstallRunID = fresh
      try await manager.downloadModel(model, modelID: id, runID: fresh) { _, destination, _, _ in
        try Data("new".utf8).write(to: destination)
      }
      precondition(model.ready(target) && manager.installProgress == 1)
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
            python: python, family: .qwen3ASR, context: "", idleMinutes: 0, request: request, script: { script })
          precondition(value == path.lastPathComponent)
        }
      }
      try await group.waitForAll()
    }
    await manager.unloadAndWait()
    precondition(manager.lock.withLock { manager.pending.isEmpty && manager.liveProcesses.isEmpty })
    print("Overlapping model requests are serialized and replacement waits for process exit")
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
