import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 通用 › 问题报告: send one report the user wrote and reviewed, or save the log locally.
/// Nothing is ever sent on its own.
struct ProblemReportRows: View {
  @ObservedObject var diagnostics: ProductDiagnostics
  @State private var feedback: DiagnosticPermission?
  @State private var preview: ReportPreview?
  @State private var exporting = false
  @State private var exportFailed = false

  var body: some View {
    VStack(spacing: 0) {
      // A build without a report inbox can still save the log.
      if let endpoint = diagnostics.endpoint {
        LinkRow(title: L("报告问题", "Report an Issue"), icon: "exclamationmark.bubble") {
          feedback = DiagnosticPermission(endpoint: endpoint)
        }
        RowDivider(leading: 54)
      }
      LinkRow(title: L("导出诊断日志", "Export Diagnostic Log"), icon: "doc.text") { exporting = true }
        .disabled(exporting)
    }
    .task(id: exporting) {
      guard exporting else { return }
      defer { exporting = false }
      let report = await diagnostics.export()
      guard !Task.isCancelled else { return }
      if let report { preview = ReportPreview(json: report.json) } else { exportFailed = true }
    }
    .sheet(item: $feedback) { request in
      DiagnosticFeedbackSheet(diagnostics: diagnostics, request: request)
    }
    .sheet(item: $preview) { snapshot in
      DiagnosticPreview(snapshot: snapshot)
    }
    .alert(L("请在安全输入结束后再导出日志。", "Try exporting again after secure input ends."), isPresented: $exportFailed) {
      Button(L("好", "OK")) {}
    }
  }
}

struct DiagnosticPermission: Identifiable {
  let id = UUID()
  let endpoint: URL

  /// The one consent, shown next to 发送报告.
  var feedbackMessage: String {
    let host = endpoint.host ?? ""
    return L("报告包含你写的描述、系统与应用信息、最近两分钟的脱敏操作记录，以及语音时长和停顿统计，不含你在其他 App 中输入或听写的文字、录音和 App 标识。只在你点按「发送报告」时发送这一份，发送至 \(host)，最多保留 14 天。",
             "Includes your description, system and app details, two minutes of redacted activity, and speech duration and pause counts. No text you typed or dictated in other apps, no recordings and no app IDs. Only this report is sent, when you click Send Report. Sent to \(host) and kept for up to 14 days.")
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
  /// The user's own words, sent as the preview shows them.
  var details = ""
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
    let feedback = Feedback(issue: issue, frequency: frequency, details: details)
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

/// The preview in words: what the user chose and wrote, and what comes with it. The exact
/// bytes stay one click away.
struct ReadableReport: Equatable {
  var description: String?
  var app = ""
  var system = ""
  var events = 0
  var speechSeconds: Int?

  init?(json: Data) {
    guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
    let feedback = object["feedback"] as? [String: Any]
    description = feedback?["details"] as? String
    let context = object["context"] as? [String: Any]
    let version = object["version"] as? String ?? ""
    let build = context?["build"] as? String ?? ""
    app = build.isEmpty || build == "0" ? version : "\(version) (\(build))"
    system = ["macOS " + (object["macOS"] as? String ?? ""), object["arch"] as? String].compactMap { $0 }.joined(separator: " · ")
    events = (object["events"] as? [Any])?.count ?? 0
    if let audio = object["audio"] as? [String: Any], let ms = audio["durationMs"] as? Int, ms > 0 {
      speechSeconds = max(1, Int((Double(ms) / 1000).rounded()))
    }
  }

  /// 「小飞鼠 2.0.0 · macOS 26.2 · arm64 · 12 条操作记录 · 语音 6 秒」
  var attachments: String {
    var parts = [L("小飞鼠 ", "Momonga ") + app, system, L("\(events) 条操作记录", events == 1 ? "1 activity entry" : "\(events) activity entries")]
    if let speechSeconds { parts.append(L("语音 \(speechSeconds) 秒", "\(speechSeconds) s of speech")) }
    return parts.joined(separator: " · ")
  }

  /// The same data laid out for reading.
  static func pretty(_ json: Data) -> String {
    guard let object = try? JSONSerialization.jsonObject(with: json),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return String(decoding: json, as: UTF8.self) }
    return String(decoding: data, as: UTF8.self)
  }
}

struct DiagnosticFeedbackSheet: View {
  private typealias Feedback = DiagnosticReport.Feedback
  @ObservedObject var diagnostics: ProductDiagnostics
  let request: DiagnosticPermission
  @Environment(\.dismiss) private var dismiss
  @Environment(\.expandAllSections) private var expandAll
  @State private var draft: DiagnosticFeedbackDraft
  @State private var copied = false
  @State private var showRaw = false

