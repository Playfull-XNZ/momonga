import AppKit
import ImageIO
import SwiftUI

/// Row-major 102 × 93 pixel cells. Only the part with the opponent has a second set of frames.
struct MomongaBattle {
  static let frames = 13...179
  static let goldenFrames = 34...130
  static let end = 206
  static let frameDuration = Duration.seconds(1.0 / 30)
  private let sheet: CGImage

  static func drawGolden(using draw: (Range<Int>) -> Int = { Int.random(in: $0) }) -> Bool {
    draw(0..<10) == 0
  }

  init?() {
    guard let url = Bundle.main.url(forResource: "MomongaBattle", withExtension: "png"),
          let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let sheet = CGImageSourceCreateImageAtIndex(source, 0, [
            kCGImageSourceShouldCacheImmediately: true
          ] as CFDictionary),
          sheet.width == 3 * 102,
          sheet.height == (Self.frames.count + Self.goldenFrames.count) / 3 * 93 else { return nil }
    self.sheet = sheet
  }

  func image(at frame: Int, golden: Bool) -> CGImage? {
    guard Self.frames.contains(frame) else { return nil }
    let index = golden && Self.goldenFrames.contains(frame)
      ? Self.frames.count + frame - Self.goldenFrames.lowerBound
      : frame - Self.frames.lowerBound
    return sheet.cropping(to: CGRect(x: index % 3 * 102, y: index / 3 * 93, width: 102, height: 93))
  }
}

/// Beating the golden Momonga turns the resting mark gold, until five quick clicks on the title
/// turn it back. The prize stays on this Mac: it lives in UserDefaults, never in the synced
/// settings, where an unknown key stops older versions from syncing.
enum MomongaGoldMark {
  static let defaultsKey = "goldenMomongaBeaten"
  /// The golden Momonga takes the hit here, the moment the haptic marks.
  static let hitFrame = 108

  static func unlocks(golden: Bool, reached frame: Int) -> Bool {
    golden && frame >= hitFrame
  }
}

/// The grass and final sparkle reveal the live sidebar, including its current language and appearance.
struct MomongaBrandFrame {
  /// The mark at rest: 24 pt wide, centred on the title's line.
  static let restingLogo = logoRect(centerX: 28, centerY: 23, width: 24)
  /// The battle keeps its crisp two points a pixel, so it is wider than the sidebar. The sidebar
  /// shows it from 4 pt in, where every character fits (sprite pixels 2–87); only sky and grass
  /// are cut.
  static let scene = CGRect(x: -4, y: 0, width: 204, height: 186)
  var image: CGImage?
  var height: CGFloat = 50
  var logo = Self.restingLogo
  var titleOpacity = 1.0
  var wink: CGFloat = 0

  static func logoRect(centerX: CGFloat, centerY: CGFloat, width: CGFloat) -> CGRect {
    let height = width / MomongaLogoShape.aspect
    return CGRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
  }

  init(at frame: Int = 0, image: CGImage? = nil) {
    self.image = image
    func progress(_ start: Int, _ end: Int) -> CGFloat {
      min(1, max(0, CGFloat(frame - start) / CGFloat(end - start)))
    }
    func smooth(_ start: Int, _ end: Int) -> CGFloat {
      let t = progress(start, end)
      return t * t * (3 - 2 * t)
    }
    let close = smooth(185, 200)
    height += 2 * (68 * smooth(13, 25) * (1 - close)).rounded()
    if frame >= 166 { titleOpacity = smooth(197, 204) }
    guard frame >= 175 && frame < MomongaBattle.end else { return }

    let bounce = sin(.pi * progress(200, 206))
    // From the middle of the battle to the resting mark beside the title.
    let width = 100 - 76 * close + 50 * pow(1 - progress(175, 184), 3) - 2 * bounce
    let x = Self.scene.midX - (Self.scene.midX - 28) * close
    let y = 93 - 70 * close - 10 * sin(.pi * close) + 1.5 * bounce - 4 * pow(1 - progress(175, 182), 3)
    logo = Self.logoRect(centerX: x, centerY: y, width: width)
  }
}

