import AppKit
import SwiftUI

struct DictationHUDView: View {
  @ObservedObject var vm: HUDViewModel

  private var pillMode: VoicePill.Mode? {
    switch vm.state {
    case .recording(let text, let locked, let startedAt):
      return .listening(text: text, wave: vm.wave, lockedSince: locked ? startedAt : nil)
    case .polishing(let label):
      return .thinking(label: label)
    default:
      return nil
    }
  }

  /// The notice shows above a pill, and alone once the pill has gone; never above a card.
  private var notice: String? {
    switch vm.state {
    case .recording, .polishing, .delivered, .notice: vm.notice
    default: nil
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      if case .recording = vm.state, let window = vm.recordingWindow {
        // In the last minute of a recording the countdown takes the notice's place.
        TimelineView(.periodic(from: window.start, by: 1)) { context in
          noticeLine(RecordingLimit.remaining(until: window.end, at: context.date) ?? notice)
        }
      } else {
        noticeLine(notice)
      }
      Group {
        if let mode = pillMode {
          VoicePill(mode: mode, appearance: vm.appearance, isPresented: vm.isPresented)
            .transition(.opacity)
        } else if case .notice = vm.state {
          // Where the pill was, so the notice stays in place.
          Color.clear.frame(height: HUDMetrics.pillHeight)
        } else if case .delivered(let id, let text) = vm.state {
          DeliveredPill(text: text, appearance: vm.appearance) { vm.copyDelivered(id: id) }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
              guard case .delivered(let current, _) = vm.state, current == id else { return }
              vm.fallbackCardSize = size
            }
            .id(id)
            .transition(.opacity)
        } else if case .fallback(let id, let text, let title, let hint, let isError, let canRetryInsert, let alreadyCopied) = vm.state {
          FallbackCard(
            appearance: vm.appearance,
            id: id,
            text: text,
            title: title,
            hint: hint,
            isError: isError,
            canRetryInsert: canRetryInsert,
            retriesRecognition: vm.retriesRecognition == id,
            alreadyCopied: alreadyCopied,
            onCopy: { vm.copyFallback(id: id) },
            onRetry: { vm.onFallbackAction?(.retry, id) },
            onHistory: { vm.onFallbackAction?(.history, id) },
            onDismiss: { vm.onFallbackAction?(.dismiss, id) },
            onErrorClick: { vm.onErrorClick?(id) }
          )
          .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
            if case .fallback(let current, _, _, _, _, _, _) = vm.state, current == id,
               newSize.width > 0 && newSize.height > 0 {
              vm.fallbackCardSize = newSize
            }
          }
          .id(id)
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

  @ViewBuilder private func noticeLine(_ text: String?) -> some View {
    if let text {
      HUDNotice(text: text, appearance: vm.appearance)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { vm.noticeSize = $0 }
        .padding(.bottom, 8)
        .opacity(vm.isPresented ? 1 : 0)
        .transition(.opacity)
    }
  }
}

// MARK: - Voice pill (listening ↔ thinking share one glass body so it morphs)

@MainActor @Observable
final class DictationDemo {
  static let text = "自从有了 time travel，大家就不太好意思管将来完成时叫 Future Perfect 了"
  static let seconds = 6
  // Reveal English words together, as they arrive in a partial transcript.
  static let partials = text.matches(of: #/ ?[a-zA-Z]+| ?./#).map { String(text[..<$0.range.upperBound]) }

  let wave = WaveformModel()
  private(set) var step = 0
  var playing: Bool { step < Self.partials.count }
  var partial: String { step == 0 ? "" : Self.partials[step - 1] }
  var elapsed: Int { Self.seconds * step / Self.partials.count }

  func show(step: Int) {
    if step == 0 { wave.reset() }
    self.step = step
    if playing { wave.inputLevel = [0.62, 0.97, 0.54, 0.35, 0.8, 0.24, 0.91][step % 7] }
  }
}

struct VoicePillPreview: View {
  let appearance: CandidateAppearance
  let demo: DictationDemo
  var maxWidth: CGFloat = HUDMetrics.maxPillWidth
  @Environment(\.colorScheme) private var scheme

  private var previewScheme: ColorScheme {
    switch appearance.mode {
    case .system: scheme
    case .light: .light
    case .dark: .dark
    }
  }

  var body: some View {
    VoicePill(mode: .preview(demo), appearance: appearance, isPresented: demo.playing, maxWidth: maxWidth)
      .environment(\.colorScheme, previewScheme)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(DictationDemo.text)
      .allowsHitTesting(false)
  }
}

private struct VoicePill: View {
  enum Mode {
    case listening(text: String, wave: WaveformModel, lockedSince: Date?)
    case thinking(label: String?)
    case preview(DictationDemo)
  }

  let mode: Mode
  let appearance: CandidateAppearance
  let isPresented: Bool
  var maxWidth: CGFloat = HUDMetrics.maxPillWidth
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var text: String {
    switch mode {
    case .listening(let t, _, _): return t.trimmingCharacters(in: .whitespacesAndNewlines)
    case .thinking(let label): return label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    case .preview(let demo): return demo.partial
    }
  }

  private var thinking: Bool {
    if case .thinking = mode { return true }
    return false
  }

  private var hasBadge: Bool {
    switch mode {
    case .listening(_, _, .some), .preview: true
    default: false
    }
  }

  var body: some View {
    let hasTrailingContent = !text.isEmpty || hasBadge
    let available = HUDMetrics.maxTextWidth - max(0, HUDMetrics.maxPillWidth - maxWidth)
    let textMaxWidth = max(80, available - (hasBadge ? 52 : 0))
    let shape = RoundedRectangle(cornerRadius: appearance.cornerRadius(for: HUDMetrics.pillHeight), style: .circular)
    HStack(spacing: 0) {
      ZStack {
        switch mode {
        case .listening(_, let wave, _):
          WaveformBars(wave: wave, active: isPresented)
            .transition(.opacity.combined(with: .scale(scale: 0.6)))
        case .thinking:
          ThinkingDots(active: isPresented)
            .transition(.opacity.combined(with: .scale(scale: 0.6)))
        case .preview(let demo):
          if isPresented {
            WaveformBars(wave: demo.wave, active: true)
          } else {
            WaveformGlyph(bars: [0.24, 0.52, 0.78, 1, 0.66, 0.4, 0.26])
          }
        }
      }
      .foregroundStyle(Color(nsColor: appearance.accentColor))
      .frame(width: HUDMetrics.waveWidth, height: HUDMetrics.barMaxHeight + 2)

      if !text.isEmpty {
        TailText(text: text, maxWidth: textMaxWidth, isSecondary: thinking)
          .padding(.leading, HUDMetrics.textGap)
          .transition(.opacity)
      }

      if hasBadge {
        Group {
          if case .listening(_, _, let startedAt?) = mode {
            TimelineView(.periodic(from: startedAt, by: 1)) { ctx in
              HandsFreeBadge(seconds: max(0, Int(ctx.date.timeIntervalSince(startedAt))))
            }
          } else if case .preview(let demo) = mode {
            HandsFreeBadge(seconds: demo.elapsed)
          }
        }
        .padding(.leading, text.isEmpty ? 9 : 8)
        .transition(.opacity)
      }
    }
    .padding(.horizontal, hasTrailingContent ? HUDMetrics.textPadding : (HUDMetrics.idleWidth - HUDMetrics.waveWidth) / 2)
    .frame(height: HUDMetrics.pillHeight)
    .hudGlass(shape, appearance: appearance)
    .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.86), value: hasTrailingContent)
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: thinking)
  }
}

