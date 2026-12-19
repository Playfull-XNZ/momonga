import AppKit
import SwiftUI

struct DictationHUDView: View {
  @ObservedObject var vm: HUDViewModel

  private var pillMode: VoicePill.Mode? {
    switch vm.state {
    case .recording(let text, let locked, let startedAt):
      return .listening(text: text, locked: locked, startedAt: startedAt)
    case .polishing(let label):
      return .thinking(label: label)
    default:
      return nil
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      Group {
        if let mode = pillMode {
          VoicePill(mode: mode, wave: vm.wave, isPresented: vm.isPresented)
            .transition(.opacity)
        } else if case .fallback(let id, let text, let title, let hint, let isError, let canRetryInsert, let alreadyCopied) = vm.state {
          FallbackCard(
            id: id,
            text: text,
            title: title,
            hint: hint,
            isError: isError,
            canRetryInsert: canRetryInsert,
            alreadyCopied: alreadyCopied,
            onCopy: { vm.copyFallback(id: id) },
            onRetry: { vm.onRetryFallback?() },
            onHistory: { vm.onOpenHistory?() },
            onDismiss: { vm.onDismissFallback?(id) }
          )
          .id(id)
          .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            if newSize.width > 0 && newSize.height > 0 {
              vm.fallbackCardSize = newSize
            }
          }
          .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
        }
      }
      .scaleEffect(vm.isPresented ? 1 : 0.8, anchor: .bottom)
      .opacity(vm.isPresented ? 1 : 0)
      .offset(y: vm.isPresented ? 0 : 8)
    }
    .padding(.bottom, HUDMetrics.bottomInset)
    .frame(width: HUDMetrics.canvas.width, height: HUDMetrics.canvas.height)
  }
}

// MARK: - Voice pill (listening ↔ thinking share one glass body so it morphs)

struct VoicePill: View {
  enum Mode: Equatable {
    case listening(text: String, locked: Bool, startedAt: Date)
    case thinking(label: String?)
  }

  let mode: Mode
  let wave: WaveformModel
  var isPresented: Bool = true

  private var text: String {
    switch mode {
    case .listening(let t, _, _): return t.trimmingCharacters(in: .whitespacesAndNewlines)
    case .thinking(let label): return label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
  }

  private var thinking: Bool {
    if case .thinking = mode { return true }
    return false
  }

  private var handsFreeInfo: Date? {
    if case .listening(_, let locked, let startedAt) = mode, locked { return startedAt }
    return nil
  }

  var body: some View {
    let hasTrailingContent = !text.isEmpty || handsFreeInfo != nil
    let textMaxWidth = handsFreeInfo != nil ? max(80, HUDMetrics.maxTextWidth - 52) : HUDMetrics.maxTextWidth
    HStack(spacing: 0) {
      ZStack {
        WaveformBars(wave: wave, active: isPresented && !thinking)
          .opacity(thinking ? 0 : 1)
          .scaleEffect(thinking ? 0.6 : 1)
        ThinkingDots(active: isPresented && thinking)
          .opacity(thinking ? 1 : 0)
          .scaleEffect(thinking ? 1 : 0.6)
      }
      .frame(width: HUDMetrics.waveWidth, height: HUDMetrics.barMaxHeight + 2)

      if !text.isEmpty {
        TailText(text: text, maxWidth: textMaxWidth, isSecondary: thinking)
          .padding(.leading, HUDMetrics.textGap)
          .transition(.opacity)
      }

      if let startedAt = handsFreeInfo {
        HandsFreeBadge(startedAt: startedAt)
          .padding(.leading, text.isEmpty ? 9 : 8)
          .transition(.opacity)
      }
    }
    .padding(.horizontal, hasTrailingContent ? HUDMetrics.textPadding : (HUDMetrics.idleWidth - HUDMetrics.waveWidth) / 2)
    .frame(height: HUDMetrics.pillHeight)
    .hudGlass(Capsule(style: .circular))
    .animation(.spring(response: 0.4, dampingFraction: 0.86), value: hasTrailingContent)
    .animation(.easeInOut(duration: 0.25), value: thinking)
  }
}

private struct HandsFreeBadge: View {
  let startedAt: Date

