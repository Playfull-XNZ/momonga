//
//  SquirrelPanel.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import AppKit

final class SquirrelPanel: NSPanel {
  private let surface = CandidateGlassSurface(frame: .zero)
  private let preeditLine = PreeditLine()
  private let capsuleView = SquirrelCapsuleView(frame: .zero)
  private let capsuleBack: NSView
  private var wasCapsuleExpanded = false
  private(set) var activeTheme = CapsuleStyle()
  private enum Target: Equatable {
    case preedit(Int)
    case capsule(SquirrelCapsuleView.HitTarget)
  }
  private var pressedTarget: Target?
  weak var inputController: SquirrelInputController?

  // A Rime page is indexed locally. A dynamically fetched grid uses global
  // candidate indices, even after duplicate display strings are filtered.
  private struct Page {
    let items: [CapsuleCandidateItem]
    let highlighted: Int
    let number: Int
    let last: Bool
  }
  private var page: Page?
  private var scrollDirection: CGVector = .zero
  private var scrollTime: Date = .distantPast
  private var statusMessage = ""
  private var visibleStatus = ""
  private var statusTimer: Timer?

  // The same browser can have two windows at the same line height.
  // Use the stable start of the preedit, not its growing right edge.
  private struct PlacementKey: Equatable {
    let bundleID: String
    let x: CGFloat
    let line: CGFloat

    init(_ bundleID: String, _ start: NSRect) {
      self.bundleID = bundleID
      x = start.minX.rounded()
      line = (start.midY / 12).rounded()
    }
  }
  private var cachedPlacementKey: PlacementKey?
  private var cachedInlineRightResult = false
  private var cachedPlacementTime: TimeInterval = 0