/// A short line above the pill, such as which microphone stands in for the chosen one.
private struct HUDNotice: View {
  let text: String
  let appearance: CandidateAppearance

  var body: some View {
    Text(text)
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .truncationMode(.middle)
      .padding(.horizontal, 12)
      .frame(height: 26)
      .hudGlass(RoundedRectangle(cornerRadius: appearance.cornerRadius(for: 26), style: .circular),
                appearance: appearance, shadowRadius: 10, shadowY: 4)
      // The glass fits the words, as the pill does, and a long line stops at the pill's width.
      .frame(maxWidth: HUDMetrics.maxPillWidth)
  }
}

private struct HandsFreeBadge: View {
  let seconds: Int

  var body: some View {
    HStack(spacing: 4) {
      Circle()
        .fill(Color.danger.opacity(0.9))
        .frame(width: 5.5, height: 5.5)
      if seconds >= 3 {
        Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
          .font(.system(size: 11, weight: .medium))
          .monospacedDigit()
          .foregroundStyle(.secondary)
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
      WaveformGlyph(bars: bars)
    }
  }
}

private struct WaveformGlyph: View {
  let bars: [CGFloat]

  var body: some View {
    HStack(alignment: .center, spacing: HUDMetrics.barGap) {
      ForEach(bars.indices, id: \.self) { i in
        Capsule()
          .frame(width: HUDMetrics.barWidth, height: max(HUDMetrics.barWidth, bars[i] * HUDMetrics.barMaxHeight))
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

private struct DeliveredPill: View {
  let text: String
  let appearance: CandidateAppearance
  let onCopy: () -> Bool
  @State private var copied: Bool?

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: appearance.cornerRadius(for: HUDMetrics.pillHeight), style: .circular)
    let label = copied == true ? L("已复制", "Copied") :
      copied == false ? L("复制失败，点按重试", "Copy failed · Try again") : L("复制全文", "Copy Full Text")
    Button {
      copied = onCopy()
    } label: {
      HStack(spacing: HUDMetrics.textGap) {
        TailText(text: text.components(separatedBy: .newlines).joined(separator: " "),
                 maxWidth: HUDMetrics.maxPillWidth - 2 * HUDMetrics.textPadding - HUDMetrics.textGap - 16)
        Image(systemName: copied == nil ? "doc.on.doc" : copied == true ? "checkmark" : "arrow.clockwise")
          .contentTransition(.symbolEffect(.replace))
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(Color(nsColor: appearance.accentColor))
          .frame(width: 16)
      }
      .padding(.horizontal, HUDMetrics.textPadding)
      .frame(minWidth: HUDMetrics.idleWidth, minHeight: HUDMetrics.pillHeight)
      .hudGlass(shape, appearance: appearance)
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
    .accessibilityValue(text)
    .help(label)
  }
}

// MARK: - Fallback card

enum FallbackCopyAction {
  case ready, autoCopied, failed, dismissing

  init(alreadyCopied: Bool) { self = alreadyCopied ? .autoCopied : .ready }

  var copied: Bool { self == .autoCopied || self == .dismissing }

  mutating func trigger(_ action: () -> Bool) {
    guard self != .dismissing else { return }
    self = action() ? .dismissing : .failed
  }
}

private struct FallbackCard: View {
  let appearance: CandidateAppearance
  let id: UUID
  let text: String
  let title: String
  let hint: String?
  let isError: Bool
  let canRetryInsert: Bool
  /// The recording was kept: 「再试一次」 recognizes it again.
  let retriesRecognition: Bool
  let onCopy: () -> Bool
  let onRetry: () -> Void
  let onHistory: () -> Void
  let onDismiss: () -> Void
  let onErrorClick: () -> Void
  @State private var copy: FallbackCopyAction
  @State private var hoverRetry = false
  @Environment(\.colorScheme) private var scheme

  init(
    appearance: CandidateAppearance,
    id: UUID,
    text: String,
    title: String,
    hint: String? = nil,
    isError: Bool,
    canRetryInsert: Bool,
    retriesRecognition: Bool = false,
    alreadyCopied: Bool = false,
    onCopy: @escaping () -> Bool,
    onRetry: @escaping () -> Void,
    onHistory: @escaping () -> Void,
    onDismiss: @escaping () -> Void,
    onErrorClick: @escaping () -> Void
  ) {
    self.appearance = appearance
    self.id = id
    self.text = text
    self.title = title
    self.hint = hint
    self.isError = isError
    self.canRetryInsert = canRetryInsert
    self.retriesRecognition = retriesRecognition
    self.onCopy = onCopy
    self.onRetry = onRetry
    self.onHistory = onHistory
    self.onDismiss = onDismiss
    self.onErrorClick = onErrorClick
    self._copy = State(initialValue: FallbackCopyAction(alreadyCopied: alreadyCopied))
  }

  var body: some View {
    let cardShape = RoundedRectangle(cornerRadius: HUDMetrics.cardRadius(appearance), style: .circular)
    let buttonShape = RoundedRectangle(cornerRadius: appearance.cornerRadius(for: 28), style: .circular)
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 7) {
        Circle()
          .fill(isError ? Color.danger : Color.warn)
          .frame(width: 6, height: 6)
        Text(copy == .failed ? L("复制失败，请重试", "Couldn't copy · Try again") : title)
          .font(.system(size: 11.5, weight: .semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Spacer(minLength: 8)
        if !isError || retriesRecognition {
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

      if isError && retriesRecognition {
        HStack {
          Spacer()
          Button(action: onRetry) {
            HStack(spacing: 5) {
              Image(systemName: "arrow.clockwise")
                .font(.system(size: 10.5, weight: .semibold))
              Text(L("再试一次", "Try Again"))
                .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(buttonShape.fill(Color(nsColor: appearance.accentFill)))
            .contentShape(buttonShape)
          }
          .buttonStyle(.plain)
        }
      } else if !isError {
        HStack(spacing: 8) {
          Spacer()
          if canRetryInsert || retriesRecognition {
            Button(action: onRetry) {
              HStack(spacing: 4) {
                Image(systemName: retriesRecognition ? "arrow.clockwise" : "arrow.uturn.backward")
                  .font(.system(size: 10, weight: .semibold))
                Text(retriesRecognition ? L("再试一次", "Try Again") : L("重新填入", "Retry Insert"))
                  .font(.system(size: 12, weight: .medium))
              }
              .foregroundStyle(scheme == .dark ? Color.white.opacity(0.9) : Color.black.opacity(0.84))
              .padding(.horizontal, 12)
              .frame(height: 28)
              .background(
                buttonShape.fill(
                  scheme == .dark
                    ? Color.white.opacity(hoverRetry ? 0.16 : 0.10)
                    : Color.black.opacity(hoverRetry ? 0.10 : 0.06)
                )
              )
              .contentShape(buttonShape)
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
              Text(copy.copied ? L("已复制", "Copied") : L("复制", "Copy"))
                .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 13)
            .frame(height: 28)
            .background(buttonShape.fill(Color(nsColor: appearance.accentFill)))
            .contentShape(buttonShape)
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.top, 12)
    .padding(.bottom, isError && !retriesRecognition ? 14 : 12)
    .frame(width: HUDMetrics.cardWidth)
    .hudGlass(cardShape, appearance: appearance, shadowRadius: 10, shadowY: 4)
    .contentShape(cardShape)
    // Only a failure card that names its fix receives clicks; the panel passes the rest through.
    .gesture(isError ? TapGesture().onEnded(onErrorClick) : nil)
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

private struct HUDGlass: ViewModifier {
  let shape: RoundedRectangle
  let appearance: CandidateAppearance
  let shadowRadius: CGFloat
  let shadowY: CGFloat
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  @Environment(\.colorScheme) private var scheme

  // Resolve the AppKit color in the panel's scheme, including when the settings
  // preview intentionally differs from its enclosing window.
  private var surfaceColor: Color {
    var color = NSColor.clear
    NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
      let background = reduceTransparency ? NSColor.windowBackgroundColor : appearance.glass.overlayColor
      color = background.usingColorSpace(.sRGB) ?? background
    }
    return Color(nsColor: color)
  }

  func body(content: Content) -> some View {
    if reduceTransparency {
      content
        .background(surfaceColor, in: shape)
        .overlay(shape.stroke(Color.primary.opacity(0.14), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: shadowRadius, y: shadowY)
    } else if #available(macOS 26.0, *) {
      // Applying glass to the label itself can override its foreground contrast.
      content.background {
        GeometryReader { proxy in
          let scale = CandidateAppearance.Glass.materialScale
          let radius = shape.cornerSize.width * scale
          Color.clear
            .frame(width: proxy.size.width * scale, height: proxy.size.height * scale)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .circular))
            .scaleEffect(1 / scale, anchor: .topLeading)
        }
        .overlay {
          Canvas { context, size in
            context.withCGContext {
              CandidateAppearance.Glass.drawRim(in: $0, bounds: CGRect(origin: .zero, size: size),
                                                radius: shape.cornerSize.width, flipped: true)
            }
          }
        }
        .overlay { shape.fill(surfaceColor) }
        .allowsHitTesting(false)
      }
    } else {
      content
        .background(surfaceColor, in: shape)
        .background(Material.ultraThin, in: shape)
        .overlay(shape.stroke(Color.white.opacity(0.18), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: shadowRadius, y: shadowY)
    }
  }
}

extension View {
  fileprivate func hudGlass(_ shape: RoundedRectangle, appearance: CandidateAppearance,
                            shadowRadius: CGFloat = 14, shadowY: CGFloat = 6) -> some View {
    modifier(HUDGlass(shape: shape, appearance: appearance, shadowRadius: shadowRadius, shadowY: shadowY))
  }
}