  var body: some View {
    TimelineView(.periodic(from: startedAt, by: 1.0)) { ctx in
      let sec = max(0, Int(ctx.date.timeIntervalSince(startedAt)))
      HStack(spacing: 4) {
        Circle()
          .fill(Color.danger.opacity(0.9))
          .frame(width: 5.5, height: 5.5)
        if sec >= 3 {
          Text(String(format: "%d:%02d", sec / 60, sec % 60))
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
      }
    }
  }
}

private struct WaveformBars: View {
  let wave: WaveformModel
  let active: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(paused: !active || reduceMotion)) { ctx in
      let bars = reduceMotion
        ? [CGFloat](repeating: max(0.2, min(1.0, CGFloat(wave.inputLevel))), count: HUDMetrics.barCount)
        : wave.sample(at: ctx.date.timeIntervalSinceReferenceDate)
      HStack(alignment: .center, spacing: HUDMetrics.barGap) {
        ForEach(0..<bars.count, id: \.self) { i in
          Capsule()
            .fill(.primary.opacity(0.92))
            .frame(width: HUDMetrics.barWidth, height: max(HUDMetrics.barWidth, bars[i] * HUDMetrics.barMaxHeight))
        }
      }
    }
  }
}

private struct ThinkingDots: View {
  let active: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    TimelineView(.animation(paused: !active || reduceMotion)) { ctx in
      let t = ctx.date.timeIntervalSinceReferenceDate
      HStack(spacing: 5) {
        ForEach(0..<3, id: \.self) { i in
          let p = reduceMotion ? 0.65 : (0.5 + 0.5 * sin(t * 4.2 - Double(i) * 0.9))
          Circle()
            .fill(.primary)
            .frame(width: 5, height: 5)
            .opacity(0.28 + 0.72 * p)
            .scaleEffect(reduceMotion ? 1.0 : (0.78 + 0.32 * p))
        }
      }
    }
  }
}

/// Single line that keeps the newest words visible and softly fades the overflow on the left.
private struct TailText: View {
  let text: String
  let maxWidth: CGFloat
  var isSecondary: Bool = false
  @State private var natural: CGFloat = 0

  var body: some View {
    let overflow = natural > maxWidth
    Text(text)
      .font(.system(size: isSecondary ? 12.5 : 13.5, weight: .medium))
      .foregroundStyle(isSecondary ? .secondary : .primary)
      .lineLimit(1)
      .fixedSize()
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { natural = $0 }
      .frame(width: min(max(natural, 1), maxWidth), alignment: .trailing)
      .clipped()
      .mask(
        LinearGradient(
          stops: overflow
            ? [.init(color: .clear, location: 0), .init(color: .black, location: 0.14), .init(color: .black, location: 1)]
            : [.init(color: .black, location: 0), .init(color: .black, location: 1)],
          startPoint: .leading, endPoint: .trailing
        )
      )
      .animation(.spring(response: 0.36, dampingFraction: 0.88), value: natural)
  }
}

// MARK: - Fallback card

struct FallbackCopyAction {
  private(set) var copied: Bool
  private var triggered = false

  init(alreadyCopied: Bool) { copied = alreadyCopied }

  mutating func trigger(_ action: () -> Void) {
    guard !triggered else { return }
    triggered = true
    copied = true
    action()
  }
}

private struct FallbackCard: View {
  let id: UUID
  let text: String
  let title: String
  let hint: String?
  let isError: Bool
  let canRetryInsert: Bool
  let onCopy: () -> Void
  let onRetry: () -> Void
  let onHistory: () -> Void
  let onDismiss: () -> Void
  @State private var copy: FallbackCopyAction
  @State private var hoverRetry = false
  @Environment(\.colorScheme) private var scheme