@MainActor
final class MomongaCinemaController: ObservableObject {
  @Published private(set) var frame = MomongaBrandFrame()
  /// Gold from the moment the golden Momonga takes the hit, until the title's hidden clicks.
  @Published private(set) var gold: Bool
  /// When the gold mark's highlight sets off, while it is due or crossing.
  @Published private(set) var shineStart: Date?
  static let shineDuration: TimeInterval = 0.6
  /// Five clicks on the title, each within this of the last, turn the gold back to plain.
  static let titleClickGap: TimeInterval = 1.5
  private let defaults: UserDefaults
  private let drawGolden: () -> Bool
  private let frameDuration: Duration
  private let reduceMotion: () -> Bool
  private var playback: Task<Void, Never>?
  private var shineEnd: Task<Void, Never>?
  private var escapeMonitor: Any?
  private var revealPending = false
  private var titleClicks = (count: 0, last: TimeInterval(0))

  init(defaults: UserDefaults = .standard,
       drawGolden: @escaping () -> Bool = { MomongaBattle.drawGolden() },
       frameDuration: Duration = MomongaBattle.frameDuration,
       reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }) {
    self.defaults = defaults
    self.drawGolden = drawGolden
    self.frameDuration = frameDuration
    self.reduceMotion = reduceMotion
    gold = defaults.bool(forKey: MomongaGoldMark.defaultsKey)
  }

  var isPlaying: Bool { playback != nil }

  func trigger(reduceMotion: Bool) {
    guard playback == nil else { return }
    endShine()
    let window = NSApp.keyWindow
    if let window {
      escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
        guard let self, let window, event.window === window, event.keyCode == 53,
              window.attachedSheet == nil else { return event }
        self.finish()
        return nil
      }
      NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    playback = Task { [weak self, weak window] in
      // Decode on demand, off the main thread. The sheet lives only for this playback.
      let battle = reduceMotion ? nil : await Task.detached(priority: .userInitiated) { MomongaBattle() }.value
      guard !Task.isCancelled else { return }
      guard let battle else {
        self?.frame.wink = 1
        try? await Task.sleep(for: .milliseconds(220))
        if !Task.isCancelled { self?.finish() }
        return
      }

      guard let golden = self?.drawGolden(), let duration = self?.frameDuration else { return }
      let start = ContinuousClock.now
      let first = MomongaBattle.frames.lowerBound
      let hitFrames = MomongaGoldMark.hitFrame...MomongaGoldMark.hitFrame + 2
      var hit = false
      // Drive playback from elapsed time so a late frame never queues up extra work.
      while !Task.isCancelled, self != nil {
        let index = first + Int((ContinuousClock.now - start) / duration)
        guard index < MomongaBattle.end else { break }
        self?.frame = MomongaBrandFrame(at: index, image: battle.image(at: index, golden: golden))
        // The sprite still covers the mark here; the final sparkle reveals it gold.
        if MomongaGoldMark.unlocks(golden: golden, reached: index) { self?.unlockGold() }
        if !hit && hitFrames.contains(index) && window?.isKeyWindow == true {
          hit = true
          NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        let deadline = start + duration * (index - first + 1)
        try? await Task.sleep(until: deadline, clock: .continuous)
      }
      if !Task.isCancelled { self?.finish() }
    }
  }

  #if MOMONGA_TESTS
  /// Offscreen renders hold one frame of the battle.
  func testShow(_ frame: MomongaBrandFrame) { self.frame = frame }
  /// Offscreen renders show the gold mark without winning it on the Mac that renders.
  func testGild() { gold = true }
  #endif

  /// Ends the battle and shows the mark at rest. A first golden win then shines the new gold.
  func finish() {
    guard let playback else { return }
    playback.cancel()
    self.playback = nil
    if let escapeMonitor {
      NSEvent.removeMonitor(escapeMonitor)
      self.escapeMonitor = nil
    }
    frame = MomongaBrandFrame()
    if revealPending {
      revealPending = false
      shine(after: 0.1)
    }
  }

  /// The window is going away, or motion is now reduced: end the battle and any shine, quietly.
  func stop() {
    revealPending = false
    finish()
    endShine()
  }

  /// Sweeps one highlight across the gold mark, once. Not during a battle, and not when motion
  /// is reduced.
  func shine(after delay: TimeInterval = 0) {
    guard gold, playback == nil, !reduceMotion() else { return }
    let start = Date(timeIntervalSinceNow: delay)
    shineStart = start
    shineEnd?.cancel()
    shineEnd = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay + Self.shineDuration))
      guard !Task.isCancelled, self?.shineStart == start else { return }
      self?.shineStart = nil
    }
  }

  /// How far the highlight has crossed at `date`, or nil when none is crossing.
  func shineProgress(at date: Date) -> CGFloat? {
    shineStart.flatMap { Self.shineProgress(elapsed: date.timeIntervalSince($0)) }
  }

  /// Eased in and out, so the highlight snaps across the middle of the mark.
  static func shineProgress(elapsed: TimeInterval) -> CGFloat? {
    let t = elapsed / shineDuration
    guard (0...1).contains(t) else { return nil }
    return CGFloat(t * t * (3 - 2 * t))
  }

  /// A hidden way back to the plain mark, counted silently. Only gold changes; winning the golden
  /// battle again brings the gold back.
  func clickTitle(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    guard gold, playback == nil else { return }
    let inRow = titleClicks.count > 0 && time - titleClicks.last <= Self.titleClickGap
    titleClicks = (inRow ? titleClicks.count + 1 : 1, time)
    guard titleClicks.count == 5 else { return }
    titleClicks.count = 0
    endShine()
    gold = false
    defaults.set(false, forKey: MomongaGoldMark.defaultsKey)
  }

  private func endShine() {
    shineEnd?.cancel()
    shineEnd = nil
    if shineStart != nil { shineStart = nil }
  }

  private func unlockGold() {
    guard !gold else { return }
    gold = true
    revealPending = true
    defaults.set(true, forKey: MomongaGoldMark.defaultsKey)
  }

  deinit {
    playback?.cancel()
    shineEnd?.cancel()
    if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
  }
}

