import SwiftUI

/// Remaining-usage tile for one coding assistant. Visual treatment follows the
/// Claude Opus spec: muted plate, brand wash, remaining as a ring or unrolled
/// capsule, app icon, and level signaled on the numeral — not by recoloring the
/// track. Small tiles stay chrome-free so a row of four reads as one family.
struct AIUsageWidget: View {
    let identity: AIUsageIdentity
    let size: WidgetSize
    @EnvironmentObject private var usage: AIUsageMonitor

    var body: some View {
        TimelineView(.everyMinute) { presentation(at: $0.date) }
            .onAppear { usage.refreshIfStale() }
    }

    /// The live tile and offscreen checks enter through the same presentation.
    func presentation(at now: Date, calendar: Calendar = .autoupdatingCurrent) -> AIUsageTile {
        AIUsageTile(identity: identity, size: size, snapshot: usage.snapshot(for: identity),
                    tileName: usage.tileName(for: identity), displayName: usage.displayName(for: identity),
                    now: now, calendar: calendar)
    }
}

/// One presentation time owns visible reset copy, help, and accessibility. The
/// parent supplies the existing minute cadence; this view never polls usage.
struct AIUsageTile: View {
    let identity: AIUsageIdentity
    let size: WidgetSize
    let snapshot: AIUsageSnapshot
    let tileName: String
    let displayName: String
    let now: Date
    var calendar: Calendar = .autoupdatingCurrent
    @EnvironmentObject private var usage: AIUsageMonitor
    @EnvironmentObject private var state: AppState
    @Environment(\.widgetCustomizationActive) private var customizationActive

    private func makeContent(customizationActive: Bool) -> AIUsageTileContent {
        // Closures defer EnvironmentObject access until tapped so offscreen snapshot
        // tests can render AIUsageTile without injecting AppState or AIUsageMonitor.
        AIUsageTileContent(identity: identity, size: size, snapshot: snapshot, tileName: tileName,
                           displayName: displayName, now: now, calendar: calendar,
                           customizationActive: customizationActive,
                           onConnect: { state.connectAIUsage(identity) },
                           onRefresh: { usage.connect(identity) })
    }

    var body: some View { makeContent(customizationActive: customizationActive).equatable() }
    var helpText: String { makeContent(customizationActive: false).helpText }
    var accessibilityText: String { makeContent(customizationActive: false).accessibilityText }
}

private struct AIUsageTileContent: View, Equatable {
    private static let geminiGroupIDs = ["gemini-weekly", "gemini-5h"]
    private static let thirdPartyGroupIDs = ["3p-weekly", "3p-5h"]

