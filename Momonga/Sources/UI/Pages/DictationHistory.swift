import AppKit
import SwiftUI

/// 听写记录, opened from the dictation page: search, pages of 20, click to copy, repolish,
/// add a word to the dictionary, try a kept recording again and delete. Nothing here leaves
/// this Mac except a recording tried again, to the engine chosen now.
struct DictationHistory: View {
  @ObservedObject var coordinator: DictationCoordinator
  let back: () -> Void
  @State private var query = ""
  @State private var index = HistoryIndex()
  @State private var page = 1
  @State private var scrollTrigger = 0
  @State private var confirmClear = false

  static let pageSize = 20

  var body: some View {
    let all = coordinator.history
    // Read every time, so the snapshot follows edits even while the empty state shows.
    let filtered = index.read(all, query: query)
    let pages = max(1, (filtered.count + Self.pageSize - 1) / Self.pageSize)
    let current = min(max(1, page), pages)
    DetailPage(title: L("听写记录", "Dictation History"), back: back, scrollToTopTrigger: scrollTrigger) {
      if !all.isEmpty {
        Button(L("全部清空…", "Clear All…")) { confirmClear = true }
          .controlSize(.small)
      }
    } content: {
      if coordinator.hasHistoryCopies {
        Card {
          StatusLine(tone: .attention, text: L("这台 Mac 上还有没删掉的记录文件", "Some history files are still on this Mac"),
                     actionTitle: L("清空…", "Clear…")) { confirmClear = true }
            .padding(.horizontal, Metrics.rowInset)
            .padding(.vertical, 10)
        }
      }
      if all.isEmpty {
        empty
      } else {
        SearchBox(text: $query, prompt: L("搜索文字或应用", "Search text or apps"), size: .regular)
        let groups = Self.groups(filtered, page: current)
        if groups.isEmpty {
          Card {
            Text(L("没有找到“\(query.trimmingCharacters(in: .whitespaces))”", "No Results for “\(query.trimmingCharacters(in: .whitespaces))”"))
              .font(.system(size: 13))
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity)
              .padding(.vertical, 32)
          }
        } else {
          ForEach(groups, id: \.title) { group in
            FormSection(title: group.title) {
              Text(L("\(group.records.count) 条", group.records.count == 1 ? "1 entry" : "\(group.records.count) entries"))
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
            } content: {
              Card {
                ForEach(Array(group.records.enumerated()), id: \.element.id) { offset, record in
                  if offset > 0 { RowDivider() }
                  row(record)
                }
              }
            }
          }
          if pages > 1 { pagination(page: current, pages: pages, count: filtered.count) }
        }
        Text(coordinator.settings.persistHistoryToDisk
             ? L("只保存在这台 Mac 上，最多 \(coordinator.settings.maxHistoryCount) 条", "Saved on this Mac only, up to \(coordinator.settings.maxHistoryCount) entries")
             : L("不保存，退出小飞鼠后清空", "Not saved. Clears when you quit Momonga."))
          .font(.rowDetail)
          .foregroundStyle(.tertiary)
          .frame(maxWidth: .infinity)
      }
    }
    .onChange(of: query) { _, _ in page = 1 }
    .onChange(of: pages) { _, last in
      if page > last { page = last }
    }
    .onDisappear { index = HistoryIndex() }
    .alert(L("清空全部听写记录？", "Clear All Dictation History?"), isPresented: $confirmClear) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("清空", "Clear"), role: .destructive) { coordinator.clearHistory() }
    } message: {
      Text(Self.clearMessage(correctedWords: !coordinator.correctedWords.words.isEmpty))
    }
  }

  /// Says what goes with the entries: the words corrected after dictations, if there are any,
  /// and what the developer edition kept.
  static func clearMessage(correctedWords: Bool) -> String {
    (correctedWords
      ? L("这台 Mac 上的记录和恢复副本都会删除，听写后改正过的词也会忘掉。用量统计不变。",
          "Entries and recovery copies on this Mac are deleted, and the words you corrected after dictations are forgotten. Usage totals stay.")
      : L("这台 Mac 上的记录和恢复副本都会删除，用量统计不变。", "Entries and recovery copies on this Mac are deleted. Usage totals stay."))
      + (DeveloperArchive.shared.edition == .developer
        ? L("开发者版保存的录音和识别结果也一并删除。", " The recordings and text kept by the Developer edition are deleted too.") : "")
  }

  private func row(_ record: DictationRecord) -> some View {
    RecordRow(
      record: record,
      repolishChoices: [PolishMode.light, .smart, .custom].map { PolishChoice(mode: $0, settings: coordinator.settings) },
      onCopy: coordinator.copyText,
      onDelete: { withAnimation(.snappy) { coordinator.deleteRecord(record) } },
      onRepolish: { choice in _ = await coordinator.repolishRecord(record.id, choice: choice) },
      onRestoreOriginal: { coordinator.restoreOriginalText(for: record.id) },
      onDismissPolishError: { coordinator.clearPolishError(for: record.id) },
      onAddTerm: { term in coordinator.addPersonalTerm(term) },
      recording: coordinator.keptIDs.contains(record.id) || record.failReason == DictationRecord.unrecognized
        ? RecordRow.Recording(kept: coordinator.keptIDs.contains(record.id), retrying: coordinator.retrying[record.id],
                              note: coordinator.retryNotes[record.id])
        : nil,
      onRetry: { coordinator.retryRecognition(record.id) }
    )
  }

  private var empty: some View {
    let key = coordinator.preferredHotKey.displayString
    return Card {
      VStack(spacing: 8) {
        Image(systemName: "text.bubble")
          .font(.system(size: 22, weight: .light))
          .foregroundStyle(.tertiary)
        Text(L("还没有听写记录", "No Dictation Yet"))
          .font(.system(size: 13, weight: .medium))
        Text(coordinator.settings.dictationEnabled
             ? L("按 \(key) 说话后，文字会留在这里", "After you dictate with \(key), the text stays here.")
             : L("打开听写后，说过的话会留在这里", "Turn on dictation, and what you say stays here."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 36)
      .padding(.horizontal, 16)
    }
  }

  private func go(to target: Int, pages: Int) {
    let clamped = min(max(1, target), pages)
    guard clamped != page else { return }
    page = clamped
    scrollTrigger &+= 1
  }

  private func pagination(page: Int, pages: Int, count: Int) -> some View {
    HStack(spacing: 12) {
      Button { go(to: page - 1, pages: pages) } label: {
        Label(L("上一页", "Previous"), systemImage: "chevron.left")
      }
      .disabled(page <= 1)
      Spacer(minLength: 8)
      Menu {
        ForEach(Self.menuPages(current: page, total: pages), id: \.self) { number in
          Button(L("第 \(number) 页", "Page \(number)")) { go(to: number, pages: pages) }
            .disabled(number == page)
        }
      } label: {
        Text(L("第 \(page) / \(pages) 页 · 共 \(count) 条", "Page \(page) of \(pages) · \(count) entries"))
          .monospacedDigit()
      }
      .menuStyle(.borderlessButton)
      .fixedSize()
      Spacer(minLength: 8)
      Button { go(to: page + 1, pages: pages) } label: {
        Label(L("下一页", "Next"), systemImage: "chevron.right")
          .labelStyle(TrailingIconLabel())
      }
      .disabled(page >= pages)
    }
    .font(.rowDetail)
    .controlSize(.small)
  }

  static func menuPages(current: Int, total: Int) -> [Int] {
    if total <= 25 { return Array(1...total) }
    var pages = Set<Int>([1, total])
    for p in max(1, current - 5)...min(total, current + 5) { pages.insert(p) }
    let step = max(10, total / 10)
    for p in stride(from: step, to: total, by: step) { pages.insert(p) }
    return pages.sorted()
  }

  struct DayGroup { let title: String; var records: [DictationRecord] }

  static func groups(_ filtered: [DictationRecord], page: Int) -> [DayGroup] {
    let start = (page - 1) * pageSize
    guard start < filtered.count else { return [] }
    var groups: [DayGroup] = []
    for record in filtered[start..<min(start + pageSize, filtered.count)] {
      let title = dayTitle(record.timestamp)
      if groups.last?.title == title {
        groups[groups.count - 1].records.append(record)
      } else {
        groups.append(DayGroup(title: title, records: [record]))
      }
    }
    return groups
  }

  private static func dayTitle(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return L("今天", "Today") }
    if calendar.isDateInYesterday(date) { return L("昨天", "Yesterday") }
    return date.formatted(.dateTime.month().day().weekday(.wide).locale(L10n.shared.locale))
  }
}

