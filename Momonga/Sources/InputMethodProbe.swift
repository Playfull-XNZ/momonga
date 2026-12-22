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

  /// No if the process cannot be started or takes longer than `limit` seconds.
  static func ask(_ binary: URL? = Bundle.main.executableURL, limit: TimeInterval = 5) async -> Bool {
    guard let binary else { return false }
    let process = Process()
    process.executableURL = binary
    process.arguments = [argument]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    return await withCheckedContinuation { reply in
      process.terminationHandler = {
        reply.resume(returning: $0.terminationReason == .exit && $0.terminationStatus == yes)
      }
      do {
        try process.run()
      } catch {
        process.terminationHandler = nil
        reply.resume(returning: false)
        return
      }
      DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
        if process.isRunning { process.terminate() }
      }
    }
  }
}
