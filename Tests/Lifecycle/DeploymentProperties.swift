import AppKit

enum DeploymentProperties {
  static func increment(_ directory: URL) throws {
    let file = directory.appendingPathComponent("counter")
    for _ in 0..<8 {
      try RimeDirectoryLock.withLock(at: directory) {
        try RimeDirectoryLock.withLock(at: directory) {
          let previous = Int(try String(contentsOf: file, encoding: .utf8))!
          usleep(1_000)
          try Data(String(previous + 1).utf8).write(to: file, options: .atomic)
        }
      }
    }
  }

  private static func crossProcess(_ directory: URL) throws {
    let file = directory.appendingPathComponent("counter")
    try Data("0".utf8).write(to: file)
    let processes = try (0..<6).map { _ in
      let p = Process()
      p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
      p.arguments = ["--lock-probe", directory.path]
      try p.run()
      return p
    }
    let deadline = Date().addingTimeInterval(15)
    while processes.contains(where: \.isRunning), Date() < deadline { usleep(5_000) }
    for p in processes where p.isRunning { p.terminate() }
    for p in processes {
      p.waitUntilExit()
      precondition(p.terminationStatus == 0)
    }
    let final = try String(contentsOf: file, encoding: .utf8)
    precondition(final == "48")
    let lock = directory.appendingPathComponent(RimeDirectoryLock.lockFilename)
    try FileManager.default.removeItem(at: lock)
    try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: file)
    do {
      try RimeDirectoryLock.withLock(at: directory) { () }
      preconditionFailure("Accepted a lock symlink")
    } catch let error as POSIXError { precondition(error.code == .ELOOP) }
  }

  @MainActor static func run(home: URL) async throws {
    let root = home.appendingPathComponent(UUID().uuidString)
    let fm = FileManager.default
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    try crossProcess(root)
    let parent = "app.momonga.inputmethod.Momonga"
    for mask in 0..<8 {
      let ids = [parent, parent + ".Hans", parent + ".Hant"].enumerated().compactMap {
        mask & (1 << $0.offset) == 0 ? nil : $0.element
      }
      let state = RimeConfigManager.installState(ids.contains)
      precondition(state == (mask == 3 || mask == 5 || mask == 7 ? .ready : .installedDisabled))
    }
    for appears in 0...17 {
      for firstSucceeds in [false, true] {
        var calls = 0
        var registration = RimeConfigManager.SourceRegistration()
        for attempt in 0...16 {
          registration.attempt(allowed: attempt == 0 || attempt == 5, known: attempt >= appears) {
            precondition(attempt < appears)
            calls += 1
            return firstSucceeds || calls > 1
          }
        }
        precondition(calls == (appears == 0 ? 0 : (!firstSucceeds && appears > 5 ? 2 : 1)))
      }
    }
    let dest = root.appendingPathComponent("target.app")
    for (version, stopped) in [(0, false), (1, false), (2, true)] {
      let source = root.appendingPathComponent("new\(version).app")
      try fm.createDirectory(at: source, withIntermediateDirectories: false)
      try Data([UInt8(version)]).write(to: source.appendingPathComponent("build"))
      var stops = 0
      do {
        try RimeConfigManager.installBundle(source, at: dest) { stops += 1; return stopped }
        precondition(version != 1)
      } catch let error as POSIXError { precondition(version == 1 && error.code == .EBUSY) }
      let data = try Data(contentsOf: dest.appendingPathComponent("build"))
      precondition(stops == (version == 0 ? 0 : 1))
      precondition(data == Data([version == 2 ? 2 : 0]))
      precondition(fm.fileExists(atPath: source.path) == (version == 1))
    }
    NSApplication.shared.setActivationPolicy(.prohibited)
    precondition(NSRunningApplication.current.processIdentifier == getpid())
    for test in 0...4 {
      let center = NotificationCenter()
      let receipt = DeployReceipt(results: center, terminations: center)
      let pid = test == 3 ? getppid() : getpid()
      let actual = await receipt.send(targetPID: pid, timeoutAfter: test == 4 ? .milliseconds(20) : .seconds(2)) { id in
        let result = Notification.Name("MomongaDeploymentResult")
        center.post(name: result, object: UUID().uuidString, userInfo: ["success": true])
        if test == 2 || test == 3 {
          center.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil,
                      userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current])
        }
        if test != 4 {
          center.post(name: result, object: id, userInfo: ["success": test != 1])
          center.post(name: result, object: id, userInfo: ["success": test == 1])
        }
      }
      precondition(actual == (test == 0 || test == 3), "Deployment reply \(test)")
      precondition(receipt.reply == nil && receipt.timeout == nil && receipt.observer == nil && receipt.termObserver == nil)
    }
    print("Deployment: cross-process locks, registration retries, replacement and receipt ownership passed")
  }
}