private struct TrailingIconLabel: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 4) {
      configuration.title
      configuration.icon
    }
  }
}

/// A page opened from another page: the same column as `Page`, with a back button before the title.
private struct DetailPage<Accessory: View, Content: View>: View {
  let title: String
  let back: () -> Void
  var scrollToTopTrigger = 0
  @ViewBuilder var accessory: () -> Accessory
  @ViewBuilder var content: () -> Content

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: Metrics.sectionGap) {
          HStack(spacing: 10) {
            ToolbarIconButton(symbol: "chevron.left", help: L("返回听写", "Back to Dictation"), action: back)
              .keyboardShortcut("[", modifiers: .command)
            PageHeader(title: title, subtitle: nil, accessory: accessory)
          }
          .id("__pageTop")
          content()
        }
        .frame(minWidth: 0, maxWidth: Metrics.column, alignment: .leading)
        .padding(.horizontal, Metrics.pageHorizontal)
        .padding(.top, Metrics.pageTop)
        .padding(.bottom, Metrics.pageBottom)
        .frame(minWidth: 0, maxWidth: .infinity)
      }
      .scrollIndicators(.automatic)
      .background(Color.canvas)
      .onChange(of: scrollToTopTrigger) { _, _ in
        withAnimation(.snappy(duration: 0.22)) { proxy.scrollTo("__pageTop", anchor: .top) }
      }
    }
  }
}

