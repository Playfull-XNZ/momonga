import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The developer edition's switches, what is kept and the export, for 通用 and the notice.
@MainActor
final class DeveloperModel: ObservableObject {
  static let shared = DeveloperModel()

  @Published private(set) var switches = DeveloperArchive.Switches()
  @Published private(set) var summary: DeveloperArchive.Summary?
  /// The last seven days of typing.
  @Published private(set) var typing: TypingStats?
  @Published private(set) var failure: String?
  @Published var showNotice = false
  @Published private(set) var exportProgress: Double?
  @Published var exportResult: String?
  private var export: DeveloperExport?

  var archive: DeveloperArchive { DeveloperArchive.shared }
  var isDeveloper: Bool { archive.edition == .developer }

  /// After launch: the switches as saved, and failures from the archive's queue.
  func observe() {
    switches = archive.switches
    failure = archive.failureMessage
    archive.onFailure = { [weak self] message in self?.failure = message }
  }

  /// Shown before anything else when the window opens, until it is answered.
  func noticeIfNeeded() {
    if archive.needsNotice { showNotice = true }
  }

  func answer(_ save: Bool) {
    set(.init(dictations: save, typing: save))
    showNotice = false
  }

  func set(_ next: DeveloperArchive.Switches) {
    archive.set(next)
    switches = archive.switches
    refresh()
  }

  func refresh() {
    let archive = archive
    archive.queue.async {
      let summary = archive.summary(), typing = TypingStats.load(from: archive.typing, days: 7)
      DispatchQueue.main.async {
        self.summary = summary
        self.typing = typing
      }
    }
  }

  func openFolder() {
    archive.queue.async { [archive] in
      archive.prepare()
      DispatchQueue.main.async { NSWorkspace.shared.open(archive.root) }
    }
  }

  func deleteAll() {
    archive.deleteAll { MainActor.assumeIsolated { DeveloperModel.shared.refresh() } }
  }

  func startExport(_ range: DeveloperExport.Range, to url: URL) {
    exportResult = nil
    exportProgress = 0
    let job = DeveloperExport(archive: archive, range: range, environment: DeveloperEnvironment.snapshot(settings: currentSettings))
    export = job
    job.run(to: url, progress: { [weak self] value in self?.exportProgress = value }) { [weak self] result in
      guard let self else { return }
      self.exportProgress = nil
      self.export = nil
      switch result {
      case .success: self.exportResult = L("已导出到“\(url.lastPathComponent)”", "Exported to “\(url.lastPathComponent)”")
      case .failure(let error as CocoaError) where error.code == .userCancelled: self.exportResult = nil
      case .failure(let error):
        self.exportResult = L("导出失败：\(error.localizedDescription)", "Export failed: \(error.localizedDescription)")
        devLog("failure", self.exportResult ?? "")
      }
    }
  }

  func cancelExport() { export?.cancel() }

  /// Set by the general page, so environment.json has the settings in use.
  var currentSettings = AppSettings()

  static func sizeText(_ summary: DeveloperArchive.Summary) -> String {
    let size = ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file)
    return L("\(summary.dictations) 次听写 · \(size)", "\(summary.dictations) dictations · \(size)")
  }

  /// How much was typed, how often the first candidate was right, and how often it was changed afterwards.
  static func typingText(_ stats: TypingStats) -> String {
    guard stats.picks > 0 else { return L("还没有记录", "Nothing yet") }
    func percent(_ part: Int, _ whole: Int) -> Int { Int((Double(part) / Double(whole) * 100).rounded()) }
    let first = percent(stats.first, stats.picks), edited = percent(stats.edited, stats.commits)
    let characters = stats.characters.formatted(.number.locale(Locale(identifier: "en_US")))
    return L("\(characters) 字 · 首选命中 \(first)% · 改动 \(edited)%", "\(characters) chars · \(first)% first pick · \(edited)% edited")
  }
}

// MARK: - The notice

/// Before anything is kept, the person reads what and agrees. Until then nothing is saved.
struct DeveloperNoticeView: View {
  let answer: (Bool) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 12) {
        MomongaMark()
          .frame(width: 34, height: 22)
          .frame(width: 44, height: 44)
          .background(Color.fillMedium, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
          .accessibilityHidden(true)
        Text(L("这是小飞鼠开发者版", "This Is Momonga Developer"))
          .font(.system(size: 17, weight: .semibold))
      }
      Text(L("为了找出问题、提高准确率，它会把这些原样保存在这台 Mac 上：",
             "To find problems and improve accuracy, it keeps these on this Mac, unchanged:"))
        .fixedSize(horizontal: false, vertical: true)
      VStack(alignment: .leading, spacing: 8) {
        item("waveform", L("听写：每次的录音、识别和整理结果", "Dictation: each recording, and its recognized and polished text"))
        item("keyboard", L("打字：拼音、候选词、你选了哪个词、改了什么", "Typing: pinyin, candidates, the word you chose and what you changed"))
        item("doc.text", L("运行日志", "Logs of what the app does"))
      }
      Text(L("保存的内容不会上传，密码框里不记。随时可以在“通用”里关闭、导出或删除。",
             "What is saved is never uploaded, and nothing is kept from password fields. Turn it off, export or delete it any time in General."))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(L("先不保存", "Not Now")) { answer(false) }
          .keyboardShortcut(.cancelAction)
        Button(L("好，开始保存", "OK, Start Saving")) { answer(true) }
          .keyboardShortcut(.defaultAction)
          .buttonStyle(.borderedProminent)
      }
      .controlSize(.large)
    }
    .font(.system(size: 13))
    .padding(24)
    .frame(width: 440)
    .interactiveDismissDisabled()
  }

  private func item(_ symbol: String, _ text: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
      Text(text).fixedSize(horizontal: false, vertical: true)
    }
  }
}