struct SidebarBrandLockup: View {
  @ObservedObject var cinema: MomongaCinemaController
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    // Follows the display only while the gold mark's highlight is due or crossing.
    TimelineView(.animation(paused: cinema.shineStart == nil)) { timeline in
      MomongaBrandHeader(frame: cinema.frame, gold: cinema.gold, shine: cinema.shineProgress(at: timeline.date),
                         play: { cinema.trigger(reduceMotion: reduceMotion) }, clickTitle: { cinema.clickTitle() })
    }
    .onDisappear { cinema.stop() }
    .onChange(of: reduceMotion) { _, reduced in
      if reduced { cinema.stop() }
    }
  }
}

struct MomongaBrandHeader: View {
  let frame: MomongaBrandFrame
  var gold = false
  /// How far the gold mark's highlight has crossed, from 0 to 1, while it does.
  var shine: CGFloat? = nil
  let play: () -> Void
  var clickTitle: () -> Void = {}

  var body: some View {
    ZStack(alignment: .topLeading) {
      HStack(spacing: 6) {
        Text(L("小飞鼠", "Momonga"))
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
        if DeveloperArchive.shared.edition == .developer { DeveloperTag().fixedSize() }
      }
        .frame(height: 18)
        // Takes clicks without looking or reading as if it does: VoiceOver keeps plain text.
        .overlay {
          Color.clear
            .contentShape(Rectangle())
            .onTapGesture(perform: clickTitle)
            .accessibilityHidden(true)
        }
        .offset(x: 48, y: 14)
        .opacity(frame.titleOpacity)

      Button(action: play) {
        MomongaBrandMark(wink: frame.wink, gold: gold, shine: shine)
          .frame(width: frame.logo.width, height: frame.logo.height)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .focusable(false)
      .accessibilityLabel(L("播放小飞鼠动画", "Play Momonga animation"))
      .offset(x: frame.logo.minX, y: frame.logo.minY)

      if let image = frame.image {
        Image(decorative: image, scale: 1)
          .resizable()
          .interpolation(.none)
          .antialiased(false)
          .frame(width: MomongaBrandFrame.scene.width, height: MomongaBrandFrame.scene.height)
          .offset(x: MomongaBrandFrame.scene.minX)
      }
    }
    .frame(width: Metrics.sidebarWidth, height: frame.height, alignment: .topLeading)
    .clipped()
    .transaction { $0.animation = nil }
  }
}

/// The sidebar's mark: the primary colour, or cartoon gold once the golden Momonga is beaten.
struct MomongaBrandMark: View {
  var wink: CGFloat = 0
  var gold = false
  /// How far the highlight has crossed the gold, from 0 to 1, while it does.
  var shine: CGFloat? = nil
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    let shape = MomongaLogoShape(rightEyeWink: wink)
    let features = FillStyle(eoFill: true)
    if gold {
      let dark = colorScheme == .dark
      ZStack {
        // Pale where the light catches the edges that face the top left, gold where the mark,
        // moved a little down and right, still covers.
        ZStack {
          MomongaLogoShape(includeFeatures: false).fill(dark ? Self.darkRim : Self.lightRim)
          MomongaRimCover().fill(dark ? Self.darkGold : Self.lightGold)
        }
        .clipShape(shape, style: features)
        if let shine {
          MomongaShine(progress: shine)
            .fill(Self.highlight)
            .clipShape(shape, style: features)
        }
        // A cartoon outline keeps the gold and its highlight apart from a light sidebar.
        if !dark {
          shape.stroke(Self.outline, lineWidth: 0.6)
        }
      }
    } else {
      shape.fill(Color.primary, style: features)
    }
  }

