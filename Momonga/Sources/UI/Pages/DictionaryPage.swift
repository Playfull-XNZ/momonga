import SwiftUI

struct DictionaryPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var l10n = L10n.shared
  @State private var query = ""
  @State private var syncing = false
  @State private var confirmReset = false
  @State private var addingMany = false
  @State private var manyTerms = ""
  @State private var readingTerm: String?
  @State private var reading = ""
  @FocusState private var fieldFocused: Bool

  enum VocabularyUsage { case disabled, cloudControl, local, pinyinOnly }

  static func vocabularyUsage(_ settings: AppSettings) -> VocabularyUsage {
    guard settings.dictationEnabled else { return .disabled }
    if settings.hasCloudVocabularyConsumer || settings.allowCloudVocabulary { return .cloudControl }
    if settings.asrProvider.isLocal || (settings.polishMode != .raw && settings.isLocalPolish) { return .local }
    return .pinyinOnly
  }

  private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    let settings = coordinator.settings
    let terms = settings.dictationTerms()
    let search = trimmedQuery
    let filtered = search.isEmpty ? terms : terms.filter { $0.localizedCaseInsensitiveContains(search) }
    let exists = terms.contains { $0.caseInsensitiveCompare(search) == .orderedSame }
    let usage = Self.vocabularyUsage(settings)
    let pageSubtitle: String = {
      let scope = settings.dictationEnabled
        ? L("用于拼音候选与语音听写", "For Pinyin & dictation")
        : L("用于拼音候选", "For Pinyin candidates")
      if terms.isEmpty { return scope }
      return L("\(terms.count) 个词条 · \(scope)", "\(terms.count) \(terms.count == 1 ? "term" : "terms") · \(scope)")
    }()
    Page(
      title: L("个人词典", "Personal Dictionary"),
      subtitle: pageSubtitle
    ) {
      HStack(spacing: 8) {
        Button(L("批量添加…", "Add Several…")) {
          addingMany = true
        }
        Button(L("恢复默认…", "Reset…")) {
          confirmReset = true
        }
        .disabled(terms == AppSettings.defaultPersonalTerms)
      }
      .controlSize(.small)
    } content: {
      Card {
        HStack(spacing: 10) {
          Image(systemName: search.isEmpty || exists ? "magnifyingglass" : "plus")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 18)
          TextField("", text: $query, prompt: Text(L("搜索或添加词条，例如 Vision Pro", "Search or add a term (e.g., Vision Pro)")).foregroundStyle(.tertiary))
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .focused($fieldFocused)
            .onSubmit(add)
          if !query.isEmpty {
            Button { query = "" } label: {
              Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help(L("清除", "Clear"))
            .accessibilityLabel(L("清除搜索", "Clear search"))
          }
          if !search.isEmpty {
            if exists {
              Text(L("已存在", "Already added")).font(.rowDetail).foregroundStyle(.tertiary)
            } else {
              Button(action: add) {
                HStack(spacing: 4) {
                  Text(L("添加", "Add"))
                  Text("↩").foregroundStyle(.secondary)
                }
                .font(.system(size: 11.5, weight: .medium))
              }
              .controlSize(.small)
            }
          }
        }
        .padding(.horizontal, Metrics.rowInset)
        .frame(height: 44)

        RowDivider(leading: 0)

        Group {
          if filtered.isEmpty {
            Text(search.isEmpty
                 ? L("输入常用人名或专有名词，按回车键添加", "Enter a name or term above and press Return")
                 : L("无匹配词条，按回车键即可添加", "No matching terms — press Return to add"))
              .font(.system(size: 12.5))
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, minHeight: 96)
          } else {
            FlowLayout(spacing: 6, lineSpacing: 7) {
              ForEach(filtered, id: \.self) { term in
                TermChip(term: term, onEditReading: { editReading(term) }) { remove(term) }
              }
            }
            .padding(.horizontal, Metrics.rowInset)
            .padding(.vertical, 14)
          }
        }
        .animation(.snappy(duration: 0.2), value: filtered)

        RowDivider(leading: 0)

        HStack(spacing: 12) {
          if !search.isEmpty && !terms.isEmpty {
            Text(L(
              "显示 \(filtered.count) / \(terms.count) 个词条",
              "Showing \(filtered.count) of \(terms.count) \(terms.count == 1 ? "term" : "terms")"
            ))
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .monospacedDigit()
          } else if let syncResult = coordinator.termSync?.feedback {
            ResultLine(ok: syncResult.ok, text: syncResult.text)
          } else {
            Text(L("更改会自动同步到小飞鼠输入法词典", "Changes sync automatically to Momonga Input Method"))
              .font(.rowDetail)
              .foregroundStyle(.secondary)
          }
          Spacer(minLength: 12)
          if syncing {
            ProgressView().controlSize(.mini)
          } else {
            Button(L("立即同步", "Sync Now")) {
              sync()
            }
            .buttonStyle(.plain)
            .font(.rowDetail)
            .foregroundStyle(Color.accentColor)
            .fixedSize()
          }
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
      }

      if usage == .cloudControl {
        FormSection(L("云端听写", "Cloud Dictation")) {
          Card {
            ToggleRow(
              title: L("允许向云服务发送个人词典", "Share Personal Dictionary with Cloud Services"),
              detail: settings.vocabularyDestination,
              icon: "cloud",
              isOn: coordinator.binding(\.allowCloudVocabulary)
            )
          }
        }
      } else if usage != .disabled {
        Text(
          usage == .local
            ? L("本机语音识别与整理会自动使用以上词条，无需上传云端。", "On-device speech recognition and polish use these terms locally without uploading.")
            : L("当前云端语音识别引擎不支持自定义词表，以上词条仅用于拼音输入。", "The current cloud speech engine does not use custom vocabulary; these terms apply to Pinyin input only.")
        )
        .font(.rowDetail)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
      }
    }
    .alert(L("恢复默认词典？", "Reset Personal Dictionary?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        coordinator.updateSettings { $0.personalTerms = AppSettings.defaultPersonalTerms }
        query = ""
      }
    } message: {
      Text(L(
        "此操作将使用默认示例词条替换当前词典，您自行添加的词条将被移除。",
        "Replaces the current dictionary with the default terms and removes any terms you have added."
      ))
    }
    .alert(L("修改拼音", "Edit Pinyin"), isPresented: Binding(
      get: { readingTerm != nil },
      set: { if !$0 { readingTerm = nil } }
    ), presenting: readingTerm) { term in
      TextField(L("例如 yin hang", "e.g. yin hang"), text: $reading)
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("保存", "Save")) { coordinator.setTermReading(reading, for: term) }
    } message: { term in
      Text(L("“\(term)”的拼音，每个字的拼音用空格隔开。留空则自动生成。",
             "Pinyin for “\(term)”, one syllable per character, separated by spaces. Leave it empty to use the automatic one."))
    }
    .sheet(isPresented: $addingMany) {
      VStack(alignment: .leading, spacing: 12) {
        Text(L("批量添加", "Add Several Terms")).font(.headline)
        Text(L("每行一个词。已有的词会跳过。", "One term per line. Terms already in the list are skipped."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
        TextEditor(text: $manyTerms)
          .font(.system(size: 13))
          .frame(width: 360, height: 200)
          .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.cardBorder))
        HStack {
          Spacer()
          Button(L("取消", "Cancel"), role: .cancel) { addingMany = false }
            .keyboardShortcut(.cancelAction)
          Button(L("添加", "Add")) {
            withAnimation(.snappy) { _ = coordinator.addPersonalTerms(manyTerms) }
            manyTerms = ""
            addingMany = false
          }
          .keyboardShortcut(.defaultAction)
          .disabled(manyTerms.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .padding(20)
    }
  }

  private func editReading(_ term: String) {
    reading = coordinator.termReading(term)?.code ?? ""
    readingTerm = term
  }

  private func matches(_ saved: String, _ term: String) -> Bool {
    saved.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == term.lowercased()
  }

  private func add() {
    let added = withAnimation(.snappy) { coordinator.addPersonalTerm(trimmedQuery) }
    guard added else { return }
    query = ""
  }

  private func remove(_ term: String) {
    withAnimation(.snappy) {
      coordinator.updateSettings { $0.personalTerms.removeAll { matches($0, term) } }
    }
  }

  private func sync() {
    syncing = true
    Task {
      await coordinator.syncTermsNow()
      syncing = false
    }
  }

}

private struct TermChip: View {
  let term: String
  let onEditReading: () -> Void
  let onRemove: () -> Void
  @State private var hovering = false
  @State private var hoveringRemove = false
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let px = 1 / max(displayScale, 1)
    HStack(spacing: 4) {
      Text(term)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.primary.opacity(0.88))
        .lineLimit(1)

      Button(action: onRemove) {
        Image(systemName: "xmark")
          .font(.system(size: 8.5, weight: .bold))
          .foregroundStyle(
            hoveringRemove
              ? HierarchicalShapeStyle.primary
              : (hovering ? .secondary : .tertiary)
          )
          .frame(width: 20, height: 20)
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .onHover { hoveringRemove = $0 }
      .help(L("移除", "Remove"))
      .accessibilityLabel(L("移除 \(term)", "Remove \(term)"))
    }
    .padding(.leading, 10)
    .padding(.trailing, 4)
    .frame(height: 26)
    .background(Capsule(style: .circular).fill(Color.controlSurface))
    .overlay(
      Capsule(style: .circular).strokeBorder(
        hovering ? Color.controlBorderHover : Color.cardBorder,
        lineWidth: px
      )
    )
    .onHover { hovering = $0 }
    .animation(.easeOut(duration: 0.12), value: hovering)
    .animation(.easeOut(duration: 0.12), value: hoveringRemove)
    .contextMenu {
      Button(L("修改拼音…", "Edit Pinyin…"), action: onEditReading)
      Button(L("移除“\(term)”", "Remove “\(term)”"), role: .destructive, action: onRemove)
    }
  }
}
