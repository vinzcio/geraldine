import SwiftUI

/// Keeps a workflow's outer geometry stable while only its local phase content changes.
struct WorkflowPhaseHost<Phase: Hashable, Content: View>: View {
    private let motion = MotionGate()

    let phase: Phase
    @ViewBuilder let content: Content

    init(phase: Phase, @ViewBuilder content: () -> Content) {
        self.phase = phase
        self.content = content()
    }

    var body: some View {
        ZStack {
            content
                .id(phase)
                .transition(GeraldineMotion.stateTransition(reduceMotion: motion.isReduced))
        }
        .geraldineAnimation(.standard, value: phase)
    }
}

enum WorkflowMarkState: Equatable {
    case idle, working, success, warning, failure

    var icon: String {
        switch self {
        case .idle: "sparkle.magnifyingglass"
        case .working: "sparkles"
        case .success: "checkmark"
        case .warning: "exclamationmark"
        case .failure: "xmark"
        }
    }
}

/// One visual anchor that changes locally across ready, working, and result phases.
struct WorkflowMark: View {
    let state: WorkflowMarkState
    let tint: Color
    var idleIcon: String = "sparkle.magnifyingglass"
    var size: CGFloat = 84

    var body: some View {
        let transition = AnyTransition.opacity.combined(with: .scale(scale: GeraldineMotion.iconSwapScale))
        ZStack {
            if state == .working {
                BrandSpinner(tint: tint, icon: idleIcon, size: size).transition(transition)
            } else {
                IconBadge(icon: state == .idle ? idleIcon : state.icon, tint: resolvedTint, size: size)
                    .id(state)
                    .transition(transition)
            }
        }
        .frame(width: size, height: size)
        .geraldineAnimation(.gentleSpring, value: state)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var resolvedTint: Color {
        switch state {
        case .idle, .working: tint
        case .success: Theme.good
        case .warning: Theme.warn
        case .failure: Theme.bad
        }
    }

    private var accessibilityLabel: String {
        switch state {
        case .idle: "Ready"
        case .working: "Working"
        case .success: "Complete"
        case .warning: "Needs attention"
        case .failure: "Failed"
        }
    }
}

/// Centered workflow screen combining `WorkflowMark`, title, optional message, and extra content.
struct CenteredWorkflowState<Extra: View>: View {
    let state: WorkflowMarkState
    let tint: Color
    let icon: String
    var markSize: CGFloat = 82
    var spacing: CGFloat = Theme.Spacing.md
    let title: String
    var titleFont: Font = .geraldineSection
    var titleColor: Color = .primary
    var message: String? = nil
    var messageFont: Font = .geraldineBody
    var messageMaxWidth: CGFloat? = nil
    var fillsHeight: Bool = true
    var minHeight: CGFloat? = nil
    @ViewBuilder let extra: Extra

    init(
        state: WorkflowMarkState,
        tint: Color,
        icon: String,
        markSize: CGFloat = 82,
        spacing: CGFloat = Theme.Spacing.md,
        title: String,
        titleFont: Font = .geraldineSection,
        titleColor: Color = .primary,
        message: String? = nil,
        messageFont: Font = .geraldineBody,
        messageMaxWidth: CGFloat? = nil,
        fillsHeight: Bool = true,
        minHeight: CGFloat? = nil,
        @ViewBuilder extra: () -> Extra
    ) {
        self.state = state
        self.tint = tint
        self.icon = icon
        self.markSize = markSize
        self.spacing = spacing
        self.title = title
        self.titleFont = titleFont
        self.titleColor = titleColor
        self.message = message
        self.messageFont = messageFont
        self.messageMaxWidth = messageMaxWidth
        self.fillsHeight = fillsHeight
        self.minHeight = minHeight
        self.extra = extra()
    }

    var body: some View {
        VStack(spacing: spacing) {
            if fillsHeight { Spacer() }
            WorkflowMark(state: state, tint: tint, idleIcon: icon, size: markSize)
            Text(title).font(titleFont).foregroundStyle(titleColor)
            if let message {
                Text(message)
                    .font(messageFont)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: messageMaxWidth)
            }
            extra
            if fillsHeight { Spacer() }
        }
        .frame(maxWidth: .infinity, minHeight: minHeight, maxHeight: fillsHeight ? .infinity : nil)
    }
}

extension CenteredWorkflowState where Extra == EmptyView {
    init(
        state: WorkflowMarkState,
        tint: Color,
        icon: String,
        markSize: CGFloat = 82,
        spacing: CGFloat = Theme.Spacing.md,
        title: String,
        titleFont: Font = .geraldineSection,
        titleColor: Color = .primary,
        message: String? = nil,
        messageFont: Font = .geraldineBody,
        messageMaxWidth: CGFloat? = nil,
        fillsHeight: Bool = true,
        minHeight: CGFloat? = nil
    ) {
        self.init(state: state, tint: tint, icon: icon, markSize: markSize, spacing: spacing,
                  title: title, titleFont: titleFont, titleColor: titleColor,
                  message: message, messageFont: messageFont, messageMaxWidth: messageMaxWidth,
                  fillsHeight: fillsHeight, minHeight: minHeight) { EmptyView() }
    }
}

