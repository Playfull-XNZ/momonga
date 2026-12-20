import AVFoundation
import SwiftUI

struct GuideWelcomeArt: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var arrived = false

  var body: some View {
    ZStack {
      ForEach([1.0, 1.36], id: \.self) { scale in
        Ellipse()
          .stroke(Color.accentColor.opacity(0.16 / scale), lineWidth: 1)
          .frame(width: 304 * scale, height: 111 * scale)
          .rotationEffect(.degrees(-9))
      }
      token(-155, -24, -12) { Text("中") }
      token(144, 27, 12) { Image(systemName: "waveform") }
      token(-101, 53, 8, size: 34) { Text("A") }
      token(96, -58, -7, size: 34) { Image(systemName: "mic.fill") }
      MomongaMark(size: 102)
        .shadow(color: Color.accentColor.opacity(0.18), radius: 22, y: 12)
        .rotationEffect(.degrees(arrived || reduceMotion ? 0 : -12))
        .offset(y: arrived || reduceMotion ? 0 : 18)
        .animation(reduceMotion ? nil : .spring(duration: 0.75, bounce: 0.36), value: arrived)
    }
    .frame(height: 184)
    .accessibilityHidden(true)
    .onAppear { arrived = true }
  }

  private func token<Content: View>(_ x: CGFloat, _ y: CGFloat, _ angle: Double, size: CGFloat = 46,
                                    @ViewBuilder content: () -> Content) -> some View {
    let expanded = arrived || reduceMotion
    return content()
      .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
      .foregroundStyle(Color.accentColor)
      .frame(width: size, height: size)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: size * 0.29, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: size * 0.29).strokeBorder(Color.cardBorder))
      .shadow(color: .black.opacity(0.08), radius: 6, y: 4)
      .rotationEffect(.degrees(expanded ? angle : 0))
      .scaleEffect(expanded ? 1 : 0.55)
      .offset(x: expanded ? x : 0, y: expanded ? y : 0)
      .animation(reduceMotion ? nil : .spring(duration: 0.74, bounce: 0.27).delay(x < 0 ? 0.06 : 0.13), value: arrived)
  }
}

struct GuideSpeechDemo: View {
  @ObservedObject private var l10n = L10n.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var demo = DictationDemo()
  @State private var replay = 0

  var body: some View {
    let count = demo.step
    VStack(spacing: 22) {
      HStack(spacing: 4) {
        ForEach(0..<35, id: \.self) { index in
          let envelope = 1 - abs(Double(index - 17)) / 18
          let amplitude = abs(sin(Double(index) * 1.2 + Double(count))) * envelope
          Capsule()
            .fill(Color.accentColor.opacity(0.4 + envelope * 0.6))
            .frame(width: 4, height: 6 + 54 * amplitude)
        }
      }
      .frame(height: 62)
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: count)
      .accessibilityHidden(true)
      VoicePillPreview(appearance: .init(), demo: demo)
        .task(id: "\(reduceMotion)-\(replay)") { await demo.play(reduceMotion: reduceMotion) }
        .frame(height: 52)
      HStack(spacing: 10) {
        Text(L("听写演示 · 未访问麦克风", "Dictation preview · Microphone not in use"))
        if !reduceMotion {
          Button {
            replay += 1
          } label: {
            Image(systemName: "arrow.clockwise")
          }
          .buttonStyle(.plain)
          .help(L("重播演示", "Replay Preview"))
          .accessibilityLabel(L("重播演示", "Replay Preview"))
          .disabled(demo.playing)
        }
      }
      .font(.system(size: 12.5)).foregroundStyle(.secondary)
    }
  }
}

struct GuideMicArt: View {
  let status: AVAuthorizationStatus
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.appearsActive) private var appearsActive
  @State private var startedAt = Date()

  private var authorized: Bool { status == .authorized }
  private var blocked: Bool { status == .denied || status == .restricted }

  var body: some View {
    let tint: Color = authorized ? .ok : (blocked ? .warn : .accentColor)
    let animateRipples = !reduceMotion && status == .notDetermined && appearsActive
    ZStack {
      if animateRipples {
        TimelineView(.animation) { timeline in
          let elapsed = max(0, timeline.date.timeIntervalSince(startedAt))
          Canvas { ctx, size in
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let period = 2.4
            for ring in 0..<2 {
              let phase = ((elapsed + Double(ring) * (period * 0.5)).truncatingRemainder(dividingBy: period)) / period
              let eased = 1 - pow(1 - phase, 2.2)
              let radius = 37.0 + eased * 18.0
              let opacity = (1 - phase) * 0.28
              let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
              ctx.stroke(Path(ellipseIn: rect), with: .color(tint.opacity(opacity)), lineWidth: 1.5)
            }
          }
        }
      } else if authorized || blocked {
        Circle()
          .stroke(tint.opacity(0.22), lineWidth: 1.5)
          .frame(width: 96, height: 96)
      }
      Circle()
        .fill(tint.opacity(0.11))
        .frame(width: 76, height: 76)
      Image(systemName: authorized ? "mic.fill" : (blocked ? "mic.slash.fill" : "mic"))
        .font(.system(size: 34, weight: .medium))
        .foregroundStyle(tint)
        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
    }
    .frame(width: 116, height: 116)
    .accessibilityHidden(true)
    .onAppear { startedAt = Date() }
  }
}
