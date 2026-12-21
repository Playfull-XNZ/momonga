import AppKit
import AVFoundation
import Carbon
import SwiftUI

// Keep one immutable snapshot while the feed is visible. Array equality short-circuits
// for shared storage, and full equality detects edits that keep the same record IDs.
final class HistoryIndex {
  private var records: [DictationRecord] = []
  private var matches: [DictationRecord] = []
  private var search: String?
  private var locale: Locale?
  private var calendar: Calendar?
  private var day: DateInterval?
  private var today = 0
  private var characters = 0

  typealias Result = (today: Int, characters: Int, filtered: [DictationRecord])

  func read(_ history: [DictationRecord], query: String, now: Date = Date(), calendar: Calendar = .current) -> Result {
    let changed = records != history
    if changed {
      records = history
      characters = history.reduce(0) { $0 + $1.finalText.count }
    }
    if changed || self.calendar != calendar || day.map({ now < $0.start || now >= $0.end }) != false {
      self.calendar = calendar
      day = calendar.dateInterval(of: .day, for: now)
      today = history.count { record in
        guard let day else { return calendar.isDate(record.timestamp, inSameDayAs: now) }
        return record.timestamp >= day.start && record.timestamp < day.end
      }
    }
    let text = query.trimmingCharacters(in: .whitespaces)
    if changed || text != search || locale != .current {
      locale = .current
      search = text
      matches = text.isEmpty ? history : history.filter {
        $0.finalText.localizedCaseInsensitiveContains(text) || $0.rawText.localizedCaseInsensitiveContains(text) ||
          $0.appName.localizedCaseInsensitiveContains(text)
      }
    }
    return (today, characters, matches)
  }
}

enum InputMethodStatus {
  case unknown, running, stopped

  #if MOMONGA_TESTS
  /// Offscreen renders show the input method running. Only this display reads it; code that
  /// signals the input method still finds no process.
  nonisolated(unsafe) static var testRunning = false
  #endif

  mutating func refresh(pid: pid_t?) {
    #if MOMONGA_TESTS
    if Self.testRunning { self = .running; return }
    #endif
    self = pid == nil ? .stopped : .running
  }
  var showsWarning: Bool { self == .stopped }
}

