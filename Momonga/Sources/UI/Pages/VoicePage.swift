import AppKit
import Carbon
import SwiftUI

struct VoicePage: View {
  @ObservedObject var coordinator: DictationCoordinator
  let nav: NavigationModel
  @ObservedObject private var l10n = L10n.shared
  @State private var showUnsupportedStreamingTip = false
  @State private var tipDismissTask: Task<Void, Never>?

  private var settings: AppSettings { coordinator.settings }
  private var supportsStreaming: Bool { settings.asrProvider.isStreaming }
  private var effectiveInlineLive: Bool { supportsStreaming && settings.inlineLivePreview }

  private var unsupportedEngineName: String {
    if settings.asrProvider == .openAICompatible {
      return L("OpenAI 兼容 · \(settings.openAIASRPreset.shortName)", "OpenAI-Compatible · \(settings.openAIASRPreset.shortName)")
    }
    return settings.activeASRDisplayName
  }

  private var streamingEnginesDescription: String {
    AppleSpeechModelManager.shared.isOSSupported
      ? L("豆包语音、阿里云百炼（实时流式）与 Apple 本地听写", "Doubao Speech, Alibaba DashScope (Realtime), and Apple Dictation")
      : L("豆包语音与阿里云百炼（实时流式）", "Doubao Speech and Alibaba DashScope (Realtime)")
  }

