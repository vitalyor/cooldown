import Charts
import SwiftUI

struct LimitsTab: View {
    @ObservedObject var store: ProviderStore
    @Binding var screen: Screen
    let render: Bool

    var body: some View {
        TabScroll(render: render) {
            GuardSetupBanner()
            RouteBanner(provider: store.id, screen: $screen)
            HookTrustBanner(provider: store.id)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                content(now: context.date)
            }
        }
    }

    @ObservedObject private var usage = ClaudeUsageStatus.shared
    @ObservedObject private var setup = AgentSetup.shared

    @ViewBuilder
    private func content(now: Date) -> some View {
        if store.id == .claude, usage.needsPermission {
            ClaudeUsagePermission()
        }
        if let snapshot = store.snapshot {
            VStack(alignment: .leading, spacing: 14) {
                HeroRings(snapshot: snapshot, tint: store.tint, now: now, render: render)
                if !snapshot.extras.isEmpty { ExtraWindows(windows: snapshot.extras, tint: store.tint, now: now) }
                if let session = snapshot.session, !session.isExpired(at: now), session.remaining(at: now) < 0.5 {
                    ResetPlan(provider: store.id, reset: session.resetsAt, now: now, screen: $screen)
                }
                if let session = snapshot.session, !session.isExpired(at: now) {
                    ForecastWell(session: session, weekly: snapshot.weekly, samples: store.samples, usual: store.paceSamples, tint: store.tint, now: now)
                } else if snapshot.session != nil {
                    Well {
                        Note(symbol: "sparkles", text: L("Лимит на 5 часов восстановился. Новое окно начнётся с первого запроса."), color: Theme.mint)
                    }
                }
                SourceLine(snapshot: snapshot, error: store.limitError, now: now)
            }
        } else if setup.needsHelp(store.id) {
            SetupPrompt(provider: store.id)
        } else if store.id == .claude, store.limitError == ClaudeError.notConnected.localizedDescription
                    || (store.limitError == nil && !store.isRefreshing && store.everAsked) {
            ClaudeConnect()
        } else if store.id == .claude, usage.needsPermission {
            EmptyView()
        } else if store.id == .claude, let fix = ClaudeFix(error: store.limitError) {
            ClaudeFixCard(fix: fix, store: store)
        } else if let error = store.limitError {
            Well {
                Note(symbol: "exclamationmark.triangle.fill", text: error, color: Theme.amber)
                if store.id != .antigravity {
                    Button(L("Открыть настройки")) { SettingsWindow.shared.show(store.id == .codex ? .codex : .claude) }.buttonStyle(.link)
                }
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("Читаю лимиты %@…", "\(store.id.displayName)")).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
        }
    }
}

/// A known reason Claude's limits cannot be read, said plainly, with the steps and a button that does them.
enum ClaudeFix {
    case firstRun, apiBilling

    init?(error: String?) {
        switch error {
        case ClaudeUsageCLI.UsageError.firstRun.localizedDescription: self = .firstRun
        case ClaudeUsageCLI.UsageError.apiBilling.localizedDescription: self = .apiBilling
        default: return nil
        }
    }
}

struct ClaudeFixCard: View {
    let fix: ClaudeFix
    @ObservedObject var store: ProviderStore

