import AppKit
import Combine
import SwiftUI

struct InputMethodPage: View {
  @ObservedObject var coordinator: DictationCoordinator
  @ObservedObject var nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @ObservedObject private var updater = WanxiangUpdateManager.shared
  @State private var feedback = RowFeedback()
  @ObservedObject private var setup = InputMethodSetup.shared
  @State private var imkState: RimeConfigManager.IMKInstallState = .notInstalled
  @State private var imePID: Int32?
  @State private var translocated = false
  @State private var schemePlan = PinyinPlan()
  @State private var runningApps: [AsciiAppOption] = []
  @State private var confirmReset = false

  private var isDirty: Bool { coordinator.isRimeDraftDirty }
  private var existingAsciiSet: Set<String> { Set(coordinator.rimeDraft.asciiModeApps) }

  static func statusLabel(_ state: RimeConfigManager.IMKInstallState, pid: Int32?) -> String {
    switch state {
    case .notInstalled: L("未安装", "Not Installed")
    case .installedDisabled: L("未启用", "Not Enabled")
    case .ready: pid == nil ? L("已启用", "Enabled") : L("运行中", "Running")
    }
  }

  enum SchemeBlock {
    case needsActivation, edits, recording, processing, updating

    static func current(state: RimeConfigManager.IMKInstallState, dirty: Bool,
                        recording: Bool, processing: Bool, blocking: Bool) -> Self? {
      if blocking { return .updating }
      if recording { return .recording }
      if processing { return .processing }
      if state != .ready { return .needsActivation }
      return dirty ? .edits : nil
    }

    var reason: String {
      switch self {
      case .needsActivation: L("可先下载拼音方案，启用小飞鼠后再使用。", "You can download a scheme now and use it after enabling Momonga.")
      case .edits: L("请先应用或还原更改。", "Apply or revert your changes first.")
      case .recording: L("请在听写结束后切换拼音方案。", "Finish dictation before switching schemes.")
      case .processing: L("正在处理听写结果，请稍候。", "Wait for dictation to finish processing.")
      case .updating: L("更新完成后即可切换拼音方案。", "Wait for the update to finish before switching schemes.")
      }
    }
  }

  // LSUIElement processes do not post workspace launch/termination notifications.
  static func processChanges(_ apps: some Publisher<[NSRunningApplication], Never>, center: NotificationCenter = .default)
    -> some Publisher<Void, Never> {
    apps.map { _ in () }.merge(with: center.publisher(for: NSApplication.didBecomeActiveNotification).map { _ in () })
  }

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