/// Search over the history, kept while the list is visible. Array equality short-circuits for
/// shared storage, so an unchanged history costs nothing.
final class HistoryIndex {
  private var records: [DictationRecord] = []
  private var matches: [DictationRecord] = []
  private var search: String?
  private var locale: Locale?

  func read(_ history: [DictationRecord], query: String) -> [DictationRecord] {
    let text = query.trimmingCharacters(in: .whitespaces)
    let changed = records != history
    if changed || text != search || locale != .current {
      records = history
      locale = .current
      search = text
      matches = text.isEmpty ? history : history.filter {
        $0.finalText.localizedCaseInsensitiveContains(text) || $0.rawText.localizedCaseInsensitiveContains(text) ||
          $0.appName.localizedCaseInsensitiveContains(text)
      }
    }
    return matches
  }
}

// MARK: - Record row

struct RecordRow: View {
  let record: DictationRecord
  let repolishChoices: [PolishChoice]
  let onCopy: (String) -> Bool
  let onDelete: () -> Void
  let onRepolish: (PolishChoice) async -> Void
  let onRestoreOriginal: () -> Void
  let onDismissPolishError: () -> Void
  let onAddTerm: (String) -> Bool
  /// The kept recording of a dictation that couldn't be recognized, or of a draft that stopped early.
  struct Recording: Equatable {
    var kept: Bool
    var retrying: DictationCoordinator.Retrying?
    var note: String?
  }
  var recording: Recording? = nil
  var onRetry: () -> Void = {}

  #if MOMONGA_TESTS
  /// Renders show a hovered row and the 已复制 confirmation.
  var testHovering = false
  var testCopied = false
  #endif

  @State private var hovering = false
  @State private var repolishHovering = false
  @State private var rawToggleHovering = false
  @State private var showRaw = false
  @State private var copyFeedback: CopyFeedback?
  @State private var repolishing = false
  @State private var showAddTermPopover = false
  @State private var newTerm = ""
  @Environment(\.displayScale) private var displayScale
  @Environment(\.locale) private var locale

  private var unrecognized: Bool { record.failReason == DictationRecord.unrecognized }