  var body: some View {
    DictationSettingsPage(
      coordinator: coordinator, nav: nav, page: .voice,
      subtitle: L("触发方式、输入行为与听写反馈", "Trigger mode, input behavior, and dictation feedback")
    ) {
      FormSection(L("开始听写", "Start Dictation")) {
        HotKeyRecorderCard(coordinator: coordinator)
      }

      FormSection(L("触发方式", "Trigger Mode"), footer: settings.hotKeys.first(where: \.requiresHold)?.holdHint) {
        ChoiceTileRow {
          ForEach(TriggerMode.allCases) { mode in
            ChoiceTile(
              symbol: mode.symbol,
              title: mode.shortTitle,
              caption: mode.caption,
              selected: (settings.onlyHoldShortcuts ? .hold : settings.triggerMode) == mode
            ) {
              coordinator.updateSettings { $0.triggerMode = mode }
            }
            .disabled(settings.onlyHoldShortcuts && mode != .hold)
            .opacity(settings.onlyHoldShortcuts && mode != .hold ? 0.45 : 1)
          }
        }
      }

      FormSection(
        L("输入方式", "Input Behavior"),
        footer: effectiveInlineLive
          ? L("启用后按下快捷键即切换至小飞鼠输入法；仅适用于支持实时流式识别的引擎。", "When enabled, Momonga switches immediately on press. Requires a streaming recognition engine.")
          : nil
      ) {
        Card {
          if supportsStreaming {
            ToggleRow(
              title: L("光标处实时显示", "Live Preview at Cursor"),
              detail: L("边说边输出，结束后替换为整理文本", "Stream text as you speak, then replace with polished text"),
              icon: "text.cursor",
              isOn: coordinator.binding(\.inlineLivePreview)
            )
          } else {
            SettingRow(
              title: L("光标处实时显示", "Live Preview at Cursor"),
              detail: L("当前引擎（\(unsupportedEngineName)）不支持实时流式显示", "\(unsupportedEngineName) does not support live streaming"),
              icon: "text.cursor"
            ) {
              Toggle("", isOn: .constant(false))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .disabled(true)
                .opacity(0.45)
                .overlay {
                  Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                      triggerUnsupportedStreamingTip()
                    }
                }
                .popover(isPresented: $showUnsupportedStreamingTip, arrowEdge: .trailing) {
                  VStack(alignment: .leading, spacing: 4) {
                    Text(L("不支持实时流式显示", "Live Preview Unavailable"))
                      .font(.system(size: 12, weight: .semibold))
                      .foregroundStyle(.primary)
                    Text(L(
                      "“\(unsupportedEngineName)”在录音结束后一次性完成识别；仅\(streamingEnginesDescription)支持光标处实时显示。",
                      "\(unsupportedEngineName) transcribes after recording ends. Use \(streamingEnginesDescription) for live preview at the cursor."
                    ))
                    .font(.rowDetail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                  }
                  .padding(12)
                  .frame(width: 260, alignment: .leading)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
              triggerUnsupportedStreamingTip()
            }
          }
          RowDivider(leading: 54)
          Group {
            RadioRow(
              title: L("填入时切换输入法", "Switch Input Method on Insert"),
              detail: L("录音时保持当前输入法，填入时自动切换至小飞鼠输入法并恢复原输入法", "Keep your current input source while speaking; switch to Momonga to insert, then switch back"),
              badge: L("推荐", "Recommended"),
              leadingColumnWidth: 26,
              selected: !effectiveInlineLive && settings.switchTiming == .switchLate
            ) {
              coordinator.updateSettings { $0.switchTiming = .switchLate }
            }
            RowDivider(leading: 54)
            RadioRow(
              title: L("按下时切换输入法", "Switch Input Method on Press"),
              detail: L("按下快捷键时立即切换至小飞鼠输入法，提前锁定输入焦点", "Switch to Momonga immediately on press to lock input focus"),
              leadingColumnWidth: 26,
              selected: effectiveInlineLive || settings.switchTiming == .switchFirst
            ) {
              coordinator.updateSettings { $0.switchTiming = .switchFirst }
            }
          }
          .opacity(effectiveInlineLive ? 0.45 : 1)
          .disabled(effectiveInlineLive)
          RowDivider(leading: 54)
          ToggleRow(
            title: L("填入失败时自动拷贝", "Copy on Insert Failure"),
            detail: L("无法定位输入焦点时，自动将结果拷贝至剪贴板", "Copy text to the clipboard if no text field is focused"),
            icon: "doc.on.clipboard",
            isOn: coordinator.binding(\.autoCopyOnFallback)
          )
        }
      }

      FormSection(L("浮窗与反馈", "Overlay & Feedback")) {
        Card {
          SettingRow(
            title: L("浮窗位置", "Overlay Display"),
            detail: L("多显示器环境下听写浮窗的显示位置", "Choose which display shows the dictation overlay"),
            icon: "macwindow"
          ) {
            SegmentedControl(
              selection: coordinator.binding(\.hudScreenPlacement),
              options: [
                SegmentOption(.mouseScreen, L("跟随指针", "Cursor Screen")),
                SegmentOption(.mainScreen, L("主屏幕", "Main Screen")),
              ],
              size: .compact,
              distribution: .equalFit
            )
            .fixedSize(horizontal: true, vertical: false)
          }
          RowDivider(leading: 54)
          ToggleRow(
            title: L("提示音与触感", "Sound & Haptics"),
            detail: L("开始、结束或取消听写时给出反馈", "Play feedback when starting, finishing, or canceling dictation"),
            icon: "speaker.wave.2",
            isOn: coordinator.binding(\.soundFeedbackEnabled)
          )
          RowDivider(leading: 54)
          ToggleRow(
            title: L("录音时降低媒体音量", "Lower Media Volume While Recording"),
            detail: L("听写期间自动降低其他音频音量，结束后恢复", "Temporarily lower other audio during dictation and restore it afterward"),
            icon: "speaker.minus",
            isOn: coordinator.binding(\.duckVolumeWhileRecording)
          )
        }
      }
    }
    .onDisappear {
      tipDismissTask?.cancel()
      tipDismissTask = nil
    }
  }

  private func triggerUnsupportedStreamingTip() {
    showUnsupportedStreamingTip = true
    tipDismissTask?.cancel()
    tipDismissTask = Task { @MainActor in
      try? await Task.sleep(for: .seconds(3.5))
      if !Task.isCancelled {
        showUnsupportedStreamingTip = false
      }
    }
  }
}

// MARK: - Hotkey recorder

private extension StandaloneModifierKind {
  var keyCapLabel: String {
    switch self {
    case .none: return ""
    case .fn: return "Fn"
    case .rightOption: return L("右⌥", "R⌥")
    case .rightCommand: return L("右⌘", "R⌘")
    }
  }

  var hintLabel: String {
    switch self {
    case .none: return ""
    case .fn: return "Fn"
    case .rightOption: return L("右 ⌥", "Right ⌥")
    case .rightCommand: return L("右 ⌘", "Right ⌘")
    }
  }
}

struct HotKeyRecorderCard: View {
  private static let deviceLeftCommandMask: UInt64 = 0x0000_0008
  private static let deviceRightCommandMask: UInt64 = 0x0000_0010
  private static let deviceLeftOptionMask: UInt64 = 0x0000_0020
  private static let deviceRightOptionMask: UInt64 = 0x0000_0040

  private enum Target: Equatable {
    case add
    case replace(HotKeySpec)
  }