// MARK: - 通用 › 开发者版

struct DeveloperSection: View {
  @ObservedObject var model: DeveloperModel
  let settings: AppSettings
  @State private var confirmDelete = false
  @State private var exportRange = DeveloperExport.Range.week
  @State private var showExport = false

  var body: some View {
    FormSection(L("开发者版", "Developer"),
                footer: L("都只留在这台 Mac 上，保存的内容不会上传，密码框里不记。",
                          "It all stays on this Mac. What is saved is never uploaded, and nothing is kept from password fields.")) {
      Card {
        ToggleRow(title: L("保存听写", "Save Dictations"),
                  detail: L("每次听写的录音、识别和整理结果。", "Each dictation's recording, and its recognized and polished text."),
                  icon: "waveform",
                  isOn: Binding(get: { model.switches.dictations },
                                set: { model.set(.init(dictations: $0, typing: model.switches.typing)) }))
        RowDivider(leading: 54)
        ToggleRow(title: L("保存打字", "Save Typing"),
                  detail: L("打的拼音、候选词、选了哪个词、改了什么。", "Typed pinyin, candidates, the word you chose and what you changed."),
                  icon: "keyboard",
                  isOn: Binding(get: { model.switches.typing },
                                set: { model.set(.init(dictations: model.switches.dictations, typing: $0)) }))
        if let failure = model.failure {
          RowDivider(leading: 0)
          StatusLine(tone: .attention, text: failure)
            .padding(.horizontal, Metrics.rowInset)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        }
      }
      Card {
        if let typing = model.typing {
          SettingRow(title: L("近 7 天打字", "Typing, 7 Days"), icon: "chart.bar") {
            Text(DeveloperModel.typingText(typing))
              .font(.rowTitle)
              .foregroundStyle(.secondary)
              .monospacedDigit()
          }
          RowDivider(leading: 54)
        }
        LinkRow(title: L("打开文件夹", "Open Folder"), value: model.summary.map(DeveloperModel.sizeText), icon: "folder") {
          model.openFolder()
        }
        RowDivider(leading: 54)
        exportRow
        RowDivider(leading: 54)
        Button { confirmDelete = true } label: {
          HStack(spacing: 12) {
            RowIcon(symbol: "trash", tint: .danger)
            Text(L("删除全部", "Delete All")).font(.rowTitle).foregroundStyle(Color.danger)
            Spacer(minLength: 16)
          }
          .padding(.horizontal, Metrics.rowInset)
          .padding(.vertical, 10)
          .frame(minHeight: 48)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .onAppear { model.refresh() }
    .alert(L("删除开发者版保存的全部内容？", "Delete Everything the Developer Edition Kept?"), isPresented: $confirmDelete) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("删除", "Delete"), role: .destructive) { model.deleteAll() }
    } message: {
      Text(L("这台 Mac 上保存的听写录音、打字记录和日志都会删除，无法恢复。听写记录列表不变。",
             "The dictation recordings, typing records and logs kept on this Mac are deleted for good. Your dictation history list stays."))
    }
    .sheet(isPresented: $showExport) { exportSheet }
  }

  @ViewBuilder private var exportRow: some View {
    if let progress = model.exportProgress {
      SettingRow(title: L("正在导出…", "Exporting…"), icon: "square.and.arrow.up") {
        HStack(spacing: 10) {
          ProgressView(value: progress).progressViewStyle(.linear).frame(width: 120)
          Button(L("取消", "Cancel")) { model.cancelExport() }.controlSize(.small)
        }
      }
    } else {
      LinkRow(title: L("导出…", "Export…"), value: model.exportResult, icon: "square.and.arrow.up") { showExport = true }
    }
  }

  private var exportSheet: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(L("导出开发者版记录", "Export Developer Records")).font(.system(size: 15, weight: .semibold))
      Picker(L("听写和打字", "Dictations and typing"), selection: $exportRange) {
        ForEach(DeveloperExport.Range.allCases) { Text($0.title).tag($0) }
      }
      .pickerStyle(.radioGroup)
      Text(L("包含录音、听写的文字和打字的内容，以及日志、崩溃报告和这台 Mac 的信息，不含密钥。只交给你信任的人。",
             "Contains recordings, the text of dictations and what you typed, plus logs, crash reports and details of this Mac, but no keys. Only give it to people you trust."))
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(L("取消", "Cancel")) { showExport = false }.keyboardShortcut(.cancelAction)
        Button(L("导出…", "Export…")) {
          showExport = false
          chooseDestination()
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
      }
    }
    .font(.system(size: 13))
    .padding(22)
    .frame(width: 420)
  }

  private func chooseDestination() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.zip]
    panel.nameFieldStringValue = "Momonga-Developer-\(DeveloperArchive.day.string(from: Date())).zip"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    model.currentSettings = settings
    model.startExport(exportRange, to: url)
  }
}
