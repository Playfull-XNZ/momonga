import AppKit
import WebKit

// Exercise the WebKit side independently of the IMK proxy. Only this offline
// fixture may inspect the DOM. The production IME has no access to it.
@main @MainActor enum WebEditorTests {
  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    Task {
      do {
        try await check()
        print("WebKit: normal, cleared, replaced, rolled back and equal-length edits passed")
        exit(0)
      } catch { fatalError("WebKit fixture failed: \(error)") }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { fatalError("WebKit fixture timed out") }
    NSApp.run()
  }

  private static func check() async throws {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let frame = NSRect(x: 0, y: 0, width: 780, height: 940)
    let web = WKWebView(frame: frame, configuration: config)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = web
    let page = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
    web.loadHTMLString(page, baseURL: nil)
    repeat { try await Task.sleep(for: .milliseconds(20)) } while web.isLoading
    guard let client = web as? NSTextInputClient else { fatalError("Missing WebKit text client") }
    let none = NSRange(location: NSNotFound, length: 0)
    let text = "你好小飞鼠。"
    let expected = [text, "", "", "", String(repeating: "例", count: text.utf16.count)]
    for (index, final) in expected.enumerated() {
      let field = "document.querySelectorAll('[contenteditable]')[\(index)]"
      _ = try await web.evaluateJavaScript(field + ".focus()")
      for draft in ["你好", "你好小飞鼠"] {
        client.setMarkedText(draft, selectedRange: NSRange(location: draft.utf16.count, length: 0), replacementRange: none)
        _ = try await web.evaluateJavaScript("document.activeElement.tagName")
      }
      client.insertText(text, replacementRange: none)
      // Let the editor's queued rollback run before comparing final values.
      let result = try await web.callAsyncJavaScript("""
        await new Promise(resolve => setTimeout(resolve, 20))
        const field = \(field), selection = getSelection()
        let offset = -1
        if (selection.isCollapsed && field.contains(selection.anchorNode)) {
          const prefix = document.createRange()
          prefix.selectNodeContents(field)
          prefix.setEnd(selection.anchorNode, selection.anchorOffset)
          offset = prefix.toString().length
        }
        return [field.textContent, document.querySelectorAll('output')[\(index)].textContent, String(offset)]
        """, arguments: [:], in: nil, contentWorld: .page) as? [String]
      guard let result, result.count == 3 else { fatalError("Missing editor \(index)") }
      precondition(result[0] == final, "Editor \(index): \(result[1])")
      if !final.isEmpty {
        // An offscreen WebKit client can withhold its IMK range. Check the
        // actual DOM caret in both the intact and same-size replacement cases.
        precondition(Int(result[2]) == text.utf16.count, "Editor \(index): caret \(result[2])")
      }
      precondition(!result[1].contains("预览 0") && !result[1].contains("输入事件 0"))
      precondition(!window.isVisible && !window.isKeyWindow && !NSApp.isActive)
    }
  }
}