  private var hasRaw: Bool {
    record.rawText.trimmingCharacters(in: .whitespacesAndNewlines) != record.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var showActions: Bool {
    hovering || repolishing || showAddTermPopover
  }

  private var suggestedTerm: String {
    let trimmed = record.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 18, !trimmed.contains("\n") else { return "" }
    let sentencePunct = CharacterSet(charactersIn: "。！？，；：.!?,;:")
    guard trimmed.rangeOfCharacter(from: sentencePunct) == nil else { return "" }
    return trimmed
  }

  private var metadataText: String {
    var parts: [String] = []
    if !record.providerName.isEmpty {
      parts.append(record.providerName)
    }
    let ms = record.audioDurationMs ?? record.durationMs
    if ms > 0 {
      parts.append(Self.durationText(ms))
    }
    return parts.joined(separator: " · ")
  }

  private var metadataTooltip: String {
    let base = record.providerName.isEmpty ? L("听写记录", "Dictation") : record.providerName
    let ms = record.audioDurationMs ?? record.durationMs
    return ms > 0 ? "\(base) · \(Self.durationText(ms))" : base
  }

  /// "16:45" in Chinese and "4:45 PM" in English: the hour cycle of the language shown.
  static func timeText(_ date: Date, locale: Locale) -> String {
    date.formatted(.dateTime.hour().minute().locale(locale))
  }

  static func durationText(_ ms: Int) -> String {
    let sec = Double(max(0, ms)) / 1000.0
    if sec < 60 {
      return L(String(format: "%.1f 秒", sec), String(format: "%.1fs", sec))
    }
    return L("\(Int(sec) / 60) 分 \(Int(sec) % 60) 秒", "\(Int(sec) / 60)m \(Int(sec) % 60)s")
  }

  private struct CopyFeedback {
    let id = UUID()
    let success: Bool
    var title: String { success ? L("已复制", "Copied") : L("复制失败", "Copy failed") }
  }

  private func copy(_ text: String) {
    let feedback = CopyFeedback(success: onCopy(text))
    copyFeedback = feedback
    AccessibilityNotification.Announcement(feedback.title).post()
  }

  @ViewBuilder private var transcript: some View {
    if unrecognized {
      Text(L("没能识别这段录音", "This recording couldn't be recognized"))
        .font(.system(size: 13.5))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      copyableTranscript
    }
  }

  private var copyableTranscript: some View {
    // The text view owns the mouse: a drag selects part of the text, a click copies the entry.
    TranscriptText(text: record.finalText) { copy(record.finalText) }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityAddTraits(.isButton)
      .accessibilityHint(L("复制整条记录", "Copy entire entry"))
      .accessibilityAction { copy(record.finalText) }
      .opacity(copyFeedback == nil ? 1 : 0.23)
      .overlay {
        if let feedback = copyFeedback {
          Label(feedback.title, systemImage: feedback.success ? "checkmark" : "exclamationmark.circle")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.editorSurface, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.hairline, lineWidth: 1 / max(displayScale, 1)))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
            .task(id: feedback.id) {
              try? await Task.sleep(for: .milliseconds(1200))
              guard !Task.isCancelled, copyFeedback?.id == feedback.id else { return }
              copyFeedback = nil
            }
        }
      }
      .animation(.easeInOut(duration: 0.16), value: copyFeedback != nil)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      transcript

      // Metadata and hover actions
      HStack(spacing: 0) {
        HStack(spacing: 6) {
          Text(Self.timeText(record.timestamp, locale: locale))
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize()
            .help(metadataTooltip)

          Text("·")
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .opacity(0.6)
            .fixedSize()

          HStack(spacing: 4) {
            if let icon = AppIconCache.icon(for: record.appBundleID) {
              Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 13, height: 13)
            } else {
              Image(systemName: "app.dashed")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .frame(width: 13, height: 13)
            }
            Text(record.appName.isEmpty ? L("未知应用", "Unknown App") : record.appName)
              .font(.system(size: 11))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.tail)
              .layoutPriority(-1)
          }
          .layoutPriority(-1)

