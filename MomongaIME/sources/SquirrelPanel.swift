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
  static var reducesMotion = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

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
  // Rime reports every option change, including those made on activation, by
  // app rules and by loading a schema. Only a switch the person makes shows.
  private var acceptsStatus = false
  // Moving, showing or hiding a window waits for the window server, sometimes for a third of a
  // second. A key changes what the bar should show; the window follows once the key has gone back
  // to the app. InputMethodKit hands each key to the main run loop as a block in its own modes and
  // sends the key's answer when that block ends. The bar is a block in the common modes, so it runs
  // in the next pass: after the answer, before the run loop sleeps, never inside a reply wait, and
  // after any keys already waiting, with the newest state.
  private enum PendingBar { case draw, hide }
  private var pendingBar: PendingBar?
  private var barScheduled = false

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
  private enum InlineAnchor { case caret, addressBar }
  private var cachedPlacement: (key: PlacementKey, time: TimeInterval, anchor: InlineAnchor?)?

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
    self.ignoresMouseEvents = false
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
  var hasPendingUpdate: Bool { pendingBar != nil }
  /// On screen, or about to be.
  var showsBar: Bool { pendingBar == .draw || (pendingBar == nil && isVisible) }

  /// The controller draws what it holds when the update runs. It owns the bar from now on, so a
  /// late hide from the previous owner leaves it alone.
  func requestDraw(by controller: SquirrelInputController) {
    inputController = controller
    pendingBar = .draw
    scheduleBar()
  }

  /// A hint not shown yet goes with the bar, as when it hid at once.
  func requestHide() {
    statusMessage = ""
    pendingBar = .hide
    scheduleBar()
  }

  private func scheduleBar() {
    TypingRecorder.shared?.barRequested()
    guard !barScheduled else { return }
    barScheduled = true
    let loop = CFRunLoopGetMain()
    CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [weak self] in self?.runPendingBar() }
    CFRunLoopWakeUp(loop)
  }

  func runPendingBar() {
    barScheduled = false
    guard let pending = pendingBar else { return }
    pendingBar = nil
    TypingRecorder.drawingBar {
      if pending == .draw, let inputController {
        inputController.drawBar(in: self)
      } else {
        hideNow()
      }
    }
  }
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
    // The list on screen is about to change.
    guard pendingBar == nil else { return }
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
    guard pendingBar == nil else { return }
    guard let page else {
      inputController?.scrollCapsuleGrid(down: down)
      return
    }
    if down ? !page.last : page.number > 0 {
      _ = inputController?.page(up: !down)
    }
  }

  /// Hides at once and drops a pending update.
  func hide() {
    pendingBar = nil
    hideNow()
  }

  private func hideNow() {
    statusTimer?.invalidate()
    statusTimer = nil
    statusMessage = ""
    visibleStatus = ""
    pressedTarget = nil
    scrollDirection = .zero
    wasCapsuleExpanded = false
    page = nil
    preeditLine.clear()
    if isVisible { TypingRecorder.timed("order") { orderOut(nil) } }
  }

  func needsEndPosition(for bundleID: String, startPos: NSRect, expanded: Bool) -> Bool {
    !expanded && startPos.height > 0 && inlineAnchor(for: bundleID, start: startPos) != nil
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
    // With Reduce Motion, the grid moves and expands in place.
    let animated = animated && !Self.reducesMotion()
    beginCandidates()
    page = nil
    preeditLine.clear()
    capsuleView.isHidden = false
    TypingRecorder.timed("layout") {
      capsuleView.configureDynamic(
        theme: activeTheme, rows: rows, expanded: expanded,
        activeRow: activeRow, activeCol: activeCol, scrollTopRow: scrollTopRow,
        hasMoreCandidates: hasMoreCandidates, chevronPointsUp: false, animated: animated
      )
    }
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
    let started = ProcessInfo.processInfo.systemUptime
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
    TypingRecorder.note("layout", since: started)
    showCapsule(expanded: expanded)
  }

  private func beginCandidates() {
    statusMessage = ""
    visibleStatus = ""
    statusTimer?.invalidate()
    statusTimer = nil
    pressedTarget = nil
    setIgnoresMouse(false)
  }

  /// Only the 中/英 hint lets clicks through. Each change waits for the window server, up to
  /// 0.25 s when it is busy, so the bar keeps its setting between words: a hidden window gets no
  /// clicks anyway.
  private func setIgnoresMouse(_ ignores: Bool) {
    if ignoresMouseEvents != ignores { ignoresMouseEvents = ignores }
  }

  /// Lets a switch made while `body` runs show its hint. Rime reports options
  /// synchronously, so reports at any other time are dropped.
  func acceptingStatus(_ body: () -> Void) {
    let outer = acceptsStatus
    acceptsStatus = true
    defer { acceptsStatus = outer }
    body()
  }

  func discardPendingStatus() {
    statusMessage = ""
  }

  func updateStatus(long longMessage: String, short shortMessage: String) {
    guard acceptsStatus else { return }
    statusMessage = shortMessage.isEmpty ? longMessage : shortMessage
  }

  private func showPendingStatusOrHide() {
    guard !statusMessage.isEmpty else {
      if statusTimer == nil { hideNow() }
      return
    }
    setIgnoresMouse(true)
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
      self?.hideNow()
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

  /// Without an end rect this is a preflight. Only an uncached browser field
  /// needs a second IMK query before we can resolve its window geometry.
  private func inlineAnchor(
    for bundleID: String, start: NSRect, end: NSRect? = nil,
    windows: (String) -> [BrowserWindow]? = SquirrelPanel.browserWindows
  ) -> InlineAnchor? {
    if let end, end.height <= 0 { return nil }
    switch activeTheme.capsulePlacement {
    case .below: return nil
    case .inlineRight: return .caret
    case .auto: break
    }
    if Self.launcherBundlePrefixes.contains(where: { bundleID.hasPrefix($0) }) { return .caret }
    guard Self.browserBundlePrefixes.contains(where: { bundleID.hasPrefix($0) }) else { return nil }
    let now = ProcessInfo.processInfo.systemUptime
    let key = PlacementKey(bundleID, start)
    if let cachedPlacement, cachedPlacement.key == key, now - cachedPlacement.time < 1.2 {
      return cachedPlacement.anchor
    }
    guard let end else { return .addressBar }
    let screens = NSScreen.screens
    guard let height = (screens.first { $0.frame.origin == .zero } ?? screens.first)?.frame.height,
          height > 0, let ownerWindows = windows(bundleID) else { return nil }
    let inline = Self.isAddressBar(start: start, end: end, height: height, windows: ownerWindows)
    let anchor: InlineAnchor? = inline ? .addressBar : nil
    cachedPlacement = (key, now, anchor)
    return anchor
  }

  private static func isAddressBar(start: NSRect, end: NSRect, height: CGFloat, windows: [BrowserWindow]) -> Bool {
    let caret = CGPoint(x: end.maxX, y: height - end.midY)
    let host = windows.first { rect, layer in
      layer == 0 && rect.width >= 260 && rect.height >= 120 && rect.contains(caret)
    }?.rect
    if let host, (12...108).contains(caret.y - host.minY) { return true }

    // Look for a suggestions popover immediately below the line. A normal
    // window must fit inside the host and be narrower, excluding the host itself.
    let bottom = height - end.minY
    return windows.contains { rect, layer in
      guard rect.height >= 36, (-8...44).contains(rect.minY - bottom),
            rect.minX <= end.maxX + 40, rect.maxX >= start.minX - 40 else { return false }
      if layer > 0 { return true }
      guard let host else { return false }
      return rect.minX >= host.minX - 16 && rect.maxX <= host.maxX + 16 &&
        rect.width < host.width * 0.9 && rect.height <= 460
    }
  }

  func showCapsule(expanded: Bool = false, animated: Bool = false) {
    let started = ProcessInfo.processInfo.systemUptime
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
    if !expanded, preeditLine.isHidden, !wrapped, endPos != startPos, endPos.maxX > startPos.minX,
       let anchor = inlineAnchor(for: clientBundleID, start: startPos, end: endPos) {
      // Browser address bars align the leading edge with the caret and the
      // vertical center with the underline. AppKit screen coordinates grow upward.
      let addressBar = anchor == .addressBar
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
      let candidateX = max(screenRect.minX + screenPad, min(anchorX, screenRect.maxX - screenPad - panelSize.width))

      // The end caret can have zero width. Use both line heights explicitly.
      let bottom = wrapped ? min(startPos.minY, endPos.minY) : startPos.minY
      let top = wrapped ? max(startPos.maxY, endPos.maxY) : startPos.maxY
      var candidateY = round(bottom - gap - panelSize.height)
      if candidateY < screenRect.minY + screenPad {
        candidateY = round(top + gap)
        placedAbove = true
      }
      candidateY = max(screenRect.minY + screenPad, min(candidateY, screenRect.maxY - screenPad - panelSize.height))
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
    TypingRecorder.note("layout", since: started)
    let framing = ProcessInfo.processInfo.systemUptime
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
    TypingRecorder.note("frame", since: framing)
    if !isVisible {
      TypingRecorder.timed("order") { orderFrontRegardless() }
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