  var position: NSRect
  var endPosition: NSRect = .zero
  var clientBundleID: String = ""
  private var screenRect: NSRect = .zero

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init(position: NSRect) {
    self.position = position
    self.capsuleBack = capsuleView.makeBackgroundView(content: surface)
    super.init(contentRect: position, styleMask: .nonactivatingPanel, backing: .buffered, defer: true)
    // A system window transition can block orderOut on the next keystroke.
    // Expansion and selection have their own explicit animations.
    animationBehavior = .none
    self.level = .init(Int(max(CGShieldingWindowLevel(), Int32(CGWindowLevelForKey(.popUpMenuWindow)))) + 1)
    self.hidesOnDeactivate = false
    self.canHide = false
    self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
    self.hasShadow = true
    self.isOpaque = false
    self.backgroundColor = .clear
    self.ignoresMouseEvents = true
    capsuleView.autoresizingMask = [.width, .height]
    surface.addSubview(capsuleView)
    surface.addSubview(preeditLine)
    surface.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
                                         owner: self, userInfo: nil))
    preeditLine.isHidden = true
    capsuleBack.autoresizingMask = [.width, .height]
    let contentView = NSView()
    contentView.addSubview(capsuleBack)
    self.contentView = contentView
  }

  func applyAppearance(_ appearance: CandidateAppearance) {
    guard appearance.normalized != activeTheme.appearance else { return }
    activeTheme = CapsuleStyle(appearance: appearance)
    preeditLine.accent = activeTheme.appearance.accentColor
    pressedTarget = nil
    guard isVisible else { return }
    if let page {
      preeditLine.configure(preeditLine.text.string, selection: preeditLine.selection,
                            caret: preeditLine.caret, font: activeTheme.font)
      layoutPage(page)
    } else if isShowingStatusToast {
      capsuleView.configureStatus(theme: activeTheme, message: visibleStatus)
      showCapsule()
    }
  }

  var hasPendingStatusMessage: Bool { !statusMessage.isEmpty }
  var isShowingStatusToast: Bool { statusTimer != nil }

  private func target(at point: NSPoint) -> Target? {
    if !preeditLine.isHidden,
       let offset = preeditLine.index(at: preeditLine.convert(point, from: nil)) {
      return .preedit(offset)
    }
    guard !capsuleView.isHidden else { return nil }
    return capsuleView.hitTestElement(at: capsuleView.convert(point, from: nil)).map(Target.capsule)
  }

  private func activate(_ target: Target) {
    switch target {
    case .preedit(let index):
      if index != preeditLine.caret {
        _ = inputController?.moveCaret(forward: index < preeditLine.caret)
      }
    case .capsule(.candidate(_, _, let index)):
      if page != nil {
        _ = inputController?.selectCandidate(index)
      } else {
        _ = inputController?.selectGlobalCandidate(index)
      }
    case .capsule(.chevron):
      if page != nil {
        _ = inputController?.page(up: false)
      } else {
        inputController?.toggleCapsuleExpand()
      }
    }
  }

  override func sendEvent(_ event: NSEvent) {
    guard isVisible, !ignoresMouseEvents else { super.sendEvent(event); return }
    switch event.type {
    case .leftMouseDown:
      pressedTarget = target(at: event.locationInWindow)
    case .leftMouseUp:
      let pressed = pressedTarget
      pressedTarget = nil
      if let pressed, target(at: event.locationInWindow) == pressed { activate(pressed) }
    case .mouseEntered:
      acceptsMouseMovedEvents = true
    case .mouseExited:
      acceptsMouseMovedEvents = false
      capsuleView.setHoveredTarget(nil)
      pressedTarget = nil
    case .mouseMoved:
      if case .capsule(let slot) = target(at: event.locationInWindow) {
        capsuleView.setHoveredTarget(slot)
      } else {
        capsuleView.setHoveredTarget(nil)
      }
    case .scrollWheel:
      handleScrollWheel(event)
    default:
      break
    }
    super.sendEvent(event)
  }

  private func handleScrollWheel(_ event: NSEvent) {
    if event.phase == .began || event.phase == .cancelled {
      scrollDirection = .zero
      return
    }
    let wheel = event.phase.isEmpty && event.momentumPhase.isEmpty
    if wheel {
      if scrollTime.timeIntervalSinceNow < -1 || scrollDirection.dy * event.scrollingDeltaY < 0 {
        scrollDirection = .zero
      }
      scrollTime = .now
    }
    if event.momentumPhase.isEmpty {
      scrollDirection.dx += event.scrollingDeltaX
      scrollDirection.dy += event.scrollingDeltaY
    }
    guard wheel || event.phase == .ended || !event.momentumPhase.isEmpty else { return }
    let horizontal = page != nil && abs(scrollDirection.dx) > abs(scrollDirection.dy)
    let delta = horizontal ? scrollDirection.dx : scrollDirection.dy
    if !wheel || abs(delta) > 10 { scrollDirection = .zero }
    if abs(delta) > 10 { scroll(down: delta < 0) }
  }

  private func scroll(down: Bool) {
    guard let page else {
      inputController?.scrollCapsuleGrid(down: down)
      return
    }
    if down ? !page.last : page.number > 0 {
      _ = inputController?.page(up: !down)
    }
  }

  func hide() {
    statusTimer?.invalidate()
    statusTimer = nil
    statusMessage = ""
    visibleStatus = ""
    pressedTarget = nil
    scrollDirection = .zero
    wasCapsuleExpanded = false
    page = nil
    preeditLine.clear()
    ignoresMouseEvents = true
    if isVisible { orderOut(nil) }
  }

  /// Avoid extra IMK XPC end-of-preedit queries when the capsule is known to place below the line.
  func needsEndPosition(for bundleID: String, startPos: NSRect, expanded: Bool) -> Bool {
    guard !expanded, startPos.height > 0 else { return false }
    switch activeTheme.capsulePlacement {
    case .below:
      return false
    case .inlineRight:
      return true
    case .auto:
      if isLauncherBundle(bundleID) {
        return true
      }
      guard isBrowserBundle(bundleID) else {
        return false
      }
      let now = ProcessInfo.processInfo.systemUptime
      let key = PlacementKey(bundleID, startPos)
      if key == cachedPlacementKey,
         now - cachedPlacementTime < 1.2 {
        return cachedInlineRightResult
      }
      return true
    }
  }

  // IMK can report slightly different line heights for adjacent glyphs.
  nonisolated static func spansMultipleLines(_ start: NSRect, _ end: NSRect) -> Bool {
    start.height > 0 && end.height > 0 && abs(start.midY - end.midY) >= min(start.height, end.height) / 2
  }

  func updateDynamicCapsule(
    rows: [CapsuleRowLayout],
    expanded: Bool,
    activeRow: Int,
    activeCol: Int,
    scrollTopRow: Int,
    hasMoreCandidates: Bool,
    animated: Bool = false
  ) {
    guard !rows.isEmpty else { showPendingStatusOrHide(); return }
    beginCandidates()
    page = nil
    preeditLine.clear()
    capsuleView.isHidden = false
    capsuleView.configureDynamic(
      theme: activeTheme, rows: rows, expanded: expanded,
      activeRow: activeRow, activeCol: activeCol, scrollTopRow: scrollTopRow,
      hasMoreCandidates: hasMoreCandidates, chevronPointsUp: false, animated: animated
    )
    showCapsule(expanded: expanded, animated: animated)
  }

  // Rime's no_inline mode leaves a placeholder in the editor. Display the
  // full current page and its preedit together without changing the selection.
  func update(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String],
              labels: [String], highlighted index: Int, page: Int, lastPage: Bool) {
    guard !candidates.isEmpty || !preedit.isEmpty else { showPendingStatusOrHide(); return }
    beginCandidates()
    preeditLine.configure(preedit, selection: selRange, caret: caretPos, font: activeTheme.font)
    let items = candidates.enumerated().map { i, text in
      CapsuleCandidateItem(globalIndex: i, text: text, label: labels.indices.contains(i) ? labels[i] : String((i + 1) % 10))
    }
    layoutPage(Page(items: items, highlighted: index, number: page, last: lastPage))
  }

  private func layoutPage(_ page: Page) {
    self.page = page
    var rows = SquirrelCapsuleView.packRows(items: page.items, theme: activeTheme, expanded: false)
    let expanded = (rows.first?.items.count ?? 0) < page.items.count
    if expanded {
      rows = SquirrelCapsuleView.packRows(items: page.items, theme: activeTheme, expanded: true)
    }
    capsuleView.isHidden = rows.isEmpty
    if !rows.isEmpty {
      let row = rows.firstIndex { $0.items.contains { $0.globalIndex == page.highlighted } } ?? 0
      let col = rows[row].items.firstIndex { $0.globalIndex == page.highlighted } ?? 0
      // Rime keeps the selection and numeric keys relative to the entire page.
      // Never scroll the highlighted candidate out of view independently.
      capsuleView.configureDynamic(
        theme: activeTheme, rows: rows, expanded: expanded,
        activeRow: row, activeCol: col, scrollTopRow: 0,
        hasMoreCandidates: !page.last, chevronPointsUp: false, expandedRowLimit: rows.count
      )
    }
    showCapsule(expanded: expanded)
  }

  private func beginCandidates() {
    statusMessage = ""
    visibleStatus = ""
    statusTimer?.invalidate()
    statusTimer = nil
    pressedTarget = nil
    ignoresMouseEvents = false
  }

  func updateStatus(long longMessage: String, short shortMessage: String) {
    statusMessage = shortMessage.isEmpty ? longMessage : shortMessage
  }

  private func showPendingStatusOrHide() {
    guard !statusMessage.isEmpty else {
      if statusTimer == nil { hide() }
      return
    }
    ignoresMouseEvents = true
    page = nil
    pressedTarget = nil
    preeditLine.clear()
    capsuleView.isHidden = false
    visibleStatus = statusMessage
    capsuleView.configureStatus(theme: activeTheme, message: visibleStatus)
    statusMessage = ""
    showCapsule()
    statusTimer?.invalidate()
    statusTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
      self?.hide()
    }
  }
}