  init(
    id: UUID,
    text: String,
    title: String,
    hint: String? = nil,
    isError: Bool,
    canRetryInsert: Bool,
    alreadyCopied: Bool = false,
    onCopy: @escaping () -> Void,
    onRetry: @escaping () -> Void,
    onHistory: @escaping () -> Void,
    onDismiss: @escaping () -> Void
  ) {
    self.id = id
    self.text = text
    self.title = title
    self.hint = hint
    self.isError = isError
    self.canRetryInsert = canRetryInsert
    self.onCopy = onCopy
    self.onRetry = onRetry
    self.onHistory = onHistory
    self.onDismiss = onDismiss
    self._copy = State(initialValue: FallbackCopyAction(alreadyCopied: alreadyCopied))
  }

  var body: some View {
    let cardShape = RoundedRectangle(cornerRadius: 20, style: .continuous)
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 7) {
        Circle()
          .fill(isError ? Color.danger : Color.warn)
          .frame(width: 6, height: 6)
        Text(title)
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer(minLength: 8)
        if !isError {
          HUDIconButton(symbol: "clock.arrow.circlepath", help: L("查看听写记录", "View Dictation History"), action: onHistory)
          HUDIconButton(symbol: "xmark", help: L("关闭", "Dismiss"), action: onDismiss)
        }
      }

      Text(text)
        .font(.system(size: 13.5))
        .lineSpacing(2.5)
        .foregroundStyle(.primary)
        .lineLimit(5)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)

      if let hint, !hint.isEmpty {
        Text(hint)
          .font(.system(size: 11.5))
          .lineSpacing(1.5)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }

      if !isError {
        HStack(spacing: 8) {
          Spacer()
          if canRetryInsert {
            Button(action: onRetry) {
              HStack(spacing: 4) {
                Image(systemName: "arrow.uturn.backward")
                  .font(.system(size: 10, weight: .semibold))
                Text(L("重新填入", "Retry Insert"))
                  .font(.system(size: 12, weight: .medium))
              }
              .foregroundStyle(scheme == .dark ? Color.white.opacity(0.9) : Color.black.opacity(0.84))
              .padding(.horizontal, 12)
              .frame(height: 28)
              .background(
                Capsule(style: .circular).fill(
                  scheme == .dark
                    ? Color.white.opacity(hoverRetry ? 0.16 : 0.10)
                    : Color.black.opacity(hoverRetry ? 0.10 : 0.06)
                )
              )
              .contentShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)
            .onHover { hoverRetry = $0 }
          }

          Button {
            copy.trigger(onCopy)
          } label: {
            HStack(spacing: 5) {
              Image(systemName: copy.copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10.5, weight: .semibold))
              Text(copy.copied ? L("已拷贝", "Copied") : L("拷贝", "Copy"))
                .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(Capsule(style: .circular).fill(Color.accentColor))
            .contentShape(Capsule(style: .circular))
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.top, 12)
    .padding(.bottom, isError ? 14 : 12)
    .frame(width: HUDMetrics.cardWidth)
    .hudGlass(cardShape, shadowRadius: 10, shadowY: 4)
    .contentShape(cardShape)
  }
}

private struct HUDIconButton: View {
  let symbol: String
  let help: String
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(hovering ? Color.primary : Color.secondary)
        .frame(width: 24, height: 24)
        .background(Circle().fill(hovering ? Color.primary.opacity(0.1) : .clear))
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(help)
    .onHover { hovering = $0 }
  }
}

// MARK: - Glass

private struct HUDGlass<S: Shape>: ViewModifier {
  let shape: S
  var shadowRadius: CGFloat = 14
  var shadowY: CGFloat = 6

  func body(content: Content) -> some View {
    if #available(macOS 26.0, *) {
      content.glassEffect(.regular, in: shape)
    } else {
      content
        .background(.regularMaterial, in: shape)
        .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: shadowRadius, y: shadowY)
    }
  }
}

extension View {
  fileprivate func hudGlass<S: Shape>(_ shape: S, shadowRadius: CGFloat = 14, shadowY: CGFloat = 6) -> some View {
    modifier(HUDGlass(shape: shape, shadowRadius: shadowRadius, shadowY: shadowY))
  }
}
