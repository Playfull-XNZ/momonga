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