/// Interruptible fixed-footprint icon replacement (0.25 scale, 4pt blur, zero-bounce spring).
struct ContextualSymbol: View {
    private let motion = MotionGate()

    let inactive: String
    let active: String
    let isActive: Bool
    var tint: Color = Theme.accent
    var size: CGFloat = 16

    var body: some View {
        ZStack {
            symbol(active, visible: isActive)
            symbol(inactive, visible: !isActive)
        }
        .frame(width: size, height: size)
        .geraldineAnimation(.gentleSpring, value: isActive)
        .accessibilityHidden(true)
    }

    private func symbol(_ name: String, visible: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
            .opacity(visible ? 1 : 0)
            .scaleEffect(motion.isReduced || visible ? 1 : GeraldineMotion.iconSwapScale)
            .blur(radius: motion.isReduced || visible ? 0 : GeraldineMotion.iconSwapBlur)
    }
}

enum OutcomeTone: Equatable {
    case success, warning, failure

    var tint: Color {
        switch self {
        case .success: Theme.good
        case .warning: Theme.warn
        case .failure: Theme.bad
        }
    }

    var icon: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failure: "xmark.octagon.fill"
        }
    }
}

private struct OutcomeWashModifier: ViewModifier {
    private let motion = MotionGate()
    let tone: OutcomeTone?

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .fill(tone.map { Theme.decorativeFill($0.tint) } ?? Color.clear)
            }
            .overlay(alignment: .trailing) {
                if let tone {
                    Image(systemName: tone.icon)
                        .foregroundStyle(tone.tint)
                        .padding(.trailing, Theme.Spacing.sm)
                        .allowsHitTesting(false)
                        .transition(GeraldineMotion.stateTransition(reduceMotion: motion.isReduced))
                }
            }
            .geraldineAnimation(.standard, value: tone)
    }
}

extension View {
    func outcomeWash(_ tone: OutcomeTone?) -> some View { modifier(OutcomeWashModifier(tone: tone)) }
}

enum StatefulActionState: Hashable { case idle, working, success, failure }

/// A fixed-geometry action that does not shift when Run becomes Running, Done, or Retry.
struct StatefulActionButton: View {
    let state: StatefulActionState
    let idleTitle: String
    var workingTitle = "Working"
    var successTitle = "Done"
    var failureTitle = "Retry"
    var idleIcon = "play.fill"
    var tint: Color = Theme.accent
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.xs) {
                if state == .working {
                    ProgressView().controlSize(.small).frame(width: 16, height: 16)
                } else {
                    ContextualSymbol(inactive: idleIcon,
                                     active: state == .success ? "checkmark" : "arrow.clockwise",
                                     isActive: state == .success || state == .failure,
                                     tint: resolvedTint, size: 13)
                        .frame(width: 16, height: 16)
                }
                Text(title).frame(minWidth: 66, alignment: .leading)
            }
        }
        .buttonStyle(.soft(resolvedTint))
        .disabled(state == .working)
        .accessibilityLabel(title)
    }

    private var title: String {
        switch state {
        case .idle: idleTitle
        case .working: workingTitle
        case .success: successTitle
        case .failure: failureTitle
        }
    }

    private var resolvedTint: Color {
        switch state {
        case .idle, .working: tint
        case .success: Theme.good
        case .failure: Theme.bad
        }
    }
}

enum LedgerStatus: Equatable {
    case neutral, selected, working, success, warning, failure

    var tone: OutcomeTone? {
        switch self {
        case .success: .success
        case .warning: .warning
        case .failure: .failure
        default: nil
        }
    }
}

/// Shared row language for native Lists, preserving keyboard/VoiceOver semantics and virtualization.
struct CareLedgerRow<Leading: View, Accessory: View>: View {
    let tint: Color
    let title: String
    let detail: String?
    let status: LedgerStatus
    @ViewBuilder let leading: Leading
    @ViewBuilder let accessory: Accessory

    init(
        tint: Color,
        title: String,
        detail: String? = nil,
        status: LedgerStatus = .neutral,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.tint = tint
        self.title = title
        self.detail = detail
        self.status = status
        self.leading = leading()
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            leading
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.rounded(13, .semibold))
                if let detail {
                    Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: Theme.Spacing.sm)
            accessory
        }
        .padding(.vertical, Theme.Spacing.xs)
        .padding(.horizontal, Theme.Spacing.xs)
        .selectionPlate(isSelected: status == .selected, tint: tint)
        .outcomeWash(status.tone)
        .contentShape(Rectangle())
    }
}

extension CareLedgerRow where Leading == ModuleGlyph {
    init(
        icon: String,
        tint: Color,
        title: String,
        detail: String? = nil,
        status: LedgerStatus = .neutral,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.init(tint: tint, title: title, detail: detail, status: status,
                  leading: { ModuleGlyph(systemImage: icon, tint: tint, size: 34) },
                  accessory: accessory)
    }
}

extension CareLedgerRow where Leading == ModuleGlyph, Accessory == EmptyView {
    init(icon: String, tint: Color, title: String, detail: String? = nil, status: LedgerStatus = .neutral) {
        self.init(icon: icon, tint: tint, title: title, detail: detail, status: status) { EmptyView() }
    }
}
