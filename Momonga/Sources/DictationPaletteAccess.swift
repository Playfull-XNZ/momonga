import Foundation

/// Turning on the 小飞鼠听写 palette, which lets a dictation started while another input source
/// is selected insert without switching input sources. Only the button in the dictation settings
/// turns it on: macOS then asks once, in System Settings, to allow it. A dictation never asks;
/// without the palette it takes the ordinary path. The installer puts the bundle in place.
enum DictationPaletteAccess {
  enum State: Equatable {
    /// No palette in Input Methods: the input method is not set up yet.
    case notInstalled
    case off
    case on
  }

  /// Why turning it on failed, named for the person.
  enum Failure: Error, Equatable {
    case notInstalled
    case register(Int32)
    case enable(Int32)

    var message: String {
      switch self {
      case .notInstalled:
        return L("未找到“小飞鼠听写”组件。请先完成输入法设置。",
                 "The “小飞鼠听写” component is not installed. Set up the input method first.")
      case .register(let status):
        return L("macOS 未能登记“小飞鼠听写”组件（错误 \(status)）。",
                 "macOS could not register the “小飞鼠听写” component (error \(status)).")
      case .enable(let status):
        return L("macOS 未能启用“小飞鼠听写”（错误 \(status)）。",
                 "macOS could not turn on “小飞鼠听写” (error \(status)).")
      }
    }
  }

  /// The input source catalog, scoped to the palette's own identifier. Tests replace it.
  struct Catalog {
    /// Whether the palette bundle is in Input Methods.
    var installed: () -> Bool
    /// Nil when macOS does not list the palette yet.
    var enabled: () -> Bool?
    var register: () -> Int32
    /// Asks macOS to turn it on. macOS shows its own sheet once.
    var requestEnable: () -> Int32
  }

  static func state(_ catalog: Catalog) -> State {
    guard catalog.installed() else { return .notInstalled }
    return catalog.enabled() == true ? .on : .off
  }

  /// Registers the palette if macOS does not list it, asks once to turn it on and waits for the
  /// person's answer up to `limit`. Returns the state at the end; an unanswered sheet leaves it off.
  @MainActor
  static func enable(_ catalog: Catalog, limit: Duration = .seconds(120), poll: Duration = .milliseconds(500),
                     sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }) async throws -> State {
    guard catalog.installed() else { throw Failure.notInstalled }
    if catalog.enabled() == true { return .on }
    if catalog.enabled() == nil {
      let status = catalog.register()
      guard status == 0 else { throw Failure.register(status) }
      // The catalog lists a fresh registration a little later.
      for _ in 0..<20 where catalog.enabled() == nil { await sleep(.milliseconds(100)) }
    }
    if catalog.enabled() != true {
      let status = catalog.requestEnable()
      guard status == 0 else { throw Failure.enable(status) }
    }
    let clock = ContinuousClock(), deadline = clock.now + limit
    while catalog.enabled() != true && clock.now < deadline && !Task.isCancelled {
      await sleep(poll)
    }
    return state(catalog)
  }
}