    var body: some View {
        Well {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: fix == .firstRun ? "terminal.fill" : "key.fill").foregroundStyle(Theme.amber)
                Text(fix == .firstRun ? L("Claude Code ещё не настроен") : L("Claude Code оплачивается за каждый запрос"))
                    .font(.system(size: 14, weight: .semibold))
            }
            Text(fix == .firstRun
                 ? L("Его ни разу не запускали, и вместо лимитов он показывает свою первую настройку. Пройти её может только человек.")
                 : L("Такой вход не даёт лимитов на 5 часов и неделю — показывать нечего. Лимиты есть только у подписки Claude Pro или Max."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                        Text(step).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.callout)
            HStack(spacing: 8) {
                Button(fix == .firstRun ? L("Открыть в Терминале") : L("Войти через подписку")) {
                    fix == .firstRun ? AgentSetup.shared.openClaudeFirstRun() : AgentSetup.shared.openClaudeSubscriptionLogin()
                }
                .buttonStyle(.glassProminent).tint(store.tint)
                Button(L("Проверить снова")) { Task { await store.refreshLimits(force: true) } }.buttonStyle(.glass)
            }
            if fix == .apiBilling {
                Footnote(text: L("Подписки нет? Тогда лимитов у Claude нет вовсе — это не ошибка. Остальное в Cooldown работает как обычно."))
            }
        }
    }

    private var steps: [String] {
        fix == .firstRun
            ? [L("Нажмите «Открыть в Терминале»."), L("Выберите тему и войдите в аккаунт Claude."), L("Наберите /exit и нажмите «Проверить снова».")]
            : [L("Нажмите «Войти через подписку»: откроется Терминал, затем браузер."), L("Войдите аккаунтом Claude с подпиской Pro или Max."), L("Вернитесь сюда и нажмите «Проверить снова».")]
    }
}

/// Two rings, 5 hours outside and the week inside, filling up when the window opens.
/// The limit is spent: when work can go on, and what to set up for that moment.
private struct ResetPlan: View {
    let provider: ProviderID
    let reset: Date
    let now: Date
    @Binding var screen: Screen
    @State private var reminder: Date?

    var body: some View {
        Well {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "clock.badge.checkmark").foregroundStyle(Theme.tint(for: provider))
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Снова можно работать в %@", "\(Format.clock(reset))")).font(.system(size: 14, weight: .semibold))
                    Text(L("Через %@.", "\(Format.duration(max(60, reset.timeIntervalSince(now))))")).font(.callout).foregroundStyle(.secondary)
                }
            }
            // Side by side when they fit; one under the other in longer languages.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            .font(.callout)
        }
        .onAppear { reminder = ResetReminder.when(provider) }
    }

    @ViewBuilder private var buttons: some View {
        if let reminder {
            Button { ResetReminder.cancel(provider); self.reminder = nil } label: {
                Label(L("Напомню в %@", "\(Format.clock(reminder))"), systemImage: "bell.fill")
            }
            .buttonStyle(.glass)
            .help(L("Нажмите, чтобы отменить"))
        } else if ResetReminder.possible(before: reset) {
            Button {
                ResetReminder.set(provider, reset: reset)
                reminder = ResetReminder.when(provider)
            } label: { Label(L("Напомнить за 10 минут"), systemImage: "bell") }
            .buttonStyle(.glass)
        }
        if provider == .codex {
            Button { screen = .schedule } label: { Label(L("Задача после сброса"), systemImage: "calendar.badge.clock") }
                .buttonStyle(.glass)
        }
    }
}

private struct HeroRings: View {
    @EnvironmentObject private var model: AppModel
    let snapshot: LimitSnapshot
    let tint: Color
    let now: Date
    let render: Bool
    @State private var shown: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The week's ring (or its line in the legend) under the pointer: the big number shows the week.
    @State private var weekFocused = false
    @AppStorage(SettingsKey.limitsShowUsed) private var showUsed = false

