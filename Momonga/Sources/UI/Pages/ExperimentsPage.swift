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