  @ObservedObject var coordinator: DictationCoordinator
  @State private var target: Target?
  @State private var monitor: Any?
  @State private var recordingWindow: Int?
  @State private var hint: String?
  @State private var hovering = false
  @State private var hoveredKey: HotKeySpec?
  @State private var pendingStandaloneModifier: StandaloneModifierKind = .none
  @State private var liveModifiers: [String] = []
  @State private var fnSystemUsage = 0
  @State private var systemShortcutConflict: (HotKeySpec, String)?

  private var shortcuts: [HotKeySpec] { coordinator.settings.hotKeys }
  private var recording: Bool { target != nil }
  private var canEdit: Bool { coordinator.settings.dictationEnabled && !coordinator.isRecording && !coordinator.isProcessing }
  private let well = RoundedRectangle(cornerRadius: Metrics.innerWellRadius, style: .continuous)

  var body: some View {
    Card {
      Group {
        if recording {
          Button { stop() } label: {
            recordingView.frame(maxWidth: .infinity, minHeight: 118).contentShape(Rectangle())
          }
          .accessibilityLabel(L("取消录制快捷键", "Cancel shortcut capture"))
        } else if shortcuts.count == 1, let key = shortcuts.first {
          Button { start(.replace(key)) } label: {
            VStack(spacing: 10) {
              keycaps(key)
              guidance
            }
            .frame(maxWidth: .infinity, minHeight: 118)
            .contentShape(Rectangle())
          }
          .accessibilityLabel(editLabel(key))
        } else {
          VStack(spacing: 10) {
            ShortcutRows {
              ForEach(shortcuts, id: \.self) { key in
                Text(L("或", "or"))
                  .font(.system(size: 12, weight: .medium))
                  .foregroundStyle(.tertiary)
                  .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                  .clipped()
                  .accessibilityHidden(true)
                Button { start(.replace(key)) } label: {
                  keycaps(key).contentShape(Rectangle())
                }
                .scaleEffect(hoveredKey == key ? 1.035 : 1)
                .onHover { hoveredKey = $0 ? key : nil }
                .accessibilityLabel(editLabel(key))
                .help(editLabel(key))
              }
            }
            guidance
          }
          .padding(.vertical, 18)
          .frame(maxWidth: .infinity, minHeight: 118)
          .fixedSize(horizontal: false, vertical: true)
        }
      }
      .buttonStyle(.plain)
      .padding(.horizontal, 16)
      .background(well.fill(recording ? Color.accentColor.opacity(0.06) : hovering ? Color.fillMedium : Color.fillSubtle))
      .overlay(well.strokeBorder(recording ? Color.accentColor.opacity(0.35) : .clear, lineWidth: 1))
      .padding(Metrics.innerWellInset)
      .onHover { hovering = $0 && canEdit }
      .disabled(!canEdit)
      .animation(.easeOut(duration: 0.15), value: hovering)
      .animation(.snappy(duration: 0.18), value: hoveredKey)
      .animation(.snappy(duration: 0.2), value: recording)
      .animation(.snappy(duration: 0.15), value: pendingStandaloneModifier)
      .animation(.snappy(duration: 0.15), value: liveModifiers)

      RowDivider(leading: 0)
      HStack(spacing: 12) {
        if recording {
          Text(L("按 Esc 取消", "Press Esc to cancel")).foregroundStyle(.secondary)
          Spacer()
          Button(L("取消", "Cancel")) { stop() }
        } else {
          Button { start(.add) } label: {
            Label(L("添加快捷键", "Add Shortcut"), systemImage: "plus")
              .foregroundStyle(Color.accentColor)
          }
          .buttonStyle(.plain)
          Spacer(minLength: 4)
          if shortcuts.count > 1 {
            Menu(L("移除", "Remove")) {
              ForEach(shortcuts, id: \.self) { key in
                Button(key.displayString) {
                  _ = coordinator.setHotKeys(shortcuts.filter { $0 != key })
                }
              }
            }
            .fixedSize()
          }
          Menu(L("预设", "Presets")) {
            preset(.fnSpec, "Fn")
            preset(.rightOptionSpec, L("右 ⌥ Option", "Right ⌥ Option"))
            preset(.rightCommandSpec, L("右 ⌘ Command", "Right ⌘ Command"))
            Divider()
            preset(.defaultSpec, L("默认 ⌃⌥D", "Default ⌃⌥D"))
          }
          .fixedSize()
        }
      }
      .font(.system(size: 12, weight: .medium))
      .controlSize(.small)
      .padding(.horizontal, Metrics.rowInset)
      .frame(minHeight: 44)
      .disabled(!canEdit)

      if let (conflictKey, conflictTarget) = systemShortcutConflict,
         !coordinator.hotKeyConflicts.contains(conflictKey) {
        RowDivider(leading: 0)
        HStack(spacing: 10) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 12))
            .foregroundStyle(Color.warn)
          Text(L("\(conflictKey.displayString) 与\(conflictTarget)冲突，建议更改其中之一",
                 "\(conflictKey.displayString) conflicts with \(conflictTarget). Change one to avoid interference."))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 8)
          Button(L("键盘设置", "Keyboard Settings")) { SystemLinks.openKeyboardSettings() }
            .controlSize(.small)
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
      }

