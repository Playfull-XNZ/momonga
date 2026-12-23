import AppKit
import SwiftUI

// MARK: - State

enum HUDVisualState: Equatable {
  case hidden
  case recording(partialText: String, isHandsFreeLocked: Bool, startedAt: Date)
  case polishing(label: String?)
  case delivered(id: UUID, text: String)
  case fallback(id: UUID, text: String, title: String, hint: String?, isError: Bool, canRetryInsert: Bool, alreadyCopied: Bool)
  /// Only the line above the pill, after the pill has gone: why a recording stopped by itself.
  case notice

  var reusesScreen: Bool {
    if case .recording = self { return false }
    return true
  }
}

enum HUDMetrics {
  static let canvas = CGSize(width: 520, height: 270)
  /// Transparent margin under the pill so the glass shadow is never clipped.
  static let bottomInset: CGFloat = 24
  /// Pill bottom edge above the Dock / screen edge.
  static let screenGap: CGFloat = 28

  static let pillHeight: CGFloat = 36
  static let idleWidth: CGFloat = 88
  static let maxPillWidth: CGFloat = 440

  static let barCount = 7
  static let barWidth: CGFloat = 3
  static let barGap: CGFloat = 3
  static let barMaxHeight: CGFloat = 18
  static var waveWidth: CGFloat { CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barGap }
  static let textGap: CGFloat = 10
  static let textPadding: CGFloat = 16
  static var maxTextWidth: CGFloat { maxPillWidth - waveWidth - textGap - textPadding * 2 }

  static let cardWidth: CGFloat = 384
  /// How far the shadow reaches past a card (radius 10, 4 down) and past the pill (radius 14,
  /// 6 down). While the bubble takes clicks its window covers only this much around them.
  static let cardShadow = NSEdgeInsets(top: 6, left: 10, bottom: 14, right: 10)
  static let pillShadow = NSEdgeInsets(top: 8, left: 14, bottom: 20, right: 14)
  // Keep the edges of a multiline card clear of its controls.
  static func cardRadius(_ appearance: CandidateAppearance) -> CGFloat {
    appearance.cornerRadius(for: 40)
  }
}

@MainActor
final class HUDViewModel: ObservableObject {
  @Published fileprivate(set) var appearance = CandidateAppearance()
  @Published var state: HUDVisualState = .hidden
  @Published var isPresented = false
  /// A short line above the pill, such as which microphone stands in for the chosen one.
  @Published var notice: String?
  /// When the recording began counting against its limit, and when it reaches it. The line above
  /// the pill counts down the last minute.
  @Published var recordingWindow: DateInterval?
  var fallbackCardSize: CGSize = .zero {
    didSet { if fallbackCardSize != oldValue { onLayoutChange?() } }
  }
  /// The notice line's size while it shows above the delivered pill.
  var noticeSize: CGSize = .zero {
    didSet { if noticeSize != oldValue { onLayoutChange?() } }
  }
  var onLayoutChange: (() -> Void)?
  let wave = WaveformModel()

  var onCopyDelivered: ((String) -> Bool)?
  func copyDelivered(id: UUID) -> Bool {
    guard isPresented, case .delivered(let current, let text) = state, current == id else { return false }
    return onCopyDelivered?(text) ?? false
  }

  @discardableResult
  func copyFallback(id: UUID) -> Bool {
    guard case .fallback(let current, let text, _, _, false, _, _) = state, current == id else { return false }
    return onCopyFallback?(text, id) ?? false
  }

  var onCopyFallback: ((String, UUID) -> Bool)?
  enum FallbackAction: CaseIterable { case retry, history, dismiss }
  var onFallbackAction: ((FallbackAction, UUID) -> Void)?

  /// The failure card that opens the setting that fixes it when clicked. Other failure cards let clicks through.
  var clickableError: UUID?
  var onErrorClick: ((UUID) -> Void)?
  /// The card whose recording was kept, with 「再试一次」.
  @Published var retriesRecognition: UUID?
}

