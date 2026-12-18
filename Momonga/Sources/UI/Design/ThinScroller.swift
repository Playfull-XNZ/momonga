import AppKit
import SwiftUI

final class StudioHostingController<Content: View>: NSHostingController<Content> {
  override func viewDidLayout() {
    super.viewDidLayout()
    // SwiftUI creates scroll views as pages and nested editors appear.
    installScrollers(in: view)
  }

  private func installScrollers(in view: NSView) {
    if let scroll = view as? NSScrollView {
      if scroll.hasVerticalScroller, let current = scroll.verticalScroller,
         !(current is ThinScroller) {
        let scroller = ThinScroller(frame: current.frame)
        scroller.controlSize = current.controlSize
        scroll.verticalScroller = scroller
        scroll.reflectScrolledClipView(scroll.contentView)
      }
      if let document = scroll.documentView { installScrollers(in: document) }
      return
    }
    for child in view.subviews { installScrollers(in: child) }
  }
}

/// Keep AppKit's hit area, accessibility, and overlay fading in both scroll bar styles.
final class ThinScroller: NSScroller {
  override class var isCompatibleWithOverlayScrollers: Bool { true }

  override func drawKnob() {
    let knob = rect(for: .knob)
    guard isEnabled, !knob.isEmpty else { return }
    let width: CGFloat = 4
    let pill = NSRect(x: round(knob.midX - width / 2), y: knob.minY, width: width, height: knob.height)
    NSColor.secondaryLabelColor.setFill()
    NSBezierPath(roundedRect: pill, xRadius: width / 2, yRadius: width / 2).fill()
  }

  override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
}
