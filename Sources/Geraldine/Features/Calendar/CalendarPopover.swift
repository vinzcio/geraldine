import SwiftUI

/// Start of the current minute so periodic ticks land on wall-clock boundaries.
private func clockAnchor() -> Date {
    Calendar.current.dateInterval(of: .minute, for: Date())?.start ?? Date()
}

/// Full-width draggable calendar widget for the menu-bar popover: today's date +
/// live time, a navigable month grid, and folded-in world clocks with time travel.
struct CalendarWidget: View {
    @EnvironmentObject private var calendar: CalendarSettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @State private var dateRefreshTrigger = Date()
    @State private var displayedMonthOffset = 0
    @State private var outgoingMonthOffset: Int?
    @State private var pagingDirection = 1
    @State private var incomingMonthVisible = true
    @State private var outgoingMonthVisible = false
    @State private var monthTransitionTask: Task<Void, Never>?

    private func makeWorkingCalendar() -> Calendar {
        var cal = Calendar.current
        cal.firstWeekday = calendar.firstWeekday.resolved(using: cal)
        return cal
    }

    private func monthModel(for offset: Int, referenceDate: Date, using cal: Calendar) -> MonthModel {
        let anchor = cal.date(byAdding: .month, value: offset, to: referenceDate) ?? referenceDate
        return MonthModel.make(anchor: anchor, calendar: cal)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "calendar").font(.caption).foregroundStyle(Theme.accent)
                Text("Calendar & Clocks").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
            }
            if calendar.showCalendar {
                let cal = makeWorkingCalendar()
                let referenceDate = dateRefreshTrigger
                let model = monthModel(for: displayedMonthOffset, referenceDate: referenceDate, using: cal)
                VStack(alignment: .leading, spacing: 8) {
                    todayLine(for: referenceDate)
                    navigation(monthStart: model.monthStart, referenceDate: referenceDate, using: cal)
                    monthGrid(model, referenceDate: referenceDate, using: cal)
                }
            }
            if calendar.hasVisibleClocks {
                if calendar.showCalendar { Divider().padding(.top, 2) }
                WorldClocksSection()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
        .background(Theme.surfaceMuted, in: shape)
        .overlay { shape.strokeBorder(Theme.separator, lineWidth: 1) }
        .onChange(of: reduceMotion) { _, isReduced in if isReduced { finishMonthTransition() } }
        .onChange(of: surfaceActive) { _, isActive in
            if isActive {
                dateRefreshTrigger = Date()
                returnToToday(animated: false)
            } else {
                finishMonthTransition()
            }
        }
        .onAppear {
            dateRefreshTrigger = Date()
            displayedMonthOffset = 0
        }
        .onDisappear { finishMonthTransition() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            dateRefreshTrigger = Date()
            returnToToday(animated: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            dateRefreshTrigger = Date()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            dateRefreshTrigger = Date()
        }
    }

    private func todayLine(for referenceDate: Date) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(calendar.dateString(for: referenceDate))
                .font(.rounded(13, .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 6)
            // Keep the periodic timeline scoped strictly to the live clock readout
            // so the 42-cell month grid does not rebuild every second when showSeconds is on.
            GeraldinePeriodicTimeline(from: clockAnchor(), by: calendar.tickInterval) { liveDate in
                Text(calendar.timeString(for: liveDate))
                    .font(.rounded(13, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Theme.accent)
            }
        }
    }

    private func weeks(_ model: MonthModel, referenceDate: Date, using cal: Calendar) -> some View {
        ForEach(Array(model.weeks.enumerated()), id: \.offset) { index, week in
            HStack(spacing: 0) {
                if calendar.showWeekNumbers {
                    Text("\(model.weekNumbers[index])")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: 20)
                }
                ForEach(week, id: \.self) { date in
                    DayCell(
                        date: date,
                        day: cal.component(.day, from: date),
                        inMonth: cal.isDate(date, equalTo: model.monthStart, toGranularity: .month),
                        isToday: cal.isDate(date, inSameDayAs: referenceDate),
                        isWeekend: calendar.highlightWeekends && cal.isDateInWeekend(date)
                    )
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func monthGrid(_ model: MonthModel, referenceDate: Date, using cal: Calendar) -> some View {
        ZStack {
            monthGridContent(model, referenceDate: referenceDate, using: cal)
                .opacity(incomingMonthVisible ? 1 : 0)
                .offset(x: reduceMotion || incomingMonthVisible ? 0 : CGFloat(pagingDirection) * 8)
                .zIndex(0)

            if let outgoingMonthOffset {
                monthGridContent(monthModel(for: outgoingMonthOffset, referenceDate: referenceDate, using: cal),
                                 referenceDate: referenceDate, using: cal)
                    .opacity(outgoingMonthVisible ? 1 : 0)
                    .offset(x: reduceMotion || outgoingMonthVisible ? 0 : CGFloat(-pagingDirection) * 4)
                    .accessibilityHidden(true)
                    .zIndex(1)
            }
        }
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(Self.monthTitleFormatter.string(from: model.monthStart)) calendar")
    }

    private func monthGridContent(_ model: MonthModel, referenceDate: Date, using cal: Calendar) -> some View {
        VStack(spacing: 0) {
            weekdayHeader(using: cal)
            weeks(model, referenceDate: referenceDate, using: cal)
        }
    }

    private func navigation(monthStart: Date, referenceDate: Date, using cal: Calendar) -> some View {
        HStack(spacing: 4) {
            ZStack(alignment: .leading) {
                Text(Self.monthTitleFormatter.string(from: monthStart))
                    .font(.rounded(15, .bold))
                    .opacity(incomingMonthVisible ? 1 : 0)
                    .offset(x: reduceMotion || incomingMonthVisible ? 0 : CGFloat(pagingDirection) * 8)

                if let outgoingMonthOffset {
                    let outgoingStart = monthModel(for: outgoingMonthOffset, referenceDate: referenceDate, using: cal).monthStart
                    Text(Self.monthTitleFormatter.string(from: outgoingStart))
                        .font(.rounded(15, .bold))
                        .opacity(outgoingMonthVisible ? 1 : 0)
                        .offset(x: reduceMotion || outgoingMonthVisible ? 0 : CGFloat(-pagingDirection) * 4)
                        .accessibilityHidden(true)
                }
            }
            .frame(minWidth: 116, alignment: .leading)
            .clipped()
            .accessibilityAddTraits(.isHeader)
            Spacer()
            navButton("chevron.left", help: "Previous Month") { changeMonth(by: -1) }
            Button { returnToToday() } label: {
                Text("Today")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(displayedMonthOffset == 0 ? Color.secondary : Theme.accent)
            }
            .buttonStyle(.quiet(Theme.accent))
            .disabled(displayedMonthOffset == 0)
            .help("Jump to Today")
            .accessibilityHint("Shows the current month")
            navButton("chevron.right", help: "Next Month") { changeMonth(by: 1) }
        }
    }

    private func navButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.quiet(Theme.accent))
        .help(help)
        .accessibilityLabel(help)
    }

    private func changeMonth(by delta: Int) {
        beginMonthTransition(to: displayedMonthOffset + delta, direction: delta < 0 ? -1 : 1)
    }

    private func returnToToday(animated: Bool = true) {
        guard displayedMonthOffset != 0 else { return }
        if animated {
            beginMonthTransition(to: 0, direction: displayedMonthOffset > 0 ? -1 : 1)
        } else {
            finishMonthTransition()
            displayedMonthOffset = 0
        }
    }

    private func beginMonthTransition(to value: Int, direction: Int) {
        guard value != displayedMonthOffset else { return }
        let interrupted = monthTransitionTask != nil
        monthTransitionTask?.cancel()

        withTransaction(Transaction(animation: nil)) {
            outgoingMonthOffset = interrupted ? nil : displayedMonthOffset
            outgoingMonthVisible = !interrupted
            pagingDirection = direction < 0 ? -1 : 1
            displayedMonthOffset = value
            incomingMonthVisible = false
        }

        monthTransitionTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            let incoming = reduceMotion ? Animation.easeOut(duration: 0.10) : (GeraldineMotion.animation(.standard, reduceMotion: false) ?? .default)
            let outgoing = reduceMotion ? Animation.easeOut(duration: 0.10) : (GeraldineMotion.animation(.quick, reduceMotion: false) ?? .default)
            withAnimation(incoming) { incomingMonthVisible = true }
            withAnimation(outgoing) { outgoingMonthVisible = false }
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 120 : 240))
            guard !Task.isCancelled else { return }
            outgoingMonthOffset = nil
            monthTransitionTask = nil
        }
    }

    private func finishMonthTransition() {
        monthTransitionTask?.cancel()
        monthTransitionTask = nil
        incomingMonthVisible = true
        outgoingMonthVisible = false
        outgoingMonthOffset = nil
    }

    private func weekdayHeader(using cal: Calendar) -> some View {
        let symbols = cal.veryShortStandaloneWeekdaySymbols
        let first = cal.firstWeekday
        let ordered = (0..<7).map { symbols[(first - 1 + $0) % symbols.count] }
        return HStack(spacing: 0) {
            if calendar.showWeekNumbers {
                Image(systemName: "number")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 20)
            }
            ForEach(Array(ordered.enumerated()), id: \.offset) { _, symbol in
                Text(symbol).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
        }
    }

    private static let monthTitleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        return formatter
    }()
}

