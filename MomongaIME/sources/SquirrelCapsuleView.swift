//
//  SquirrelCapsuleView.swift
//  Squirrel
//
//  Native macOS Liquid Glass concentric capsule candidate bar & Apple-style expandable grid.
//

import AppKit
import QuartzCore

struct CapsuleCandidateItem: Equatable {
  let globalIndex: Int
  let text: String
  // Rime supplies its own selection keys for non-inline clients.
  var label: String? = nil
}

struct CapsuleRowLayout: Equatable {
  let items: [CapsuleCandidateItem]
  let isSingleCharGrid: Bool
}

private final class CapsuleContentOverlayView: NSView {
  weak var owner: SquirrelCapsuleView?
  override var isFlipped: Bool { true }
  override func draw(_ dirtyRect: NSRect) {
    owner?.drawOverlay(in: bounds)
  }
}

final class SquirrelCapsuleView: NSView {
  enum HitTarget: Equatable {
    case candidate(row: Int, col: Int, globalIndex: Int)
    case chevron
  }

  private struct DrawnSlot {
    let row: Int
    let col: Int
    let globalIndex: Int
    let label: String
    let explicitLabel: Bool
    let text: String
    let pillRect: NSRect
    let labelRect: NSRect
    let textRect: NSRect
  }

  private var theme = CapsuleStyle()
  private var drawnRows: [CapsuleRowLayout] = []
  private var drawnSlots: [DrawnSlot] = []
  private var isExpanded: Bool = false
  private var activeRow: Int = 0
  private var activeCol: Int = 0
  private var scrollTopRow: Int = 0
  private var totalRows: Int = 0
  private var visibleRowCount: Int = 1
  private var hoveredTarget: HitTarget?
  private var hasMoreCandidates: Bool = false
  private var chevronPointsUp: Bool = false
  private var showChevron: Bool = true
  private var dividerX: CGFloat = 0
  private var chevronRect: NSRect = .zero
  private var rowDividerYs: [CGFloat] = []
  private var statusText: String?
  private(set) var fittedSize: NSSize = .zero

  #if MOMONGA_TESTS || PANEL_TESTS
  var selectedTextX: CGFloat? {
    drawnSlots.first { $0.row == activeRow && $0.col == activeCol }?.textRect.minX
  }
  var selectionFrame: NSRect? { highlightPillLayer.isHidden ? nil : highlightPillLayer.frame }
  #endif
  private let highlightPillLayer = CALayer()
  private let overlayView = CapsuleContentOverlayView(frame: .zero)

  private let chevronAreaWidth: CGFloat = 28.0
  private var expandedRowHeight: CGFloat { theme.expandedPillHeight + 7 }
  private let expandedPaddingY: CGFloat = 5.0

  override var isFlipped: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layer?.backgroundColor = NSColor.clear.cgColor
    layer?.masksToBounds = true
    layer?.isGeometryFlipped = true

    highlightPillLayer.cornerCurve = .continuous
    highlightPillLayer.isHidden = true
    highlightPillLayer.zPosition = -1
    layer?.addSublayer(highlightPillLayer)

    overlayView.owner = self
    overlayView.wantsLayer = true
    overlayView.layer?.backgroundColor = NSColor.clear.cgColor
    overlayView.layer?.zPosition = 1
    overlayView.autoresizingMask = [.width, .height]
    addSubview(overlayView)
    NotificationCenter.default.addObserver(self, selector: #selector(systemColorsChanged),
                                           name: NSColor.systemColorsDidChangeNotification, object: nil)
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func layout() {
    super.layout()
    overlayView.frame = bounds
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    systemColorsChanged()
  }