extension HUDViewModel {
  /// The card or pill that takes clicks, in the bubble's canvas (origin at the bottom left), and
  /// its corner radius. Nil while every click goes through. Before a card is measured, a guess.
  func clickableCard(in bounds: CGSize) -> (rect: CGRect, radius: CGFloat)? {
    let measured = fallbackCardSize
    let cardW, cardH, radius: CGFloat
    switch state {
    case .delivered:
      guard measured.width > 0 else { return nil }
      cardW = min(measured.width, HUDMetrics.maxPillWidth)
      cardH = HUDMetrics.pillHeight
      radius = appearance.cornerRadius(for: cardH)
    case .fallback(let id, _, _, _, let isError, _, _)
      where !isError || id == clickableError || id == retriesRecognition:
      cardW = measured.width > 0 ? min(measured.width, HUDMetrics.cardWidth) : HUDMetrics.cardWidth
      let maxH = max(84, bounds.height - HUDMetrics.bottomInset)
      cardH = measured.height > 0 ? min(measured.height, maxH) : 120
      radius = HUDMetrics.cardRadius(appearance)
    default: return nil
    }
    let rect = CGRect(x: (bounds.width - cardW) * 0.5, y: HUDMetrics.bottomInset, width: cardW, height: cardH)
    return (rect, radius)
  }

  /// What the window must cover while the bubble takes clicks: the measured card or pill, a
  /// notice above the pill, and their shadows. Nil until measured, or when nothing takes clicks.
  func clickWindow(in bounds: CGSize) -> CGRect? {
    guard fallbackCardSize.width > 0, let card = clickableCard(in: bounds)?.rect else { return nil }
    let isPill = if case .delivered = state { true } else { false }
    var visible = card
    if isPill, notice != nil, noticeSize.width > 0 {
      // The notice sits 8 pt above the pill, centred.
      visible = visible.union(CGRect(x: (bounds.width - noticeSize.width) * 0.5, y: card.maxY + 8,
                                     width: noticeSize.width, height: noticeSize.height))
    }
    let shadow = isPill ? HUDMetrics.pillShadow : HUDMetrics.cardShadow
    let area = CGRect(x: visible.minX - shadow.left, y: visible.minY - shadow.bottom,
                      width: visible.width + shadow.left + shadow.right,
                      height: visible.height + shadow.top + shadow.bottom)
    return area.intersection(CGRect(origin: .zero, size: bounds)).integral
  }
}

// MARK: - Waveform model (display-synced, frame-rate independent smoothing)

final class WaveformModel {
  /// Latest RMS level from the recorder, already normalised to 0…1.
  var inputLevel: Float = 0

  private var level: CGFloat = 0
  private var bars = [CGFloat](repeating: 0, count: HUDMetrics.barCount)
  private var lastTime: TimeInterval?
  private let envelope: [CGFloat] = [0.48, 0.72, 0.92, 1.0, 0.9, 0.7, 0.5]
  private let freqs: [Double] = [5.1, 6.7, 4.3, 7.9, 5.6, 6.2, 4.8]
  private let phases: [Double] = [0.0, 1.7, 3.1, 0.6, 2.4, 4.2, 5.3]

  func reset() {
    level = 0
    inputLevel = 0
    lastTime = nil
    bars = [CGFloat](repeating: 0, count: HUDMetrics.barCount)
  }

