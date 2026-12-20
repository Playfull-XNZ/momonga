import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ExperimentsPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var diagnostics = ProductDiagnostics.shared
  @State private var permission: DiagnosticPermission?
  @State private var preview: ReportPreview?
  @State private var exporting = false
  @State private var exportFailed = false

  var body: some View {
    Page(title: StudioPage.experiments.label) {
      if let choice = coordinator.inputIcon {
        Card {
          InputIconControls(choice: choice, changing: coordinator.changingIcon,
                            needsRestart: coordinator.iconNeedsRestart) { next in
            Task { await coordinator.setInputIcon(next) }
          }
          .disabled(coordinator.applyingConfiguration || coordinator.isRecording || coordinator.isProcessing)
        }
      }
      DictationExperiments(coordinator: coordinator)
      Card {
        if let endpoint = diagnostics.endpoint {
          ToggleRow(
            title: L("帮助改进小飞鼠", "Help Improve Momonga"),
            detail: L("自动分享脱敏的使用日志和故障报告。", "Automatically share redacted usage and error reports."),
            icon: "waveform.path.ecg",
            isOn: Binding(get: { diagnostics.enabled }, set: { on in
              if on { permission = DiagnosticPermission(endpoint: endpoint) }
              else { diagnostics.setEnabled(false) }
            })
          )
          RowDivider(leading: 54)
        }
        SettingRow(title: L("诊断日志", "Diagnostic Log"),
                   detail: L("预览、复制或保存最近两分钟的记录。", "Review, copy or save the last two minutes."),
                   icon: "doc.text") {
          Button(L("导出日志…", "Export Log…")) {
            exporting = true
            Task {
              defer { exporting = false }
              if let report = await diagnostics.export() {
                preview = ReportPreview(json: report.json)
              } else {
                exportFailed = true
              }
            }
          }
          .disabled(exporting)
          .controlSize(.small)
        }
      }
    }
    .onAppear { coordinator.refreshInputIcon() }
    .sheet(item: $permission) { request in
      DiagnosticConsent(request: request) {
        if request.endpoint == diagnostics.endpoint { diagnostics.setEnabled(true) }
      }
    }
    .sheet(item: $preview) { snapshot in
      DiagnosticPreview(snapshot: snapshot)
    }
    .alert(L("请在安全输入结束后再导出日志。", "Try exporting again after secure input ends."), isPresented: $exportFailed) {
      Button(L("好", "OK")) {}
    }
  }
}

private struct DictationExperiments: View {
  @ObservedObject var coordinator: DictationCoordinator
  @State private var requestingFocus = false
  @State private var returningFromSettings = false
  @State private var scope = DictationFocusAccess.Scope.none

  private var panelDetail: String {
    switch coordinator.dictationPanel {
    case .off: return L("使用英文等键盘布局听写时，减少输入法切换。首次启用需系统确认。", "Reduce input method switching with keyboard layouts such as English. Requires system approval.")
    case .ready: return L("使用英文等键盘布局时，优先通过听写面板填入文字。", "Prefer the panel for dictation with keyboard layouts such as English.")
    case .updateRequired: return L("更新面板后生效。当前仍使用原有方式听写。", "Update the panel to use it. Regular dictation is still available.")
    case .incompatible: return L("面板版本不兼容。当前仍使用原有方式听写。", "Incompatible panel version. Regular dictation is still available.")
    }
  }

  private var focusDetail: String {
    guard coordinator.settings.assistDictationFocus else {
      return L("实时听写时辅助判断输入焦点，失焦后在浮窗显示文字。", "Check focus during live dictation and show text in the overlay when focus is lost.")
    }
    switch scope {
    case .none: return L("尚未授权。请在系统设置中选择允许访问的 App。", "Choose which apps to allow in System Settings.")
    case .selected: return L("仅在获准的 App 中检查输入焦点，失焦时显示听写文字。", "Check focus in permitted apps and show text when focus is lost.")
    case .all: return L("已获所有 App 的权限。仅在听写时检查当前输入焦点。", "Access to all apps. Focus is checked only during dictation.")
    }
  }

