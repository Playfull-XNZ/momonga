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
  private var playback: Task<Void, Never>?
  private var escapeMonitor: Any?

  func trigger(reduceMotion: Bool) {
    guard playback == nil else { return }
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

      let golden = MomongaBattle.drawGolden()
      let start = ContinuousClock.now
      let first = MomongaBattle.frames.lowerBound
      var hit = false
      // Drive playback from elapsed time so a late frame never queues up extra work.
      while !Task.isCancelled, self != nil {
        let index = first + Int((ContinuousClock.now - start) / MomongaBattle.frameDuration)
        guard index < MomongaBattle.end else { break }
        self?.frame = MomongaBrandFrame(at: index, image: battle.image(at: index, golden: golden))
        if !hit && index >= 108 && index <= 110 && window?.isKeyWindow == true {
          hit = true
          NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        let deadline = start + MomongaBattle.frameDuration * (index - first + 1)
        try? await Task.sleep(until: deadline, clock: .continuous)
      }
      if !Task.isCancelled { self?.finish() }
    }
  }

  #if MOMONGA_TESTS
  /// Offscreen renders hold one frame of the battle.
  func testShow(_ frame: MomongaBrandFrame) { self.frame = frame }
  #endif

  func finish() {
    guard let playback else { return }
    playback.cancel()
    self.playback = nil
    if let escapeMonitor {
      NSEvent.removeMonitor(escapeMonitor)
      self.escapeMonitor = nil
    }
    frame = MomongaBrandFrame()
  }

  deinit {
    playback?.cancel()
    if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
  }
}

struct SidebarBrandLockup: View {
  @ObservedObject var cinema: MomongaCinemaController
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    MomongaBrandHeader(frame: cinema.frame) { cinema.trigger(reduceMotion: reduceMotion) }
      .onDisappear { cinema.finish() }
      .onChange(of: reduceMotion) { _, reduced in
        if reduced { cinema.finish() }
      }
  }
}

struct MomongaBrandHeader: View {
  let frame: MomongaBrandFrame
  let play: () -> Void

  var body: some View {
    ZStack(alignment: .topLeading) {
      Text(L("小飞鼠", "Momonga"))
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .frame(height: 18)
        .offset(x: 48, y: 14)
        .opacity(frame.titleOpacity)

      Button(action: play) {
        MomongaLogoShape(rightEyeWink: frame.wink)
          .fill(Color.primary, style: FillStyle(eoFill: true))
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