private extension SquirrelPanel {
  private static let launcherBundlePrefixes = [
    "com.apple.Spotlight",
    "com.raycast.macos",
    "com.runningwithcrayons.Alfred",
    "at.obdev.LaunchBar",
    "com.blacktree.Quicksilver"
  ]

  private static let browserBundlePrefixes = [
    "com.google.Chrome",
    "org.chromium.Chromium",
    "com.apple.Safari",
    "company.thebrowser.Browser",
    "com.microsoft.edgemac",
    "com.brave.Browser",
    "com.vivaldi.Vivaldi",
    "com.operasoftware.Opera",
    "org.mozilla.firefox",
    "com.kagi.kagimacOS",
    "ai.perplexity.comet",
    "company.thebrowser.dia"
  ]

  func isLauncherBundle(_ bundleID: String) -> Bool {
    Self.launcherBundlePrefixes.contains { bundleID.hasPrefix($0) }
  }

  func isBrowserBundle(_ bundleID: String) -> Bool {
    Self.browserBundlePrefixes.contains { bundleID.hasPrefix($0) }
  }

  private typealias BrowserWindow = (rect: CGRect, layer: Int)

  private static func browserWindows(_ clientBundleID: String) -> [BrowserWindow]? {
    let clientPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: clientBundleID).map(\.processIdentifier))
    guard !clientPIDs.isEmpty else { return nil }

    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
      return nil
    }

    var ownerWindows: [BrowserWindow] = []
    for info in windowList {
      guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
            clientPIDs.contains(pid),
            let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
            let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
        continue
      }
      let layer = info[kCGWindowLayer as String] as? Int ?? 0
      if rect.width < 80 || rect.height < 24 { continue }
      ownerWindows.append((rect, layer))
    }
    return ownerWindows
  }

  private func shouldPlaceInlineRight(
    theme: CapsuleStyle, startPos: NSRect, endPos: NSRect,
    windows: (String) -> [BrowserWindow]? = SquirrelPanel.browserWindows
  ) -> Bool {
    switch theme.capsulePlacement {
    case .below:
      return false
    case .inlineRight:
      return endPos.height > 0
    case .auto:
      guard endPos.height > 0 else { return false }

      // Spotlight and floating launchers expand results directly underneath.
      if isLauncherBundle(clientBundleID) {
        return true
      }

      // Only probe WindowServer geometry for browsers (address bar / omnibox popover).
      // All other apps place cleanly below the caret with zero WindowServer IPC.
      guard isBrowserBundle(clientBundleID) else {
        return false
      }

      let now = ProcessInfo.processInfo.systemUptime
      let key = PlacementKey(clientBundleID, startPos)
      if key == cachedPlacementKey,
         now - cachedPlacementTime < 1.2 {
        return cachedInlineRightResult
      }

      let primaryHeight = (NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first)?.frame.height ?? 0
      guard primaryHeight > 0 else { return false }

      let caretQuartzX = endPos.maxX
      let caretQuartzMidY = primaryHeight - endPos.midY
      let caretQuartzBottom = primaryHeight - endPos.minY

      guard let ownerWindows = windows(clientBundleID) else { return false }
      var hostWindowIndex: Int?
      var hostWindowRect: CGRect?
      for (idx, window) in ownerWindows.enumerated() {
        let (rect, layer) = window
        if layer == 0 && rect.width >= 260 && rect.height >= 120 &&
           rect.contains(CGPoint(x: caretQuartzX, y: caretQuartzMidY)) {
          hostWindowRect = rect
          hostWindowIndex = idx
          break
        }
      }

      var hasPopupBelowCaret = false
      for (idx, win) in ownerWindows.enumerated() {
        if idx == hostWindowIndex { continue }
        let rect = win.rect
        // Restrict popup detection to elevated-layer windows or compact popovers nested horizontally
        // within the host browser window, avoiding false positives on normal sibling browser windows.
        let isPopupWindow = win.layer > 0 || (hostWindowRect.map { host in
          rect.minX >= host.minX - 16 && rect.maxX <= host.maxX + 16 &&
          rect.width < host.width * 0.9 && rect.height <= 460
        } ?? false)
        guard isPopupWindow else { continue }

        let verticalGap = rect.minY - caretQuartzBottom
        let horizontalOverlap = rect.minX <= endPos.maxX + 40 && rect.maxX >= startPos.minX - 40
        if rect.height >= 36 && verticalGap >= -8 && verticalGap <= 44 && horizontalOverlap {
          hasPopupBelowCaret = true
          break
        }
      }

      var placeRight = hasPopupBelowCaret
      // Browser address bar band at the top of the browser window (tabs + toolbar).
      if !placeRight, let hostRect = hostWindowRect {
        let offsetFromTop = caretQuartzMidY - hostRect.minY
        if offsetFromTop >= 12 && offsetFromTop <= 108 {
          placeRight = true
        }
      }

      cachedPlacementKey = key
      cachedInlineRightResult = placeRight
      cachedPlacementTime = now
      return placeRight
    }
  }

  func showCapsule(expanded: Bool = false, animated: Bool = false) {
    currentScreen()
    guard screenRect.width > 0, screenRect.height > 0, let contentView else { return }
    let wasVisible = isVisible
    let expandToggled = (wasCapsuleExpanded != expanded)
    wasCapsuleExpanded = expanded
    let theme = activeTheme
    let screenPad: CGFloat = 6
    let lineHeight = preeditLine.isHidden ? 0 : SquirrelCapsuleView.barHeight(for: theme)
    let rawSize = capsuleView.isHidden ? NSSize(width: theme.capsuleWidth, height: 0) : capsuleView.fittedSize
    let panelSize = NSSize(
      width: min(rawSize.width, max(120, screenRect.width - 2 * screenPad)),
      height: min(rawSize.height + lineHeight, max(24, screenRect.height - 2 * screenPad))
    )
    let startPos = position
    let endPos = endPosition

    let wrapped = Self.spansMultipleLines(startPos, endPos)
    var placedInlineRight = false
    var placedAbove = false
    var panelOrigin = NSPoint.zero

    // The start rect doubles as a sentinel when IMK was not asked for the end.
    // Keep the bar below until the next keystroke provides a real end position.
    if !expanded && preeditLine.isHidden && !wrapped && endPos != startPos && endPos.maxX > startPos.minX &&
        shouldPlaceInlineRight(theme: theme, startPos: startPos, endPos: endPos) {
      // Browser address bars align the leading edge with the caret and the
      // vertical center with the underline. AppKit screen coordinates grow upward.
      let addressBar = theme.capsulePlacement == .auto && isBrowserBundle(clientBundleID)
      let x = endPos.maxX + (addressBar ? -1 : 4)
      let centerY = addressBar ? endPos.minY + min(2, endPos.height / 2) : endPos.midY
      let origin = NSPoint(x: round(x), y: round(centerY - panelSize.height / 2))
      if screenRect.insetBy(dx: screenPad, dy: screenPad).contains(NSRect(origin: origin, size: panelSize)) {
        panelOrigin = origin
        placedInlineRight = true
      }
    }

    if !placedInlineRight {
      // Keep the same text anchor as words change width or the grid opens.
      // NSPanel snaps to whole points, even on Retina. Round before comparing frames.
      let followsComposition = page == nil && visibleStatus.isEmpty
      let offset = followsComposition ? theme.firstCandidateInset : 0
      let gap = followsComposition ? CapsuleStyle.compositionGap : 5
      let anchorX = round(startPos.minX - offset)
      var candidateX = anchorX
      if candidateX + panelSize.width > screenRect.maxX - screenPad {
        candidateX = screenRect.maxX - screenPad - panelSize.width
      }
      if candidateX < screenRect.minX + screenPad {
        candidateX = screenRect.minX + screenPad
      }

      // The end caret can have zero width. Use both line heights explicitly.
      let bottom = wrapped ? min(startPos.minY, endPos.minY) : startPos.minY
      let top = wrapped ? max(startPos.maxY, endPos.maxY) : startPos.maxY
      var candidateY = round(bottom - gap - panelSize.height)
      if candidateY < screenRect.minY + screenPad {
        candidateY = round(top + gap)
        placedAbove = true
      }
      if candidateY + panelSize.height > screenRect.maxY - screenPad {
        candidateY = screenRect.maxY - screenPad - panelSize.height
      }
      if candidateY < screenRect.minY + screenPad {
        candidateY = screenRect.minY + screenPad
      }
      panelOrigin = NSPoint(x: candidateX, y: candidateY)
    }

    // Match Apple's chevron orientation: points up when inline/above, down when below.
    capsuleView.setChevronPointsUp(placedInlineRight || placedAbove)

    let multiLine = expanded || (!preeditLine.isHidden && !capsuleView.isHidden)
    let radius = multiLine ? (theme.appearance.shape == .capsule ? 16.0 : 10.0)
      : theme.appearance.cornerRadius(for: panelSize.height)
    let radiusChanged = SquirrelCapsuleView.updateBackground(capsuleBack, radius: radius, appearance: theme.appearance)

    let panelRect = NSRect(origin: panelOrigin, size: panelSize)
    let frameChanged = self.frame != panelRect
    if animated && wasVisible && expandToggled && page == nil {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.16
        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        ctx.allowsImplicitAnimation = true
        self.animator().setFrame(panelRect, display: true)
      }
    } else {
      if frameChanged || !wasVisible {
        self.setFrame(panelRect, display: true)
        contentView.frame = NSRect(origin: .zero, size: panelSize)
        capsuleBack.frame = contentView.bounds
      }
      let rowHeight = max(0, panelSize.height - lineHeight)
      let candidateFrame = NSRect(x: 0, y: 0, width: panelSize.width, height: rowHeight)
      if capsuleView.frame != candidateFrame { capsuleView.frame = candidateFrame }
      if lineHeight > 0 {
        preeditLine.frame = NSRect(x: 0, y: rowHeight, width: panelSize.width, height: lineHeight)
      }
    }

    if !wasVisible || frameChanged || expandToggled || radiusChanged {
      invalidateShadow()
    }
    if !isVisible {
      orderFrontRegardless()
    }
  }

  func currentScreen() {
    if let screen = NSScreen.main ?? NSScreen.screens.first {
      screenRect = screen.frame
    }
    let midPoint = NSPoint(x: position.midX, y: position.midY)
    for screen in NSScreen.screens where screen.frame.contains(midPoint) || screen.frame.contains(position.origin) {
      screenRect = screen.frame
      break
    }
  }
}

