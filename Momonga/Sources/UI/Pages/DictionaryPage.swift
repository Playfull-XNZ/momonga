import SwiftUI

/// 词典: the words 小飞鼠 should know, for typing and for dictation. Changes reach the input
/// method by themselves; the page only speaks up when that fails.
struct DictionaryPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var learned: LearnedTermsModel
  @ObservedObject private var corrected: CorrectedWords
  @State private var query: String
  @State private var confirmReset = false
  @State private var confirmForgetAll = false
  @State private var showAllLearned = false
  @State private var addingMany = false
  @State private var retrying = false
  @State private var feedback = RowFeedback()

  enum VocabularyUsage { case disabled, cloudControl, local, pinyinOnly }

  static func vocabularyUsage(_ settings: AppSettings) -> VocabularyUsage {
    guard settings.dictationEnabled else { return .disabled }
    if settings.hasCloudVocabularyConsumer || settings.allowCloudVocabulary { return .cloudControl }
    if settings.asrProvider.isLocal || (settings.polishMode != .raw && settings.isLocalPolish) { return .local }
    return .pinyinOnly
  }

  /// Learned words shown before 「显示全部」: hundreds of chips make the page slow to open and
  /// too long to scan. Search and 「全部删除…」 still cover every listed word: the input method
  /// lists the ~3,000 most used (`IMKReply.listing`), never more.
  static let learnedShownFirst = 100

  #if MOMONGA_TESTS
  /// Renders show the page with this in the search field.
  static var testQuery = ""
  #endif

  init(coordinator: DictationCoordinator) {
    self.coordinator = coordinator
    learned = coordinator.learnedTerms
    corrected = coordinator.correctedWords
    #if MOMONGA_TESTS
    _query = State(initialValue: Self.testQuery)
    #else
    _query = State(initialValue: "")
    #endif
  }

  private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    let settings = coordinator.settings
    let terms = settings.dictationTerms()
    let search = trimmedQuery
    let filtered = search.isEmpty ? terms : terms.filter { $0.localizedCaseInsensitiveContains(search) }
    let exists = terms.contains { $0.caseInsensitiveCompare(search) == .orderedSame }
    Page(title: L("词典", "Dictionary")) {
      FormSection(title: Self.count(shown: search.isEmpty ? nil : filtered.count, of: terms.count)) {
        Button(L("批量添加…", "Add Several…")) { addingMany = true }
          .buttonStyle(.link)
          .font(.rowDetail)
      } content: {
        Card {
          field(search: search, exists: exists)
          RowDivider(leading: 0)
          words(filtered, searching: !search.isEmpty)
          if let failure = Self.failure(coordinator.termSync) {
            RowDivider(leading: 0)
            StatusLine(tone: .attention, text: failure, actionTitle: L("重试", "Retry"), action: retry)
              .disabled(retrying)
              .padding(.horizontal, Metrics.rowInset)
              .padding(.vertical, 10)
          }
          feedback.row()
        }
      }
      let learnedAll = LearnedWord.merged(corrected: corrected.words, typed: learned.terms, handMade: settings.personalTerms)
      let learnedShown = search.isEmpty ? learnedAll : learnedAll.filter { $0.word.localizedCaseInsensitiveContains(search) }
      if !learnedShown.isEmpty {
        FormSection(title: L("学到的词", "Learned Words"), footer: Self.learnedFooter(settings)) {
          Button(search.isEmpty ? L("全部删除…", "Delete All…") : L("删除这些…", "Delete These…")) { confirmForgetAll = true }
            .buttonStyle(.link)
            .font(.rowDetail)
        } content: {
          Card {
            learnedWords(showAllLearned ? learnedShown : Array(learnedShown.prefix(Self.learnedShownFirst)))
            if !showAllLearned && learnedShown.count > Self.learnedShownFirst {
              Button(L("显示全部 \(learnedShown.count) 个", "Show All \(learnedShown.count)")) { showAllLearned = true }
                .buttonStyle(.link)
                .font(.rowDetail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Metrics.rowInset)
                .padding(.bottom, 14)
            }
          }
        }
        .alert(L("删除 \(learnedShown.count) 个学到的词？", learnedShown.count == 1 ? "Delete 1 Learned Word?" : "Delete \(learnedShown.count) Learned Words?"),
               isPresented: $confirmForgetAll) {
          Button(L("取消", "Cancel"), role: .cancel) {}
          Button(L("删除", "Delete"), role: .destructive) { forget(learnedShown) }
        } message: {
          Text(L("打字时它们不再排在前面，听写也不再参考，直到你再次选中或改正。",
                 "They no longer come first when you type, and dictation stops using them, until you pick or correct them again."))
        }
      }
      if Self.vocabularyUsage(settings) == .cloudControl {
        Card {
          ToggleRow(title: L("听写时发送给云端服务", "Share with Cloud Dictation"),
                    detail: settings.vocabularyDestination,
                    isOn: coordinator.binding(\.allowCloudVocabulary))
          if settings.allowCloudVocabulary {
            RowDivider()
            ToggleRow(title: L("也发送学到的词", "Include Learned Words"),
                      detail: L("来自你打过的字和改过的听写，默认不发送", "They come from what you typed and corrected. Off unless you turn it on."),
                      isOn: coordinator.binding(\.allowCloudLearnedWords))
          }
        }
      }
      AdvancedSection {
        Button(L("恢复默认…", "Restore Defaults…")) { confirmReset = true }
          .disabled(terms == AppSettings.defaultPersonalTerms)
      }
    }
    .alert(L("恢复默认词典？", "Restore the Default Dictionary?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Restore Defaults"), role: .destructive) {
        coordinator.updateSettings { $0.personalTerms = AppSettings.defaultPersonalTerms }
        query = ""
      }
    } message: {
      let kept = AppSettings.defaultPersonalTerms.map { "“\($0)”" }
      Text(L("你添加的词会被删除，只留下\(kept.joined(separator: "和"))。",
             "The words you added are removed, leaving only \(kept.joined(separator: " and "))."))
    }
    .task { await learned.refresh(handMade: coordinator.settings.personalTerms) }
    // A new search shows the first ones again, so typing stays quick after 「显示全部」.
    .onChange(of: trimmedQuery) { showAllLearned = false }
    .sheet(isPresented: $addingMany) {
      AddSeveralSheet { text in
        let added = withAnimation(.snappy) { coordinator.addPersonalTerms(text) }
        feedback.show(true, added == 0 ? L("这些词都已经在词典里", "All of these words are already in the dictionary")
                                       : L("已添加 \(added) 个词", added == 1 ? "Added 1 word" : "Added \(added) words"))
      }
    }
  }

  /// The section header: how many words there are, or how many of them match the search.
  static func count(shown: Int?, of total: Int) -> String {
    if let shown { return L("\(shown) / \(total) 个词", "\(shown) of \(total) \(total == 1 ? "word" : "words")") }
    return L("\(total) 个词", total == 1 ? "1 word" : "\(total) words")
  }

  /// Where the learned words come from, and what they do for dictation.
  static func learnedFooter(_ settings: AppSettings) -> String {
    let source = L("打字时常选的词，和听写后你改正过的词。", "Words you often pick when typing, and words you corrected after a dictation.")
    let use: String? = switch vocabularyUsage(settings) {
    case .local: L("听写也会参考它们。", "Dictation uses them too.")
    case .cloudControl where settings.allowCloudVocabulary && settings.allowCloudLearnedWords:
      L("听写也会参考它们。", "Dictation uses them too.")
    case .cloudControl: L("在下方开启发送后，听写也会参考它们。", "Dictation uses them too once you share them below.")
    case .disabled, .pinyinOnly: nil
    }
    return use.map { source + L("", " ") + $0 } ?? source
  }

  /// The only sync results worth a line: the words didn't reach the input method. A word saved
  /// for the next start, or skipped as a duplicate, still works and says nothing.
  static func failure(_ sync: RimeConfigManager.TermSync?) -> String? {
    switch sync {
    case .failure: L("词典没有更新到输入法", "The dictionary didn’t reach the input method")
    case .missingValidator: L("小飞鼠启用后才能用这些词打字", "These words work for typing once Momonga is enabled")
    case .saved, .deferred, .invalidReading, nil: nil
    }
  }

  private func field(search: String, exists: Bool) -> some View {
    HStack(spacing: 10) {
      Image(systemName: search.isEmpty || exists ? "magnifyingglass" : "plus")
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(.secondary)
        .frame(width: 18)
      TextField(L("搜索或添加", "Search or add a word"), text: $query,
                prompt: Text(L("搜索或添加", "Search or add a word")).foregroundStyle(.tertiary))
        .textFieldStyle(.plain)
        .font(.system(size: 13.5))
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
  }

  @ViewBuilder private func words(_ filtered: [String], searching: Bool) -> some View {
    Group {
      if filtered.isEmpty {
        Text(searching ? L("词典里没有这个词，按回车添加", "Not in the dictionary. Press Return to add it.")
                       : L("输入人名或专有名词，按回车添加", "Type a name or a term, then press Return"))
          .font(.system(size: 12.5))
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 96)
      } else {
        FlowLayout(spacing: 6, lineSpacing: 7) {
          ForEach(filtered, id: \.self) { term in
            TermChip(term: term,
                     reading: { coordinator.termReading(term) },
                     setReading: { coordinator.setTermReading($0, for: term) },
                     onRemove: { remove(term) })
          }
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 14)
      }
    }
    .animation(.snappy(duration: 0.2), value: filtered)
  }

  private func learnedWords(_ words: [LearnedWord]) -> some View {
    FlowLayout(spacing: 6, lineSpacing: 7) {
      ForEach(words) { word in
        LearnedChip(word: word.word, corrected: word.corrected, add: { adopt(word) }, delete: { forget([word]) })
      }
    }
    .padding(.horizontal, Metrics.rowInset)
    .padding(.vertical, 14)
    .animation(.snappy(duration: 0.2), value: words.map(\.word))
  }

  /// The word moves into the dictionary above.
  private func adopt(_ word: LearnedWord) {
    _ = withAnimation(.snappy) { coordinator.addPersonalTerm(word.word) }
  }

  /// Deletes what dictation corrected and what typing learned.
  private func forget(_ words: [LearnedWord]) {
    for word in words where word.corrected { corrected.forget(word.word) }
    let typed = words.compactMap(\.typed)
    guard !typed.isEmpty else { return }
    let handMade = coordinator.settings.personalTerms
    Task { await learned.forget(typed, handMade: handMade) }
  }

  private func add() {
    let added = withAnimation(.snappy) { coordinator.addPersonalTerm(trimmedQuery) }
    guard added else { return }
    query = ""
  }

  private func remove(_ term: String) {
    let word = term.lowercased()
    withAnimation(.snappy) {
      coordinator.updateSettings {
        $0.personalTerms.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == word }
      }
    }
  }

  private func retry() {
    retrying = true
    Task {
      await coordinator.syncTermsNow()
      retrying = false
    }
  }
}