  // Cartoon gold: one flat tone and a pale line where the light catches the edges. A touch
  // lighter on a dark sidebar.
  private static let lightGold = srgb(0xFFBF24)
  private static let darkGold = srgb(0xFFC633)
  private static let lightRim = srgb(0xFFF0B8)
  private static let darkRim = srgb(0xFFF3C8)
  private static let highlight = srgb(0xFFFCEB)
  private static let outline = srgb(0x9A5A04).opacity(0.85)

  private static func srgb(_ hex: UInt32) -> Color {
    Color(.sRGB, red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255,
          blue: Double(hex & 255) / 255)
  }
}

/// The gold mark's outline moved a little down and right. Drawn in gold over a pale copy, it
/// leaves pale only along the edges that face the top left.
struct MomongaRimCover: Shape {
  func path(in rect: CGRect) -> Path {
    let depth = rect.width * 0.035
    return MomongaLogoShape(includeFeatures: false).path(in: rect).offsetBy(dx: depth, dy: depth)
  }
}

/// A cartoon highlight: two hard-edged bands leaning right, the thick one leading, that cross
/// their frame from left to right as progress goes from 0 to 1.
struct MomongaShine: Shape {
  var progress: CGFloat

  func path(in rect: CGRect) -> Path {
    let thin = rect.width * 0.08, gap = rect.width * 0.08, thick = rect.width * 0.2
    let lean = rect.height * 0.55
    let group = thin + gap + thick
    // From wholly left of the frame to wholly right of it.
    let x = rect.minX - group - lean + (rect.width + group + lean) * progress
    var path = Path()
    for (offset, width) in [(0, thin), (thin + gap, thick)] {
      let left = x + offset
      path.move(to: CGPoint(x: left, y: rect.maxY))
      path.addLine(to: CGPoint(x: left + lean, y: rect.minY))
      path.addLine(to: CGPoint(x: left + lean + width, y: rect.minY))
      path.addLine(to: CGPoint(x: left + width, y: rect.maxY))
      path.closeSubpath()
    }
    return path
  }
}

/// A small, quiet mark beside the sidebar title in the developer edition.
struct DeveloperTag: View {
  var body: some View {
    Text(L("开发者版", "Dev"))
      .font(.system(size: 10, weight: .medium))
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .padding(.horizontal, 5)
      .padding(.vertical, 1.5)
      .background(Color.fillMedium, in: Capsule())
  }
}
