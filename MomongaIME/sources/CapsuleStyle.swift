import AppKit

/// Identity is the layout cache key. Replace the whole style when the appearance changes.
final class CapsuleStyle {
  let appearance: CandidateAppearance
  let capsulePlacement: CandidateAppearance.Placement
  let capsuleWidth: CGFloat
  let capsuleHeight: CGFloat
  let capsuleShowChevron: Bool
  static let compositionGap: CGFloat = 6
  // The window adds a one-pixel outline outside the content on Retina.
  let capsuleInset: CGFloat = 2
  let capsuleItemPaddingX: CGFloat = 4.5
  // Shift numbered items within their existing hit areas.
  let numberLeadingPadding: CGFloat = 3
  let capsuleItemSpacing: CGFloat = 4
  let capsuleLabelGap: CGFloat = 5
  let capsuleExpandRows = 5
  let capsuleGridColumns: Int
  let expandedPillHeight: CGFloat
  let expandedPaddingX: CGFloat = 6
  var expandedUsableWidth: CGFloat { capsuleWidth - expandedPaddingX * 2 - 8 }

  var capsuleSelectionColor: NSColor { appearance.accentFill }
  var resolvedCandidateTextColor: NSColor { .labelColor }
  var resolvedHighlightedCandidateTextColor: NSColor { .white }
  var resolvedLabelColor: NSColor { .secondaryLabelColor }
  var resolvedHighlightedLabelColor: NSColor { resolvedHighlightedCandidateTextColor.withAlphaComponent(0.84) }

  let font: NSFont
  let capsuleLabelFont: NSFont
  let firstCandidateInset: CGFloat

  init(appearance: CandidateAppearance = .init()) {
    let value = appearance.normalized
    self.appearance = value
    capsulePlacement = .init(rawValue: value.capsulePlacement) ?? .auto
    capsuleWidth = CGFloat(value.capsuleWidth)
    capsuleHeight = CGFloat(value.capsuleHeight)
    capsuleShowChevron = value.capsuleShowChevron
    let size = CGFloat(value.fontPoint)
    font = NSFont(name: value.fontFace, size: size)
      ?? NSFont(name: CandidateAppearance().fontFace, size: size)
      ?? NSFont.systemFont(ofSize: size)
    capsuleLabelFont = NSFont.monospacedDigitSystemFont(ofSize: max(8, (size * 0.54).rounded()), weight: .medium)
    // A column must fit both its selection key and glyph, even at the narrowest width.
    let glyph = ("需" as NSString).size(withAttributes: [.font: font])
    let label = ("8" as NSString).size(withAttributes: [.font: capsuleLabelFont])
    firstCandidateInset = capsuleInset + numberLeadingPadding + label.width + capsuleLabelGap
    expandedPillHeight = max(26, ceil(glyph.height) + 2)
    let minimum = max(expandedPillHeight, ceil(glyph.width) + ceil(label.width) + capsuleLabelGap + 2 * capsuleItemPaddingX)
    let usable = capsuleWidth - expandedPaddingX * 2 - 8
    capsuleGridColumns = min(6, max(1, Int(usable / (minimum + 4))))
  }
}

// Both the AppKit input method and the SwiftUI dictation panel use these values.
extension CandidateAppearance {
  var nsAppearance: NSAppearance? {
    switch mode {
    case .system: return nil
    case .light: return NSAppearance(named: .aqua)
    case .dark: return NSAppearance(named: .darkAqua)
    }
  }

  var accentColor: NSColor { accent.color }

  // The yellow swatch is brighter than the solid selection behind white type.
  var accentFill: NSColor {
    if accent == .yellow { return .momongaSelectionYellow }
    if accent == .system { return .momongaSystemSelection }
    return accentColor
  }

  func cornerRadius(for height: CGFloat) -> CGFloat {
    shape == .capsule ? height / 2 : min(14, (height * 0.285).rounded())
  }
}

extension CandidateAppearance.Accent {
  var color: NSColor {
    guard let rgb else { return .controlAccentColor }
    func component(_ shift: Int) -> CGFloat { CGFloat((rgb >> shift) & 255) / 255 }
    return NSColor(srgbRed: component(16), green: component(8), blue: component(0), alpha: 1)
  }
}

private extension NSColor {
  static let momongaSelectionYellow = NSColor(srgbRed: 0.79, green: 0.61, blue: 0.05, alpha: 1)
  static let momongaSystemSelection = NSColor(name: nil) { appearance in
    var resolved: NSColor?
    appearance.performAsCurrentDrawingAppearance {
      resolved = NSColor.controlAccentColor.usingColorSpace(.sRGB)
    }
    guard let color = resolved else { return .controlAccentColor }
    // Both light and dark system yellows share this hue.
    return (0.11...0.16).contains(color.hueComponent) && color.saturationComponent > 0.5
      ? .momongaSelectionYellow : color
  }
}

extension CandidateAppearance.Glass {
  // On macOS 27, .clear blurs fine detail more than .regular. Scaling just the
  // regular material reduces its blur footprint while retaining edge refraction.
  static let materialScale: CGFloat = 2

  private static let rim = CGGradient(colorSpace: CGColorSpaceCreateDeviceGray(),
                                      colorComponents: [1, 0.78, 1, 0.11, 1, 0, 1, 0.06, 1, 0.60],
                                      locations: nil, count: 5)

  // Two glints on opposite edges, independent of bar length. Let the system refract the backdrop.
  static func drawRim(in context: CGContext, bounds: CGRect, radius: CGFloat, flipped: Bool) {
    guard let rim, bounds.width > 2, bounds.height > 2 else { return }
    let inset: CGFloat = 0.5
    let r = max(0, radius - inset)
    context.saveGState()
    defer { context.restoreGState() }
    context.addPath(CGPath(roundedRect: bounds.insetBy(dx: inset, dy: inset),
                           cornerWidth: r, cornerHeight: r, transform: nil))
    context.setLineWidth(2 * inset)
    context.replacePathWithStrokedPath()
    context.clip()
    let dy = bounds.height * 0.75
    let dx = dy * 0.5 * bounds.height / bounds.width
    let start = CGPoint(x: bounds.midX - dx, y: bounds.midY + (flipped ? -dy : dy))
    let end = CGPoint(x: bounds.midX + dx, y: bounds.midY + (flipped ? dy : -dy))
    context.drawLinearGradient(rim, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
  }

  // Leave clear glass untinted. Increase contrast behind the text, never on the window.
  var overlayColor: NSColor {
    switch self {
    case .clear: return .clear
    case .regular: return .windowBackgroundColor.withAlphaComponent(0.32)
    case .dense: return .windowBackgroundColor.withAlphaComponent(0.72)
    }
  }
}
