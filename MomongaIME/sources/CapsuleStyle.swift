import AppKit

/// Built into both executables. Create a new style when settings change, since
/// the renderer reuses the measured row while the style identity stays the same.
class CapsuleStyle {
  static let defaultWidth = 397
  static let defaultHeight = 28
  static let defaultFontFace = "PingFangSC-Regular"
  static let defaultFontPoint = 16

  var capsuleWidth = CGFloat(CapsuleStyle.defaultWidth)
  var capsuleHeight = CGFloat(CapsuleStyle.defaultHeight)
  var capsuleShowChevron = true
  var capsuleInset: CGFloat = 2.5
  var capsuleItemPaddingX: CGFloat = 4.5
  var capsuleItemSpacing: CGFloat = 4
  var capsuleLabelGap: CGFloat = 5
  var capsuleExpandRows = 5
  var capsuleGridColumns = 6
  var baseOffset: CGFloat = 0
  var showsLabels: Bool { true }

  var native = true
  var backgroundColor: NSColor = .windowBackgroundColor
  var capsuleSelectionColor: NSColor? { .controlAccentColor }
  var resolvedCandidateTextColor: NSColor { .labelColor }
  var resolvedHighlightedCandidateTextColor: NSColor { .white }
  var resolvedLabelColor: NSColor { .secondaryLabelColor }
  var resolvedHighlightedLabelColor: NSColor { .white.withAlphaComponent(0.84) }

  var font: NSFont
  lazy var capsuleLabelFont = NSFont.monospacedDigitSystemFont(
    ofSize: max(8, (font.pointSize * 0.54).rounded()), weight: .medium
  )

  init(fontFace: String = CapsuleStyle.defaultFontFace, fontPoint: Int = CapsuleStyle.defaultFontPoint) {
    let size = CGFloat(fontPoint)
    font = NSFont(name: fontFace, size: size)
      ?? NSFont(name: CapsuleStyle.defaultFontFace, size: size)
      ?? NSFont.systemFont(ofSize: size)
  }
}
