import Foundation

/// Asks a new process whether 小飞鼠 is enabled.
///
/// macOS gives every process its own copy of the list of input sources and renews it only when a
/// source is really switched on or off. 小飞鼠 can become usable without such a change: macOS keeps
/// it enabled while its bundle is gone, so after an uninstall and a new installation an app that
/// was started in between goes on seeing it as disabled, and 小飞鼠 cannot type in that app's own
/// windows. Registering it again, asking macOS to enable it and posting the system's notification
/// don't help. A new process has the current list.
///
/// The app's own binary is that process. Started with this argument it answers with its exit
/// status and does nothing else.
enum InputMethodProbe {
  static let argument = "--input-method-enabled"
  /// "Yes". Not 0: a second launch while 小飞鼠 is running also ends with 0.
  static let yes: Int32 = 10

  /// The exit status if this process was started to answer.
  static func answer(_ arguments: [String], enabled: () -> Bool = { InputMethodActivation.isEnabled }) -> Int32? {
    guard arguments.count == 2, arguments[1] == argument else { return nil }
    return enabled() ? yes : 1
  }

  /// The same question about the 小飞鼠听写 palette, which can also be unlisted.
  static let paletteArgument = "--dictation-palette-enabled"
  static let paletteOff: Int32 = 11
  static let paletteUnlisted: Int32 = 12

  /// The exit status if this process was started to answer about the palette.
  static func paletteAnswer(_ arguments: [String], enabled: () -> Bool?) -> Int32? {
    guard arguments.count == 2, arguments[1] == paletteArgument else { return nil }
    switch enabled() {
    case true?: return yes
    case false?: return paletteOff
    case nil: return paletteUnlisted
    }
  }

  /// Nil when unlisted. Without an answer, `fallback` (this process's view) stands.
  static func askPalette(_ binary: URL? = Bundle.main.executableURL, limit: TimeInterval = 5,
                         fallback: Bool?, report: (Int32?) -> Void = { _ in }) async -> Bool? {
    let code = await status(binary, paletteArgument, limit: limit)
    report(code)
    switch code {
    case yes?: return true
    case paletteOff?: return false
    case paletteUnlisted?: return nil
    default: return fallback
    }
  }

  /// No if the process cannot be started or takes longer than `limit` seconds.
  static func ask(_ binary: URL? = Bundle.main.executableURL, limit: TimeInterval = 5) async -> Bool {
    await status(binary, argument, limit: limit) == yes
  }

  /// After an uninstall: whether a new process still sees 小飞鼠 and 小飞鼠听写 turned on. This
  /// process's own list is stale. Nil where the process gave no answer (V2.1-PAL-29).
  static func listedNow(_ binary: URL? = Bundle.main.executableURL,
                        limit: TimeInterval = 5) -> (ime: Bool?, palette: Bool?) {
    let ime = statusNow(binary, argument, limit: limit)
    let palette = statusNow(binary, paletteArgument, limit: limit)
    return (ime == yes ? true : ime == 1 ? false : nil,
            palette == yes ? true : palette == paletteOff || palette == paletteUnlisted ? false : nil)
  }

  /// Off the main thread only: waits for the process.
  private static func statusNow(_ binary: URL?, _ argument: String, limit: TimeInterval) -> Int32? {
    guard let binary else { return nil }
    let process = Process()
    process.executableURL = binary
    process.arguments = [argument]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let deadline = Date().addingTimeInterval(limit)
    while process.isRunning && Date() < deadline { usleep(20_000) }
    if process.isRunning {
      process.terminate()
      process.waitUntilExit()
      return nil
    }
    return process.terminationReason == .exit ? process.terminationStatus : nil
  }

  private static func status(_ binary: URL?, _ argument: String, limit: TimeInterval) async -> Int32? {
    guard let binary else { return nil }
    let process = Process()
    process.executableURL = binary
    process.arguments = [argument]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    return await withCheckedContinuation { reply in
      process.terminationHandler = {
        reply.resume(returning: $0.terminationReason == .exit ? $0.terminationStatus : nil)
      }
      do {
        try process.run()
      } catch {
        process.terminationHandler = nil
        reply.resume(returning: nil)
        return
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
        if process.isRunning { process.terminate() }
      }
    }
  }
}