    let identity: AIUsageIdentity
    let size: WidgetSize
    let snapshot: AIUsageSnapshot
    let tileName, displayName: String
    let now: Date
    let calendar: Calendar
    let customizationActive: Bool
    let onConnect: () -> Void
    let onRefresh: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity == rhs.identity && lhs.size == rhs.size && lhs.snapshot == rhs.snapshot
            && lhs.tileName == rhs.tileName && lhs.displayName == rhs.displayName
            && lhs.now == rhs.now && lhs.calendar == rhs.calendar
            && lhs.customizationActive == rhs.customizationActive
    }

    private var provider: AICodingProvider { identity.provider }
    private var bars: [AIUsageWindow] { snapshot.displayWindows }
    private var remaining: Double? { bars.first?.remainingPercent ?? snapshot.remainingPercent }
    private var visibleSharedReset: AIUsageWindow? { sharedReset(in: bars) }
    private var usesTimeWindowRows: Bool {
        provider == .claude || (provider == .codex &&
            snapshot.plan?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "plus")
    }
    /// Large tiles have room beside each label. Narrower tiles reserve a footer.
    private var showsResetPerRow: Bool { size == .large && bars.count > 1 && visibleSharedReset == nil }

    /// Prefer the tightest window with a meaningful reset so a stale headline never hides another window.
    private var footerReset: AIUsageWindow? {
        visibleSharedReset ?? bars.filter(hasVisibleReset).min {
            $0.remainingPercent == $1.remainingPercent ? $0.title < $1.title : $0.remainingPercent < $1.remainingPercent
        }
    }

    private func hasVisibleReset(_ window: AIUsageWindow) -> Bool {
        AIUsageResetText.caption(window, now: now, calendar: calendar) != nil
    }

    private func sharedReset(in windows: [AIUsageWindow]) -> AIUsageWindow? {
        guard let first = windows.first, let date = first.resetsAt,
              windows.allSatisfy({ w in
                  guard let other = w.resetsAt, hasVisibleReset(w) else { return false }
                  return abs(other.timeIntervalSince(date)) < 60 && w.resetIsDateOnly == first.resetIsDateOnly
              }) else { return nil }
        return first
    }

    var body: some View {
        let isSmall = size == .small
        VStack(alignment: .leading, spacing: 3) {
            VStack(alignment: .leading, spacing: isSmall ? 4 : (size == .medium ? 6 : Theme.Spacing.xs)) {
                headerRow(isSmall: isSmall)
                if size != .large { Spacer(minLength: 0) }
                usageContent(percentSize: isSmall ? 22 : 26, percentMarkSize: isSmall ? 11 : 13)
            }
            if snapshot.status.isConnected {
                Text(UsageAge.text(snapshot.fetchedAt, now: now))
                    .font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                if case .error = snapshot.status, snapshot.hasDisplayableUsage {
                    Text("Couldn't refresh").font(.system(size: 9)).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
        .background { tileBackground }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
        .accessibilityValue(snapshot.cachedSourceDescription ?? "")
        .help(helpText)
    }

    @ViewBuilder private func headerRow(isSmall: Bool) -> some View {
        let header = HStack(spacing: 5) {
            CodingAssistantMark(provider: provider, size: 16)
            Text(tileName).font((isSmall ? Font.caption2 : Font.caption).weight(.semibold))
                .foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            switch snapshot.status {
            case .loading:
                ProgressView().controlSize(.mini)
            case .needsSignIn, .error:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.Chart.amber)
            default:
                EmptyView()
            }
        }
        if isSmall {
            header
        } else {
            HStack(spacing: size == .large ? 6 : nil) {
                header
                if size == .large, let plan = snapshot.plan {
                    Text(plan).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
                actionRow
            }
        }
    }

    @ViewBuilder private func usageContent(percentSize: CGFloat, percentMarkSize: CGFloat) -> some View {
        if !snapshot.hasDisplayableUsage {
            statusLine
        } else if provider == .antigravity {
            VStack(alignment: .leading, spacing: size == .small ? 3 : 5) {
                quotaGroup("Gemini", ids: Self.geminiGroupIDs)
                quotaGroup("Claude / GPT", ids: Self.thirdPartyGroupIDs)
                if size == .small, let shared = visibleSharedReset { resetLabel(shared, font: .system(size: 10)) }
            }
        } else if usesTimeWindowRows {
            if size == .large {
                withResetFooter { timeWindowRows(compact: false) }
            } else {
                // Keep the reset in both fits; compact rows preserve every quota.
                ViewThatFits(in: .vertical) {
                    withResetFooter { timeWindowRows(compact: false) }
                    withResetFooter { timeWindowRows(compact: true) }
                }
                .animation(nil, value: bars.count)
            }
        } else if bars.count >= 2 {
            withResetFooter {
                VStack(spacing: 8) {
                    ForEach(bars.prefix(2)) { window in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                labelWithReset(Text(shortLabel(window)).font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary), window: window, font: .caption2)
                                Spacer(minLength: 0)
                                remainingHeadline(percent: window.remainingPercent, percentSize: 16, percentMarkSize: 10)
                            }
                            UsageRemainingBar(remaining: window.remainingPercent, tint: provider.tint, height: 4)
                        }
                    }
                }
            }
        } else {
            remainingHeadline(percent: remaining, percentSize: percentSize, percentMarkSize: percentMarkSize)
            UsageRemainingBar(remaining: remaining, tint: provider.tint, height: 4)
            if let window = footerReset { resetFooter(window) }
        }
    }

    @ViewBuilder private func withResetFooter<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if !showsResetPerRow, let window = footerReset {
            VStack(alignment: .leading, spacing: 5) {
                content()
                resetFooter(window)
            }
        } else {
            content()
        }
    }

    private func resetFooter(_ window: AIUsageWindow) -> some View {
        let subject = visibleSharedReset == nil && bars.count > 1 ? resetSubject(window) : nil
        let style = subject.map { AIUsageResetText.CaptionStyle.summary(subject: $0) } ?? .standalone
        return resetLabel(window, font: .system(size: 10), style: style).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func resetLabel(_ window: AIUsageWindow, font: Font,
                            style: AIUsageResetText.CaptionStyle = .standalone) -> UsageResetLabel {
        UsageResetLabel(window: window, now: now, calendar: calendar, font: font, style: style)
    }

    private func labelWithReset(_ label: Text, window: AIUsageWindow, font: Font,
                                showReset: Bool? = nil) -> some View {
        ViewThatFits(in: .horizontal) {
            if showReset ?? showsResetPerRow, hasVisibleReset(window) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    label.lineLimit(1).fixedSize()
                    resetLabel(window, font: font, style: .inline).fixedSize()
                }
            }
            label.lineLimit(1).minimumScaleFactor(0.85)
        }
    }

    // Opus design: compact typography/spacing only; quota bars remain 4pt. Keep ForEach(bars) untruncated.
    private func timeWindowRows(compact: Bool) -> some View {
        let labelFont = Font.system(size: compact ? 10 : 11)
        return VStack(spacing: compact ? 4 : 8) {
            ForEach(bars) { window in
                VStack(spacing: compact ? 2 : 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        labelWithReset(Text(timeWindowLabel(window, abbreviated: size == .small))
                            .font(labelFont).foregroundStyle(.secondary), window: window, font: labelFont)
                        Spacer(minLength: 0)
                        Text("\(Int(window.remainingPercent.rounded()))%")
                            .font(.system(size: compact ? 12 : 16, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary).fixedSize()
                    }
                    .frame(height: compact ? 15 : 19)
                    UsageRemainingBar(remaining: window.remainingPercent, tint: provider.tint, height: 4)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func quotaGroup(_ title: String, ids: [String]) -> some View {
        let rows = bars.filter { ids.contains($0.id) }
        let shared = sharedReset(in: rows)
        return VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if size != .small, let shared { resetLabel(shared, font: .system(size: 10)) }
            }
            ForEach(rows) { window in
                HStack(spacing: 3) {
                    labelWithReset(Text(window.id.hasSuffix("weekly") ? "Weekly" : "5-hour")
                        .font(.system(size: 10)).foregroundStyle(.secondary),
                        window: window, font: .system(size: 10), showReset: size != .small && shared == nil)
                    Spacer(minLength: 0)
                    UsageRemainingBar(remaining: window.remainingPercent, tint: provider.tint, height: 3)
                        .frame(width: size == .small ? 18 : 48)
                    Text("\(Int(window.remainingPercent.rounded()))%")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                }
                .help([window.title, AIUsageResetText.detail(window, now: now, calendar: calendar)]
                    .compactMap { $0 }.joined(separator: " · "))
            }
            // At 146pt the selected group's own footer supplies attribution.
            if size == .small, visibleSharedReset == nil, let reset = footerReset, ids.contains(reset.id) {
                let style: AIUsageResetText.CaptionStyle = shared == nil
                    ? .summary(subject: reset.id.hasSuffix("weekly") ? "Weekly" : "5h") : .standalone
                resetLabel(reset, font: .system(size: 10), style: style)
            }
        }
    }

    private func remainingHeadline(percent: Double?, percentSize: CGFloat, percentMarkSize: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text(percent.map { "\(Int($0.rounded()))" } ?? "—")
                .font(.rounded(percentSize, .semibold))
                .foregroundStyle(UsageRemainingRing.numeralColor(for: percent))
                .monospacedDigit()
            if percent != nil {
                Text("%").font(.rounded(percentMarkSize, .semibold)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        let compact = size == .small
        switch snapshot.status {
        case .disconnected: statusText("Usage hidden", tint: .secondary)
        case .needsSignIn:  statusText(compact ? "Unavailable" : provider.usageUnavailableHint,
                                       tint: Theme.warn, lineLimit: compact ? 1 : 2)
        case .loading:      statusText(compact ? "Updating…" : "Updating remaining usage…", tint: .secondary)
        case .ready:
            if let window = snapshot.headline {
                statusText(AIUsageResetText.caption(window, now: now, calendar: calendar) ?? "Remaining usage",
                           tint: .secondary)
            }
        case .error(let message):
            statusText(compact ? "Unavailable" : message, tint: Theme.bad, lineLimit: compact ? 1 : 2)
        }
    }

    /// Generic over the style so `.secondary` stays the hierarchical style, not `Color.secondary`.
    private func statusText<Tint: ShapeStyle>(_ text: String, tint: Tint, lineLimit: Int = 1) -> some View {
        Text(text).font(.caption2).foregroundStyle(tint).lineLimit(lineLimit)
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            switch snapshot.status {
            case .disconnected: actionButton("Show Usage", action: onConnect)
            case .needsSignIn:  actionButton("Retry", action: onRefresh)
            case .loading:      ProgressView().controlSize(.mini)
            case .ready:
                Button(action: onRefresh) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                }
                .buttonStyle(.quiet(Theme.accent, compact: true)).help("Refresh remaining usage")
            case .error:        actionButton("Refresh", action: onRefresh)
            }
            Spacer(minLength: 0)
        }
    }

    private func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(Theme.accent)
        }
        .buttonStyle(.quiet(Theme.accent, compact: true))
    }

    private var tileBackground: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        let wash = LinearGradient(
            colors: [provider.tint.opacity(snapshot.status == .ready ? 0.06 : 0.03), provider.tint.opacity(0.03)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        return shape.fill(Theme.surfaceMuted)
            .overlay(shape.fill(wash))
            .overlay(shape.strokeBorder(Theme.surfaceRaised.opacity(0.6), lineWidth: 1))
            .overlay(shape.strokeBorder(
                customizationActive ? Theme.accent.opacity(0.24) : provider.tint.opacity(0.14), lineWidth: 1
            ))
    }

    private func timeWindowLabel(_ window: AIUsageWindow, abbreviated: Bool) -> String {
        if provider == .claude {
            if window.id == "five_hour" { return abbreviated ? "5h" : "5-hour session" }
            if window.id == "seven_day" { return abbreviated ? "Week · All" : "Weekly · All models" }
            if window.title == "Fable" { return abbreviated ? "Week · Fable" : "Weekly · Fable" }
        }
        if provider == .codex {
            if window.durationSeconds == 18_000 { return abbreviated ? "5h" : "5-hour session" }
            if window.durationSeconds == 604_800 { return abbreviated ? "Week" : "Weekly" }
        }
        return window.title
    }

    private func resetSubject(_ window: AIUsageWindow) -> String {
        if provider == .claude {
            if window.id == "five_hour" { return "5h" }
            if window.id == "seven_day" { return "All" }
        }
        if window.durationSeconds == 18_000 { return "5h" }
        if window.durationSeconds == 604_800 { return "Weekly" }
        return shortLabel(window)
    }

    private func shortLabel(_ window: AIUsageWindow) -> String {
        let id = window.id.lowercased()
        if id == "seven_day" { return "All" }
        if id == "autopercentused" { return "Models" }
        if id == "apipercentused" { return "Other" }
        if id.contains("fable") || id == "seven_day_overage_included" || window.title.lowercased().contains("fable") {
            return "Fable"
        }
        return window.title
    }

    var helpText: String {
        guard snapshot.hasDisplayableUsage, !bars.isEmpty else {
            return snapshot.cachedSourceDescription ?? accessibilityText
        }
        var lines = [displayName]
        for window in bars {
            var line = "\(timeWindowLabel(window, abbreviated: false)) · \(Int(window.remainingPercent.rounded()))% left"
            if let reset = AIUsageResetText.detail(window, now: now, calendar: calendar) { line += " · " + reset }
            lines.append(line)
        }
        if let source = snapshot.cachedSourceDescription { lines.append(source) }
        // The tile keeps a failed check's last values; say why and how old they are.
        if case .error(let message) = snapshot.status {
            lines.append("Last check failed: " + message)
            if let fetchedAt = snapshot.fetchedAt {
                let time = calendar.isDate(fetchedAt, inSameDayAs: now)
                    ? fetchedAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened,
                                                           locale: calendar.locale ?? .autoupdatingCurrent,
                                                           calendar: calendar, timeZone: calendar.timeZone))
                    : AIUsageResetText.absolute(fetchedAt, now: now, calendar: calendar)
                lines.append("Showing values from \(time).")
            }
        }
        return lines.joined(separator: "\n")
    }

    var accessibilityText: String {
        let status: String = switch snapshot.status {
        case .disconnected: "hidden"
        case .needsSignIn:  "unavailable"
        case .loading:      "updating"
        case .ready:        ""
        case .error(let m): "error, " + m
        }
        var parts = ["\(displayName) usage"]
        if !status.isEmpty { parts.append(status) }
        if snapshot.hasDisplayableUsage {
            for window in bars {
                var text = "\(timeWindowLabel(window, abbreviated: false)), \(Int(window.remainingPercent.rounded())) percent left"
                if let reset = AIUsageResetText.detail(window, now: now, calendar: calendar) { text += ", " + reset }
                parts.append(text)
            }
        }
        if snapshot.status.isConnected { parts.append(UsageAge.text(snapshot.fetchedAt, now: now)) }
        return parts.joined(separator: ", ")
    }
}

