import AppKit
import SwiftUI

struct InputMethodPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @State private var feedback: (ok: Bool, text: String)?
  @State private var imePID: Int32?
  @State private var runningApps: [AsciiAppOption] = []
  @State private var confirmReset = false

  private var isDirty: Bool { coordinator.isRimeDraftDirty }
  private var existingAsciiSet: Set<String> { Set(coordinator.rimeDraft.asciiModeApps) }

  private var availableRunningApps: [AsciiAppOption] {
    let added = existingAsciiSet
    return runningApps.filter { !added.contains($0.bundleID) }
  }

  private var availablePresetApps: [AsciiAppOption] {
    let added = existingAsciiSet
    return Self.presetApps.filter { !added.contains($0.bundleID) }
  }

  var body: some View {
    Page(
      title: L("拼音与按键", "Pinyin & Keys"),
      subtitle: L("拼音方案、按键切换与应用规则", "Pinyin schemes, key switching, and app rules"),
      bottomPadding: isDirty ? 96 : Metrics.pageBottom
    ) {
      Button(L("恢复默认…", "Reset…")) {
        confirmReset = true
      }
      .controlSize(.small)
      .disabled(coordinator.isInputMethodAtDefault || !updater.controls.canEditConfiguration)
    } content: {
      statusCard

      FormSection(L("按键与切换", "Keys & Switching")) {
        Card {
          FieldRow(title: L("左 Shift", "Left Shift"), controlWidth: 240) {
            Picker("", selection: $coordinator.rimeDraft.shiftLAction) {
              ForEach(AsciiSwitchAction.allCases) { act in
                Text(act.displayName).tag(act)
              }
            }
            .labelsHidden()
          }
          RowDivider()
          FieldRow(title: L("右 Shift", "Right Shift"), controlWidth: 240) {
            Picker("", selection: $coordinator.rimeDraft.shiftRAction) {
              ForEach(AsciiSwitchAction.allCases) { act in
                Text(act.displayName).tag(act)
              }
            }
            .labelsHidden()
          }
          RowDivider()
          FieldRow(title: "Caps Lock", controlWidth: 240) {
            Picker("", selection: $coordinator.rimeDraft.capsLockAction) {
              ForEach(AsciiSwitchAction.allCases) { act in
                Text(act.displayName).tag(act)
              }
            }
            .labelsHidden()
          }
          if updater.activeScheme == .wanxiang || updater.activeScheme == .ice {
            RowDivider()
            FieldRow(
              title: L("翻页键", "Paging Keys"),
              detail: L("- 与 = 键始终可用于翻页，可额外选择一组翻页键", "- and = always page candidates; choose an additional key pair"),
              controlWidth: 240
            ) {
              Picker("", selection: $coordinator.rimeDraft.pagingKeyPreset) {
                ForEach(RimePagingKeyPreset.allCases) { preset in
                  Text(preset.displayName).tag(preset)
                }
              }
              .labelsHidden()
            }
          }
        }
      }

      if updater.activeScheme == .wanxiang {
        FormSection(L("万象拼音", "Wanxiang Pinyin")) {
          Card {
            ToggleRow(title: L("Emoji 候选", "Emoji Candidates"), isOn: $coordinator.rimeDraft.emojiEnabled)
            RowDivider()
            ToggleRow(
              title: L("按 ` 输入间隔号", "Backtick (`) Inserts Middle Dot"),
              detail: L("按下反引号键直接输出 ·", "Press ` to insert · directly"),
              isOn: $coordinator.rimeDraft.backtickMiddleDot
            )
            RowDivider()
            ToggleRow(
              title: L("联想建议", "Predictive Suggestions"),
              detail: L("根据上文预测后续候选词", "Predict next words based on context"),
              isOn: $coordinator.rimeDraft.contextualSuggestions
            )
            RowDivider()
            ToggleRow(
              title: L("自动纠错", "Auto-Correction"),
              detail: L("自动修正常见拼音输入错误", "Automatically correct common Pinyin typos"),
              isOn: $coordinator.rimeDraft.enableCorrection
            )
            RowDivider()
            ToggleRow(
              title: L("上下文调序", "Contextual Ranking"),
              detail: L("按语境调整候选顺序", "Reorder candidates based on surrounding context"),
              isOn: $coordinator.rimeDraft.contextReorderEnabled
            )
            if coordinator.rimeSupportsWordGuard {
              RowDivider()
              SettingRow(
                title: L("新词保护", "New Word Guard"),
                detail: L("同一词语输入达到指定次数后再记入用户词库；在候选栏按 ⌃⇧⌫ 可移除误记词条", "Saves new words after repeated use; press ⌃⇧⌫ on a candidate to remove it")
              ) {
                ValueStepper(value: $coordinator.rimeDraft.userDictGuardMinCommits, range: 1...10, unit: L("次", "×"))
              }
            }
          }
        }
      }

      if updater.activeScheme == .ice {
        FormSection(L("雾凇拼音", "Rime Ice")) {
          Card {
            ToggleRow(title: L("Emoji 候选", "Emoji Candidates"), isOn: $coordinator.rimeDraft.emojiEnabled)
          }
        }
      }

      FormSection(title: L("默认使用英文的应用", "Default to English in Apps")) {
        asciiAppAddMenu
      } content: {
        Card {
          if coordinator.rimeDraft.asciiModeApps.isEmpty {
            Text(L("尚未添加应用。切换至列表中的应用时，将自动使用英文输入。", "No apps added. Momonga automatically switches to English mode when these apps are active."))
              .font(.rowDetail)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
              .padding(.horizontal, Metrics.rowInset)
              .padding(.vertical, 16)
              .frame(maxWidth: .infinity, minHeight: 52)
          } else {
            ForEach(Array(coordinator.rimeDraft.asciiModeApps.enumerated()), id: \.element) { index, bundleID in
              if index > 0 {
                RowDivider(leading: 50)
              }
              AsciiAppRow(
                bundleID: bundleID,
                displayName: AppNameCache.displayName(for: bundleID, fallbackMap: Self.presetNameMap)
              ) {
                removeAsciiApp(bundleID)
              }
            }
          }
        }
      }
    }
    .overlay(alignment: .bottom) {
      if isDirty {
        DeployBar(
          revert: { withAnimation(.snappy(duration: 0.22)) { coordinator.revertRimeDraft() } },
          deploy: deploy
        )
        .disabled(!updater.controls.canEditConfiguration)
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.snappy(duration: 0.25), value: isDirty)
    .onAppear(perform: refresh)
    .onChange(of: updater.activeScheme) { _, _ in
      coordinator.refreshSystemStatus()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      runningApps = Self.loadRunningApps()
      imePID = RimeConfigManager.shared.inputMethodPID()
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in
      runningApps = Self.loadRunningApps()
      imePID = RimeConfigManager.shared.inputMethodPID()
    }
    .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in
      runningApps = Self.loadRunningApps()
      imePID = RimeConfigManager.shared.inputMethodPID()
    }
    .alert(L("恢复默认拼音与按键设置？", "Reset Pinyin & Keys to Defaults?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        guard updater.controls.canEditConfiguration else {
          flash(false, L("正在更新或检查更新，请稍后再试。", "An update or update check is in progress. Try again shortly."))
          return
        }
        Task {
          let ok = await coordinator.resetInputMethodToDefaults()
          flash(ok, ok ? L("已恢复默认设置并重新部署", "Defaults restored and deployed") : L("恢复或重新部署失败，请检查输入法状态及配置文件。", "Failed to reset or deploy. Check the input method status and configuration."))
        }
      }
    } message: {
      Text(
        updater.activeScheme == .ice
          ? L("此操作将把 Shift / Caps Lock、翻页键、Emoji 候选及应用英文规则还原为默认设置，不会影响词库与个人词典。", "Resets key switching, paging keys, Emoji candidates, and app rules to their defaults. Your dictionaries and personal vocabulary will not be affected.")
          : (updater.activeScheme == .wanxiang
             ? L("此操作将把 Shift / Caps Lock、翻页键、万象拼音选项及应用英文规则还原为默认设置，不会影响词库与个人词典。", "Resets key switching, paging keys, Wanxiang options, and app rules to their defaults. Your dictionaries and personal vocabulary will not be affected.")
             : L("此操作将把 Shift / Caps Lock 及应用英文规则还原为默认设置，不会影响词库与个人词典。", "Resets key switching and app rules to their defaults. Your dictionaries and personal vocabulary will not be affected."))
      )
    }
  }

  // MARK: Status

  private var statusCard: some View {
    Card {
      HStack(spacing: 12) {
        Image(nsImage: NSApp.applicationIconImage)
          .resizable()
          .interpolation(.high)
          .frame(width: 44, height: 44)

        VStack(alignment: .leading, spacing: 4) {
          Text(L("小飞鼠输入法", "Momonga Input Method"))
            .font(.system(size: 14, weight: .semibold))
          HStack(spacing: 10) {
            HStack(spacing: 6) {
              StatusDot(color: imePID != nil ? .ok : .warn, size: 6)
              Text(imePID != nil ? L("运行中", "Running") : L("未运行", "Not Running"))
            }
            if let active = updater.activeScheme {
              Text("·")
                .foregroundStyle(.tertiary)
              if active == .wanxiang && !updater.localSchemaVersion.isEmpty {
                Text("\(active.title) v\(WanxiangUpdateManager.normalizeVersion(updater.localSchemaVersion))")
              } else if active == .ice {
                Text("\(active.title) \(IcePinyin.version)")
              } else {
                Text(active.title)
              }
            }
          }
          .font(.rowDetail)
          .foregroundStyle(.secondary)
        }

        Spacer(minLength: 12)

        HStack(spacing: 8) {
          ToolbarIconButton(
            symbol: "folder",
            help: L("打开本地配置文件夹", "Open Local Configuration Folder"),
            size: .compact
          ) {
            RimeConfigManager.shared.openRimeDirectory()
          }

          if !isDirty {
            Button(L("重新部署", "Redeploy")) { deploy() }
              .controlSize(.small)
              .disabled(imePID == nil || !updater.controls.canEditConfiguration)
          }
        }
      }
      .padding(16)

      RowDivider(leading: 54)
      PinyinSchemeRow(canApply: imePID != nil && !isDirty && !coordinator.isRecording && !coordinator.isProcessing)

      if let feedback {
        RowDivider(leading: 0)
        ResultLine(ok: feedback.ok, text: feedback.text)
          .padding(.horizontal, Metrics.rowInset)
          .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
      }
    }
  }

  private var asciiAppAddMenu: some View {
    Menu {
      if !availableRunningApps.isEmpty {
        Section(L("正在运行", "Running")) {
          ForEach(availableRunningApps) { app in
            Button(app.name) {
              addAsciiApp(app.bundleID)
            }
          }
        }
      }
      if !availablePresetApps.isEmpty {
        Section(L("常用工具", "Popular Tools")) {
          ForEach(availablePresetApps) { app in
            Button(app.name) {
              addAsciiApp(app.bundleID)
            }
          }
        }
      }
      if availableRunningApps.isEmpty && availablePresetApps.isEmpty {
        Text(L("暂无可添加的应用", "No more apps to add"))
      }
    } label: {
      Label(L("添加", "Add"), systemImage: "plus")
        .font(.rowDetail)
        .foregroundStyle(Color.accentColor)
    }
    .menuStyle(.borderlessButton)
    .fixedSize()
  }

  private func addAsciiApp(_ bundleID: String) {
    guard !coordinator.rimeDraft.asciiModeApps.contains(bundleID) else { return }
    withAnimation(.snappy(duration: 0.2)) {
      coordinator.rimeDraft.asciiModeApps = (coordinator.rimeDraft.asciiModeApps + [bundleID]).sorted()
    }
  }

  private func removeAsciiApp(_ bundleID: String) {
    withAnimation(.snappy(duration: 0.2)) {
      coordinator.rimeDraft.asciiModeApps.removeAll { $0 == bundleID }
    }
  }

  private func refresh() {
    coordinator.refreshSystemStatus()
    imePID = RimeConfigManager.shared.inputMethodPID()
    updater.refreshLocalInfo()
    runningApps = Self.loadRunningApps()
  }

  private func deploy() {
    guard updater.controls.canEditConfiguration else { return }
    Task {
      let ok = await coordinator.deployRimeDraft()
      flash(ok, ok ? L("设置已保存并重新部署", "Settings saved and deployed") : L("保存或部署失败，请检查输入法状态及配置文件。", "Failed to save or deploy. Check the input method status and configuration."))
      imePID = RimeConfigManager.shared.inputMethodPID()
    }
  }

  private func flash(_ ok: Bool, _ text: String) {
    withAnimation(.snappy) { feedback = (ok, text) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
      if feedback?.text == text { withAnimation(.snappy) { feedback = nil } }
    }
  }

  private static var presetApps: [AsciiAppOption] {
    [
      AsciiAppOption(bundleID: "com.apple.Terminal", name: L("终端", "Terminal")),
      AsciiAppOption(bundleID: "com.googlecode.iterm2", name: "iTerm2"),
      AsciiAppOption(bundleID: "com.mitchellh.ghostty", name: "Ghostty"),
      AsciiAppOption(bundleID: "dev.warp.Warp-Stable", name: "Warp"),
      AsciiAppOption(bundleID: "com.microsoft.VSCode", name: "VS Code"),
      AsciiAppOption(bundleID: "com.todesktop.230313mzl4w4u92", name: "Cursor"),
      AsciiAppOption(bundleID: "com.apple.dt.Xcode", name: "Xcode"),
      AsciiAppOption(bundleID: "dev.zed.Zed", name: "Zed"),
      AsciiAppOption(bundleID: "com.raycast.macos", name: "Raycast"),
    ]
  }

  private static var presetNameMap: [String: String] {
    Dictionary(uniqueKeysWithValues: presetApps.map { ($0.bundleID, $0.name) })
  }

  @MainActor
  private static func loadRunningApps() -> [AsciiAppOption] {
    let ownBundleID = Bundle.main.bundleIdentifier
    var seen = Set<String>()
    var result: [AsciiAppOption] = []
    for app in NSWorkspace.shared.runningApplications {
      guard app.activationPolicy == .regular,
            let bid = app.bundleIdentifier,
            !bid.isEmpty,
            bid != ownBundleID,
            !seen.contains(bid) else {
        continue
      }
      seen.insert(bid)
      let name: String
      if let localized = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !localized.isEmpty {
        name = localized
      } else {
        name = AppNameCache.displayName(for: bid, fallbackMap: presetNameMap)
      }
      result.append(AsciiAppOption(bundleID: bid, name: name))
    }
    result.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    return result
  }
}