    var body: some View {
        // Colours go by what is left; the numbers and the rings by what Settings chose to show.
        let session = snapshot.session?.remaining(at: now)
        let weekly = snapshot.weekly?.remaining(at: now)
        let sessionShown = session.map { LimitShown.value(remaining: $0, used: showUsed) }
        let weeklyShown = weekly.map { LimitShown.value(remaining: $0, used: showUsed) }
        let showWeek = weekly != nil && (weekFocused || session == nil)
        let main = (showWeek ? weeklyShown : sessionShown) ?? 0
        let sessionColor = Theme.level(remaining: session ?? 100, tint: tint)
        let weeklyColor = Theme.level(remaining: weekly ?? 100, tint: Theme.mint)
        let fill = render ? 1 : shown

        HStack(spacing: 20) {
            ZStack {
                Ring(fraction: (sessionShown ?? 0) / 100 * fill, color: sessionColor, width: 15)
                    .frame(width: 148, height: 148)
                    .opacity(weekFocused && session != nil ? 0.45 : 1)
                Ring(fraction: (weeklyShown ?? 0) / 100 * fill, color: weeklyColor, width: 10)
                    .frame(width: 108, height: 108)
                VStack(spacing: 0) {
                    Text(Format.percent(main))
                        .font(Theme.number(32))
                        .contentTransition(.numericText(value: main))
                    Text(showWeek ? L("неделя") : LimitShown.word(used: showUsed))
                        .font(.caption)
                        .foregroundStyle(showWeek && session != nil ? weeklyColor : .secondary)
                        .contentTransition(.opacity)
                }
            }
            .frame(width: 148, height: 148)
            .contentShape(Circle())
            .onContinuousHover { phase in
                // The inner ring and the space inside it belong to the week; the outer ring to 5 hours.
                var week = false
                if case .active(let point) = phase {
                    week = hypot(point.x - 74, point.y - 74) < 57
                }
                setWeekFocus(week)
            }
            VStack(alignment: .leading, spacing: 14) {
                if let window = snapshot.session {
                    Legend(color: sessionColor, title: L("5 часов"), value: LimitShown.value(remaining: window.remaining(at: now), used: showUsed),
                           window: window, now: now)
                }
                if let window = snapshot.weekly {
                    Legend(color: weeklyColor, title: L("Неделя"), value: LimitShown.value(remaining: window.remaining(at: now), used: showUsed),
                           window: window, now: now)
                        .contentShape(Rectangle())
                        .onHover { setWeekFocus($0) }
                    if snapshot.session == nil {
                        Text(L("Пятичасовое окно начнётся с первым запросом."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let credits = snapshot.resetCredits, credits > 0 {
                    Label(L("%@ в запасе", "\(Format.count(credits, L("сброс|сброса|сбросов")))"), systemImage: "arrow.counterclockwise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(L("Бесплатные сбросы лимита. Использовать их можно в Codex командой /usage."))
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 4)
        .onAppear { animateIn() }
        .onChange(of: model.openCount) { _, _ in animateIn() }
    }

    private func setWeekFocus(_ value: Bool) {
        guard value != weekFocused else { return }
        withAnimation(.smooth(duration: 0.25)) { weekFocused = value }
    }

    private func animateIn() {
        guard !render else { return }
        // Reduce Motion: the rings are simply full, without the spring.
        guard !reduceMotion else { shown = 1; return }
        shown = 0
        withAnimation(.spring(response: 1.1, dampingFraction: 0.85).delay(0.08)) { shown = 1 }
    }
}

private struct Ring: View {
    let fraction: Double
    let color: Color
    let width: CGFloat

    var body: some View {
        ZStack {
            Circle().inset(by: width / 2).stroke(color.opacity(0.14), lineWidth: width)
            if fraction > 0.004 {
            Circle()
                .inset(by: width / 2)
                .trim(from: 0, to: max(0.001, min(1, fraction)))
                .stroke(AngularGradient(colors: [color.opacity(0.65), color], center: .center,
                                        startAngle: .degrees(0), endAngle: .degrees(360 * max(0.01, fraction))),
                        style: StrokeStyle(lineWidth: width, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: color.opacity(0.35), radius: 6)
            }
        }
    }
}

private struct Legend: View {
    let color: Color
    let title: String
    let value: Double
    let window: LimitWindow
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(title).font(.callout)
                Text(Format.percent(value)).font(.callout.weight(.semibold)).monospacedDigit()
                    .contentTransition(.numericText(value: value))
            }
            Text(window.isExpired(at: now) ? L("восстановлен") : L("сброс %@", "\(Format.time(window.resetsAt, now: now))"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 13)
        }
    }
}

private struct ExtraWindows: View {
    let windows: [LimitWindow]
    let tint: Color
    let now: Date
    @AppStorage(SettingsKey.limitsShowUsed) private var showUsed = false

    var body: some View {
        Well(padding: 12) {
            ForEach(Array(windows.enumerated()), id: \.offset) { _, window in
                let remaining = window.remaining(at: now)
                let shown = LimitShown.value(remaining: remaining, used: showUsed)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(window.label ?? L("Неделя")).font(.callout)
                        Spacer()
                        Text(showUsed ? L("использовано %@", "\(Format.percent(shown))") : L("осталось %@", "\(Format.percent(shown))"))
                            .font(.callout).monospacedDigit()
                    }
                    // The bar is as long as the number says.
                    Bar(value: shown, color: Theme.level(remaining: remaining, tint: Theme.mint))
                }
            }
        }
    }
}

struct Bar: View {
    let value: Double
    let color: Color
    var projected: Double? = nil

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                // The pale stretch is what the forecast says will go before the reset: past the
                // spent share, or the end of the share left (whichever way limits are shown).
                if let projected, projected != value {
                    Capsule().fill(color.opacity(0.25)).frame(width: geometry.size.width * min(100, max(projected, value)) / 100)
                }
                Capsule().fill(color).frame(width: max(4, geometry.size.width * min(100, min(projected ?? value, value)) / 100))
            }
        }
        .frame(height: 6)
    }
}

private struct ForecastWell: View {
    let session: LimitWindow
    let weekly: LimitWindow?
    let samples: [LimitSample]
    /// Readings under the current plan: the usual pace is learned from these.
    let usual: [LimitSample]
    let tint: Color
    let now: Date