struct CodingAssistantMark: View {
    let provider: AICodingProvider
    var size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        ZStack {
            shape.fill(Theme.surfaceRaised)
                // Grok's mark is white, like its app icon. Keep the dark surface in light mode too.
                .environment(\.colorScheme, provider == .grok ? .dark : colorScheme)
            if provider == .grok {
                GrokGShape().fill(Color(red: 252 / 255, green: 252 / 255, blue: 252 / 255))
                    .frame(width: size * 0.62, height: size * 0.62)
            } else if let icon = provider.appIcon {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: size, height: size).clipShape(shape)
            } else {
                Image(systemName: provider.systemImage)
                    .font(.system(size: max(9, size * 0.62), weight: .semibold)).foregroundStyle(provider.tint)
            }
        }
        .frame(width: size, height: size)
    }
}

struct UsageRemainingBar: View {
    var remaining: Double?
    var tint: Color
    var height: CGFloat

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.16))
                if let remaining, remaining > 0 {
                    Capsule().fill(tint).frame(width: proxy.size.width * CGFloat(remaining / 100))
                }
            }
        }
        .frame(height: height).accessibilityHidden(true)
    }
}

struct UsageRemainingRing: View {
    var remaining: Double?
    var tint: Color
    var lineWidth, percentFont: CGFloat
    var showsCaption: Bool
    var showsPercentSign = true
    var isLoading = false

    var body: some View {
        let progress = CGFloat((remaining ?? 0) / 100)
        ZStack {
            Circle().stroke(tint.opacity(remaining == nil ? 0.10 : 0.18), lineWidth: lineWidth)
            Circle().trim(from: 0, to: remaining == nil ? 0 : max(0.02, progress))
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                Text(remaining.map { "\(Int($0.rounded()))\(showsPercentSign ? "%" : "")" } ?? "—")
                    .font(.rounded(percentFont, .semibold)).foregroundStyle(Self.numeralColor(for: remaining))
                    .monospacedDigit()
                if showsCaption { Text("left").font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .accessibilityHidden(true)
    }

    static func numeralColor(for remaining: Double?) -> Color {
        guard let remaining else { return Color.secondary }
        switch remaining {
        case 20...: return Color.primary
        case 8..<20: return Theme.Chart.amber
        default: return Theme.Chart.red
        }
    }

    /// Settings and older call sites color a remaining-percent label while keeping track on brand tint.
    static func tint(for remaining: Double?, brand: Color) -> Color {
        let color = numeralColor(for: remaining)
        return color == Color.primary ? brand : color
    }
}
