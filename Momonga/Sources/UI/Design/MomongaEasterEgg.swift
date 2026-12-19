import AppKit
import SwiftUI

// MARK: - Playback Controller

@MainActor
final class MomongaCinemaController: ObservableObject {
  enum Mode: Equatable {
    case idle
    case cinema
    case reducedMotion
  }

  static let totalCinemaDuration: TimeInterval = 6.02
  static let reducedMotionDuration: TimeInterval = 0.80

  @Published private(set) var mode: Mode = .idle
  @Published private(set) var startDate: Date = .distantPast

  private var hapticTasks: [Task<Void, Never>] = []
  private var shakeTask: Task<Void, Never>?
  private weak var shakingWindow: NSWindow?
  private var shakeBaseOrigin: NSPoint?
  private var shakeLastWrittenOrigin: NSPoint?
  private var endTask: Task<Void, Never>?
  private var escMonitor: Any?
  private var windowCloseObserver: NSObjectProtocol?

  func trigger(reduceMotion: Bool) {
    if mode == .cinema {
      let current = Date().timeIntervalSince(startDate)
      if current < 5.35 { return }
    }

    cancelScheduledWork()

    if reduceMotion {
      mode = .reducedMotion
      startDate = Date()
      NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
      endTask = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(Self.reducedMotionDuration))
        guard !Task.isCancelled else { return }
        self?.finish()
      }
      return
    }

    mode = .cinema
    startDate = Date()
    installEscapeMonitor()
    installWindowCloseObserver()
    scheduleHaptics()

    endTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(Self.totalCinemaDuration + 0.04))
      guard !Task.isCancelled else { return }
      self?.finish()
    }
  }

  func finish() {
    cancelScheduledWork()
    mode = .idle
  }

  private func scheduleHaptics() {
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)

    let cues: [(Double, NSHapticFeedbackManager.FeedbackPattern)] = [
      (3.14, .levelChange), // Return-key slam
      (3.22, .generic),     // Spring catapult launch
      (3.48, .levelChange), // Lens impact
      (5.44, .alignment),   // Return to resting perch
    ]
    for (delay, pattern) in cues {
      let task = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled, let self, self.mode == .cinema else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
        if abs(delay - 3.48) < 0.01 {
          self.triggerWindowImpactShake()
        }
      }
      hapticTasks.append(task)
    }
  }

  /// Brief damped physical jolt on the main settings NSWindow right when Momonga crashes into the glass.
  private func triggerWindowImpactShake() {
    restoreShakingWindowIfNeeded()
    // Never fight the user if they are currently dragging a window, in fullscreen Space, or have a sheet open.
    guard NSEvent.pressedMouseButtons == 0,
          let win = NSApp.windows.first(where: {
            $0.isVisible && !$0.isSheet && $0.attachedSheet == nil
              && !$0.styleMask.contains(.fullScreen) && $0.level == .normal && $0.frame.width >= 600
          }) else { return }

    let base = win.frame.origin
    shakingWindow = win
    shakeBaseOrigin = base
    shakeLastWrittenOrigin = base

    shakeTask = Task { @MainActor [weak self] in
      let start = Date()
      let duration = 0.36
      while !Task.isCancelled {
        let dt = Date().timeIntervalSince(start)
        if dt >= duration { break }
        guard win.isVisible, !win.styleMask.contains(.fullScreen), win.attachedSheet == nil else {
          self?.clearShakingWindowState()
          return
        }
        let currentOrigin = win.frame.origin
        let expectedOrigin = self?.shakeLastWrittenOrigin ?? base
        if !Self.canMove(currentOrigin, expected: expectedOrigin, buttons: NSEvent.pressedMouseButtons) {
          self?.clearShakingWindowState()
          return
        }
        let decay = exp(-dt * 13.5)
        let dx = round(decay * sin(dt * 72.0) * 8.5)
        let dy = round(decay * cos(dt * 58.0) * 5.5)
        win.setFrameOrigin(NSPoint(x: base.x + dx, y: base.y + dy))
        self?.shakeLastWrittenOrigin = win.frame.origin
        try? await Task.sleep(for: .milliseconds(8))
      }
      guard !Task.isCancelled else { return }
      self?.restoreShakingWindowIfNeeded()
    }
  }

  static func canMove(_ origin: NSPoint, expected: NSPoint, buttons: Int) -> Bool {
    buttons == 0 && abs(origin.x - expected.x) <= 1 && abs(origin.y - expected.y) <= 1
  }

  private func clearShakingWindowState() {
    shakeTask?.cancel()
    shakeTask = nil
    shakingWindow = nil
    shakeBaseOrigin = nil
    shakeLastWrittenOrigin = nil
  }

  private func restoreShakingWindowIfNeeded() {
    shakeTask?.cancel()
    shakeTask = nil
    if let win = shakingWindow, let base = shakeBaseOrigin, win.isVisible {
      let currentOrigin = win.frame.origin
      let expectedOrigin = shakeLastWrittenOrigin ?? base
      if Self.canMove(currentOrigin, expected: expectedOrigin, buttons: NSEvent.pressedMouseButtons) {
        win.setFrameOrigin(base)
      }
    }
    shakingWindow = nil
    shakeBaseOrigin = nil
    shakeLastWrittenOrigin = nil
  }

  private func installWindowCloseObserver() {
    removeWindowCloseObserver()
    windowCloseObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let closed = note.object as? NSWindow else { return }
      MainActor.assumeIsolated {
        guard let self, self.mode == .cinema else { return }
        if closed === self.shakingWindow {
          self.clearShakingWindowState()
          self.finish()
        } else if !closed.isSheet && closed.level == .normal && closed.frame.width >= 600 {
          self.finish()
        }
      }
    }
  }

  private func removeWindowCloseObserver() {
    if let obs = windowCloseObserver {
      NotificationCenter.default.removeObserver(obs)
      windowCloseObserver = nil
    }
  }

  private func installEscapeMonitor() {
    removeEscapeMonitor()
    escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self, self.mode == .cinema else { return event }
      if event.keyCode == 53 { // Escape
        self.finish()
        return nil
      }
      return event
    }
  }

  private func removeEscapeMonitor() {
    if let monitor = escMonitor {
      NSEvent.removeMonitor(monitor)
      escMonitor = nil
    }
  }

  private func cancelScheduledWork() {
    for t in hapticTasks { t.cancel() }
    hapticTasks.removeAll()
    restoreShakingWindowIfNeeded()
    endTask?.cancel()
    endTask = nil
    removeEscapeMonitor()
    removeWindowCloseObserver()
  }

  deinit {
    if let monitor = escMonitor {
      NSEvent.removeMonitor(monitor)
    }
    if let obs = windowCloseObserver {
      NotificationCenter.default.removeObserver(obs)
    }
  }
}

// MARK: - Math, Easing & 3D Helpers

private struct V3 {
  var x: Double
  var y: Double
  var z: Double

  static func + (a: V3, b: V3) -> V3 { V3(x: a.x + b.x, y: a.y + b.y, z: a.z + b.z) }
  static func - (a: V3, b: V3) -> V3 { V3(x: a.x - b.x, y: a.y - b.y, z: a.z - b.z) }
  static func * (a: V3, s: Double) -> V3 { V3(x: a.x * s, y: a.y * s, z: a.z * s) }
}

private enum M3Math {
  static func clamp(_ x: Double, _ lo: Double = 0, _ hi: Double = 1) -> Double {
    min(max(x, lo), hi)
  }

  static func prog(_ t: Double, _ a: Double, _ b: Double) -> Double {
    guard b > a else { return t >= b ? 1 : 0 }
    return clamp((t - a) / (b - a))
  }

  static func lerp(_ a: Double, _ b: Double, _ u: Double) -> Double { a + (b - a) * u }
  static func lerpCG(_ a: CGFloat, _ b: CGFloat, _ u: CGFloat) -> CGFloat { a + (b - a) * u }

  static func easeOutCubic(_ x: Double) -> Double {
    let u = clamp(x); return 1 - pow(1 - u, 3)
  }

  static func easeInCubic(_ x: Double) -> Double {
    let u = clamp(x); return u * u * u
  }

  static func easeInOutCubic(_ x: Double) -> Double {
    let u = clamp(x)
    return u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
  }

  static func easeOutBack(_ x: Double, overshoot: Double = 1.35) -> Double {
    let u = clamp(x)
    let c3 = overshoot + 1
    return 1 + c3 * pow(u - 1, 3) + overshoot * pow(u - 1, 2)
  }

  static func pulse(_ t: Double, _ a: Double, _ pk: Double, _ b: Double) -> Double {
    if t <= a || t >= b { return 0 }
    if t < pk { return easeOutCubic((t - a) / max(0.0001, pk - a)) }
    return 1 - easeInCubic((t - pk) / max(0.0001, b - pk))
  }

  static func blink(_ t: Double, center: Double, hw: Double = 0.05, minOpen: Double = 0.09) -> Double {
    let d = abs(t - center) / hw
    if d >= 1 { return 1 }
    let v = cos(d * .pi * 0.5)
    return 1 - (1 - minOpen) * v * v
  }

  static func dot(_ a: V3, _ b: V3) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }
  static func cross(_ a: V3, _ b: V3) -> V3 {
    V3(x: a.y * b.z - a.z * b.y, y: a.z * b.x - a.x * b.z, z: a.x * b.y - a.y * b.x)
  }
  static func norm(_ a: V3) -> V3 {
    let l = sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
    return l > 1e-9 ? V3(x: a.x / l, y: a.y / l, z: a.z / l) : V3(x: 0, y: 0, z: 1)
  }

  static func rotX(_ p: V3, _ a: Double) -> V3 {
    let c = cos(a), s = sin(a)
    return V3(x: p.x, y: p.y * c - p.z * s, z: p.y * s + p.z * c)
  }
  static func rotZ(_ p: V3, _ a: Double) -> V3 {
    let c = cos(a), s = sin(a)
    return V3(x: p.x * c - p.y * s, y: p.x * s + p.y * c, z: p.z)
  }

  static func cubicBez2D(_ p0: (Double, Double), _ c1: (Double, Double), _ c2: (Double, Double), _ p1: (Double, Double), _ u: Double) -> (Double, Double) {
    let m = 1 - u
    let m2 = m * m, m3 = m2 * m, u2 = u * u, u3 = u2 * u
    return (
      m3 * p0.0 + 3 * m2 * u * c1.0 + 3 * m * u2 * c2.0 + u3 * p1.0,
      m3 * p0.1 + 3 * m2 * u * c1.1 + 3 * m * u2 * c2.1 + u3 * p1.1
    )
  }
}