// MARK: - Day cell

private struct DayCell: View {
    let date: Date
    let day: Int
    let inMonth: Bool
    let isToday: Bool
    let isWeekend: Bool

    var body: some View {
        Text("\(day)")
            .font(.system(size: 12, weight: isToday ? .bold : .regular))
            .monospacedDigit()
            .frame(height: 26)
            .frame(maxWidth: .infinity)
            .foregroundStyle(foreground)
            .background {
                if isToday {
                    Circle().fill(Theme.brandGradient).frame(width: 25, height: 25)
                        .shadow(color: Theme.accent.opacity(0.4), radius: 4, y: 1)
                }
            }
            .accessibilityLabel(Self.accessibilityFormatter.string(from: date))
            .accessibilityValue(isToday ? "Today" : (isWeekend ? "Weekend" : ""))
    }

    private static let accessibilityFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.setLocalizedDateFormatFromTemplate("EEEEMMMMd")
        return formatter
    }()

    private var foreground: Color {
        if isToday { return .white }
        if !inMonth { return .secondary.opacity(0.35) }
        return isWeekend ? Theme.accent2 : .primary
    }
}

// MARK: - World clocks

private struct WorldClocksSection: View {
    @EnvironmentObject private var calendar: CalendarSettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var travelHours: Double = 0

