import AppKit
import AVFoundation
import Carbon
import Combine
import SwiftUI

/// 快捷键: the keys that start dictation and how they start it.
struct ShortcutSection: View {
  @ObservedObject var coordinator: DictationCoordinator

  var body: some View {
    FormSection(L("快捷键", "Shortcut")) {
      HotKeyRecorderCard(coordinator: coordinator, showsTrigger: true)
    }
  }
}

/// 麦克风: which input records, and access when macOS hasn't given it yet.
struct MicrophoneSection: View {
  @ObservedObject var coordinator: DictationCoordinator

  var body: some View {
    FormSection(L("麦克风", "Microphone")) {
      Card { MicrophoneSetting(coordinator: coordinator) }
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
  /// The settings page asks how the key starts dictation in the same card. The guide doesn't.
  var showsTrigger = false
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
            Label(L("添加…", "Add…"), systemImage: "plus")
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

      if showsTrigger {
        RowDivider(leading: 0)
        triggerRow
      }

      if let (conflictKey, conflictTarget) = systemShortcutConflict,
         !coordinator.hotKeyConflicts.contains(conflictKey) {
        warning(L("\(conflictKey.displayString) 与\(conflictTarget)冲突", "\(conflictKey.displayString) is also \(conflictTarget)"))
      }

      if shortcuts.contains(.fnSpec) && fnSystemUsage != 0 {
        warning(L("把系统 🌐 键设为“不执行任何操作”可避免冲突", "Set the 🌐 key to Do Nothing to avoid conflicts"))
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

  private var triggerRow: some View {
    let settings = coordinator.settings
    let anyHold = shortcuts.contains(where: \.requiresHold)
    return FieldRow(
      title: L("触发方式", "Trigger"),
      detail: anyHold ? L("右 ⌥、右 ⌘ 只能按住说话", "Right ⌥ and Right ⌘ are hold-only") : settings.triggerMode.caption,
      controlWidth: 220
    ) {
      SegmentedControl(
        selection: Binding(
          get: { coordinator.settings.onlyHoldShortcuts ? .hold : coordinator.settings.triggerMode },
          set: { mode in coordinator.updateSettings { $0.triggerMode = mode } }
        ),
        options: TriggerMode.allCases.map { SegmentOption($0, $0.shortTitle) },
        size: .compact,
        distribution: .fill
      )
      .disabled(settings.onlyHoldShortcuts)
    }
  }

  private func warning(_ text: String) -> some View {
    Group {
      RowDivider(leading: 0)
      StatusLine(tone: .attention, text: text, actionTitle: L("键盘设置", "Keyboard Settings")) {
        SystemLinks.openKeyboardSettings()
      }
      .padding(.horizontal, Metrics.rowInset)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
    }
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
    Button(title) { coordinator.applyHotKeyPreset(spec) }
      .disabled(shortcuts == [spec])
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

// MARK: - Microphone

enum MicrophoneEvents {
  static func changes(in center: NotificationCenter) -> some Publisher<Notification, Never> {
    center.publisher(for: AVCaptureDevice.wasConnectedNotification)
      .merge(with: center.publisher(for: AVCaptureDevice.wasDisconnectedNotification))
      .receive(on: DispatchQueue.main)
  }
}

private struct MicrophoneSetting: View {
  @ObservedObject var coordinator: DictationCoordinator
  @State private var inputDevices: [AudioInputDevice] = []

  var body: some View {
    MicrophonePickerRow(coordinator: coordinator, inputDevices: inputDevices)
      .onChange(of: coordinator.settings.dictationEnabled, initial: true) { _, _ in refreshDevices() }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
        refreshDevices()
      }
      .onReceive(MicrophoneEvents.changes(in: .default)) { _ in refreshDevices() }
      .onChange(of: coordinator.micAuthStatus) { _, status in
        if status == .authorized { refreshDevices() }
      }
  }

  private func refreshDevices() {
    let status = AudioRecorder.authorizationStatus()
    if coordinator.micAuthStatus != status { coordinator.micAuthStatus = status }
    inputDevices = status == .authorized ? AudioRecorder.availableInputDevices() : []
  }
}

struct MicrophonePickerRow: View {
  @ObservedObject var coordinator: DictationCoordinator
  let inputDevices: [AudioInputDevice]
  private var settings: AppSettings { coordinator.settings }

  var body: some View {
    SettingRow(title: L("输入设备", "Input Device"), detail: micDetail) {
      micControl
    }
  }

  private var isSelectedMicDisconnected: Bool {
    settings.audioInputPreference == .specific
      && !inputDevices.contains(where: { $0.id == settings.preferredMicUID })
  }

  private var micSelectionBinding: Binding<String> {
    Binding(
      get: {
        switch settings.audioInputPreference {
        case .preferBuiltIn:
          return "prefer_builtin"
        case .systemDefault:
          return "system_default"
        case .specific:
          return "uid:\(settings.preferredMicUID)"
        }
      },
      set: { newValue in
        if newValue == "prefer_builtin" {
          coordinator.updateSettings {
            $0.audioInputPreference = .preferBuiltIn
            $0.preferredMicUID = ""
          }
        } else if newValue == "system_default" {
          coordinator.updateSettings {
            $0.audioInputPreference = .systemDefault
            $0.preferredMicUID = ""
          }
        } else if newValue.hasPrefix("uid:") {
          let uid = String(newValue.dropFirst(4))
          coordinator.updateSettings {
            $0.audioInputPreference = .specific
            $0.preferredMicUID = uid
          }
        }
      }
    )
  }

  var micDetail: String {
    switch coordinator.micAuthStatus {
    case .authorized:
      switch settings.audioInputPreference {
      case .preferBuiltIn:
        return L("没有内建麦克风时用系统默认", "Uses the system default when there's no built-in mic")
      case .systemDefault:
        return L("跟随 macOS 的声音输入设置", "Follows the input chosen in macOS")
      case .specific:
        return isSelectedMicDisconnected
          ? L("未连接，暂用系统默认。重新连接或换一个", "Not connected, so the system default records. Reconnect it or choose another.")
          : L("只用这个麦克风", "Records with this microphone only")
      }
    case .notDetermined:
      return L("听写前需要允许小飞鼠使用麦克风", "Momonga needs microphone access to dictate")
    default:
      return L("麦克风权限已关闭，可在系统设置中打开", "Microphone access is off. Turn it on in System Settings.")
    }
  }

  @ViewBuilder private var micControl: some View {
    switch coordinator.micAuthStatus {
    case .authorized:
      Picker(L("麦克风", "Microphone"), selection: micSelectionBinding) {
        Text(L("优先内建麦克风", "Prefer Built-in Mic")).tag("prefer_builtin")
        Text(L("跟随系统默认", "System Default")).tag("system_default")
        if !inputDevices.isEmpty || isSelectedMicDisconnected {
          Divider()
          ForEach(inputDevices) { dev in
            Text(dev.name).tag("uid:\(dev.id)")
          }
          if isSelectedMicDisconnected {
            Text(L("所选设备未连接", "Disconnected Device")).tag("uid:\(settings.preferredMicUID)")
          }
        }
      }
      .labelsHidden()
      .pickerStyle(.menu)
      .fixedSize()
    case .notDetermined:
      Button(L("允许", "Allow")) { Task { await coordinator.requestMicrophonePermission() } }
        .controlSize(.small)
    default:
      Button(L("打开系统设置", "Open System Settings")) { SystemLinks.openMicrophonePrivacy() }
        .controlSize(.small)
    }
  }
}

// MARK: - System Settings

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

  static func openLoginItems() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
      NSWorkspace.shared.open(url)
    }
  }
}