      if shortcuts.contains(.fnSpec) && fnSystemUsage != 0 {
        RowDivider(leading: 0)
        HStack(spacing: 10) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 12))
            .foregroundStyle(Color.warn)
          Text(L("将系统 🌐 键设为“不执行任何操作”可避免冲突", "Set the 🌐 key to “Do Nothing” in System Settings to avoid conflicts."))
            .font(.rowDetail)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 8)
          Button(L("键盘设置", "Keyboard Settings")) { SystemLinks.openKeyboardSettings() }
            .controlSize(.small)
        }
        .padding(.horizontal, Metrics.rowInset)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
      }
    }
    .onAppear {
      fnSystemUsage = DictationCoordinator.fnUsage()
      refreshSystemShortcutConflict()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
      fnSystemUsage = DictationCoordinator.fnUsage()
      refreshSystemShortcutConflict()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
      if let window = note.object as? NSWindow, window.windowNumber == recordingWindow { stop() }
    }
    .onChange(of: shortcuts) { _, _ in
      stop()
      refreshSystemShortcutConflict()
    }
    .onChange(of: coordinator.hotKeyConflicts) { _, _ in
      refreshSystemShortcutConflict()
    }
    .onChange(of: coordinator.settings.dictationEnabled) { _, enabled in
      if !enabled { stop() }
    }
    .onChange(of: coordinator.isRecording) { _, busy in
      if busy { stop() }
    }
    .onChange(of: coordinator.isProcessing) { _, busy in
      if busy { stop() }
    }
    .onDisappear { stop() }
  }

  private func editLabel(_ key: HotKeySpec) -> String {
    L("修改快捷键 \(key.displayString)", "Edit shortcut \(key.displayString)")
  }

  private func keycaps(_ key: HotKeySpec) -> some View {
    ViewThatFits(in: .horizontal) {
      KeyCapsRow(parts: key.keyParts, size: .large).fixedSize()
      KeyCapsRow(parts: key.keyParts)
    }
  }

  private var guidance: some View {
    let conflicts = shortcuts.filter { coordinator.hotKeyConflicts.contains($0) }
    let names = conflicts.map(\.displayString).joined(separator: L("、", ", "))
    return Group {
      if !coordinator.settings.dictationEnabled {
        Text(L("启用听写后可修改快捷键", "Enable dictation to edit shortcuts."))
      } else if coordinator.isRecording || coordinator.isProcessing {
        Text(L("听写结束后可修改快捷键", "Finish dictation to edit shortcuts."))
      } else if !conflicts.isEmpty {
        Text(L("\(names) 已被占用，请点按以更改", "\(names) is already in use. Click to change."))
          .foregroundStyle(Color.warn)
      } else {
        Text(shortcuts.count == 1
             ? L("点按以更改快捷键", "Click to change shortcut")
             : L("点按对应键位以更改快捷键", "Click a shortcut to change it"))
      }
    }
    .font(.system(size: 12, weight: .medium))
    .foregroundStyle(hovering ? .secondary : .tertiary)
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: false, vertical: true)
  }

  private var recordingView: some View {
    VStack(spacing: 10) {
      if pendingStandaloneModifier != .none {
        KeyCap(label: pendingStandaloneModifier.keyCapLabel, size: .large)
          .overlay(
            RoundedRectangle(cornerRadius: KeyCapSize.large.radius, style: .continuous)
              .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1.5)
              .padding(.bottom, KeyCapSize.large.depth)
          )
      } else {
        HStack(spacing: 10) {
          ForEach(liveModifiers, id: \.self) { mod in
            KeyCap(label: mod, size: .large)
          }
          RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color.accentColor.opacity(0.06))
            .overlay(
              RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
            )
            .overlay {
              Image(systemName: "keyboard")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(Color.accentColor.opacity(0.65))
            }
            .frame(width: 52, height: 52)
        }
      }
      Text(pendingStandaloneModifier != .none
        ? L("松开 \(pendingStandaloneModifier.hintLabel) 确认", "Release \(pendingStandaloneModifier.hintLabel) to confirm")
        : (hint ?? L("请按下组合键，或单独按下 Fn、右 ⌥ 或右 ⌘", "Press a key combination, or tap Fn, Right ⌥, or Right ⌘")))
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(hint == nil ? Color.accentColor : Color.warn)
    }
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: false, vertical: true)
    .padding(.vertical, 16)
  }

  private func preset(_ spec: HotKeySpec, _ title: String) -> some View {
    Button(title) { _ = coordinator.setHotKeys(shortcuts + [spec]) }
      .disabled(shortcuts.contains(spec))
  }

  private func start(_ newTarget: Target) {
    guard !recording, canEdit else { return }
    hoveredKey = nil
    target = newTarget
    recordingWindow = NSApp.keyWindow?.windowNumber
    coordinator.suspendHotKeyForRecording()
    monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
      handle(event)
    }
    if monitor == nil { stop() }
  }

  private func finish(_ spec: HotKeySpec) {
    guard let target else { return }
    if target == .replace(spec) {
      stop()
      return
    }
    if shortcuts.contains(spec) {
      hint = L("\(spec.displayString) 已添加，请选择其他快捷键", "\(spec.displayString) is already assigned. Choose another shortcut.")
      return
    }
    var updated = shortcuts
    switch target {
    case .add: updated.append(spec)
    case .replace(let old):
      guard let index = updated.firstIndex(of: old) else {
        stop()
        return
      }
      updated[index] = spec
    }
    _ = coordinator.setHotKeys(updated)
    stop()
  }

  private func handle(_ event: NSEvent) -> NSEvent? {
    guard recording, canEdit else { return event }
    if event.type == .keyDown && event.isARepeat { return nil }
    let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
    let raw = UInt64(event.modifierFlags.rawValue)

    if event.type == .flagsChanged {
      var modsList: [String] = []
      if flags.contains(.control) { modsList.append("⌃") }
      if flags.contains(.option) { modsList.append("⌥") }
      if flags.contains(.shift) { modsList.append("⇧") }
      if flags.contains(.command) { modsList.append("⌘") }
      liveModifiers = modsList

      switch Int(event.keyCode) {
      case kVK_Function:
        let fnDown = (raw & CGEventFlags.maskSecondaryFn.rawValue) != 0
        let otherDown = !flags.isEmpty || event.modifierFlags.contains(.numericPad)
        if fnDown && !otherDown {
          hint = nil
          pendingStandaloneModifier = .fn
        } else if !fnDown && pendingStandaloneModifier == .fn && !otherDown {
          pendingStandaloneModifier = .none
          finish(.fnSpec)
        } else {
          pendingStandaloneModifier = .none
        }
        return nil

      case kVK_RightOption:
        let rightOptDown = (raw & Self.deviceRightOptionMask) != 0
        let leftOptDown = (raw & Self.deviceLeftOptionMask) != 0
        let otherDown = leftOptDown
          || !event.modifierFlags.intersection([.command, .control, .shift, .function, .numericPad]).isEmpty
        if rightOptDown && !otherDown {
          hint = nil
          pendingStandaloneModifier = .rightOption
        } else if !rightOptDown && pendingStandaloneModifier == .rightOption && !otherDown {
          pendingStandaloneModifier = .none
          finish(.rightOptionSpec)
        } else {
          pendingStandaloneModifier = .none
        }
        return nil

      case kVK_RightCommand:
        let rightCmdDown = (raw & Self.deviceRightCommandMask) != 0
        let leftCmdDown = (raw & Self.deviceLeftCommandMask) != 0
        let otherDown = leftCmdDown
          || !event.modifierFlags.intersection([.option, .control, .shift, .function, .numericPad]).isEmpty
        if rightCmdDown && !otherDown {
          hint = nil
          pendingStandaloneModifier = .rightCommand
        } else if !rightCmdDown && pendingStandaloneModifier == .rightCommand && !otherDown {
          pendingStandaloneModifier = .none
          finish(.rightCommandSpec)
        } else {
          pendingStandaloneModifier = .none
        }
        return nil

      default:
        pendingStandaloneModifier = .none
        return event
      }
    }

    let wasFnHeld = (pendingStandaloneModifier == .fn)
      || (event.modifierFlags.contains(.function) && !event.modifierFlags.contains(.numericPad))
    pendingStandaloneModifier = .none

    if event.keyCode == UInt16(kVK_Escape) && flags.isEmpty {
      stop()
      return nil
    }
    var mods: UInt32 = 0
    if flags.contains(.control) { mods |= UInt32(controlKey) }
    if flags.contains(.option) { mods |= UInt32(optionKey) }
    if flags.contains(.shift) { mods |= UInt32(shiftKey) }
    if flags.contains(.command) { mods |= UInt32(cmdKey) }
    let spec = HotKeySpec(keyCode: UInt32(event.keyCode), carbonModifiers: mods)
    let isShiftOnlyNonFunction = mods == UInt32(shiftKey) && !Self.isFunctionKeyCode(Int(event.keyCode))
    guard spec.isRecordable && !isShiftOnlyNonFunction else {
      if isShiftOnlyNonFunction {
        hint = L("不能仅使用 ⇧ 组合普通按键，请搭配 ⌃、⌥ 或 ⌘", "Shift alone cannot be combined with regular keys. Add ⌃, ⌥, or ⌘.")
      } else {
        hint = wasFnHeld
          ? L("Fn 仅支持单独使用，请使用 ⌃ ⌥ ⇧ ⌘ 录制组合键", "Fn can only be used alone. Use ⌃ ⌥ ⇧ ⌘ to record a key combination.")
          : L("请按下组合键，或单独按下 Fn、右 ⌥ 或右 ⌘", "Press a key combination, or tap Fn, Right ⌥, or Right ⌘")
      }
      NSSound.beep()
      return nil
    }
    finish(spec)
    return nil
  }

  private func stop() {
    if let m = monitor {
      NSEvent.removeMonitor(m)
      monitor = nil
    }
    pendingStandaloneModifier = .none
    liveModifiers = []
    if recording {
      target = nil
      recordingWindow = nil
      hint = nil
      coordinator.resumeHotKeyAfterRecording()
    }
  }

  private func refreshSystemShortcutConflict() {
    systemShortcutConflict = Self.firstSystemConflict(shortcuts, excluding: coordinator.hotKeyConflicts,
                                                       lookup: HotKeyManager.systemConflictName(for:))
  }

  static func firstSystemConflict(_ shortcuts: [HotKeySpec], excluding: Set<HotKeySpec>,
                                  lookup: (HotKeySpec) -> String?) -> (HotKeySpec, String)? {
    for key in shortcuts where !excluding.contains(key) {
      if let name = lookup(key) { return (key, name) }
    }
    return nil
  }

  private static func isFunctionKeyCode(_ code: Int) -> Bool {
    switch code {
    case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
         kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12:
      return true
    default:
      return false
    }
  }
}

