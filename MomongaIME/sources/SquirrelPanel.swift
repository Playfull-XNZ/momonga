//
//  SquirrelPanel.swift
//  Squirrel
//
//  Created by Leo Liu on 5/10/24.
//

import AppKit

final class SquirrelPanel: NSPanel {
  private let view: SquirrelView
  private let back: NSView
  private let capsuleView: SquirrelCapsuleView
  private let capsuleBack: NSView
  private var isShowingCapsule = false
  private var capsuleUsesGlobalIndices = true
  private var wasCapsuleExpanded = false
  private var pressedCapsuleTarget: SquirrelCapsuleView.HitTarget?
  weak var inputController: SquirrelInputController?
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
  private var maxHeight: CGFloat = 0

  private var statusMessage: String = ""
  private var statusTimer: Timer?

  private var preedit: String = ""
  private var selRange: NSRange = .empty
  private var caretPos: Int = 0
  private var candidates: [String] = .init()
  private var comments: [String] = .init()
  private var labels: [String] = .init()
  private var index: Int = 0
  private var cursorIndex: Int = 0
  private var scrollDirection: CGVector = .zero
  private var scrollTime: Date = .distantPast
  private var page: Int = 0
  private var lastPage: Bool = true
  private var pagingUp: Bool?

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init(position: NSRect) {
    self.position = position
    self.view = SquirrelView(frame: position)
    self.back = Self.makeBackgroundView()
    self.capsuleView = SquirrelCapsuleView(frame: .zero)
    self.capsuleBack = capsuleView.makeBackgroundView()
    super.init(contentRect: position, styleMask: .nonactivatingPanel, backing: .buffered, defer: true)
    self.level = .init(Int(max(CGShieldingWindowLevel(), Int32(CGWindowLevelForKey(.popUpMenuWindow)))) + 1)
    self.hidesOnDeactivate = false
    self.canHide = false
    self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
    self.hasShadow = true
    self.isOpaque = false
    self.backgroundColor = .clear
    self.ignoresMouseEvents = true
    back.wantsLayer = true
    back.layer?.mask = view.shape
    capsuleBack.isHidden = true
    capsuleBack.autoresizingMask = [.width, .height]
    let contentView = NSView()
    contentView.addSubview(back)
    contentView.addSubview(view)
    contentView.addSubview(view.textView)
    contentView.addSubview(capsuleBack)
    self.contentView = contentView
  }

  var linear: Bool {
    view.currentTheme.linear
  }
  var vertical: Bool {
    view.currentTheme.vertical
  }
  var inlinePreedit: Bool {
    view.currentTheme.inlinePreedit
  }
  var inlineCandidate: Bool {
    view.currentTheme.inlineCandidate
  }
  var usesDynamicCapsule: Bool {
    let t = view.currentTheme
    return t.capsule && t.linear && !t.vertical
  }
  var activeTheme: SquirrelTheme {
    view.currentTheme
  }
  var hasPendingStatusMessage: Bool {
    !statusMessage.isEmpty
  }
  var isShowingStatusToast: Bool {
    statusTimer != nil
  }