// MARK: - Real 14mm Ultra-Wide 3D Camera

private struct ProjPt {
  let x: CGFloat
  let y: CGFloat
  let z: Double
  let behind: Bool
  var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

private struct Camera3D {
  let pos: V3
  let fwd: V3
  let right: V3
  let up: V3
  let f: Double
  let barrel: Double
  let cx: Double
  let cy: Double
  let halfMin: Double

  init(pos: V3, target: V3, fovDeg: Double, barrel: Double, cx: Double, cy: Double, halfMin: Double, rollRad: Double = 0) {
    self.pos = pos
    self.fwd = M3Math.norm(target - pos)
    let worldUp = V3(x: sin(rollRad), y: cos(rollRad), z: 0)
    self.right = M3Math.norm(M3Math.cross(fwd, worldUp))
    self.up = M3Math.cross(right, fwd)
    self.f = 1.0 / tan((fovDeg * .pi / 180.0) * 0.5)
    self.barrel = barrel
    self.cx = cx
    self.cy = cy
    self.halfMin = halfMin
  }

  func project(_ pt: V3) -> ProjPt {
    let d = pt - pos
    let vz = M3Math.dot(d, fwd)
    let zSafe = max(0.12, vz)
    let vx = M3Math.dot(d, right)
    let vy = M3Math.dot(d, up)
    let nx = (vx * f) / zSafe
    let ny = (vy * f) / zSafe
    let r2 = nx * nx + ny * ny
    let k = 1.0 / (1.0 + barrel * r2)
    return ProjPt(
      x: CGFloat(cx + nx * k * halfMin),
      y: CGFloat(cy - ny * k * halfMin),
      z: vz,
      behind: vz < 0.14
    )
  }
}

// MARK: - Palette

private struct CatapultPalette {
  let isDark: Bool

  var ink: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 244 / 255, green: 244 / 255, blue: 248 / 255, alpha: 1))
      : Color(nsColor: NSColor(srgbRed: 26 / 255, green: 26 / 255, blue: 31 / 255, alpha: 1))
  }

  var tailInk: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 183 / 255, green: 188 / 255, blue: 207 / 255, alpha: 0.90))
      : Color(nsColor: NSColor(srgbRed: 74 / 255, green: 77 / 255, blue: 92 / 255, alpha: 0.90))
  }

  var kbTop: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 46 / 255, green: 48 / 255, blue: 58 / 255, alpha: 1))
      : Color(nsColor: NSColor(srgbRed: 220 / 255, green: 223 / 255, blue: 232 / 255, alpha: 1))
  }

  var kbSide: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 32 / 255, green: 34 / 255, blue: 42 / 255, alpha: 1))
      : Color(nsColor: NSColor(srgbRed: 193 / 255, green: 197 / 255, blue: 209 / 255, alpha: 1))
  }

  var kbStroke: Color {
    isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.22)
  }

  var keyTop: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 68 / 255, green: 71 / 255, blue: 86 / 255, alpha: 1))
      : Color.white
  }

  var keySide: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 44 / 255, green: 47 / 255, blue: 58 / 255, alpha: 1))
      : Color(nsColor: NSColor(srgbRed: 214 / 255, green: 217 / 255, blue: 227 / 255, alpha: 1))
  }

  var keyStroke: Color {
    isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.18)
  }

  var gridLine: Color {
    isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.075)
  }

  var accent: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 10 / 255, green: 132 / 255, blue: 255 / 255, alpha: 1))
      : Color(nsColor: NSColor(srgbRed: 0 / 255, green: 122 / 255, blue: 255 / 255, alpha: 1))
  }

  var warm: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 255 / 255, green: 204 / 255, blue: 77 / 255, alpha: 1))
      : Color(nsColor: NSColor(srgbRed: 232 / 255, green: 148 / 255, blue: 14 / 255, alpha: 1))
  }

  var danger: Color {
    isDark
      ? Color(nsColor: NSColor(srgbRed: 255 / 255, green: 105 / 255, blue: 97 / 255, alpha: 1))
      : Color(nsColor: NSColor(srgbRed: 229 / 255, green: 72 / 255, blue: 77 / 255, alpha: 1))
  }
}

// MARK: - Sidebar Brand Header

/// Sidebar brand lockup. Tapping the logo icon plays the inline animation; the resting state has no hover affordance.
struct SidebarBrandLockup: View {
  @ObservedObject var cinema: MomongaCinemaController
  @ObservedObject private var l10n = L10n.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    Group {
      if cinema.mode == .cinema {
        TimelineView(.animation) { timeline in
          let t = max(0, timeline.date.timeIntervalSince(cinema.startDate))
          InPlaceCatapultStage(elapsed: t, isDark: scheme == .dark)
        }
      } else {
        restingHeader
      }
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
  }

  private var restingHeader: some View {
    HStack(spacing: 8) {
      ZStack {
        if cinema.mode == .reducedMotion {
          TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSince(cinema.startDate)
            let wink = CGFloat(M3Math.pulse(t, 0.10, 0.34, 0.72))
            let spin = CGFloat(M3Math.easeInOutCubic(M3Math.prog(t, 0.04, 0.66))) * (.pi * 0.5)
            let pulseScale = 1 + 0.16 * CGFloat(M3Math.pulse(t, 0.08, 0.34, 0.68))
            MomongaLogoShape(
              leftEyeRotation: spin,
              leftEyeScale: pulseScale,
              rightEyeWink: wink
            )
            .fill(Color.primary, style: FillStyle(eoFill: true))
            .frame(width: 22, height: 18)
          }
        } else {
          // Logo-only tap target without hover styling or tooltip.
          MomongaLogoShape()
            .fill(Color.primary, style: FillStyle(eoFill: true))
            .frame(width: 22, height: 18)
            .contentShape(Rectangle())
            .onTapGesture {
              cinema.trigger(reduceMotion: reduceMotion)
            }
        }
      }
      .frame(width: 22, height: 18)

      Text(L("小飞鼠", "Momonga"))
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.primary)
        .lineLimit(1)

      Spacer(minLength: 0)
    }
    .padding(.horizontal, 16)
    .padding(.top, 14)
    .padding(.bottom, 18)
    .frame(height: 50, alignment: .topLeading)
  }
}

// MARK: - Inline 3D Catapult Stage

private struct InPlaceCatapultStage: View {
  let elapsed: TimeInterval
  let isDark: Bool

  // Exact resting logo geometry inside the 204pt sidebar header (padding top 14, leading 16, size 22x18)
  private let sidebarW: CGFloat = 204
  private let restingH: CGFloat = 50
  private let expandedExtraH: CGFloat = 136
  private let logoCX: CGFloat = 27
  private let logoCY: CGFloat = 23
  private let logoW: CGFloat = 22
  private let logoH: CGFloat = 18