    var body: some View {
        let forecast = Forecaster.make(window: session, samples: samples, now: now)
        Well {
            HStack(alignment: .firstTextBaseline) {
                Text(L("Прогноз на 5 часов")).font(.system(size: 13, weight: .semibold))
                Spacer()
                if forecast.ratePerHour > 0 {
                    Text(L("%@ в час", "\(Format.percent(forecast.ratePerHour))")).font(.caption).foregroundStyle(.secondary)
                }
            }
            RunwayChart(window: session, samples: samples, forecast: forecast, tint: tint, now: now)
                .frame(height: 100)
            ForecastNote(forecast: forecast, window: session, now: now)
            if let hours = Pace.hoursLeft(session, samples: usual, now: now) {
                let untilReset = session.resetsAt.timeIntervalSince(now) / 3600
                Label(hours >= untilReset
                      ? L("В вашем обычном темпе лимита хватит до сброса — можно браться за большое.")
                      : L("В вашем обычном темпе осталось примерно на %@ работы; сброс в %@.", "\(Format.duration(hours * 3600))", "\(Format.clock(session.resetsAt))"),
                      systemImage: "figure.walk")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let weekly, !weekly.isExpired(at: now) {
                Divider().opacity(0.6)
                WeeklyForecast(window: weekly, samples: samples, usual: usual, now: now)
            }
        }
    }
}

private struct WeeklyForecast: View {
    let window: LimitWindow
    let samples: [LimitSample]
    let usual: [LimitSample]
    let now: Date
    @AppStorage(SettingsKey.limitsShowUsed) private var showUsed = false