struct HomePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var usage = UsageStats.shared
  @State private var query = ""
  @State private var index = HistoryIndex()
  @State private var currentPage = 1
  @State private var scrollTrigger = 0
  @State private var confirmClearHistory = false
  @State private var confirmDeleteSaved = false
  @State private var inputMethodStatus = InputMethodStatus.unknown

  private let pageSize = 20

  var body: some View {
    // Invalidate the previous snapshot even when the empty state replaces the feed.
    let result = index.read(coordinator.history, query: query)
    Group {
      if coordinator.history.isEmpty {
        ReadyPage(coordinator: coordinator, nav: nav, usage: usage, inputMethodStatus: inputMethodStatus,
                  clearCopies: { confirmClearHistory = true })
      } else {
        feed(result)
      }
    }
    .onAppear(perform: refreshRuntimeStatus)
    .alert(L("清空全部听写记录？", "Clear All Dictation History?"), isPresented: $confirmClearHistory) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("清空记录", "Clear History"), role: .destructive) {
        coordinator.clearHistory()
      }
    } message: {
      Text(L("将永久删除本机记录和恢复副本，用量统计不受影响。", "All local entries and recovery copies will be deleted permanently. Usage totals are kept."))
    }
    .alert(L("也删除已保存的 \(coordinator.savedHistoryCount) 条记录？", "Also Delete \(coordinator.savedHistoryCount) Saved Entries?"),
           isPresented: $confirmDeleteSaved) {
      Button(L("保留", "Keep"), role: .cancel) {}
      Button(L("删除", "Delete"), role: .destructive) { coordinator.deleteSavedHistory() }
    } message: {
      Text(L("之后的新记录只存在内存里，退出后清空。", "New entries stay in memory and clear on quit."))
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      refreshRuntimeStatus()
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
      inputMethodStatus.refresh(pid: RimeConfigManager.shared.inputMethodPID())
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
      inputMethodStatus.refresh(pid: RimeConfigManager.shared.inputMethodPID())
    }
  }

  private func refreshRuntimeStatus() {
    coordinator.refreshSystemStatus()
    inputMethodStatus.refresh(pid: RimeConfigManager.shared.inputMethodPID())
  }

  // MARK: Feed

  private func feed(_ result: HistoryIndex.Result) -> some View {
    let filtered = result.filtered
    let choices = [PolishMode.light, .smart, .custom].map { PolishChoice(mode: $0, settings: coordinator.settings) }
    let totalPages = max(1, (filtered.count + pageSize - 1) / pageSize)
    let summary = summary(todayCount: result.today, chars: result.characters)
    return Page(
      title: L("听写记录", "Dictation History"),
      subtitle: coordinator.settings.dictationEnabled
        ? summary
        : L("听写已关闭 · \(summary)", "Dictation Off · \(summary)"),
      scrollToTopTrigger: scrollTrigger
    ) {
      UsageSummaryButton(usage: usage)
    } content: {
      VStack(alignment: .leading, spacing: Metrics.toolbarGap) {
        if let warning = feedWarning {
          Card {
            SettingRow(
              title: warning.title,
              detail: warning.detail,
              icon: warning.symbol,
              iconTint: warning.tint
            ) {
              Button(warning.actionTitle, action: warning.action)
                .controlSize(.small)
            }
          }
        }

        HStack(spacing: 8) {
          SearchBox(text: $query, prompt: L("搜索记录或应用", "Search history or apps"), size: .regular)

          Menu {
            Toggle(L("仅存内存", "Memory Only"), isOn: Binding(
              get: { !coordinator.settings.persistHistoryToDisk },
              set: { memoryOnly in
                coordinator.updateSettings { $0.persistHistoryToDisk = !memoryOnly }
                confirmDeleteSaved = memoryOnly && coordinator.savedHistoryCount > 0
              }
            ))
            Divider()
            Button(L("清空记录…", "Clear History…"), role: .destructive) {
              confirmClearHistory = true
            }
          } label: {
            ToolbarMenuIcon(symbol: "ellipsis", size: .regular)
          }
          .menuStyle(.button)
          .buttonStyle(.plain)
          .menuIndicator(.hidden)
          .fixedSize()
          .help(L("更多选项", "More Options"))
        }

        let safePage = min(max(1, currentPage), totalPages)
        let groups = groupedRecords(from: filtered, page: safePage)
        let trimmedQuery = query.trimmingCharacters(in: .whitespaces)
        if groups.isEmpty {
          Card {
            VStack(spacing: 10) {
              Image(systemName: "magnifyingglass")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.tertiary)
              Text(L("未找到“\(trimmedQuery)”", "No Results for “\(trimmedQuery)”"))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
            .padding(.horizontal, 16)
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
                VStack(spacing: 0) {
                  ForEach(Array(group.records.enumerated()), id: \.element.id) { idx, record in
                    if idx > 0 {
                      RowDivider(leading: 16)
                    }
                    RecordRow(
                      record: record,
                      repolishChoices: choices,
                      onCopy: coordinator.copyText,
                      onDelete: { withAnimation(.snappy) { coordinator.deleteRecord(record) } },
                      onRepolish: { choice in _ = await coordinator.repolishRecord(record.id, choice: choice) },
                      onRestoreOriginal: { coordinator.restoreOriginalText(for: record.id) },
                      onDismissPolishError: { coordinator.clearPolishError(for: record.id) },
                      onAddTerm: { term in coordinator.addPersonalTerm(term, syncToRime: true) }
                    )
                  }
                }
                .clipShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
              }
            }
          }

          if totalPages > 1 {
            paginationBar(page: safePage, totalPages: totalPages, totalCount: filtered.count)
          }

          if !coordinator.settings.persistHistoryToDisk {
            HStack(spacing: 6) {
              Image(systemName: "lock")
                .font(.system(size: 10.5, weight: .medium))
              Text(L("临时记录退出后清空，重新开启保存只影响新记录", "Temporary entries clear on quit. Turning saving back on applies to new entries only."))
                .font(.rowDetail)
            }
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity)
          }
        }
      }
    }
    .onChange(of: query) { _, _ in
      currentPage = 1
    }
    .onChange(of: totalPages) { _, pages in
      if currentPage > pages { currentPage = pages }
    }
    .onDisappear { index = HistoryIndex() }
  }

  private func goToPage(_ target: Int, totalPages: Int) {
    let clamped = min(max(1, target), totalPages)
    guard clamped != currentPage else { return }
    currentPage = clamped
    scrollTrigger &+= 1
  }

  private func paginationBar(page: Int, totalPages: Int, totalCount: Int) -> some View {
    HStack(spacing: 12) {
      Button {
        goToPage(page - 1, totalPages: totalPages)
      } label: {
        HStack(spacing: 4) {
          Image(systemName: "chevron.left")
            .font(.system(size: 10, weight: .semibold))
          Text(L("上一页", "Previous"))
        }
      }
      .controlSize(.small)
      .disabled(page <= 1)

      Spacer(minLength: 8)

      Menu {
        ForEach(Self.paginationMenuPages(current: page, total: totalPages), id: \.self) { p in
          Button {
            goToPage(p, totalPages: totalPages)
          } label: {
            if p == page {
              Label(L("第 \(p) 页", "Page \(p)"), systemImage: "checkmark")
            } else {
              Text(L("第 \(p) 页", "Page \(p)"))
            }
          }
        }
      } label: {
        HStack(spacing: 4) {
          Text(L("第 \(page) / \(totalPages) 页 · 共 \(totalCount) 条", "Page \(page) of \(totalPages) · \(totalCount) entries"))
            .font(.rowDetail)
            .monospacedDigit()
            .foregroundStyle(.secondary)
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Capsule(style: .circular).fill(Color.fillSubtle))
      }
      .menuStyle(.button)
      .buttonStyle(.plain)
      .menuIndicator(.hidden)
      .fixedSize()

      Spacer(minLength: 8)

      Button {
        goToPage(page + 1, totalPages: totalPages)
      } label: {
        HStack(spacing: 4) {
          Text(L("下一页", "Next"))
          Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
        }
      }
      .controlSize(.small)
      .disabled(page >= totalPages)
    }
    .padding(.top, 6)
  }

  private struct FeedWarning {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let actionTitle: String
    let action: () -> Void
  }

  private var feedWarning: FeedWarning? {
    guard coordinator.settings.dictationEnabled else { return nil }
    if coordinator.micAuthStatus == .denied || coordinator.micAuthStatus == .restricted {
      let restricted = coordinator.micAuthStatus == .restricted
      return FeedWarning(
        symbol: "mic.slash",
        tint: .danger,
        title: restricted ? L("麦克风访问受限", "Microphone Access Restricted") : L("麦克风未授权", "Microphone Access Denied"),
        detail: restricted
          ? L("系统策略限制了麦克风访问，请检查“屏幕使用时间”或设备管理设置", "Microphone access is restricted by system policy. Check Screen Time or device management.")
          : L("请在“系统设置”中允许小飞鼠访问麦克风", "Allow Momonga to access the microphone in System Settings"),
        actionTitle: L("打开系统设置", "Open System Settings"),
        action: { SystemLinks.openMicrophonePrivacy() }
      )
    }
    if let conflict = coordinator.settings.hotKeys.first(where: coordinator.hotKeyConflicts.contains) {
      return FeedWarning(
        symbol: "command",
        tint: .warn,
        title: L("快捷键 \(conflict.displayString) 冲突", "Shortcut \(conflict.displayString) in Use"),
        detail: coordinator.hotKeyConflicts.count < coordinator.settings.hotKeys.count
          ? L("仍可使用 \(coordinator.preferredHotKey.displayString) 开始听写", "Use \(coordinator.preferredHotKey.displayString) to dictate")
          : L("请更换其他快捷键", "Choose another shortcut"),
        actionTitle: L("更改", "Change"),
        action: { nav.selection = .voice }
      )
    }
    if inputMethodStatus.showsWarning {
      return FeedWarning(
        symbol: "keyboard",
        tint: .warn,
        title: L("小飞鼠输入法未运行", "Momonga Input Method Not Running"),
        detail: L("听写需通过小飞鼠输入法填入，请启用或重启", "Enable or restart Momonga Input Method to insert dictated text"),
        actionTitle: L("查看", "View"),
        action: { nav.selection = .inputMethod }
      )
    }
    return nil
  }

  private func summary(todayCount: Int, chars: Int) -> String {
    let todayEn = todayCount == 1 ? "1 entry today" : "\(todayCount) entries today"
    let charsEn = chars == 1 ? "1 character" : "\(chars.formatted()) characters"
    return L("今天 \(todayCount) 条 · 共 \(chars.formatted()) 字", "\(todayEn) · \(charsEn)")
  }

  private struct DayGroup { let title: String; var records: [DictationRecord] }

  private func groupedRecords(from filtered: [DictationRecord], page: Int) -> [DayGroup] {
    let start = (page - 1) * pageSize
    guard start < filtered.count else { return [] }
    let end = min(start + pageSize, filtered.count)
    var groups: [DayGroup] = []
    for r in filtered[start..<end] {
      let title = Self.dayTitle(r.timestamp)
      if groups.last?.title == title {
        groups[groups.count - 1].records.append(r)
      } else {
        groups.append(DayGroup(title: title, records: [r]))
      }
    }
    return groups
  }

  private static let dayFormatterZH: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "zh_CN")
    f.timeZone = .autoupdatingCurrent
    f.dateFormat = "M月d日 EEEE"
    return f
  }()

  private static let dayFormatterEN: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US")
    f.timeZone = .autoupdatingCurrent
    f.dateFormat = "EEE, MMM d"
    return f
  }()

  private static func paginationMenuPages(current: Int, total: Int) -> [Int] {
    if total <= 25 { return Array(1...total) }
    var pages = Set<Int>([1, total])
    for p in max(1, current - 5)...min(total, current + 5) { pages.insert(p) }
    let step = max(10, total / 10)
    var p = step
    while p < total {
      pages.insert(p)
      p += step
    }
    return pages.sorted()
  }

  private static func dayTitle(_ date: Date) -> String {
    let cal = Calendar.current
    if cal.isDateInToday(date) { return L("今天", "Today") }
    if cal.isDateInYesterday(date) { return L("昨天", "Yesterday") }
    return (L10n.shared.isEnglish ? dayFormatterEN : dayFormatterZH).string(from: date)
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

  @State private var hovering = false
  @State private var repolishHovering = false
  @State private var rawToggleHovering = false
  @State private var showRaw = false
  @State private var copyFeedback: CopyFeedback?
  @State private var repolishing = false
  @State private var showAddTermPopover = false
  @State private var newTerm = ""
  @Environment(\.displayScale) private var displayScale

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

  private var transcript: some View {
    Text(record.finalText)
      .font(.system(size: 13.5))
      .lineSpacing(2.5)
      .foregroundStyle(.primary)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      // Let the native text view handle drag selection alongside single clicks.
      .simultaneousGesture(TapGesture().onEnded { copy(record.finalText) })
      .focusable(interactions: .activate)
      .onKeyPress(keys: [.space, .return], phases: .down) { key in
        guard key.modifiers.isEmpty else { return .ignored }
        copy(record.finalText)
        return .handled
      }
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
    let px = 1 / max(displayScale, 1)
    VStack(alignment: .leading, spacing: 4) {
      transcript

      // Metadata and hover actions
      HStack(spacing: 0) {
        HStack(spacing: 6) {
          Text(record.timestamp, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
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
    .padding(.horizontal, 16)
    .padding(.top, 10)
    .padding(.bottom, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(hovering || showAddTermPopover ? Color.fillSubtle : Color.clear)
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .animation(.easeOut(duration: 0.14), value: hovering || showAddTermPopover)
    .contextMenu {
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
      Button(L("删除", "Delete"), role: .destructive, action: onDelete)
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

// MARK: - Ready (empty) state

private struct ReadyPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject var usage: UsageStats
  let inputMethodStatus: InputMethodStatus
  let clearCopies: () -> Void
  @ObservedObject private var qwenModels = QwenLocalModelManager.shared
  @ObservedObject private var appleSpeech = AppleSpeechModelManager.shared
  @State private var practice = ""
  @FocusState private var practiceFocused: Bool

  private var settings: AppSettings { coordinator.settings }

  private var recognitionStatusText: String {
    switch settings.asrProvider {
    case .doubao:
      return L("豆包语音", "Doubao Speech")
    case .dashscopeRealtime:
      return L("阿里云百炼", "Alibaba DashScope")
    case .openAICompatible:
      return settings.openAIASRPreset.shortName
    case .qwenMLX:
      switch qwenModels.state(of: settings.qwenModelID) {
      case .missing: return L("本地模型 · 未安装", "On-Device · Not Installed")
      case .incomplete: return L("本地模型 · 待修复", "On-Device · Needs Repair")
      case .downloaded: return L("本地模型 · 已下载", "On-Device · Downloaded")
      case .ready: break
      }
      if QwenModelOption.family(for: settings.qwenModelID) == .mlxWhisper {
        return L("本地 Whisper", "Local Whisper")
      }
      return L("本地 Qwen3-ASR", "Local Qwen3-ASR")
    case .appleSpeech:
      let locale = settings.appleSpeechLocale.isEmpty ? "zh_CN" : settings.appleSpeechLocale
      if !appleSpeech.isInstalled(locale) {
        return L("Apple 本地听写 · 未下载", "Apple Dictation · Not Downloaded")
      }
      return L("Apple 本地听写", "Apple Dictation")
    }
  }

  private var readySubtitle: String {
    if !settings.dictationEnabled { return L("听写已关闭", "Dictation Off") }
    if settings.asrProvider.isLocal, let reason = ASRProviderKind.onDeviceUnavailableReason { return reason }
    if coordinator.micAuthStatus != .authorized { return L("需要麦克风权限", "Microphone Access Required") }
    let readiness = coordinator.readiness
    if readiness != .ready { return readiness.message }
    if inputMethodStatus.showsWarning { return L("小飞鼠输入法未运行", "Momonga Input Method Not Running") }
    return L("准备就绪", "Ready")
  }

  var body: some View {
    Page(
      title: L("听写记录", "Dictation History"),
      subtitle: readySubtitle
    ) {
      UsageSummaryButton(usage: usage)
    } content: {
      VStack(alignment: .leading, spacing: 20) {
        if coordinator.hasHistoryCopies {
          Card {
            SettingRow(title: L("有未清除的记录文件", "History files remain on disk"),
                       detail: L("清空记录会同时删除恢复副本。", "Clearing history also removes recovery copies."),
                       icon: "doc.badge.ellipsis") {
              Button(L("清空记录…", "Clear History…"), role: .destructive, action: clearCopies)
            }
          }
        }
        if !settings.dictationEnabled {
          Card {
            SettingRow(
              title: L("听写已关闭", "Dictation is Off"),
              detail: L("启用语音听写后，识别记录与用量统计会显示在这里", "Enable voice dictation to see your transcripts and usage here"),
              icon: "mic.slash"
            ) {
              if coordinator.micAuthStatus == .authorized {
                Button(L("启用听写", "Enable Dictation")) {
                  coordinator.updateSettings { $0.dictationEnabled = true }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
              } else {
                Button(L("前往语音识别", "Open Speech Recognition")) {
                  nav.showDictationSettings()
                }
                .controlSize(.small)
              }
            }
          }
        } else {
          hero

          FormSection(title: L("最近记录", "Recent")) {
            Menu {
              Button {
                coordinator.updateSettings { $0.persistHistoryToDisk = true }
              } label: {
                if settings.persistHistoryToDisk {
                  Label(L("保存在本机", "Stored Locally"), systemImage: "checkmark")
                } else {
                  Text(L("保存在本机", "Stored Locally"))
                }
              }
              Button {
                coordinator.updateSettings { $0.persistHistoryToDisk = false }
              } label: {
                if !settings.persistHistoryToDisk {
                  Label(L("仅在内存保留", "Keep in Memory"), systemImage: "checkmark")
                } else {
                  Text(L("仅在内存保留", "Keep in Memory"))
                }
              }
            } label: {
              HStack(spacing: 4) {
                Text(settings.persistHistoryToDisk ? L("保存在本机", "Stored Locally") : L("退出后清空", "Cleared on Quit"))
                Image(systemName: "chevron.up.chevron.down")
                  .font(.system(size: 9, weight: .medium))
              }
              .font(.rowDetail)
              .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
          } content: {
            Card {
              VStack(spacing: 8) {
                Image(systemName: "waveform")
                  .font(.system(size: 18, weight: .light))
                  .foregroundStyle(.tertiary)
                Text(L("暂无听写记录", "No Dictation History"))
                  .font(.system(size: 13, weight: .medium))
                  .foregroundStyle(.secondary)
                Text(L("听写后的内容会显示在这里", "Your dictated text will appear here"))
                  .font(.rowDetail)
                  .foregroundStyle(.tertiary)
              }
              .frame(maxWidth: .infinity)
              .padding(.vertical, 20)
              .padding(.horizontal, 16)
            }
          }

          FormSection(L("状态", "Status")) {
            HStack(spacing: 12) {
              micTile
              let (imValue, imColor): (String, Color) = {
                switch inputMethodStatus {
                case .running: return (L("运行中", "Running"), .ok)
                case .stopped: return (L("未运行", "Not Running"), .warn)
                case .unknown: return ("—", .secondary)
                }
              }()
              StatusTile(
                symbol: "keyboard",
                title: L("小飞鼠输入法", "Momonga Input Method"),
                value: imValue,
                color: imColor
              ) { nav.selection = .inputMethod }
            }
          }
        }
      }
    }
  }

  private var micTile: some View {
    let status = coordinator.micAuthStatus
    let (value, color): (String, Color) = {
      switch status {
      case .authorized: return (L("已授权", "Allowed"), .ok)
      case .notDetermined: return (L("点按授权", "Click to Allow"), .warn)
      case .restricted: return (L("受限制", "Restricted"), .danger)
      default: return (L("未授权", "Denied"), .danger)
      }
    }()
    return StatusTile(symbol: "mic", title: L("麦克风", "Microphone"), value: value, color: color) {
      if status == .notDetermined {
        Task { await coordinator.requestMicrophonePermission() }
      } else if status != .authorized {
        SystemLinks.openMicrophonePrivacy()
      }
    }
  }

  private var hero: some View {
    Card {
      HStack(alignment: .center, spacing: 0) {
        VStack(spacing: 10) {
          ViewThatFits(in: .horizontal) {
            KeyCapsRow(parts: coordinator.preferredHotKey.keyParts, size: .large).fixedSize()
            KeyCapsRow(parts: coordinator.preferredHotKey.keyParts, size: .regular).fixedSize()
            KeyCapsRow(parts: coordinator.preferredHotKey.keyParts, size: .small)
          }
          .padding(.horizontal, 12)
          Text(settings.dictationEnabled ? settings.effectiveTrigger(for: coordinator.preferredHotKey).caption : L("听写已关闭", "Dictation Off"))
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
        }
        .opacity(settings.dictationEnabled ? 1 : 0.5)
        .frame(minWidth: 180, idealWidth: 224, maxWidth: 244, minHeight: 145, maxHeight: 145)
        .clipped()
        .background(
          RoundedRectangle(cornerRadius: Metrics.innerWellRadius, style: .continuous)
            .fill(Color.fillSubtle)
        )
        .padding(Metrics.innerWellInset)

        VStack(spacing: 0) {
          PipelineRow(step: L("识别", "Recognition"), symbol: "waveform.and.mic", value: recognitionStatusText) {
            nav.selection = .recognition
          }
          RowDivider(leading: 54)
          PipelineRow(
            step: L("整理", "Polish"),
            symbol: "sparkles",
            value: settings.polishMode == .light && settings.llmProvider == .asrBuiltIn
              ? L("轻度 · 豆包内置", "Light · Doubao Built-in")
              : settings.polishMode.shortTitle
          ) {
            nav.selection = .polish
          }
          RowDivider(leading: 54)
          PipelineRow(
            step: L("输入", "Input"),
            symbol: "text.cursor",
            value: (settings.inlineLivePreview && settings.asrProvider.isStreaming)
              ? L("光标处实时显示", "Live at Cursor")
              : (settings.switchTiming == .switchLate ? L("填入时切换输入法", "Switch on Insert") : L("按下时切换输入法", "Switch on Press"))
          ) {
            nav.selection = .voice
          }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity)
      }

      RowDivider(leading: 0)

      HStack(alignment: .center, spacing: 12) {
        Image(systemName: "character.cursor.ibeam")
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(.tertiary)
          .frame(width: 26)
        TextField("", text: $practice, prompt: Text(L("在此处试用听写", "Try dictating here")).foregroundStyle(.tertiary), axis: .vertical)
          .textFieldStyle(.plain)
          .font(.system(size: 13.5))
          .lineLimit(1...4)
          .focused($practiceFocused)
        if !practice.isEmpty {
          IconButton(symbol: "xmark.circle.fill", help: L("清空", "Clear"), tint: Color.secondary.opacity(0.6)) { practice = "" }
        }
        Button(L("测试输入", "Test Input")) {
          practiceFocused = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            coordinator.triggerQuickInsertTest()
          }
        }
        .controlSize(.small)
        .help(L("通过小飞鼠输入法向输入框填入测试文本", "Insert test text via Momonga Input Method"))
      }
      .padding(.horizontal, 16)
      .padding(.vertical, 10)
      .frame(minHeight: 46)
      .dictationSetting(settings.dictationEnabled)
    }
  }
}

struct PipelineRow: View {
  let step: String
  let symbol: String
  let value: String
  let action: () -> Void
  @State private var hovering = false

  private var heading: some View {
    Text(step).font(.rowTitle).foregroundStyle(.secondary).fixedSize()
  }

  private var detail: some View {
    Text(value).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        RowIcon(symbol: symbol)
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 0) {
            heading
            Spacer(minLength: 8)
            detail.fixedSize()
          }
          VStack(alignment: .leading, spacing: 2) {
            heading
            detail.fixedSize(horizontal: false, vertical: true)
          }
          .padding(.vertical, 5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.right")
          .font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 12)
      .frame(minHeight: 48)
      .background(
        RoundedRectangle(cornerRadius: 9, style: .continuous)
          .fill(hovering ? Color.fillSubtle : .clear)
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
  }
}

private struct StatusTile: View {
  let symbol: String
  let title: String
  let value: String
  let color: Color
  let action: (() -> Void)?
  @State private var hovering = false

  var body: some View {
    if let action {
      Button(action: action) {
        tileContent
      }
      .buttonStyle(.plain)
      .onHover { hovering = $0 }
    } else {
      tileContent
    }
  }

  private var tileContent: some View {
    VStack(alignment: .leading, spacing: 10) {
      RowIcon(symbol: symbol)
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.rowDetail)
          .foregroundStyle(.secondary)
        HStack(spacing: 6) {
          if color != .secondary { StatusDot(color: color, size: 6) }
          Text(value)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
        }
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .cardSurface(radius: Metrics.tileRadius)
    .overlay(
      RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
        .fill(hovering && action != nil ? Color.fillSubtle : .clear)
    )
    .contentShape(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
  }
}

// MARK: - Usage summary & popover

private struct UsageSummaryButton: View {
  @ObservedObject var usage: UsageStats
  @State private var showPopover = false
  @State private var hovering = false
  @State private var confirmResetUsage = false
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let px = 1 / max(displayScale, 1)
    let month = usage.month()
    Button {
      showPopover.toggle()
    } label: {
      HStack(spacing: 4) {
        Text(L("本月 \(UsageStats.minutesText(month.speechMs.values.reduce(0, +)))",
               "\(UsageStats.minutesText(month.speechMs.values.reduce(0, +))) this month"))
          .font(.system(size: 11.5, weight: .medium))
          .monospacedDigit()
          .foregroundStyle(hovering || showPopover ? .primary : .secondary)
        Image(systemName: "chevron.down")
          .font(.system(size: 8, weight: .semibold))
          .foregroundStyle(.tertiary)
          .rotationEffect(.degrees(showPopover ? 180 : 0))
      }
      .padding(.horizontal, 10)
      .frame(height: 28)
      .background(Capsule(style: .circular).fill(hovering || showPopover ? Color.fillMedium : Color.fillSubtle))
      .overlay(Capsule(style: .circular).strokeBorder(Color.hairline, lineWidth: px))
      .contentShape(Capsule(style: .circular))
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .animation(.easeOut(duration: 0.14), value: hovering)
    .animation(.snappy(duration: 0.2), value: showPopover)
    .help(L("查看本月用量", "View This Month's Usage"))
    .popover(isPresented: $showPopover, arrowEdge: .bottom) {
      popoverContent(month)
    }
  }

  private func popoverContent(_ month: UsageStats.Month) -> some View {
    let engines = month.speechMs.sorted { $0.value > $1.value }
    let polish = month.polishCalls.sorted { $0.value > $1.value }
    return VStack(alignment: .leading, spacing: 12) {
      Text(L("本月用量", "This Month"))
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.primary)

      HStack(spacing: 8) {
        metricWell(title: L("听写", "Dictation"), value: UsageStats.minutesText(month.speechMs.values.reduce(0, +)),
                   detail: L("AI 整理 \(month.polishCalls.values.reduce(0, +)) 次",
                             "\(month.polishCalls.values.reduce(0, +)) AI polish requests"))
        metricWell(title: L("估算费用", "Estimated Cost"), value: UsageStats.estimateText(UsageStats.estimate(month)),
                   detail: L("按标价估算", "At list prices"))
      }

      if !engines.isEmpty || !polish.isEmpty {
        VStack(spacing: 0) {
          ForEach(engines, id: \.key) { id, ms in
            serviceRow(ServiceChoice.engine(id), fallback: id, value: UsageStats.minutesText(ms))
          }
          ForEach(polish, id: \.key) { id, calls in
            serviceRow(ServiceChoice.polishService(id), fallback: id, value: L("整理 \(calls) 次", "\(calls) polish"))
          }
        }
      }

      RowDivider(leading: 0)

      HStack(alignment: .center, spacing: 8) {
        Text(L("实际费用以各服务账单为准。不保存听写内容。", "Your provider's bill is final. Transcripts are not stored here."))
          .font(.system(size: 10.5))
          .foregroundStyle(.tertiary)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 4)
        Button(L("重置", "Reset")) {
          confirmResetUsage = true
        }
        .controlSize(.small)
        .disabled(usage.months.isEmpty)
      }
    }
    .padding(14)
    .frame(width: 286)
    .alert(L("重置用量统计？", "Reset Usage Statistics?"), isPresented: $confirmResetUsage) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("重置", "Reset"), role: .destructive) {
        usage.reset()
      }
    } message: {
      Text(L("将清零已累计的听写时长和整理次数，不会删除听写记录。", "Clears the dictation minutes and polish counts. Your dictation history will not be deleted."))
    }
  }

  private func serviceRow(_ choice: ServiceChoice?, fallback: String, value: String) -> some View {
    HStack(spacing: 8) {
      Text(choice?.name ?? fallback)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .lineLimit(1)
      Spacer(minLength: 8)
      Text(value)
        .font(.system(size: 12, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(.primary)
        .lineLimit(1)
      if let url = choice?.billingURL {
        Link(L("账单", "Billing"), destination: url)
          .font(.system(size: 11))
      }
    }
    .padding(.vertical, 6)
  }

  private func metricWell(title: String, value: String, detail: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
      Text(value)
        .font(.system(size: 17, weight: .semibold))
        .monospacedDigit()
        .foregroundStyle(.primary)
        .lineLimit(1)
      Text(detail)
        .font(.system(size: 10.5))
        .monospacedDigit()
        .foregroundStyle(.tertiary)
    }
    .padding(.horizontal, 11)
    .padding(.vertical, 9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .fill(Color.fillSubtle)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 9, style: .continuous)
        .strokeBorder(Color.hairline, lineWidth: 0.5)
    )
  }
}

// MARK: - System Settings deep links

enum SystemLinks {
  static func openMicrophonePrivacy() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
      NSWorkspace.shared.open(url)
    }
  }

  @discardableResult static func openKeyboardSettings() -> Bool {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return false }
    return NSWorkspace.shared.open(url)
  }

  static func openAppleIntelligenceSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
      NSWorkspace.shared.open(url)
    }
  }
}