  /// Returns normalised bar heights (0…1) for the given display time.
  func sample(at time: TimeInterval) -> [CGFloat] {
    let dt = min(0.1, max(0, time - (lastTime ?? time)))
    lastTime = time
    let target = pow(CGFloat(max(0, min(1, inputLevel))), 0.62)
    let rate: CGFloat = target > level ? 22 : 6
    level += (target - level) * (1 - exp(-rate * CGFloat(dt)))

    for i in 0..<bars.count {
      let organic = 0.5 + 0.5 * sin(time * freqs[i] + phases[i]) * cos(time * freqs[i] * 0.37 + phases[i] * 0.5)
      let speech = level * envelope[i] * (0.38 + 0.62 * CGFloat(organic))
      let idle = 0.16 + 0.05 * CGFloat(0.5 + 0.5 * sin(time * 2.2 + Double(i) * 0.55))
      let goal = max(idle, speech)
      let k: CGFloat = goal > bars[i] ? 26 : 9
      bars[i] += (goal - bars[i]) * (1 - exp(-k * CGFloat(dt)))
    }
    return bars
  }
}

// MARK: - Panel

/// Shows the dictation bubble. Each time the bubble appears it gets a new window, kept through
/// every state while the bubble shows and closed once it has gone. A window kept between bubbles
/// can lose its place over a full-screen app after the displays change, and then never shows.
@MainActor
final class DictationHUDPanel {
  let viewModel = HUDViewModel()
  /// The window of the bubble now showing, or nil between bubbles.
  private(set) var window: NSPanel?
  /// Whether clicks go through the bubble to the app underneath. Its window takes clicks only
  /// while this is false and the window covers no more than the card (`fitWindow`).
  private(set) var ignoresMouseEvents = true {
    didSet { fitWindow(shrink: false) }
  }
  /// Where the bubble's 520 x 270 canvas is on screen. Transparent pixels of a window that takes
  /// clicks still take them, so while the bubble does, its window covers only the card and its
  /// shadow, and the canvas is drawn at the same place inside it.
  private var canvasFrame = NSRect(origin: .zero, size: HUDMetrics.canvas)
  private weak var host: NSView?
  /// State animations under way; the window shrinks to the card only once they have ended.
  private var settling = 0
  var isVisible: Bool { shownWindow != nil }

  private let newWindow: @MainActor () -> NSPanel
  private var generation = 0
  private var noticeID = UUID()
  /// The notice says why a recording stopped by itself, so it stays after the text goes in.
  private var noticeOutlasts = false

  /// `newWindow` makes an empty bubble window. Tests pass one that keeps it transparent.
  init(newWindow: @escaping @MainActor () -> NSPanel = DictationHUDPanel.makeWindow) {
    self.newWindow = newWindow
    viewModel.onLayoutChange = { [weak self] in
      guard let self else { return }
      self.fitWindow(shrink: self.settling == 0)
    }
  }

  /// An empty bubble window: borderless, over every Space and full-screen app, never key or main.
  static func makeWindow() -> NSPanel { HUDWindow() }

  func applyAppearance(_ appearance: CandidateAppearance) {
    guard viewModel.appearance != appearance else { return }
    if viewModel.appearance.mode != appearance.mode {
      window?.appearance = appearance.nsAppearance
    }
    viewModel.appearance = appearance
  }

  func showRecording(
    partialText: String = "",
    isHandsFreeLocked: Bool = false,
    startedAt: Date = Date(),
    placement: HUDScreenPlacement = .mouseScreen
  ) {
    ignoresMouseEvents = true
    viewModel.wave.reset()
    // Why the last recording stopped no longer applies to this one.
    if noticeOutlasts { clearNotice() }
    present(.recording(partialText: partialText, isHandsFreeLocked: isHandsFreeLocked, startedAt: startedAt), placement: placement)
  }

  func showRecordingWindow(_ window: DateInterval?) {
    if viewModel.recordingWindow != window { viewModel.recordingWindow = window }
  }

  func updateRecording(partialText: String? = nil, isHandsFreeLocked: Bool? = nil) {
    guard case .recording(let curText, let curLocked, let startedAt) = viewModel.state else { return }
    let next = HUDVisualState.recording(
      partialText: partialText ?? curText,
      isHandsFreeLocked: isHandsFreeLocked ?? curLocked,
      startedAt: startedAt
    )
    if next != viewModel.state { viewModel.state = next }
  }