/// Each shortcut owns a leading separator. A row's first separator gets zero space.
struct ShortcutRows: Layout {
  private let gap: CGFloat = 54
  private let height: CGFloat = 54
  private let lineSpacing: CGFloat = 18

  private func rows(in width: CGFloat, _ views: Subviews) -> [[Int]] {
    var rows: [[Int]] = []
    var used: CGFloat = 0
    for index in stride(from: 1, to: views.count, by: 2) {
      let keyWidth = views[index].sizeThatFits(.unspecified).width
      if rows.isEmpty || used + gap + keyWidth > width {
        rows.append([index])
        used = keyWidth
      } else {
        rows[rows.count - 1].append(index)
        used += gap + keyWidth
      }
    }
    return rows
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? Metrics.column
    let count = CGFloat(rows(in: width, subviews).count)
    return CGSize(width: width, height: count * height + max(0, count - 1) * lineSpacing)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var y = bounds.minY + height / 2
    for row in rows(in: bounds.width, subviews) {
      let widths = row.map { min(bounds.width, subviews[$0].sizeThatFits(.unspecified).width) }
      let total = widths.reduce(0, +) + gap * CGFloat(row.count - 1)
      var x = bounds.midX - total / 2
      for (index, width) in zip(row, widths) {
        let space = index == row.first ? 0 : gap
        subviews[index - 1].place(at: CGPoint(x: x, y: y), anchor: .leading,
                                  proposal: ProposedViewSize(width: space, height: height))
        x += space
        subviews[index].place(at: CGPoint(x: x, y: y), anchor: .leading,
                              proposal: ProposedViewSize(width: width, height: height))
        x += width
      }
      y += height + lineSpacing
    }
  }
}
