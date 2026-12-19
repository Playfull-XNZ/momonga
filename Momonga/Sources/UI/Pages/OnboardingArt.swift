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

struct GuideInputMenuArt: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var scheme
  @State private var selected = false

  private var isMomongaSelected: Bool { selected || reduceMotion }

  var body: some View {
    VStack(alignment: .trailing, spacing: 6) {
      HStack(spacing: 14) {
        Spacer()
        ZStack {
          if isMomongaSelected {
            MomongaLogoShape()
              .fill(Color.primary, style: FillStyle(eoFill: true))
              .frame(width: 19, height: 15)
              .transition(.scale(scale: 0.85).combined(with: .opacity))
          } else {
            abcBadge(highlighted: false)
              .transition(.scale(scale: 0.85).combined(with: .opacity))
          }
        }
        .frame(width: 34, height: 22)
        .background(Color.fillMedium, in: Capsule())
        Image(systemName: "wifi")
        Image(systemName: "battery.75percent")
        Image(systemName: "magnifyingglass")
        Image(systemName: "switch.2")
      }
      .font(.system(size: 13.5, weight: .medium))
      .padding(.horizontal, 14)
      .padding(.vertical, 5)
      .background(Color.card, in: Capsule(style: .circular))
      .clipShape(Capsule(style: .circular))
      .overlay(Capsule(style: .circular).strokeBorder(Color.cardBorder, lineWidth: 0.75))

      VStack(spacing: 2) {
        menuRow(checked: !isMomongaSelected, highlighted: false) {
          abcBadge(highlighted: false)
        } label: {
          Text("ABC")
        }
        menuRow(checked: isMomongaSelected, highlighted: isMomongaSelected) {
          MomongaLogoShape()
            .fill(isMomongaSelected ? Color.white : Color.primary, style: FillStyle(eoFill: true))
            .frame(width: 18, height: 14.5)
        } label: {
          Text(L("小飞鼠", "Momonga"))
        }
      }
      .padding(5)
      .frame(width: 188)
      .background(Color.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.cardBorder, lineWidth: 0.75))
      .shadow(color: .black.opacity(scheme == .dark ? 0.36 : 0.10), radius: 12, y: 6)
      .padding(.trailing, 34)
    }
    .frame(width: 316)
    .accessibilityHidden(true)
    .task(id: reduceMotion) {
      guard !reduceMotion else { return }
      do { try await Task.sleep(for: .milliseconds(560)) } catch { return }
      withAnimation(.easeOut(duration: 0.26)) { selected = true }
    }
  }

  private func abcBadge(highlighted: Bool) -> some View {
    Text("A")
      .font(.system(size: 10, weight: .bold))
      .foregroundStyle(highlighted ? Color.accentColor : (scheme == .dark ? Color.black : Color.white))
      .frame(width: 22, height: 15)
      .background(
        highlighted ? Color.white : Color.primary.opacity(0.86),
        in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
      )
  }

  private func menuRow<Icon: View, Label: View>(
    checked: Bool,
    highlighted: Bool,
    @ViewBuilder icon: () -> Icon,
    @ViewBuilder label: () -> Label
  ) -> some View {
    HStack(spacing: 8) {
      Image(systemName: "checkmark")
        .font(.system(size: 11, weight: .semibold))
        .frame(width: 13)
        .opacity(checked ? 1 : 0)
      icon()
        .frame(width: 22, alignment: .center)
      label()
        .font(.system(size: 13, weight: .medium))
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 8)
    .frame(height: 29)
    .foregroundStyle(highlighted ? Color.white : Color.primary)
    .background(highlighted ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
  }
}

struct GuideSpeechDemo: View {
  @ObservedObject private var l10n = L10n.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var length = 0
  @State private var replay = 0
  private var sample: String {
    L(
      "在一个人让 AI 模仿自己的 voice 之前，他应该先经历过 finding your own voice 这个漫长、曲折，甚至常常令人难堪的过程。",
      "Before asking AI to imitate your voice, you should first go through the long, winding, and often awkward process of finding your own voice."
    )
  }

  var body: some View {
    let text = sample
    let count = reduceMotion ? text.count : min(length, text.count)
    let playing = count < text.count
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
      HStack(spacing: 14) {
        Image(systemName: "waveform").foregroundStyle(.secondary)
        Text(String(text.prefix(count)))
          .lineLimit(1)
          .truncationMode(.head)
          .frame(maxWidth: .infinity, alignment: .leading)
        Circle()
          .fill(.red)
          .frame(width: 7, height: 7)
          .opacity(playing && !reduceMotion ? (count.isMultiple(of: 2) ? 1.0 : 0.38) : 1.0)
          .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: count)
        Text("0:0\(4 * count / max(1, text.count))").font(.system(size: 14)).monospacedDigit().foregroundStyle(.secondary)
      }
      .font(.system(size: 16.5, weight: .semibold))
      .padding(.horizontal, 21)
      .frame(width: 440, height: 52)
      .background(Color.card, in: Capsule(style: .circular))
      .clipShape(Capsule(style: .circular))
      .overlay(Capsule(style: .circular).strokeBorder(Color.cardBorder, lineWidth: 0.75))
      .shadow(color: .black.opacity(0.08), radius: 12, y: 5)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(text)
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
          .disabled(playing)
        }
      }
      .font(.system(size: 12.5)).foregroundStyle(.secondary)
    }
    .task(id: "\(reduceMotion)-\(replay)-\(l10n.revision)") {
      guard !reduceMotion else { return }
      let target = sample.count
      length = 0
      for i in 1...max(1, target) {
        do { try await Task.sleep(for: .milliseconds(4200 / max(1, target))) } catch { return }
        length = i
      }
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