// MARK: - Default ASCII-mode app row & cache

private struct AsciiAppOption: Identifiable, Hashable {
  let bundleID: String
  let name: String
  var id: String { bundleID }
}

@MainActor
private enum AppNameCache {
  private static var cache: [String: String?] = [:]
  private static let maxEntries = 128

  static func displayName(for bundleID: String, fallbackMap: [String: String]) -> String {
    if let hit = cache[bundleID] {
      return hit ?? fallbackMap[bundleID] ?? bundleID
    }
    if cache.count >= maxEntries { cache.removeAll(keepingCapacity: true) }
    if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
       let localized = running.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
       !localized.isEmpty {
      cache[bundleID] = localized
      return localized
    }
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
      let raw = FileManager.default.displayName(atPath: url.path)
      let cleaned = raw.hasSuffix(".app") ? String(raw.dropLast(4)) : raw
      if !cleaned.isEmpty {
        cache[bundleID] = cleaned
        return cleaned
      }
    }
    cache[bundleID] = .some(nil)
    if let preset = fallbackMap[bundleID] {
      return preset
    }
    return bundleID
  }
}

private struct AsciiAppRow: View {
  let bundleID: String
  let displayName: String
  let onRemove: () -> Void
  @State private var hovering = false

  var body: some View {
    HStack(spacing: 12) {
      HStack(spacing: 12) {
        if let icon = AppIconCache.icon(for: bundleID) {
          Image(nsImage: icon)
            .resizable()
            .interpolation(.high)
            .frame(width: 22, height: 22)
        } else {
          Image(systemName: "app.dashed")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.tertiary)
            .frame(width: 22, height: 22)
            .background(
              RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.fillMedium)
            )
        }

        Text(displayName)
          .font(.rowTitle)
          .foregroundStyle(.primary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      .help(bundleID)

      Spacer(minLength: 8)

      IconButton(symbol: "xmark", help: L("移除", "Remove"), action: onRemove)
        .opacity(hovering ? 1 : 0.45)
    }
    .padding(.horizontal, Metrics.rowInset)
    .frame(height: 44)
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .animation(.easeOut(duration: 0.14), value: hovering)
  }
}