    var body: some View {
        let forecast = Forecaster.make(window: window, samples: samples, now: now)
        let projected: Double? = {
            switch forecast.outcome {
            case .lasts(let value): return value
            case .runsOut: return 100
            default: return nil
            }
        }()
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("Неделя")).font(.callout.weight(.medium))
                Spacer()
                Text(line(forecast)).font(.caption).foregroundStyle(.secondary)
            }
            // Projected is the share spent by the reset; shown as left, it is what will be left then.
            Bar(value: LimitShown.value(remaining: window.remainingPercent, used: showUsed),
                color: Theme.level(remaining: window.remainingPercent, tint: Theme.mint),
                projected: projected.map { LimitShown.value(remaining: 100 - $0, used: showUsed) })
            if let advice = pace() {
                Label(advice, systemImage: "calendar")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
            if let usual = Pace.usualWeekShare(window, samples: self.usual, now: now) {
                let difference = window.usedPercent - usual
                Label(abs(difference) < 5
                      ? L("Как обычно: к этому моменту недели уходит около %@.", "\(Format.percent(usual))")
                      : difference > 0
                        ? L("Тяжелее обычного: обычно к этому моменту %@, сейчас %@.", "\(Format.percent(usual))", "\(Format.percent(window.usedPercent))")
                        : L("Легче обычного: обычно к этому моменту %@, сейчас %@.", "\(Format.percent(usual))", "\(Format.percent(window.usedPercent))"),
                      systemImage: "chart.line.uptrend.xyaxis")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A daily budget that makes the week last until its reset, and what today took so far.
    private func pace() -> String? {
        guard !window.isExpired(at: now) else { return nil }
        let left = window.remaining(at: now)
        let days = window.resetsAt.timeIntervalSince(now) / 86400
        guard days > 0.25, left > 0 else { return nil }
        let perDay = left / max(1, days.rounded(.up))
        let startOfDay = Calendar.current.startOfDay(for: now)
        let today = samples
            .filter { $0.kind == .weekly && abs($0.resetsAt.timeIntervalSince(window.resetsAt)) < 10 * 60 }
            .filter { $0.t >= startOfDay }
            .sorted { $0.t < $1.t }
        let spent = today.first.map { max(0, window.usedPercent - $0.used) }
        var text = L("Чтобы хватило до сброса: до %@ в день", "\(Format.percent(perDay))")
        if let spent, spent >= 0.5 {
            text += spent > perDay * 1.2 ? L(", сегодня уже %@ — стоит притормозить", "\(Format.percent(spent))")
                                         : L(", сегодня %@", "\(Format.percent(spent))")
        }
        return text + "."
    }

    private func line(_ forecast: Forecast) -> String {
        switch forecast.outcome {
        case .exhausted: return L("исчерпана")
        case .idle: return L("сейчас не расходуется")
        case .lasts(let value):
            // The forecast is of what will be spent; shown as left, it says what will be left.
            return showUsed ? L("к сбросу около %@", "\(Format.percent(value))")
                            : L("к сбросу останется около %@", "\(Format.percent(100 - min(100, value)))")
        case .runsOut(let at): return L("закончится %@", "\(Format.time(at, now: now))")
        }
    }
}

struct RunwayChart: View {
    let window: LimitWindow
    let samples: [LimitSample]
    let forecast: Forecast
    let tint: Color
    let now: Date

    var body: some View {
        let points = Forecaster.points(for: window, samples: samples, now: now)
        let color = Theme.level(remaining: window.remainingPercent, tint: tint)
        let runsOutAt: Date? = { if case .runsOut(let at) = forecast.outcome { return at } else { return nil } }()

        Chart {
            if let runsOutAt {
                RectangleMark(xStart: .value(L("Кончится"), runsOutAt), xEnd: .value(L("Сброс"), window.resetsAt),
                              yStart: .value("", 0), yEnd: .value("", 100))
                    .foregroundStyle(Theme.signal.opacity(0.12))
            }
            ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                AreaMark(x: .value(L("Время"), point.t), y: .value(L("Потрачено"), point.used))
                    .foregroundStyle(LinearGradient(colors: [color.opacity(0.3), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    .interpolationMethod(.monotone)
            }
            ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                LineMark(x: .value(L("Время"), point.t), y: .value(L("Потрачено"), point.used), series: .value(L("Линия"), L("факт")))
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .interpolationMethod(.monotone)
            }
            if let end = forecast.projectionEnd, end.t > now {
                LineMark(x: .value(L("Время"), now), y: .value(L("Потрачено"), window.usedPercent), series: .value(L("Линия"), L("прогноз")))
                    .foregroundStyle(color.opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                LineMark(x: .value(L("Время"), end.t), y: .value(L("Потрачено"), end.used), series: .value(L("Линия"), L("прогноз")))
                    .foregroundStyle(color.opacity(0.7))
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
            PointMark(x: .value(L("Время"), now), y: .value(L("Потрачено"), window.usedPercent))
                .foregroundStyle(color)
                .symbolSize(34)
        }
        .chartXScale(domain: window.start...window.resetsAt)
        .chartYScale(domain: 0...100)
        .chartYAxis {
            AxisMarks(position: .trailing, values: [0, 50, 100]) { value in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.18))
                AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%").font(.caption2) }
            }
        }
        .chartXAxis {
            AxisMarks(values: hourTicks) { value in
                AxisValueLabel {
                    if let date = value.as(Date.self) { Text(Format.clock(date)).font(.caption2) }
                }
            }
        }
    }

    /// Whole hours inside the window, without one so close to the end that its label would be cut off.
    private var hourTicks: [Date] {
        let calendar = Calendar.current
        guard var tick = calendar.nextDate(after: window.start, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) else { return [] }
        var ticks: [Date] = []
        while tick <= window.resetsAt.addingTimeInterval(-40 * 60) {
            ticks.append(tick)
            tick = tick.addingTimeInterval(3600)
        }
        return ticks
    }
}

struct ForecastNote: View {
    let forecast: Forecast
    let window: LimitWindow
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            note
            Text(Banter.line(forecast.outcome, window: window, now: now))
                .font(.caption).foregroundStyle(.secondary).italic()
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 23)
        }
    }

