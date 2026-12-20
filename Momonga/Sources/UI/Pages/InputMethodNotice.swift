import SwiftUI

/// Shared by the guide and Pinyin & Keys. Only an explicit retry can send
/// another request. Opening the help panel has no activation side effects.
struct InputMethodNotice: View {
  @ObservedObject var setup: InputMethodSetup
  var canRetry = true
  @State private var showHelp = false
  @State private var openFailed = false

  var body: some View {
    if let message = setup.message {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          label(message).fixedSize()
          actions.fixedSize()
        }
        VStack(spacing: 6) {
          label(message).fixedSize(horizontal: false, vertical: true)
          actions
        }
      }
      .font(.rowDetail)
      .controlSize(.small)
      .onChange(of: setup.phase) { _, phase in
        if !phase.offersHelp { showHelp = false }
      }
    }
  }

  private func label(_ message: String) -> some View {
    HStack(spacing: 7) {
      if setup.phase.canRetry {
        Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.warn)
      } else if setup.phase == .ready {
        Image(systemName: "checkmark.circle").foregroundStyle(Color.ok)
      } else {
        ProgressView().controlSize(.small)
      }
      Text(message).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private var actions: some View {
    if setup.phase.canRetry {
      HStack(spacing: 10) {
        Button(setup.phase == .deferred ? L("启用输入法", "Enable Input Method") : L("重试", "Retry")) {
          setup.start(retry: true)
        }
          .disabled(!canRetry)
        if setup.phase.offersHelp {
          Button(L("其他方式", "Other Options")) {
            openFailed = false
            showHelp = true
          }
          .buttonStyle(.link)
          .popover(isPresented: $showHelp) {
            VStack(alignment: .leading, spacing: 10) {
              Text(L("没有看到确认框？", "No confirmation prompt?")).font(.headline)
              Text(L("如果“系统设置”已打开，请先检查是否有待确认的提示。也可以在“键盘”中找到“文本输入”，点“编辑…”和 ＋，搜索“小飞鼠”或 Momonga 并添加。",
                     "Check System Settings for a pending prompt. To add Momonga manually, go to Keyboard → Text Input, click Edit, then +. Search for Momonga and click Add."))
              Text(L("添加后会自动更新状态。也可以先继续设置。", "We’ll detect when it’s added. You can continue setup now."))
                .foregroundStyle(.secondary)
              if openFailed {
                Text(L("请从苹果菜单打开“系统设置” → “键盘”。", "Open System Settings → Keyboard from the Apple menu."))
              } else {
                Button(L("打开键盘设置", "Open Keyboard Settings")) {
                  if SystemLinks.openKeyboardSettings() { showHelp = false } else { openFailed = true }
                }
              }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 292, alignment: .leading)
            .padding(16)
          }
        }
      }
    }
  }
}