      if coordinator.rimeDraft.supportsPinyinOptions {
        FormSection(L("拼音输入", "Pinyin Input")) {
          PinyinOptionsCard(settings: $coordinator.rimeDraft)
        }
      }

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
          RowDivider()
          SettingRow(
            title: L("每页候选", "Candidates per Page"),
            detail: L("候选栏较窄时，一行显示的词会少一些", "A narrow bar shows fewer words per row.")
          ) {
            ValueStepper(value: $coordinator.rimeDraft.pageSize, range: 3...10, unit: L("个", ""))
          }
          if updater.activeScheme == .wanxiang || updater.activeScheme == .ice {
            RowDivider()
            FieldRow(
              title: L("翻页键", "Paging Keys"),
              detail: L("除 - 和 = 外，还可以再选一组翻页键", "You can add a second pair of keys alongside - and =."),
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
              title: L("上下文调序", "Contextual Ranking"),
              detail: L("按语境调整候选顺序", "Reorder candidates based on surrounding context"),
              isOn: $coordinator.rimeDraft.contextReorderEnabled
            )
            if coordinator.rimeSupportsWordGuard {
              RowDivider()
              SettingRow(
                title: L("记住新词", "Remember New Words"),
                detail: L("输入次数达到设定值后记住新词。按 ⌃⇧⌫ 可移除选中的词", "Save a word after this many uses. Press ⌃⇧⌫ to remove the highlighted word.")
              ) {
                ValueStepper(value: $coordinator.rimeDraft.userDictGuardMinCommits, range: 1...10, unit: L("次", "×"))
              }
            }
          }
        }
      }

      FormSection(title: L("默认使用英文的应用", "Default to English in Apps")) {
        asciiAppAddMenu
      } content: {
        Card {
          if coordinator.rimeDraft.asciiModeApps.isEmpty {
            Text(L("切换应用时保持当前输入模式。可在这里添加默认使用英文的应用。", "Switching apps keeps your current input mode. Add an app to start in English."))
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
          deploy: deploy, canDeploy: updater.controls.canEditConfiguration
        )
        .transition(.move(edge: .bottom).combined(with: .opacity))
      }
    }
    .animation(.snappy(duration: 0.25), value: isDirty)
    .onAppear(perform: refresh)
    .onChange(of: setup.phase) { _, _ in refreshInputMethod() }
    .onChange(of: updater.activeScheme) { _, _ in
      coordinator.refreshSystemStatus()
    }
    .onChange(of: nav.showOnboarding) { _, shown in
      if !shown { refresh() }
    }
    .onReceive(Self.processChanges(NSWorkspace.shared.publisher(for: \.runningApplications, options: [.new]))
      .receive(on: DispatchQueue.main)) { _ in
      runningApps = Self.loadRunningApps()
      refreshInputMethod()
    }
    .alert(L("恢复默认拼音与按键设置？", "Reset Pinyin & Keys to Defaults?"), isPresented: $confirmReset) {
      Button(L("取消", "Cancel"), role: .cancel) {}
      Button(L("恢复默认", "Reset"), role: .destructive) {
        guard updater.controls.canEditConfiguration else {
          feedback.show(false, L("正在更新或检查更新，请稍后再试。", "An update or update check is in progress. Try again shortly."))
          return
        }
        Task {
          let ok = await coordinator.resetInputMethodToDefaults()
          feedback.show(ok, ok ? L("已恢复默认设置", "Defaults restored") : L("未能恢复默认设置。请确认小飞鼠已启用，再试一次。", "Couldn’t reset these settings. Make sure Momonga is enabled and try again."))
        }
      }
    } message: {
      Text(L("将重置按键、每页候选数、拼音选项和默认使用英文的应用列表。词库和个人词典会保留。",
             "Resets key actions, candidates per page, Pinyin options and the list of apps that start in English. Keeps your dictionaries."))
    }
  }

  // MARK: Status

  private var statusCard: some View {
    let block = SchemeBlock.current(state: imkState, dirty: isDirty, recording: coordinator.isRecording,
                                    processing: coordinator.isProcessing, blocking: updater.isBlockingBusy)
    return Card {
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
              StatusDot(color: imkState == .ready ? .ok : .warn, size: 6)
              Text(translocated ? L("运行中", "Running") : Self.statusLabel(imkState, pid: imePID))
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
            } else if coordinator.rimeSnapshot.target == .bundled {
              Text(L("· 内置简体拼音", "· Built-in Simplified Pinyin"))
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

          if imkState != .ready && (setup.phase == .idle || setup.phase == .ready) {
            Button(imkState == .notInstalled ? L("安装输入法", "Install Input Method") : L("启用输入法", "Enable Input Method")) {
              setup.start(retry: true)
            }
            .controlSize(.small)
            .disabled(updater.isCommitting)
          } else if imkState == .ready && !isDirty && imePID != nil {
            Button(L("重新载入", "Reload")) { deploy() }
              .controlSize(.small)
              .disabled(!updater.controls.canEditConfiguration)
          }
        }
      }
      .padding(16)

      if imkState != .ready && setup.phase != .idle && setup.phase != .ready {
        InputMethodNotice(setup: setup, canRetry: !updater.isCommitting)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, Metrics.rowInset).padding(.bottom, 12)
      }
      RowDivider(leading: 54)
      PinyinSchemeRow(canApply: block == nil, plan: $schemePlan)

      if feedback.result != nil {
        feedback.row(minHeight: 40)
      } else if let block, block != .updating || updater.activeUpdateKind == .momongaApp {
        Text(block.reason)
          .font(.rowDetail)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.horizontal, Metrics.rowInset)
          .padding(.bottom, 12)
          .frame(maxWidth: .infinity, alignment: .leading)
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

  private func refreshInputMethod() {
    imkState = RimeConfigManager.shared.imkInstallState()
    imePID = RimeConfigManager.shared.inputMethodPID()
    translocated = imkState == .ready && imePID == nil
      && InputIconInstaller.hasTranslocatedIME(at: RimeConfigManager.shared.imeAppURL)
  }

  private func refresh() {
    coordinator.refreshSystemStatus()
    refreshInputMethod()
    updater.refreshLocalInfo()
    runningApps = Self.loadRunningApps()
  }

  private func deploy() {
    guard updater.controls.canEditConfiguration else { return }
    Task {
      let ok = await coordinator.deployRimeDraft()
      feedback.show(ok, ok ? L("设置已生效", "Settings applied") : L("更改未生效。请确认小飞鼠已启用，再试一次。", "Couldn’t apply changes. Make sure Momonga is enabled and try again."))
      refreshInputMethod()
    }
  }

  private static var presetApps: [AsciiAppOption] {
    [
      AsciiAppOption(bundleID: "com.apple.Spotlight", name: L("聚焦", "Spotlight")),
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

// MARK: - Pending input settings

struct DeployBar: View {
  let revert: () -> Void
  let deploy: () -> Void
  let canDeploy: Bool
  @State private var hoverRevert = false
  @State private var hoverDeploy = false
  @Environment(\.colorScheme) private var scheme
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    let revertFeedback = ControlFeedback(enabled: isEnabled, hovering: hoverRevert)
    let deployFeedback = ControlFeedback(enabled: isEnabled && canDeploy, hovering: hoverDeploy)
    let labelColor = scheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.86)
    let revertFill = scheme == .dark
      ? Color.white.opacity(revertFeedback.highlighted ? 0.18 : 0.11)
      : Color.black.opacity(revertFeedback.highlighted ? 0.11 : 0.065)
    let revertStroke = scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)

    HStack(spacing: 0) {
      HStack(spacing: 8) {
        StatusDot(color: .warn, size: 6.5)
        Text(L("更改尚未生效", "Pending changes"))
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
          Text(L("应用更改", "Apply"))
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
        .disabled(!canDeploy)
        .opacity(deployFeedback.opacity(disabled: 0.45))
        .onHover { hoverDeploy = isEnabled && canDeploy && $0 }
      }
      .padding(6)
    }
    .fixedSize()
    .frame(height: 44)
    .glassCapsule()
    .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.14), radius: 18, y: 8)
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