          if !record.delivered && !unrecognized {
            HStack(spacing: 6) {
              Text("·")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .opacity(0.6)
              Text(L("未填入", "Not inserted"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            }
            .fixedSize()
            .help(L("这段文字没有填入应用，点按即可复制", "This text wasn't inserted into the app. Click it to copy."))
          }

          if hasRaw {
            Button {
              withAnimation(.snappy(duration: 0.2)) { showRaw.toggle() }
            } label: {
              HStack(spacing: 3) {
                Image(systemName: "chevron.right")
                  .font(.system(size: 8, weight: .bold))
                  .rotationEffect(.degrees(showRaw ? 90 : 0))
                Text(L("原文", "Original"))
                  .font(.system(size: 11, weight: .medium))
              }
              .foregroundStyle(showRaw || rawToggleHovering ? Color.primary.opacity(0.85) : Color.secondary)
              .padding(.horizontal, 6.5)
              .frame(height: 18)
              .background(
                Capsule(style: .circular).fill(showRaw || rawToggleHovering ? Color.fillMedium : Color.fillSubtle)
              )
              .contentShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(showRaw ? L("收起原文", "Hide Original") : L("查看原文", "Show Original"))
            .onHover { rawToggleHovering = $0 }
          }
        }

        Spacer(minLength: 8)
          .frame(maxHeight: .infinity)
          .background(Color.clear)
          .contentShape(Rectangle())
          .layoutPriority(-2)
          .help(metadataTooltip)

        ZStack(alignment: .trailing) {
          if !metadataText.isEmpty {
            Text(metadataText)
              .font(.system(size: 11))
              .monospacedDigit()
              .foregroundStyle(.tertiary)
              .lineLimit(1)
              .truncationMode(.tail)
              .help(metadataTooltip)
              .opacity(showActions ? 0 : 1)
              .offset(x: showActions ? 4 : 0)
              .allowsHitTesting(!showActions)
          }

          HStack(spacing: 2) {
            if !unrecognized { textActions }

            RowActionButton(
              symbol: "trash",
              help: L("删除", "Delete"),
              tint: .secondary,
              hoverTint: .danger,
              hoverFill: Color.danger.opacity(0.12),
              action: onDelete
            )
          }
          .fixedSize()
          .opacity(showActions ? 1 : 0)
          .offset(x: showActions ? 0 : 4)
          .allowsHitTesting(showActions)
        }
        .frame(height: 22)
        .animation(.easeOut(duration: 0.14), value: showActions)
      }
      .frame(height: 22)

      if let recording { recordingLine(recording) }

      polishAndRaw
    }
    .padding(.horizontal, 16)
    .padding(.top, 10)
    .padding(.bottom, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(hovering || showAddTermPopover ? Color.fillSubtle : Color.clear)
    .contentShape(Rectangle())
    // The metadata line and the padding. The text view and the buttons take their own clicks.
    // An entry without text has nothing to copy.
    .onTapGesture { if !unrecognized { copy(record.finalText) } }
    .onHover { hovering = $0 }
    #if MOMONGA_TESTS
    .onAppear {
      if testHovering { hovering = true }
      if testCopied { copyFeedback = CopyFeedback(success: true) }
    }
    #endif
    .animation(.easeOut(duration: 0.14), value: hovering || showAddTermPopover)
    .contextMenu {
      if !unrecognized {
        Button(L("复制", "Copy")) { copy(record.finalText) }
        if hasRaw {
          Button(L("复制原文", "Copy Original")) { copy(record.rawText) }
        }
        Menu(L("重新整理", "Repolish")) {
          repolishMenu
        }
        Button(L("加入个人词典…", "Add to Dictionary…")) {
          openAddTermPopover()
        }
        Divider()
      }
      if recording?.kept == true, recording?.retrying == nil {
        Button(L("再试一次", "Try Again"), action: onRetry)
        Divider()
      }
      Button(L("删除", "Delete"), role: .destructive, action: onDelete)
    }
  }