    private var isTraveling: Bool { travelHours != 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            GeraldinePeriodicTimeline(from: clockAnchor(), by: calendar.tickInterval) { date in
                let shown = date.addingTimeInterval(travelHours * 3600)
                VStack(spacing: 8) {
                    ForEach(calendar.clocks) { clock in
                        WorldClockRow(clock: clock, now: shown, highlighted: isTraveling)
                    }
                }
            }
            if calendar.showTimeTravel { timeTravel }
        }
        .onDisappear { travelHours = 0 }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: "globe").font(.caption).foregroundStyle(Theme.accent2)
            Text("World Clocks").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if isTraveling {
                Button { travelHours = 0 } label: {
                    Text("Now").font(.caption2.weight(.semibold)).foregroundStyle(Theme.accent)
                }
                .buttonStyle(.quiet(Theme.accent))
                .help("Reset to the current time")
                .accessibilityHint("Returns all clocks to the current time")
                .transition(GeraldineMotion.stateTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: isTraveling)
    }

    // Mount the live timeline only while actively traveling; idle state shows a static prompt.
    private var timeTravel: some View {
        VStack(spacing: 3) {
            if isTraveling {
                GeraldinePeriodicTimeline(from: clockAnchor(), by: calendar.tickInterval) { date in
                    timeTravelHeader(localNow: date.addingTimeInterval(travelHours * 3600))
                }
            } else {
                timeTravelHeader(localNow: nil)
            }
            Slider(value: $travelHours, in: -12.0...12.0, step: 0.25)
                .controlSize(.mini)
                .tint(Theme.accent)
                .accessibilityLabel("Time Travel")
                .accessibilityValue(timeTravelAccessibilityValue)
        }
        .padding(Theme.Spacing.xs)
        .background(Theme.accent.opacity(isTraveling ? 0.09 : 0.035),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
    }

    private func timeTravelHeader(localNow: Date?) -> some View {
        HStack(spacing: 5) {
            ContextualSymbol(inactive: "clock.arrow.2.circlepath", active: "clock.fill",
                             isActive: isTraveling, tint: isTraveling ? Theme.accent : .secondary, size: 10)
            Text(localNow.map(travelLabel(for:)) ?? "Drag to compare times")
                .font(.caption2.weight(.medium))
                .foregroundStyle(isTraveling ? Theme.accent : .secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if isTraveling {
                Text(offsetText)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .transition(GeraldineMotion.stateTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: isTraveling)
    }

    private func travelLabel(for localNow: Date) -> String {
        "Your time · \(Self.weekday.string(from: localNow)) \(calendar.timeString(for: localNow))"
    }

    private var offsetText: String {
        let totalMinutes = Int((abs(travelHours) * 60).rounded())
        let hours = totalMinutes / 60, minutes = totalMinutes % 60
        let sign = travelHours >= 0 ? "+" : "−"
        if hours > 0 && minutes > 0 { return "\(sign)\(hours)h \(minutes)m" }
        return hours > 0 ? "\(sign)\(hours)h" : "\(sign)\(minutes)m"
    }

    private var timeTravelAccessibilityValue: String {
        guard isTraveling else { return "Current time" }
        return "\(offsetText), \(travelLabel(for: Date().addingTimeInterval(travelHours * 3600)))"
    }

    private static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.timeZone = .autoupdatingCurrent
        f.setLocalizedDateFormatFromTemplate("EEE")
        return f
    }()
}

private struct WorldClockRow: View {
    @EnvironmentObject private var calendar: CalendarSettingsStore
    let clock: WorldClock
    let now: Date
    var highlighted: Bool = false

    var body: some View {
        let tz = clock.timeZone
        let timeText = calendar.timeString(for: now, timeZone: tz)
        let subtitle = tz.map(offsetAndDayLabel)
        HStack(spacing: 9) {
            if calendar.showDayNightIcons, let tz {
                let day = (6..<18).contains(Self.calendar(for: tz).component(.hour, from: now))
                ContextualSymbol(inactive: "moon.fill", active: "sun.max.fill",
                                 isActive: day, tint: day ? Theme.warn : Theme.accent, size: 11)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(clock.name).font(.caption.weight(.medium)).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)
            Text(timeText)
                .font(.rounded(14, .semibold))
                .monospacedDigit()
                .foregroundStyle(highlighted ? Theme.accent : .primary)
        }
        .padding(.horizontal, Theme.Spacing.xs)
        .padding(.vertical, Theme.Spacing.xxs)
        .background(highlighted ? Theme.accent.opacity(0.055) : Color.clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(clock.name)
        .accessibilityValue("\(timeText), \(subtitle ?? "Time zone unavailable")")
    }

    private func offsetAndDayLabel(_ tz: TimeZone) -> String {
        let diff = tz.secondsFromGMT(for: now) - TimeZone.current.secondsFromGMT(for: now)
        let base = diff == 0 ? "Same Time" : WorldClock.gmtOffsetLabel(seconds: diff)
        guard let relative = relativeDayLabel(tz) else { return base }
        return "\(base) · \(relative)"
    }

    private func relativeDayLabel(_ tz: TimeZone) -> String? {
        let local = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let there = Self.calendar(for: tz).dateComponents([.year, .month, .day], from: now)
        let utc = Self.utcCalendar
        guard let localDate = utc.date(from: local), let thereDate = utc.date(from: there) else { return nil }
        let days = utc.dateComponents([.day], from: localDate, to: thereDate).day ?? 0
        switch days {
        case ..<0: return "Yesterday"
        case 0: return nil
        default: return "Tomorrow"
        }
    }

    @MainActor private static var calendarsByZone: [String: Calendar] = [:]
    @MainActor private static var cachedCalendarIdentifier: Calendar.Identifier?

    @MainActor private static func calendar(for tz: TimeZone) -> Calendar {
        let currentID = Calendar.current.identifier
        if cachedCalendarIdentifier != currentID {
            calendarsByZone.removeAll()
            cachedCalendarIdentifier = currentID
        }
        if let cached = calendarsByZone[tz.identifier] { return cached }
        var cal = Calendar(identifier: currentID)
        cal.timeZone = tz
        calendarsByZone[tz.identifier] = cal
        return cal
    }

    private static let utcCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        return cal
    }()
}