  private func refresh() {
    coordinator.refreshDictationPanel()
    guard DictationFocusAccess.supported, returningFromSettings || coordinator.settings.assistDictationFocus else { return }
    scope = DictationFocusAccess.scope()
    if returningFromSettings && scope != .none {
      coordinator.updateSettings { $0.assistDictationFocus = true }
    }
    returningFromSettings = false
  }

  private func authorize(all: Bool) {
    returningFromSettings = true
    DictationFocusAccess.openSettings(requestAll: all)
  }

  var body: some View {
    Card {
      ToggleRow(
        title: L("切换输入法后保留听写结果", "Keep Results When Switching Input Methods"),
        detail: L("从其他输入法开始听写时，填入后保留浮窗 5 秒。点按可复制全文。", "When dictating from another input method, keep the result for 5 seconds after insertion. Click to copy the full text."),
        icon: "text.bubble",
        isOn: coordinator.binding(\.keepTranscriptAfterSwitch)
      )
      if DictationPanelAccess.isBundled {
        RowDivider(leading: 54)
        let title = L("听写面板", "Dictation Input Panel")
        SettingRow(title: title, detail: panelDetail, icon: "keyboard") {
          if coordinator.dictationPanel == .updateRequired {
            Button(L("更新", "Update")) { Task { await coordinator.setDictationPanel(true) } }
              .controlSize(.small)
          }
          Toggle(title, isOn: Binding(get: { coordinator.dictationPanel.enabled }, set: { enabled in
            Task { await coordinator.setDictationPanel(enabled) }
          }))
          .toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
        .disabled(coordinator.isRecording || coordinator.isProcessing || coordinator.changingIcon)
      }
      if DictationFocusAccess.supported {
        RowDivider(leading: 54)
        SettingRow(title: DictationFocusAccess.permissionName, detail: focusDetail, icon: "scope") {
          if coordinator.settings.assistDictationFocus {
            Button(L("管理…", "Manage…")) { DictationFocusAccess.openSettings() }
              .controlSize(.small)
          }
          Toggle(DictationFocusAccess.permissionName, isOn: Binding(get: { coordinator.settings.assistDictationFocus }, set: { enable in
            if enable {
              scope = DictationFocusAccess.scope()
              if scope == .none { requestingFocus = true; return }
            }
            returningFromSettings = false
            coordinator.updateSettings { $0.assistDictationFocus = enable }
          }))
          .toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
      }
    }
    .onAppear(perform: refresh)
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    .alert(L("允许小飞鼠检查输入焦点？", "Allow Momonga to check input focus?"), isPresented: $requestingFocus) {
      if #available(macOS 27.3, *) {
        Button(L("选择 App…", "Choose Apps…")) { authorize(all: false) }
        Button(L("所有 App…", "All Apps…")) { authorize(all: true) }
      } else {
        Button(L("打开系统设置…", "Open System Settings…")) { authorize(all: true) }
      }
      Button(L("取消", "Cancel"), role: .cancel) {}
    } message: {
      let name = DictationFocusAccess.permissionName
      Text(L("在「隐私与安全性」的「\(name)」中添加小飞鼠。此权限允许读取和控制获准的 App。小飞鼠仅用这项权限检查焦点，不通过它读取正文。关闭此功能后，可在系统设置中撤销授权。",
             "Add Momonga under Privacy & Security → \(name). This allows reading and controlling approved apps. Momonga uses this permission only to check focus. Revoke access in System Settings."))
    }
    .alert(L("听写面板", "Dictation Input Panel"), isPresented: Binding(
      get: { coordinator.dictationPanelError != nil }, set: { if !$0 { coordinator.dictationPanelError = nil } }
    )) {
      Button(L("好", "OK")) {}
    } message: { Text(coordinator.dictationPanelError ?? "") }
  }
}

struct InputIconControls: View {
  let choice: InputIconChoice
  let changing: Bool
  let needsRestart: Bool
  let select: (InputIconChoice) -> Void

  var restartHint: String {
    needsRestart
      ? L("已保存，重启 Mac 后生效", "Saved. Restart your Mac to apply.")
      : L("更换后需重启 Mac", "Changing the icon requires a Mac restart")
  }