// MARK: - Parts

/// A word. Clicking it shows its pinyin, which the user can correct for a word whose
/// characters read differently here, such as 银行 (yin hang).
private struct TermChip: View {
  let term: String
  let reading: () -> PersonalDictionary.Reading?
  let setReading: (String) -> Bool
  let onRemove: () -> Void
  @State private var editing = false
  @State private var hovering = false
  @State private var hoveringRemove = false
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    let px = 1 / max(displayScale, 1)
    HStack(spacing: 4) {
      Button { editing = true } label: {
        Text(term)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.primary.opacity(0.88))
          .lineLimit(1)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help(L("查看或修改拼音", "See or edit its Pinyin"))
      .popover(isPresented: $editing, arrowEdge: .bottom) {
        ReadingEditor(term: term, load: reading, save: setReading) { editing = false }
      }

      Button(action: onRemove) {
        Image(systemName: "xmark")
          .font(.system(size: 8.5, weight: .bold))
          .foregroundStyle(hoveringRemove ? HierarchicalShapeStyle.primary : (hovering ? .secondary : .tertiary))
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
      Capsule(style: .circular).strokeBorder(hovering || editing ? Color.controlBorderHover : Color.cardBorder, lineWidth: px)
    )
    .onHover { hovering = $0 }
    .animation(.easeOut(duration: 0.12), value: hovering)
    .animation(.easeOut(duration: 0.12), value: hoveringRemove)
    .contextMenu {
      Button(L("修改拼音…", "Edit Pinyin…")) { editing = true }
      Button(L("移除", "Remove"), role: .destructive, action: onRemove)
    }
  }
}