  /// What became of the recording, and 「再试一次」 while it is kept.
  private func recordingLine(_ recording: Recording) -> some View {
    let text: String
    if let retrying = recording.retrying {
      text = retrying.progress.map { L("正在识别… \(Int($0 * 100))%", "Recognizing… \(Int($0 * 100))%") }
        ?? L("正在识别…", "Recognizing…")
    } else if let note = recording.note {
      text = L("没能识别：\(note)", "Couldn't recognize: \(note)")
    } else if unrecognized {
      text = recording.kept ? record.failDetail ?? "" : L("录音已不在这台 Mac 上", "The recording is no longer on this Mac")
    } else {
      text = L("识别中断，录音已保留", "Recognition stopped · Recording kept")
    }
    return HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: recording.retrying != nil || recording.kept ? "waveform" : "exclamationmark.triangle.fill")
        .font(.system(size: 10))
        .foregroundStyle(recording.note != nil || (unrecognized && recording.retrying == nil) ? Color.warn : Color.secondary)
      Text(text)
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(3)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      if recording.retrying != nil {
        ProgressView()
          .controlSize(.mini)
      } else if recording.kept {
        Button(L("再试一次", "Try Again"), action: onRetry)
          .controlSize(.small)
          .fixedSize()
      }
    }
    .padding(.top, 2)
  }

  @ViewBuilder private var textActions: some View {
    Menu {
      repolishMenu
    } label: {
      Group {
        if repolishing {
          ProgressView()
            .controlSize(.mini)
            .scaleEffect(0.75)
        } else {
          Image(systemName: "sparkles")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(repolishHovering ? Color.primary : Color.secondary)
        }
      }
      .frame(width: 22, height: 22)
      .background(
        Circle()
          .fill(repolishHovering ? Color.fillMedium : Color.clear)
      )
      .contentShape(Circle())
    }
    .menuStyle(.button)
    .buttonStyle(.plain)
    .menuIndicator(.hidden)
    .fixedSize()
    .disabled(repolishing)
    .onHover { repolishHovering = $0 }
    .help(L("重新整理", "Repolish"))

    RowActionButton(symbol: "character.book.closed", help: L("加入个人词典", "Add to Dictionary")) {
      openAddTermPopover()
    }
    .popover(isPresented: $showAddTermPopover, arrowEdge: .bottom) {
      AddTermPopoverContent(
        term: $newTerm,
        onSubmit: onAddTerm,
        onDismiss: { showAddTermPopover = false }
      )
    }
  }

  @ViewBuilder private var polishAndRaw: some View {
    let px = 1 / max(displayScale, 1)
    // Optional inline polish error notice
    if let err = record.polishError, !err.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      HStack(spacing: 5) {
        Image(systemName: "exclamationmark.triangle.fill")
          .font(.system(size: 10))
          .foregroundStyle(Color.warn)
        Text(L("整理未完成：\(err)", "Polish failed: \(err)"))
          .font(.system(size: 11))
          .foregroundStyle(.secondary)
          .lineLimit(2)
        Spacer(minLength: 4)
        Button(action: onDismissPolishError) {
          Image(systemName: "xmark")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 16, height: 16)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(L("关闭提示", "Dismiss"))
      }
      .padding(.top, 2)
    }

    // Optional expandable raw drawer
    if hasRaw && showRaw {
      Text(record.rawText)
        .font(.system(size: 12))
        .lineSpacing(2.5)
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.fillSubtle)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(Color.hairline, lineWidth: px)
        )
        .overlay(alignment: .leading) {
          Capsule(style: .circular)
            .fill(Color.secondary.opacity(0.35))
            .frame(width: 2)
            .padding(.leading, 4)
            .padding(.vertical, 7)
        }
        .padding(.top, 5)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
  }

  private func openAddTermPopover() {
    newTerm = suggestedTerm
    showAddTermPopover = true
  }

  @ViewBuilder private var repolishMenu: some View {
    ForEach(repolishChoices, id: \.mode) { choice in
      Button(choice.title) {
        guard !repolishing else { return }
        repolishing = true
        Task {
          await onRepolish(choice)
          repolishing = false
        }
      }
      .disabled(!choice.canRepolish || repolishing)
    }
    if hasRaw {
      Divider()
      Button(L("恢复原文", "Restore Original"), action: onRestoreOriginal)
        .disabled(repolishing)
    }
  }
}