// MARK: - Shared Concentric Floating Deploy Bar

struct DeployBar: View {
  let revert: () -> Void
  let deploy: () -> Void
  @State private var hoverRevert = false
  @State private var hoverDeploy = false
  @Environment(\.colorScheme) private var scheme
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    let revertFeedback = ControlFeedback(enabled: isEnabled, hovering: hoverRevert)
    let deployFeedback = ControlFeedback(enabled: isEnabled, hovering: hoverDeploy)
    let labelColor = scheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.86)
    let revertFill = scheme == .dark
      ? Color.white.opacity(revertFeedback.highlighted ? 0.18 : 0.11)
      : Color.black.opacity(revertFeedback.highlighted ? 0.11 : 0.065)
    let revertStroke = scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)

    HStack(spacing: 0) {
      HStack(spacing: 8) {
        StatusDot(color: .warn, size: 6.5)
        Text(L("有未部署的更改", "Undeployed changes"))
          .font(.system(size: 12.5, weight: .medium))
          .foregroundStyle(labelColor)
          .lineLimit(1)
          .fixedSize()
      }
      .padding(.leading, 18)
      .padding(.trailing, 18)

      HStack(spacing: 6) {
        Button(action: revert) {
          Text(L("还原", "Revert"))
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(labelColor)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(Capsule(style: .circular).fill(revertFill))
            .overlay(Capsule(style: .circular).strokeBorder(revertStroke, lineWidth: 0.5))
            .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .onHover { hoverRevert = isEnabled && $0 }

        Button(action: deploy) {
          Text(L("重新部署", "Redeploy"))
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 16)
            .frame(height: 32)
            .background(
              Capsule(style: .circular).fill(Color.accentColor.opacity(deployFeedback.highlighted ? 0.88 : 1.0))
            )
            .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .onHover { hoverDeploy = isEnabled && $0 }
      }
      .padding(6)
    }
    .fixedSize()
    .frame(height: 44)
    .glassCapsule()
    .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.14), radius: 18, y: 8)
    .opacity(deployFeedback.opacity(disabled: 0.45))
    .padding(.bottom, 18)
    .onChange(of: isEnabled) { _, enabled in
      if !enabled {
        hoverRevert = false
        hoverDeploy = false
      }
    }
  }
}

private struct GlassCapsule: ViewModifier {
  @Environment(\.colorScheme) private var scheme

  func body(content: Content) -> some View {
    if #available(macOS 26.0, *) {
      content.glassEffect(.regular, in: Capsule(style: .circular))
    } else {
      content
        .background(.regularMaterial, in: Capsule(style: .circular))
        .overlay(
          Capsule(style: .circular).strokeBorder(
            scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
            lineWidth: 0.75
          )
        )
    }
  }
}

extension View {
  func glassCapsule() -> some View { modifier(GlassCapsule()) }
}