  // swiftlint:disable:next cyclomatic_complexity
  override func sendEvent(_ event: NSEvent) {
    if isShowingCapsule {
      switch event.type {
      case .leftMouseDown:
        pressedCapsuleTarget = capsuleView.hitTestElement(at: capsuleMousePosition())
      case .leftMouseUp:
        let target = capsuleView.hitTestElement(at: capsuleMousePosition())
        if let target, target == pressedCapsuleTarget {
          switch target {
          case .candidate(_, _, let globalIndex):
            if capsuleUsesGlobalIndices {
              _ = inputController?.selectGlobalCandidate(globalIndex)
            } else {
              _ = inputController?.selectCandidate(globalIndex)
            }
          case .chevron:
            inputController?.toggleCapsuleExpand()
          }
        }
        pressedCapsuleTarget = nil
      case .mouseEntered:
        acceptsMouseMovedEvents = true
      case .mouseExited:
        acceptsMouseMovedEvents = false
        capsuleView.setHoveredTarget(nil)
        pressedCapsuleTarget = nil
      case .mouseMoved:
        capsuleView.setHoveredTarget(capsuleView.hitTestElement(at: capsuleMousePosition()))
      case .scrollWheel:
        handleScrollWheel(event)
      default:
        break
      }
      super.sendEvent(event)
      return
    }

    switch event.type {
    case .leftMouseDown:
      let (index, _, pagingUp) =  view.click(at: mousePosition())
      if let pagingUp {
        self.pagingUp = pagingUp
      } else {
        self.pagingUp = nil
      }
      if let index, index >= 0 && index < candidates.count {
        self.index = index
      }
    case .leftMouseUp:
      let (index, preeditIndex, pagingUp) = view.click(at: mousePosition())

      if let pagingUp, pagingUp == self.pagingUp {
        _ = inputController?.page(up: pagingUp)
      } else {
        self.pagingUp = nil
      }
      if let preeditIndex, preeditIndex >= 0 && preeditIndex < preedit.utf16.count {
        if preeditIndex < caretPos {
          _ = inputController?.moveCaret(forward: true)
        } else if preeditIndex > caretPos {
          _ = inputController?.moveCaret(forward: false)
        }
      }
      if let index, index == self.index && index >= 0 && index < candidates.count {
        _ = inputController?.selectCandidate(index)
      }
    case .mouseEntered:
      acceptsMouseMovedEvents = true
    case .mouseExited:
      acceptsMouseMovedEvents = false
      if cursorIndex != index {
        update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels, highlighted: index, page: page, lastPage: lastPage, update: false)
      }
      pagingUp = nil
    case .mouseMoved:
      let (index, _, _) = view.click(at: mousePosition())
      if let index = index, cursorIndex != index && index >= 0 && index < candidates.count {
        update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels, highlighted: index, page: page, lastPage: lastPage, update: false)
      }
    case .scrollWheel:
      handleScrollWheel(event)
    default:
      break
    }
    super.sendEvent(event)
  }

  private func handleScrollWheel(_ event: NSEvent) {
    if isShowingCapsule {
      if event.phase == .began {
        scrollDirection = .zero
      } else if event.phase == .ended || (event.phase == .init(rawValue: 0) && event.momentumPhase != .init(rawValue: 0)) {
        if abs(scrollDirection.dy) > 10 {
          inputController?.scrollCapsuleGrid(down: scrollDirection.dy < 0)
        }
        scrollDirection = .zero
      } else if event.phase == .init(rawValue: 0) && event.momentumPhase == .init(rawValue: 0) {
        if scrollTime.timeIntervalSinceNow < -1 {
          scrollDirection = .zero
        }
        scrollTime = .now
        if (scrollDirection.dy >= 0 && event.scrollingDeltaY > 0) || (scrollDirection.dy <= 0 && event.scrollingDeltaY < 0) {
          scrollDirection.dy += event.scrollingDeltaY
        } else {
          scrollDirection = .zero
        }
        if abs(scrollDirection.dy) > 10 {
          inputController?.scrollCapsuleGrid(down: scrollDirection.dy < 0)
          scrollDirection = .zero
        }
      } else {
        scrollDirection.dy += event.scrollingDeltaY
      }
      return
    }
    if event.phase == .began {
      scrollDirection = .zero
    } else if event.phase == .ended || (event.phase == .init(rawValue: 0) && event.momentumPhase != .init(rawValue: 0)) {
      if abs(scrollDirection.dx) > abs(scrollDirection.dy) && abs(scrollDirection.dx) > 10 {
        _ = inputController?.page(up: (scrollDirection.dx < 0) == vertical)
      } else if abs(scrollDirection.dx) < abs(scrollDirection.dy) && abs(scrollDirection.dy) > 10 {
        _ = inputController?.page(up: scrollDirection.dy > 0)
      }
      scrollDirection = .zero
    } else if event.phase == .init(rawValue: 0) && event.momentumPhase == .init(rawValue: 0) {
      if scrollTime.timeIntervalSinceNow < -1 {
        scrollDirection = .zero
      }
      scrollTime = .now
      if (scrollDirection.dy >= 0 && event.scrollingDeltaY > 0) || (scrollDirection.dy <= 0 && event.scrollingDeltaY < 0) {
        scrollDirection.dy += event.scrollingDeltaY
      } else {
        scrollDirection = .zero
      }
      if abs(scrollDirection.dy) > 10 {
        _ = inputController?.page(up: scrollDirection.dy > 0)
        scrollDirection = .zero
      }
    } else {
      scrollDirection.dx += event.scrollingDeltaX
      scrollDirection.dy += event.scrollingDeltaY
    }
  }

  func hide() {
    statusTimer?.invalidate()
    statusTimer = nil
    statusMessage = ""
    pressedCapsuleTarget = nil
    pagingUp = nil
    wasCapsuleExpanded = false
    ignoresMouseEvents = true
    if isVisible {
      orderOut(nil)
    }
    maxHeight = 0
  }

  /// Avoid extra IMK XPC end-of-preedit queries when the capsule is known to place below the line.
  func needsEndPosition(for bundleID: String, startPos: NSRect, expanded: Bool) -> Bool {
    guard usesDynamicCapsule, !expanded, startPos.height > 0 else { return false }
    switch view.currentTheme.capsulePlacement {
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

  func updateDynamicCapsule(
    rows: [CapsuleRowLayout],
    expanded: Bool,
    activeRow: Int,
    activeCol: Int,
    scrollTopRow: Int,
    hasMoreCandidates: Bool,
    animated: Bool = false
  ) {
    if rows.isEmpty {
      if !statusMessage.isEmpty {
        show(status: statusMessage)
        statusMessage = ""
      } else if statusTimer == nil {
        hide()
      }
      return
    }
    statusMessage = ""
    statusTimer?.invalidate()
    statusTimer = nil

    let theme = view.currentTheme
    ignoresMouseEvents = false
    capsuleUsesGlobalIndices = true
    capsuleView.configureDynamic(
      theme: theme,
      rows: rows,
      expanded: expanded,
      activeRow: activeRow,
      activeCol: activeCol,
      scrollTopRow: scrollTopRow,
      hasMoreCandidates: hasMoreCandidates,
      chevronPointsUp: false,
      animated: animated
    )
    showCapsule(theme: theme, expanded: expanded, animated: animated)
  }

  // swiftlint:disable:next cyclomatic_complexity function_parameter_count
  func update(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], comments: [String], labels: [String], highlighted index: Int, page: Int, lastPage: Bool, update: Bool) {
    if update {
      self.preedit = preedit
      self.selRange = selRange
      self.caretPos = caretPos
      self.candidates = candidates
      self.comments = comments
      self.labels = labels
      self.index = index
      self.page = page
      self.lastPage = lastPage
    }
    cursorIndex = index

    if !candidates.isEmpty || !preedit.isEmpty {
      statusMessage = ""
      statusTimer?.invalidate()
      statusTimer = nil
    } else {
      if !statusMessage.isEmpty {
        show(status: statusMessage)
        statusMessage = ""
      } else if statusTimer == nil {
        hide()
      }
      return
    }

    let theme = view.currentTheme
    ignoresMouseEvents = false
    currentScreen()

    if theme.capsule && theme.linear && !theme.vertical && preedit.isEmpty && !candidates.isEmpty {
      capsuleUsesGlobalIndices = false
      let items = candidates.enumerated().map { idx, text in
        CapsuleCandidateItem(globalIndex: idx, text: text)
      }
      let rows = SquirrelCapsuleView.packRows(items: items, theme: theme, expanded: false)
      capsuleView.configureDynamic(
        theme: theme,
        rows: rows,
        expanded: false,
        activeRow: 0,
        activeCol: min(index, max(0, (rows.first?.items.count ?? 1) - 1)),
        scrollTopRow: 0,
        hasMoreCandidates: !lastPage || items.count > (rows.first?.items.count ?? 0),
        chevronPointsUp: false
      )
      showCapsule(theme: theme, expanded: false, refreshScreen: false)
      return
    }

    isShowingCapsule = false
    capsuleBack.isHidden = true
    view.isHidden = false
    view.textView.isHidden = false

    let text = NSMutableAttributedString()
    let preeditRange: NSRange
    let highlightedPreeditRange: NSRange

    if !preedit.isEmpty {
      preeditRange = NSRange(location: 0, length: preedit.utf16.count)
      highlightedPreeditRange = selRange

      let line = NSMutableAttributedString(string: preedit)
      line.addAttributes(theme.preeditAttrs, range: preeditRange)
      line.addAttributes(theme.preeditHighlightedAttrs, range: selRange)
      text.append(line)

      text.addAttribute(.paragraphStyle, value: theme.preeditParagraphStyle, range: NSRange(location: 0, length: text.length))
      if !candidates.isEmpty {
        text.append(NSAttributedString(string: "\n", attributes: theme.preeditAttrs))
      }
    } else {
      preeditRange = .empty
      highlightedPreeditRange = .empty
    }

    var candidateRanges = [NSRange]()
    for i in 0..<candidates.count {
      let attrs = i == index ? theme.highlightedAttrs : theme.attrs
      let labelAttrs = i == index ? theme.labelHighlightedAttrs : theme.labelAttrs
      var commentAttrs = i == index ? theme.commentHighlightedAttrs : theme.commentAttrs

      let label = if theme.candidateFormat.contains(/\[label\]/) {
        if labels.count > 1 && i < labels.count {
          labels[i]
        } else if labels.count == 1 && i < labels.first!.count {
          String(labels.first![labels.first!.index(labels.first!.startIndex, offsetBy: i)])
        } else {
          "\(i+1)"
        }
      } else {
        ""
      }

      let candidate = candidates[i].precomposedStringWithCanonicalMapping
      let comment = comments[i].precomposedStringWithCanonicalMapping

      let line = NSMutableAttributedString(string: theme.candidateFormat, attributes: labelAttrs)
      let candidateText = NSMutableAttributedString(string: candidate, attributes: attrs)
      if candidate.count <= 5 {
        preventLineBreaks(in: candidateText)
      }
      // Apply semantic accent/warning colors only for non-highlighted rows
      if let inputController, !inputController.specialCommentIndices.isEmpty && i != index {
        if let accent = inputController.specialCommentIndices[.commentHighlight], accent.contains(i) {
          if let color = theme.accentCommentTextColor {
            commentAttrs[.foregroundColor] = color
          }
        } else if let warning = inputController.specialCommentIndices[.commentWarning], warning.contains(i) {
          if let color = theme.warningCommentTextColor {
            commentAttrs[.foregroundColor] = color
          }
        }
      }
      let labelText = NSAttributedString(string: label, attributes: labelAttrs)
      let commentText = NSAttributedString(string: comment, attributes: commentAttrs)
      replace(placeholder: "[label]", in: line, with: labelText)
      let labeledLine = line.copy() as! NSAttributedString
      replace(placeholder: "[candidate]", in: line, with: candidateText)
      replace(placeholder: "[comment]", in: line, with: commentText)

      if line.length <= 10 {
        preventLineBreaks(in: line)
      }

      let lineSeparator = NSAttributedString(string: linear ? "  " : "\n", attributes: attrs)
      if i > 0 {
        text.append(lineSeparator)
      }
      let str = lineSeparator.mutableCopy() as! NSMutableAttributedString
      if vertical {
        str.addAttribute(.verticalGlyphForm, value: 1, range: NSRange(location: 0, length: str.length))
      }
      view.separatorWidth = str.boundingRect(with: .zero).width

      let paragraphStyleCandidate = (i == 0 ? theme.firstParagraphStyle : theme.paragraphStyle).mutableCopy() as! NSMutableParagraphStyle
      if linear {
        paragraphStyleCandidate.paragraphSpacingBefore -= theme.linespace
        paragraphStyleCandidate.lineSpacing = theme.linespace
      }
      if !linear, let labelEnd = labeledLine.string.firstMatch(of: /\[(candidate|comment)\]/)?.range.lowerBound {
        let labelString = labeledLine.attributedSubstring(from: NSRange(location: 0, length: labelEnd.utf16Offset(in: labeledLine.string)))
        let labelWidth = labelString.boundingRect(with: .zero, options: [.usesLineFragmentOrigin]).width
        paragraphStyleCandidate.headIndent = labelWidth
      }
      line.addAttribute(.paragraphStyle, value: paragraphStyleCandidate, range: NSRange(location: 0, length: line.length))

      candidateRanges.append(NSRange(location: text.length, length: line.length))
      text.append(line)
    }

    view.textView.textContentStorage?.attributedString = text
    view.textView.setLayoutOrientation(vertical ? .vertical : .horizontal)

    // Force TextKit 2 layout before measuring wrapped text and highlight bounds.
    let textWidth = maxTextWidth()
    let maxTextHeight = vertical ? screenRect.width - theme.edgeInset.width * 2 : screenRect.height - theme.edgeInset.height * 2
    view.textContainer.size = NSSize(width: textWidth, height: maxTextHeight)
    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)

    // Keep very tall wrapped text from auto-scrolling past the first line.
    view.textView.scrollToBeginningOfDocument(nil)

    view.drawView(candidateRanges: candidateRanges, hilightedIndex: index, preeditRange: preeditRange, highlightedPreeditRange: highlightedPreeditRange, canPageUp: page > 0, canPageDown: !lastPage)
    show(refreshScreen: false)
  }

  func updateStatus(long longMessage: String, short shortMessage: String) {
    let theme = view.currentTheme
    switch theme.statusMessageType {
    case .mix:
      statusMessage = shortMessage.isEmpty ? longMessage : shortMessage
    case .long:
      statusMessage = longMessage
    case .short:
      if !shortMessage.isEmpty {
        statusMessage = shortMessage
      } else if let initial = longMessage.first {
        statusMessage = String(initial)
      } else {
        statusMessage = ""
      }
    }
  }

  func load(config: SquirrelConfig, forDarkMode isDark: Bool) {
    if isDark {
      view.darkTheme = SquirrelTheme()
      view.darkTheme.load(config: config, dark: true)
    } else {
      view.lightTheme = SquirrelTheme()
      view.lightTheme.load(config: config, dark: isDark)
    }
  }
}

