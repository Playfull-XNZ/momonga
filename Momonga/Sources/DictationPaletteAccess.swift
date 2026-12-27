import Combine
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
    /// macOS older than 27.2: the palette is not offered and never requested (V2.1-PAL-39).
    case unsupported
  }

  /// Why turning it on failed, named for the person.
  enum Failure: Error, Equatable {
    case notInstalled
    case register(Int32)
    case enable(Int32)
    case unsupported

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
      case .unsupported:
        return DictationPaletteAccess.unsupportedNote
      }
    }
  }

  /// The input source catalog, scoped to the palette's own identifier. Tests replace it.
  /// Every closure runs on the main thread: HIToolbox's input source calls trap anywhere else
  /// (V2.1-PAL-17, 2.0.26 crashed opening 听写 › 高级).
  struct Catalog {
    /// Whether the palette bundle is in Input Methods.
    var installed: @MainActor () -> Bool
    /// Nil when macOS does not list the palette. The live catalog asks a new process when this one
    /// sees it off (`InputMethodProbe`): this process's copy of the list can be out of date.
    var enabled: @MainActor () async -> Bool?
    var register: @MainActor () -> Int32
    /// Asks macOS to turn it on. macOS shows its own sheet once and returns at once; it sends
    /// nothing when the person clicks Don't Allow or closes the sheet.
    var requestEnable: @MainActor () -> Int32
    /// One line per step for the developer edition's log, area "palette": states, status codes and
    /// counts only. The live catalog writes them to `devLog`.
    var log: @MainActor (String) -> Void = { _ in }
    /// Whether this macOS offers the palette (`PaletteSupport`). Tests replace it.
    var supported: @MainActor () -> Bool = { PaletteSupport.supported() }
  }

  /// The row's note below macOS 27.2.
  static var unsupportedNote: String { L("需要 macOS 27.2 或更高版本。", "Requires macOS 27.2 or later.") }

  /// A state read, in a log line's words.
  static func describe(_ enabled: Bool?) -> String {
    switch enabled { case true?: return "on"; case false?: return "off"; case nil: return "unlisted" }
  }

  /// What a click on the button did.
  enum Outcome: Equatable {
    case on
    /// macOS was asked; its sheet decides. Nothing waits for the answer.
    case asked
  }

  @MainActor static func state(_ catalog: Catalog) async -> State {
    guard catalog.supported() else { return .unsupported }
    guard catalog.installed() else { return .notInstalled }
    return await catalog.enabled() == true ? .on : .off
  }

  /// Registers the palette if macOS does not list it, then asks once to turn it on. Returns as
  /// soon as macOS has the request: a declined sheet can't be told apart from one not answered
  /// yet, so the row never waits for it.
  @MainActor static func enable(_ catalog: Catalog, listing: Duration = .seconds(2), poll: Duration = .milliseconds(100),
                     sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }) async throws -> Outcome {
    // V2.1-PAL-39: nothing is asked of macOS where turning it on doesn't work.
    guard catalog.supported() else {
      catalog.log("enable: unsupported on this macOS")
      throw Failure.unsupported
    }
    let installed = catalog.installed()
    catalog.log("enable: installed \(installed)")
    guard installed else { throw Failure.notInstalled }
    var enabled = await catalog.enabled()
    catalog.log("enable: state \(describe(enabled))")
    if enabled == true { return .on }
    if enabled == nil {
      let status = catalog.register()
      catalog.log("enable: register status \(status)")
      guard status == 0 else { throw Failure.register(status) }
      // The catalog lists a fresh registration a little later.
      let clock = ContinuousClock(), deadline = clock.now + listing
      while enabled == nil && clock.now < deadline && !Task.isCancelled {
        await sleep(poll)
        enabled = await catalog.enabled()
      }
      catalog.log("enable: after registering \(describe(enabled))")
      if enabled == true { return .on }
    }
    let status = catalog.requestEnable()
    catalog.log("enable: TISEnableInputSource status \(status)")
    guard status == 0 else { throw Failure.enable(status) }
    return .asked
  }

  /// Shown when the person comes back to 小飞鼠 after the request and macOS still has it off.
  /// While System Settings stays open after Don't Allow, another request only brings it forward
  /// without the prompt (VM, 2.0.27, 3 of 3); once it is quit the prompt appears again (3 of 3).
  /// No call asks for the prompt, and 小飞鼠 never quits System Settings, so the note says the step
  /// (V2.1-PAL-19).
  static var notAllowed: String { L("“小飞鼠听写”未启用。如在系统设置中点了“不允许”或关闭了提示，请先退出“系统设置”，再点按“启用”。",
                            "“小飞鼠听写” is not on. If you clicked Don’t Allow or closed the prompt, quit System Settings first, then click Turn On.") }

  /// What macOS posts when 允许 turns the palette on: the palette is a non-keyboard source
  /// (kTISCategoryPaletteInputSource). HIToolbox exports kTISNotifyEnabledNonKeyboardInputSourcesChanged
  /// but no SDK header (26.5 to 27.2) declares it, so the name is written out. Seen on macOS
  /// 27.3.1 (VM, 2.1.0 (54), 2 of 2), where the keyboard notice did not come at all. If a macOS
  /// never posts it, the row still looks again when the page appears and when 小飞鼠 becomes
  /// active (V2.1-PAL-42).
  static let paletteSourcesChanged = Notification.Name("com.apple.Carbon.TISNotifyEnabledNonKeyboardInputSourcesChanged")

  /// The notice the settings row listens to, each receipt logged.
  static func sourcesChanged(center: DistributedNotificationCenter = .default(),
                             log: @escaping (String) -> Void) -> AnyPublisher<Notification, Never> {
    notices(named: paletteSourcesChanged, center: center, log: log)
  }

  /// A distributed notice, observed with `.deliverImmediately` so it arrives while 小飞鼠 is in
  /// the background (System Settings in front, its 允许 just clicked) instead of being held until
  /// 小飞鼠 is active again. Every receipt is one line of the developer edition's log
  /// (V2.1-PAL-42). The observer lives as long as the subscription.
  static func notices(named name: Notification.Name, center: DistributedNotificationCenter = .default(),
                      log: @escaping (String) -> Void) -> AnyPublisher<Notification, Never> {
    Deferred { () -> AnyPublisher<Notification, Never> in
      let observer = NoticeObserver(name: name, center: center, log: log)
      return observer.received.handleEvents(receiveCancel: { observer.stop() }).eraseToAnyPublisher()
    }.eraseToAnyPublisher()
  }

  final class NoticeObserver: NSObject {
    let received = PassthroughSubject<Notification, Never>()
    private let center: DistributedNotificationCenter
    private let log: (String) -> Void

    init(name: Notification.Name, center: DistributedNotificationCenter, log: @escaping (String) -> Void) {
      self.center = center
      self.log = log
      super.init()
      center.addObserver(self, selector: #selector(receive(_:)), name: name, object: nil,
                         suspensionBehavior: .deliverImmediately)
    }

    @objc private func receive(_ notice: Notification) {
      log("notice received: \(notice.name.rawValue)")
      received.send(notice)
    }

    func stop() { center.removeObserver(self) }
    deinit { center.removeObserver(self) }
  }
}