  @objc private func systemColorsChanged() {
    overlayView.needsDisplay = true
    guard !highlightPillLayer.isHidden else { return }
    var resolvedCGColor: CGColor?
    effectiveAppearance.performAsCurrentDrawingAppearance {
      resolvedCGColor = theme.capsuleSelectionColor.cgColor
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    highlightPillLayer.backgroundColor = resolvedCGColor
    CATransaction.commit()
  }

  // MARK: - Dynamic Row Packing (shared with controller for keyboard navigation)

  static func packRows(
    items: [CapsuleCandidateItem],
    theme: CapsuleStyle,
    expanded: Bool
  ) -> [CapsuleRowLayout] {
    guard !items.isEmpty else { return [] }

    let textAttrs: [NSAttributedString.Key: Any] = [.font: theme.font]
    let labelAttrs: [NSAttributedString.Key: Any] = [.font: theme.capsuleLabelFont]
    let barHeight = barHeight(for: theme)
    let inset = theme.capsuleInset
    let pillHeight = max(16, barHeight - inset * 2)
    let padX = theme.capsuleItemPaddingX
    let itemSpacing = theme.capsuleItemSpacing
    let labelGap = theme.capsuleLabelGap
    let maxLabelWidth = ceil(("8" as NSString).size(withAttributes: labelAttrs).width)
    let targetWidth = max(240, theme.capsuleWidth)

    let collapsedUsableWidth = targetWidth - inset - 6.0 - (theme.capsuleShowChevron ? 28.0 : inset)
    let expandedUsableWidth = theme.expandedUsableWidth
    let gridCols = theme.capsuleGridColumns

    func measuredSlotWidth(for item: CapsuleCandidateItem) -> CGFloat {
      let clean = item.text.precomposedStringWithCanonicalMapping
      let labelWidth = item.label.map { ceil(($0 as NSString).size(withAttributes: labelAttrs).width) } ?? maxLabelWidth
      let tw = ceil((clean as NSString).size(withAttributes: textAttrs).width)
      return max(expanded ? theme.expandedPillHeight : pillHeight, ceil(padX + labelWidth + labelGap + tw + padX))
    }

    func fitsGrid(_ item: CapsuleCandidateItem) -> Bool {
      guard item.text.count == 1 else { return false }
      // Common Han characters use the grid's precomputed full-width advance.
      if item.label == nil, item.text.unicodeScalars.count == 1,
         let scalar = item.text.unicodeScalars.first, (0x4e00...0x9fff).contains(scalar.value) { return true }
      return measuredSlotWidth(for: item) + 4 <= floor(expandedUsableWidth / CGFloat(gridCols))
    }

    var rows: [CapsuleRowLayout] = []
    var idx = 0

    while idx < items.count {
      let rowIndex = rows.count
      let usableWidth = (rowIndex == 0 && !expanded) ? collapsedUsableWidth : expandedUsableWidth

      if expanded && fitsGrid(items[idx]) {
        var rowItems: [CapsuleCandidateItem] = []
        var j = idx
        while j < items.count && rowItems.count < gridCols && fitsGrid(items[j]) {
          rowItems.append(items[j])
          j += 1
        }
        rows.append(CapsuleRowLayout(items: rowItems, isSingleCharGrid: true))
        idx = j
        continue
      }

      var rowItems: [CapsuleCandidateItem] = []
      var usedWidth: CGFloat = 0
      let maxPerRow = 9
      let spacing = expanded ? max(8.0, itemSpacing + 4.0) : itemSpacing

      while idx < items.count && rowItems.count < maxPerRow {
        let item = items[idx]
        let slotW = measuredSlotWidth(for: item)
        let needed = rowItems.isEmpty ? slotW : (spacing + slotW)
        if !rowItems.isEmpty && usedWidth + needed > usableWidth {
          break
        }
        rowItems.append(item)
        usedWidth += needed
        idx += 1
      }
      rows.append(CapsuleRowLayout(items: rowItems, isSingleCharGrid: false))

      if !expanded {
        break
      }
    }

    return rows
  }

  static func barHeight(for theme: CapsuleStyle) -> CGFloat {
    let sample = ("需" as NSString).size(withAttributes: [.font: theme.font])
    return resolvedBarHeight(for: theme, fontHeight: ceil(sample.height))
  }

  static func resolvedBarHeight(for theme: CapsuleStyle, fontHeight: CGFloat) -> CGFloat {
    let minHeight = ceil(fontHeight + 2 * theme.capsuleInset)
    return max(theme.capsuleHeight, minHeight)
  }

  // MARK: - Configuration

  func configureDynamic(
    theme: CapsuleStyle,
    rows: [CapsuleRowLayout],
    expanded: Bool,
    activeRow: Int,
    activeCol: Int,
    scrollTopRow: Int,
    hasMoreCandidates: Bool,
    chevronPointsUp: Bool,
    animated: Bool = false,
    expandedRowLimit: Int? = nil
  ) {
    let prevScrollTop = self.scrollTopRow
    let prevExpanded = self.isExpanded
    // Panel reloads create new themes. Only the visible candidate rows (including
    // global indices) affect geometry; selection and hover are drawn separately.
    let first = expanded ? min(rows.count, max(0, scrollTopRow)) : 0
    let visible = rows[first...].prefix(expanded ? max(1, expandedRowLimit ?? theme.capsuleExpandRows) : 1)
    let reuseLayout = self.theme === theme && prevExpanded == expanded && prevScrollTop == scrollTopRow
      && !visible.isEmpty && drawnRows.elementsEqual(visible)

    self.theme = theme
    self.isExpanded = expanded
    self.activeRow = activeRow
    self.activeCol = activeCol
    self.scrollTopRow = scrollTopRow
    self.totalRows = rows.count
    self.hasMoreCandidates = hasMoreCandidates
    self.chevronPointsUp = chevronPointsUp
    self.showChevron = !expanded && theme.capsuleShowChevron
    self.statusText = nil
    self.hoveredTarget = nil
    if !reuseLayout {
      drawnRows = Array(visible)
      if expanded {
        layoutExpanded(first: first)
      } else {
        rowDividerYs = []
        layoutCollapsed(row: rows.first)
      }
    }

    updateHighlightPillLayer(reuseLayout: reuseLayout, animated: animated && (prevExpanded == expanded || expanded))

    // Smooth vertical slide when scrolling rows inside the expanded grid
    if animated && expanded && prevExpanded && scrollTopRow != prevScrollTop {
      let deltaRows = scrollTopRow - prevScrollTop
      let clampedDelta = max(-3, min(3, deltaRows))
      let slideAnim = CABasicAnimation(keyPath: "transform.translation.y")
      slideAnim.fromValue = CGFloat(clampedDelta) * expandedRowHeight * 0.72
      slideAnim.toValue = 0.0
      slideAnim.duration = 0.14
      slideAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
      overlayView.layer?.add(slideAnim, forKey: "rowSlide")
      highlightPillLayer.add(slideAnim, forKey: "rowSlide")
    }

    if !reuseLayout { needsDisplay = true }
    overlayView.needsDisplay = true
  }

  func configureStatus(theme: CapsuleStyle, message: String) {
    self.theme = theme
    self.drawnRows = []
    self.drawnSlots = []
    self.isExpanded = false
    self.showChevron = false
    self.statusText = message
    self.hoveredTarget = nil
    self.rowDividerYs = []

    let attrs: [NSAttributedString.Key: Any] = [
      .font: theme.font,
      .foregroundColor: theme.resolvedCandidateTextColor
    ]
    let textSize = (message as NSString).size(withAttributes: attrs)
    let height = Self.resolvedBarHeight(for: theme, fontHeight: ceil(textSize.height))
    let padX = max(12, height / 2 - 2)
    let width = ceil(textSize.width + padX * 2)
    self.fittedSize = NSSize(width: max(height, width), height: height)
    self.dividerX = 0
    self.chevronRect = .zero

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    highlightPillLayer.isHidden = true
    CATransaction.commit()

    needsDisplay = true
    overlayView.needsDisplay = true
  }

  func setChevronPointsUp(_ pointsUp: Bool) {
    if chevronPointsUp != pointsUp {
      chevronPointsUp = pointsUp
      overlayView.needsDisplay = true
    }
  }

  func setHoveredTarget(_ target: HitTarget?) {
    if hoveredTarget != target {
      hoveredTarget = target
      overlayView.needsDisplay = true
    }
  }

  func hitTestElement(at point: NSPoint) -> HitTarget? {
    if showChevron && hasMoreCandidates && chevronRect.contains(point) {
      return .chevron
    }
    for slot in drawnSlots where slot.pillRect.contains(point) {
      return .candidate(row: slot.row, col: slot.col, globalIndex: slot.globalIndex)
    }
    return nil
  }

  private func updateHighlightPillLayer(reuseLayout: Bool, animated: Bool) {
    guard let selected = drawnSlots.first(where: { $0.row == activeRow && $0.col == activeCol }) else {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      highlightPillLayer.isHidden = true
      CATransaction.commit()
      return
    }

    let wasHidden = highlightPillLayer.isHidden
    let shouldAnimate = animated && !wasHidden

    CATransaction.begin()
    if shouldAnimate {
      CATransaction.setAnimationDuration(0.14)
      CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0))
    } else {
      CATransaction.setDisableActions(true)
    }
    if wasHidden || !reuseLayout {
      highlightPillLayer.isHidden = false
      effectiveAppearance.performAsCurrentDrawingAppearance {
        highlightPillLayer.backgroundColor = theme.capsuleSelectionColor.cgColor
      }
      highlightPillLayer.cornerRadius = theme.appearance.cornerRadius(for: selected.pillRect.height)
    }
    highlightPillLayer.frame = selected.pillRect
    CATransaction.commit()
  }

  // MARK: - Layouts

  private func layoutCollapsed(row: CapsuleRowLayout?) {
    let textAttrs: [NSAttributedString.Key: Any] = [.font: theme.font]
    let labelAttrs: [NSAttributedString.Key: Any] = [.font: theme.capsuleLabelFont]
    let height = Self.barHeight(for: theme)
    let inset = theme.capsuleInset
    let pillHeight = max(16, height - inset * 2)
    let padX = theme.capsuleItemPaddingX
    let itemSpacing = theme.capsuleItemSpacing
    let labelGap = theme.capsuleLabelGap

    var built: [DrawnSlot] = []
    var cursorX = inset

    if let row {
      for (col, item) in row.items.enumerated() {
        let label = item.label ?? "\(col + 1)"
        let text = item.text.precomposedStringWithCanonicalMapping
        let labelSize = label.isEmpty ? .zero : (label as NSString).size(withAttributes: labelAttrs)
        let textSize = (text as NSString).size(withAttributes: textAttrs)

        var contentW = textSize.width
        if !label.isEmpty {
          contentW += labelSize.width + labelGap
        }
        let pillW = max(pillHeight, ceil(padX + contentW + padX))
        let extraOffset = max(0, (pillW - (padX + contentW + padX)) / 2)
        let pillRect = NSRect(x: cursorX, y: inset, width: pillW, height: pillHeight)

        let leading = item.label == nil ? theme.numberLeadingPadding : padX
        var innerX = pillRect.minX + leading + extraOffset
        let labelRect: NSRect
        if !label.isEmpty {
          let labelY = pillRect.midY - labelSize.height / 2
          labelRect = NSRect(x: innerX, y: labelY, width: ceil(labelSize.width), height: ceil(labelSize.height))
          innerX += labelSize.width + labelGap
        } else {
          labelRect = .zero
        }
        // Center the visible glyphs, independently of the smaller key label.
        let textY = max(0, pillRect.midY - textSize.height / 2 - 1)
        let textRect = NSRect(x: innerX, y: textY, width: ceil(textSize.width), height: ceil(textSize.height))

        built.append(DrawnSlot(
          row: 0,
          col: col,
          globalIndex: item.globalIndex,
          label: label,
          explicitLabel: item.label != nil,
          text: text,
          pillRect: pillRect,
          labelRect: labelRect,
          textRect: textRect
        ))

        cursorX += pillW
        if col + 1 < row.items.count {
          cursorX += itemSpacing
        }
      }
    }

    self.drawnSlots = built
    self.visibleRowCount = 1

    let targetWidth = max(240, theme.capsuleWidth)
    if showChevron {
      let minContentEnd = targetWidth - chevronAreaWidth
      self.dividerX = ceil(max(minContentEnd, cursorX + 6.0))
      let totalWidth = self.dividerX + chevronAreaWidth
      self.chevronRect = NSRect(x: self.dividerX + 2, y: inset, width: chevronAreaWidth - inset - 2, height: pillHeight)
      self.fittedSize = NSSize(width: ceil(totalWidth), height: height)
    } else {
      self.dividerX = 0
      self.chevronRect = .zero
      self.fittedSize = NSSize(width: max(targetWidth, ceil(cursorX + inset)), height: height)
    }
  }

  private func layoutExpanded(first: Int) {
    let textAttrs: [NSAttributedString.Key: Any] = [.font: theme.font]
    let labelAttrs: [NSAttributedString.Key: Any] = [.font: theme.capsuleLabelFont]
    let maxLabelWidth = ceil(("8" as NSString).size(withAttributes: labelAttrs).width)
    let padX = theme.capsuleItemPaddingX
    let labelGap = theme.capsuleLabelGap
    let visCount = max(1, drawnRows.count)
    self.visibleRowCount = visCount

    var totalWidth = theme.capsuleWidth
    let usableWidth = theme.expandedUsableWidth
    let gridCols = theme.capsuleGridColumns
    let colWidth = floor(usableWidth / CGFloat(gridCols))
    let pillHeight = theme.expandedPillHeight
    let rowH = expandedRowHeight

    var built: [DrawnSlot] = []
    var dividers: [CGFloat] = []

    let spacing = max(8.0, theme.capsuleItemSpacing + 4.0)
    let columnCount = drawnRows.map { $0.items.count }.max() ?? 0
    let labels = (0..<columnCount).map { col -> (String, NSSize) in
      let label = "\(col + 1)"
      return (label, (label as NSString).size(withAttributes: labelAttrs))
    }
    for (visIdx, row) in drawnRows.enumerated() {
      let rowTop = expandedPaddingY + CGFloat(visIdx) * rowH
      let pillY = rowTop + (rowH - pillHeight) / 2
      if visIdx > 0 { dividers.append(rowTop) }

      var cursorX = theme.expandedPaddingX
      for (col, item) in row.items.enumerated() {
        let text = item.text.precomposedStringWithCanonicalMapping
        let textSize = (text as NSString).size(withAttributes: textAttrs)
        let (label, labelSize) = item.label.map { ($0, ($0 as NSString).size(withAttributes: labelAttrs)) } ?? labels[col]
        let labelWidth = item.label == nil ? maxLabelWidth : ceil(labelSize.width)
        let contentWidth = ceil(padX + labelWidth + labelGap + textSize.width + padX)
        let pillW = row.isSingleCharGrid
          ? min(colWidth - 4, max(pillHeight + 12, contentWidth))
          : max(pillHeight, contentWidth)
        let pillRect = NSRect(x: cursorX, y: pillY, width: pillW, height: pillHeight)
        let labelRect = NSRect(
          x: cursorX + padX, y: pillRect.midY - labelSize.height / 2,
          width: ceil(labelSize.width), height: ceil(labelSize.height)
        )
        let textRect = NSRect(
          x: cursorX + padX + labelWidth + labelGap, y: pillRect.midY - textSize.height / 2,
          width: ceil(textSize.width), height: ceil(textSize.height)
        )
        built.append(DrawnSlot(
          row: first + visIdx, col: col, globalIndex: item.globalIndex, label: label, explicitLabel: item.label != nil, text: text,
          pillRect: pillRect, labelRect: labelRect, textRect: textRect
        ))
        totalWidth = max(totalWidth, pillRect.maxX + theme.expandedPaddingX + 8)
        cursorX += row.isSingleCharGrid ? colWidth : pillW + spacing
      }
    }

    self.drawnSlots = built
    self.rowDividerYs = dividers
    self.dividerX = 0
    self.chevronRect = .zero
    let totalHeight = ceil(expandedPaddingY * 2 + CGFloat(visCount) * rowH)
    self.fittedSize = NSSize(width: totalWidth, height: totalHeight)
  }

  // MARK: - Drawing

  fileprivate func drawOverlay(in rect: NSRect) {
    guard let ctx = NSGraphicsContext.current?.cgContext else { return }
    ctx.saveGState()
    defer { ctx.restoreGState() }

    if let statusText {
      let attrs: [NSAttributedString.Key: Any] = [
        .font: theme.font,
        .foregroundColor: theme.resolvedCandidateTextColor
      ]
      let size = (statusText as NSString).size(withAttributes: attrs)
      let drawRect = NSRect(
        x: (rect.width - size.width) / 2,
        y: (rect.height - size.height) / 2,
        width: ceil(size.width),
        height: ceil(size.height)
      )
      (statusText as NSString).draw(in: drawRect, withAttributes: attrs)
      return
    }

    let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua

    if isExpanded && !rowDividerYs.isEmpty {
      let sepColor = isDark
        ? NSColor.white.withAlphaComponent(0.10)
        : NSColor.black.withAlphaComponent(0.08)
      sepColor.setFill()
      for y in rowDividerYs {
        NSRect(x: 12, y: y, width: rect.width - 24, height: 0.5).fill()
      }
    }

    for slot in drawnSlots {
      let isSelected = (slot.row == activeRow && slot.col == activeCol)
      let isHovered: Bool
      if case .candidate(let hr, let hc, _) = hoveredTarget {
        isHovered = (hr == slot.row && hc == slot.col)
      } else {
        isHovered = false
      }

      if !isSelected && isHovered {
        let pillRadius = theme.appearance.cornerRadius(for: slot.pillRect.height)
        let pillPath = NSBezierPath(roundedRect: slot.pillRect, xRadius: pillRadius, yRadius: pillRadius)
        (isDark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.06)).setFill()
        pillPath.fill()
      }

      if !slot.label.isEmpty && (slot.explicitLabel || !isExpanded || slot.row == activeRow) {
        let labelColor = isSelected ? theme.resolvedHighlightedLabelColor : theme.resolvedLabelColor
        let labelAttrs: [NSAttributedString.Key: Any] = [
          .font: theme.capsuleLabelFont,
          .foregroundColor: labelColor
        ]
        (slot.label as NSString).draw(in: slot.labelRect, withAttributes: labelAttrs)
      }

      let textColor = isSelected ? theme.resolvedHighlightedCandidateTextColor : theme.resolvedCandidateTextColor
      let textAttrs: [NSAttributedString.Key: Any] = [
        .font: theme.font,
        .foregroundColor: textColor
      ]
      (slot.text as NSString).draw(in: slot.textRect, withAttributes: textAttrs)
    }

    if isExpanded && totalRows > visibleRowCount {
      let trackTop = expandedPaddingY + 4
      let trackHeight = max(20, rect.height - (expandedPaddingY + 4) * 2)
      let ratio = CGFloat(visibleRowCount) / CGFloat(max(totalRows, 1))
      let thumbHeight = max(20, trackHeight * ratio)
      let maxScroll = max(1, totalRows - visibleRowCount)
      let progress = min(1, max(0, CGFloat(scrollTopRow) / CGFloat(maxScroll)))
      let thumbY = trackTop + (trackHeight - thumbHeight) * progress
      let thumbRect = NSRect(x: rect.width - 7.5, y: thumbY, width: 3.0, height: thumbHeight)
      let thumbPath = NSBezierPath(roundedRect: thumbRect, xRadius: 1.5, yRadius: 1.5)
      (isDark ? NSColor.white.withAlphaComponent(0.28) : NSColor.black.withAlphaComponent(0.22)).setFill()
      thumbPath.fill()
    }

    if showChevron && dividerX > 0 {
      let dividerHeight = max(12, rect.height - 12)
      let dividerY = (rect.height - dividerHeight) / 2
      let dividerColor = isDark
        ? NSColor.white.withAlphaComponent(0.18)
        : NSColor.black.withAlphaComponent(0.14)
      dividerColor.setFill()
      NSRect(x: dividerX, y: dividerY, width: 0.75, height: dividerHeight).fill()

      if hoveredTarget == .chevron && hasMoreCandidates {
        let hoverRadius = theme.appearance.cornerRadius(for: chevronRect.height)
        let hoverPath = NSBezierPath(roundedRect: chevronRect, xRadius: hoverRadius, yRadius: hoverRadius)
        (isDark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.06)).setFill()
        hoverPath.fill()
      }

      let chevronColor = (isDark ? NSColor.white : NSColor.black)
        .withAlphaComponent(hasMoreCandidates ? 0.45 : 0.22)
      let cx = dividerX + chevronAreaWidth / 2
      let cy = rect.height / 2
      let halfW: CGFloat = 3.75
      let halfH: CGFloat = 2

      let chevronPath = NSBezierPath()
      chevronPath.lineWidth = 1.5
      chevronPath.lineCapStyle = .round
      chevronPath.lineJoinStyle = .round
      if chevronPointsUp {
        chevronPath.move(to: NSPoint(x: cx - halfW, y: cy + halfH))
        chevronPath.line(to: NSPoint(x: cx, y: cy - halfH))
        chevronPath.line(to: NSPoint(x: cx + halfW, y: cy + halfH))
      } else {
        chevronPath.move(to: NSPoint(x: cx - halfW, y: cy - halfH))
        chevronPath.line(to: NSPoint(x: cx, y: cy + halfH))
        chevronPath.line(to: NSPoint(x: cx + halfW, y: cy - halfH))
      }
      chevronColor.setStroke()
      chevronPath.stroke()
    }
  }
}