  /// Shows `text` above the pill for a few seconds. A notice that `outlasts` the pill stays for
  /// its seconds on its own once the text has gone in (see `hide(keepingNotice:)`).
  func showNotice(_ text: String, seconds: TimeInterval = 4, outlasting: Bool = false) {
    let id = UUID()
    noticeID = id
    noticeOutlasts = outlasting
    viewModel.notice = text
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
      guard let self, self.noticeID == id else { return }
      if case .notice = self.viewModel.state { self.hide() } else { self.clearNotice() }
    }
  }

  private func clearNotice() {
    noticeID = UUID()
    noticeOutlasts = false
    viewModel.notice = nil
  }

  func updateAudioLevel(_ level: Float) {
    viewModel.wave.inputLevel = level
  }

  func showPolishing(label: String? = nil, placement: HUDScreenPlacement = .mouseScreen) {
    ignoresMouseEvents = true
    present(.polishing(label: label), placement: placement)
  }

  /// Changes the label of the bubble that is working, such as how far a new try has come.
  func updatePolishing(label: String?) {
    guard case .polishing(let current) = viewModel.state, current != label else { return }
    viewModel.state = .polishing(label: label)
  }

  func showDelivered(_ text: String, placement: HUDScreenPlacement) {
    ignoresMouseEvents = false
    viewModel.fallbackCardSize = .zero
    present(.delivered(id: UUID(), text: text), placement: placement)
    dismissAfter(5)
  }

  @discardableResult
  func showFallback(
    text: String,
    title: String? = nil,
    hint: String? = nil,
    isError: Bool = false,
    clickable: Bool = false,
    canRetryInsert: Bool = false,
    retriesRecognition: Bool = false,
    alreadyCopied: Bool = false,
    placement: HUDScreenPlacement = .mouseScreen,
    autoDismissSeconds: TimeInterval? = nil
  ) -> UUID {
    ignoresMouseEvents = isError && !clickable && !retriesRecognition
    viewModel.fallbackCardSize = .zero
    let fallbackID = UUID()
    viewModel.clickableError = isError && clickable ? fallbackID : nil
    viewModel.retriesRecognition = retriesRecognition ? fallbackID : nil
    let effectiveTitle = title ?? (isError ? L("听写未完成", "Dictation Failed") : L("未能自动填入", "Unable to Insert"))
    present(
      .fallback(
        id: fallbackID,
        text: text,
        title: effectiveTitle,
        hint: hint,
        isError: isError,
        canRetryInsert: canRetryInsert,
        alreadyCopied: alreadyCopied
      ),
      placement: placement
    )
    if let delay = autoDismissSeconds ?? (isError ? 4.5 : nil) { dismissAfter(delay) }
    return fallbackID
  }

  private func dismissAfter(_ delay: TimeInterval) {
    let token = generation
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, self.generation == token else { return }
      self.hide()
    }
  }

  func hideIfFallback(id: UUID) {
    guard case .fallback(let currentID, _, _, _, _, _, _) = viewModel.state, currentID == id else { return }
    hide()
  }

  /// Success path: a near-instant, silent exit. The window closes once the bubble has faded.
  /// With `keepingNotice`, a notice that outlasts the pill stays on its own until its time is up.
  func hide(keepingNotice: Bool = false) {
    if keepingNotice, noticeOutlasts, viewModel.notice != nil, viewModel.isPresented, viewModel.state != .hidden {
      generation += 1
      ignoresMouseEvents = true
      viewModel.fallbackCardSize = .zero
      if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        viewModel.state = .notice
      } else {
        withAnimation(.easeOut(duration: 0.14)) { viewModel.state = .notice }
      }
      return
    }
    generation += 1
    let token = generation
    ignoresMouseEvents = true
    viewModel.fallbackCardSize = .zero
    viewModel.recordingWindow = nil
    clearNotice()
    guard isVisible else {
      closeWindow()
      viewModel.state = .hidden
      viewModel.isPresented = false
      return
    }
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      viewModel.isPresented = false
      closeWindow()
      viewModel.state = .hidden
      return
    }
    withAnimation(.easeOut(duration: 0.14)) {
      viewModel.isPresented = false
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
      guard let self, self.generation == token else { return }
      self.closeWindow()
      self.viewModel.state = .hidden
    }
  }

  #if MOMONGA_TESTS
  /// Sets the bubble's state at once and never orders its window in.
  var testOffscreen = false
  #endif

  private func present(_ state: HUDVisualState, placement: HUDScreenPlacement) {
    generation += 1
    #if MOMONGA_TESTS
    if testOffscreen {
      viewModel.state = state
      viewModel.isPresented = true
      if shownWindow == nil { openWindow() }
      fitWindow(shrink: true)
      return
    }
    #endif
    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    // A new recording can start on a different display before the previous result expires.
    if isVisible && viewModel.isPresented && state.reusesScreen {
      if reduceMotion {
        viewModel.state = state
        fitWindow(shrink: true)
      } else {
        settle(.spring(response: 0.36, dampingFraction: 0.84)) { self.viewModel.state = state }
      }
      return
    }
    var t = Transaction()
    t.disablesAnimations = true
    withTransaction(t) {
      viewModel.state = state
      viewModel.isPresented = reduceMotion
    }
    // A bubble on screen, even one fading out, keeps its window. Otherwise the bubble gets a new one.
    let window = shownWindow ?? openWindow()
    guard positionOnScreen(window, placement: placement) else {
      viewModel.state = .hidden
      closeWindow()
      return
    }
    window.orderFrontRegardless()
    guard !reduceMotion else {
      fitWindow(shrink: true)
      return
    }
    let token = generation
    DispatchQueue.main.async { [weak self] in
      guard let self, self.generation == token else { return }
      self.settle(.spring(response: 0.32, dampingFraction: 0.78)) { self.viewModel.isPresented = true }
    }
  }

  /// Runs a state animation. While it runs the window may grow but not shrink, so nothing that
  /// is still moving or fading is cut off. It shrinks once the animation is logically complete:
  /// what is left of a spring then is well under a point, inside the shadow margin, and the
  /// card takes clicks about 0.3 s sooner than after the spring fully settles.
  private func settle(_ animation: Animation, _ body: () -> Void) {
    settling += 1
    let animated = window
    withAnimation(animation, completionCriteria: .logicallyComplete, body) { [weak self] in
      guard let self, self.window === animated else { return }
      self.settling -= 1
      self.fitWindow(shrink: self.settling == 0)
    }
  }

  /// Keeps the window to the card while the bubble takes clicks, and to the canvas otherwise.
  /// Without `shrink` it only grows. The canvas stays where it is on screen either way.
  private func fitWindow(shrink: Bool) {
    guard let window else { return }
    var wanted = canvasFrame
    var clickable = false
    if !ignoresMouseEvents, viewModel.isPresented, let area = viewModel.clickWindow(in: HUDMetrics.canvas) {
      wanted = area.offsetBy(dx: canvasFrame.minX, dy: canvasFrame.minY)
      clickable = true
    }
    let target = shrink ? wanted : window.frame.union(wanted)
    if target != window.frame { place(window, frame: target) }
    // Before the card is measured, and while it still moves, clicks go through.
    let ignores = !(clickable && window.frame == wanted)
    if window.ignoresMouseEvents != ignores { window.ignoresMouseEvents = ignores }
  }

  private func place(_ window: NSWindow, frame: NSRect) {
    host?.setFrameOrigin(NSPoint(x: canvasFrame.minX - frame.minX, y: canvasFrame.minY - frame.minY))
    window.setFrame(frame, display: true)
  }

  /// The window while it is ordered in, including during the fade after `hide`.
  private var shownWindow: NSPanel? {
    guard let window, window.isVisible else { return nil }
    return window
  }

  /// Gives the bubble a new window with its content, appearance and mouse handling.
  @discardableResult
  private func openWindow() -> NSPanel {
    closeWindow()
    let window = newWindow()
    let host = HUDHostingView(rootView: DictationHUDView(vm: viewModel), viewModel: viewModel)
    host.sizingOptions = []
    host.frame = NSRect(origin: .zero, size: HUDMetrics.canvas)
    // The canvas sits in a plain view, so the window can cover only part of it.
    let content = NSView(frame: NSRect(origin: .zero, size: HUDMetrics.canvas))
    content.addSubview(host)
    window.contentView = content
    canvasFrame = window.frame
    self.host = host
    // An animation cut off with the previous window must not keep this one from taking clicks.
    settling = 0
    window.appearance = viewModel.appearance.nsAppearance
    window.ignoresMouseEvents = true
    // Lay out the current state now, so the entrance animation starts from it.
    host.layoutSubtreeIfNeeded()
    self.window = window
    return window
  }

  /// Orders the bubble's window out and closes it. The next bubble gets a new one.
  private func closeWindow() {
    guard let window else { return }
    self.window = nil
    window.orderOut(nil)
    window.close()
    // A click in the bubble can be what hid it. Keep the window until that event has finished.
    DispatchQueue.main.async { withExtendedLifetime(window) {} }
  }

  private func positionOnScreen(_ window: NSWindow, placement: HUDScreenPlacement) -> Bool {
    let screen: NSScreen?
    switch placement {
    case .mainScreen:
      screen = NSScreen.screens.first ?? NSScreen.main
    case .mouseScreen:
      let mouse = NSEvent.mouseLocation
      screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
    }
    guard let screen else { return false }
    let vf = screen.visibleFrame
    let origin = NSPoint(
      x: round(vf.midX - HUDMetrics.canvas.width / 2),
      y: round(vf.minY + HUDMetrics.screenGap - HUDMetrics.bottomInset)
    )
    canvasFrame = NSRect(origin: origin, size: HUDMetrics.canvas)
    host?.setFrameOrigin(.zero)
    window.setFrame(canvasFrame, display: false)
    return true
  }
}