  /// `draft` lets tests and screenshots open the sheet at a later step.
  @MainActor init(diagnostics: ProductDiagnostics, request: DiagnosticPermission, draft: DiagnosticFeedbackDraft? = nil) {
    _diagnostics = ObservedObject(wrappedValue: diagnostics)
    self.request = request
    _draft = State(initialValue: draft ?? DiagnosticFeedbackDraft())
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      if let receipt = draft.receipt {
        Label(L("报告已发送", "Report Sent"), systemImage: "checkmark.circle.fill")
          .font(.headline).foregroundStyle(Color.ok)
        Text(L("联系开发者时，可以提供这个报告编号。", "You can share this report ID with the developers."))
          .font(.rowTitle)
        Text(verbatim: receipt.uuidString).font(.system(.body, design: .monospaced))
          .textSelection(.enabled)
      } else {
        Text(L("报告问题", "Report an Issue")).font(.headline)
        if let preview = draft.preview, let issue = draft.issue {
          reviewing(preview, issue: issue)
        } else {
          composing
        }
      }
      if let errorMessage = draft.errorMessage { ResultLine(ok: false, text: errorMessage) }
      buttons
        .padding(.top, 2)
    }
    .padding(22)
    .frame(width: 510)
    .presentationSizing(.fitted)
    .interactiveDismissDisabled(draft.work != nil)
    .onDisappear { draft.clearPreview() }
  }

  private var composing: some View {
    VStack(alignment: .leading, spacing: 12) {
      Card {
        FieldRow(title: L("问题类型", "Issue"), controlWidth: 280) {
          Picker(L("问题类型", "Issue"), selection: $draft.issue) {
            Text(L("请选择…", "Choose…")).tag(Feedback.Issue?.none)
            ForEach(Feedback.Issue.allCases, id: \.self) { item in
              Text(item.label).tag(Optional(item))
            }
          }
          .labelsHidden()
          .fixedSize()
          .frame(width: 280, alignment: .trailing)
        }
        RowDivider()
        FieldRow(title: L("出现频率", "Frequency"), controlWidth: 280) {
          SegmentedControl(selection: $draft.frequency, items: Feedback.Frequency.allCases) { $0.label }
        }
      }
      VStack(alignment: .trailing, spacing: 4) {
        TextEditor(text: $draft.details)
          .font(.rowTitle)
          .scrollContentBackground(.hidden)
          .padding(.horizontal, 8)
          .padding(.vertical, 7)
          .frame(height: 86)
          .background(alignment: .topLeading) {
            if draft.details.isEmpty {
              Text(L("发生了什么？可以不填。", "What happened? Optional."))
                .font(.rowTitle)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .allowsHitTesting(false)
            }
          }
          .editorChrome(focused: false, cornerRadius: 10)
          .accessibilityLabel(L("描述", "Description"))
        let count = draft.details.unicodeScalars.count
        Text("\(count) / \(Feedback.detailsLimit)")
          .font(.rowDetail)
          .monospacedDigit()
          .foregroundStyle(count > Feedback.detailsLimit ? Color.warn : Color.secondary)
      }
    }
    .disabled(draft.work != nil)
  }

  private func reviewing(_ preview: ProductDiagnostics.FeedbackPreview, issue: Feedback.Issue) -> some View {
    let readable = ReadableReport(json: preview.json)
    return VStack(alignment: .leading, spacing: 10) {
      Card {
        line(L("问题", "Issue"), "\(issue.label) · \(draft.frequency.label)")
        RowDivider()
        line(L("描述", "Description"), readable?.description ?? L("未填写", "None"))
        RowDivider()
        line(L("附带信息", "Also Included"), readable?.attachments ?? "")
      }
      Button {
        showRaw.toggle()
      } label: {
        HStack(spacing: 4) {
          Text(L("完整内容", "Full Report"))
          Image(systemName: "chevron.right")
            .font(.system(size: 9, weight: .bold))
            .rotationEffect(.degrees(showRaw || expandAll ? 90 : 0))
        }
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if showRaw || expandAll {
        ReportContents(text: ReadableReport.pretty(preview.json)).frame(height: 150)
      }
      Text(verbatim: request.feedbackMessage)
        .font(.rowDetail).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private func line(_ title: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(title).font(.rowTitle).frame(width: L10n.shared.isEnglish ? 98 : 64, alignment: .leading)
      Text(value)
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 9)
  }

  private var buttons: some View {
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
}

struct ReportPreview: Identifiable {
  let id = UUID()
  let json: Data
}

private struct ReportContents: View {
  let text: String

  var body: some View {
    ScrollView {
      Text(verbatim: text)
        .font(.system(size: 11.5, design: .monospaced))
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }
    .background(Color.editorSurface, in: RoundedRectangle(cornerRadius: 10))
  }
}

/// The exported log, shown before it leaves the window: save it as a file or copy it.
struct DiagnosticPreview: View {
  let snapshot: ReportPreview
  @Environment(\.dismiss) private var dismiss
  @State private var exportFailed = false
  @State private var copied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(L("诊断日志", "Diagnostic Log")).font(.headline)
      ReportContents(text: String(decoding: snapshot.json, as: UTF8.self))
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
    panel.title = L("导出诊断日志", "Export Diagnostic Log")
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
