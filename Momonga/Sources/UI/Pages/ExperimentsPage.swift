import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ExperimentsPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var l10n = L10n.shared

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
      DiagnosticSection(diagnostics: .shared)
    }
    .onAppear { coordinator.refreshInputIcon() }
  }
}

struct DiagnosticSection: View {
  @ObservedObject var diagnostics: ProductDiagnostics
  @State private var permission: DiagnosticPermission?
  @State private var feedback: DiagnosticPermission?
  @State private var preview: ReportPreview?
  @State private var exporting = false
  @State private var exportFailed = false

  private var sharingDetail: String {
    guard diagnostics.enabled, let status = diagnostics.lastDelivery else {
      return L("自动分享脱敏的使用日志和故障报告。", "Automatically share redacted usage and error reports.")
    }
    let format = Date.FormatStyle().locale(L10n.shared.locale).month().day().hour().minute()
    switch status {
    case .sent(let date):
      let time = date.formatted(format)
      return L("上次自动发送于 \(time)", "Last shared automatically on \(time)")
    case .failed(let date):
      let time = date.formatted(format)
      return L("\(time) 自动发送失败", "Automatic sharing failed on \(time)")
    }
  }

  var body: some View {
    FormSection(title: diagnostics.endpoint == nil ? nil : L("诊断与反馈", "Diagnostics & Feedback")) {
      if let endpoint = diagnostics.endpoint {
        Button(L("报告问题…", "Report an Issue…")) {
          feedback = DiagnosticPermission(endpoint: endpoint)
        }
        .buttonStyle(.link)
        .font(.rowDetail)
      }
    } content: {
      Card {
        if let endpoint = diagnostics.endpoint {
          ToggleRow(
            title: L("帮助改进小飞鼠", "Help Improve Momonga"),
            detail: sharingDetail,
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
          Button(L("导出日志…", "Export Log…")) { exporting = true }
            .controlSize(.small)
        }
      }
    }
    .disabled(exporting)
    .task(id: exporting) {
      guard exporting else { return }
      defer { exporting = false }
      let report = await diagnostics.export()
      guard !Task.isCancelled else { return }
      if let report { preview = ReportPreview(json: report.json) }
      else { exportFailed = true }
    }
    .sheet(item: $feedback) { request in
      DiagnosticFeedbackSheet(diagnostics: diagnostics, request: request)
    }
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

  func feedbackMessage(sharing: Bool) -> String {
    let host = endpoint.host ?? ""
    let scope = sharing
      ? L("自动分享已开启，记录可包含目标 App 标识和输入法事件。",
          "Automatic sharing is on. Events may include target app IDs and input method activity.")
      : L("仅附主程序的脱敏记录，不含目标 App 标识和输入法事件。本次发送不会开启自动分享。",
          "Only redacted activity from the main app is included. No target app IDs or input method events. Automatic sharing stays off.")
    return L("报告包含系统与应用信息、最近两分钟的操作记录，以及语音时长和停顿统计，不含输入内容或录音。\(scope)\n\n发送至 \(host)，最多保留 14 天。",
             "Includes system and app details, two minutes of activity, speech duration and pause counts. No text, transcripts or recordings. \(scope)\n\nSent to \(host) and kept for up to 14 days.")
  }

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

extension DiagnosticReport.Feedback.Issue {
  var label: String {
    switch self {
    case .pinyin: L("拼音输入", "Pinyin input")
    case .candidates: L("候选栏", "Candidate bar")
    case .switching: L("输入法切换", "Input method switching")
    case .dictation: L("语音识别", "Speech recognition")
    case .missingText: L("听写文字未填入", "Dictation didn’t insert text")
    case .wrongTarget: L("听写文字填错位置", "Text inserted in the wrong place")
    case .duplicateText: L("听写文字重复填入", "Text inserted twice")
    case .voiceShortcut: L("听写快捷键", "Dictation shortcut")
    case .audio: L("麦克风或录音", "Microphone or recording")
    case .slow: L("响应缓慢", "Slow response")
    case .crash: L("意外退出", "Unexpected quit")
    case .update: L("安装或更新", "Installation or update")
    case .other: L("其他", "Other")
    }
  }
}

extension DiagnosticReport.Feedback.Frequency {
  var label: String {
    switch self {
    case .once: L("一次", "Once")
    case .sometimes: L("偶尔", "Sometimes")
    case .always: L("每次", "Every time")
    }
  }
}

@MainActor @Observable
final class DiagnosticFeedbackDraft {
  typealias Feedback = DiagnosticReport.Feedback
  var issue: Feedback.Issue?
  var frequency: Feedback.Frequency = .once
  private(set) var preview: ProductDiagnostics.FeedbackPreview?
  private(set) var receipt: UUID?
  private(set) var work: Task<Void, Never>?
  private(set) var rejected = false
  private(set) var saved = false
  var errorMessage: String?

  func clearPreview() {
    work?.cancel()
    work = nil
    preview = nil
    rejected = false
    saved = false
    errorMessage = nil
  }

  private func expirePreview() {
    clearPreview()
    errorMessage = L("预览已过期或正在安全输入，请稍后重新预览。", "The preview expired or secure input is active. Preview again to continue.")
  }

  func saveFailedReport(using diagnostics: ProductDiagnostics, chooseFile: () -> URL?) {
    guard work == nil, errorMessage != nil, let report = preview else { return }
    guard diagnostics.isCurrentFeedback(report) else { expirePreview(); return }
    let destination = chooseFile()
    // The save panel can stay open beyond the preview lifetime.
    guard preview?.id == report.id else { return }
    guard diagnostics.isCurrentFeedback(report) else { expirePreview(); return }
    guard let destination else { return }
    do {
      try DiagnosticExport.save(report.json, to: destination)
      saved = true
    } catch {
      errorMessage = L("日志保存失败，请重试。", "Couldn’t save the log. Try again.")
    }
  }

  func prepare(using diagnostics: ProductDiagnostics) {
    guard let issue, work == nil, receipt == nil, preview == nil else { return }
    errorMessage = nil
    let feedback = Feedback(issue: issue, frequency: frequency)
    work = Task {
      let result = await diagnostics.previewFeedback(feedback)
      guard !Task.isCancelled else { return }
      work = nil
      preview = result
      if result == nil {
        errorMessage = L("暂时无法预览，请在安全输入结束后重试。", "Preview unavailable. Try again after secure input ends.")
      }
    }
  }

  func submit(using diagnostics: ProductDiagnostics) {
    guard work == nil, receipt == nil, !rejected, let report = preview else { return }
    errorMessage = nil
    work = Task {
      defer { if !Task.isCancelled { work = nil } }
      do {
        let id = try await diagnostics.submitFeedback(report)
        guard !Task.isCancelled else { return }
        receipt = id
        preview = nil
      } catch {
        guard !Task.isCancelled else { return }
        guard diagnostics.isCurrentFeedback(report), (error as? URLError)?.code != .cancelled else {
          expirePreview()
          return
        }
        switch error {
        case DiagnosticUpload.Rejection.busy:
          errorMessage = L("收件箱暂时无法接收报告，请稍后重试或先保存日志。", "The inbox is busy. Try again later or save the log now.")
        case DiagnosticUpload.Rejection.invalid:
          rejected = true
          errorMessage = L("无法接收此报告，请保存日志并联系开发者。", "This report was rejected. Save the log and contact the developers.")
        default:
          errorMessage = L("未收到回执。请检查网络后重试。", "No receipt received. Check your connection and try again.")
        }
      }
    }
  }
}

struct DiagnosticFeedbackSheet: View {
  private typealias Feedback = DiagnosticReport.Feedback
  @ObservedObject var diagnostics: ProductDiagnostics
  let request: DiagnosticPermission
  @Environment(\.dismiss) private var dismiss
  @State private var draft = DiagnosticFeedbackDraft()
  @State private var copied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      if let receipt = draft.receipt {
        Label(L("报告已发送", "Report Sent"), systemImage: "checkmark.circle.fill")
          .font(.headline).foregroundStyle(Color.ok)
        Text(L("联系开发者时，可以提供这个报告编号。", "You can share this report ID with the developers."))
        Text(verbatim: receipt.uuidString).font(.system(.body, design: .monospaced))
          .textSelection(.enabled)
      } else {
        Label(L("报告问题", "Report an Issue"), systemImage: "bubble.left.and.exclamationmark.bubble.right")
          .font(.headline)
        if let preview = draft.preview, let issue = draft.issue {
          Text("\(issue.label) · \(draft.frequency.label)").font(.rowTitle)
          ReportContents(json: preview.json).frame(height: 180)
        } else {
          Card {
            FieldRow(title: L("问题类型", "Issue"), controlWidth: 266) {
              Picker(L("问题类型", "Issue"), selection: $draft.issue) {
                Text(L("请选择…", "Choose an issue…")).tag(Feedback.Issue?.none)
                ForEach(Feedback.Issue.allCases, id: \.self) { item in
                  Text(item.label).tag(Optional(item))
                }
              }
              .labelsHidden()
              .frame(width: 266)
            }
            RowDivider()
            FieldRow(title: L("出现频率", "Frequency"), controlWidth: 266) {
              SegmentedControl(selection: $draft.frequency, items: Feedback.Frequency.allCases) { $0.label }
            }
          }
          .disabled(draft.work != nil)
        }
        Text(verbatim: request.feedbackMessage(sharing: diagnostics.enabled))
          .font(.rowDetail).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let errorMessage = draft.errorMessage { ResultLine(ok: false, text: errorMessage) }
      HStack {
        if let receipt = draft.receipt {
          Button(copied ? L("已复制", "Copied") : L("复制编号", "Copy ID")) {
            copied = DiagnosticExport.copy(Data(receipt.uuidString.utf8), to: .general)
            draft.errorMessage = copied ? nil : L("复制失败，请重试。", "Couldn’t copy the ID. Try again.")
          }
          Spacer()
          Button(L("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
        } else {
          if draft.preview != nil {
            Button(L("返回", "Back")) { draft.clearPreview() }
            if draft.errorMessage != nil {
              Button(draft.saved ? L("已保存", "Saved") : L("保存日志…", "Save Log…")) {
                draft.saveFailedReport(using: diagnostics, chooseFile: DiagnosticExport.chooseFile)
              }
              .disabled(draft.saved)
            }
          }
          Spacer()
          if draft.work != nil { ProgressView().controlSize(.small) }
          Button(L("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
          if draft.preview != nil && !draft.rejected {
            Button(draft.errorMessage == nil ? L("发送报告", "Send Report") : L("重试", "Retry")) {
              draft.submit(using: diagnostics)
            }
            .buttonStyle(.borderedProminent)
          } else if draft.preview == nil {
            Button(L("预览报告", "Preview Report")) { draft.prepare(using: diagnostics) }
              .buttonStyle(.borderedProminent).disabled(draft.issue == nil)
          }
        }
      }
      .disabled(draft.work != nil)
    }
    .padding(22)
    .frame(width: 510)
    .presentationSizing(.fitted)
    .interactiveDismissDisabled(draft.work != nil)
    .onDisappear { draft.clearPreview() }
    .onChange(of: diagnostics.enabled) { _, _ in
      if draft.receipt == nil { draft.clearPreview() }
    }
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

private struct ReportContents: View {
  let json: Data

  var body: some View {
    ScrollView {
      Text(verbatim: String(decoding: json, as: UTF8.self))
        .font(.system(size: 12, design: .monospaced))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }
    .background(Color.editorSurface, in: RoundedRectangle(cornerRadius: 10))
  }
}

private struct DiagnosticPreview: View {
  let snapshot: ReportPreview
  @Environment(\.dismiss) private var dismiss
  @State private var exportFailed = false
  @State private var copied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(L("诊断日志", "Diagnostic Log")).font(.headline)
      ReportContents(json: snapshot.json)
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
    guard let url = DiagnosticExport.chooseFile() else { return }
    do {
      try DiagnosticExport.save(snapshot.json, to: url)
      exportFailed = false
    } catch {
      exportFailed = true
    }
  }
}

enum DiagnosticExport {
  @MainActor static func chooseFile() -> URL? {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Momonga-Diagnostics.json"
    panel.title = L("导出日志", "Export Log")
    return panel.runModal() == .OK ? panel.url : nil
  }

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