  var body: some View {
    SettingRow(title: L("输入法图标", "Input Icon"), detail: restartHint, icon: "menubar.rectangle") {
      picker.disabled(changing)
    }
  }

  var picker: some View {
    SegmentedControl(selection: Binding(get: { choice }, set: select), options: [
      SegmentOption(.momonga, L("飞鼠头像", "Momonga"), templateImage: "rime-momonga"),
      SegmentOption(.zhong, "中", templateImage: "rime-zhong"),
    ])
    .frame(width: 108)
  }
}

struct DiagnosticPermission: Identifiable {
  let id = UUID()
  let endpoint: URL

  var message: String {
    let host = endpoint.host ?? ""
    return L("""
      小飞鼠会把最近两分钟的操作和故障发送给开发者（\(host)），用于排查问题和改进体验。使用时约每两分钟发送一次，遇到故障会提前发送。

      包含系统与小飞鼠版本、芯片类型、输入目标应用标识、拼音方案、听写服务和状态、操作顺序、耗时和错误类型。语音只统计录音时长、停顿次数和总时长。

      不含按键、拼音、候选词、输入文字、听写原文、录音或密钥。可随时关闭，已发送的日志最多保留 14 天。
      """, """
      Momonga sends the last two minutes of activity and errors to the developers (\(host)) to diagnose problems and improve the app. Reports are sent about every two minutes during use and sooner on failure.

      Reports include macOS and app versions, CPU architecture, target app IDs, pinyin scheme, dictation service and state, event order, timing and error types. Audio statistics cover duration, pause count and total pause time only.

      No keystrokes, pinyin, candidates, typed text, transcripts, audio or credentials. Turn off anytime. Reports are retained for up to 14 days.
      """)
  }
}

struct DiagnosticConsent: View {
  let request: DiagnosticPermission
  let enable: () -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Label(L("分享使用日志和故障报告？", "Share usage and error reports?"), systemImage: "hand.raised")
        .font(.headline)
      Text(verbatim: request.message).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(L("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
        Button(L("同意并开启", "Agree and Enable")) { enable(); dismiss() }
          .buttonStyle(.borderedProminent)
      }
    }
    .padding(22)
    .frame(width: 430)
  }
}

private struct ReportPreview: Identifiable {
  let id = UUID()
  let json: Data
}

private struct DiagnosticPreview: View {
  let snapshot: ReportPreview
  @Environment(\.dismiss) private var dismiss
  @State private var exportFailed = false
  @State private var copied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(L("诊断日志", "Diagnostic Log")).font(.headline)
      ScrollView {
        Text(verbatim: String(decoding: snapshot.json, as: UTF8.self))
          .font(.system(size: 12, design: .monospaced))
          .textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
      }
      .background(Color.editorSurface, in: RoundedRectangle(cornerRadius: 10))
      if exportFailed {
        ResultLine(ok: false, text: L("导出失败，请重试。", "Export failed. Try again."))
      }
      HStack {
        Button(L("存储为…", "Save As…")) { export() }
        Button(copied ? L("已复制", "Copied") : L("复制", "Copy")) {
          copied = DiagnosticExport.copy(snapshot.json, to: .general)
          exportFailed = !copied
        }
        Spacer()
        Button(L("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
      }
    }
    .padding(22)
    .frame(width: 510, height: 390)
  }

  private func export() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Momonga-Diagnostics.json"
    panel.title = L("导出日志", "Export Log")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      try DiagnosticExport.save(snapshot.json, to: url)
      exportFailed = false
    } catch {
      exportFailed = true
    }
  }
}

enum DiagnosticExport {
  @MainActor static func copy(_ json: Data, to board: NSPasteboard) -> Bool {
    board.clearContents()
    return board.setString(String(decoding: json, as: UTF8.self), forType: .string)
  }

  // Write with restrictive permissions from the start, including when replacing an older export.
  static func save(_ json: Data, to url: URL) throws {
    guard url.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
    let temp = url.deletingLastPathComponent().appendingPathComponent(".momonga-\(UUID().uuidString)")
    let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      try file.write(contentsOf: json)
      try file.close()
      guard rename(temp.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    } catch {
      unlink(temp.path)
      throw error
    }
  }
}
