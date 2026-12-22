import SwiftUI

/// The top right corner of the screen with the input menu open and 小飞鼠 selected, so the guide
/// can show where 小飞鼠 lives once it is on. Drawn with native shapes and symbols.
struct GuideInputMenuArt: View {
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let dark = scheme == .dark
    let screen = UnevenRoundedRectangle(topTrailingRadius: 16, style: .continuous)
    ZStack(alignment: .topTrailing) {
      screen.fill(LinearGradient(colors: [Color.accentColor.opacity(dark ? 0.30 : 0.20), Color.accentColor.opacity(dark ? 0.10 : 0.06)],
                                 startPoint: .topTrailing, endPoint: .bottomLeading))
      VStack(spacing: 0) {
        menuBar(dark: dark)
        HStack {
          Spacer()
          menu(dark: dark)
            .padding(.trailing, 58)
        }
        .padding(.top, 3)
        Spacer(minLength: 0)
      }
    }
    .clipShape(screen)
    .overlay(screen.strokeBorder(Color.cardBorder))
    .frame(width: 400, height: 112)
    // A corner of the screen: it fades out to the left and to the bottom.
    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.3)],
                         startPoint: .leading, endPoint: .trailing))
    .mask(LinearGradient(stops: [.init(color: .black, location: 0.6), .init(color: .clear, location: 1)],
                         startPoint: .top, endPoint: .bottom))
    .accessibilityHidden(true)
  }

  private func menuBar(dark: Bool) -> some View {
    HStack(spacing: 14) {
      Spacer()
      Image(systemName: "wifi")
      Image(systemName: "battery.75percent")
      // The input menu, open.
      MomongaLogoShape()
        .fill(Color.primary, style: FillStyle(eoFill: true))
        .frame(width: 18, height: 18 / MomongaLogoShape.aspect)
        .frame(width: 30, height: 20)
        .background(Color.primary.opacity(dark ? 0.22 : 0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
      Text(L("周二 9:41", "Tue 9:41"))
        .monospacedDigit()
        .padding(.trailing, 12)
    }
    .font(.system(size: 12, weight: .medium))
    .foregroundStyle(.primary)
    .frame(height: 26)
    .background(dark ? Color.black.opacity(0.32) : Color.white.opacity(0.62))
  }

  private func menu(dark: Bool) -> some View {
    VStack(alignment: .leading, spacing: 1) {
      menuItem(checked: true, title: L("小飞鼠", "Momonga")) {
        MomongaLogoShape()
          .fill(Color.primary, style: FillStyle(eoFill: true))
          .frame(width: 14, height: 14 / MomongaLogoShape.aspect)
      }
      menuItem(checked: false, title: "ABC") {
        Text("A").font(.system(size: 10, weight: .bold))
      }
    }
    .padding(5)
    .frame(width: 150, alignment: .leading)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    .shadow(color: .black.opacity(dark ? 0.35 : 0.14), radius: 8, y: 4)
  }

  private func menuItem<Icon: View>(checked: Bool, title: String, @ViewBuilder icon: () -> Icon) -> some View {
    HStack(spacing: 7) {
      Image(systemName: "checkmark")
        .font(.system(size: 10, weight: .bold))
        .opacity(checked ? 1 : 0)
        .frame(width: 12)
      icon()
        .frame(width: 18, height: 14)
      Text(title)
        .font(.system(size: 13, weight: checked ? .semibold : .regular))
      Spacer(minLength: 0)
    }
    .foregroundStyle(.primary)
    .padding(.horizontal, 6)
    .frame(height: 24)
    .background(checked ? Color.accentColor.opacity(dark ? 0.32 : 0.16) : .clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous))
  }

  private var dark: Bool { scheme == .dark }
}