/// A learned word. Dashed and without a fill, so it doesn't read as one of the dictionary's
/// own words, with its two actions always in sight.
private struct LearnedChip: View {
  let word: String
  let corrected: Bool
  let add: () -> Void
  let delete: () -> Void
  @State private var hovering = false
  @State private var hoveringAction: Int?
  @Environment(\.displayScale) private var displayScale

  var body: some View {
    HStack(spacing: 0) {
      Text(word)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.primary.opacity(0.78))
        .lineLimit(1)
        .padding(.trailing, 3)
        .help(corrected ? L("听写后改正过", "Corrected after a dictation") : L("打字时常选", "Often picked when typing"))
      action("plus", tag: 0, help: L("加入词典", "Add to Dictionary"),
             label: L("把\(word)加入词典", "Add \(word) to the dictionary"), perform: add)
      action("xmark", tag: 1, help: L("删除", "Delete"), label: L("删除\(word)", "Delete \(word)"), perform: delete)
    }
    .padding(.leading, 10)
    .padding(.trailing, 3)
    .frame(height: 26)
    .overlay(
      Capsule(style: .circular)
        .strokeBorder(hovering ? Color.controlBorderHover : Color.controlBorder,
                      style: StrokeStyle(lineWidth: max(1 / max(displayScale, 1), 0.75), dash: [3, 2.5]))
    )
    .contentShape(Capsule(style: .circular))
    .onHover { hovering = $0 }
    .animation(.easeOut(duration: 0.12), value: hovering)
    .contextMenu {
      Button(L("加入词典", "Add to Dictionary"), action: add)
      Button(L("删除", "Delete"), role: .destructive, action: delete)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(word)
  }