private extension SquirrelPanel {
  func mousePosition() -> NSPoint {
    var point = NSEvent.mouseLocation
    point = self.convertPoint(fromScreen: point)
    return view.convert(point, from: nil)
  }

  func capsuleMousePosition() -> NSPoint {
    var point = NSEvent.mouseLocation
    point = self.convertPoint(fromScreen: point)
    return capsuleView.convert(point, from: nil)
  }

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
    theme: SquirrelTheme, startPos: NSRect, endPos: NSRect,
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

  func showCapsule(theme: SquirrelTheme, expanded: Bool = false, animated: Bool = false, refreshScreen: Bool = true) {
    if refreshScreen {
      currentScreen()
    }
    guard screenRect.width > 0, screenRect.height > 0, let contentView else { return }
    let wasVisible = isVisible && isShowingCapsule
    let expandToggled = (wasCapsuleExpanded != expanded)
    wasCapsuleExpanded = expanded
    isShowingCapsule = true
    let targetAppearance: NSAppearance? = (theme.native || view.darkTheme.available)
      ? NSApp.effectiveAppearance
      : NSAppearance(named: .aqua)
    if self.appearance?.name != targetAppearance?.name {
      self.appearance = targetAppearance
    }

    let screenPad: CGFloat = 6.0
    let rawSize = capsuleView.fittedSize
    let panelSize = NSSize(
      width: min(rawSize.width, max(120, screenRect.width - 2 * screenPad)),
      height: min(rawSize.height, max(24, screenRect.height - 2 * screenPad))
    )
    let startPos = position
    let endPos = endPosition.height > 0 ? endPosition : position

    let inlineGap: CGFloat = 4.0
    var placedInlineRight = false
    var placedAbove = false
    var panelOrigin = NSPoint.zero

    // Expanded 5-row dropdown always anchors below/above the text line;
    // single-row collapsed capsule uses dynamic inline-right placement.
    if !expanded && shouldPlaceInlineRight(theme: theme, startPos: startPos, endPos: endPos) {
      let candidateX = round(endPos.maxX + inlineGap)
      let candidateY = round(endPos.midY - panelSize.height / 2)
      let fitsRight = (candidateX + panelSize.width) <= (screenRect.maxX - screenPad)
      let fitsVertical = candidateY >= (screenRect.minY + screenPad) &&
                         (candidateY + panelSize.height) <= (screenRect.maxY - screenPad)
      if fitsRight && fitsVertical {
        panelOrigin = NSPoint(x: candidateX, y: candidateY)
        placedInlineRight = true
      }
    }

    if !placedInlineRight {
      let anchorX = round(startPos.minX)
      var candidateX = anchorX
      if candidateX + panelSize.width > screenRect.maxX - screenPad {
        candidateX = screenRect.maxX - screenPad - panelSize.width
      }
      if candidateX < screenRect.minX + screenPad {
        candidateX = screenRect.minX + screenPad
      }

      var candidateY = round(startPos.minY - SquirrelTheme.offsetHeight - panelSize.height)
      if candidateY < screenRect.minY + screenPad {
        candidateY = round(startPos.maxY + SquirrelTheme.offsetHeight)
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

    back.isHidden = true
    view.isHidden = true
    view.textView.isHidden = true
    if capsuleBack.appearance?.name != self.appearance?.name {
      capsuleBack.appearance = self.appearance
    }
    capsuleBack.isHidden = false
    if capsuleView.appearance?.name != self.appearance?.name {
      capsuleView.appearance = self.appearance
    }

    let radius: CGFloat = expanded ? 16.0 : (panelSize.height / 2)
    let radiusChanged = SquirrelCapsuleView.updateBackground(capsuleBack, radius: radius)

    let panelRect = NSRect(origin: panelOrigin, size: panelSize)
    let frameChanged = self.frame != panelRect
    if animated && wasVisible && expandToggled {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.16
        ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        ctx.allowsImplicitAnimation = true
        self.animator().setFrame(panelRect, display: true)
      }
    } else if frameChanged || !wasVisible {
      self.setFrame(panelRect, display: true)
      contentView.frame = NSRect(origin: .zero, size: panelSize)
      contentView.bounds = NSRect(origin: .zero, size: panelSize)
      contentView.boundsRotation = 0
      contentView.setBoundsOrigin(.zero)
      capsuleBack.frame = NSRect(origin: .zero, size: panelSize)
      capsuleView.frame = NSRect(origin: .zero, size: panelSize)
    }

    capsuleView.needsDisplay = true
    if alphaValue != theme.alpha {
      alphaValue = theme.alpha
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

  func maxTextWidth() -> CGFloat {
    let theme = view.currentTheme
    let font: NSFont = theme.font
    let fontScale = font.pointSize / 12
    let textWidthRatio = min(1, 1 / (vertical ? 4 : 3) + fontScale / 12)
    let maxWidth = if vertical {
      screenRect.height * textWidthRatio - theme.edgeInset.height * 2
    } else {
      screenRect.width * textWidthRatio - theme.edgeInset.width * 2
    }
    return maxWidth
  }

  // swiftlint:disable:next cyclomatic_complexity
  func show(refreshScreen: Bool = true) {
    if refreshScreen {
      currentScreen()
    }
    guard screenRect.width > 0, screenRect.height > 0, let contentView else { return }
    let wasVisible = isVisible
    let theme = view.currentTheme
    let targetAppearance: NSAppearance? = (theme.native || view.darkTheme.available)
      ? NSApp.effectiveAppearance
      : NSAppearance(named: .aqua)
    if self.appearance?.name != targetAppearance?.name {
      // user configured only a light theme, set window appearance to light.
      self.appearance = targetAppearance
    }

    view.textView.textContainerInset = theme.edgeInset

    var textWidth = maxTextWidth()
    // Measure natural text height before constraining the panel.
    view.textContainer.size = NSSize(width: textWidth, height: .greatestFiniteMagnitude)

    // Do not let NSTextView shrink the container to the current view width; it can loop or hide text.
    view.textContainer.widthTracksTextView = false
    view.textContainer.heightTracksTextView = false

    view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)
    view.textView.bounds.origin = .zero

    var contentRect = view.contentRect

    // Compute the largest size possible for a giant panel
    var naturalPanelSize = NSSize.zero
    if vertical {
      naturalPanelSize.width = contentRect.height + theme.edgeInset.height * 2
      naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
    } else {
      naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
      naturalPanelSize.height = contentRect.height + theme.edgeInset.height * 2
    }

    let maxAllowedWidth = screenRect.width * 0.95
    let maxAllowedHeight = screenRect.height * 0.95

    let requiresFullScreen = naturalPanelSize.width > maxAllowedWidth || naturalPanelSize.height > maxAllowedHeight

    if requiresFullScreen {
      // Expand line length before fullscreen scaling to avoid wasting screen space on narrow text.
      let area = contentRect.width * contentRect.height
      let screenRatio = maxAllowedWidth / maxAllowedHeight

      let optimalTextWidth: CGFloat
      if vertical {
        // Width = screen height in vertical mode
        optimalTextWidth = sqrt(area / screenRatio)
      } else {
        optimalTextWidth = sqrt(area * screenRatio)
      }

      // If there's extra room for text, tighten the layout
      if optimalTextWidth > textWidth {
        textWidth = optimalTextWidth
        view.textContainer.size = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        view.textLayoutManager.ensureLayout(for: view.textLayoutManager.documentRange)

        contentRect = view.contentRect

        if vertical {
          naturalPanelSize.width = contentRect.height + theme.edgeInset.height * 2
          naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
        } else {
          naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          naturalPanelSize.height = contentRect.height + theme.edgeInset.height * 2
        }
      }
    }

    var panelRect = NSRect.zero

    if requiresFullScreen {
      let scaleX = maxAllowedWidth / naturalPanelSize.width
      let scaleY = maxAllowedHeight / naturalPanelSize.height
      let scale = min(scaleX, scaleY)

      panelRect.size = NSSize(width: naturalPanelSize.width * scale, height: naturalPanelSize.height * scale)

      panelRect.origin = NSPoint(
        x: screenRect.minX + (screenRect.width - panelRect.width) / 2,
        y: screenRect.minY + (screenRect.height - panelRect.height) / 2
      )

      maxHeight = 0
    } else {
      let relMidY = (position.midY - screenRect.minY) / screenRect.height
      if theme.memorizeSize && (vertical && relMidY < 0.5) ||
          (vertical && position.minX + max(contentRect.width, maxHeight) + theme.edgeInset.width * 2 > screenRect.maxX) {
        if contentRect.width >= maxHeight {
          maxHeight = contentRect.width
        } else {
          contentRect.size.width = maxHeight
          if vertical {
            naturalPanelSize.height = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          } else {
            naturalPanelSize.width = contentRect.width + theme.edgeInset.width * 2 + theme.pagingOffset
          }
        }
      }

      panelRect.size = naturalPanelSize

      if vertical {
        // Anchor vertical panels on one side of the cursor to avoid jumping while typing.
        if relMidY >= 0.5 {
          panelRect.origin.y = position.minY - SquirrelTheme.offsetHeight - panelRect.height + theme.pagingOffset
        } else {
          panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight
        }
        panelRect.origin.x = position.minX - panelRect.width - SquirrelTheme.offsetHeight
        if view.preeditRange.length > 0, let preeditTextRange = view.convert(range: view.preeditRange) {
          let preeditRect = view.contentRect(range: preeditTextRange)
          panelRect.origin.x += preeditRect.height + theme.edgeInset.width
        }
      } else {
        panelRect.origin = NSPoint(x: position.minX - theme.pagingOffset, y: position.minY - SquirrelTheme.offsetHeight - panelRect.height)
      }

      if panelRect.maxX > screenRect.maxX { panelRect.origin.x = screenRect.maxX - panelRect.width }
      if panelRect.minX < screenRect.minX { panelRect.origin.x = screenRect.minX }
      if panelRect.minY < screenRect.minY {
        if vertical { panelRect.origin.y = screenRect.minY } else { panelRect.origin.y = position.maxY + SquirrelTheme.offsetHeight }
      }
      if panelRect.maxY > screenRect.maxY { panelRect.origin.y = screenRect.maxY - panelRect.height }
      if panelRect.minY < screenRect.minY { panelRect.origin.y = screenRect.minY }
    }

    let frameChanged = self.frame != panelRect
    if frameChanged || !wasVisible {
      self.setFrame(panelRect, display: true)
    }

    // Keep the window frame at the scaled physical size while drawing in natural coordinates through bounds.
    contentView.frame = NSRect(origin: .zero, size: panelRect.size)
    contentView.bounds = NSRect(origin: .zero, size: naturalPanelSize)

    if vertical {
      contentView.boundsRotation = -90
      contentView.setBoundsOrigin(NSPoint(x: 0, y: naturalPanelSize.width))
    } else {
      contentView.boundsRotation = 0
      contentView.setBoundsOrigin(.zero)
    }

    view.textView.boundsRotation = 0
    view.textView.setBoundsOrigin(.zero)

    // Subviews must read the post-rotation bounds; Cocoa adjusts the origin and swaps dimensions in vertical mode.
    let subviewFrame = contentView.bounds
    view.frame = subviewFrame

    var textFrame = subviewFrame
    textFrame.size.width -= theme.pagingOffset
    textFrame.origin.x += theme.pagingOffset
    view.textView.frame = textFrame

    if theme.translucency {
      var backFrame = subviewFrame
      backFrame.size.width += theme.pagingOffset
      back.frame = backFrame
      let effApp = NSApp.effectiveAppearance
      if back.appearance?.name != effApp.name {
        back.appearance = effApp
      }
      back.isHidden = false
    } else {
      back.isHidden = true
    }

    if alphaValue != theme.alpha {
      alphaValue = theme.alpha
    }
    if !wasVisible || frameChanged || theme.showPaging {
      invalidateShadow()
    }
    if !isVisible {
      orderFrontRegardless()
    }
    // voila!
  }

  func show(status message: String) {
    ignoresMouseEvents = true
    let theme = view.currentTheme
    if theme.capsule && theme.linear && !theme.vertical {
      capsuleView.configureStatus(theme: theme, message: message)
      showCapsule(theme: theme)
      statusTimer?.invalidate()
      statusTimer = Timer.scheduledTimer(withTimeInterval: SquirrelTheme.showStatusDuration, repeats: false) { [weak self] _ in
        self?.hide()
      }
      return
    }
    isShowingCapsule = false
    capsuleBack.isHidden = true
    view.isHidden = false
    view.textView.isHidden = false
    let text = NSMutableAttributedString(string: message, attributes: theme.attrs)
    text.addAttribute(.paragraphStyle, value: theme.paragraphStyle, range: NSRange(location: 0, length: text.length))
    view.textContentStorage.attributedString = text
    view.textView.setLayoutOrientation(vertical ? .vertical : .horizontal)
    view.drawView(candidateRanges: [NSRange(location: 0, length: text.length)], hilightedIndex: -1,
                  preeditRange: .empty, highlightedPreeditRange: .empty, canPageUp: false, canPageDown: false)
    show()

    statusTimer?.invalidate()
    statusTimer = Timer.scheduledTimer(withTimeInterval: SquirrelTheme.showStatusDuration, repeats: false) { [weak self] _ in
      self?.hide()
    }
  }

  func replace(placeholder: String, in text: NSMutableAttributedString, with replacement: NSAttributedString) {
    let string = text.string
    for range in string.ranges(of: placeholder).reversed() {
      text.replaceCharacters(in: convert(range: range, in: string), with: replacement)
    }
  }

  func preventLineBreaks(in text: NSMutableAttributedString) {
    let string = text.string
    let range = convert(range: string.dropFirst().startIndex..<string.endIndex, in: string)
    text.addAttribute(.noBreak, value: true, range: range)
  }

  func convert(range: Range<String.Index>, in string: String) -> NSRange {
    let startPos = range.lowerBound.utf16Offset(in: string)
    let endPos = range.upperBound.utf16Offset(in: string)
    return NSRange(location: startPos, length: endPos - startPos)
  }

  static func makeBackgroundView() -> NSView {
    if #available(macOS 26.0, *) {
      let glassView = NSGlassEffectView()
      glassView.style = .regular
      return glassView
    } else {
      let visualEffectView = NSVisualEffectView()
      visualEffectView.blendingMode = .behindWindow
      visualEffectView.material = .hudWindow
      visualEffectView.state = .active
      return visualEffectView
    }
  }
}