/// The bubble's borderless panel. It never takes focus from the app being typed in.
private final class HUDWindow: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init() {
    super.init(
      contentRect: NSRect(origin: .zero, size: HUDMetrics.canvas),
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    isFloatingPanel = true
    becomesKeyOnlyIfNeeded = true
    canHide = false
    level = .statusBar
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    ignoresMouseEvents = true
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    animationBehavior = .none
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
  }
}

/// Lets the card's buttons respond to the first click without activating the app. Outside the
/// card no view of ours takes the click, but that alone doesn't hand it to the app underneath:
/// the window server gives every click inside a window that takes clicks to that window. The
/// panel keeps the window to the card and its shadow for that (`fitWindow`).
private final class HUDHostingView<Content: View>: NSHostingView<Content> {
  private weak var viewModel: HUDViewModel?

  init(rootView: Content, viewModel: HUDViewModel) {
    self.viewModel = viewModel
    super.init(rootView: rootView)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  @available(*, unavailable)
  required init(rootView: Content) {
    fatalError("init(rootView:) has not been implemented")
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var mouseDownCanMoveWindow: Bool { false }

  override func hitTest(_ point: NSPoint) -> NSView? {
    guard let vm = viewModel, vm.isPresented, let card = vm.clickableCard(in: bounds.size) else { return nil }
    // `point` is in the superview's coordinates, and the canvas can sit offset in the window.
    // The card is in unflipped canvas points, so only the offset is removed (this view is flipped).
    let local = NSPoint(x: point.x - frame.minX, y: point.y - frame.minY)
    guard NSBezierPath(roundedRect: card.rect, xRadius: card.radius, yRadius: card.radius).contains(local) else {
      return nil
    }
    return super.hitTest(point)
  }
}