  private func action(_ symbol: String, tag: Int, help: String, label: String, perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      Image(systemName: symbol)
        .font(.system(size: 8.5, weight: .bold))
        .foregroundStyle(hoveringAction == tag ? HierarchicalShapeStyle.primary : (hovering ? .secondary : .tertiary))
        .frame(width: 20, height: 20)
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .onHover { hoveringAction = $0 ? tag : (hoveringAction == tag ? nil : hoveringAction) }
    .help(help)
    .accessibilityLabel(label)
  }
}

/// The word's pinyin, one syllable per character. Empty returns it to the automatic one.
private struct ReadingEditor: View {
  let term: String
  let load: () -> PersonalDictionary.Reading?
  let save: (String) -> Bool
  let close: () -> Void
  @State private var text = ""
  @State private var loaded: PersonalDictionary.Reading?
  @State private var invalid = false
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(term)
        .font(.headline)
        .lineLimit(2)
      TextField(L("拼音", "Pinyin"), text: $text, prompt: Text(L("留空则自动", "Empty for automatic")))
        .textFieldStyle(.roundedBorder)
        .focused($focused)
        .onSubmit(commit)
        .onChange(of: text) { _, _ in invalid = false }
      if invalid {
        StatusLine(tone: .attention, text: L("每个字写一个拼音，用空格隔开", "Write one syllable per character, with spaces between"))
      }
      HStack {
        if loaded?.setByUser == true {
          Button(L("恢复自动", "Use Automatic")) {
            if save("") { close() }
          }
        }
        Spacer()
        Button(L("完成", "Done"), action: commit)
          .keyboardShortcut(.defaultAction)
      }
      .controlSize(.small)
    }
    .padding(14)
    .frame(width: 260)
    .onAppear {
      loaded = load()
      text = loaded?.code ?? ""
      focused = true
    }
  }

  private func commit() {
    let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard typed != (loaded?.code ?? "") else { return close() }
    if save(typed) { close() } else { invalid = true }
  }
}

private struct AddSeveralSheet: View {
  let add: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(L("批量添加", "Add Several Words")).font(.headline)
        Text(L("每行一个词，已有的词会跳过。", "One word per line. Words already added are skipped."))
          .font(.rowDetail)
          .foregroundStyle(.secondary)
      }
      TextEditor(text: $text)
        .font(.system(size: 13))
        .frame(width: 360, height: 200)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.cardBorder))
      HStack {
        Spacer()
        Button(L("取消", "Cancel"), role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button(L("添加", "Add")) {
          add(text)
          dismiss()
        }
        .keyboardShortcut(.defaultAction)
        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
    }
    .padding(20)
  }
}