    @ViewBuilder private var note: some View {
        switch forecast.outcome {
        case .exhausted:
            Note(symbol: "pause.circle.fill",
                 text: L("Лимит исчерпан. Работа сможет продолжиться после сброса в %@.", "\(Format.time(window.resetsAt, now: now))"),
                 color: Theme.signal)
        case .idle:
            Note(symbol: "moon.zzz", text: L("Сейчас лимит не расходуется."))
        case .lasts(let usedAtReset):
            Note(symbol: "checkmark.circle",
                 text: L("Хватит до сброса: к %@ будет потрачено около %@.", "\(Format.clock(window.resetsAt))", "\(Format.percent(usedAtReset))"),
                 color: Theme.mint)
        case .runsOut(let at):
            Note(symbol: "exclamationmark.triangle.fill",
                 text: L("Лимит закончится в %@, за %@ до сброса.", "\(Format.clock(at))", "\(Format.duration(window.resetsAt.timeIntervalSince(at)))"),
                 color: window.remainingPercent <= 25 ? Theme.signal : Theme.amber)
        }
    }
}

private struct SourceLine: View {
    let snapshot: LimitSnapshot
    let error: String?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error {
                Note(symbol: "exclamationmark.triangle", text: L("Не удалось обновить: %@", "\(error)"), color: Theme.amber)
                    .font(.caption)
            }
            let age = now.timeIntervalSince(snapshot.fetchedAt)
            let when = age < 60 ? L("Данные свежие") : L("Данные %@ назад", "\(Format.duration(age))")
            Text(snapshot.source.map { L("%@, из %@.", "\(when)", Self.place($0)) } ?? "\(when).")
                .font(.caption)
                .foregroundStyle(.tertiary)
            if let plan = snapshot.plan, !plan.isEmpty {
                let name = plan.prefix(1).uppercased() + plan.dropFirst()
                // Changed recently: the usual pace is still being learned for it.
                let since = Settings.plan(snapshot.provider).map(\.since)
                Text(since.map { now.timeIntervalSince($0) < 7 * 86400 } == true
                     ? L("Тариф %@ с %@ — обычный темп считается заново.", "\(name)", "\(Format.day(since!))")
                     : L("Тариф %@.", "\(name)"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 4)
    }

    /// Where the figures came from, by app name: the stored source also says how
    /// ("Claude Code /usage", "agy /usage", the status line), which is for the developer's report.
    static func place(_ source: String) -> String {
        var names: [String] = []
        for part in source.components(separatedBy: L(" и ")) {
            let name = part.hasPrefix("agy") ? "Antigravity" : part.contains("Claude Code") ? "Claude Code" : part
            if !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        return names.joined(separator: L(" и "))
    }
}

/// Shown on the Claude side until its limits have a source.
private struct ClaudeConnect: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(SettingsKey.claudeUsageCLI) private var claudeUsageCLI = true
    @State private var message: String?
    @State private var failed = false
    @State private var statusLine = ClaudeStatusLine.isInstalled

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Подключите Claude")).font(.system(size: 17, weight: .semibold))
                Text(L("Cooldown узнаёт лимиты Claude через программу Claude Code — так же, как если бы вы сами посмотрели их там. В аккаунт Claude он не заходит."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Well {
                Label(L("Claude Code"), systemImage: "terminal").font(.system(size: 13, weight: .semibold))
                VStack(alignment: .leading, spacing: 4) {
                    point(L("Лимиты на 5 часов и неделю, общие для всей подписки"))
                    point(L("Это бесплатно и не тратит лимит"))
                }
                if !claudeUsageCLI {
                    Text(L("Сейчас это выключено в настройках."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button { connect() } label: {
                    Text(claudeUsageCLI ? L("Проверить снова") : L("Узнавать лимиты через Claude Code")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(Theme.coral)
            }
            if !statusLine {
                Well {
                    Label(L("Обновлять во время работы"), systemImage: "bolt").font(.system(size: 13, weight: .semibold))
                    Text(L("Пока вы работаете в Claude Code, он после каждого ответа сам передаёт Cooldown остаток лимита. Внизу Claude Code появится строка с ним; если там уже была своя строка, она останется."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button { connectStatusLine() } label: { Text(L("Обновлять во время работы")).frame(maxWidth: .infinity) }
                        .buttonStyle(.glass)
                }
            }
            if let message {
                Note(symbol: failed ? "exclamationmark.triangle.fill" : "checkmark.circle", text: message,
                     color: failed ? Theme.amber : Theme.mint)
            }
        }
    }

    private func point(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.coral)
            Text(text).font(.callout)
        }
    }

    /// The main source: Claude Code's own usage screen, turned on in Settings → Claude.
    private func connect() {
        message = nil
        failed = false
        claudeUsageCLI = true
        model.forceNext = true
        Task { await model.refreshLimits() }
    }

    private func connectStatusLine() {
        do {
            try ClaudeStatusLine.install()
            statusLine = ClaudeStatusLine.isInstalled
            message = L("Подключено. Лимиты появятся после следующего ответа Claude Code.")
            failed = false
        } catch {
            message = L("Не получилось: %@", "\(error.localizedDescription)")
            failed = true
        }
    }
}

/// Asks once, inside Cooldown, to let Claude Code run in Cooldown's empty folder, which is what
/// reading the /usage screen needs. Nothing to type anywhere.
private struct ClaudeUsagePermission: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var usage = ClaudeUsageStatus.shared

    var body: some View {
        Well {
            Label(L("Лимиты Claude"), systemImage: "gauge.with.dots.needle.67percent")
                .font(.system(size: 13, weight: .semibold))
            Text(L("Cooldown заглядывает в Claude Code, чтобы узнать лимиты. Это бесплатно и не тратит лимит. Лимиты общие для всей подписки, поэтому учитывается и расход в Claude Desktop."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(L("Claude Code один раз спросит, можно ли ему работать в папке. Это пустая служебная папка Cooldown."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button { allow() } label: {
                HStack(spacing: 8) {
                    if usage.allowing { ProgressView().controlSize(.small) }
                    Text(usage.allowing ? L("Подключаю…") : L("Разрешить и подключить"))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .tint(Theme.coral)
            .controlSize(.large)
            .disabled(usage.allowing)
            if let problem = usage.problem {
                Note(symbol: "exclamationmark.triangle.fill", text: problem, color: Theme.amber)
            }
        }
    }

    private func allow() {
        guard let binary = ClaudePaths.binary(override: Settings.claudePath) else {
            usage.problem = ClaudeUsageCLI.UsageError.missing.localizedDescription
            return
        }
        usage.allowing = true
        usage.problem = nil
        Task {
            do { _ = try await ClaudeUsageCLI.shared.allowFolder(binary: binary) } catch {
                usage.problem = error.localizedDescription
            }
            usage.allowing = false
            await model.refreshLimits()
        }
    }
}
