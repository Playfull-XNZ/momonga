import SwiftUI

struct DictionaryPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var l10n = L10n.shared
  @State private var query = ""
  @State private var syncing = false
  @State private var syncResult: (ok: Bool, text: String)?
  @State private var confirmReset = false
  @FocusState private var fieldFocused: Bool

  private var personalTerms: [String] { coordinator.settings.personalTerms }

  private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    let terms = coordinator.settings.dictationTerms()
    let search = trimmedQuery
    let filtered = search.isEmpty ? terms : terms.filter { $0.localizedCaseInsensitiveContains(search) }
    let exists = !search.isEmpty && terms.contains { $0.caseInsensitiveCompare(search) == .orderedSame }
    Page(
      title: L("个人词典", "Personal Dictionary"),
      subtitle: L(
        "\(terms.count) 个词条 · 用于语音听写与拼音候选",
        "\(terms.count) \(terms.count == 1 ? "term" : "terms") · Used for dictation and Pinyin"
      )
    ) {
      Button(L("恢复默认", "Reset")) {
        confirmReset = true
      }
      .controlSize(.small)
      .disabled(personalTerms == AppSettings.defaultPersonalTerms)
    } content: {
      Card {
        HStack(spacing: 10) {
          Image(systemName: search.isEmpty || exists ? "magnifyingglass" : "plus")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 18)
          TextField("", text: $query, prompt: Text(L("搜索或添加词条，例如 Vision Pro", "Search or add a term, e.g. Vision Pro")).foregroundStyle(.tertiary))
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
            Text(L("无匹配词条，按 ↩ 添加", "No matching terms — press ↩ to add"))
              .font(.system(size: 12.5))
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, minHeight: 96)
          } else {
            FlowLayout(spacing: 6, lineSpacing: 7) {
              ForEach(filtered, id: \.self) { term in
                termChip(term)
              }
            }
            .padding(.horizontal, Metrics.rowInset)
            .padding(.vertical, 14)
          }
        }
        .animation(.snappy(duration: 0.2), value: filtered)

        RowDivider(leading: 0)

        HStack(spacing: 12) {
          if !search.isEmpty {
            Text(L(
              "显示 \(filtered.count) / \(terms.count) 个词条",
              "Showing \(filtered.count) of \(terms.count) \(terms.count == 1 ? "term" : "terms")"
            ))
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .monospacedDigit()
          } else if let syncResult {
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
          }
        }
        .padding(.horizontal, Metrics.rowInset)
        .frame(height: 48)
      }
    }
    .alert(L("恢复默认词典？", "Reset Personal Dictionary?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        coordinator.updateSettings { $0.personalTerms = AppSettings.defaultPersonalTerms }
        syncResult = nil
      }
    } message: {
      Text(L(
        "自定义词条将被默认词条替换，内置词条会保留。",
        "Your custom terms will be replaced with the defaults. Built-in terms will stay."
      ))
    }
  }

  private func termChip(_ term: String) -> some View {
    let builtIn = AppSettings.builtInTerms.contains { $0.word == term }
    let removable = !builtIn || personalTerms.contains { matches($0, term) }
    return TermChip(term: term, builtIn: builtIn, onRemove: removable ? { remove(term) } : nil)
  }

  private func matches(_ saved: String, _ term: String) -> Bool {
    saved.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == term.lowercased()
  }

  private func add() {
    let added = withAnimation(.snappy) { coordinator.addPersonalTerm(trimmedQuery) }
    guard added else { return }
    query = ""
    syncResult = nil
  }

  private func remove(_ term: String) {
    withAnimation(.snappy) {
      coordinator.updateSettings { $0.personalTerms.removeAll { matches($0, term) } }
    }
    syncResult = nil
  }

  private func sync() {
    syncing = true
    Task {
      let count = await coordinator.syncTermsNow()
      syncing = false
      withAnimation(.snappy) {
        if count >= 0 {
          syncResult = (true, L("已同步到小飞鼠输入法", "Synced to Momonga Input Method"))
        } else {
          syncResult = (false, L("同步失败，请检查配置目录", "Sync failed"))
        }
      }
    }
  }

}

private struct TermChip: View {
  let term: String
  let builtIn: Bool
  let onRemove: (() -> Void)?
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

      if builtIn {
        Text(onRemove == nil ? L("内置", "Built-in") : L("内置 · 个人", "Built-in · Personal"))
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if let onRemove {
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
        .help(builtIn ? L("仅移除个人词条，保留内置词条", "Remove the personal copy and keep the built-in term") : L("移除", "Remove"))
        .accessibilityLabel(removeLabel)
      }
    }
    .padding(.leading, 10)
    .padding(.trailing, onRemove == nil ? 10 : 4)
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
      if let onRemove {
        Button(removeLabel, role: .destructive, action: onRemove)
      }
    }
  }

  private var removeLabel: String {
    builtIn ? L("移除「\(term)」的个人副本", "Remove personal copy of “\(term)”")
      : L("移除「\(term)」", "Remove “\(term)”")
  }
}
