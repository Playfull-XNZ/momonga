import SwiftUI

struct PinyinSchemeGuide: View {
  var canApply = true
  var pending: Binding<Bool> = .constant(false)

  var body: some View {
    PinyinSchemeRow(canApply: canApply, guided: true, pending: pending)
  }
}

struct GuideChoiceCard: View {
  let symbol: String
  let title: String
  let status: String
  var inUse = false
  let audience: String
  let benefit: String
  let tradeoff: String
  let selected: Bool
  var compact = false
  let action: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.isEnabled) private var isEnabled
  @State private var hovering = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
    Button(action: action) {
      VStack(alignment: .leading, spacing: compact ? 10 : 14) {
        HStack(spacing: compact ? 8 : 10) {
          Image(systemName: symbol)
            .font(.system(size: compact ? 17 : 19, weight: .medium))
            .frame(width: compact ? 34 : 38, height: compact ? 34 : 38)
            .foregroundStyle(selected ? Color.accentColor : .secondary)
            .background(selected ? Color.accentColor.opacity(0.11) : Color.fillMedium,
                        in: RoundedRectangle(cornerRadius: compact ? 9.5 : 11, style: .continuous))
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 2) {
            Text(title)
              .font(.system(size: compact ? 14.5 : 16, weight: .semibold))
              .lineLimit(1)
              .minimumScaleFactor(0.8)
            Text(status)
              .font(.system(size: 11.5, weight: .medium))
              .foregroundStyle(inUse ? Color.ok : .secondary)
              .lineLimit(1)
              .minimumScaleFactor(0.85)
          }
          Spacer(minLength: 0)
          Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: compact ? 18 : 19, weight: .medium))
            .foregroundStyle(selected ? Color.accentColor : .secondary.opacity(0.45))
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            .accessibilityHidden(true)
        }
        Text(audience)
          .font(.system(size: compact ? 13 : 14, weight: .semibold))
          .lineLimit(compact ? 1 : 2)
          .minimumScaleFactor(0.85)
          .fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: compact ? 6 : 7) {
          feature("checkmark", benefit)
          feature("info.circle", tradeoff)
        }
      }
      .multilineTextAlignment(.leading)
      .padding(compact ? 14 : 18)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(shape.fill(selected ? Color.accentColor.opacity(0.06) : hovering ? Color.fillSubtle : .clear))
      .cardSurface()
      .overlay {
        shape.strokeBorder(selected ? Color.accentColor : hovering ? Color.cardBorderHover : .clear,
                           lineWidth: selected ? 1.6 : 1)
      }
      .contentShape(shape)
      .opacity(isEnabled ? 1 : 0.48)
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .onHover { hovering = $0 }
    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selected)
    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
  }

  private func feature(_ symbol: String, _ text: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 7) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .medium))
        .frame(width: 13)
        .accessibilityHidden(true)
      Text(text)
        .font(.system(size: 12.5))
        .fixedSize(horizontal: false, vertical: true)
    }
    .foregroundStyle(.secondary)
  }
}
