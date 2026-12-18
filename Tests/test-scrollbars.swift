import AppKit
import SwiftUI

private struct SamplePage: View {
  let showEditor: Bool
  var body: some View {
    HStack {
      ScrollView(.vertical, showsIndicators: false) { Color.clear.frame(width: 100, height: 900) }
      ScrollView {
        if showEditor {
          TextEditor(text: .constant(String(repeating: "Sample\n", count: 100))).frame(height: 120)
        }
        Text("Page").frame(height: 1500)
      }
    }
  }
}

@main
@MainActor
struct ScrollbarTests {
  static func main() {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 430),
                          styleMask: .borderless, backing: .buffered, defer: false)
    let host = StudioHostingController(rootView: SamplePage(showEditor: false))
    host.sizingOptions = []
    window.contentViewController = host
    window.setContentSize(NSSize(width: 500, height: 430))
    let always = CommandLine.arguments.last == "Always"
    for showEditor in [false, true] {
      host.rootView = SamplePage(showEditor: showEditor)
      window.appearance = NSAppearance(named: showEditor ? .darkAqua : .aqua)
      host.view.layoutSubtreeIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.1))
      let views = scrollViews(in: host.view)
      precondition(views.filter { !$0.hasVerticalScroller }.count == 1, "Sidebar must stay hidden")
      let visible = views.filter(\.hasVerticalScroller)
      precondition(visible.count == (showEditor ? 2 : 1))
      for scroll in visible {
        precondition(scroll.scrollerStyle == (always ? .legacy : .overlay))
        check(scroll)
        if showEditor {
          // Simulate an input device change while the page stays open.
          scroll.scrollerStyle = always ? .overlay : .legacy
          host.view.layoutSubtreeIfNeeded()
          precondition(scroll.scrollerStyle == (always ? .overlay : .legacy))
          check(scroll)
        }
      }
    }
    print("4 pt settings and editor scroll bars passed (\(CommandLine.arguments.last!))")
  }

  private static func scrollViews(in view: NSView) -> [NSScrollView] {
    [view].compactMap { $0 as? NSScrollView } + view.subviews.flatMap { scrollViews(in: $0) }
  }

  private static func check(_ scroll: NSScrollView) {
    guard let bar = scroll.verticalScroller as? ThinScroller, bar.isEnabled,
          let bitmap = bar.bitmapImageRepForCachingDisplay(in: bar.bounds) else {
      preconditionFailure("Missing active scroll bar")
    }
    // Scrolling makes an initially hidden overlay thumb visible.
    let start = bar.rect(for: .knob).minY
    scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY + 100))
    scroll.reflectScrolledClipView(scroll.contentView)
    let knob = bar.rect(for: .knob)
    precondition(knob.minY > start, "Thumb must follow content")
    bar.cacheDisplay(in: bar.bounds, to: bitmap)
    let scale = CGFloat(bitmap.pixelsWide) / bar.bounds.width
    let ink = (0..<bitmap.pixelsWide).filter {
      (bitmap.colorAt(x: $0, y: Int(knob.midY * scale))?.alphaComponent ?? 0) > 0
    }
    precondition(CGFloat(ink.count) == 4 * scale, "Expected a 4 pt thumb and transparent track")
    precondition(bar.accessibilityRole() == .scrollBar && bar.action != nil && bar.target != nil)
    let edge = NSPoint(x: knob.minX + 0.5, y: knob.midY)
    precondition(bar.testPart(bar.convert(edge, to: nil)) == .knob, "Native drag area shrank")
  }
}