  var body: some View {
    let t = elapsed
    // Continuous expansion into the 3D camera arc
    let openAmt = M3Math.easeOutCubic(M3Math.prog(t, 0.06, 0.72))
      * (1 - M3Math.easeInOutCubic(M3Math.prog(t, 4.86, 5.44)))
    let headerH = restingH + CGFloat(openAmt) * expandedExtraH

    let titleFade = M3Math.clamp(1 - M3Math.easeOutCubic(M3Math.prog(t, 0.05, 0.26)) + M3Math.easeOutCubic(M3Math.prog(t, 5.36, 5.62)))
    let landBump: CGFloat = (t >= 5.44 && t < 5.72)
      ? -CGFloat(sin(M3Math.prog(t, 5.44, 5.72) * .pi)) * 2.2
      : 0

    let pal = CatapultPalette(isDark: isDark)

    ZStack(alignment: .topLeading) {
      // Pure borderless Canvas directly on the native macOS sidebar vibrancy
      Canvas { ctx, size in
        drawCatapultFrame(ctx: ctx, size: size, t: t, openAmt: openAmt, pal: pal)
      }
      .frame(width: sidebarW, height: headerH)

      // Live miniature Momonga candidate pill near top of expanded sidebar stage
      if t >= 1.18 && t < 3.30 {
        let rage = M3Math.prog(t, 1.15, 2.72)
        let deskAlpha = M3Math.easeOutCubic(M3Math.prog(t, 1.18, 1.38)) * (1 - M3Math.easeInCubic(M3Math.prog(t, 3.22, 3.32)))
        if deskAlpha > 0.02 {
          CatapultCandidatePill(t: t, rage: rage, isDark: isDark, pal: pal)
            .frame(width: sidebarW)
            .offset(y: 12)
            .opacity(deskAlpha)
        }
      }

      // Resting "小飞鼠" brand text stays pinned at exact (x: 46, y: 14) and smoothly fades out/in
      if titleFade > 0.01 {
        Text(L("小飞鼠", "Momonga"))
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)
          .offset(x: 46, y: 14 + landBump)
          .opacity(titleFade)
      }
    }
    .frame(width: sidebarW, height: headerH, alignment: .topLeading)
    .clipped()
    .allowsHitTesting(false)
  }

  // MARK: - 3D-to-2D Catapult Renderer

  private func drawCatapultFrame(ctx: GraphicsContext, size: CGSize, t: Double, openAmt: Double, pal: CatapultPalette) {
    let stageCX = Double(size.width * 0.5)
    let stageCY = Double(max(44, size.height * 0.53))

    // Phase 0 (0.00 -> 0.06): Initial anticipation twitch at resting position
    if t < 0.06 {
      let sq = sin(M3Math.prog(t, 0.0, 0.06) * .pi)
      drawLogoAt(
        ctx: ctx,
        center: CGPoint(x: logoCX, y: logoCY),
        width: logoW,
        height: logoH,
        pal: pal,
        earPerk: CGFloat(sq * 0.72),
        sx: CGFloat(1 - sq * 0.08),
        sy: CGFloat(1 + sq * 0.12)
      )
      return
    }

    // Phase 5 (5.44 -> 6.02): Hand off to the 2D resting mark with landing settle and blink.
    if t >= 5.44 {
      let ldt = max(0, t - 5.44)
      let boop = exp(-ldt * 13.0) * cos(ldt * 26.0)
      let sx = CGFloat(1.0 + boop * 0.16)
      let sy = CGFloat(1.0 - boop * 0.14)
      let eyeX: CGFloat = t >= 5.48 ? CGFloat(sin(M3Math.prog(t, 5.48, 5.92) * .pi * 2.0) * 2.3) : 0
      let rightOpen = CGFloat(M3Math.blink(t, center: 5.70, hw: 0.048))

      drawLogoAt(
        ctx: ctx,
        center: CGPoint(x: logoCX, y: logoCY),
        width: logoW,
        height: logoH,
        pal: pal,
        leftRot: 0,
        rightOpen: rightOpen,
        eyeX: eyeX,
        sx: sx,
        sy: sy
      )
      return
    }

    // Phases 1–4.5 (0.06 -> 5.44): Continuous 3D camera shot from resting icon through typing,
    // launch, impact, and return back to the 22x18 perch at (27, 23).
    let openShotP = M3Math.prog(t, 0.06, 1.24)
    let posGlide = M3Math.easeInOutCubic(M3Math.prog(t, 0.06, 0.86))
    let lensBloom = M3Math.easeInOutCubic(M3Math.prog(t, 0.08, 1.24))
    let craneArc = sin(M3Math.easeInOutCubic(openShotP) * .pi)
    let worldRev = M3Math.easeOutCubic(M3Math.prog(t, 0.22, 0.84))

    let typing = t >= 1.14 && t < 2.72
    let typingRamp = M3Math.easeOutCubic(M3Math.prog(t, 1.14, 1.34))
    let rage = M3Math.prog(t, 1.15, 2.72)
    let windup = M3Math.prog(t, 2.72, 3.02)
    let slamDrop = M3Math.prog(t, 3.02, 3.16)
    let launchP = M3Math.prog(t, 3.18, 3.48)
    let onGlass = t >= 3.48 && t < 4.86
    let retP = M3Math.prog(t, 4.86, 5.44)
    let retE = M3Math.easeInOutCubic(retP)
    let retArc = sin(retE * .pi)
    let splatImp = t >= 3.48 ? exp(-(t - 3.48) * 9.0) : 0
    let wob = t >= 3.48 ? exp(-(t - 3.48) * 7.2) * cos((t - 3.48) * 24.0) : 0

    let shakeX = splatImp * sin((t - 3.48) * 62.0) * 0.14
    let shakeY = splatImp * cos((t - 3.48) * 52.0) * 0.12

    // Camera Z where the 3D head projects to the exact resting 22pt width (fov = 46°, halfMin = 24).
    let fRest = 1.0 / tan((46.0 * .pi / 180.0) * 0.5)
    let restHalfMin = 24.0
    let headRimWorldZ = 0.06 + 0.88 * 0.06
    let camZRestExact = headRimWorldZ + (0.88 * fRest * restHalfMin) / (Double(logoW) * 0.5)

    // Continuous crane sweep and wide-angle dolly pullback
    let activeCenterX = M3Math.lerp(Double(logoCX), stageCX, posGlide)
    let activeCenterY = M3Math.lerp(Double(logoCY), stageCY, posGlide)
    let activeHalfMin = M3Math.lerp(restHalfMin, Double(min(size.width - 12, size.height - 16)) * 0.5, posGlide)
    // Monotonic dolly curve with mid-flight close-up swell
    let activeCamZ = M3Math.lerp(camZRestExact, 3.35, lensBloom) - craneArc * 0.42
    let activeCamX = -0.62 * craneArc
    let activeCamY = M3Math.lerp(0.70, 0.88, lensBloom) + 0.24 * craneArc
    let activeTargetY = M3Math.lerp(0.70, -0.14, lensBloom)
    let activeTargetZ = M3Math.lerp(0.06, 0.30, lensBloom)
    let activeFov = M3Math.lerp(46.0, 108.0, lensBloom)
    let activeBarrel = M3Math.lerp(0.0, 0.32, lensBloom)
    let activeRoll = -0.085 * craneArc

    let vpCX = M3Math.lerp(activeCenterX, Double(logoCX), retE)
    let vpCY = M3Math.lerp(activeCenterY, Double(logoCY), retE)
    let halfMin = M3Math.lerp(activeHalfMin, restHalfMin, retE)
    let camPos = V3(
      x: M3Math.lerp(activeCamX, 0.0, retE) + 0.24 * retArc + shakeX * (1 - retE),
      y: M3Math.lerp(activeCamY, 0.70, retE) + shakeY * (1 - retE),
      z: M3Math.lerp(activeCamZ, camZRestExact, retE)
    )
    let camTarget = V3(
      x: 0,
      y: M3Math.lerp(activeTargetY, 0.70, retE),
      z: M3Math.lerp(activeTargetZ, 0.06, retE)
    )
    let fovDeg = M3Math.lerp(activeFov, 46.0, retE)
    let barrel = M3Math.lerp(activeBarrel, 0.0, retE)
    let camRoll = M3Math.lerp(activeRoll, 0.0, retE) + 0.055 * retArc
    let cam = Camera3D(pos: camPos, target: camTarget, fovDeg: fovDeg, barrel: barrel, cx: vpCX, cy: vpCY, halfMin: halfMin, rollRad: camRoll)

    // Flatten facial dome depth near t = 0.06 and t = 5.44 to align with the 2D mark.
    let depthFlatten = posGlide * (1 - retE)

    let ph = max(0, t - 1.14) * (13.0 + rage * 14.0) * .pi
    let lS = typing ? max(0, sin(ph)) * typingRamp : 0
    let rS = typing ? max(0, sin(ph + .pi)) * typingRamp : 0
    let step = Int(floor(ph / .pi))

    // Character 3D Pose
    var charPos = V3(x: 0, y: 0, z: 0)
    var charPitch = 0.0
    var charRoll = 0.0
    var glideSpread = 0.0
    var bodyAlpha = worldRev
    var tailWag = 0.0
    var earPerk = 0.0
    var cheekSquish = 0.0
    var lPaw = V3(x: -1.15, y: -0.68, z: 0.72)
    var rPaw = V3(x:  1.15, y: -0.68, z: 0.72)

    var leftRot = 0.0
    var leftScale = 1.0
    var rightOpen = 1.0
    var rightWink = 0.0
    var dizzy = 0.0
    var dizzyPhase = 0.0
    var eyeY = 0.0

    if onGlass || retP > 0 {
      // Transition from impact pose (4.86s) back to resting perch (5.44s)
      let splatSlideY = -M3Math.easeInCubic(M3Math.prog(min(t, 4.86), 3.86, 4.86)) * 0.32
      let splatRotAtPeel = (4.86 - 3.48) * 2.4
      // Snap star eye to nearest 90° multiple (4-fold symmetry)
      let targetQuarterRot = round(splatRotAtPeel / (.pi * 0.5)) * (.pi * 0.5)

      charPos = V3(
        x: 0,
        y: M3Math.lerp(0.08 + splatSlideY, 0.0, retE),
        z: M3Math.lerp(1.85, 0.0, retE)
      )
      charPitch = M3Math.lerp(0.05, 0.0, retE)
      // Subtle roll while peeling back
      charRoll = retP > 0 ? sin(retE * .pi) * -0.18 : 0
      glideSpread = M3Math.lerp(0.92, 0.0, retE)
      // Fade wings near the end of shrink-back
      bodyAlpha = 1 - M3Math.easeInCubic(M3Math.prog(retP, 0.42, 0.88))
      lPaw = V3(x: M3Math.lerp(-1.85, -0.42, retE), y: M3Math.lerp(0.24, 0.15, retE), z: M3Math.lerp(0.08, -0.05, retE))
      rPaw = V3(x: M3Math.lerp( 1.85,  0.42, retE), y: M3Math.lerp(0.24, 0.15, retE), z: M3Math.lerp(0.08, -0.05, retE))
      cheekSquish = 1.0 - M3Math.easeOutCubic(M3Math.prog(retP, 0.0, 0.72))
      earPerk = M3Math.lerp(-0.45 + wob * 0.35, 0.0, M3Math.easeOutCubic(M3Math.prog(retP, 0.0, 0.80)))
      leftRot = retP > 0 ? M3Math.lerp(splatRotAtPeel, targetQuarterRot, retE) : (t - 3.48) * 2.4
      rightOpen = M3Math.lerp(1.14, 1.0, retE)
      dizzy = M3Math.easeOutCubic(M3Math.prog(t, 3.55, 3.84)) * (1 - M3Math.easeInCubic(M3Math.prog(retP, 0.25, 0.78)))
      dizzyPhase = (t - 3.48) * 7.5
    } else {
      let flyE = M3Math.easeInCubic(launchP)
      let jumpY = (t >= 2.72 && t < 3.18) ? (M3Math.easeOutCubic(windup) * 0.72 - M3Math.easeInCubic(slamDrop) * 1.05) : 0
      let jumpX = (t >= 2.72 && t < 3.18) ? -M3Math.easeOutCubic(windup) * 0.62 : 0
      charPos = V3(
        x: M3Math.lerp(jumpX, 0, flyE),
        y: M3Math.lerp(jumpY, 0.08, flyE) + sin(launchP * .pi) * 0.55,
        z: M3Math.lerp(0, 1.85, flyE)
      )
      charPitch = launchP > 0 ? launchP * .pi * 2.0 : (typing ? 0.16 : 0)
      charRoll = launchP > 0 ? launchP * .pi * 2.0 : (typing ? sin(ph) * (0.06 + rage * 0.08) : 0)
      glideSpread = M3Math.clamp(launchP * 1.3)
      tailWag = typing ? sin(ph) * 22.0 : 0
      earPerk = launchP > 0 ? 1.1 : rage * 0.5

      if launchP > 0.01 {
        lPaw = V3(x: -1.80, y: 0.20, z: 0.10)
        rPaw = V3(x:  1.80, y: 0.20, z: 0.10)
      } else if t >= 2.72 {
        lPaw = V3(x: -1.36, y: M3Math.lerp(-0.20, 0.42, M3Math.easeOutCubic(windup)) - M3Math.easeInCubic(slamDrop) * 1.12, z: 1.18)
        rPaw = V3(x: 0.92, y: 0.12, z: 0.72)
      } else if typing {
        lPaw = V3(x: -1.18 + sin(ph * 0.7) * 0.26, y: -0.24 - lS * 0.58, z: 0.78 + lS * 0.44)
        rPaw = V3(x:  1.18 + cos(ph * 0.7) * 0.26, y: -0.24 - rS * 0.58, z: 0.78 + rS * 0.44)
      }
      leftRot = typing ? ph * 0.15 : launchP * 4.0
      leftScale = 1.0 + rage * 0.16
      rightOpen = launchP > 0 ? 1.30 : 1.08
      rightWink = (t >= 2.72 && t < 3.16) ? 0.88 : 0
      eyeY = typing ? 2.4 : 0
    }

    let kbAlpha = worldRev * (1 - M3Math.easeInCubic(M3Math.prog(t, 3.26, 3.50)))
    let kbDipY = (t >= 3.10 && t < 3.24) ? -sin(M3Math.prog(t, 3.10, 3.24) * .pi) * 0.18 : 0
    let returnHighlight = t >= 2.68
    let returnSpring = t >= 3.18 ? M3Math.easeOutBack(M3Math.prog(t, 3.18, 3.36), overshoot: 1.6) : 0

    // 1. Subtle 14mm barrel-curved perspective floor grid
    if kbAlpha > 0.02 {
      var gridCtx = ctx
      gridCtx.opacity = kbAlpha
      let yFloor = -1.20
      for zL in [0.2, 1.0, 1.8, 2.5] {
        var line = Path()
        for i in 0...16 {
          let p = cam.project(V3(x: M3Math.lerp(-4.0, 4.0, Double(i) / 16.0), y: yFloor, z: zL))
          if i == 0 { line.move(to: p.cgPoint) } else { line.addLine(to: p.cgPoint) }
        }
        gridCtx.stroke(line, with: .color(pal.gridLine), lineWidth: 0.9)
      }
      for xL in [-3.2, -1.8, -0.6, 0.6, 1.8, 3.2] {
        var line = Path()
        for i in 0...8 {
          let p = cam.project(V3(x: xL, y: yFloor, z: M3Math.lerp(-0.5, 2.7, Double(i) / 8.0)))
          if i == 0 { line.move(to: p.cgPoint) } else { line.addLine(to: p.cgPoint) }
        }
        gridCtx.stroke(line, with: .color(pal.gridLine), lineWidth: 0.9)
      }
    }

    // 2. Radial speed lines during catapult launch
    let speedAlpha = M3Math.pulse(t, 3.18, 3.38, 3.62) * 0.85
    if speedAlpha > 0.01 {
      let rMax = hypot(Double(size.width), Double(size.height)) * 0.56
      for i in 0..<14 {
        let a = Double(i) * (2.0 * .pi / 14.0) + 0.15
        let r0 = rMax * (0.34 + Double(i % 3) * 0.07 - launchP * 0.12)
        var ray = Path()
        ray.move(to: CGPoint(x: stageCX + cos(a) * r0, y: stageCY + sin(a) * r0))
        ray.addLine(to: CGPoint(x: stageCX + cos(a) * rMax, y: stageCY + sin(a) * rMax))
        ctx.stroke(
          ray,
          with: .color(pal.ink.opacity(speedAlpha * (i % 2 == 0 ? 0.24 : 0.12))),
          style: StrokeStyle(lineWidth: i % 2 == 0 ? 1.7 : 1.0, lineCap: .round)
        )
      }
    }

    // 3. 3D mechanical keyboard (spacebar nearest character, top row nearest camera)
    if kbAlpha > 0.02 {
      drawKeyboard3D(
        ctx: ctx,
        cam: cam,
        pal: pal,
        alpha: kbAlpha,
        dipY: kbDipY,
        activeL: typing ? (step % 4) : -1,
        activeR: typing ? (4 + ((step * 2) % 4)) : -1,
        returnHighlight: returnHighlight,
        returnSpring: returnSpring
      )

      // Flying rage sparks from keyboard while overdrive typing
      if typing && rage > 0.22 {
        let kbOrig = cam.project(V3(x: 0, y: -0.96, z: 1.18))
        if !kbOrig.behind {
          for i in 0..<5 {
            let spT = (t * 5.2 + Double(i) * 0.37).truncatingRemainder(dividingBy: 1.0)
            let ang = -.pi * (0.18 + (Double(i) / 4.0) * 0.64)
            let dist = spT * (20.0 + rage * 24.0)
            let r = CGFloat((3.6 - spT * 2.2) * rage)
            drawSparkle(
              ctx: ctx,
              center: CGPoint(x: kbOrig.x + CGFloat(cos(ang) * dist * 1.3), y: kbOrig.y + CGFloat(sin(ang) * dist)),
              radius: r,
              color: i % 2 == 0 ? pal.warm : pal.danger,
              alpha: (1 - spT) * rage * kbAlpha
            )
          }
        }
      }
    }

    // 4. 3D-projected vector character (transparency layer enables destinationOut facial cutouts)
    func xformChar(_ p: V3) -> V3 {
      var q = M3Math.rotX(p, charPitch)
      q = M3Math.rotZ(q, charRoll)
      return q + charPos
    }
    let headCenterLocal = V3(x: 0, y: 0.70, z: 0.06 + glideSpread * 0.24)
    func xformHead(_ localPt: V3) -> V3 {
      let q = localPt * 0.88 + headCenterLocal
      return xformChar(q)
    }

    // (4a) Projected tail behind body
    if bodyAlpha > 0.02 {
      drawTail3D(
        ctx: ctx,
        cam: cam,
        pal: pal,
        alpha: bodyAlpha,
        tailWag: tailWag,
        glideSpread: retP > 0 ? 0.92 : glideSpread,
        xformChar: xformChar
      )
    }

    // (4b) Winged body, head, and facial cutouts
    ctx.drawLayer { layer in
      // Body and patagium wings tapering from torso to forepaws
      if bodyAlpha > 0.02 {
        drawUnifiedWingedBody3D(
          ctx: &layer,
          cam: cam,
          pal: pal,
          alpha: bodyAlpha,
          lPaw: lPaw,
          rPaw: rPaw,
          glideSpread: glideSpread,
          xformChar: xformChar
        )
      }

      // Projected head contour
      let headOutline = Self.canonicalHeadOutline(earPerk: earPerk, cheekSquish: cheekSquish)
      let headProj = headOutline.map { cam.project(xformHead(V3(x: $0.0, y: $0.1, z: 0.06))) }
      if headProj.count > 4 && !headProj.contains(where: \.behind) {
        var headPath = Path()
        for (i, p) in headProj.enumerated() {
          if i == 0 { headPath.move(to: p.cgPoint) } else { headPath.addLine(to: p.cgPoint) }
        }
        headPath.closeSubpath()

        // Jawline separation stroke
        if bodyAlpha > 0.05 {
          var cutCtx = layer
          cutCtx.blendMode = .destinationOut
          cutCtx.opacity = bodyAlpha * 0.85
          cutCtx.stroke(
            headPath,
            with: .color(.black),
            style: StrokeStyle(lineWidth: 2.2, lineJoin: .round)
          )
        }

        layer.fill(headPath, with: .color(pal.ink))
      }

      // Cutouts for eyes and nose
      draw3DFacialCutouts(
        layer: &layer,
        xformHead: xformHead,
        cam: cam,
        pal: pal,
        leftRot: leftRot,
        leftScale: leftScale,
        rightOpen: rightOpen,
        rightWink: rightWink,
        dizzy: dizzy,
        dizzyPhase: dizzyPhase,
        eyeY: eyeY,
        cheekSquish: cheekSquish,
        depthFlatten: depthFlatten
      )
    }

    // 5. Glass crack impact, shockwave, and circling dizzy stars (cracks stay fixed on glass as Momonga slides!)
    if t >= 3.48 && t < 5.38 {
      let crackAlpha = 1.0 - M3Math.easeInCubic(M3Math.prog(t, 4.90, 5.36))
      if crackAlpha > 0.01 {
        let crackGrow = M3Math.easeOutCubic(M3Math.prog(t, 3.48, 3.59))
        let impactPt = CGPoint(x: stageCX, y: stageCY - 12.0)
        drawGlassImpactCracks(
          ctx: ctx,
          center: impactPt,
          grow: crackGrow,
          alpha: crackAlpha,
          shockP: M3Math.prog(t, 3.48, 3.76),
          isDark: isDark
        )
      }
    }

    if onGlass || (retP > 0 && dizzy > 0.04) {
      let headScreen = cam.project(xformHead(V3(x: 0, y: 0, z: 0.3 * depthFlatten)))
      let hx = Double(headScreen.x)
      let hy = Double(headScreen.y)
      let starRadius = M3Math.lerp(34.0, 14.0, retE)
      let starLift = M3Math.lerp(44.0, 18.0, retE)

      let impP = M3Math.prog(t, 3.48, 3.96)
      if onGlass && impP < 1.0 {
        let ease = M3Math.easeOutCubic(impP)
        for i in 0..<8 {
          let a = Double(i) * (.pi / 4.0) + 0.25
          let r0 = 44.0 + ease * 16.0
          let r1 = 58.0 + ease * 30.0
          var ray = Path()
          ray.move(to: CGPoint(x: hx + cos(a) * r0, y: hy + sin(a) * r0 * 0.86))
          ray.addLine(to: CGPoint(x: hx + cos(a) * r1, y: hy + sin(a) * r1 * 0.86))
          ctx.stroke(
            ray,
            with: .color(pal.warm.opacity((1 - impP) * 0.85)),
            style: StrokeStyle(lineWidth: CGFloat(2.0 * (1 - impP * 0.5)), lineCap: .round)
          )
        }
      }

      if dizzy > 0.05 {
        for i in 0..<3 {
          let a = (t - 3.50) * 4.6 + Double(i) * (2.0 * .pi / 3.0)
          drawSparkle(
            ctx: ctx,
            center: CGPoint(x: hx + cos(a) * starRadius, y: hy - starLift + sin(a) * 6.5 * (1 - retE * 0.6)),
            radius: CGFloat(M3Math.lerp(5.0, 2.5, retE)),
            color: i == 0 ? pal.warm : pal.accent,
            alpha: dizzy,
            rotation: a
          )
        }
      }
    }
  }

  /// Crisp native frosted-glass spiderweb fracture cracks fixed at the impact point on the sidebar glass.
  private func drawGlassImpactCracks(
    ctx: GraphicsContext,
    center: CGPoint,
    grow: Double,
    alpha: Double,
    shockP: Double,
    isDark: Bool
  ) {
    let cx = Double(center.x)
    let cy = Double(center.y)

    // 1. Subtle glass breath/smudge halo right where Momonga's cheeks hit
    let fogRect = CGRect(x: cx - 34, y: cy - 22, width: 68, height: 44)
    ctx.fill(
      Path(ellipseIn: fogRect),
      with: .color((isDark ? Color.white : Color.black).opacity((isDark ? 0.065 : 0.045) * alpha * grow))
    )

    // 2. Fast specular impact shockwave ring
    if shockP > 0 && shockP < 1 {
      let se = M3Math.easeOutCubic(shockP)
      let r = 14.0 + se * 74.0
      let ringRect = CGRect(x: cx - r, y: cy - r * 0.84, width: r * 2, height: r * 1.68)
      ctx.stroke(
        Path(ellipseIn: ringRect),
        with: .color((isDark ? Color.white : Color(nsColor: NSColor(srgbRed: 60/255, green: 75/255, blue: 95/255, alpha: 1))).opacity((1 - shockP) * 0.55)),
        lineWidth: CGFloat(1.8 * (1 - shockP * 0.6))
      )
    }

    // 3. Deterministic jagged radial glass-fracture rays (angle, length, jagged kink offsets)
    let rays: [(Double, Double, Double, Double)] = [
      (-2.72, 82,  0.14, -0.10),
      (-1.98, 74, -0.12,  0.13),
      (-1.12, 78,  0.11, -0.14),
      (-0.32, 88, -0.13,  0.10),
      ( 0.42, 84,  0.15, -0.09),
      ( 1.38, 72, -0.11,  0.12),
      ( 2.34, 80,  0.12, -0.13),
    ]

    func rayPoint(_ angle: Double, _ len: Double, _ k1: Double, _ k2: Double, frac: Double) -> CGPoint {
      let f = min(max(frac, 0), 1)
      let r = len * f
      let jitter = f < 0.5 ? k1 * (f / 0.5) : (k1 * (1 - (f - 0.5) / 0.5) + k2 * ((f - 0.5) / 0.5))
      let a = angle + jitter
      return CGPoint(x: cx + cos(a) * r, y: cy + sin(a) * r * 0.90)
    }

    var crackPath = Path()
    var innerRingPts: [CGPoint] = []
    var outerRingPts: [CGPoint] = []

    for (idx, ray) in rays.enumerated() {
      let (ang, maxLen, k1, k2) = ray
      let curLen = maxLen * grow
      guard curLen > 4 else { continue }

      let p0 = rayPoint(ang, curLen, k1, k2, frac: 0.14)
      let p1 = rayPoint(ang, curLen, k1, k2, frac: 0.42)
      let p2 = rayPoint(ang, curLen, k1, k2, frac: 0.72)
      let p3 = rayPoint(ang, curLen, k1, k2, frac: 1.00)

      crackPath.move(to: p0)
      crackPath.addLine(to: p1)
      crackPath.addLine(to: p2)
      crackPath.addLine(to: p3)

      innerRingPts.append(rayPoint(ang, maxLen * min(1, grow * 1.15), k1, k2, frac: 0.38))
      outerRingPts.append(rayPoint(ang, maxLen * min(1, grow * 1.05), k1, k2, frac: 0.68))

      // Subtle short secondary crystal branch on alternate rays
      if idx % 2 == 0 && grow > 0.45 {
        let bFrac = M3Math.prog(grow, 0.45, 1.0)
        let bAng = ang + (idx % 4 == 0 ? 0.42 : -0.44)
        let bLen = 20.0 * bFrac
        crackPath.move(to: p2)
        crackPath.addLine(to: CGPoint(x: Double(p2.x) + cos(bAng) * bLen, y: Double(p2.y) + sin(bAng) * bLen * 0.9))
      }
    }

    // Concentric spiderweb cross-fractures between adjacent spokes
    if grow > 0.35 && innerRingPts.count == rays.count {
      for i in 0..<rays.count {
        let j = (i + 1) % rays.count
        if i != 2 && i != 5 { // Leave organic gaps so it looks like real glass, not a geometric cobweb
          crackPath.move(to: innerRingPts[i])
          crackPath.addLine(to: innerRingPts[j])
        }
        if grow > 0.68 && (i == 0 || i == 3 || i == 4 || i == 6) {
          crackPath.move(to: outerRingPts[i])
          crackPath.addLine(to: outerRingPts[j])
        }
      }
    }

    // Dual-stroke frosted glass bevel: subtle shadow offset + bright crystalline highlight core
    var shadowCtx = ctx
    shadowCtx.translateBy(x: 0.8, y: 0.9)
    shadowCtx.stroke(
      crackPath,
      with: .color(Color.black.opacity((isDark ? 0.50 : 0.32) * alpha)),
      style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)
    )

    ctx.stroke(
      crackPath,
      with: .color((isDark ? Color.white : Color(nsColor: NSColor(srgbRed: 255/255, green: 255/255, blue: 255/255, alpha: 1))).opacity((isDark ? 0.62 : 0.92) * alpha)),
      style: StrokeStyle(lineWidth: 0.95, lineCap: .round, lineJoin: .round)
    )

    // Extra crisp dark fracture crease in Light Mode so cracks read unmistakably on bright white glass
    if !isDark {
      ctx.stroke(
        crackPath,
        with: .color(Color(nsColor: NSColor(srgbRed: 45/255, green: 55/255, blue: 72/255, alpha: 1)).opacity(0.28 * alpha)),
        style: StrokeStyle(lineWidth: 0.55, lineCap: .round, lineJoin: .round)
      )
    }
  }

  // MARK: - 3D Sub-Drawers

  private func drawKeyboard3D(
    ctx: GraphicsContext,
    cam: Camera3D,
    pal: CatapultPalette,
    alpha: Double,
    dipY: Double,
    activeL: Int,
    activeR: Int,
    returnHighlight: Bool,
    returnSpring: Double
  ) {
    let yBase = -1.04
    let zCenter = 1.18

    enum BoxRole { case chassis, key, active, returnKey }
    struct Face {
      let pts: [ProjPt]
      let z: Double
      let role: BoxRole
      let isTop: Bool
    }

    var faces: [Face] = []
    let faceIdx: [(Int, Int, Int, Int, Bool)] = [
      (4, 5, 6, 7, true),
      (3, 2, 6, 7, false),
      (0, 1, 5, 4, false),
      (1, 2, 6, 5, false),
      (0, 3, 7, 4, false),
    ]

    func addBox(_ x0: Double, _ x1: Double, _ y0: Double, _ y1: Double, _ z0: Double, _ z1: Double, _ role: BoxRole) {
      let tilt: (Double) -> Double = { ($0 - zCenter) * -0.14 }
      let verts: [V3] = [
        V3(x: x0, y: y0 + dipY + tilt(z0), z: z0), V3(x: x1, y: y0 + dipY + tilt(z0), z: z0),
        V3(x: x1, y: y0 + dipY + tilt(z1), z: z1), V3(x: x0, y: y0 + dipY + tilt(z1), z: z1),
        V3(x: x0, y: y1 + dipY + tilt(z0), z: z0), V3(x: x1, y: y1 + dipY + tilt(z0), z: z0),
        V3(x: x1, y: y1 + dipY + tilt(z1), z: z1), V3(x: x0, y: y1 + dipY + tilt(z1), z: z1),
      ]
      let pv = verts.map { cam.project($0) }
      if pv.contains(where: \.behind) { return }
      for (i0, i1, i2, i3, isTop) in faceIdx {
        let avgZ = (pv[i0].z + pv[i1].z + pv[i2].z + pv[i3].z) * 0.25
        faces.append(Face(pts: [pv[i0], pv[i1], pv[i2], pv[i3]], z: avgZ, role: role, isTop: isTop))
      }
    }

    // Chassis base slab
    addBox(-1.82, 1.82, yBase - 0.14, yBase, zCenter - 0.68, zCenter + 0.68, .chassis)

    // Row 1 (nearest character): spacebar and modifiers
    let zSpace0 = zCenter - 0.58, zSpace1 = zCenter - 0.24
    addBox(-1.68, -1.04, yBase, yBase + 0.14, zSpace0, zSpace1, .key)
    addBox(-0.96,  0.96, yBase, yBase + 0.15, zSpace0, zSpace1, .key)
    addBox( 1.04,  1.68, yBase, yBase + 0.14, zSpace0, zSpace1, .key)

    // Row 2 (home row): Return key on viewer's left (-1.68..-1.12)
    let zMid0 = zCenter - 0.17, zMid1 = zCenter + 0.17
    let retLift = returnHighlight ? returnSpring * 0.62 : 0
    addBox(-1.68, -1.12, yBase + retLift, yBase + 0.14 + retLift, zMid0, zMid1, returnHighlight ? .returnKey : .key)
    do {
      let n = 6, xStart = -1.04, span = 2.72, gap = 0.07
      let kw = (span - gap * Double(n - 1)) / Double(n)
      for i in 0..<n {
        let pressed = (activeL >= 0 && i == (activeL % 3)) || (activeR >= 0 && i == (3 + (activeR % 3)))
        let x0 = xStart + Double(i) * (kw + gap)
        addBox(x0, x0 + kw, yBase, yBase + (pressed ? 0.04 : 0.14), zMid0, zMid1, pressed ? .active : .key)
      }
    }

    // Row 3 (nearest camera): top keys
    let zTop0 = zCenter + 0.24, zTop1 = zCenter + 0.58
    do {
      let n = 8, span = 3.36, gap = 0.08
      let kw = (span - gap * Double(n - 1)) / Double(n)
      for i in 0..<n {
        let pressed = (activeL >= 0 && i == ((activeL + 1) % 4)) || (activeR >= 0 && i == (4 + ((activeR + 1) % 4)))
        let x0 = -span * 0.5 + Double(i) * (kw + gap)
        addBox(x0, x0 + kw, yBase, yBase + (pressed ? 0.04 : 0.14), zTop0, zTop1, pressed ? .active : .key)
      }
    }

    faces.sort { $0.z > $1.z }

    var kbCtx = ctx
    kbCtx.opacity = alpha
    for f in faces {
      var path = Path()
      path.move(to: f.pts[0].cgPoint)
      path.addLine(to: f.pts[1].cgPoint)
      path.addLine(to: f.pts[2].cgPoint)
      path.addLine(to: f.pts[3].cgPoint)
      path.closeSubpath()

      let fill: Color
      let stroke: Color
      let lw: CGFloat
      switch f.role {
      case .chassis:
        fill = f.isTop ? pal.kbTop : pal.kbSide
        stroke = pal.kbStroke
        lw = 0.9
      case .active:
        fill = pal.accent
        stroke = pal.accent
        lw = 0.75
      case .returnKey:
        fill = pal.danger
        stroke = pal.danger
        lw = 0.8
      case .key:
        fill = f.isTop ? pal.keyTop : pal.keySide
        stroke = pal.keyStroke
        lw = 0.7
      }
      kbCtx.fill(path, with: .color(fill))
      kbCtx.stroke(path, with: .color(stroke), lineWidth: lw)
    }

    // Coiled spring beneath the Return key
    if returnHighlight && returnSpring > 0.04 {
      let baseP = cam.project(V3(x: -1.40, y: yBase + dipY, z: zCenter))
      let topP = cam.project(V3(x: -1.40, y: yBase + dipY + retLift, z: zCenter))
      if !baseP.behind && !topP.behind {
        var coil = Path()
        coil.move(to: baseP.cgPoint)
        for s in 1...5 {
          let u = CGFloat(s) / 5.0
          let cx = M3Math.lerpCG(baseP.x, topP.x, u) + (s % 2 == 0 ? -4.5 : 4.5)
          let cy = M3Math.lerpCG(baseP.y, topP.y, u)
          coil.addLine(to: CGPoint(x: cx, y: cy))
        }
        kbCtx.stroke(coil, with: .color(pal.warm), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
      }
    }
  }

  private func drawTail3D(
    ctx: GraphicsContext,
    cam: Camera3D,
    pal: CatapultPalette,
    alpha: Double,
    tailWag: Double,
    glideSpread: Double,
    xformChar: (V3) -> V3
  ) {
    let tSegs = 10
    var lPts: [ProjPt] = []
    var rPts: [ProjPt] = []
    let wagRad = tailWag * .pi / 180.0

    for i in 0...tSegs {
      let u = Double(i) / Double(tSegs)
      let seatX = -0.44 - sin(u * .pi * 0.88) * 1.12 - u * 0.24
      let seatY = -0.66 + pow(u, 1.32) * 0.88
      let seatZ = -0.48 - sin(u * .pi) * 0.28
      let glideX = sin(wagRad) * u * 0.40
      let glideY = -0.92 - u * 1.15
      let glideZ = -0.35 - u * 0.68

      var cx = M3Math.lerp(seatX, glideX, glideSpread)
      var cy = M3Math.lerp(seatY, glideY, glideSpread)
      var cz = M3Math.lerp(seatZ, glideZ, glideSpread)
      let rel = M3Math.rotZ(V3(x: cx + 0.44, y: cy + 0.66, z: cz + 0.48), wagRad * (1 - glideSpread * 0.5))
      cx = rel.x - 0.44; cy = rel.y - 0.66; cz = rel.z - 0.48

      let rw = (0.16 + sin(pow(u, 0.72) * .pi) * 0.30) * (1 - u * 0.12)
      let rh = rw * 0.48
      lPts.append(cam.project(xformChar(V3(x: cx - rw * 0.85, y: cy + rh * 0.65, z: cz))))
      rPts.append(cam.project(xformChar(V3(x: cx + rw * 0.85, y: cy - rh * 0.65, z: cz))))
    }

    guard !lPts.contains(where: \.behind), !rPts.contains(where: \.behind) else { return }

    var path = Path()
    path.move(to: lPts[0].cgPoint)
    for i in 1..<lPts.count {
      let prev = lPts[i - 1], cur = lPts[i]
      path.addQuadCurve(to: CGPoint(x: (prev.x + cur.x) * 0.5, y: (prev.y + cur.y) * 0.5), control: prev.cgPoint)
    }
    let tipL = lPts[lPts.count - 1], tipR = rPts[rPts.count - 1]
    path.addQuadCurve(to: tipR.cgPoint, control: CGPoint(x: (tipL.x + tipR.x) * 0.5, y: min(tipL.y, tipR.y) - 3))
    for i in stride(from: rPts.count - 2, through: 0, by: -1) {
      let prev = rPts[i + 1], cur = rPts[i]
      path.addQuadCurve(to: CGPoint(x: (prev.x + cur.x) * 0.5, y: (prev.y + cur.y) * 0.5), control: prev.cgPoint)
    }
    path.closeSubpath()

    var tCtx = ctx
    tCtx.opacity = alpha
    tCtx.fill(path, with: .color(pal.tailInk))
  }

  private func drawUnifiedWingedBody3D(
    ctx: inout GraphicsContext,
    cam: Camera3D,
    pal: CatapultPalette,
    alpha: Double,
    lPaw: V3,
    rPaw: V3,
    glideSpread: Double,
    xformChar: (V3) -> V3
  ) {
    struct SideLandmarks {
      let neck, l1, l2, tt, tc1, tc2, tb, m1, m2, foot: ProjPt
      let f0, fc, f1: ProjPt
    }

    func buildSide(_ side: Double, paw: V3) -> SideLandmarks {
      let shoulder = V3(x: side * 0.58, y: 0.34, z: 0.04)
      let hip = V3(
        x: side * M3Math.lerp(0.76, 1.08, glideSpread),
        y: M3Math.lerp(-0.78, -0.94, glideSpread),
        z: -0.02 - glideSpread * 0.20
      )
      let hindFoot = V3(
        x: side * M3Math.lerp(0.84, 1.46, glideSpread),
        y: M3Math.lerp(-0.82, -1.00, glideSpread),
        z: -0.02 - glideSpread * 0.34
      )
      let tip = V3(x: paw.x + side * glideSpread * 0.44, y: paw.y + glideSpread * 0.08, z: paw.z - glideSpread * 0.04)

      let leadC1 = V3(x: M3Math.lerp(shoulder.x, tip.x, 0.35) + side * 0.18, y: M3Math.lerp(shoulder.y, tip.y, 0.18) + 0.14, z: M3Math.lerp(shoulder.z, tip.z, 0.32) + 0.08)
      let leadC2 = V3(x: M3Math.lerp(shoulder.x, tip.x, 0.80) + side * 0.10, y: M3Math.lerp(shoulder.y, tip.y, 0.72) + 0.12, z: M3Math.lerp(shoulder.z, tip.z, 0.80) + 0.08)
      let tipTop = V3(x: tip.x, y: tip.y + 0.08, z: tip.z)
      let tipCap1 = V3(x: tip.x + side * 0.14, y: tip.y + 0.02, z: tip.z + 0.04)
      let tipCap2 = V3(x: tip.x + side * 0.06, y: tip.y - 0.14, z: tip.z + 0.02)
      let tipBot = V3(x: tip.x - side * 0.12, y: tip.y - 0.12, z: tip.z - 0.02)
      let memC1 = V3(
        x: M3Math.lerp(tipBot.x, hip.x, 0.38) + side * M3Math.lerp(0.04, 0.28, glideSpread),
        y: M3Math.lerp(tipBot.y, hip.y, 0.45) - M3Math.lerp(0.06, 0.20, glideSpread),
        z: M3Math.lerp(tipBot.z, hip.z, 0.38)
      )
      let memC2 = V3(
        x: M3Math.lerp(tipBot.x, hip.x, 0.80) + side * M3Math.lerp(0.14, 0.38, glideSpread),
        y: M3Math.lerp(tipBot.y, hip.y, 0.84) - M3Math.lerp(0.04, 0.12, glideSpread),
        z: M3Math.lerp(tipBot.z, hip.z, 0.80)
      )
      let footPt = glideSpread > 0.15
        ? V3(x: M3Math.lerp(hip.x, hindFoot.x, glideSpread), y: M3Math.lerp(hip.y, hindFoot.y, glideSpread), z: M3Math.lerp(hip.z, hindFoot.z, glideSpread))
        : hip

      return SideLandmarks(
        neck: cam.project(xformChar(shoulder)),
        l1: cam.project(xformChar(leadC1)),
        l2: cam.project(xformChar(leadC2)),
        tt: cam.project(xformChar(tipTop)),
        tc1: cam.project(xformChar(tipCap1)),
        tc2: cam.project(xformChar(tipCap2)),
        tb: cam.project(xformChar(tipBot)),
        m1: cam.project(xformChar(memC1)),
        m2: cam.project(xformChar(memC2)),
        foot: cam.project(xformChar(footPt)),
        f0: cam.project(xformChar(V3(x: side * 0.44, y: 0.06, z: 0.20))),
        fc: cam.project(xformChar(V3(x: M3Math.lerp(side * 0.48, tip.x, 0.50), y: M3Math.lerp(0.02, tip.y, 0.46), z: M3Math.lerp(0.22, tip.z, 0.50) + 0.08))),
        f1: cam.project(xformChar(V3(x: tip.x - side * 0.14, y: tip.y - 0.04, z: tip.z + 0.04)))
      )
    }

    let R = buildSide(1, paw: rPaw)
    let L = buildSide(-1, paw: lPaw)
    let rb1 = cam.project(xformChar(V3(x: M3Math.lerp(0.48, 0.88, glideSpread), y: M3Math.lerp(-0.92, -1.04, glideSpread), z: 0.04 - glideSpread * 0.22)))
    let rb2 = cam.project(xformChar(V3(x: 0.22, y: M3Math.lerp(-0.90, -0.84, glideSpread), z: 0.08 - glideSpread * 0.22)))
    let mid = cam.project(xformChar(V3(x: 0,    y: M3Math.lerp(-0.90, -0.84, glideSpread), z: 0.08 - glideSpread * 0.22)))
    let lb1 = cam.project(xformChar(V3(x: -0.22, y: M3Math.lerp(-0.90, -0.84, glideSpread), z: 0.08 - glideSpread * 0.22)))
    let lb2 = cam.project(xformChar(V3(x: -M3Math.lerp(0.48, 0.88, glideSpread), y: M3Math.lerp(-0.92, -1.04, glideSpread), z: 0.04 - glideSpread * 0.22)))

    guard !R.neck.behind, !L.neck.behind, !mid.behind else { return }

    var body = Path()
    body.move(to: R.neck.cgPoint)
    body.addCurve(to: R.tt.cgPoint, control1: R.l1.cgPoint, control2: R.l2.cgPoint)
    body.addCurve(to: R.tb.cgPoint, control1: R.tc1.cgPoint, control2: R.tc2.cgPoint)
    body.addCurve(to: R.foot.cgPoint, control1: R.m1.cgPoint, control2: R.m2.cgPoint)
    body.addCurve(to: mid.cgPoint, control1: rb1.cgPoint, control2: rb2.cgPoint)
    body.addCurve(to: L.foot.cgPoint, control1: lb1.cgPoint, control2: lb2.cgPoint)
    body.addCurve(to: L.tb.cgPoint, control1: L.m2.cgPoint, control2: L.m1.cgPoint)
    body.addCurve(to: L.tt.cgPoint, control1: L.tc2.cgPoint, control2: L.tc1.cgPoint)
    body.addCurve(to: L.neck.cgPoint, control1: L.l2.cgPoint, control2: L.l1.cgPoint)
    body.closeSubpath()

    var bCtx = ctx
    bCtx.opacity = alpha
    bCtx.fill(body, with: .color(pal.ink))

    // Inner wing-fold line
    var foldCtx = ctx
    foldCtx.blendMode = .destinationOut
    foldCtx.opacity = alpha * 0.32
    for side in [R, L] {
      guard !side.f0.behind, !side.f1.behind else { continue }
      var fold = Path()
      fold.move(to: side.f0.cgPoint)
      fold.addQuadCurve(to: side.f1.cgPoint, control: side.fc.cgPoint)
      foldCtx.stroke(fold, with: .color(.black), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
    }
  }

  private func draw3DFacialCutouts(
    layer: inout GraphicsContext,
    xformHead: (V3) -> V3,
    cam: Camera3D,
    pal: CatapultPalette,
    leftRot: Double,
    leftScale: Double,
    rightOpen: Double,
    rightWink: Double,
    dizzy: Double,
    dizzyPhase: Double,
    eyeY: Double,
    cheekSquish: Double,
    depthFlatten: Double
  ) {
    let depthScale = 0.62 * (1 - cheekSquish * 0.42) * depthFlatten
    func surfPt(_ lx: Double, _ ly: Double) -> ProjPt {
      let r2 = min(0.95, lx * lx * 0.72 + ly * ly * 0.85)
      let z = 0.06 + (sqrt(max(0.02, 1 - r2)) * depthScale + 0.03 * depthFlatten)
      return cam.project(xformHead(V3(x: lx, y: ly, z: z)))
    }

    var cutCtx = layer
    cutCtx.blendMode = .destinationOut

    func punchLoop(_ pts2D: [(Double, Double)]) {
      let proj = pts2D.map { surfPt($0.0, $0.1) }
      guard !proj.contains(where: \.behind), !proj.isEmpty else { return }
      var path = Path()
      for (i, p) in proj.enumerated() {
        if i == 0 { path.move(to: p.cgPoint) } else { path.addLine(to: p.cgPoint) }
      }
      path.closeSubpath()
      cutCtx.fill(path, with: .color(.black))
    }

    // 1. Left Eye: 4-pointed sparkle star (✦)
    let slx = (33.2 - 50.0) / 39.0
    let sly = -(54.0 + eyeY - 49.4) / 39.0
    let sRx = (9.0 / 39.0) * leftScale
    let sRy = (9.8 / 39.0) * leftScale
    let ik = 0.34
    let cl = cos(-leftRot), sl = sin(-leftRot)
    let corners: [(Double, Double)] = [
      (0, sRy), (sRx * ik, sRy * ik), (sRx, 0), (sRx * ik, -sRy * ik),
      (0, -sRy), (-sRx * ik, -sRy * ik), (-sRx, 0), (-sRx * ik, sRy * ik),
    ]
    var starPts: [(Double, Double)] = []
    for i in 0..<4 {
      let p0 = corners[i * 2], pc = corners[i * 2 + 1], p1 = corners[(i * 2 + 2) % 8]
      for s in 0..<5 {
        let u = Double(s) / 5.0, m = 1 - u
        let x = m * m * p0.0 + 2 * m * u * pc.0 + u * u * p1.0
        let y = m * m * p0.1 + 2 * m * u * pc.1 + u * u * p1.1
        starPts.append((slx + x * cl - y * sl, sly + x * sl + y * cl))
      }
    }
    punchLoop(starPts)

    // 2. Right Eye: tilted oval / happy wink (⌒) / dizzy swirl
    let erx = (66.8 - 50.0) / 39.0
    let ery = -(54.0 + eyeY - 49.4) / 39.0
    let open = max(0.10, rightOpen)
    let w = M3Math.clamp(rightWink)
    let rx = (7.4 / 39.0) * (1 + max(0, 1 - open) * 0.16 + w * 0.16)
    let ry = (8.2 / 39.0) * open
    let tr = -(8.0 * .pi / 180.0) * (1 - w * 0.45)
    let cr = cos(tr), sr = sin(tr)
    let mx: (Double, Double) -> Double = { $0 + ($1 - $0) * w }
    let k = 0.5523
    let endY = mx(0, -2.7 / 39.0), topY = mx(ry, 5.0 / 39.0), botY = mx(-ry, 0.6 / 39.0)
    let eyeSegs: [((Double, Double), (Double, Double), (Double, Double), (Double, Double))] = [
      ((-rx, endY), (-rx, mx(k * ry, 2.0 / 39.0)), (-rx * mx(k, 0.56), topY), (0, topY)),
      ((0, topY), (rx * mx(k, 0.56), topY), (rx, mx(k * ry, 2.0 / 39.0)), (rx, endY)),
      ((rx, endY), (rx * mx(1, 0.74), mx(-k * ry, -2.9 / 39.0)), (rx * mx(k, 0.46), botY), (0, botY)),
      ((0, botY), (-rx * mx(k, 0.46), botY), (-rx * mx(1, 0.74), mx(-k * ry, -2.9 / 39.0)), (-rx, endY)),
    ]
    var eyePts: [(Double, Double)] = []
    for seg in eyeSegs {
      for s in 0..<5 {
        let (x, y) = M3Math.cubicBez2D(seg.0, seg.1, seg.2, seg.3, Double(s) / 5.0)
        eyePts.append((erx + x * cr - y * sr, ery + x * sr + y * cr))
      }
    }
    punchLoop(eyePts)

    // Dizzy spiral inside right-eye cutout
    if dizzy > 0.05 {
      let centerP = surfPt(erx, ery)
      let edgeP = surfPt(erx + rx * 0.85, ery)
      let rad = hypot(Double(edgeP.x - centerP.x), Double(edgeP.y - centerP.y))
      if !centerP.behind && rad > 1.5 {
        var spiral = Path()
        var a = 0.0
        var first = true
        while a <= .pi * 3.4 {
          let rr = (a / (.pi * 3.4)) * rad * 0.76
          let px = Double(centerP.x) + cos(a + dizzyPhase) * rr
          let py = Double(centerP.y) + sin(a + dizzyPhase) * rr
          if first { spiral.move(to: CGPoint(x: px, y: py)); first = false }
          else { spiral.addLine(to: CGPoint(x: px, y: py)) }
          a += 0.24
        }
        layer.stroke(
          spiral,
          with: .color(pal.ink.opacity(dizzy)),
          style: StrokeStyle(lineWidth: CGFloat(max(1.2, rad * 0.22)), lineCap: .round)
        )
      }
    }

    // 3. Nose
    let nTop = -(60.2 + eyeY * 0.45 - 49.4) / 39.0
    let nH = (5.6 / 39.0) * (1 - cheekSquish * 0.22)
    let nW = (4.6 / 39.0) * (1 + cheekSquish * 0.38)
    let nBot = nTop - nH
    let nMid = nTop - nH * 0.34
    let noseSegs: [((Double, Double), (Double, Double), (Double, Double), (Double, Double))] = [
      ((0, nTop), (nW * 0.65, nTop), (nW * 1.06, nTop - nH * 0.10), (nW, nMid)),
      ((nW, nMid), (nW * 0.94, nTop - nH * 0.72), (nW * 0.42, nBot), (0, nBot)),
      ((0, nBot), (-nW * 0.42, nBot), (-nW * 0.94, nTop - nH * 0.72), (-nW, nMid)),
      ((-nW, nMid), (-nW * 1.06, nTop - nH * 0.10), (-nW * 0.65, nTop), (0, nTop)),
    ]
    var nosePts: [(Double, Double)] = []
    for seg in noseSegs {
      for s in 0..<4 {
        nosePts.append(M3Math.cubicBez2D(seg.0, seg.1, seg.2, seg.3, Double(s) / 4.0))
      }
    }
    punchLoop(nosePts)
  }

  private func drawLogoAt(
    ctx: GraphicsContext,
    center: CGPoint,
    width: CGFloat,
    height: CGFloat,
    pal: CatapultPalette,
    leftRot: CGFloat = 0,
    leftScale: CGFloat = 1,
    rightOpen: CGFloat = 1,
    rightWink: CGFloat = 0,
    earPerk: CGFloat = 0,
    eyeX: CGFloat = 0,
    sx: CGFloat = 1,
    sy: CGFloat = 1
  ) {
    let shape = MomongaLogoShape(
      leftEyeRotation: leftRot,
      leftEyeScale: leftScale,
      rightEyeOpenness: rightOpen,
      rightEyeWink: rightWink,
      earPerk: earPerk,
      eyeOffsetX: eyeX
    )
    var copy = ctx
    copy.translateBy(x: center.x, y: center.y)
    copy.scaleBy(x: sx, y: sy)
    let path = shape.path(in: CGRect(x: -width * 0.5, y: -height * 0.5, width: width, height: height))
    copy.fill(path, with: .color(pal.ink), style: FillStyle(eoFill: true))
  }

  private func drawSparkle(ctx: GraphicsContext, center: CGPoint, radius: CGFloat, color: Color, alpha: Double, rotation: Double = 0) {
    guard alpha > 0.01, radius > 0.3 else { return }
    let k: CGFloat = 0.26
    var p = Path()
    p.move(to: CGPoint(x: 0, y: -radius))
    p.addQuadCurve(to: CGPoint(x: radius, y: 0), control: CGPoint(x: radius * k, y: -radius * k))
    p.addQuadCurve(to: CGPoint(x: 0, y: radius), control: CGPoint(x: radius * k, y: radius * k))
    p.addQuadCurve(to: CGPoint(x: -radius, y: 0), control: CGPoint(x: -radius * k, y: radius * k))
    p.addQuadCurve(to: CGPoint(x: 0, y: -radius), control: CGPoint(x: -radius * k, y: -radius * k))
    p.closeSubpath()
    var copy = ctx
    copy.translateBy(x: center.x, y: center.y)
    copy.rotate(by: .radians(rotation))
    copy.opacity = alpha
    copy.fill(p, with: .color(color))
  }

  // Exact MomongaLogoShape perimeter sampled smoothly in centered 3D head coordinates ([-1, 1], +Y UP)
  private static func canonicalHeadOutline(earPerk: Double, cheekSquish: Double) -> [(Double, Double)] {
    let eDx = earPerk * 2.0, eDy = -earPerk * 4.5, sq = cheekSquish * 4.5
    let segs: [((Double, Double), (Double, Double), (Double, Double), (Double, Double))] = [
      ((50.0, 28.0 + cheekSquish * 1.6), (54.8, 28.0), (59.0, 29.0), (62.2, 30.8)),
      ((62.2, 30.8), (67.2 + eDx * 0.35, 21.8 + eDy * 0.5), (74.8 + eDx * 0.75, 16.2 + eDy * 0.85), (81.5 + eDx, 17.5 + eDy)),
      ((81.5 + eDx, 17.5 + eDy), (85.5 + eDx * 0.85, 20.5 + eDy * 0.65), (84.5 + eDx * 0.45, 29.0 + eDy * 0.35), (81.0 + eDx * 0.25, 35.5 + eDy * 0.2)),
      ((81.0 + eDx * 0.25, 35.5 + eDy * 0.2), (79.4, 38.8), (77.8, 41.2), (76.2, 43.2)),
      ((76.2, 43.2), (83.2 + sq, 47.6), (89.0 + sq * 1.4, 53.2), (89.0 + sq * 1.4, 59.8)),
      ((89.0 + sq * 1.4, 59.8), (89.0 + sq * 1.2, 68.0), (81.5 + sq * 0.7, 73.8), (72.0, 76.2)),
      ((72.0, 76.2), (64.5, 78.4), (56.5, 81.5 - cheekSquish * 1.5), (50.0, 81.5 - cheekSquish * 1.5)),
      ((50.0, 81.5 - cheekSquish * 1.5), (43.5, 81.5 - cheekSquish * 1.5), (35.5, 78.4), (28.0, 76.2)),
      ((28.0, 76.2), (18.5 - sq * 0.7, 73.8), (11.0 - sq * 1.2, 68.0), (11.0 - sq * 1.4, 59.8)),
      ((11.0 - sq * 1.4, 59.8), (11.0 - sq * 1.4, 53.2), (16.8 - sq, 47.6), (23.8, 43.2)),
      ((23.8, 43.2), (22.2, 41.2), (20.6, 38.8), (19.0 - eDx * 0.25, 35.5 + eDy * 0.2)),
      ((19.0 - eDx * 0.25, 35.5 + eDy * 0.2), (15.5 - eDx * 0.45, 29.0 + eDy * 0.35), (14.5 - eDx * 0.85, 20.5 + eDy * 0.65), (18.5 - eDx, 17.5 + eDy)),
      ((18.5 - eDx, 17.5 + eDy), (25.2 - eDx * 0.75, 16.2 + eDy * 0.85), (32.8 - eDx * 0.35, 21.8 + eDy * 0.5), (37.8, 30.8)),
      ((37.8, 30.8), (41.0, 29.0), (45.2, 28.0), (50.0, 28.0 + cheekSquish * 1.6)),
    ]
    var pts: [(Double, Double)] = []
    pts.reserveCapacity(segs.count * 4)
    for s in segs {
      for i in 0..<4 {
        let (sx, sy) = M3Math.cubicBez2D(s.0, s.1, s.2, s.3, Double(i) / 4.0)
        pts.append(((sx - 50.0) / 39.0, -(sy - 49.4) / 39.0))
      }
    }
    return pts
  }
}

// MARK: - Inline Candidate Pill

private struct CatapultCandidatePill: View {
  let t: Double
  let rage: Double
  let isDark: Bool
  let pal: CatapultPalette

  var body: some View {
    let committed = t >= 3.14
    let isEn = L10n.shared.isEnglish
    let fullPinyin = isEn ? "momonga!!" : "xiaofeishu!"
    let shownLen = max(2, Int(ceil(rage * Double(fullPinyin.count))))
    let typed = String(fullPinyin.prefix(min(shownLen, fullPinyin.count)))
    let activeCand = rage > 0.60 ? L("暴走打字!", "Turbo!") : L("小飞鼠", "Momonga")
    let commitText = L("小飞鼠!! 💥", "Momonga!! 💥")
    let popScale: CGFloat = committed
      ? CGFloat(1.0 + 0.16 * exp(-(t - 3.14) * 10.0))
      : CGFloat(0.92 + rage * 0.10)

    Group {
      if committed {
        Text(commitText)
          .font(.system(size: 11, weight: .semibold, design: .rounded))
          .foregroundStyle(pal.ink)
          .padding(.horizontal, 10)
          .frame(height: 21)
          .background(
            Capsule(style: .circular)
              .fill(isDark ? Color.white.opacity(0.14) : Color.white.opacity(0.95))
          )
          .overlay(
            Capsule(style: .circular).strokeBorder(pal.accent.opacity(0.55), lineWidth: 1)
          )
      } else {
        HStack(spacing: 5) {
          Text(typed)
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundStyle(pal.ink.opacity(0.84))
            .lineLimit(1)

          HStack(spacing: 3) {
            Text("1")
              .font(.system(size: 8.5, weight: .semibold))
              .foregroundStyle(Color.white.opacity(0.82))
            Text(activeCand)
              .font(.system(size: 10, weight: .semibold))
              .foregroundStyle(.white)
          }
          .padding(.horizontal, 6.5)
          .frame(height: 17)
          .background(Capsule(style: .circular).fill(pal.accent))
          .padding(2)
          .background(
            Capsule(style: .circular)
              .fill(isDark ? Color.white.opacity(0.11) : Color.white.opacity(0.92))
          )
          .overlay(
            Capsule(style: .circular)
              .strokeBorder(isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.08), lineWidth: 0.7)
          )
        }
      }
    }
    .scaleEffect(popScale)
  }
}