struct PinyinOptionsCard: View {
  @Binding var settings: RimeSettingsSnapshot

  var body: some View {
    Card {
      if settings.canEditFuzzyPinyin {
        FuzzyPinyinRow(pairs: $settings.fuzzyPinyin)
          .id(settings.target)
        RowDivider()
      }
      ToggleRow(title: L("英文标点", "English Punctuation"),
                detail: L("输入中文时使用英文逗号、句号等标点", "Use English punctuation when typing Chinese"),
                isOn: $settings.asciiPunctuation)
      if settings.target == .scheme(.wanxiang) {
        RowDivider()
        ToggleRow(title: L("自动纠错", "Auto-Correction"),
                  detail: L("自动修正常见拼音输入错误", "Correct common Pinyin typos"),
                  isOn: $settings.enableCorrection)
      }
      if settings.target != .bundled {
        RowDivider()
        ToggleRow(title: L("Emoji 候选", "Emoji Candidates"), isOn: $settings.emojiEnabled)
      }
    }
  }
}

struct FuzzyPinyinRow: View {
  @Binding var pairs: Set<FuzzyPinyinPair>
  @State private var showingPairs = false
  @State private var previous = FuzzyPinyinPair.recommended

  var body: some View {
    let title = L("模糊拼音", "Fuzzy Pinyin")
    SettingRow(title: title, detail: L("允许相近的声母或韵母互相匹配", "Match similar initials and finals")) {
      if !pairs.isEmpty {
        Button(L("选择模糊音…", "Choose Pairs…")) { showingPairs = true }
          .controlSize(.small)
          .popover(isPresented: $showingPairs, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 14) {
              group(L("声母", "Initials"), [.z, .c, .s, .n, .f])
              Divider()
              group(L("韵母", "Finals"), [.an, .en, .inIng])
            }
            .padding(16)
            .frame(width: 314)
          }
      }
      Toggle(title, isOn: Binding(get: { !pairs.isEmpty }, set: { enabled in
        if !enabled { previous = pairs }
        pairs = enabled ? previous : []
      }))
      .toggleStyle(.switch)
      .controlSize(.small)
      .labelsHidden()
    }
  }

  private func group(_ title: String, _ values: [FuzzyPinyinPair]) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(.rowDetail).foregroundStyle(.secondary)
      LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), spacing: 10) {
        ForEach(values, id: \.self) { pair in
          Toggle(pair.rawValue, isOn: Binding(get: { pairs.contains(pair) }, set: { selected in
            if selected { pairs.insert(pair) }
            else { pairs.remove(pair) }
          }))
          .toggleStyle(.checkbox)
          .disabled(pairs.count == 1 && pairs.contains(pair))
        }
      }
    }
  }
}