// A single line for IMK clients that ask Rime to keep composition outside the editor.
private final class PreeditLine: NSView {
  var accent = CandidateAppearance().accentColor
  private var line: CTLine?
  private(set) var text = NSAttributedString(string: "")
  private(set) var selection = NSRange(location: 0, length: 0)
  private(set) var caret = 0
  private var caretX: CGFloat = 0

  func clear() {
    guard !isHidden else { return }
    isHidden = true
    line = nil
    text = NSAttributedString(string: "")
  }

  func configure(_ value: String, selection: NSRange, caret: Int, font: NSFont) {
    guard !value.isEmpty else { clear(); return }
    let text = NSMutableAttributedString(string: value, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
    if selection.length > 0 && Range(selection, in: value) != nil {
      text.addAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: accent],
                         range: selection)
    }
    let line = CTLineCreateWithAttributedString(text)
    self.text = text
    self.selection = selection
    self.line = line
    self.caret = min(text.length, max(0, caret))
    caretX = CTLineGetOffsetForStringIndex(line, self.caret, nil)
    isHidden = false
    needsDisplay = true
  }

  private var originX: CGFloat { min(12, bounds.width - 12 - caretX) }

  func index(at point: NSPoint) -> Int? {
    guard let line, bounds.contains(point) else { return nil }
    let i = CTLineGetStringIndexForPosition(line, CGPoint(x: point.x - originX, y: 0))
    return i == kCFNotFound ? nil : i
  }

  override func draw(_ dirtyRect: NSRect) {
    let height = text.size().height
    let y = round((bounds.height - height) / 2)
    text.draw(at: NSPoint(x: originX, y: y))
    accent.setFill()
    NSRect(x: round(originX + caretX), y: y, width: 1, height: height).fill()
  }
}