private struct RowActionButton: View {
  let symbol: String
  var help: String = ""
  var tint: Color = .secondary
  var hoverTint: Color = .primary
  var hoverFill: Color = .fillMedium
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(hovering ? hoverTint : tint)
        .frame(width: 22, height: 22)
        .background(
          Circle()
            .fill(hovering ? hoverFill : Color.clear)
        )
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .help(help)
    .onHover { hovering = $0 }
    .animation(.easeOut(duration: 0.12), value: hovering)
  }
}

private struct AddTermPopoverContent: View {
  @Binding var term: String
  let onSubmit: (String) -> Bool
  let onDismiss: () -> Void
  @State private var feedback: (ok: Bool, text: String)?
  @FocusState private var focused: Bool

  private var trimmed: String { term.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L("加入个人词典", "Add to Personal Dictionary"))
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(.primary)

      HStack(spacing: 8) {
        TextField("", text: $term, prompt: Text(L("输入词条", "Enter a term")).foregroundStyle(.tertiary))
          .textFieldStyle(.plain)
          .font(.system(size: 12.5))
          .focused($focused)
          .onSubmit(submit)
          .padding(.horizontal, 11)
          .frame(height: 28)
          .fieldChrome(focused: focused)

        Button(L("添加", "Add"), action: submit)
          .controlSize(.small)
          .disabled(trimmed.isEmpty)
      }

      if let feedback {
        ResultLine(ok: feedback.ok, text: feedback.text)
      } else {
        Text(L("自动同步至小飞鼠词典", "Automatically syncs to Momonga"))
          .font(.system(size: 10.5))
          .foregroundStyle(.tertiary)
      }
    }
    .padding(12)
    .frame(width: 260)
    .onAppear {
      focused = true
    }
  }

  private func submit() {
    let clean = trimmed
    guard !clean.isEmpty else { return }
    if onSubmit(clean) {
      feedback = (true, L("已添加“\(clean)”", "Added “\(clean)”"))
      term = ""
      Task {
        try? await Task.sleep(for: .milliseconds(750))
        onDismiss()
      }
    } else {
      feedback = (false, L("“\(clean)”已在词典中", "“\(clean)” is already in the dictionary"))
    }
  }
}

/// A history entry's text. `.textSelection(.enabled)` makes SwiftUI host an NSTextView that, in a
/// window able to become key, tracks the mouse itself and swallows the mouse-up, so a tap gesture
/// on it never fires. Here the text view decides: after its own tracking, a single click that
/// left nothing selected copies the entry, and so do Space and Return.
private struct TranscriptText: NSViewRepresentable {
  let text: String
  let onClick: () -> Void

  final class View: NSTextView {
    var onClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
      super.mouseDown(with: event)
      guard event.clickCount == 1, selectedRange().length == 0 else { return }
      onClick?()
    }

    // Space or Return copies the entry, as a click does.
    override func keyDown(with event: NSEvent) {
      let plain = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]).isEmpty
      if plain, event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 { onClick?() } else { super.keyDown(with: event) }
    }
  }

  func makeNSView(context: Context) -> View {
    let view = View(usingTextLayoutManager: false)
    view.isEditable = false
    view.isSelectable = true
    view.drawsBackground = false
    view.isRichText = false
    view.textContainerInset = .zero
    view.textContainer?.lineFragmentPadding = 0
    view.textContainer?.widthTracksTextView = true
    view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return view
  }

  func updateNSView(_ view: View, context: Context) {
    view.onClick = onClick
    guard view.string != text else { return }
    let style = NSMutableParagraphStyle()
    style.lineSpacing = 2.5
    view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
      .font: NSFont.systemFont(ofSize: 13.5), .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
    ]))
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: View, context: Context) -> CGSize? {
    guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 10_000
    container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
    layout.ensureLayout(for: container)
    let used = layout.usedRect(for: container)
    return CGSize(width: width < 10_000 ? width : ceil(used.width), height: ceil(used.height))
  }
}