// Draw the readability layer underneath every label, including non-inline preedit.
// Applying alpha to the window would also fade the glyphs and selection.
final class CandidateGlassSurface: NSView {
  private(set) var glass = CandidateAppearance.Glass.regular
  private var radius: CGFloat = 0

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshMaterial),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func apply(_ glass: CandidateAppearance.Glass, radius: CGFloat) {
    guard self.glass != glass || self.radius != radius else { return }
    self.glass = glass
    self.radius = radius
    needsDisplay = true
  }

  @objc private func refreshMaterial() { needsDisplay = true }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    if #available(macOS 26.0, *), !reduce, let context = NSGraphicsContext.current?.cgContext {
      CandidateAppearance.Glass.drawRim(in: context, bounds: bounds, radius: radius, flipped: isFlipped)
    }
    guard reduce || glass != .clear else { return }
    effectiveAppearance.performAsCurrentDrawingAppearance {
      let color = reduce ? NSColor.windowBackgroundColor : glass.overlayColor
      color.setFill()
      NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
  }
}

// Keep text, tracking areas and the selection in unscaled point coordinates.
@available(macOS 26.0, *)
final class CandidateGlassBackground: NSView {
  let material = NSGlassEffectView()
  private let surface: CandidateGlassSurface

  init(surface: CandidateGlassSurface) {
    self.surface = surface
    super.init(frame: surface.frame)
    material.style = .regular
    material.contentView = NSView()
    addSubview(material)
    addSubview(surface)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layout() {
    super.layout()
    let scale = CandidateAppearance.Glass.materialScale
    let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    if material.frame != bounds { material.frame = bounds }
    if material.bounds.size != size { material.setBoundsSize(size) }
    if surface.frame != bounds { surface.frame = bounds }
  }

  func apply(_ glass: CandidateAppearance.Glass, radius: CGFloat) -> Bool {
    let scaledRadius = radius * CandidateAppearance.Glass.materialScale
    if material.tintColor != nil { material.tintColor = nil }
    surface.apply(glass, radius: radius)
    guard material.cornerRadius != scaledRadius else { return false }
    material.cornerRadius = scaledRadius
    return true
  }
}

extension SquirrelCapsuleView {
  func makeBackgroundView(content: CandidateGlassSurface? = nil) -> NSView {
    let surface = content ?? CandidateGlassSurface(frame: bounds)
    surface.autoresizingMask = [.width, .height]
    if content == nil {
      autoresizingMask = [.width, .height]
      surface.addSubview(self)
    }
    if #available(macOS 26.0, *) {
      return CandidateGlassBackground(surface: surface)
    } else {
      let visualEffectView = NSVisualEffectView()
      visualEffectView.blendingMode = .behindWindow
      visualEffectView.material = .hudWindow
      visualEffectView.state = .active
      visualEffectView.wantsLayer = true
      visualEffectView.layer?.masksToBounds = true
      visualEffectView.addSubview(surface)
      return visualEffectView
    }
  }

  @discardableResult
  static func updateBackground(_ background: NSView, radius: CGFloat, appearance: CandidateAppearance) -> Bool {
    let requested = appearance.nsAppearance
    if background.appearance?.name != requested?.name { background.appearance = requested }
    if #available(macOS 26.0, *), let glass = background as? CandidateGlassBackground {
      return glass.apply(appearance.glass, radius: radius)
    }
    if let material = background as? NSVisualEffectView {
      (material.subviews.first as? CandidateGlassSurface)?.apply(appearance.glass, radius: radius)
    }
    let radiusChanged = background.layer?.cornerRadius != radius
    if radiusChanged {
      background.layer?.cornerRadius = radius
      background.layer?.cornerCurve = .continuous
    }
    return radiusChanged
  }
}
