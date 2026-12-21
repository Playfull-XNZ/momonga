import SwiftUI

// MARK: - Keycap

enum KeyCapSize {
  case small, regular, large

  var side: CGFloat {
    switch self {
    case .small: return 22
    case .regular: return 30
    case .large: return 52
    }
  }
  var font: CGFloat {
    switch self {
    case .small: return 11
    case .regular: return 14
    case .large: return 22
    }
  }
  var radius: CGFloat {
    switch self {
    case .small: return 5
    case .regular: return 7
    case .large: return 11
    }
  }
  var depth: CGFloat {
    switch self {
    case .small: return 1
    case .regular: return 1
    case .large: return 2
    }
  }
  var spacing: CGFloat {
    switch self {
    case .small: return 3
    case .regular: return 5
    case .large: return 10
    }
  }
}

struct KeyCap: View {
  let label: String
  var size: KeyCapSize = .regular
  @Environment(\.colorScheme) private var scheme
  @Environment(\.displayScale) private var displayScale

  private var isDark: Bool { scheme == .dark }

  /// 左⌘ or R⌥: one side's modifier, drawn with its side in the corner when large.
  private var sided: (side: String, symbol: String)? {
    guard label.count == 2, let side = label.first, let symbol = label.last,
          "左右LR".contains(side), "⌃⌥⇧⌘".contains(symbol) else { return nil }
    return (String(side), String(symbol))
  }

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: size.radius, style: .continuous)
    Group {
      if label == "Fn" && size == .large {
        ZStack {
          Text("fn")
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(.top, 7)
            .padding(.trailing, 8)
          Image(systemName: "globe")
            .font(.system(size: 13.5, weight: .regular))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(.bottom, 7)
            .padding(.leading, 8)
        }
        .foregroundStyle(isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.74))
        .frame(width: size.side, height: size.side)
      } else if let sided, size == .large {
        ZStack {
          Text(sided.side)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(isDark ? Color.white.opacity(0.58) : Color.black.opacity(0.48))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(.top, 7)
            .padding(.trailing, 8.5)
          Text(sided.symbol)
            .font(.system(size: 20, weight: .regular, design: .rounded))
            .foregroundStyle(isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.76))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(.bottom, 6)
            .padding(.leading, 9)
        }
        .frame(width: 62, height: size.side)
      } else {
        let displayLabel = label == "Fn" ? "fn" : label
        Text(displayLabel)
          .font(.system(size: displayLabel.count > 1 ? size.font * 0.72 : size.font, weight: .medium, design: .rounded))
          .foregroundStyle(isDark ? Color.white.opacity(0.92) : Color.black.opacity(0.74))
          .padding(.horizontal, displayLabel.count > 1 ? size.side * 0.28 : 0)
          .frame(minWidth: size.side, minHeight: size.side)
      }
    }
    .background {
        ZStack {
          // Bottom lip for subtle keycap depth.
          shape
            .fill(isDark ? Color.black.opacity(0.45) : Color.black.opacity(0.11))
            .offset(y: size.depth)
          shape.fill(isDark ? Color(white: 0.24) : Color.white)
          shape.strokeBorder(
            isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.09),
            lineWidth: 1 / max(displayScale, 1)
          )
        }
        .compositingGroup()
        .shadow(color: .black.opacity(isDark ? 0.24 : 0.06), radius: size == .large ? 4 : 1.5, y: size == .large ? 2 : 1)
      }
      .padding(.bottom, size.depth)
  }
}

struct KeyCapsRow: View {
  let parts: [String]
  var size: KeyCapSize = .regular

  var body: some View {
    HStack(spacing: size.spacing) {
      ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
        KeyCap(label: part, size: size)
      }
    }
  }
}

// MARK: - Flow layout (chips)

struct FlowLayout: Layout {
  var spacing: CGFloat = 8
  var lineSpacing: CGFloat = 8

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let maxWidth = proposal.width ?? .infinity
    var x: CGFloat = 0
    var y: CGFloat = 0
    var lineHeight: CGFloat = 0
    var widest: CGFloat = 0
    for view in subviews {
      let raw = view.sizeThatFits(ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil))
      let w = min(raw.width, maxWidth)
      let size = CGSize(width: w, height: raw.height)
      if x > 0 && x + size.width > maxWidth {
        y += lineHeight + lineSpacing
        x = 0
        lineHeight = 0
      }
      x += size.width + spacing
      lineHeight = max(lineHeight, size.height)
      widest = max(widest, x - spacing)
    }
    return CGSize(width: proposal.width ?? widest, height: y + lineHeight)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var x = bounds.minX
    var y = bounds.minY
    var lineHeight: CGFloat = 0
    for view in subviews {
      let raw = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
      let size = CGSize(width: min(raw.width, bounds.width), height: raw.height)
      if x > bounds.minX && x + size.width > bounds.maxX {
        y += lineHeight + lineSpacing
        x = bounds.minX
        lineHeight = 0
      }
      view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
      x += size.width + spacing
      lineHeight = max(lineHeight, size.height)
    }
  }
}
