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
  @State private var selected = false

  var body: some View {
    VStack(alignment: .trailing, spacing: 6) {
      HStack(spacing: 16) {
        Spacer()
        Image(systemName: "character.bubble")
          .padding(.horizontal, 9).padding(.vertical, 6)
          .background(Color.fillMedium, in: RoundedRectangle(cornerRadius: 7))
        Image(systemName: "wifi")
        Image(systemName: "battery.75percent")
        Image(systemName: "magnifyingglass")
        Image(systemName: "switch.2")
      }
      .font(.system(size: 14, weight: .medium))
      .padding(.horizontal, 16).padding(.vertical, 4)
      .background(.regularMaterial, in: Capsule())
      VStack(spacing: 2) {
        HStack(spacing: 9) {
          Image(systemName: "a.square")
          Text("ABC")
          Spacer()
        }
        .padding(.horizontal, 10).frame(height: 30)
        HStack(spacing: 9) {
          MomongaLogoShape().fill(style: FillStyle(eoFill: true)).frame(width: 16, height: 14)
          Text(L("小飞鼠", "Momonga"))
          Spacer()
          Image(systemName: "checkmark").opacity(selected || reduceMotion ? 1 : 0)
        }
        .padding(.horizontal, 10).frame(height: 30)
        .foregroundStyle(selected || reduceMotion ? Color.white : Color.primary)
        .background((selected || reduceMotion ? Color.accentColor : .clear), in: RoundedRectangle(cornerRadius: 8))
      }
      .padding(5).frame(width: 176)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
      .shadow(color: .black.opacity(0.12), radius: 12, y: 6)
      .padding(.trailing, 29)
    }
    .frame(width: 308)
    .accessibilityHidden(true)
    .task(id: reduceMotion) {
      guard !reduceMotion else { return }
      do { try await Task.sleep(for: .milliseconds(520)) } catch { return }
      withAnimation(.easeOut(duration: 0.25)) { selected = true }
    }
  }
}

struct GuideSpeechDemo: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var length = 0
  @State private var replay = 0
  private var sample: String { L("今天下午三点，我们在楼下见。", "Let’s meet downstairs at three.") }

  var body: some View {
    let count = reduceMotion ? sample.count : min(length, sample.count)
    let playing = count < sample.count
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
        Text(String(sample.prefix(count))).frame(maxWidth: .infinity, alignment: .leading)
        Circle()
          .fill(.red)
          .frame(width: 7, height: 7)
          .opacity(playing && !reduceMotion ? (count.isMultiple(of: 2) ? 1.0 : 0.38) : 1.0)
          .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: count)
        Text("0:0\(5 * count / sample.count)").font(.system(size: 14)).monospacedDigit().foregroundStyle(.secondary)
      }
      .font(.system(size: 17, weight: .semibold))
      .padding(.horizontal, 21)
      .frame(width: 427, height: 52)
      .background(Color.card, in: Capsule(style: .circular))
      .clipShape(Capsule(style: .circular))
      .overlay(Capsule(style: .circular).strokeBorder(Color.cardBorder, lineWidth: 0.75))
      .shadow(color: .black.opacity(0.08), radius: 12, y: 5)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(sample)
      HStack(spacing: 10) {
        Text(L("听写示例 · 未使用麦克风", "Demo · Microphone off"))
        if !reduceMotion {
          Button {
            replay += 1
          } label: {
            Image(systemName: "arrow.clockwise")
          }
          .buttonStyle(.plain)
          .help(L("重播示例", "Replay demo"))
          .accessibilityLabel(L("重播示例", "Replay demo"))
          .disabled(playing)
        }
      }
      .font(.system(size: 12.5)).foregroundStyle(.secondary)
    }
    .task(id: reduceMotion ? -1 : replay) {
      guard !reduceMotion else { return }
      length = 0
      for i in 1...sample.count {
        do { try await Task.sleep(for: .milliseconds(5000 / sample.count)) } catch { return }
        length = i
      }
    }
  }
}

struct GuideMicArt: View {
  let authorized: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var startedAt = Date()

  var body: some View {
    let tint: Color = authorized ? .ok : .accentColor
    ZStack {
      if !reduceMotion {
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
      }
      Circle()
        .fill(tint.opacity(0.11))
        .frame(width: 76, height: 76)
      Image(systemName: authorized ? "mic.fill" : "mic")
        .font(.system(size: 34, weight: .medium))
        .foregroundStyle(tint)
        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
    }
    .frame(width: 116, height: 116)
    .accessibilityHidden(true)
    .onAppear { startedAt = Date() }
  }
}
